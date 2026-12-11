import AudioToolbox
import CoreAudio
import Foundation
import OSLog

private let tapLog = Logger(subsystem: "local.SoundMixer", category: "tap")

/// Перехват звука одного приложения с изменённой громкостью.
///
/// Как это работает:
/// 1. Process tap (`CATapDescription`, macOS 14.2+) забирает микс процессов приложения
///    и глушит их прямой вывод (`mutedWhenTapped`).
/// 2. Приватное aggregate-устройство объединяет этот tap (вход) с текущим устройством
///    вывода (выход).
/// 3. IOProc копирует вход в выход, умножая на коэффициент громкости.
///
/// Создание и удаление идут на отдельной последовательной очереди: первый перехват
/// ждёт, пока пользователь ответит на запрос разрешения на запись системного звука,
/// и интерфейс не должен при этом зависать.
///
/// После `invalidate()` tap и aggregate-устройство удаляются, и приложение снова
/// звучит напрямую. Если наш процесс упадёт, система удалит их сама.
final class ProcessTap: @unchecked Sendable {
    static let aggregateUIDPrefix = "local.SoundMixer.aggregate."
    private static let control = DispatchQueue(label: "SoundMixer.tap-control", qos: .userInitiated)

    /// Ждёт завершения всех запланированных операций (не дольше `timeout`).
    static func drain(timeout: TimeInterval) {
        let done = DispatchSemaphore(value: 0)
        control.async { done.signal() }
        _ = done.wait(timeout: .now() + timeout)
    }

    struct UnsupportedFormat: LocalizedError {
        let format: AudioStreamBasicDescription
        var errorDescription: String? {
            "неподдерживаемый формат tap: \(fourCC(format.mFormatID)), \(format.mBitsPerChannel) бит"
        }
    }

    private struct GainState {
        var target: Float
        var current: Float
        /// Пик входного сигнала (до громкости) с прошлого чтения `takePeak()`.
        var peak: Float = 0
    }

    /// Процессы, которые сейчас перехватываются (меняется только с главного потока).
    private(set) var processObjects: [AudioObjectID]
    let outputUID: String

    /// Описание живого tap; используется только на очереди control.
    private var tapDescription: CATapDescription?

    private var tapID = AudioObjectID.unknown
    private var aggregateID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private let gain: UnsafeMutablePointer<GainState>
    private let queue: DispatchQueue

    /// Запускает перехват асинхронно; `onFailure` вызывается на главном потоке.
    init(name: String,
         processObjects: [AudioObjectID],
         outputUID: String,
         gain: Float,
         onFailure: @escaping @MainActor (Error) -> Void) {
        self.processObjects = processObjects
        self.outputUID = outputUID
        let objects = processObjects
        self.gain = .allocate(capacity: 1)
        self.gain.initialize(to: GainState(target: gain, current: gain))
        self.queue = DispatchQueue(label: "SoundMixer.tap", qos: .userInteractive)
        Self.control.async { [self] in
            do {
                try start(name: name, processObjects: objects)
            } catch {
                teardown()
                DispatchQueue.main.async { MainActor.assumeIsolated { onFailure(error) } }
            }
        }
    }

    deinit {
        // Пока на control есть задачи для этого объекта, они держат self, поэтому
        // здесь с аудиообъектами больше никто не работает. Обычно teardown() уже
        // выполнен через invalidate(); если нет, снимаем перехват сами, до
        // освобождения памяти, которую читает IOProc.
        teardown()
        gain.deinitialize(count: 1)
        gain.deallocate()
    }

    /// Новая громкость (линейный множитель амплитуды). Переход плавный, за один буфер.
    func setGain(_ value: Float) {
        gain.pointee.target = value
    }

    /// Меняет список перехватываемых процессов, не пересоздавая aggregate-устройство
    /// (у браузеров вспомогательные процессы появляются и исчезают постоянно).
    /// Если система не дала поменять описание, вызывается `onFailure`.
    func update(processObjects objects: [AudioObjectID], onFailure: @escaping @MainActor (Error) -> Void) {
        processObjects = objects
        Self.control.async { [self] in
            guard tapID != .unknown, let description = tapDescription else { return }
            description.processes = objects
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyDescription,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var reference: CATapDescription = description
            let status = withUnsafeMutablePointer(to: &reference) {
                AudioObjectSetPropertyData(tapID, &address, 0, nil,
                                           UInt32(MemoryLayout<CATapDescription>.size), $0)
            }
            if status == noErr {
                tapLog.info("Tap \(self.tapID): процессов теперь \(objects.count)")
            } else {
                let error = CoreAudioError(status: status, operation: "Обновление списка процессов tap")
                DispatchQueue.main.async { MainActor.assumeIsolated { onFailure(error) } }
            }
        }
    }

    /// Пиковый уровень звука приложения (0...1, до применения громкости) с прошлого вызова.
    func takePeak() -> Float {
        let value = gain.pointee.peak
        gain.pointee.peak = 0
        return value
    }

    /// Снимает перехват; приложение снова звучит напрямую.
    func invalidate() {
        Self.control.async { [self] in teardown() }
    }

