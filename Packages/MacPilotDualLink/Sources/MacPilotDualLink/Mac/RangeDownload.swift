#if os(macOS)
import CDualLinkCurl
import Foundation
import Darwin

public enum DownloadPath: String, Sendable { case mac, both }

public struct DownloadProgress: Codable, Sendable {
    public let total, received, resumed, macBytes, phoneBytes: Int64
    public let macSpeed, phoneSpeed: Double
    public let macConnections, phoneConnections, retries: Int
    public let seconds: Double
    public let complete: Bool
}

struct RangeIdentity: Equatable {
    let length: Int64
    let etag: String

    static func parse(_ head: String, start: Int64, end: Int64) throws -> Self {
        var fields = [String:String]()
        let invalid = LabFailure("服务器未返回匹配的分段和强 ETag，请更换支持 Range 的直链。")
        for line in head.components(separatedBy: "\r\n").dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else { throw invalid }
            let name = line[..<colon].lowercased()
            if !["content-range","content-length","content-encoding","etag"].contains(name) { continue }
            guard fields[name] == nil else { throw invalid }
            fields[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let prefix = "bytes \(start)-\(end)/"
        guard start >= 0, end >= start,
              let range = fields["content-range"], range.hasPrefix(prefix),
              let length = Int64(range.dropFirst(prefix.count)), length > end,
              range == prefix + String(length),
              fields["content-length"].map({ $0 == String(end - start + 1) }) ?? true,
              fields["content-encoding"]?.lowercased() ?? "identity" == "identity",
              let tag = fields["etag"], (2...1024).contains(tag.utf8.count),
              tag.first == "\"", tag.last == "\"",
              tag.utf8.dropFirst().dropLast().allSatisfy({ $0 >= 33 && $0 <= 126 && $0 != 34 })
        else { throw invalid }
        return Self(length: length, etag: tag)
    }
}

// Keep a sample on each live path. Only reassign a connection between requests.
struct RangePlan {
    let limit: Int
    var mac: Int
    private var previousDirection = 0
    init(_ limit: Int, both: Bool) {
        self.limit = limit
        mac = both ? (limit + 1) / 2 : limit
    }
    mutating func adjust(macRate: Double, phoneRate: Double, activeMac: Int, activePhone: Int) {
        guard limit > 2, activeMac > 0, activePhone > 0, macRate + phoneRate > 0 else { return }
        let a = macRate / Double(activeMac), b = phoneRate / Double(activePhone)
        let floor = max(1, limit / 4)
        let ideal = min(limit - floor, max(floor, Int((Double(limit) * a / (a + b)).rounded())))
        // A one-slot shift caused by a short burst should not churn a warm TLS session.
        let direction = (ideal - mac).signum()
        if direction != 0 && (abs(ideal - mac) >= 2 || direction == previousDirection) {
            mac += direction
            previousDirection = 0
        } else {
            previousDirection = direction
        }
    }
}

private func clockNow() -> Double { ProcessInfo.processInfo.systemUptime }

private final class RangeMeter: @unchecked Sendable {
    let lock = NSLock()
    private var counts: [Int64] = [0,0]
    private var stopped = false
    func stop() { lock.withLock { stopped = true } }
    var cancelled: Bool { lock.withLock { stopped } }
    var snapshot: [Int64] { lock.withLock { counts } }
    func observe(_ delta: Int64, lane: Int) -> Int32 {
        lock.withLock {
            counts[lane] += max(0, delta)
            return stopped ? 1 : 0
        }
    }
}

private final class TransferCounter {
    let meter: RangeMeter
    let lane: Int
    var last: Int64 = 0
    init(_ meter: RangeMeter, _ lane: Int) { self.meter = meter; self.lane = lane }
}

private struct RetryRange: LocalizedError {
    let status: Int32
    var errorDescription: String? { "分片请求失败（\(status)），已完成的分片可续传。" }
}

private final class RangeConnection: @unchecked Sendable {
    let lane: Int
    let port: UInt16
    let handle: UnsafeMutableRawPointer

    init(lane: Int, port: UInt16) throws {
        guard let raw = rc_open() else { throw LabFailure("无法创建 HTTPS 连接") }
        handle = raw
        self.lane = lane
        self.port = port
    }
    deinit { rc_close(handle) }

