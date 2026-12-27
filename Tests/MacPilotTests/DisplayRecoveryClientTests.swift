import Foundation
import MacPilotDisplayControlCore
import Testing
@testable import MacPilot

@MainActor
struct DisplayRecoveryClientTests {
    @Test func missingServiceReturnsUnavailableAndModelSurfacesHelperError() async {
        let client = missingServiceClient()
        var failure: Error?
        do {
            _ = try await client.send(.init(command: .status))
        } catch {
            failure = error
        }

        #expect(failure.map(isUnavailable) == true)

        let model = DisplayControlModel(
            client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false,
            prepareVisibleOutputs: { true },
            controlStateChanged: { _ in }
        )
        await model.refresh()
        #expect(model.errorKey == "displayHelperUnavailable")

        model.applyLoadedSettings(.init())
        model.setEnabled(true)
        model.start()
        #expect(await waitUntil { model.errorKey == "displayHelperUnavailable" })
        #expect(model.isRunning)
        model.stop()
        #expect(!model.isRunning)
    }

    @Test func anonymousListenerRepliesAcrossRealXPCFromBackgroundQueue() async throws {
        let server = AnonymousDisplayRecoveryServer(mode: .reply(delay: 0.01))
        defer { server.stop() }
        let client = clientConnected(to: server, timeout: .seconds(2))

        let response = try await client.send(.init(command: .status))

        #expect(response.state == .idle)
        #expect(response.helperReady)
        #expect(await server.waitForRequest())
    }

    @Test func timeoutWinsAgainstLateXPCReplyWithoutResumingTwice() async {
        let server = AnonymousDisplayRecoveryServer(mode: .hold)
        defer { server.stop() }
        let client = clientConnected(to: server, timeout: .milliseconds(40))

        var failure: Error?
        do {
            _ = try await client.send(.init(command: .status))
        } catch {
            failure = error
        }

        #expect(failure.map(isTimeout) == true)
        #expect(await server.waitForRequest())
        #expect(server.releaseHeldReply())
        try? await Task.sleep(for: .milliseconds(40))
        #expect(server.replyCount == 1)
    }

    @Test func invalidationRacingTheXPCReplyCompletesOnlyOnce() async {
        let server = AnonymousDisplayRecoveryServer(mode: .replyAndInvalidate(delay: 0.04))
        defer { server.stop() }
        let client = clientConnected(to: server, timeout: .seconds(2))

        var response: DisplayControlResponse?
        var failure: Error?
        do {
            response = try await client.send(.init(command: .status))
        } catch {
            failure = error
        }

        #expect(response != nil || failure.map(isUnavailable) == true)
        #expect(await server.waitForRequest())
        try? await Task.sleep(for: .milliseconds(120))
        #expect(server.replyCount == 1)
    }

    @Test func acceptedMutationPollsItsStableOperationIDAcrossRealXPC() async throws {
        let server = AnonymousDisplayRecoveryServer(mode: .operation(dropAcceptance: false))
        defer { server.stop() }
        let response = try await clientConnected(to: server, timeout: .seconds(1)).send(.init(command: .prepareVirtual))
        #expect(response.operationStatus == .completed)
        #expect(response.state == .active)
        #expect(server.mutationCount == 1)
        #expect(server.operationIDs.count >= 2)
        #expect(Set(server.operationIDs).count == 1)
    }

