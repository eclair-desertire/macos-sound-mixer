import AudioToolbox
import CoreAudio

struct OutputDevice: Identifiable, Hashable {
    let id: AudioObjectID
    let uid: String
    let name: String
}

/// Устройства вывода и их общая (системная) громкость.
enum AudioDevices {
    private static let volumeSelector = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    private static let output = kAudioObjectPropertyScopeOutput

    static func defaultOutput() throws -> AudioObjectID {
        try AudioObjectID.system.read(kAudioHardwarePropertyDefaultOutputDevice, initial: AudioObjectID.unknown)
    }

    static func setDefaultOutput(_ id: AudioObjectID) throws {
        try AudioObjectID.system.write(kAudioHardwarePropertyDefaultOutputDevice, value: id)
    }

    static func uid(of id: AudioObjectID) throws -> String {
        try id.readString(kAudioDevicePropertyDeviceUID)
    }

    static func name(of id: AudioObjectID) -> String {
        (try? id.readString(kAudioObjectPropertyName)) ?? "Устройство \(id)"
    }

    static func outputDevices() -> [OutputDevice] {
        let ids = (try? AudioObjectID.system.readArray(kAudioHardwarePropertyDevices, initial: AudioObjectID.unknown)) ?? []
        return ids.compactMap { id in
            guard id.dataSize(kAudioDevicePropertyStreams, scope: output) > 0,
                  let uid = try? uid(of: id),
                  !uid.hasPrefix(ProcessTap.aggregateUIDPrefix) else { return nil }
            if (try? id.read(kAudioDevicePropertyIsHidden, initial: UInt32(0))) == 1 { return nil }
            return OutputDevice(id: id, uid: uid, name: name(of: id))
        }
    }

    // MARK: Общая громкость

    static func volume(of id: AudioObjectID) -> Float? {
        guard id.has(volumeSelector, scope: output) else { return nil }
        return try? id.read(volumeSelector, scope: output, initial: Float32(0))
    }

    static func canSetVolume(_ id: AudioObjectID) -> Bool {
        id.isSettable(volumeSelector, scope: output)
    }

    static func setVolume(_ id: AudioObjectID, _ value: Float) throws {
        try id.write(volumeSelector, scope: output, value: Float32(min(max(value, 0), 1)))
    }

    static func isMuted(_ id: AudioObjectID) -> Bool {
        (try? id.read(kAudioDevicePropertyMute, scope: output, initial: UInt32(0))) == 1
    }

    static func canMute(_ id: AudioObjectID) -> Bool {
        id.isSettable(kAudioDevicePropertyMute, scope: output)
    }

    static func setMuted(_ id: AudioObjectID, _ muted: Bool) throws {
        try id.write(kAudioDevicePropertyMute, scope: output, value: UInt32(muted ? 1 : 0))
    }

    static func listenVolume(_ id: AudioObjectID, handler: @escaping @MainActor () -> Void) -> [PropertyListener] {
        [volumeSelector, kAudioDevicePropertyMute].compactMap {
            try? PropertyListener(id, $0, scope: output, handler: handler)
        }
    }
}
