@testable import MacPilotDualLink
import Foundation
import XCTest

final class BridgeTests: XCTestCase {
    func testHandshakePreservesTargetAndRejectsExtraLines() {
        for target in ["PING", "1.1.1.1", "repo.huaweicloud.com"] {
            XCTAssertEqual(TunnelHandshake.parse(Data("TWIN1 01234567 \(target)\r\n\r\n".utf8))?.last, target)
        }
        XCTAssertNil(TunnelHandshake.parse(Data("TWIN1 01234567 PING\r\n".utf8)))
        XCTAssertNil(TunnelHandshake.parse(Data("TWIN1 01234567 PING\r\nextra\r\n\r\n".utf8)))
    }

    func testProductionModeRejectsLabAndNonNumericCodesBeforeConnecting() {
        for code in ["LAB", "", "1234", "123456789", "123456７8", "1 234567", "1234567A"] {
            XCTAssertNil(TunnelHandshake.parse(Data("TWIN1 \(code) PING\r\n\r\n".utf8)))
            XCTAssertThrowsError(try HTTPSBridge().start(code: code))
            XCTAssertThrowsError(try HTTPSBridge().startDownload(
                host: "example.org", ip: "1.1.1.1", phone: true, code: code))
        }
    }

    func testLoopbackListenerCanStopAndImmediatelyRebindWithoutAStaleOwner() throws {
        let server = LocalStreamServer()
        defer { server.stop() }
        let port = try server.start(port: 0, limit: 2) { _ in }
        for _ in 0..<30 {
            server.stop()
            server.stop()
            XCTAssertEqual(try server.start(port: port, limit: 2) { _ in }, port)
            XCTAssertThrowsError(try server.start(port: port, limit: 2) { _ in })
        }
        server.stop()
        let next = LocalStreamServer()
        defer { next.stop() }
        XCTAssertEqual(try next.start(port: port, limit: 2) { _ in }, port)
    }

    func testConnectParsesAuthorityOnlyAndRejectsOtherPorts() throws {
        let valid = "CONNECT Example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"
        XCTAssertEqual(try ConnectRequest.host(Data(valid.utf8)), "example.com")
        for first in ["GET / HTTP/1.1", "CONNECT example.com:80 HTTP/1.1", "CONNECT bad@x.com:443 HTTP/1.1",
                      "CONNECT host.local:443 HTTP/1.1", "CONNECT bad..com:443 HTTP/1.1",
                      "CONNECT /path.com:443 HTTP/1.1", "CONNECT [::1]:443 HTTP/1.1"] {
            XCTAssertThrowsError(try ConnectRequest.host(Data((first + "\r\n\r\n").utf8)))
        }
        XCTAssertThrowsError(try ConnectRequest.host(Data(valid.dropLast().utf8)))
    }

    func testPublicAddressGuards() {
        for value in ["0.0.0.0", "127.0.0.1", "10.0.0.1", "172.31.1.1", "192.168.1.1", "169.254.169.254",
                      "100.64.1.1", "198.18.0.1", "192.0.2.1", "224.0.0.1", "255.255.255.255", "::1", "127.1"] {
            XCTAssertFalse(PublicIPv4.allowed(value))
        }
        XCTAssertTrue(PublicIPv4.allowed("1.1.1.1"))
    }

    func testConnectionReservationsAndUSBFailure() {
        let balance = TunnelBalance()
        let batch = (0..<8).map { _ in balance.reserve(.both, host: "example.org") }
        XCTAssertEqual(batch.filter { $0.phone }.count, 4)
        balance.fallback(batch[1])
        XCTAssertEqual(balance.snapshot.fallbacks, 1)
        XCTAssertEqual(balance.snapshot.phone.active, 3)
        XCTAssertEqual(balance.snapshot.mac.active, 5)
        let extra = balance.reserve(.both, host: "example.org")
        XCTAssertFalse(extra.phone)
        for ticket in batch + [extra] { balance.finish(ticket) }
        XCTAssertEqual(balance.snapshot.mac.active + balance.snapshot.phone.active, 0)
    }

