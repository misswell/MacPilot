#if os(macOS)
import Foundation
import Combine

/// Owns one download at a time. A stopped generation can never publish progress.
@MainActor
public final class DownloadControl: ObservableObject {
    typealias Runner = @MainActor (URL, URL, DownloadPath, String, Int, @escaping @Sendable (DownloadProgress) -> Void) async throws -> DownloadProgress

    @Published public var source = ""
    @Published public var destination: URL?
    @Published public var mode: DownloadPath = .both
    @Published public var code = ""
    @Published public var connections = 8
    @Published public private(set) var progress: DownloadProgress?
    @Published public private(set) var running = false
    @Published public private(set) var pausing = false
    @Published public private(set) var state: State = .idle

    public enum State: Equatable {
        case idle, invalidURL, missingDestination, invalidConnections, invalidCode
        case starting, downloading, pausing, paused, completed, failed, busy
    }

    private static var activeRun: UUID?
    private let runner: Runner
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var closed = false

    public convenience init() {
        self.init(runner: { source, destination, mode, code, connections, progress in
            try await RangeDownload.run(source: source, destination: destination, mode: mode,
                                        code: code, connections: connections, update: progress)
        })
    }

    init(runner: @escaping Runner) { self.runner = runner }

    public func start() {
        guard !closed, !running else { return }
        guard Self.activeRun == nil else { state = .busy; return }
        let input = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: input), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.port == nil || parts.port == 443, let url = parts.url else {
            state = .invalidURL; return
        }
        guard let destination else { state = .missingDestination; return }
        guard (2...16).contains(connections) else { state = .invalidConnections; return }
        guard mode != .both || TunnelHandshake.validCode(code) else {
            state = .invalidCode; return
        }
        let selectedMode = mode, pin = mode == .both ? code : "", limit = connections
        let id = UUID()
        generation = id
        Self.activeRun = id
        progress = nil
        running = true
        pausing = false
        state = .starting
        let run = runner
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await run(url, destination, selectedMode, pin, limit) { [weak self] update in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed, self.generation == id, self.running, !self.pausing else { return }
                        self.progress = update
                        self.state = .downloading
                    }
                }
                if Self.activeRun == id { Self.activeRun = nil }
                guard let self, !self.closed, self.generation == id else { return }
                self.progress = result
                self.state = result.complete ? .completed : .paused
                if result.complete { self.code = "" }
                self.running = false
                self.pausing = false
                self.task = nil
            } catch {
                if Self.activeRun == id { Self.activeRun = nil }
                guard let self, !self.closed, self.generation == id else { return }
                self.state = Task.isCancelled || error is CancellationError ? .paused : .failed
                self.running = false
                self.pausing = false
                self.task = nil
            }
        }
    }

    public func pause() {
        guard running, !pausing else { return }
        pausing = true
        state = .pausing
        task?.cancel()
    }

    public func shutdown() {
        guard !closed else { return }
        closed = true
        generation = UUID()
        task?.cancel()
        task = nil
        code = ""
        source = ""
        destination = nil
        progress = nil
        running = false
        pausing = false
        state = .idle
    }
}
#endif