    @Test func timedOutAcceptanceQueriesOperationWithoutRepeatingMutation() async throws {
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            if request.isMutation { throw DisplayRecoveryClientError.timeout }
            return DisplayControlResponse(
                displays: [],
                state: .active,
                helperReady: true,
                operationID: request.operationID,
                operationStatus: .completed
            )
        })

        let response = try await client.send(.init(command: .prepareVirtual))

        #expect(response.operationStatus == .completed)
        #expect(requests.map(\.command) == [.prepareVirtual, .status])
        #expect(requests.filter(\.isMutation).count == 1)
        #expect(Set(requests.compactMap(\.operationID)).count == 1)
    }

    @Test func interruptedMutationQueriesTheSameOperationWithoutReplayingIt() async throws {
        for command in [DisplayControlCommand.disable, .restore] {
            let id = UUID()
            var requests: [DisplayControlRequest] = []
            let client = DisplayRecoveryClient(testExchange: { request in
                requests.append(request)
                if request.isMutation { throw DisplayRecoveryClientError.unavailable }
                return .init(displays: [], state: .idle, helperReady: true,
                             operationID: request.operationID, operationStatus: .completed)
            })

            let response = try await client.send(.init(command: command, operationID: id))

            #expect(response.operationID == id)
            #expect(response.operationStatus == .completed)
            #expect(requests.map(\.command) == [command, .status])
            #expect(requests.allSatisfy { $0.operationID == id })
        }
    }

    @Test func legacySynchronousMutationReplyDoesNotTriggerAStatusQuery() async throws {
        for command in [DisplayControlCommand.disable, .restore] {
            var requests: [DisplayControlRequest] = []
            let client = DisplayRecoveryClient(testExchange: { request in
                requests.append(request)
                return .init(displays: [], state: .idle, helperReady: true)
            })

            let response = try await client.send(.init(command: command))

            #expect(response.operationID == nil)
            #expect(response.operationStatus == nil)
            #expect(requests.map(\.command) == [command])
            #expect(requests.first?.operationID != nil)
        }
    }

    @Test func initialMutationReceiptRequiresTheMatchingOperationIDAndStatus() async {
        let id = UUID()
        let malformed: [(UUID?, DisplayOperationStatus?)] = [
            (nil, .accepted), (UUID(), .accepted), (nil, .completed),
            (UUID(), .completed), (id, nil), (UUID(), .interrupted)
        ]
        for (responseID, status) in malformed {
            var requests: [DisplayControlRequest] = []
            let client = DisplayRecoveryClient(testExchange: { request in
                requests.append(request)
                if request.isMutation {
                    return .init(displays: [], state: .active, helperReady: true,
                                 operationID: responseID, operationStatus: status)
                }
                return .init(displays: [], state: .active, helperReady: true,
                             operationID: request.operationID, operationStatus: .completed)
            })

            var failure: Error?
            do { _ = try await client.send(.init(command: .disable, operationID: id)) }
            catch { failure = error }

            #expect((failure as? DisplayRecoveryClientError) == .invalidResponse)
            #expect(requests.map(\.command) == [.disable])
        }
    }

    @Test func operationStatusQueryRejectsMissingOrMismatchedReceipts() async {
        let id = UUID()
        let malformed: [(UUID?, DisplayOperationStatus?)] = [
            (nil, nil), (id, nil), (nil, .completed), (UUID(), .completed)
        ]
        for (responseID, status) in malformed {
            var requests: [DisplayControlRequest] = []
            let client = DisplayRecoveryClient(testExchange: { request in
                requests.append(request)
                if request.isMutation {
                    return .init(displays: [], state: .managing, helperReady: true,
                                 operationID: id, operationStatus: .accepted)
                }
                return .init(displays: [], state: .idle, helperReady: true,
                             operationID: responseID, operationStatus: status)
            })

            var failure: Error?
            do { _ = try await client.send(.init(command: .restore, operationID: id)) }
            catch { failure = error }

            #expect((failure as? DisplayRecoveryClientError) == .invalidResponse)
            #expect(requests.map(\.command) == [.restore, .status])
            #expect(requests.allSatisfy { $0.operationID == id })
        }
    }

    @Test func explicitOperationStatusQueryAlsoRequiresAMatchingReceipt() async {
        let client = DisplayRecoveryClient(testExchange: { _ in
            .init(displays: [], state: .idle, helperReady: true)
        })
        var failure: Error?
        do { _ = try await client.send(.init(command: .status, operationID: UUID())) }
        catch { failure = error }
        #expect((failure as? DisplayRecoveryClientError) == .invalidResponse)
    }

    @Test func unknownOperationPreservesTheHelpersInterruptedRecoveryResponse() async throws {
        let id = UUID()
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            if request.isMutation { throw DisplayRecoveryClientError.timeout }
            return .init(displays: [], state: .recoveryRequired, message: "operationUnknown", helperReady: false,
                         operationID: request.operationID, operationStatus: .interrupted)
        })

        let response = try await client.send(.init(command: .restore, operationID: id))

        #expect(response.operationID == id)
        #expect(response.operationStatus == .interrupted)
        #expect(response.state == .recoveryRequired)
        #expect(response.message == "operationUnknown")
        #expect(!response.helperReady)
        #expect(requests.map(\.command) == [.restore, .status])
        #expect(requests.allSatisfy { $0.operationID == id })
    }

    @Test func transientStatusInterruptionRetriesTheSameOperationWithoutReplayingIt() async throws {
        let id = UUID()
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            if request.isMutation {
                return .init(displays: [], state: .managing, helperReady: true,
                             operationID: id, operationStatus: .accepted)
            }
            if requests.count == 2 { throw DisplayRecoveryClientError.unavailable }
            return .init(displays: [], state: .idle, helperReady: true,
                         operationID: id, operationStatus: .completed)
        })

        let response = try await client.send(.init(command: .restore, operationID: id))

        #expect(response.operationStatus == .completed)
        #expect(requests.map(\.command) == [.restore, .status, .status])
        #expect(requests.allSatisfy { $0.operationID == id })
    }

    @Test func consecutiveStatusInterruptionsStopAfterThreeFailures() async {
        let id = UUID()
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            if request.isMutation {
                return .init(displays: [], state: .managing, helperReady: true,
                             operationID: id, operationStatus: .accepted)
            }
            if requests.count <= 4 { throw DisplayRecoveryClientError.unavailable }
            return .init(displays: [], state: .idle, helperReady: true,
                         operationID: id, operationStatus: .completed)
        })

        var failure: Error?
        do { _ = try await client.send(.init(command: .restore, operationID: id)) }
        catch { failure = error }

        #expect((failure as? DisplayRecoveryClientError) == .unavailable)
        #expect(requests.map(\.command) == [.restore, .status, .status, .status])
        #expect(requests.allSatisfy { $0.operationID == id })
    }

    @Test func acceptedStatusResetsTheConsecutiveInterruptionBudget() async throws {
        let id = UUID()
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            if request.isMutation || requests.count == 4 {
                return .init(displays: [], state: .managing, helperReady: true,
                             operationID: id, operationStatus: .accepted)
            }
            if [2, 3, 5, 6].contains(requests.count) { throw DisplayRecoveryClientError.timeout }
            return .init(displays: [], state: .idle, helperReady: true,
                         operationID: id, operationStatus: .completed)
        })

        let response = try await client.send(.init(command: .disable, operationID: id))

        #expect(response.operationStatus == .completed)
        #expect(requests.map(\.command) == [.disable, .status, .status, .status, .status, .status, .status])
        #expect(requests.allSatisfy { $0.operationID == id })
    }

    @Test func cancelledTaskDoesNotSendAnObsoleteMutation() async {
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            return .init(displays: [], state: .idle, helperReady: true)
        })
        let task = Task { @MainActor in try await client.send(.init(command: .disable)) }
        task.cancel()

        var cancelled = false
        do { _ = try await task.value } catch is CancellationError { cancelled = true } catch { }

        #expect(cancelled)
        #expect(requests.isEmpty)
    }

    @Test func cancellationDuringAnEarlierRequestPreventsTheFollowingMutation() async {
        let gate = SuspendedDisplayRecoveryExchange()
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            if request.command == .status { return try await gate.suspend() }
            return .init(displays: [], state: .active, helperReady: true)
        })
        let task = Task { @MainActor in
            _ = try? await client.send(.init(command: .status))
            return try await client.send(.init(command: .disable))
        }
        await gate.waitUntilSuspended()
        task.cancel()
        gate.finish(.success(.init(displays: [], state: .idle, helperReady: true)))

        var cancelled = false
        do { _ = try await task.value } catch is CancellationError { cancelled = true } catch { }

        #expect(cancelled)
        #expect(requests.map(\.command) == [.status])
    }

    @Test func cancellationWhileMutationIsInFlightDoesNotQueryAfterInterruption() async {
        let gate = SuspendedDisplayRecoveryExchange()
        var requests: [DisplayControlRequest] = []
        let client = DisplayRecoveryClient(testExchange: { request in
            requests.append(request)
            if request.isMutation { return try await gate.suspend() }
            return .init(displays: [], state: .idle, helperReady: true,
                         operationID: request.operationID, operationStatus: .completed)
        })
        let task = Task { @MainActor in try await client.send(.init(command: .restore)) }
        await gate.waitUntilSuspended()
        task.cancel()
        gate.finish(.failure(DisplayRecoveryClientError.unavailable))

        var cancelled = false
        do { _ = try await task.value } catch is CancellationError { cancelled = true } catch { }

        #expect(cancelled)
        #expect(requests.map(\.command) == [.restore])
    }

    @Test func commandTimeoutsMatchTheOperationCost() {
        #expect(DisplayRecoveryClient.timeout(for: .status) == .seconds(4))
        #expect(DisplayRecoveryClient.timeout(for: .heartbeat) == .seconds(4))
        #expect(DisplayRecoveryClient.timeout(for: .disable) == .seconds(15))
        #expect(DisplayRecoveryClient.timeout(for: .prepareVirtual) == .seconds(30))
        #expect(DisplayRecoveryClient.timeout(for: .restore) == .seconds(60))
    }

    private func missingServiceClient() -> DisplayRecoveryClient {
        let serviceName = "\(DisplayRecoveryService.serviceName).test.\(UUID().uuidString)"
        return DisplayRecoveryClient(machServiceName: serviceName, timeout: .seconds(1))
    }

    private func clientConnected(
        to server: AnonymousDisplayRecoveryServer,
        timeout: Duration
    ) -> DisplayRecoveryClient {
        DisplayRecoveryClient(
            connectionFactory: { NSXPCConnection(listenerEndpoint: server.endpoint) },
            timeout: timeout
        )
    }

    private func isUnavailable(_ error: Error) -> Bool {
        guard let error = error as? DisplayRecoveryClientError else { return false }
        return switch error {
        case .unavailable: true
        case .invalidResponse, .timeout: false
        }
    }

    private func isTimeout(_ error: Error) -> Bool {
        guard let error = error as? DisplayRecoveryClientError else { return false }
        return switch error {
        case .timeout: true
        case .unavailable, .invalidResponse: false
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        predicate: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if predicate() { return true }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return predicate()
    }
}

