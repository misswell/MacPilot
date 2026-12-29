@testable import MacPilotDualLink
import XCTest
import Foundation

final class RangeDownloadTests: XCTestCase {
    func testRangeHeadersRequireExactBoundariesStrongTagAndIdentityEncoding() throws {
        let head = "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 10-19/100\r\nContent-Length: 10\r\nETag: \"v1\"\r\n\r\n"
        func parse(_ s: String) throws -> RangeIdentity { try RangeIdentity.parse(s, start: 10, end: 19) }
        let good = try parse(head)
        XCTAssertEqual(good, RangeIdentity(length: 100, etag: "\"v1\""))
        XCTAssertNotEqual(good, try parse(head.replacingOccurrences(of: "v1", with: "v2")))
        for (key, value) in [("10-19","0-9"), ("/100","/19"), ("\"v1\"","W/\"v1\""), ("\"v1\"","abc"),
                             ("Length: 10","Length: 11"), ("ETag:", "Content-Encoding: gzip\r\nETag:"),
                             ("ETag:", "ETag: \"v1\"\r\nETag:")] {
            XCTAssertThrowsError(try parse(head.replacingOccurrences(of: key, with: value)))
        }
    }

    func testSchedulerFollowsThroughputWithoutStarvingSlowerPath() {
        var plan = RangePlan(8, both: true)
        XCTAssertEqual(plan.mac, 4)
        plan.adjust(macRate: 2, phoneRate: 8, activeMac: 4, activePhone: 4)
        XCTAssertEqual(plan.mac, 3)
        for _ in 0..<8 { plan.adjust(macRate: 0, phoneRate: 4, activeMac: 3, activePhone: 5) }
        XCTAssertEqual(plan.mac, 2)
        for _ in 0..<8 { plan.adjust(macRate: 9, phoneRate: 0, activeMac: 2, activePhone: 6) }
        XCTAssertEqual(plan.mac, 6)
        var solo = RangePlan(8, both: false)
        solo.adjust(macRate: 6, phoneRate: 0, activeMac: 8, activePhone: 0)
        XCTAssertEqual(solo.mac, 8)
    }

    func testOneSampleBurstDoesNotRetireAHealthyConnection() {
        var p = RangePlan(8, both: true)
        p.adjust(macRate: 5, phoneRate: 3, activeMac: 4, activePhone: 4)
        XCTAssertEqual(p.mac, 4)
        p.adjust(macRate: 3, phoneRate: 5, activeMac: 4, activePhone: 4)
        XCTAssertEqual(p.mac, 4)
        p.adjust(macRate: 3, phoneRate: 5, activeMac: 4, activePhone: 4)
        XCTAssertEqual(p.mac, 3)
    }

    func testDownloadListenersAreSeparateAndRejectUntrustedTargets() throws {
        let a = HTTPSBridge(), b = HTTPSBridge()
        defer { a.stop(); b.stop() }
        func start(_ bridge: HTTPSBridge, _ ip: String, _ viaPhone: Bool = false) throws -> UInt16 {
            try bridge.startDownload(host: "example.org", ip: ip, phone: viaPhone, code: "")
        }
        XCTAssertThrowsError(try start(a, "127.0.0.1"))
        XCTAssertThrowsError(try start(a, "1.1.1.1", true))
        let one = try start(a, "1.1.1.1")
        XCTAssertNotEqual(one, 0)
        XCTAssertNotEqual(one, try start(b, "1.1.1.1"))
    }
}
