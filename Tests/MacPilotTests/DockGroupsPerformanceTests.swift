import Combine
import SwiftUI
import Testing
@testable import MacPilot

@MainActor
struct DockGroupsPerformanceTests {
    @Test(arguments: [AppLanguage.simplifiedChinese, .english])
    func toolbarKeepsTheSummaryOnOneLineAtMinimumWindowWidth(_ language: AppLanguage) {
        _ = NSApplication.shared
        let toolbar = DockGroupsToolbar(
            language: language, groupCount: 1, appCount: 35, isRegenerating: false,
            onCreate: {}, onRegenerate: {}, onReveal: {}, onCleanup: {}
        )
        let host = NSHostingController(rootView: toolbar)
        // 900 pt 最小窗口，扣除最宽侧栏和左右页边距后剩 548 pt。
        let available: CGFloat = 900 - 280 - 2 * 36
        let narrow = host.sizeThatFits(in: CGSize(width: available, height: 500))
        let wide = host.sizeThatFits(in: CGSize(width: 960, height: 500))
        #expect(narrow.width <= available)
        #expect(wide.height > 0)
        #expect(narrow.height == wide.height)
    }

    @Test func unchangedRunningApplicationsDoNotPublish() {
        var running: Set<String> = ["example.app"]
        let model = DockGroupsModel(runningIdentifiers: { running })
        model.refreshRunningState()
        var publications = 0
        let subscription = model.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        model.refreshRunningState()
        #expect(publications == 0)
        running.insert("another.app")
        model.refreshRunningState()
        #expect(publications == 1)
    }
}
