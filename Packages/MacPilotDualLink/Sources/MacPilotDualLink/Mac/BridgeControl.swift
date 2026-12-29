#if os(macOS)
import Foundation
import Combine

/// Serializes bridge and proxy ownership across sessions, including asynchronous cleanup.
@MainActor
public final class BridgeControl: ObservableObject {
    public enum Status: Equatable {
        case idle, starting, running, changingProxy, stopped, failed, recoveryRequired, busy
    }
    public enum Ownership: Equatable { case unknown, confirmed, unconfirmed }

    struct Operations {
        let check: @MainActor (String) async throws -> Void
        let start: @MainActor (String) throws -> Void
        let stop: @MainActor () -> Void
        let enable: @MainActor () async throws -> Void
        let restore: @MainActor () async throws -> Void
        let recoveryNeeded: @MainActor () -> Bool
        let ownership: @MainActor () async -> Bool
        let snapshot: @MainActor () -> TunnelStats
        init(check: @escaping @MainActor (String) async throws -> Void, start: @escaping @MainActor (String) throws -> Void,
                    stop: @escaping @MainActor () -> Void, enable: @escaping @MainActor () async throws -> Void,
                    restore: @escaping @MainActor () async throws -> Void, recoveryNeeded: @escaping @MainActor () -> Bool,
                    ownership: @escaping @MainActor () async -> Bool, snapshot: @escaping @MainActor () -> TunnelStats) {
            self.check = check; self.start = start; self.stop = stop; self.enable = enable
            self.restore = restore; self.recoveryNeeded = recoveryNeeded
            self.ownership = ownership; self.snapshot = snapshot
        }
    }

    private final class LiveBridge {
        var bridge: HTTPSBridge?
    }

    public convenience init() {
        let live = LiveBridge()
        self.init(operations: Operations(
            check: { code in try await USBTransport.verifySession(code: code) },
            start: { code in let bridge = HTTPSBridge(); try bridge.start(code: code); live.bridge = bridge },
            stop: { live.bridge?.stop(); live.bridge = nil },
            enable: { try await SystemProxy.enable() }, restore: { try await SystemProxy.restore() },
            recoveryNeeded: { SystemProxy.recoveryNeeded },
            ownership: { await SystemProxy.ownership() },
            snapshot: { live.bridge?.balance.snapshot ?? TunnelStats() }
        ))
    }

    @Published public var code = ""
    @Published public private(set) var status: Status = .idle
    @Published public private(set) var ownership: Ownership = .unknown
    @Published public private(set) var stats = TunnelStats()
    @Published public private(set) var running = false
    @Published public private(set) var system = false
    @Published public private(set) var recovery = false
    @Published public private(set) var busy = false

    private static var owner: UUID?
    private let id = UUID()
    private let operations: Operations
    private var closed = false
    private var closing = false
    private var attemptedProxy = false
    private var proxyGeneration = 0
    private var operation: Task<Void, Never>?
    private var monitor: Task<Void, Never>?

    init(operations: Operations) {
        self.operations = operations
        recovery = operations.recoveryNeeded()
    }

    public func start() {
        guard !closed, !busy, !running else { return }
        guard TunnelHandshake.validCode(code) else { status = .failed; return }
        guard Self.owner == nil || Self.owner == id else { status = .busy; return }
        guard !operations.recoveryNeeded() else { recovery = true; status = .recoveryRequired; return }
        Self.owner = id
        let pin = code
        code = ""
        busy = true; status = .starting
        operation = Task { [self] in
            do {
                try Task.checkCancellation()
                try await operations.check(pin)
                guard !closing, !Task.isCancelled else { finishClose(); return }
                try operations.start(pin)
                running = true; busy = false; status = .running
                beginMonitor()
            } catch {
                busy = false
                if closing { finishClose() } else { status = .failed; releaseOwner() }
            }
        }
    }

    /// Caller must obtain explicit confirmation before passing true.
    public func changeSystem(_ enabled: Bool, stopAfter: Bool = false) {
        guard !closed, !busy, (!enabled || running) else { return }
        guard Self.owner == nil || Self.owner == id else { status = .busy; return }
        Self.owner = id
        proxyGeneration &+= 1
        ownership = .unknown
        busy = true; status = .changingProxy
        operation = Task { [self] in
            do {
                if enabled {
                    guard !closing else { finishClose(); return }
                    attemptedProxy = true
                    try await operations.enable()
                    system = true
                }
                if !enabled || closing { try await operations.restore(); system = false; attemptedProxy = false }
                recovery = operations.recoveryNeeded()
                busy = false
                if closing || stopAfter || !running { finishClose() }
                else { status = .running }
            } catch {
                recovery = operations.recoveryNeeded()
                busy = false
                if closing { await closeAfterFailure() }
                else {
                    if !running { releaseOwner() }
                    status = recovery ? .recoveryRequired : .failed
                }
            }
        }
    }

    public func stop() {
        guard !closed, !busy else { return }
        if Self.owner == id && attemptedProxy { changeSystem(false, stopAfter: true) }
        else { finishClose() }
    }

    public func shutdown() {
        guard !closed, !closing else { return }
        closing = true
        code = ""
        monitor?.cancel(); monitor = nil
        if busy {
            if status == .starting { operation?.cancel() }
            return
        }
        if Self.owner == id && attemptedProxy {
            busy = true
            operation = Task { [self] in await closeAfterFailure() }
        } else { finishClose() }
    }

    private func closeAfterFailure() async {
        do { try await operations.restore(); system = false; attemptedProxy = false }
        catch { /* The recovery journal remains available for a later attempt. */ }
        recovery = operations.recoveryNeeded()
        finishClose()
    }

    private func finishClose() {
        monitor?.cancel(); monitor = nil
        operations.stop()
        running = false; busy = false; system = false; code = ""
        ownership = .unknown
        recovery = operations.recoveryNeeded()
        status = recovery ? .recoveryRequired : .stopped
        if closing { closed = true }
        closing = false
        operation = nil
        releaseOwner()
    }

    private func releaseOwner() { if Self.owner == id { Self.owner = nil } }

    private func beginMonitor() {
        monitor?.cancel()
        monitor = Task { [weak self] in
            var lastOwnershipCheck = Date.distantPast
            while !Task.isCancelled {
                guard let self, !self.closed, !self.closing, self.running else { return }
                self.stats = self.operations.snapshot()
                if self.system && !self.busy && Date().timeIntervalSince(lastOwnershipCheck) >= 5 {
                    lastOwnershipCheck = Date()
                    let generation = self.proxyGeneration
                    let confirmed = await self.operations.ownership()
                    guard !Task.isCancelled, !self.closed, !self.closing, self.running else { return }
                    if self.system && !self.busy && self.proxyGeneration == generation {
                        self.ownership = confirmed ? .confirmed : .unconfirmed
                    }
                } else if !self.system { self.ownership = .unknown }
                do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
            }
        }
    }
}
#endif
