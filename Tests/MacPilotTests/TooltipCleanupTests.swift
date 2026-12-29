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
