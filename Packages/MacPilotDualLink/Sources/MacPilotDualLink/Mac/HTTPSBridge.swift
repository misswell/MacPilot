#if os(macOS)
import Foundation
import Darwin

enum TunnelMode: String { case mac, phone, both }

enum ConnectRequest {
    static func host(_ head: Data) throws -> String {
        guard head.count <= 16384, let text = String(data: head, encoding: .ascii),
              text.hasSuffix("\r\n\r\n"), !text.contains("\0") else { throw LabFailure("请求头无效") }
        let parts = text.components(separatedBy: "\r\n")[0].components(separatedBy: " ")
        guard parts.count == 3, parts[0] == "CONNECT",
              ["HTTP/1.0", "HTTP/1.1"].contains(parts[2]), parts[1].hasSuffix(":443") else {
            throw LabFailure("仅允许 HTTPS CONNECT 443")
        }
        let host = String(parts[1].dropLast(4)).lowercased()
        let labels = host.components(separatedBy: ".")
        guard host.count <= 253, labels.count >= 2, !host.hasSuffix(".local"),
              !host.hasSuffix(".localhost"), labels.allSatisfy({ label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }) else { throw LabFailure("仅支持公网域名和 IPv4") }
        return host
    }
}

public struct PathStats: Codable, Sendable {
    public init() {}
    public internal(set) var active = 0
    public internal(set) var speed = 0.0
    public internal(set) var busy = 0
    public internal(set) var bulk = 0
    public internal(set) var opened = 0
    public internal(set) var up = 0
    public internal(set) var down = 0
}

public struct TunnelStats: Codable, Sendable {
    public init() {}
    public internal(set) var mac = PathStats()
    public internal(set) var phone = PathStats()
    public internal(set) var fallbacks = 0
    public internal(set) var failed = 0
}

// Keep only live, in-memory flow identifiers. Each TLS tunnel stays on one path.
final class TunnelBalance: @unchecked Sendable {
    struct Ticket: Sendable {
        let id: UInt64
        let phone: Bool
    }
    private struct Flow {
        let site: Int
        var phone: Bool
        var lastData: Double
        var down = 0
    }
    private struct Rate {
        var start = 0.0
        var bytes = 0
        var speed = 0.0
        var last = 0.0

        mutating func add(_ n: Int, now: Double) {
            if now - last > 1.5 { start = now; bytes = 0; speed = 0 }
            bytes += n
            last = now
            if now - start >= 0.5 {
                let sample = Double(bytes) / (now - start) / 1e6
                speed = speed == 0 ? sample : 0.6 * sample + 0.4 * speed
                start = now
                bytes = 0
            }
        }
        func current(_ now: Double) -> Double { now - last > 1.5 ? 0 : speed }
    }

    private let lock = NSLock()
    private var stats = TunnelStats()
    private var flows: [UInt64:Flow] = [:]
    private var rates = [Rate(), Rate()]
    private var nextPhone = false
    private var serial: UInt64 = 0
    private var retryAt: Double = 0
    private let threshold = 128 * 1024
    private let time: @Sendable () -> Double

    init(time: @escaping @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }) { self.time = time }

    var snapshot: TunnelStats {
        lock.withLock {
            let now = time()
            var result = stats
            result.mac.speed = rates[0].current(now)
            result.phone.speed = rates[1].current(now)
            for flow in flows.values where flow.down >= threshold && now - flow.lastData <= 1.5 {
                if flow.phone { result.phone.busy += 1 } else { result.mac.busy += 1 }
            }
            return result
        }
    }

    private func choose(site: Int, now: Double) -> Bool {
        guard now >= retryAt else { return false }
        var pending = [0,0], bulk = [0,0], same = [0,0]
        for f in flows.values where now - f.lastData <= 1.5 {
            let lane = f.phone ? 1 : 0
            if f.down >= threshold { bulk[lane] += 1 } else { pending[lane] += 1 }
            if f.site == site { same[lane] += 1 }
        }
        // Give the first concurrent pair at one destination distinct paths.
        if same[0] + same[1] == 1 { return same[0] == 1 }
        // Keep a busy download away from a free path's new work. With traffic
        // on both paths, estimate capacity per live download, damped and bounded
        // so a short burst cannot monopolize subsequent connections.
        var relative = 1.0
        if bulk[0] > 0, bulk[1] > 0 {
            let a = rates[0].current(now), b = rates[1].current(now)
            if a > 0, b > 0 {
                relative = min(1.75, max(0.57, sqrt((b * Double(bulk[0])) / (a * Double(bulk[1])))))
            }
        }
        let mac = Double(2 * bulk[0] + pending[0] + same[0] + 1)
        let phone = Double(2 * bulk[1] + pending[1] + same[1] + 1) / relative
        if abs(mac - phone) < 0.35 { return nextPhone }
        return phone < mac
    }

    func reserve(_ mode: TunnelMode, host: String) -> Ticket {
        lock.withLock {
            let now = time()
            let site = host.hashValue
            let phone = mode == .phone || (mode == .both && choose(site: site, now: now))
            nextPhone = !phone
            serial &+= 1
            flows[serial] = Flow(site: site, phone: phone, lastData: now)
            if phone { stats.phone.active += 1 } else { stats.mac.active += 1 }
            return Ticket(id: serial, phone: phone)
        }
    }
    func fallback(_ ticket: Ticket) {
        lock.withLock {
            guard flows[ticket.id]?.phone == true else { return }
            flows[ticket.id]?.phone = false
            stats.phone.active -= 1
            stats.mac.active += 1
            stats.fallbacks += 1
            retryAt = time() + 5
        }
    }
    func ready(_ phone: Bool) {
        lock.withLock {
            if phone { stats.phone.opened += 1 } else { stats.mac.opened += 1 }
        }
    }
    func finish(_ ticket: Ticket) {
        lock.withLock {
            guard let f = flows.removeValue(forKey: ticket.id) else { return }
            if f.phone { stats.phone.active -= 1 } else { stats.mac.active -= 1 }
        }
    }
    func failed() { lock.withLock { stats.failed += 1 } }
    func tally(_ ticket: Ticket, up: Int, down: Int) {
        lock.withLock {
            guard var flow = flows[ticket.id] else { return }
            if flow.phone { stats.phone.up += up; stats.phone.down += down }
            else { stats.mac.up += up; stats.mac.down += down }
            if down > 0 {
                let now = time()
                rates[flow.phone ? 1 : 0].add(down, now: now)
                flow.lastData = now
                if flow.down < threshold && flow.down + down >= threshold {
                    if flow.phone { stats.phone.bulk += 1 } else { stats.mac.bulk += 1 }
                }
                flow.down += down
                flows[ticket.id] = flow
            }
        }
    }
}

