import AppKit
import Combine

@MainActor
final class TooltipCleanup: ObservableObject, ManagedFeature, FeatureResourceReporting {
    let identifier = "tooltipCleanup"
    private let poll = BackgroundTask()
    private var tracker = TooltipTracker()
    private var pending: Set<CGWindowID> = []
    private var previousSample: TimeInterval?
    @Published private(set) var needsPermission = false
    @Published private(set) var disappeared = 0
    @Published private(set) var remaining = 0

    var isRunning: Bool { poll.isRunning }
    var diagnosticTaskCount: Int { isRunning ? 1 : 0 }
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
        tracker = TooltipTracker()
        previousSample = nil
        pending.removeAll()
        if remaining != 0 { remaining = 0 }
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
        let ready = tracker.sample(snapshot.candidates, cursor: cursor, now: now)
        for window in ready {
            guard window.safeToMove else { continue }
            let accepted = await TooltipProbe.clear(window, displays: snapshot.displays)
            guard !Task.isCancelled else { return }
            tracker.attempted(window)
            if accepted { pending.insert(window.id) }
        }
    }
}
