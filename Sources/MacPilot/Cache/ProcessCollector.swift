import Foundation

/// Shares one process inventory across CPU and memory samplers opened together.
/// Resource counters are still read independently for each monitor.
final class ProcessCollector: @unchecked Sendable {
    static let shared = ProcessCollector()

    // Serialize scans, but never hold the cache lock across a system read.
    // Leaving a page can then discard the inventory without waiting for I/O.
    private let scanLock = NSLock()
    private let lock = NSLock()
    private var generation = 0
    private let reader: @Sendable () -> [RunningProcessInfo]
    private var cached: (sampledAt: TimeInterval, processes: [RunningProcessInfo])?

    init(reader: @escaping @Sendable () -> [RunningProcessInfo] = RunningProcessReader.sample) {
        self.reader = reader
    }

    func sample(maxAge: TimeInterval = 0.5) -> [RunningProcessInfo] {
        scanLock.lock()
        defer { scanLock.unlock() }
        guard !Task.isCancelled else { return [] }
        let now = ProcessInfo.processInfo.systemUptime
        let (revision, snapshot) = lock.withLock { (generation, cached) }
        if let snapshot, now - snapshot.sampledAt < maxAge {
            return snapshot.processes
        }
        let processes = reader()
        lock.withLock {
            if generation == revision { cached = (now, processes) }
        }
        return processes
    }

    func clear() {
        lock.withLock {
            generation &+= 1
            cached = nil
        }
    }
}
