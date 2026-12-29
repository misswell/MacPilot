import Combine
import Foundation
import Testing
@testable import PilotNest

@MainActor
private final class FakeDualLinkTunnel: DualLinkTunnel {
    private let running = CurrentValueSubject<Bool, Never>(false)
    var runningPublisher: AnyPublisher<Bool, Never> { running.eraseToAnyPublisher() }
    var starts = 0
    var stops = 0
    var onStop: (() -> Void)?
    func start() { starts += 1; running.send(true) }
    func stop() { stops += 1; onStop?(); running.send(false) }
    func fail() { running.send(false) }
}

@MainActor
struct DualLinkControllerTests {
    @Test func disabledLifecycleNeverConstructsOrStopsATunnel() throws {
        let name = "DualLink-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("preserved", forKey: "otherFeature")
        let fake = FakeDualLinkTunnel()
        var builds = 0
        let controller = DualLinkController(defaults: defaults, makeTunnel: { builds += 1; return fake })
        #expect(!controller.enabled)
        #expect(controller.tunnel == nil)
        controller.applicationStateChanged(isActive: true)
        controller.applicationStateChanged(isActive: false)
        controller.applicationStateChanged(isActive: true)
        controller.start()
        controller.stop()
        controller.setEnabled(false)
        #expect(builds == 0)
        #expect(fake.starts == 0)
        #expect(fake.stops == 0)
        #expect(defaults.string(forKey: "otherFeature") == "preserved")
    }

    @Test func disableStopsAndReleasesAndReenableBuildsANewTunnel() throws {
        let name = "DualLink-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var builds = 0
        var stops = 0
        weak var first: FakeDualLinkTunnel?
        var idle = false
        let controller = DualLinkController(defaults: defaults, makeTunnel: {
            builds += 1
            let tunnel = FakeDualLinkTunnel()
            tunnel.onStop = { stops += 1 }
            if builds == 1 { first = tunnel }
            return tunnel
        }, getIdleTimerDisabled: { idle }, setIdleTimerDisabled: { idle = $0 })
        controller.setEnabled(true)
        #expect(builds == 1)
        #expect(first?.starts == 0)
        controller.applicationStateChanged(isActive: true)
        controller.start()
        #expect(first?.starts == 1)
        #expect(idle)
        controller.setEnabled(false)
        #expect(stops == 1)
        #expect(first == nil)
        #expect(controller.tunnel == nil)
        #expect(!idle)
        controller.applicationStateChanged(isActive: false)
        controller.applicationStateChanged(isActive: true)
        #expect(builds == 1)
        controller.setEnabled(true)
        #expect(builds == 2)
        controller.start()
        #expect(idle)
    }

    @Test func backgroundAndFailureRestorePriorIdleStateAndRequireRestart() throws {
        let name = "DualLink-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let tunnel = FakeDualLinkTunnel()
        var idle = true
        var writes: [Bool] = []
        let controller = DualLinkController(defaults: defaults, makeTunnel: { tunnel },
                                            getIdleTimerDisabled: { idle },
                                            setIdleTimerDisabled: { idle = $0; writes.append($0) })
        controller.setEnabled(true)
        controller.applicationStateChanged(isActive: true)
        #expect(tunnel.starts == 0)
        controller.start()
        controller.applicationStateChanged(isActive: false)
        #expect(tunnel.stops == 1)
        #expect(idle)
        controller.start()
        controller.applicationStateChanged(isActive: true)
        #expect(tunnel.starts == 1)
        idle = false
        controller.start()
        #expect(idle)
        tunnel.fail()
        #expect(!idle)
        controller.start()
        controller.stop()
        #expect(!idle)
        #expect(writes == [true, true, true, false, true, false])
    }