final class HTTPSBridge: @unchecked Sendable {
    private let listener = LocalStreamServer()
    let balance = TunnelBalance()

    func start(code: String) throws {
        guard TunnelHandshake.validCode(code) else {
            throw LabFailure("请输入手机显示的 8 位连接码")
        }
        _ = try listen(port: 39891, code: code, mode: .both)
    }

    // Dedicated, ephemeral loopback listeners enforce one destination and one path per pool.
    func startDownload(host: String, ip: String, phone: Bool, code: String) throws -> UInt16 {
        guard PublicIPv4.allowed(ip),
              !phone || TunnelHandshake.validCode(code) else {
            throw LabFailure("下载路径或会话码无效")
        }
        return try listen(port: 0, code: code, mode: phone ? .phone : .mac, only: (host, ip))
    }

    private func listen(port: UInt16, code: String, mode: TunnelMode,
                        only: (host: String, ip: String)? = nil) throws -> UInt16 {
        try listener.start(port: port, limit: 56) { [balance] job in
            var acknowledged = false
            var socks = false
            do {
                if only == nil { socks = try SOCKSRequest.isSOCKS(job) }
                let host: String
                if socks {
                    do { host = try SOCKSRequest.negotiate(job) }
                    catch { balance.failed(); return } // Negotiation sends its own failure response.
                } else {
                    host = try ConnectRequest.host(job.readHeader(job.input, max: 16384))
                }
                if let only, only.host != host {
                    if socks { try? SOCKSRequest.reply(job, success: false); return }
                    try? job.write(Data("HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n".utf8), to: job.input)
                    return
                }
                let ip = try only?.ip ?? PublicIPv4.resolve(host)
                guard PublicIPv4.allowed(ip) else { throw LabFailure("目标地址不可用") }
                let ticket = balance.reserve(mode, host: host)
                var phone = ticket.phone
                defer { balance.finish(ticket) }
                let remote: Int32
                if phone {
                    do {
                        let fd = try USBTransport.openTunnel(cancelled: { job.isStopped })
                        try job.adopt(fd)
                        let line = "TWIN1 \(code) \(ip)"
                        try job.write(Data((line + "\r\n\r\n").utf8), to: fd)
                        guard try job.readHeader(fd, max: 64) == Data("OK\r\n\r\n".utf8) else {
                            throw LabFailure("手机未能接通")
                        }
                        remote = fd
                    } catch {
                        guard mode == .both else { throw error }
                        balance.fallback(ticket)
                        phone = false
                        remote = try job.connectWiFi(ip: ip)
                    }
                } else { remote = try job.connectWiFi(ip: ip) }
                balance.ready(phone)
                acknowledged = true
                if socks { try SOCKSRequest.reply(job, success: true) }
                else {
                    try job.write(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), to: job.input)
                }
                try job.pump(remote) { up, down in balance.tally(ticket, up: up, down: down) }
            } catch {
                if !acknowledged {
                    balance.failed()
                    if socks { try? SOCKSRequest.reply(job, success: false); return }
                    try? job.write(Data("HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\n\r\n".utf8), to: job.input)
                }
            }
        }
    }
    func stop() { listener.stop() }
    deinit { listener.stop() }
}
#endif