    private final class Clock: @unchecked Sendable { var now: Double = 10 }

    func testRecentTrafficOutweighsStaleConnections() {
        let clock = Clock()
        let b = TunnelBalance { clock.now }
        let first = b.reserve(.both, host: "a.example")
        let idle = b.reserve(.both, host: "a.example")
        XCTAssertFalse(first.phone)
        XCTAssertTrue(idle.phone)
        clock.now += 2
        b.tally(first, up: 0, down: 200000)
        clock.now += 1
        b.tally(first, up: 0, down: 800000)
        XCTAssertEqual(b.snapshot.mac.speed, 1, accuracy: 0.001)
        XCTAssertEqual(b.snapshot.mac.bulk, 1)
        XCTAssertEqual(b.snapshot.mac.busy, 1)
        XCTAssertTrue(b.reserve(.both, host: "b.example").phone)
        clock.now += 2
        XCTAssertEqual(b.snapshot.mac.busy, 0)
        XCTAssertEqual(b.snapshot.mac.speed, 0)
        b.finish(first)
        b.finish(first)
        XCTAssertEqual(b.snapshot.mac.active, 0)
    }

    func testSameDestinationPairSplitsEvenWithOtherAppTraffic() {
        let b = TunnelBalance()
        for _ in 0..<5 { _ = b.reserve(.mac, host: "first.example") }
        let one = b.reserve(.both, host: "second.example")
        let two = b.reserve(.both, host: "second.example")
        XCTAssertNotEqual(one.phone, two.phone)
        b.tally(one, up: 1, down: 256)
        XCTAssertEqual(b.snapshot.phone.bulk, 0)
    }

    func testSystemRestorePreservesOtherApplicationsChanges() throws {
        let text = "Enabled: Yes\nServer: 127.0.0.1\nPort: 7890\nAuthenticated Proxy Enabled: 0\n"
        let original = try SystemProxy.parseProxy(text)
        XCTAssertThrowsError(try SystemProxy.parseProxy(text.replacingOccurrences(of: "Enabled: 0", with: "Enabled: 1")))
        XCTAssertThrowsError(try SystemProxy.parseProxy(text + "Port: 7891\n"))
        let ours = SystemProxy.Proxy(enabled: true, host: "127.0.0.1", port: 39891)
        let other = SystemProxy.Proxy(enabled: true, host: "127.0.0.1", port: 8888)
        XCTAssertEqual(SystemProxy.recoveryDecision(current: ours, original: original, restoring: false), .restoreTemporary)
        XCTAssertEqual(SystemProxy.recoveryDecision(current: original, original: original, restoring: false), .alreadyRestored)
        XCTAssertEqual(SystemProxy.recoveryDecision(current: other, original: original, restoring: true), .conflict)
        let disabled = SystemProxy.Proxy(enabled: false, host: "127.0.0.1", port: 7890)
        XCTAssertEqual(SystemProxy.recoveryDecision(current: original, original: disabled, restoring: true), .finishDisabling)
        XCTAssertEqual(SystemProxy.recoveryDecision(current: original, original: disabled, restoring: false), .conflict)
    }

    func testWiredOnlyEvenIfThePhoneAlsoAppearsAsWireless() throws {
        let wifi: [String: Any] = ["DeviceID": UInt32(1), "Properties": ["ConnectionType": "Network"]]
        let usb: [String: Any] = ["DeviceID": UInt32(2), "Properties": ["ConnectionType": "USB"]]
        XCTAssertEqual(try USBTransport.wiredDevice(in: ["DeviceList": [wifi, usb]]), 2)
        XCTAssertThrowsError(try USBTransport.wiredDevice(in: ["DeviceList": [wifi]]))
        XCTAssertThrowsError(try USBTransport.wiredDevice(in: ["DeviceList": [usb, usb]]))
    }

}
