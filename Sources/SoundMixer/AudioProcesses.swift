import AppKit
import CoreAudio
import Darwin
import UniformTypeIdentifiers

/// Процесс, который Core Audio знает как клиента (он открывал аудио).
struct AudioProcess {
    let objectID: AudioObjectID
    let pid: pid_t
    let bundleID: String?
    let isRunningOutput: Bool
}

enum AudioProcesses {
    static func list() -> [AudioProcess] {
        let ids = (try? AudioObjectID.system.readArray(
            kAudioHardwarePropertyProcessObjectList, initial: AudioObjectID.unknown)) ?? []
        return ids.compactMap { id in
            guard let pid = try? id.read(kAudioProcessPropertyPID, initial: pid_t(-1)), pid > 0 else { return nil }
            let bundleID = try? id.readString(kAudioProcessPropertyBundleID)
            let running = (try? id.read(kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))) ?? 0
            return AudioProcess(
                objectID: id,
                pid: pid,
                bundleID: (bundleID?.isEmpty ?? true) ? nil : bundleID,
                isRunningOutput: running != 0)
        }
    }
}

/// Приложение, к которому относится аудиопроцесс (вспомогательные процессы
/// браузеров и WebKit объединяются с основным приложением).
struct AppIdentity {
    let key: String
    let name: String
    let icon: NSImage
    let pid: pid_t
}

@MainActor
final class AppResolver {
    private var cache: [pid_t: AppIdentity] = [:]

    func identity(pid: pid_t, bundleID: String?) -> AppIdentity {
        if let cached = cache[pid] { return cached }
        let identity = resolve(pid: pid, bundleID: bundleID)
        cache[pid] = identity
        return identity
    }

    func prune(keeping pids: Set<pid_t>) {
        cache = cache.filter { pids.contains($0.key) }
    }

    private func resolve(pid: pid_t, bundleID: String?) -> AppIdentity {
        var candidates: [pid_t] = []
        if let responsible = responsiblePID(for: pid), responsible > 1, responsible != pid {
            candidates.append(responsible)
        }
        candidates.append(pid)
        var current = pid
        for _ in 0..<6 {
            guard let parent = parentPID(of: current) else { break }
            candidates.append(parent)
            current = parent
        }

        let apps = candidates.compactMap { NSRunningApplication(processIdentifier: $0) }
        if let app = apps.first(where: { $0.activationPolicy == .regular }) ?? apps.first {
            let key = app.bundleIdentifier ?? "pid:\(app.processIdentifier)"
            let name = app.localizedName ?? app.bundleIdentifier ?? "PID \(app.processIdentifier)"
            return AppIdentity(key: key, name: name, icon: app.icon ?? Self.genericIcon, pid: app.processIdentifier)
        }

        let name = processName(pid) ?? bundleID ?? "PID \(pid)"
        return AppIdentity(key: bundleID ?? "pid:\(pid)", name: name, icon: Self.genericIcon, pid: pid)
    }

    private static let genericIcon = NSWorkspace.shared.icon(for: .applicationBundle)
}

// MARK: - Поиск «ответственного» процесса

private typealias ResponsibilityFunction = @convention(c) (pid_t) -> pid_t

/// Системная функция, которой TCC сопоставляет XPC-сервисы и helper-процессы с приложением.
/// Она не объявлена в публичных заголовках, поэтому берём её через dlsym и
/// при её отсутствии просто идём по родительским процессам.
private let responsibilityFunction: ResponsibilityFunction? = {
    let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
    guard let symbol = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid") else { return nil }
    return unsafeBitCast(symbol, to: ResponsibilityFunction.self)
}()

private func responsiblePID(for pid: pid_t) -> pid_t? {
    guard let function = responsibilityFunction else { return nil }
    let result = function(pid)
    return result > 0 ? result : nil
}

private func parentPID(of pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
    let parent = info.kp_eproc.e_ppid
    return parent > 1 ? parent : nil
}

private func processName(_ pid: pid_t) -> String? {
    var buffer = [CChar](repeating: 0, count: 256)
    guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return String(cString: buffer)
}
