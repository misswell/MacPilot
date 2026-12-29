@testable import MacPilotDualLink
import Foundation
import XCTest

final class SOCKSRequestTests: XCTestCase {
    private func domain(_ value: String, port: [UInt8] = [1, 187]) -> [UInt8] {
        let bytes = Array(value.utf8)
        return [5, 1, 0, 3, UInt8(bytes.count)] + bytes + port
    }

    func testAnonymousMethodSelection() {
        XCTAssertTrue(SOCKSRequest.supportsAnonymous(version: 5, methods: [2, 0]))
        XCTAssertFalse(SOCKSRequest.supportsAnonymous(version: 5, methods: [2]))
        XCTAssertFalse(SOCKSRequest.supportsAnonymous(version: 5, methods: []))
        XCTAssertFalse(SOCKSRequest.supportsAnonymous(version: 4, methods: [0]))
    }

    func testPublicTargetsAndExactPort() throws {
        XCTAssertEqual(try SOCKSRequest.host([5, 1, 0, 1, 8, 8, 8, 8, 1, 187]), "8.8.8.8")
        XCTAssertEqual(try SOCKSRequest.host(domain("Example.COM")), "example.com")
        XCTAssertEqual(try SOCKSRequest.host(domain("8.8.8.8")), "8.8.8.8")
        XCTAssertThrowsError(try SOCKSRequest.host(domain("example.com", port: [0, 80])))
        XCTAssertThrowsError(try SOCKSRequest.host([5, 1, 0, 1, 127, 0, 0, 1, 1, 187]))
        XCTAssertThrowsError(try SOCKSRequest.host(domain("192.168.1.1")))
        XCTAssertThrowsError(try SOCKSRequest.host(domain("127.1")))
    }

    func testRejectUnsupportedAndMalformedRequests() {
        let bad: [[UInt8]] = [
            [], [5, 3, 0, 1, 8, 8, 8, 8, 1, 187], [5, 1, 1, 1, 8, 8, 8, 8, 1, 187],
            [5, 1, 0, 4] + [UInt8](repeating: 0, count: 18),
            [5, 1, 0, 1, 8, 8, 8, 8, 1, 187, 0],
            [5, 1, 0, 3, 3, 97, 98, 1, 187],
            domain("device.local"), domain("foo.localhost"), domain("-bad.example"),
            domain("bad..example"), domain("example.com\0evil")
        ]
        for request in bad { XCTAssertThrowsError(try SOCKSRequest.host(request)) }
    }

    func testRepliesUseIPv4UnspecifiedAddress() {
        XCTAssertEqual(SOCKSRequest.response(success: true), [5, 0, 0, 1, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(SOCKSRequest.response(success: false), [5, 1, 0, 1, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(SOCKSRequest.response(success: false, failure: 7), [5, 7, 0, 1, 0, 0, 0, 0, 0, 0])
    }
}
