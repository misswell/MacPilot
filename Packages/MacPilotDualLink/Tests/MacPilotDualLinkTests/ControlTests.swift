#if os(macOS)
@testable import MacPilotDualLink
import Foundation
import XCTest

@MainActor
final class ControlTests: XCTestCase {
    @MainActor private final class Fake {
        var checkContinuation: CheckedContinuation<Void, Error>?
        var enableContinuation: CheckedContinuation<Void, Error>?
        var checkStarted = false
        var enableStarted = false
        var starts = 0
        var stops = 0
        var restores = 0
        var recovery = false

        func operations() -> BridgeControl.Operations {
            BridgeControl.Operations(
                check: { _ in
                    self.checkStarted = true
                    try await withCheckedThrowingContinuation { self.checkContinuation = $0 }
                },
                start: { _ in self.starts += 1 },
                stop: { self.stops += 1 },
                enable: {
                    self.enableStarted = true
                    try await withCheckedThrowingContinuation { self.enableContinuation = $0 }
                },
                restore: { self.restores += 1; self.recovery = false },
                recoveryNeeded: { self.recovery }, ownership: { true }, snapshot: { TunnelStats() }
            )
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Timed out waiting for the fake operation")
    }

    func testImmediateShutdownNeverStartsQueuedUSBOrProxyOperations() async {
        let fake = Fake()
        let control = BridgeControl(operations: fake.operations())
        control.code = "12345678"
        control.start()
        control.shutdown()
        await waitUntil { !control.busy }
        XCTAssertFalse(fake.checkStarted)
        XCTAssertFalse(fake.enableStarted)
        XCTAssertFalse(control.running)
        XCTAssertEqual(fake.restores, 0)
    }

    func testDisablingBeforeTheConfirmedProxyChangeRunsLeavesSettingsAlone() async {
        let fake = Fake()
        let control = BridgeControl(operations: fake.operations())
        control.code = "12345678"
        control.start()
        await waitUntil { fake.checkContinuation != nil }
        fake.checkContinuation?.resume()
        await waitUntil { control.running }
        control.changeSystem(true)
        control.shutdown()
        await waitUntil { !control.busy }
        XCTAssertFalse(fake.enableStarted)
        XCTAssertEqual(fake.restores, 0)
        XCTAssertFalse(control.running)
    }

    func testShutdownDuringVerificationCannotStartBridge() async {
        let fake = Fake()
        let control = BridgeControl(operations: fake.operations())
        control.code = "12345678"
        control.start()
        await waitUntil { fake.checkContinuation != nil }
        control.shutdown()
        fake.checkContinuation?.resume()
        await waitUntil { !control.busy }
        XCTAssertFalse(control.running)
        XCTAssertEqual(control.code, "")
        XCTAssertEqual(fake.starts, 0)
        XCTAssertEqual(fake.restores, 0)
    }

    func testShutdownWaitsForEnableThenRestoresAndBlocksAnotherSession() async {
        let fake = Fake()
        let old = BridgeControl(operations: fake.operations())
        old.code = "12345678"
        old.start()
        await waitUntil { fake.checkContinuation != nil }
        fake.checkContinuation?.resume()
        await waitUntil { old.running }
        old.changeSystem(true)
        await waitUntil { fake.enableContinuation != nil }
        old.shutdown()

        let otherFake = Fake()
        otherFake.recovery = true
        let other = BridgeControl(operations: otherFake.operations())
        other.shutdown()
        XCTAssertEqual(otherFake.restores, 0)
        let third = BridgeControl(operations: otherFake.operations())
        third.code = "12345678"
        third.start()
        XCTAssertEqual(third.status, .busy)

        fake.recovery = true
        fake.enableContinuation?.resume()
        await waitUntil { !old.busy }
        XCTAssertEqual(fake.restores, 1)
        XCTAssertFalse(old.running)
        XCTAssertFalse(old.system)
        XCTAssertEqual(old.code, "")
    }

    func testDownloadShutdownIgnoresLateProgressAndCompletion() async {
        var finish: CheckedContinuation<DownloadProgress, Error>?
        var emit: (@Sendable (DownloadProgress) -> Void)?
        let control = DownloadControl(runner: { _, _, _, _, _, progress in
            emit = progress
            return try await withCheckedThrowingContinuation { finish = $0 }
        })
        control.source = "https://example.com/file"
        control.destination = URL(fileURLWithPath: "/tmp/duallink-test-file")
        control.code = "12345678"
        control.start()
        await waitUntil { finish != nil }
        control.shutdown()
        let progress = DownloadProgress(total: 1, received: 1, resumed: 0, macBytes: 1, phoneBytes: 0,
                                        macSpeed: 0, phoneSpeed: 0, macConnections: 0, phoneConnections: 0,
                                        retries: 0, seconds: 1, complete: true)
        emit?(progress)
        finish?.resume(returning: progress)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(control.running)
        XCTAssertNil(control.progress)
        XCTAssertEqual(control.code, "")
        XCTAssertEqual(control.state, .idle)
    }

    func testShutdownDoesNotRestoreUnownedRecoveryJournal() {
        let fake = Fake()
        fake.recovery = true
        let control = BridgeControl(operations: fake.operations())
        control.shutdown()
        XCTAssertEqual(fake.restores, 0)
        XCTAssertTrue(control.recovery)
    }
}
#endif
