import Foundation

protocol ProcessMonitorSample: Identifiable, Equatable, Sendable where ID == Int32 {
    var pid: pid_t { get }
    var name: String { get }
    var executablePath: String? { get }
    var startedAt: Date? { get }
}

/// 单个进程的内存采样。数值与活动监视器「内存」列同源，取物理占用（phys footprint）。
struct ProcessMemorySample: ProcessMonitorSample {
    let pid: pid_t
    let name: String
    let executablePath: String?
    let footprintBytes: UInt64
    /// 进程启动时间；读取不到时为 nil。
    let startedAt: Date?

    var id: Int32 { pid }

    var runningDurationInterval: TimeInterval? {
        startedAt.map { max(0, Date().timeIntervalSince($0)) }
    }
}

/// 按软件维度聚合后的内存占用：同一应用的 Helper、XPC、CLI 子进程会合并到一条。
struct AppMemoryUsage: Identifiable, Equatable, Sendable {
    let familyKey: String
    let name: String
    let bundlePath: String?
    let footprintBytes: UInt64
    let processes: [ProcessMemorySample]
    /// 家族内最早启动的进程时间，用于展示该软件的运行时长。
    let earliestStartedAt: Date?

    var id: String { familyKey }
    var processCount: Int { processes.count }

    var runningDurationInterval: TimeInterval? {
        earliestStartedAt.map { max(0, Date().timeIntervalSince($0)) }
    }
}

/// 运行时长的本地化展示：天/小时两档，超过分钟量级向下截断。
enum MemoryDurationFormatter {
    static func string(fromInterval interval: TimeInterval) -> String {
        guard interval > 0 else { return "-" }
        return Duration.seconds(interval)
            .formatted(.units(allowed: [.days, .hours, .minutes], width: .wide, maximumUnitCount: 2))
    }
}

struct AppProcessFamily<Sample: ProcessMonitorSample>: Sendable {
    let familyKey: String
    let name: String
    let bundlePath: String?
    let processes: [Sample]
    let earliestStartedAt: Date?
}

private struct AppProcessFamilyMember<Sample: ProcessMonitorSample> {
    var sample: Sample
    var bundlePath: String?
    var bundleName: String?
}

/// 把分散的进程聚合到「软件」维度的纯逻辑，内存与 CPU 监控共用。
enum AppProcessFamilyGrouper {
    static func group<Sample: ProcessMonitorSample>(_ samples: [Sample]) -> [AppProcessFamily<Sample>] {
        // 第一遍：应用包进程按包名锚定家族，其余进程先收集为独立成员。
        var bundleEntries: [String: (anchor: (path: String, name: String), samples: [Sample])] = [:]
        var standalone: [Sample] = []
        for sample in samples {
            if let path = sample.executablePath, let bundlePath = appBundlePath(ofExecutable: path) {
                let name = displayName(ofBundlePath: bundlePath)
                let key = name.lowercased()
                if bundleEntries[key] == nil {
                    bundleEntries[key] = (anchor: (path: bundlePath, name: name), samples: [])
                }
                bundleEntries[key]?.samples.append(sample)
            } else {
                standalone.append(sample)
            }
        }

        var families: [String: [AppProcessFamilyMember<Sample>]] = [:]
        for (key, entry) in bundleEntries {
            families[key] = entry.samples.map {
                AppProcessFamilyMember(sample: $0, bundlePath: entry.anchor.path, bundleName: entry.anchor.name)
            }
        }

        // 第二遍：独立进程优先按「路径中出现主应用同名目录」归入该应用
        // （如 <App>/runtime/node 这类包外运行时辅助进程），否则按名称家族
        // 归组。系统路径进程不参与该匹配，避免被误并进第三方应用。
        for sample in standalone {
            var matchedAnchor: (path: String, name: String)?
            if let path = sample.executablePath, !isSystemExecutablePath(path) {
                // Split each path once. Probe the existing bundle dictionary at
                // word boundaries instead of splitting it again for every app.
                forEachAppNameCandidate(in: path) { key in
                    guard let anchor = bundleEntries[key]?.anchor,
                          anchor.name.count > (matchedAnchor?.name.count ?? 0) else { return }
                    matchedAnchor = anchor
                }
            }
            if let anchor = matchedAnchor {
                families[anchor.name.lowercased(), default: []].append(
                    AppProcessFamilyMember(sample: sample, bundlePath: anchor.path, bundleName: anchor.name)
                )
            } else {
                let key = familyKey(of: sample)
                families[key, default: []].append(
                    AppProcessFamilyMember(sample: sample, bundlePath: nil, bundleName: nil)
                )
            }
        }

        return families.map { key, members in
            let processes = members
                .map(\.sample)
            let earliestStartedAt = processes.compactMap(\.startedAt).min()
            // 有应用包的成员决定展示名与图标；纯 CLI 家族使用最短的成员名。
            let primaryBundle = members
                .compactMap { member -> (path: String, name: String, bytes: UInt64)? in
                    guard let path = member.bundlePath, let name = member.bundleName else { return nil }
                    return (path, name, 0)
                }
                .max { $0.bytes < $1.bytes }
            if let primaryBundle {
                return AppProcessFamily(
                    familyKey: key,
                    name: primaryBundle.name,
                    bundlePath: primaryBundle.path,
                    processes: processes,
                    earliestStartedAt: earliestStartedAt
                )
            }
            let shortestName = members
                .map(\.sample.name)
                .min { ($0.count, $0) < ($1.count, $1) } ?? key
            return AppProcessFamily(
                familyKey: key,
                name: shortestName,
                bundlePath: nil,
                processes: processes,
                earliestStartedAt: earliestStartedAt
            )
        }
    }