    private func teardown() {
        if aggregateID != .unknown {
            if let ioProcID {
                AudioDeviceStop(aggregateID, ioProcID)
                AudioDeviceDestroyIOProcID(aggregateID, ioProcID)
                self.ioProcID = nil
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
            aggregateID = .unknown
        }
        if tapID != .unknown {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = .unknown
        }
        tapDescription = nil
    }

    private func start(name: String, processObjects: [AudioObjectID]) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: processObjects)
        description.uuid = UUID()
        description.name = "Sound Mixer — \(name)"
        description.isPrivate = true
        description.muteBehavior = .mutedWhenTapped

        var tap = AudioObjectID.unknown
        try check(AudioHardwareCreateProcessTap(description, &tap), "Создание process tap")
        tapID = tap
        tapDescription = description

        let format = try tap.read(kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { throw UnsupportedFormat(format: format) }
        let tapChannels = Int(max(format.mChannelsPerFrame, 1))

        let aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Sound Mixer — \(name)",
            kAudioAggregateDeviceUIDKey: Self.aggregateUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: outputUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: description.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true,
                ]
            ],
        ]
        var device = AudioObjectID.unknown
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &device),
                  "Создание aggregate-устройства")
        aggregateID = device

        let state = gain
        var procID: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&procID, device, queue) { _, input, _, output, _ in
            ProcessTap.render(input: input, output: output, tapChannels: tapChannels, state: state)
        }, "Создание IOProc")
        ioProcID = procID

        try check(AudioDeviceStart(device, procID), "Запуск aggregate-устройства")
        tapLog.info("Tap \(tap) запущен: aggregate \(device), каналов tap \(tapChannels), \(format.mSampleRate) Гц")
    }

    // MARK: - Реалтайм-поток: без аллокаций и блокировок

    private static func render(input: UnsafePointer<AudioBufferList>,
                               output: UnsafeMutablePointer<AudioBufferList>,
                               tapChannels: Int,
                               state: UnsafeMutablePointer<GainState>) {
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outList = UnsafeMutableAudioBufferListPointer(output)

        var totalIn = 0
        for buffer in inList { totalIn += Int(buffer.mNumberChannels) }
        var totalOut = 0
        for buffer in outList { totalOut += Int(buffer.mNumberChannels) }

        // Если у устройства вывода есть свои входы (например, гарнитура с микрофоном),
        // они тоже попадают во вход aggregate-устройства. Каналы tap идут последними.
        let firstTapChannel = max(0, totalIn - tapChannels)
        let sourceChannels = totalIn - firstTapChannel

        let start = state.pointee.current
        let target = state.pointee.target
        state.pointee.current = target
        state.pointee.peak = max(state.pointee.peak, peak(of: inList, fromChannel: firstTapChannel))

        var outIndex = 0
        for buffer in outList {
            let channels = Int(buffer.mNumberChannels)
            defer { outIndex += channels }
            guard let raw = buffer.mData, channels > 0 else { continue }
            memset(raw, 0, Int(buffer.mDataByteSize))
            guard sourceChannels > 0 else { continue }

            let out = raw.assumingMemoryBound(to: Float.self)
            let frames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            for channel in 0..<channels {
                let global = outIndex + channel
                if totalOut == 1 {
                    let scale = 1 / Float(sourceChannels)
                    for source in 0..<sourceChannels {
                        mix(inList, channel: firstTapChannel + source, into: out, stride: channels,
                            offset: channel, frames: frames, from: start * scale, to: target * scale)
                    }
                } else if global < sourceChannels {
                    mix(inList, channel: firstTapChannel + global, into: out, stride: channels,
                        offset: channel, frames: frames, from: start, to: target)
                }
            }
        }
    }

    private static func peak(of inList: UnsafeMutableAudioBufferListPointer, fromChannel first: Int) -> Float {
        var result: Float = 0
        var channelBase = 0
        for buffer in inList {
            let channels = Int(buffer.mNumberChannels)
            defer { channelBase += channels }
            guard channelBase + channels > first, let raw = buffer.mData, channels > 0 else { continue }
            let samples = raw.assumingMemoryBound(to: Float.self)
            let count = Int(buffer.mDataByteSize) / MemoryLayout<Float>.size
            for index in 0..<count where channelBase + index % channels >= first {
                result = max(result, abs(samples[index]))
            }
        }
        return result
    }

    private static func mix(_ inList: UnsafeMutableAudioBufferListPointer,
                            channel: Int,
                            into out: UnsafeMutablePointer<Float>,
                            stride: Int,
                            offset: Int,
                            frames: Int,
                            from start: Float,
                            to target: Float) {
        var remaining = channel
        for buffer in inList {
            let channels = Int(buffer.mNumberChannels)
            if remaining >= channels {
                remaining -= channels
                continue
            }
            guard let raw = buffer.mData else { return }
            let source = raw.assumingMemoryBound(to: Float.self)
            let inFrames = Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            let count = min(frames, inFrames)
            guard count > 0 else { return }
            if start == target {
                for frame in 0..<count {
                    out[frame * stride + offset] += source[frame * channels + remaining] * target
                }
            } else {
                let step = (target - start) / Float(count)
                var value = start
                for frame in 0..<count {
                    out[frame * stride + offset] += source[frame * channels + remaining] * value
                    value += step
                }
            }
            return
        }
    }
}
