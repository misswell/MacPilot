#if os(macOS)
import Foundation
import SystemConfiguration
import Darwin

// Only the HTTPS proxy of one unambiguously identified Wi-Fi service is changed.
// The journal is deliberately retained whenever the observed state is ambiguous.
enum SystemProxy {
    private static let host = "127.0.0.1"
    private static let port = 39891
    private static let manager = FileManager.default
    private static let ownershipToken = OwnershipToken()

    private final class OwnershipToken: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UUID?
        func set(_ token: UUID) { lock.lock(); value = token; lock.unlock() }
        func matches(_ token: UUID) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return value == token
        }
    }

    struct Proxy: Codable, Equatable {
        let enabled: Bool
        let host: String
        let port: Int
    }

    private struct Journal: Codable {
        let version: Int
        let ownerPID: Int32
        let token: UUID
        let serviceID: String
        let serviceName: String
        let original: Proxy
        var restoring: Bool
    }

    private struct Service {
        let id: String
        let name: String
    }

    private static var directory: URL {
        manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacPilotDualLink", isDirectory: true)
    }
    private static var journalURL: URL { directory.appendingPathComponent("https-proxy-recovery.json") }
    private static var lockURL: URL { directory.appendingPathComponent("https-proxy-recovery.lock") }
    private static var temporary: Proxy { Proxy(enabled: true, host: host, port: port) }

    static var recoveryNeeded: Bool { manager.fileExists(atPath: journalURL.path) }

    // A point-in-time observation of system defaults, not proof of app traffic or speed.
    static func ownership() async -> Bool {
        await Task.detached { ownershipSnapshot() }.value
    }

    static func enable() async throws {
        do { try await Task.detached { try enableSync() }.value }
        catch let failure as LabFailure { throw failure }
        catch { throw LabFailure("HTTPS 代理切换失败，恢复记录可能需要检查") }
    }

    static func restore() async throws {
        do { try await Task.detached { try restoreSync() }.value }
        catch let failure as LabFailure { throw failure }
        catch { throw LabFailure("HTTPS 代理恢复失败，恢复记录已保留") }
    }

    // Called by the app entry point only for --macpilot-dual-link-watch <parent-pid>.
    // The ready line is consumed by enable() before it touches network settings.
    static func watch(parent: Int32) {
        guard parent > 1, let journal = try? loadJournal(), journal.ownerPID == parent else { return }
        let exited = DispatchSemaphore(value: 0)
        let source = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit,
                                                       queue: DispatchQueue.global())
        source.setEventHandler { exited.signal() }
        source.resume()
        guard getppid() == parent else {
            source.cancel()
            try? restoreSync(owner: parent, token: journal.token)
            return
        }
        FileHandle.standardOutput.write(Data("READY\n".utf8))
        // Close the registration race if the parent died before the event was observed.
        while getppid() == parent {
            if exited.wait(timeout: .now() + 2) == .success { break }
            guard let current = try? loadJournal(), current.ownerPID == parent,
                  current.token == journal.token else { source.cancel(); return }
        }
        source.cancel()
        try? restoreSync(owner: parent, token: journal.token)
    }

    private static func enableSync() throws {
        try withLock {
            guard !recoveryNeeded else { throw LabFailure("存在待恢复的 HTTPS 代理记录，请先恢复") }
            let service = try wifiService()
            let original = try readProxy(service)
            guard original != temporary else { throw LabFailure("HTTPS 代理已指向双路网络端口，无法确定原设置") }
            guard validOriginal(original) else {
                throw LabFailure("当前 HTTPS 代理地址或端口无法安全恢复")
            }
            let journal = Journal(version: 1, ownerPID: getpid(), token: UUID(), serviceID: service.id,
                                  serviceName: service.name, original: original, restoring: false)
            try save(journal)
            do {
                try startWatcher()
            } catch {
                // No network change has been attempted yet.
                try? manager.removeItem(at: journalURL)
                throw error
            }
            guard try checkedService(journal).id == service.id, try readProxy(service) == original else {
                throw LabFailure("HTTPS 代理在切换前已变化，保留恢复记录")
            }
            do {
                try command(["-setsecurewebproxy", service.name, host, String(port)])
                guard try readProxy(checkedService(journal)) == temporary else {
                    throw LabFailure("无法确认 HTTPS 代理已切换，保留恢复记录")
                }
                ownershipToken.set(journal.token)
            } catch {
                // The command can fail after changing settings; never discard the journal here.
                throw LabFailure("HTTPS 代理切换失败或权限不足；恢复记录已保留，请尝试恢复")
            }
        }
    }

    private static func restoreSync(owner: Int32? = nil, token: UUID? = nil) throws {
        try withLock {
            guard recoveryNeeded else { return }
            var journal = try loadJournal()
            if let owner, let token {
                guard journal.ownerPID == owner, journal.token == token else { return }
            } else if journal.ownerPID != getpid() && (kill(journal.ownerPID, 0) == 0 || errno == EPERM) {
                throw LabFailure("另一个进程仍在使用 HTTPS 代理，未恢复")
            }
            let service = try checkedService(journal)
            var current = try readProxy(service)
            let decision = recoveryDecision(current: current, original: journal.original, restoring: journal.restoring)
            if decision == .alreadyRestored {
                try manager.removeItem(at: journalURL)
                return
            }
            let originalEnabled = Proxy(enabled: true, host: journal.original.host, port: journal.original.port)
            if decision == .finishDisabling {
                try command(["-setsecurewebproxystate", service.name, "off"])
                current = try readProxy(checkedService(journal))
            } else {
                guard decision == .restoreTemporary else {
                    throw LabFailure("HTTPS 代理已被修改，未覆盖；恢复记录已保留")
                }
                journal.restoring = true
                try save(journal)
                guard try readProxy(checkedService(journal)) == temporary else {
                    throw LabFailure("HTTPS 代理在恢复前已变化，恢复记录已保留")
                }
                if journal.original.host.isEmpty {
                    // networksetup cannot reliably remove an existing stored host; retain it disabled.
                    try command(["-setsecurewebproxystate", service.name, "off"])
                    current = try readProxy(checkedService(journal))
                    guard current == Proxy(enabled: false, host: host, port: port) else {
                        throw LabFailure("无法确认 HTTPS 代理已关闭，恢复记录已保留")
                    }
                    try manager.removeItem(at: journalURL)
                    return
                }
                try command(["-setsecurewebproxy", service.name, journal.original.host, String(journal.original.port)])
                current = try readProxy(checkedService(journal))
                guard current == originalEnabled else {
                    throw LabFailure("无法确认原 HTTPS 代理地址，恢复记录已保留")
                }
                if !journal.original.enabled {
                    try command(["-setsecurewebproxystate", service.name, "off"])
                    current = try readProxy(checkedService(journal))
                }
            }
            guard current == journal.original else { throw LabFailure("无法确认 HTTPS 代理已恢复，恢复记录已保留") }
            try manager.removeItem(at: journalURL)
        }
    }

    private static func startWatcher() throws {
        guard let executable = Bundle.main.executableURL else { throw LabFailure("无法启动 HTTPS 代理恢复守护进程") }
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["--macpilot-dual-link-watch", String(getpid())]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw LabFailure("无法启动 HTTPS 代理恢复守护进程") }
        let ready = DispatchSemaphore(value: 0)
        let result = WatcherReply()
        DispatchQueue.global().async {
            let data = output.fileHandleForReading.availableData
            result.set(data == Data("READY\n".utf8))
            ready.signal()
        }
        guard ready.wait(timeout: .now() + 5) == .success, result.get(), process.isRunning else {
            if process.isRunning { process.terminate() }
            throw LabFailure("HTTPS 代理恢复守护进程未就绪")
        }
    }

    private final class WatcherReply: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
        func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    private static func withLock<T>(_ body: () throws -> T) throws -> T {
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        } catch { throw LabFailure("无法创建 HTTPS 代理恢复目录") }
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else { throw LabFailure("无法打开 HTTPS 代理恢复锁") }
        defer { close(fd) }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw LabFailure("无法保护 HTTPS 代理恢复锁") }
        guard flock(fd, LOCK_EX) == 0 else { throw LabFailure("无法锁定 HTTPS 代理恢复记录") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    private static func save(_ journal: Journal) throws {
        do {
            let data = try JSONEncoder().encode(journal)
            try data.write(to: journalURL, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journalURL.path)
        } catch { throw LabFailure("无法保存 HTTPS 代理恢复记录") }
    }

    private static func loadJournal() throws -> Journal {
        let journal: Journal
        do { journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL)) }
        catch { throw LabFailure("HTTPS 代理恢复记录损坏，请手动检查网络设置") }
        guard journal.version == 1, journal.ownerPID > 1,
              !journal.serviceID.isEmpty, validServiceName(journal.serviceName),
              validOriginal(journal.original) else {
            throw LabFailure("HTTPS 代理恢复记录无效，请手动检查网络设置")
        }
        return journal
    }

    private static func ownershipSnapshot() -> Bool {
        guard let journal = try? loadJournal() else { return false }
        guard journal.ownerPID == getpid(), ownershipToken.matches(journal.token), !journal.restoring else {
            return false
        }
        guard let prefs = SCPreferencesCreate(nil, "MacPilotDualLink ownership" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(prefs),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService] else {
            return false
        }
        let wifi = services.filter { service in
            guard SCNetworkServiceGetEnabled(service), let interface = SCNetworkServiceGetInterface(service) else { return false }
            return SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeIEEE80211
        }
        guard wifi.count == 1, let service = wifi.first,
              let id = SCNetworkServiceGetServiceID(service) as String?,
              let name = SCNetworkServiceGetName(service) as String? else {
            return false
        }
        guard id == journal.serviceID, name == journal.serviceName else {
            return false
        }
        guard let proto = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies),
              SCNetworkProtocolGetEnabled(proto),
              let settings = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] else {
            return false
        }
        guard let configuredAuto = automaticProxyState(settings) else { return false }
        guard !configuredAuto else { return false }
        guard let configured = httpsProxyState(settings) else { return false }
        guard configured == temporary else { return false }
        // Authentication metadata must not silently turn the temporary endpoint into a different configuration.
        for (key, value) in settings where key.lowercased().hasPrefix("https") {
            let key = key.lowercased()
            if key.contains("user") || key.contains("password") || key.contains("auth") {
                if let number = value as? NSNumber, number.intValue == 0 { continue }
                if let string = value as? String, string.isEmpty { continue }
                return false
            }
        }
        guard let store = SCDynamicStoreCreate(nil, "MacPilotDualLink ownership" as CFString, nil, nil),
              let primary = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let primaryID = primary["PrimaryService"] as? String else {
            return false
        }
        guard primaryID == id else { return false }
        guard let effective = SCDynamicStoreCopyProxies(store) as? [String: Any],
              let effectiveAuto = automaticProxyState(effective),
              let actual = httpsProxyState(effective) else {
            return false
        }
        guard !effectiveAuto, actual == temporary else { return false }
        guard let latest = try? loadJournal(), latest.ownerPID == journal.ownerPID,
              latest.token == journal.token, !latest.restoring, ownershipToken.matches(latest.token) else {
            return false
        }
        return true
    }

    private static func automaticProxyState(_ values: [String: Any]) -> Bool? {
        var enabled = false
        for key in ["ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
            guard let value = values[key] else { continue }
            guard let number = value as? NSNumber, number.intValue == 0 || number.intValue == 1 else { return nil }
            enabled = enabled || number.intValue == 1
        }
        return enabled
    }

    private static func httpsProxyState(_ values: [String: Any]) -> Proxy? {
        guard let raw = values["HTTPSEnable"] else { return Proxy(enabled: false, host: "", port: 0) }
        guard let number = raw as? NSNumber,
              number.intValue == 0 || number.intValue == 1 else { return nil }
        if number.intValue == 0 { return Proxy(enabled: false, host: "", port: 0) }
        guard let address = values["HTTPSProxy"] as? String,
              let number = values["HTTPSPort"] as? NSNumber,
              (1...65535).contains(number.intValue) else { return nil }
        return Proxy(enabled: true, host: address, port: number.intValue)
    }

    private static func wifiService() throws -> Service {
        guard let preferences = SCPreferencesCreate(nil, "MacPilotDualLink" as CFString, nil),
              let set = SCNetworkSetCopyCurrent(preferences),
              let services = SCNetworkSetCopyServices(set) as? [SCNetworkService],
              let all = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else {
            throw LabFailure("无法读取当前网络服务")
        }
        let wifi = services.filter {
            guard SCNetworkServiceGetEnabled($0), let interface = SCNetworkServiceGetInterface($0) else { return false }
            return SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeIEEE80211
        }
        guard wifi.count == 1, let item = wifi.first,
              let id = SCNetworkServiceGetServiceID(item) as String?,
              let name = SCNetworkServiceGetName(item) as String?, validServiceName(name),
              all.filter({ (SCNetworkServiceGetName($0) as String?) == name }).count == 1 else {
            throw LabFailure("无法唯一确定当前 Wi-Fi 服务")
        }
        if let proto = SCNetworkServiceCopyProtocol(item, kSCNetworkProtocolTypeProxies),
           let config = SCNetworkProtocolGetConfiguration(proto) as? [String: Any] {
            for key in ["ProxyAutoConfigEnable", "ProxyAutoDiscoveryEnable"] {
                if let value = config[key], (value as? NSNumber)?.intValue != 0 {
                    throw LabFailure("自动代理配置或发现已启用，无法安全切换")
                }
            }
            // Reject any stored HTTPS authentication metadata, including unknown variants.
            for (key, value) in config where key.lowercased().hasPrefix("https") {
                let lower = key.lowercased()
                if lower.contains("user") || lower.contains("password") || lower.contains("auth") {
                    if let number = value as? NSNumber, number.intValue == 0 { continue }
                    if let string = value as? String, string.isEmpty { continue }
                    throw LabFailure("HTTPS 代理包含认证信息，无法安全切换")
                }
            }
        }
        return Service(id: id, name: name)
    }

    private static func checkedService(_ journal: Journal) throws -> Service {
        let current = try wifiService()
        guard current.id == journal.serviceID, current.name == journal.serviceName else {
            throw LabFailure("Wi-Fi 服务已变化，未覆盖代理；恢复记录已保留")
        }
        return current
    }

    private static func readProxy(_ service: Service) throws -> Proxy {
        let output = try command(["-getsecurewebproxy", service.name])
        return try parseProxy(output)
    }

    // Pure helpers are internal so the XCTest target can exercise them without networksetup.
    static func parseProxy(_ output: String) throws -> Proxy {
        var fields: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard fields[key] == nil else { throw LabFailure("HTTPS 代理状态不明确") }
            fields[key] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let enabled = fields["Enabled"], enabled == "Yes" || enabled == "No",
              let server = fields["Server"], let portString = fields["Port"], let port = Int(portString),
              fields["Authenticated Proxy Enabled"] == "0" else {
            throw LabFailure("无法确认 HTTPS 代理状态或代理启用了认证")
        }
        return Proxy(enabled: enabled == "Yes", host: server, port: port)
    }

    enum RecoveryDecision: Equatable {
        case alreadyRestored, restoreTemporary, finishDisabling, conflict
    }

    static func recoveryDecision(current: Proxy, original: Proxy, restoring: Bool) -> RecoveryDecision {
        if current == original { return .alreadyRestored }
        if restoring && original.host.isEmpty && !original.enabled &&
            current == Proxy(enabled: false, host: host, port: port) { return .alreadyRestored }
        if current == temporary { return .restoreTemporary }
        if restoring && !original.enabled && !original.host.isEmpty &&
            current == Proxy(enabled: true, host: original.host, port: original.port) { return .finishDisabling }
        return .conflict
    }

    private static func validServiceName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && name.unicodeScalars.allSatisfy {
            !CharacterSet.controlCharacters.contains($0)
        }
    }

    private static func validOriginal(_ proxy: Proxy) -> Bool {
        if proxy.host.isEmpty { return !proxy.enabled && proxy.port == 0 }
        guard (1...65535).contains(proxy.port), !proxy.host.hasPrefix("-"), proxy.host.utf8.count <= 253 else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_:[]%")
        return proxy.host.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    @discardableResult
    private static func command(_ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments
        process.environment = ["LANG": "C", "LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw LabFailure("无法运行网络设置工具") }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else {
            throw LabFailure("网络设置操作失败或权限不足")
        }
        return text
    }
}

/// Dispatch before SwiftUI startup. A normal launch never reads the proxy journal.
public enum DualLinkWatchdog {
    public static func runIfRequested() -> Bool {
        let args = CommandLine.arguments
        guard args.dropFirst().first == "--macpilot-dual-link-watch" else { return false }
        guard args.count == 3 else { return true }
        if let parent = Int32(args[2]), parent > 1, parent == getppid() {
            SystemProxy.watch(parent: parent)
        }
        return true
    }
}
#endif
