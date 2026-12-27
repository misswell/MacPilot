import Foundation
import MacPilotDisplayControlCore

@MainActor
protocol DisplayRecoverySending: AnyObject {
    func send(_ request: DisplayControlRequest) async throws -> DisplayControlResponse
}

enum DisplayRecoveryClientError: Error, Equatable { case unavailable, invalidResponse, timeout }

@MainActor
final class DisplayRecoveryClient: DisplayRecoverySending {
    typealias Exchange = @MainActor (DisplayControlRequest) async throws -> DisplayControlResponse

    private let connectionFactory: @MainActor () -> NSXPCConnection
    private let timeout: Duration?
    private let exchangeOverride: Exchange?

    init(machServiceName: String = DisplayRecoveryService.serviceName, timeout: Duration? = nil) {
        connectionFactory = { NSXPCConnection(machServiceName: machServiceName, options: []) }
        self.timeout = timeout
        exchangeOverride = nil
    }

    init(connectionFactory: @escaping @MainActor () -> NSXPCConnection, timeout: Duration? = nil) {
        self.connectionFactory = connectionFactory
        self.timeout = timeout
        exchangeOverride = nil
    }

    // Exercises request recovery without starting the privileged helper.
    init(testExchange: @escaping Exchange) {
        connectionFactory = { NSXPCConnection(machServiceName: DisplayRecoveryService.serviceName, options: []) }
        timeout = nil
        exchangeOverride = testExchange
    }

    func send(_ request: DisplayControlRequest) async throws -> DisplayControlResponse {
        try Task.checkCancellation()
        let request = request.isMutation ? request.identifyingOperation(request.operationID ?? UUID()) : request
        let deadline = ContinuousClock.now + .seconds(90)
        let initial: DisplayControlResponse
        do {
            initial = try await exchange(request)
            try Task.checkCancellation()
        }
        catch {
            try Task.checkCancellation()
            guard request.isMutation, let id = request.operationID,
                  let failure = error as? DisplayRecoveryClientError,
                  failure == .timeout || failure == .unavailable else { throw error }
            // Losing the reply does not cancel the helper's operation. Query
            // its durable identity rather than resending the mutation.
            return try await poll(id, deadline: deadline)
        }
        guard let id = request.operationID, request.isMutation || request.command == .status else { return initial }
        // Only an immediate mutation reply can be a legacy synchronous reply.
        if request.isMutation, initial.operationID == nil, initial.operationStatus == nil { return initial }
        try validate(initial, operationID: id)
        if initial.operationStatus == .accepted { return try await poll(id, deadline: deadline) }
        return initial
    }

