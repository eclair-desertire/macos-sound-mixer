import AppKit
import CoreAudio
import Observation
import OSLog
import ServiceManagement

let log = Logger(subsystem: "local.SoundMixer", category: "mixer")

struct AppSetting: Codable, Equatable {
    var volume: Double = 1
    var muted = false

    /// Громкость 100% и звук включён: перехватывать приложение не нужно.
    var isDefault: Bool { !muted && volume >= 0.999 }

    /// Слайдер линейный, а громкость на слух нет: квадрат даёт более ровную шкалу.
    var gain: Float { muted ? 0 : Float(volume * volume) }
}

struct AppRow: Identifiable, Equatable {
    let id: String
    var name: String
    var icon: NSImage
    var volume: Double
    var muted: Bool
    var isPlaying: Bool
}

@MainActor
@Observable
final class MixerModel {
    // MARK: Состояние для интерфейса

    private(set) var apps: [AppRow] = []
    private(set) var outputDevices: [OutputDevice] = []
    private(set) var defaultOutputID = AudioObjectID.unknown
    private(set) var masterVolume: Double = 0
    private(set) var masterMuted = false
    private(set) var canSetMasterVolume = false
    private(set) var canMuteMaster = false
    private(set) var errorMessage: String?
    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    // MARK: Внутреннее состояние

    private struct AppGroup {
        let identity: AppIdentity
        var objects: [AudioObjectID]
        var isPlaying: Bool
    }

    private static let settingsKey = "appSettings"

    @ObservationIgnored private var settings: [String: AppSetting] = [:]
    @ObservationIgnored private var groups: [String: AppGroup] = [:]
    @ObservationIgnored private var seen: Set<String> = []
    @ObservationIgnored private var taps: [String: ProcessTap] = [:]
    @ObservationIgnored private var pendingRemovals: [String: DispatchWorkItem] = [:]
    @ObservationIgnored private var failures: [String: Date] = [:]
    @ObservationIgnored private var outputUID: String?
    @ObservationIgnored private let resolver = AppResolver()
    @ObservationIgnored private var systemListeners: [PropertyListener] = []
    @ObservationIgnored private var deviceListeners: [PropertyListener] = []
    @ObservationIgnored private var timer: Timer?

    init() {
        loadSettings()
        start()
    }

