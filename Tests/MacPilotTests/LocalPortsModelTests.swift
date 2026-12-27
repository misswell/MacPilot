import Darwin
import Foundation
import MacPilotLocalPortsCore
import Testing
@testable import MacPilot

@MainActor
struct LocalPortsModelTests {
    @Test func visibleSessionLoadsOnceAndStopsItsPolling() async throws {
        let snapshot = LocalPortSnapshot(activities: [fixtureActivity()])
        let environment = makeEnvironment(snapshot: snapshot)
        let model = LocalPortsModel(environment: environment)

        model.startVisibleSession()
        model.refreshNow()
        #expect(model.isRefreshing)

        for _ in 0..<100 where model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.snapshot.portCount == 1)

        model.stopVisibleSession()
        #expect(!model.isRefreshing)
        model.shutdown()
        #expect(model.pendingClosePlan == nil)
    }

    @Test func oldScanResultIsIgnoredAfterVisibleSessionStops() async throws {
        let snapshot = LocalPortSnapshot(activities: [fixtureActivity()])
        let environment = makeEnvironment(snapshot: snapshot, delay: .milliseconds(80))
        let model = LocalPortsModel(environment: environment)

        model.startVisibleSession()
        model.stopVisibleSession()
        try await Task.sleep(for: .milliseconds(120))

        #expect(model.snapshot.activities.isEmpty)
        #expect(!model.isRefreshing)
    }

    @Test func repeatedRefreshDoesNotOverlapAndReentryRefreshesImmediately() async throws {
        let snapshot = LocalPortSnapshot(activities: [fixtureActivity()])
        let recorder = ScanRecorder(snapshot: snapshot, delay: .milliseconds(25))
        let model = LocalPortsModel(environment: makeEnvironment(scan: { recorder.scan() }))

        model.startVisibleSession()
        model.refreshNow()
        for _ in 0..<100 where model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.calls == 1)
        #expect(recorder.maximumActive == 1)

        model.stopVisibleSession()
        model.startVisibleSession()
        for _ in 0..<100 where model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.calls == 2)
        model.shutdown()
    }

    @Test func openingThePageDuringAMenuScanAdoptsItAndClearsRefreshingOnSuccess() async throws {
        let snapshot = LocalPortSnapshot(activities: [fixtureActivity()])
        let scan = PausableScan()
        let model = LocalPortsModel(environment: makeEnvironment(scan: { try scan.scan() }))
        defer { model.shutdown(); scan.releaseAll() }

        model.refreshForMenu(maxAge: 0, allowsRefresh: true)
        for _ in 0..<200 where scan.calls == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.isRefreshing)

        model.startVisibleSession()
        #expect(model.isRefreshing)
        scan.succeed(with: snapshot)
        for _ in 0..<200 where model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.isRefreshing)
        #expect(model.snapshot.portCount == 1)
        #expect(model.lastRefresh != nil)

        model.refreshNow()
        for _ in 0..<200 where scan.calls < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(scan.calls == 2)
        scan.succeed(with: snapshot)
        for _ in 0..<200 where model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.isRefreshing)
        model.stopVisibleSession()
    }

    @Test func openingThePageDuringAFailingMenuScanStillClearsRefreshingAndReportsTheError() async throws {
        let scan = PausableScan()
        let model = LocalPortsModel(environment: makeEnvironment(scan: { try scan.scan() }))
        defer { model.shutdown(); scan.releaseAll() }

        model.refreshForMenu(maxAge: 0, allowsRefresh: true)
        for _ in 0..<200 where scan.calls == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.isRefreshing)

        model.startVisibleSession()
        scan.fail(with: LocalPortScanError.commandFailed(command: "lsof", status: 2))
        for _ in 0..<200 where model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!model.isRefreshing)
        #expect(model.lastScanError == .commandFailed(command: "lsof", status: 2))
        #expect(model.lastRefresh == nil)
        model.stopVisibleSession()
    }

    @Test func hiddenMenuEvaluationsNeverScanEvenAfterTheSnapshotExpires() async throws {
        let recorder = ScanRecorder(snapshot: .empty)
        let model = LocalPortsModel(environment: makeEnvironment(scan: { recorder.scan() }))
        defer { model.shutdown() }

        for _ in 0..<100 {
            model.refreshForMenu(maxAge: 0, allowsRefresh: false)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.calls == 0)

        model.refreshForMenu(maxAge: 0, allowsRefresh: true)
        for _ in 0..<200 where model.lastRefresh == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.calls == 1)
        for _ in 0..<100 {
            model.refreshForMenu(maxAge: 0, allowsRefresh: false)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(recorder.calls == 1)
    }

    @Test func menuRefreshFillsTheSnapshotWithoutOpeningThePage() async throws {
        let snapshot = LocalPortSnapshot(activities: [fixtureActivity()])
        let recorder = ScanRecorder(snapshot: snapshot)
        let model = LocalPortsModel(environment: makeEnvironment(scan: { recorder.scan() }))

        model.refreshForMenu(maxAge: 0, allowsRefresh: true)
        for _ in 0..<200 where model.snapshot.activities.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.snapshot.portCount == 1)
        #expect(recorder.calls == 1)
        #expect(model.lastRefresh != nil)
        model.shutdown()
    }

    @Test func menuRefreshWithinItsTTLStartsNoSecondScan() async throws {
        let snapshot = LocalPortSnapshot(activities: [fixtureActivity()])
        let recorder = ScanRecorder(snapshot: snapshot)
        let model = LocalPortsModel(environment: makeEnvironment(scan: { recorder.scan() }))

        model.refreshForMenu(maxAge: 60, allowsRefresh: true)
        for _ in 0..<200 where recorder.calls == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.refreshForMenu(maxAge: 60, allowsRefresh: true)
        model.refreshForMenu(maxAge: 60, allowsRefresh: true)
        try await Task.sleep(for: .milliseconds(40))
        #expect(recorder.calls == 1)
        #expect(recorder.maximumActive == 1)

        model.refreshForMenu(maxAge: 0, allowsRefresh: true)
        for _ in 0..<200 where recorder.calls < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.calls == 2)
        model.shutdown()
    }

    @Test func failedMenuScansBackOffWithoutPretendingTheSnapshotIsFresh() async throws {
        let recorder = ScanRecorder(snapshot: .empty)
        var now: TimeInterval = 100
        let model = LocalPortsModel(environment: makeEnvironment(scan: {
            _ = recorder.scan()
            throw LocalPortScanError.commandFailed(command: "lsof", status: 2)
        }), clock: { now })
        defer { model.shutdown() }
        model.refreshForMenu(maxAge: 0, allowsRefresh: true)
        for _ in 0..<200 where model.lastScanError == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.calls == 1)
        #expect(model.lastRefresh == nil)
        for _ in 0..<10 {
            model.startVisibleSession()
            model.stopVisibleSession()
        }
        #expect(recorder.calls == 1)
        for _ in 0..<100 { model.refreshForMenu(maxAge: 0, allowsRefresh: true) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.calls == 1)
        now = 110
        model.refreshForMenu(maxAge: 0, allowsRefresh: true)
        for _ in 0..<200 where recorder.calls < 2 || model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(recorder.calls == 2)
        now = 120
        for _ in 0..<100 { model.refreshForMenu(maxAge: 0, allowsRefresh: true) }
        try await Task.sleep(for: .milliseconds(30))
        #expect(recorder.calls == 2)
    }

    @Test func successfulCloseClearsPlanAndRefreshesSnapshot() async throws {
        let activity = fixtureActivity()
        let recorder = ScanRecorder(snapshot: LocalPortSnapshot(activities: [activity]))
        let signals = SignalRecorder()
        let environment = LocalPortCloseEnvironment(
            scan: {
                let snapshot = recorder.scan()
                return signals.values.isEmpty ? snapshot : .empty
            },
            listenerScan: { signals.values.isEmpty ? [activity.listener] : [] },
            identity: { pid in LocalPortProcessIdentity(pid: pid, uid: 501, startSeconds: 100, startMicroseconds: 1, executablePath: CommandLine.arguments.first ?? "/usr/bin/true") },
            signal: { _, signal in signals.record(signal); return 0 },
            sleep: { _ in },
            currentUID: { 501 },
            currentPID: { 999 }
        )
        let model = LocalPortsModel(environment: environment)
        defer { model.shutdown() }

        model.startVisibleSession()
        try await waitForRefresh(toFinish: model)
        try #require(model.snapshot.activities.first?.process.pid == activity.process.pid)
        model.prepareClose(for: activity)
        for _ in 0..<100 where model.pendingClosePlan == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.pendingClosePlan != nil)

        model.confirmClose()
        // The close result starts an asynchronous refresh. Wait for the
        // refreshed snapshot before inspecting scans on the worker queue.
        for _ in 0..<100 where model.isClosing || model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!model.isClosing && !model.isRefreshing)
        #expect(signals.values == [Int32(SIGTERM)])
        #expect(model.pendingClosePlan == nil)
        #expect(model.lastCloseResult?.portFree == true)
        #expect(recorder.calls >= 4)
        #expect(model.snapshot.activities.isEmpty)
    }

    @Test func failedCloseClearsPendingPlanWithoutSendingASecondSignal() async throws {
        let activity = fixtureActivity()
        let sequence = ScanSequence(values: [
            LocalPortSnapshot(activities: [activity]),
            LocalPortSnapshot(activities: [activity]),
            .empty,
        ])
        let model = LocalPortsModel(environment: makeEnvironment(scan: { sequence.next() }))

        model.startVisibleSession()
        try await waitForRefresh(toFinish: model)
        model.prepareClose(for: activity)
        for _ in 0..<100 where model.pendingClosePlan == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.pendingClosePlan != nil)

        model.confirmClose()
        for _ in 0..<100 where model.isClosing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.pendingClosePlan == nil)
        #expect(model.lastCloseError == .processDisappeared(pid: activity.process.pid))
        model.shutdown()
    }

    @Test func forceKillConfirmationSendsSigkill() async throws {
        let activity = fixtureActivity()
        let signals = SignalRecorder()
        let environment = LocalPortCloseEnvironment(
            scan: { LocalPortSnapshot(activities: signals.values.isEmpty ? [activity] : []) },
            listenerScan: { signals.values.isEmpty ? [activity.listener] : [] },
            identity: { pid in LocalPortProcessIdentity(pid: pid, uid: 501, startSeconds: 100, startMicroseconds: 1, executablePath: CommandLine.arguments.first ?? "/usr/bin/true") },
            signal: { _, signal in signals.record(signal); return 0 },
            sleep: { _ in },
            currentUID: { 501 },
            currentPID: { 999 }
        )
        let model = LocalPortsModel(environment: environment)
        defer { model.shutdown() }

        model.startVisibleSession()
        try await waitForRefresh(toFinish: model)
        model.prepareClose(for: activity)
        for _ in 0..<100 where model.pendingClosePlan == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.pendingClosePlan != nil)

        model.refreshNow()
        try await waitForRefresh(toFinish: model)
        try #require(!model.isRefreshing)
        #expect(model.snapshot.activities.first?.process.pid == activity.process.pid)

        model.confirmClose(forceKill: true)
        for _ in 0..<100 where model.isClosing {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(signals.values == [Int32(SIGKILL)])
        #expect(model.lastCloseResult?.forceKill == true)
        #expect(model.lastCloseResult?.portFree == true)
    }

    private func makeEnvironment(
        snapshot: LocalPortSnapshot,
        delay: Duration = .milliseconds(1)
    ) -> LocalPortCloseEnvironment {
        makeEnvironment {
            Thread.sleep(forTimeInterval: delay == .milliseconds(1) ? 0.001 : 0.08)
            return snapshot
        }
    }

    private func makeEnvironment(
        scan: @escaping @Sendable () throws -> LocalPortSnapshot
    ) -> LocalPortCloseEnvironment {
        LocalPortCloseEnvironment(
            scan: scan,
            listenerScan: { [] },
            identity: { pid in LocalPortProcessIdentity(pid: pid, uid: 501, startSeconds: 100, startMicroseconds: 1, executablePath: CommandLine.arguments.first ?? "/usr/bin/true") },
            signal: { _, _ in 0 },
            sleep: { duration in try await Task.sleep(for: duration) },
            currentUID: { 501 },
            currentPID: { 999 }
        )
    }

    private func waitForRefresh(toFinish model: LocalPortsModel) async throws {
        for _ in 0..<100 where model.isRefreshing {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func fixtureActivity() -> LocalPortActivity {
        let listener = LocalPortListener(
            pid: 42,
            command: "node",
            uid: 501,
            user: "me",
            port: 3000,
            addresses: ["127.0.0.1"]
        )
        let process = LocalPortProcess(
            pid: 42,
            ppid: 1,
            command: "node",
            executablePath: CommandLine.arguments.first ?? "/usr/bin/true",
            uid: 501,
            user: "me",
            cwd: "/tmp/project",
            uptime: "5m",
            rawElapsedTime: "05:30",
            arguments: "node server.js"
        )
        let owner = LocalPortOwner(label: "Project", category: .project, confidence: .high, reason: .unknown)
        return LocalPortActivity(
            listener: listener,
            process: process,
            parentChain: [],
            project: nil,
            application: nil,
            scope: .local,
            owner: owner
        )
    }

    private final class ScanRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private let snapshot: LocalPortSnapshot
        private let delay: Duration
        private(set) var calls = 0
        private(set) var active = 0
        private(set) var maximumActive = 0

        init(snapshot: LocalPortSnapshot, delay: Duration = .milliseconds(1)) {
            self.snapshot = snapshot
            self.delay = delay
        }

        func scan() -> LocalPortSnapshot {
            lock.lock()
            calls += 1
            active += 1
            maximumActive = max(maximumActive, active)
            lock.unlock()
            Thread.sleep(forTimeInterval: delay == .milliseconds(1) ? 0.001 : 0.025)
            lock.lock()
            active -= 1
            lock.unlock()
            return snapshot
        }
    }

    private final class SignalRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Int32] = []

        var values: [Int32] { lock.withLock { storage } }

        func record(_ signal: Int32) {
            lock.withLock { storage.append(signal) }
        }
    }

    private final class PausableScan: @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var callCount = 0
        private var result: Result<LocalPortSnapshot, Error> = .success(.empty)

        var calls: Int { lock.withLock { callCount } }

        func succeed(with snapshot: LocalPortSnapshot) {
            lock.withLock { result = .success(snapshot) }
            gate.signal()
        }

        func fail(with error: LocalPortScanError) {
            lock.withLock { result = .failure(error) }
            gate.signal()
        }

        func releaseAll() {
            gate.signal()
            gate.signal()
        }

        func scan() throws -> LocalPortSnapshot {
            lock.withLock { callCount += 1 }
            gate.wait()
            return try lock.withLock { try result.get() }
        }
    }

    private final class ScanSequence: @unchecked Sendable {
        private let lock = NSLock()
        private let values: [LocalPortSnapshot]
        private var index = 0

        init(values: [LocalPortSnapshot]) {
            self.values = values
        }

        func next() -> LocalPortSnapshot {
            lock.lock()
            defer { lock.unlock() }
            let value = values[min(index, values.count - 1)]
            index += 1
            return value
        }
    }
}