    func fetch(_ source: URL, offset: Int64, size: Int, expected: RangeIdentity?,
               meter: RangeMeter) throws -> (Data, RangeIdentity) {
        var body = Data(count: size)
        var header = [CChar](repeating: 0, count: 32768)
        let counter = TransferCounter(meter, lane)
        let end = offset + Int64(size) - 1
        let result = withExtendedLifetime(counter) {
            body.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                rc_get(handle, source.absoluteString, port, offset, end, expected?.etag ?? "",
                       bytes.bindMemory(to: UInt8.self).baseAddress, size, &header, 32768,
                       Unmanaged.passUnretained(counter).toOpaque()) { pointer, value in
                    guard let pointer else { return 1 }
                    let counter = Unmanaged<TransferCounter>.fromOpaque(pointer).takeUnretainedValue()
                    let delta = value - counter.last
                    counter.last = value
                    return counter.meter.observe(delta, lane: counter.lane)
                }
            }
        }
        if meter.cancelled { throw CancellationError() }
        if result < 0 || result == 408 || result >= 500 { throw RetryRange(status: result) }
        guard result == 206 else {
            throw LabFailure("下载返回 HTTP \(result)。需要支持 Range 的直链，文件版本不得变化。")
        }
        let identity = try RangeIdentity.parse(String(cString: header), start: offset, end: end)
        if let expected, identity != expected { throw LabFailure("远端文件版本已变化，已停止合并。请另选保存位置。") }
        return (body, identity)
    }
}

private struct RangeReply {
    let index: Int
    let connection: RangeConnection
    let result: Result<Data, Error>
}

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items = [RangeReply]()
    let available = DispatchSemaphore(value: 0)
    func put(_ reply: RangeReply) {
        lock.withLock { items.append(reply) }
        available.signal()
    }
    func take() -> RangeReply? {
        guard available.wait(timeout: .now() + .milliseconds(200)) == .success else { return nil }
        return lock.withLock { items.removeFirst() }
    }
}