    @Test func oldTunnelEventsCannotChangeIdleStateAfterDisable() throws {
        let name = "DualLink-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let old = FakeDualLinkTunnel()
        let replacement = FakeDualLinkTunnel()
        var builds = 0
        var idle = false
        let controller = DualLinkController(defaults: defaults, makeTunnel: {
            builds += 1
            return builds == 1 ? old : replacement
        }, getIdleTimerDisabled: { idle }, setIdleTimerDisabled: { idle = $0 })
        controller.setEnabled(true)
        controller.applicationStateChanged(isActive: true)
        controller.start()
        controller.setEnabled(false)
        controller.setEnabled(true)
        controller.start()
        #expect(idle)
        old.fail()
        #expect(idle)
        controller.stop()
        #expect(!idle)
        old.start()
        #expect(!idle)
    }

}

#if targetEnvironment(simulator)
import Darwin
import MacPilotDualLink

extension DualLinkControllerTests {
    // Exercise the same listener and PING exchange as usbmuxd without any
    // external connection, system proxy changes or need for a paired device.
    @Test func realLoopbackSessionStopsOnBackgroundAndRebindsOnRequest() async throws {
        let name = "DualLink-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var idle = false
        let controller = DualLinkController(defaults: defaults, getIdleTimerDisabled: { idle },
                                            setIdleTimerDisabled: { idle = $0 })
        controller.applicationStateChanged(isActive: true)
        controller.setEnabled(true)
        defer { controller.setEnabled(false) }
        let phone = try #require(controller.tunnel as? PhoneTunnel)
        #expect(!phone.running)
        controller.start()
        let code = try #require(phone.sessionCode)
        #expect(code.utf8.count == 8)
        try await Self.verifyPing(code)
        controller.applicationStateChanged(isActive: false)
        #expect(!phone.running)
        #expect(phone.sessionCode == nil)
        #expect(!idle)
        controller.applicationStateChanged(isActive: true)
        #expect(!phone.running)
        controller.start()
        #expect(phone.running)
        let nextCode = try #require(phone.sessionCode)
        try await Self.verifyPing(nextCode)
        controller.setEnabled(false)
        #expect(!phone.running)
        #expect(phone.sessionCode == nil)
        #expect(!idle)
    }

    // Blocking socket calls must not occupy a Swift cooperative executor thread.
    nonisolated private static func verifyPing(_ code: String) async throws {
        let response: [UInt8] = try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result { try ping(code) })
            }
        }
        #expect(response == Array("OK\r\n\r\n".utf8))
    }

    private struct ProbeFailure: Error {
        let stage: String
        let errorNumber: Int32
    }

    nonisolated private static func ping(_ code: String) throws -> [UInt8] {
        // Match USBTransport.verifySession's single six-second budget, including partial reads.
        let deadline = ProcessInfo.processInfo.systemUptime + 6
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw ProbeFailure(stage: "socket", errorNumber: errno) }
        defer { close(fd) }
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw ProbeFailure(stage: "setsockopt", errorNumber: errno) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(39358).bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f000001).bigEndian)
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard status == 0 else { throw ProbeFailure(stage: "connect", errorNumber: errno) }
        let request = Array("TWIN1 \(code) PING\r\n\r\n".utf8)
        var sent = 0
        while sent < request.count {
            let count = request.withUnsafeBytes { send(fd, $0.baseAddress!.advanced(by: sent), $0.count - sent, 0) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { throw ProbeFailure(stage: "send", errorNumber: errno) }
            sent += count
        }
        var response: [UInt8] = []
        while response.count < 6 {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw ProbeFailure(stage: "read", errorNumber: ETIMEDOUT) }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, Int32((remaining * 1000).rounded(.up)))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { throw ProbeFailure(stage: "poll", errorNumber: ready == 0 ? ETIMEDOUT : errno) }
            var byte: UInt8 = 0
            let count = recv(fd, &byte, 1, MSG_DONTWAIT)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count >= 0 else { throw ProbeFailure(stage: "recv", errorNumber: errno) }
            if count == 0 { break }
            response.append(byte)
        }
        return response
    }
}
#endif