    private func start() {
        systemListeners = [
            (kAudioHardwarePropertyDefaultOutputDevice, { [weak self] in self?.defaultOutputChanged() }),
            (kAudioHardwarePropertyDevices, { [weak self] in self?.refreshDevices() }),
            (kAudioHardwarePropertyProcessObjectList, { [weak self] in self?.refreshProcesses() }),
        ].compactMap { (selector: AudioObjectPropertySelector, handler: @escaping @MainActor () -> Void) in
            try? PropertyListener(.system, selector, handler: handler)
        }

        refreshDevices()
        defaultOutputChanged()

        // Флаг «сейчас играет» у процессов меняется без отдельного уведомления о списке.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshProcesses() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Убирает все перехваты, чтобы приложения снова звучали напрямую.
    func shutdown() {
        timer?.invalidate()
        timer = nil
        pendingRemovals.values.forEach { $0.cancel() }
        pendingRemovals.removeAll()
        taps.values.forEach { $0.invalidate() }
        taps.removeAll()
        // Даём перехватам сняться до выхода; если что-то зависло, система уберёт их сама.
        ProcessTap.drain(timeout: 1)
    }

    // MARK: Действия из интерфейса

    func setVolume(_ key: String, _ volume: Double) {
        update(key) { $0.volume = min(max(volume, 0), 1) }
    }

    func toggleMute(_ key: String) {
        update(key) { $0.muted.toggle() }
    }

    func setMasterVolume(_ volume: Double) {
        let id = defaultOutputID
        do {
            try AudioDevices.setVolume(id, Float(volume))
            masterVolume = volume
            if masterMuted, volume > 0, canMuteMaster {
                try AudioDevices.setMuted(id, false)
                masterMuted = false
            }
        } catch {
            errorMessage = "Не удалось изменить громкость: \(error.localizedDescription)"
        }
    }

    func setMasterMuted(_ muted: Bool) {
        do {
            try AudioDevices.setMuted(defaultOutputID, muted)
            masterMuted = muted
        } catch {
            errorMessage = "Не удалось выключить звук: \(error.localizedDescription)"
        }
    }

    func selectOutput(_ id: AudioObjectID) {
        guard id != defaultOutputID else { return }
        do {
            try AudioDevices.setDefaultOutput(id)
        } catch {
            errorMessage = "Не удалось выбрать устройство: \(error.localizedDescription)"
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = "Автозапуск: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Настройки приложений

    private func update(_ key: String, _ change: (inout AppSetting) -> Void) {
        var setting = settings[key] ?? AppSetting()
        change(&setting)
        settings[key] = setting.isDefault ? nil : setting
        saveSettings()
        failures[key] = nil
        apply(key)
        if let index = apps.firstIndex(where: { $0.id == key }) {
            apps[index].volume = setting.volume
            apps[index].muted = setting.muted
        }
    }

    /// Создаёт, обновляет или (с задержкой) убирает перехват для приложения.
    private func apply(_ key: String) {
        let setting = settings[key] ?? AppSetting()

        if setting.isDefault {
            if let tap = taps[key] {
                tap.setGain(1)
                scheduleRemoval(of: key)
            }
            return
        }

        cancelRemoval(of: key)
        if let tap = taps[key] {
            tap.setGain(setting.gain)
            return
        }

        guard let group = groups[key], !group.objects.isEmpty, let outputUID else { return }
        if let failedAt = failures[key], Date().timeIntervalSince(failedAt) < 5 { return }
        let name = group.identity.name
        var created: ProcessTap?
        created = ProcessTap(
            name: name,
            processObjects: group.objects,
            outputUID: outputUID,
            gain: setting.gain
        ) { [weak self] error in
            log.error("Перехват \(key, privacy: .public) не удался: \(error.localizedDescription, privacy: .public)")
            guard let self, let created, self.taps[key] === created else { return }
            self.taps[key] = nil
            self.failures[key] = Date()
            self.errorMessage = "Не удалось перехватить звук «\(name)»: \(error.localizedDescription)"
            self.rebuildRows()
        }
        taps[key] = created
        errorMessage = nil
        log.info("Перехват включён: \(key, privacy: .public), процессов: \(group.objects.count), громкость \(setting.gain)")
    }

    /// Перехват держится ещё немного после возврата на 100%, чтобы не пересоздавать
    /// его, пока ползунок двигают туда-обратно.
    private func scheduleRemoval(of key: String) {
        guard pendingRemovals[key] == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingRemovals[key] = nil
                if (self.settings[key] ?? AppSetting()).isDefault {
                    self.removeTap(key)
                    self.rebuildRows()
                }
            }
        }
        pendingRemovals[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func cancelRemoval(of key: String) {
        pendingRemovals.removeValue(forKey: key)?.cancel()
    }

    private func removeTap(_ key: String) {
        cancelRemoval(of: key)
        if let tap = taps.removeValue(forKey: key) {
            tap.invalidate()
            log.info("Перехват снят: \(key, privacy: .public)")
        }
    }

    // MARK: Процессы

    private func refreshProcesses() {
        let ownPID = getpid()
        let processes = AudioProcesses.list().filter { $0.pid != ownPID }
        resolver.prune(keeping: Set(processes.map(\.pid)))

        var newGroups: [String: AppGroup] = [:]
        for process in processes {
            let identity = resolver.identity(pid: process.pid, bundleID: process.bundleID)
            guard identity.pid != ownPID else { continue }
            newGroups[identity.key, default: AppGroup(identity: identity, objects: [], isPlaying: false)]
                .objects.append(process.objectID)
            if process.isRunningOutput {
                newGroups[identity.key]?.isPlaying = true
            }
        }
        groups = newGroups

        // В списке остаются приложения, которые играли звук и всё ещё запущены.
        seen.formUnion(newGroups.filter { $0.value.isPlaying }.keys)
        seen = seen.filter { newGroups[$0] != nil }

        for (key, tap) in taps {
            guard let group = newGroups[key] else {
                removeTap(key)
                continue
            }
            // У приложения появился или пропал вспомогательный процесс.
            if Set(group.objects) != Set(tap.processObjects) {
                tap.update(processObjects: group.objects) { [weak self, weak tap] error in
                    log.error("Tap \(key, privacy: .public): \(error.localizedDescription, privacy: .public), пересоздаю")
                    guard let self, let tap, self.taps[key] === tap else { return }
                    self.removeTap(key)
                    self.apply(key)
                }
            }
        }

        // Сохранённая громкость применяется сразу, как только приложение открыло аудио.
        for key in newGroups.keys where settings[key] != nil {
            apply(key)
        }

        for (key, tap) in taps {
            let peak = tap.takePeak()
            if peak > 0 { log.debug("Уровень \(key, privacy: .public): \(peak)") }
        }

        rebuildRows()
    }

    private func rebuildRows() {
        let keys = seen.union(taps.keys)
        let rows = keys.compactMap { key -> AppRow? in
            guard let group = groups[key] else { return nil }
            let setting = settings[key] ?? AppSetting()
            return AppRow(
                id: key,
                name: group.identity.name,
                icon: group.identity.icon,
                volume: setting.volume,
                muted: setting.muted,
                isPlaying: group.isPlaying)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        if rows != apps {
            if rows.map(\.id) != apps.map(\.id) {
                log.info("Приложения со звуком: \(rows.map { "\($0.name) [\($0.id)]" }.joined(separator: ", "), privacy: .public)")
            }
            apps = rows
        }
    }

    // MARK: Устройства

    private func refreshDevices() {
        let devices = AudioDevices.outputDevices()
        if devices != outputDevices {
            outputDevices = devices
        }
    }

    private func defaultOutputChanged() {
        let id = (try? AudioDevices.defaultOutput()) ?? .unknown
        let uid = try? AudioDevices.uid(of: id)
        defaultOutputID = id
        deviceListeners = AudioDevices.listenVolume(id) { [weak self] in self?.refreshMaster() }
        refreshMaster()

        guard uid != outputUID else { return }
        outputUID = uid

        // Перехваты привязаны к устройству вывода — пересоздаём их для нового.
        let keys = Array(taps.keys)
        keys.forEach(removeTap)
        failures.removeAll()
        keys.forEach(apply)
        refreshProcesses()
    }

    private func refreshMaster() {
        let id = defaultOutputID
        canSetMasterVolume = AudioDevices.canSetVolume(id)
        canMuteMaster = AudioDevices.canMute(id)
        masterVolume = Double(AudioDevices.volume(of: id) ?? 1)
        masterMuted = AudioDevices.isMuted(id)
    }

    // MARK: Хранение

    private func loadSettings() {
        guard let data = UserDefaults.standard.data(forKey: Self.settingsKey),
              let decoded = try? JSONDecoder().decode([String: AppSetting].self, from: data) else { return }
        settings = decoded.filter { !$0.value.isDefault }
    }

    private func saveSettings() {
        if let data = try? JSONEncoder().encode(settings) {
            UserDefaults.standard.set(data, forKey: Self.settingsKey)
        }
    }
}
