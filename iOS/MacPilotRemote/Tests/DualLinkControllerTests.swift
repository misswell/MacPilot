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
        let replied = await Task.detached { Self.ping(code) }.value
        #expect(replied)
        controller.applicationStateChanged(isActive: false)
        #expect(!phone.running)
        #expect(phone.sessionCode == nil)
        #expect(!idle)
        controller.applicationStateChanged(isActive: true)
        #expect(!phone.running)
        controller.start()
        #expect(phone.running)
        controller.setEnabled(false)
        #expect(!phone.running)
        #expect(phone.sessionCode == nil)
        #expect(!idle)
    }

    nonisolated private static func ping(_ code: String) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else { return false }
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
        guard status == 0 else { return false }
        let request = Array("TWIN1 \(code) PING\r\n\r\n".utf8)
        guard request.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == request.count else { return false }
        var response = [UInt8](repeating: 0, count: 6)
        let count = response.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_WAITALL) }
        return count == response.count && response == Array("OK\r\n\r\n".utf8)
    }
}
#endif
