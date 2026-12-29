import AppKit
import Testing
@testable import MacPilot

@MainActor
struct TooltipCleanupTests {
    @Test func cleanupIsAnIndependentOptInUtility() throws {
        let key = "tooltipCleanup"
        #expect(MainSection.utilitySections.filter { $0.rawValue == key }.count == 1)
        #expect(!MainSection.legacyEnabledFeatures.contains(key))
    }
    @Test func switchPersistsAndBothLanguagesIncludeDetails() throws {
        let section = MainSection.tooltipCleanup
        let data = Data(#"{"enabledFeatures":["tooltipCleanup","capture"]}"#.utf8)
        let config = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: data)
        let saved = try JSONEncoder().encode(config)
        let restored = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: saved)
        #expect(restored.enabledFeatures == [section.rawValue, "capture"])
        #expect(Set(AppText.tooltipChinese.keys) == Set(AppText.tooltipEnglish.keys))
        #expect(AppText.value(section.titleKey, language: .simplifiedChinese) == "异常提示窗清理")
        #expect(AppText.value(section.titleKey, language: .english) == "Stuck Tooltip Cleanup")
        #expect(NSImage(systemSymbolName: section.systemImage, accessibilityDescription: nil) != nil)
    }

    private let first = TooltipWindow(pid: 7, id: 31, frame: CGRect(x: 889, y: 320, width: 46, height: 21))
    private let second = TooltipWindow(pid: 9, id: 48, frame: CGRect(x: 1501, y: 675, width: 204, height: 34))

    @Test func refreshingHelpTagSurvivesMotionAndResizing() {
        var tracker = TooltipTracker()
        // A single tag repaints just below the pointer, sometimes a sample behind it.
        let trace = [(546, 572, 598, 555, 209), (546, 572, 546, 590, 217),
                     (546, 572, 546, 590, 210), (546, 572, 546, 590, 208),
                     (546, 572, 546, 590, 203), (1125, 803, 654, 798, 209),
                     (160, 249, 1166, 761, 223), (573, 586, 688, 630, 219)]
        var detected = false
        for (index, point) in trace.enumerated() {
            let window = TooltipWindow(pid: 7, id: 31, frame: CGRect(x: point.2, y: point.3, width: point.4, height: 35))
            let ready = tracker.sample([window], cursor: CGPoint(x: point.0, y: point.1), now: Double(index * 2))
            if index < 4 { #expect(ready.isEmpty) }
            if ready == [window] { detected = true }
        }
        #expect(detected)
    }

    @Test func normalHoverAndDiscontinuousEvidenceNeverTriggerFollowing() {
        for scenario in ["fixed", "foreground", "differentOwner", "missing", "gap", "unrelated"] {
            var tracker = TooltipTracker()
            for index in 0...6 {
                let pid: pid_t = scenario == "differentOwner" && index > 2 ? 8 : 7
                let width = scenario == "fixed" ? 200 : 200 + index
                let window = TooltipWindow(pid: pid, id: 31, frame: CGRect(x: 500, y: 319, width: width, height: 35))
                let time = Double(index * 2 + (scenario == "gap" && index > 2 ? 15 : 0))
                let windows = scenario == "missing" && index == 3 ? [] : [window]
                let cursor = scenario == "unrelated" ? CGPoint.zero : CGPoint(x: 500, y: 300)
                let ready = tracker.sample(windows, cursor: cursor, now: time, frontPID: scenario == "foreground" ? pid : 9)
                #expect(ready.isEmpty)
                #expect(!tracker.isRefreshing(window))
            }
        }
    }

    @Test func laggingRepaintsNeedBothPointerEvidenceAndRepeatedMovement() {
        var tracker = TooltipTracker()
        for index in 0...4 {
            let frame = CGRect(x: 200 + 130 * index, y: 319, width: 200 + index, height: 35)
            let window = TooltipWindow(pid: 7, id: 31, frame: frame)
            let cursor = CGPoint(x: 200 + 150 * index, y: 300)
            let ready = tracker.sample([window], cursor: cursor, now: Double(index * 2))
            #expect(ready == (index == 4 ? [window] : []))
            #expect(tracker.isRefreshing(window) == (index == 4))
        }
    }

    @Test func refreshProtectionHonorsForegroundDraggingAndBothMenuBars() {
        let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                       CGRect(x: -1400, y: 300, width: 1400, height: 900)]
        let cursor = CGPoint(x: 889, y: 301)
        #expect(first.allowsRefresh(cursor: cursor, displays: screens, frontPID: 9, buttons: 0))
        #expect(!first.allowsRefresh(cursor: cursor, displays: screens, frontPID: 7, buttons: 0))
        #expect(!first.allowsRefresh(cursor: cursor, displays: screens, frontPID: nil, buttons: 0))
        #expect(!first.allowsRefresh(cursor: cursor, displays: screens, frontPID: 9, buttons: 1))
        for point in [CGPoint(x: 20, y: 15), CGPoint(x: -500, y: 311), CGPoint(x: -2500, y: 500)] {
            #expect(!first.allowsRefresh(cursor: point, displays: screens, frontPID: 9, buttons: 0))
        }
    }

    @Test func confirmedRepaintCanCrossEmptyDesktopWithoutTouchingAnOwnersOwnHover() {
        let displays = [CGRect(x: 0, y: 0, width: 1920, height: 1080)]
        let point = CGPoint(x: 28, y: 217)
        #expect(first.allowsRefresh(cursor: point, displays: displays, frontPID: 9, buttons: 0,
                                    pointerOwner: nil, tracking: true))
        #expect(!first.allowsRefresh(cursor: point, displays: displays, frontPID: 9, buttons: 0,
                                     pointerOwner: nil, tracking: false))
        #expect(!first.allowsRefresh(cursor: point, displays: displays, frontPID: 9, buttons: 0,
                                     pointerOwner: first.pid, tracking: true))
        #expect(!first.allowsRefresh(cursor: point, displays: displays, frontPID: first.pid, buttons: 0,
                                     pointerOwner: nil, tracking: true))
    }

    @Test func menuEdgePausesAnExistingWatchWithoutClearingOrStartingOver() {
        var watch = TooltipRefreshWatch(now: 0)
        #expect(watch.check(.outside, now: 0.5) == .wait)
        for t in [1.0, 2, 3, 4] { #expect(watch.check(.protected, now: t) == .wait) }
        #expect(watch.check(.visible(first), now: 4.5) == .retry(first))
        watch.attempt(now: 4.5)
        for t in [5.0, 6, 7, 8, 9] { #expect(watch.check(.protected, now: t) == .wait) }
        #expect(watch.check(.protected, now: 10.6) == .finish)
    }

    @Test func recurringTagRetiresOnlyAfterQuietAndCannotSpinOnIgnoredWrites() {
        var watch = TooltipRefreshWatch(now: 0)
        for i in 1...12 {
            let now = Double(i)
            #expect(watch.check(.outside, now: now - 0.5) == .wait)
            #expect(watch.check(.visible(first), now: now) == .retry(first))
            watch.attempt(now: now)
        }
        #expect(watch.check(.outside, now: 13) == .wait)
        #expect(watch.check(.outside, now: 14) == .wait)
        #expect(watch.check(.outside, now: 15) == .finish)
        var failed = TooltipRefreshWatch(now: 0)
        #expect(failed.check(.visible(first), now: 0.05) == .wait)
        for t in [0.2, 0.4] {
            #expect(failed.check(.visible(first), now: t) == .retry(first))
            failed.attempt(now: t)
        }
        #expect(failed.check(.visible(first), now: 0.6) == .finish)
        var stopped = TooltipRefreshWatch(now: 0)
        #expect(stopped.check(.ended, now: 0.5) == .finish)
        #expect(stopped.check(.visible(first), now: 20) == .finish)
    }

    @Test func observedBubblesAreIndependentAndRetriesAreBounded() {
        var tracker = TooltipTracker()
        let both = [first, second]
        for now in [0.0, 5] { #expect(tracker.sample(both, cursor: .zero, now: now).isEmpty) }
        #expect(tracker.sample(both, cursor: .zero, now: 10) == both)
        tracker.attempted(first)
        #expect(tracker.sample(both, cursor: .zero, now: 12) == [second])
        for now in [16.0, 20, 24, 28] { #expect(tracker.sample([first], cursor: .zero, now: now).isEmpty) }
        #expect(tracker.sample([first], cursor: .zero, now: 30) == [first])
        tracker.attempted(first)
        for now in stride(from: 35.0, through: 65, by: 5) {
            #expect(tracker.sample([first], cursor: .zero, now: now).isEmpty)
        }
    }

    @Test func hoveringMovementReplacementAndSleepInvalidateOldEvidence() {
        var tracker = TooltipTracker()
        let moved = TooltipWindow(pid: first.pid, id: first.id, frame: second.frame)
        let reused = TooltipWindow(pid: second.pid, id: first.id, frame: second.frame)
        for (time, window, cursor) in [(0.0, first, CGPoint.zero), (5, first, .zero),
            (10, first, first.frame.origin), (15, first, .zero), (20, moved, .zero),
            (25, moved, .zero), (30, reused, .zero), (35, reused, .zero), (80, reused, .zero)] {
            #expect(tracker.sample([window], cursor: cursor, now: time).isEmpty)
        }
        #expect(tracker.sample([], cursor: .zero, now: 85).isEmpty)
        #expect(tracker.sample([reused], cursor: .zero, now: 90).isEmpty)
    }

    @Test func excludesMenusLargePanelsAndNormalTipsOnEveryDisplay() {
        let displays = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                        CGRect(x: -1400, y: 300, width: 1400, height: 900)]
        func parse(_ rect: CGRect, level: Int = 103) -> TooltipWindow? {
            TooltipWindow.parse(["kCGWindowLayer": NSNumber(value: level), "kCGWindowOwnerPID": NSNumber(value: 7),
                                 "kCGWindowNumber": NSNumber(value: 31), "kCGWindowBounds": rect.dictionaryRepresentation],
                                displays: displays)
        }
        #expect(parse(first.frame) == first)
        #expect(parse(first.frame.offsetBy(dx: -1100, dy: 0)) == nil)
        #expect(parse(first.frame.offsetBy(dx: -1100, dy: 200)) != nil)
        #expect(parse(first.frame, level: 101) == nil)
        #expect(parse(CGRect(x: 100, y: 540, width: 810, height: 400)) == nil)
        #expect(parse(CGRect(x: 1400, y: 35, width: 204, height: 35)) == nil)
    }

    @Test func onlyExactHelpTagsMayMoveBeyondTheLeftmostScreen() throws {
        #expect(!TooltipProbe.matches(role: "AXWindow", frame: first.frame, window: first))
        #expect(!TooltipProbe.matches(role: "AXMenuBar", frame: first.frame, window: first))
        #expect(!TooltipProbe.matches(role: "AXHelpTag", frame: second.frame, window: first))
        #expect(TooltipProbe.matches(role: "AXHelpTag", frame: first.frame, window: first))
        let screens = [CGRect(x: 0, y: 0, width: 1920, height: 1080),
                       CGRect(x: -1400, y: 300, width: 1400, height: 900)]
        let target = try #require(TooltipProbe.destination(for: first.frame, displays: screens))
        let result = CGRect(origin: target, size: first.frame.size)
        #expect(screens.allSatisfy { !$0.intersects(result) })
        #expect(TooltipProbe.destination(for: first.frame, displays: []) == nil)
    }

    @Test func noWorkAtRegistrationOrAfterRapidRestartAndShutdown() {
        let manager = FeatureLifecycleManager()
        let feature = TooltipCleanup()
        manager.register(feature)
        #expect(feature.diagnosticTaskCount == 0)
        for _ in 0..<3 {
            manager.start(feature.identifier)
            manager.start(feature.identifier)
            #expect(manager.activeIdentifiers == ["tooltipCleanup"])
            #expect(feature.diagnosticTaskCount == 1)
            manager.stopAll()
            #expect(feature.diagnosticTaskCount == 0)
            #expect(manager.activeIdentifiers.isEmpty)
        }
    }
}
