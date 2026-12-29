#if os(iOS)
import Combine
import Foundation

// The gate is shared by synchronous connection handlers and invalidated before shutdown.
private final class TunnelGate: @unchecked Sendable {
    private let lock = NSLock()
    private let code: String
    private var active = true
    private var failures = 0
    private var stopped = false

    init(code: String) { self.code = code }

    enum Result { case accepted, rejected, locked }

    func authorize(_ candidate: String) -> Result {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return .rejected }
        guard candidate != code else { return .accepted }
        failures += 1
        if failures >= 5 {
            active = false
            return .locked
        }
        return .rejected
    }

    func stop(_ server: LocalStreamServer) {
        lock.lock()
        active = false
        let shouldStop = !stopped
        stopped = true
        lock.unlock()
        if shouldStop { server.stop() }
    }
}

// Each listener owns its counters, so callbacks from an old session cannot affect a new one.
private final class TunnelTraffic: @unchecked Sendable {
    struct Snapshot {
        let connections: Int
        let activeLargeTransfers: Int
        let totalLargeTransfers: Int
        let uploaded: Int
        let downloaded: Int
    }

    private let lock = NSLock()
    private var active = true
    private static let largeTransferThreshold = 128 * 1024
    private var connections = 0
    // Capped per-connection byte counts; no target or user content is stored.
    private var downloadProgress: [UUID: Int] = [:]
    private var activeLargeTransfers = 0
    private var totalLargeTransfers = 0
    private var uploaded = 0
    private var downloaded = 0

    func opened(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        connections += 1
        downloadProgress[id] = 0
    }

    func closed(_ id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard active, let progress = downloadProgress.removeValue(forKey: id) else { return }
        connections -= 1
        if progress == Self.largeTransferThreshold { activeLargeTransfers -= 1 }
    }

    func add(upload: Int, download: Int, connection id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard active, let progress = downloadProgress[id] else { return }
        uploaded += upload
        downloaded += download
        if progress < Self.largeTransferThreshold && download > 0 {
            let remaining = Self.largeTransferThreshold - progress
            if download >= remaining {
                downloadProgress[id] = Self.largeTransferThreshold
                activeLargeTransfers += 1
                totalLargeTransfers += 1
            } else {
                downloadProgress[id] = progress + download
            }
        }
    }

    func snapshot(stopping: Bool = false) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        if stopping {
            active = false
            connections = 0
            activeLargeTransfers = 0
            downloadProgress.removeAll()
        }
        return Snapshot(connections: connections, activeLargeTransfers: activeLargeTransfers,
                        totalLargeTransfers: totalLargeTransfers, uploaded: uploaded, downloaded: downloaded)
    }
}

@MainActor
public final class PhoneTunnel: ObservableObject {
    public enum Status { case stopped, running, failed, locked }
    public init() {}
    @Published public private(set) var running = false
    @Published public private(set) var status: Status = .stopped
    @Published public private(set) var sessionCode: String?
    @Published public private(set) var connections = 0
    @Published public private(set) var activeLargeTransfers = 0
    @Published public private(set) var totalLargeTransfers = 0
    @Published public private(set) var uploadedBytes = 0
    @Published public private(set) var downloadedBytes = 0
    @Published public private(set) var uploadMBps = 0.0
    @Published public private(set) var downloadMBps = 0.0
    @Published public private(set) var peakDownloadMBps = 0.0

    private var server: LocalStreamServer?
    private var gate: TunnelGate?
    private var generation = UUID()
    private var traffic: TunnelTraffic?
    private var refreshTimer: Timer?
    private var lastSampleTime = 0.0
    private var lastSampleBytes = 0
    private var lastSampleUploadedBytes = 0

    public func start() {
        guard server == nil else { return }
        let code = String(format: "%08u", UInt32.random(in: 0...99_999_999))
        let gate = TunnelGate(code: code)
        let server = LocalStreamServer()
        let traffic = TunnelTraffic()
        let generation = UUID()
        self.generation = generation
        self.gate = gate
        self.server = server
        self.traffic = traffic
        connections = 0
        activeLargeTransfers = 0
        totalLargeTransfers = 0
        uploadedBytes = 0
        downloadedBytes = 0
        downloadMBps = 0
        peakDownloadMBps = 0
        lastSampleBytes = 0
        lastSampleUploadedBytes = 0
        uploadMBps = 0
        lastSampleTime = ProcessInfo.processInfo.systemUptime
        do {
            try server.start(port: 39358, limit: 32) { [weak self, weak server, gate, traffic] job in
                let connectionID = UUID()
                traffic.opened(connectionID)
                defer { traffic.closed(connectionID) }
                do {
                    let data = try job.readHeader(job.input, max: 512)
                    guard let parts = TunnelHandshake.parse(data) else { throw LabFailure("无效请求") }
                    switch gate.authorize(parts[1]) {
                    case .rejected: return
                    case .locked:
                        if let server = server { gate.stop(server) }
                        DispatchQueue.main.async { [weak self] in
                            guard let self = self, self.generation == generation else { return }
                            self.stop()
                            self.status = .locked
                        }
                        return
                    case .accepted: break
                    }
                    if parts[2] == "PING" {
                        try job.write(Data("OK\r\n\r\n".utf8), to: job.input)
                        return
                    }
                    let ip = parts[2]
                    let remote = try job.connectWiFi(ip: ip)
                    try job.write(Data("OK\r\n\r\n".utf8), to: job.input)
                    try job.pump(remote) { up, down in
                        traffic.add(upload: up, download: down, connection: connectionID)
                    }
                } catch {
                    // A failed connection must never write into a tunnel stream.
                }
            }
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self, self.generation == generation else { return }
                    self.refreshTraffic()
                }
            }
            refreshTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            running = true
            status = .running
            sessionCode = code
        } catch {
            gate.stop(server)
            self.server = nil
            self.gate = nil
            self.traffic = nil
            status = .failed
            sessionCode = nil
        }
    }

    private func refreshTraffic(stopping: Bool = false) {
        guard let traffic = traffic else { return }
        let snapshot = traffic.snapshot(stopping: stopping)
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now - lastSampleTime
        if elapsed > 0 {
            uploadMBps = stopping ? 0 : Double(snapshot.uploaded - lastSampleUploadedBytes) / elapsed / 1_000_000
            let rate = Double(snapshot.downloaded - lastSampleBytes) / elapsed / 1_000_000
            peakDownloadMBps = max(peakDownloadMBps, rate)
            downloadMBps = stopping ? 0 : rate
        } else if stopping {
            downloadMBps = 0
            uploadMBps = 0
        }
        lastSampleUploadedBytes = snapshot.uploaded
        lastSampleTime = now
        lastSampleBytes = snapshot.downloaded
        uploadedBytes = snapshot.uploaded
        downloadedBytes = snapshot.downloaded
        connections = snapshot.connections
        activeLargeTransfers = snapshot.activeLargeTransfers
        totalLargeTransfers = snapshot.totalLargeTransfers
    }

    public func stop() {
        generation = UUID()
        refreshTimer?.invalidate()
        refreshTimer = nil
        if let server = server { gate?.stop(server) }
        refreshTraffic(stopping: true)
        traffic = nil
        server = nil
        gate = nil
        running = false
        connections = 0
        downloadMBps = 0
        uploadMBps = 0
        sessionCode = nil
        status = .stopped
    }
}

#endif