    private func poll(_ id: UUID, deadline: ContinuousClock.Instant) async throws -> DisplayControlResponse {
        var consecutiveFailures = 0
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let response: DisplayControlResponse
            do {
                response = try await exchange(.init(command: .status, operationID: id), deadline: deadline)
            } catch {
                try Task.checkCancellation()
                guard let failure = error as? DisplayRecoveryClientError,
                      failure == .timeout || failure == .unavailable else { throw error }
                guard ContinuousClock.now < deadline else { throw DisplayRecoveryClientError.timeout }
                consecutiveFailures += 1
                guard consecutiveFailures < 3 else { throw failure }
                try await pauseBeforePoll(consecutiveFailures == 1 ? .milliseconds(250) : .milliseconds(500),
                                          deadline: deadline)
                continue
            }
            try Task.checkCancellation()
            try validate(response, operationID: id)
            consecutiveFailures = 0
            if response.operationStatus != .accepted { return response }
            try await pauseBeforePoll(.milliseconds(250), deadline: deadline)
        }
        throw DisplayRecoveryClientError.timeout
    }

    private func validate(_ response: DisplayControlResponse, operationID: UUID) throws {
        guard response.operationID == operationID, response.operationStatus != nil else {
            throw DisplayRecoveryClientError.invalidResponse
        }
    }

    private func pauseBeforePoll(_ duration: Duration, deadline: ContinuousClock.Instant) async throws {
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw DisplayRecoveryClientError.timeout }
        try await Task.sleep(for: min(duration, remaining))
    }

    static func timeout(for command: DisplayControlCommand) -> Duration {
        switch command {
        case .status, .heartbeat: .seconds(4)
        case .prepareVirtual: .seconds(30)
        case .restore: .seconds(60)
        case .disable, .keepOnly, .confirmVirtual, .confirmChange: .seconds(15)
        }
    }

    private func exchange(
        _ request: DisplayControlRequest,
        deadline: ContinuousClock.Instant? = nil
    ) async throws -> DisplayControlResponse {
        try Task.checkCancellation()
        if let exchangeOverride { return try await exchangeOverride(request) }

        let data = try JSONEncoder().encode(request)
        let configuredTimeout = timeout ?? Self.timeout(for: request.command)
        let callTimeout: Duration
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { throw DisplayRecoveryClientError.timeout }
            callTimeout = min(configuredTimeout, remaining)
        } else {
            callTimeout = configuredTimeout
        }
        return try await withCheckedThrowingContinuation { continuation in
            guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
            let connection = connectionFactory()
            connection.remoteObjectInterface = NSXPCInterface(with: DisplayRecoveryXPC.self)
            let call = PendingCall(connection: connection, continuation: continuation)
            connection.interruptionHandler = Self.unavailableHandler(for: call)
            connection.invalidationHandler = Self.unavailableHandler(for: call)
            connection.resume()
            let proxy = connection.remoteObjectProxyWithErrorHandler(Self.errorHandler(for: call)) as? DisplayRecoveryXPC
            guard let proxy else { call.finish(.failure(DisplayRecoveryClientError.unavailable)); return }
            guard !Task.isCancelled else { call.finish(.failure(CancellationError())); return }
            proxy.execute(data, reply: Self.replyHandler(for: call))
            call.timeout = Task { @MainActor in
                do { try await Task.sleep(for: callTimeout) } catch { return }
                call.finish(.failure(DisplayRecoveryClientError.timeout))
            }
        }
    }

    // Foundation invokes all of these on its own XPC queue. Creating the
    // closures outside MainActor prevents an inherited executor assertion at
    // callback entry; hopping in the body alone is too late to prevent a trap.
    private nonisolated static func unavailableHandler(for call: PendingCall) -> @Sendable () -> Void {
        { Task { @MainActor in call.finish(.failure(DisplayRecoveryClientError.unavailable)) } }
    }

    private nonisolated static func errorHandler(for call: PendingCall) -> @Sendable (any Error) -> Void {
        { _ in Task { @MainActor in call.finish(.failure(DisplayRecoveryClientError.unavailable)) } }
    }

    private nonisolated static func replyHandler(for call: PendingCall) -> @Sendable (Data) -> Void {
        { reply in
            Task { @MainActor in
                guard reply.count <= 1_048_576,
                      let response = try? JSONDecoder().decode(DisplayControlResponse.self, from: reply) else {
                    call.finish(.failure(DisplayRecoveryClientError.invalidResponse))
                    return
                }
                call.finish(.success(response))
            }
        }
    }

    @MainActor
    private final class PendingCall {
        let connection: NSXPCConnection
        var continuation: CheckedContinuation<DisplayControlResponse, Error>?
        var timeout: Task<Void, Never>?

        init(connection: NSXPCConnection, continuation: CheckedContinuation<DisplayControlResponse, Error>) {
            self.connection = connection
            self.continuation = continuation
        }

        func finish(_ result: Result<DisplayControlResponse, Error>) {
            guard let pending = continuation else { return }
            continuation = nil
            timeout?.cancel()
            timeout = nil
            connection.interruptionHandler = nil
            connection.invalidationHandler = nil
            connection.invalidate()
            pending.resume(with: result)
        }
    }
}