enum RangeDownload {
    static func run(source: URL, destination: URL, mode: DownloadPath, code: String, connections: Int,
                    update: @escaping @Sendable (DownloadProgress) -> Void) async throws -> DownloadProgress {
        let meter = RangeMeter()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try transfer(source, destination, mode, code, connections, meter, update)
                    })
                }
            }
        } onCancel: { meter.stop() }
    }

    private static func transfer(_ source: URL, _ destination: URL, _ mode: DownloadPath, _ code: String,
                                 _ limit: Int, _ meter: RangeMeter,
                                 _ update: @escaping @Sendable (DownloadProgress) -> Void) throws -> DownloadProgress {
        let start = clockNow()
        guard source.scheme == "https", source.user == nil, source.password == nil,
              source.fragment == nil, source.port == nil || source.port == 443,
              let host = source.host?.lowercased(), (2...16).contains(limit) else { throw LabFailure("需要公网 HTTPS 443 直链和 2 到 16 条连接。") }
        guard !meter.cancelled else { throw CancellationError() }
        let ip = try PublicIPv4.resolve(host)
        guard !meter.cancelled else { throw CancellationError() }
        let bridges = [HTTPSBridge(), HTTPSBridge()]
        let workers = DispatchGroup()
        defer {
            meter.stop()
            bridges.forEach { $0.stop() }
            workers.wait()
        }
        if mode == .both { try USBTransport.checkSession(code: code, cancelled: { meter.cancelled }) }
        let ports = try (0..<(mode == .both ? 2 : 1)).map { lane in
            guard !meter.cancelled else { throw CancellationError() }
            return try bridges[lane].startDownload(host: host, ip: ip, phone: lane == 1, code: code)
        }
        var idle: [[RangeConnection]] = [[try RangeConnection(lane: 0, port: ports[0])], []]
        let (_, identity) = try idle[0][0].fetch(source, offset: 0, size: 1, expected: nil, meter: meter)
        let length = identity.length
        let block = length < 100_000_000 ? 524288 : (length < 1_000_000_000 ? 1048576 : 4194304)
        guard length <= 1_099_511_627_776 else { throw LabFailure("仅支持不超过 1 TiB 的文件。") }
        let store = try DownloadStore(destination: destination, source: source, length: length,
                                      etag: identity.etag, chunkSize: block, cancelled: { meter.cancelled })
        let count = (Int(length) + block - 1) / block
        func size(_ i: Int) -> Int { min(block, Int(length) - i * block) }
        let resumed = store.completed.reduce(Int64(0)) { $0 + Int64(size($1)) }
        var pending = (0..<count).reversed().filter { !store.completed.contains($0) }
        var plan = RangePlan(limit, both: mode == .both)
        var active = [0,0], accepted: [Int64] = [0,0], rates = [0.0,0.0]
        var previous = meter.snapshot
        var lastSample = clockNow(), lastPublish = lastSample
        var failures = [Int:Int](), retryCount = 0
        var offlineUntil = [0.0,0.0]
        let replies = ReplyBox()

        func progress(_ complete: Bool = false) -> DownloadProgress {
            DownloadProgress(total: length, received: resumed + accepted[0] + accepted[1], resumed: resumed,
                             macBytes: accepted[0], phoneBytes: accepted[1],
                             macSpeed: rates[0] / 1e6, phoneSpeed: rates[1] / 1e6,
                             macConnections: active[0], phoneConnections: active[1], retries: retryCount,
                             seconds: clockNow() - start, complete: complete)
        }
        update(progress())
        while !pending.isEmpty || active[0] + active[1] > 0 {
            if meter.cancelled { throw CancellationError() }
            let now = clockNow()
            let elapsed = now - lastSample
            if elapsed >= 0.65 {
                let current = meter.snapshot
                for lane in 0...1 {
                    let sample = Double(current[lane] - previous[lane]) / elapsed
                    rates[lane] = rates[lane] == 0 ? sample : 0.45 * rates[lane] + 0.55 * sample
                }
                previous = current
                lastSample = now
                if !pending.isEmpty && now - start > 1.2 {
                    plan.adjust(macRate: rates[0], phoneRate: rates[1], activeMac: active[0], activePhone: active[1])
                }
            }
            let macSlots = mode == .mac || offlineUntil[1] > now ? limit : (offlineUntil[0] > now ? 0 : plan.mac)
            let targets = [macSlots, limit - macSlots]
            // Drop retired sockets before opening replacements. Never cancel an in-flight range to rebalance.
            for lane in ports.indices {
                while !idle[lane].isEmpty && idle[lane].count + active[lane] > targets[lane] {
                    idle[lane].removeLast()
                }
            }
            while !pending.isEmpty && active[0] + active[1] < limit {
                let lane: Int
                if active[1] >= targets[1] { lane = 0 }
                else if active[0] >= targets[0] { lane = 1 }
                else { lane = active[0] * targets[1] <= active[1] * targets[0] ? 0 : 1 }
                let index = pending.removeLast()
                let connection = try idle[lane].popLast() ?? RangeConnection(lane: lane, port: ports[lane])
                active[lane] += 1
                let bytes = size(index)
                DispatchQueue.global(qos: .userInitiated).async(group: workers) {
                    let result = Result { try connection.fetch(source, offset: Int64(index * block),
                                                               size: bytes, expected: identity, meter: meter).0 }
                    replies.put(RangeReply(index: index, connection: connection, result: result))
                }
            }
            if now - lastPublish >= 0.35 { update(progress()); lastPublish = now }
            guard let reply = replies.take() else { continue }
            let lane = reply.connection.lane
            active[lane] -= 1
            if meter.cancelled { throw CancellationError() }
            switch reply.result {
            case .success(let bytes):
                try store.commit(index: reply.index, data: bytes)
                idle[lane].append(reply.connection)
                accepted[lane] += Int64(bytes.count)
            case .failure(let error):
                failures[reply.index, default: 0] += 1
                guard error is RetryRange, failures[reply.index, default: 0] <= 3 else { throw error }
                retryCount += 1
                offlineUntil[lane] = clockNow() + 4
                pending.append(reply.index)
            }
        }
        guard !meter.cancelled else { throw CancellationError() }
        try store.finish()
        return progress(true)
    }
}
#endif
