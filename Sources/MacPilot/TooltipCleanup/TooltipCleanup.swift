import AppKit
import Combine

@MainActor
final class TooltipCleanup: ObservableObject, ManagedFeature, FeatureResourceReporting {
    let identifier = "tooltipCleanup"
    private let poll = BackgroundTask()
    private let redraws = BackgroundTask()
    @Published private(set) var following: TooltipWindow?
    private var tracker = TooltipTracker()
    private var pending: Set<CGWindowID> = []
    private var previousSample: TimeInterval?
    @Published private(set) var needsPermission = false
    @Published private(set) var disappeared = 0
    @Published private(set) var remaining = 0

    var isRunning: Bool { poll.isRunning }
    var diagnosticTaskCount: Int { (isRunning ? 1 : 0) + (redraws.isRunning ? 1 : 0) }
    var diagnosticObserverCount: Int { 0 }

    func start() {
        guard !isRunning else { return }
        poll.startAsync(interval: .seconds(2)) { [weak self] in await self?.tick() }
    }

    func stop() {
        poll.stop()
        resetSamples()
        needsPermission = false
        disappeared = 0
    }

    private func resetSamples() {
        stopFollowing()
        tracker = TooltipTracker()
        previousSample = nil
        pending.removeAll()
        if remaining != 0 { remaining = 0 }
    }

    private func stopFollowing() {
        redraws.stop()
        if following != nil { following = nil }
    }

    private func follow(_ window: TooltipWindow, displays: [CGRect]) {
        pending.remove(window.id)
        if remaining != pending.count { remaining = pending.count }
        following = window
        var watch = TooltipRefreshWatch(now: ProcessInfo.processInfo.systemUptime)
        redraws.startAsync(interval: .milliseconds(6)) { [weak self] in
            var state = await TooltipProbe.refreshState(window, displays: displays)
            guard !Task.isCancelled, let self else { return }
            if case .visible(let current) = state {
                guard AXIsProcessTrusted(), let point = CGEvent(source: nil)?.location,
                      let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      front != current.pid else {
                    self.stopFollowing()
                    return
                }
                if !current.allowsRefresh(cursor: point, displays: displays, frontPID: front,
                                          buttons: NSEvent.pressedMouseButtons) {
                    state = .protected
                }
            }
            let now = ProcessInfo.processInfo.systemUptime
            switch watch.check(state, now: now) {
            case .wait:
                // Most recurring tags repaint once per second. Spend fewer
                // wakeups between updates than near the next expected paint.
                if state == .protected || watch.canSlowDown(at: now) {
                    try? await Task.sleep(for: .milliseconds(60))
                }
                return
            case .finish:
                self.stopFollowing()
                self.pending.insert(window.id)
            case .retry(let current):
                watch.attempt(now: now)
                _ = await TooltipProbe.clear(current, displays: displays, mode: .tracking)
            }
        }
    }

    private func tick() async {
        let denied = !AXIsProcessTrusted()
        if denied != needsPermission { needsPermission = denied }
        guard !denied, let snapshot = await TooltipProbe.snapshot(),
              let cursor = CGEvent(source: nil)?.location else {
            if !Task.isCancelled { resetSamples() }
            return
        }
        guard !Task.isCancelled else { return }
        let now = Date.timeIntervalSinceReferenceDate
        if let previousSample, !(0...6).contains(now - previousSample) { resetSamples() }
        previousSample = now
        let gone = pending.subtracting(snapshot.visibleIDs)
        if !gone.isEmpty { disappeared += gone.count }
        pending.formIntersection(snapshot.visibleIDs)
        if remaining != pending.count { remaining = pending.count }
        let ready = tracker.sample(snapshot.candidates, cursor: cursor, now: now,
                                   frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        for window in ready where window.id != following?.id {
            let refreshing = tracker.isRefreshing(window)
            if refreshing {
                guard following == nil,
                      window.allowsRefresh(cursor: cursor, displays: snapshot.displays,
                                           frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                           buttons: NSEvent.pressedMouseButtons) else { continue }
            } else if !window.safeToMove { continue }
            let accepted = await TooltipProbe.clear(window, displays: snapshot.displays,
                                                    mode: refreshing ? .refreshing : .stationary)
            guard !Task.isCancelled else { return }
            tracker.attempted(window)
            guard accepted else { continue }
            if refreshing {
                follow(window, displays: snapshot.displays)
            } else {
                pending.insert(window.id)
            }
        }
    }
}

// A successful AX write can be undone by the next status update. Wait for a
// quiet interval, with bounded retries if the tag never actually leaves.
struct TooltipRefreshWatch {
    enum Action: Equatable {
        case wait, finish, retry(TooltipWindow)
    }

    private var lastCheck: TimeInterval
    private var lastWrite: TimeInterval
    private var unconfirmed = 1

    init(now: TimeInterval) {
        lastCheck = now
        lastWrite = now
    }

    func canSlowDown(at now: TimeInterval) -> Bool {
        !(0.86...1.08).contains(now - lastWrite)
    }

    mutating func attempt(now: TimeInterval) {
        lastWrite = now
        unconfirmed += 1
    }

    mutating func check(_ state: TooltipRefreshState, now: TimeInterval) -> Action {
        guard (0...2).contains(now - lastCheck) else { return .finish }
        lastCheck = now
        switch state {
        case .ended:
            return .finish
        case .protected:
            return now - lastWrite >= 6 ? .finish : .wait
        case .outside:
            unconfirmed = 0
            return now - lastWrite >= 3 ? .finish : .wait
        case .visible(let current):
            guard now - lastWrite >= 0.15 else { return .wait }
            guard unconfirmed < 3 else { return .finish }
            return .retry(current)
        }
    }
}