    /// 可执行文件所在的应用包路径。取路径上第一个 `.app` 组件，
    /// 这样 Helper（可能自带嵌套 `.app`）会归入外层主应用。
    static func appBundlePath(ofExecutable path: String) -> String? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count > 1 else { return nil }
        for index in components.indices.dropLast() where components[index].lowercased().hasSuffix(".app") {
            // 首个组件是路径开头的空串，join 后已带前导斜杠
            return components[0...index].joined(separator: "/")
        }
        return nil
    }

    static func displayName(ofBundlePath path: String) -> String {
        let base = (path as NSString).lastPathComponent
        guard base.lowercased().hasSuffix(".app") else { return base }
        return String(base.dropLast(4))
    }

    /// 独立可执行文件按「首个分隔符之前的部分」归入同一家族，
    /// 例如 zcode-cli、zcode-host-local-1 都属于 zcode 家族。
    static func standaloneFamilyPrefix(of name: String) -> String {
        let separators: Set<Character> = ["-", "_", " "]
        if let index = name.firstIndex(where: { separators.contains($0) }) {
            return String(name[..<index]).lowercased()
        }
        return name.lowercased()
    }

    /// 独立进程的路径中出现与主应用同名（或以其加空格/连字符/下划线开头）
    /// 的目录时，视为该应用的附属进程，如 <App>/runtime/node。
    static func pathContainsAppName(_ path: String, appName: String) -> Bool {
        let target = appName.lowercased()
        guard !target.isEmpty else { return false }
        var found = false
        forEachAppNameCandidate(in: path) { if $0 == target { found = true } }
        return found
    }

    private static func forEachAppNameCandidate(in path: String, _ visit: (String) -> Void) {
        for component in path.split(separator: "/") {
            let name = component.lowercased()
            visit(name)
            for index in name.indices where index != name.startIndex {
                switch name[index] {
                case " ", "-", "_": visit(String(name[..<index]))
                default: break
                }
            }
        }
    }

    /// 系统自带进程不参与家族归并，避免把无关系统组件聚到一起。
    static func isSystemExecutablePath(_ path: String) -> Bool {
        path.hasPrefix("/System/") || path.hasPrefix("/usr/")
            || path.hasPrefix("/sbin/") || path.hasPrefix("/private/")
    }

    private static func familyKey<Sample: ProcessMonitorSample>(of sample: Sample) -> String {
        if let path = sample.executablePath, isSystemExecutablePath(path) {
            return sample.name.lowercased()
        }
        return standaloneFamilyPrefix(of: sample.name)
    }
}

/// 内存监控对通用进程家族结果的数值化投影。
enum AppMemoryGrouper {
    static func group(_ samples: [ProcessMemorySample]) -> [AppMemoryUsage] {
        AppProcessFamilyGrouper.group(samples)
            .map { family in
                AppMemoryUsage(
                    familyKey: family.familyKey,
                    name: family.name,
                    bundlePath: family.bundlePath,
                    footprintBytes: family.processes.reduce(0) { $0 + $1.footprintBytes },
                    processes: family.processes.sorted { $0.footprintBytes > $1.footprintBytes },
                    earliestStartedAt: family.earliestStartedAt
                )
            }
            .sorted { $0.footprintBytes > $1.footprintBytes }
    }

    static func appBundlePath(ofExecutable path: String) -> String? {
        AppProcessFamilyGrouper.appBundlePath(ofExecutable: path)
    }

    static func displayName(ofBundlePath path: String) -> String {
        AppProcessFamilyGrouper.displayName(ofBundlePath: path)
    }

    static func standaloneFamilyPrefix(of name: String) -> String {
        AppProcessFamilyGrouper.standaloneFamilyPrefix(of: name)
    }

    static func pathContainsAppName(_ path: String, appName: String) -> Bool {
        AppProcessFamilyGrouper.pathContainsAppName(path, appName: appName)
    }

    static func isSystemExecutablePath(_ path: String) -> Bool {
        AppProcessFamilyGrouper.isSystemExecutablePath(path)
    }
}

enum MemoryByteFormatter {
    // ByteCountFormatter 实例配置后不再修改，仅从主线程读取。
    nonisolated(unsafe) private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return formatter
    }()

    static func string(fromBytes bytes: UInt64) -> String {
        formatter.string(fromByteCount: Int64(clamping: bytes))
    }
}