@MainActor
private final class SuspendedDisplayRecoveryExchange {
    private var pending: CheckedContinuation<DisplayControlResponse, Error>?
    private var started: CheckedContinuation<Void, Never>?

    func suspend() async throws -> DisplayControlResponse {
        try await withCheckedThrowingContinuation { continuation in
            pending = continuation
            started?.resume()
            started = nil
        }
    }

    func waitUntilSuspended() async {
        guard pending == nil else { return }
        await withCheckedContinuation { started = $0 }
    }

    func finish(_ result: Result<DisplayControlResponse, Error>) {
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }
}

/// A real Foundation listener used only through an anonymous endpoint. It does
/// not register a launch agent, start the production helper, or touch displays.
private final class AnonymousDisplayRecoveryServer: NSObject, NSXPCListenerDelegate, DisplayRecoveryXPC, @unchecked Sendable {
    enum Mode {
        case reply(delay: TimeInterval)
        case replyAndInvalidate(delay: TimeInterval)
        case hold
        case operation(dropAcceptance: Bool)
    }

    private let listener: NSXPCListener
    private let mode: Mode
    private let responseData: Data
    private let lock = NSLock()
    private var connections: [NSXPCConnection] = []
    private var receivedRequests: [DisplayControlRequest] = []
    private var requestsReceived = 0
    private var repliesSent = 0
    private var heldReply: (@Sendable (Data) -> Void)?

    var endpoint: NSXPCListenerEndpoint { listener.endpoint }
    var operationIDs: [UUID] {
        lock.lock()
        defer { lock.unlock() }
        return receivedRequests.compactMap(\.operationID)
    }
    var mutationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return receivedRequests.filter(\.isMutation).count
    }

    var replyCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return repliesSent
    }

    private var hasReceivedRequest: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requestsReceived > 0
    }

    init(mode: Mode) {
        self.listener = NSXPCListener.anonymous()
        self.mode = mode
        self.responseData = (try? JSONEncoder().encode(
            DisplayControlResponse(displays: [], state: .idle, helperReady: true)
        )) ?? Data()
        super.init()
        listener.delegate = self
        listener.resume()
    }

    func stop() {
        listener.invalidate()
        lock.lock()
        let activeConnections = connections
        connections.removeAll()
        lock.unlock()
        activeConnections.forEach { $0.invalidate() }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: DisplayRecoveryXPC.self)
        connection.exportedObject = self
        lock.lock()
        connections.append(connection)
        lock.unlock()
        connection.resume()
        return true
    }

    func execute(_ data: Data, reply: @escaping @Sendable (Data) -> Void) {
        lock.lock()
        requestsReceived += 1
        let request = try? JSONDecoder().decode(DisplayControlRequest.self, from: data)
        if let request { receivedRequests.append(request) }
        lock.unlock()

        switch mode {
        case let .operation(dropAcceptance):
            guard let request, let id = request.operationID else { reply(responseData); return }
            if request.isMutation && dropAcceptance { return }
            let response = DisplayControlResponse(displays: [], state: request.isMutation ? .managing : .active,
                helperReady: true, operationID: id, operationStatus: request.isMutation ? .accepted : .completed)
            let encoded = (try? JSONEncoder().encode(response)) ?? Data()
            DispatchQueue.global().async {
                self.recordReply()
                reply(encoded)
            }

        case let .reply(delay):
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [responseData, weak self] in
                self?.recordReply()
                reply(responseData)
            }
        case let .replyAndInvalidate(delay):
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) { [responseData, weak self] in
                self?.recordReply()
                reply(responseData)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                self.invalidateLastConnection()
            }
        case .hold:
            lock.lock()
            heldReply = reply
            lock.unlock()
        }
    }

    func waitForRequest(timeout: Duration = .seconds(1)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if hasReceivedRequest { return true }
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return false }
        }
        return false
    }

    private func recordReply() {
        lock.lock()
        repliesSent += 1
        lock.unlock()
    }

    func releaseHeldReply() -> Bool {
        lock.lock()
        let reply = heldReply
        heldReply = nil
        if reply != nil {
            repliesSent += 1
        }
        lock.unlock()

        guard let reply else { return false }
        DispatchQueue.global(qos: .userInitiated).async { [responseData] in
            reply(responseData)
        }
        return true
    }

    private func invalidateLastConnection() {
        lock.lock()
        let connection = connections.last
        lock.unlock()
        connection?.invalidate()
    }
}
