import CoreGraphics
import Foundation
import Testing
@testable import MacPilot

struct WindowSwitcherTests {
    @Test func ordinaryKeyboardEventsBypassWindowSwitcherRouting() {
        #expect(!WindowSwitcherEventTapRouting.shouldInspect(type: .keyDown, keyCode: 0))
        #expect(!WindowSwitcherEventTapRouting.shouldInspect(type: .keyUp, keyCode: 0))
        #expect(WindowSwitcherEventTapRouting.shouldInspect(type: .keyDown, keyCode: 48))
        #expect(WindowSwitcherEventTapRouting.shouldInspect(type: .keyUp, keyCode: 53))
        #expect(WindowSwitcherEventTapRouting.shouldInspect(type: .flagsChanged, keyCode: 0))
    }

    @Test func initialSelectionMovesPastTheFrontmostWindow() {
        #expect(WindowSwitcherSelection.initialIndex(count: 4, currentIndex: 0, reverse: false) == 1)
        #expect(WindowSwitcherSelection.initialIndex(count: 4, currentIndex: 0, reverse: true) == 3)
    }

    @Test func initialSelectionHasNoSelectionWhenThereIsNoFrontmostWindow() {
        #expect(WindowSwitcherSelection.initialIndex(count: 3, currentIndex: nil, reverse: false) == nil)
        #expect(WindowSwitcherSelection.initialIndex(count: 3, currentIndex: nil, reverse: true) == nil)
        #expect(WindowSwitcherSelection.initialIndex(count: 0, currentIndex: nil, reverse: false) == nil)
    }

    @Test func quickOptionTabKeepsThePreviousWindowWhenThePointerCrossesAnotherTile() throws {
        let start = ContinuousClock.now
        var hover = WindowSwitcherHoverGate(at: .zero, manual: false, now: start)
        let windows = (1...10).map { "window-\($0)" }
        var selection = try #require(WindowSwitcherSelection.initialIndex(
            count: windows.count, currentIndex: 0, reverse: false
        ))
        if hover.allowsSelection(at: CGPoint(x: 40, y: 10), now: start + .milliseconds(60)) {
            selection = 9
        }
        let committed = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: windows, windowID: windows[selection]
        )
        #expect(Array(committed.prefix(2)) == ["window-2", "window-1"])
    }

    @Test func heldOptionAllowsDeliberateMovementButNotLayoutCallbacksOrEarlierDrift() {
        let start = ContinuousClock.now
        var hover = WindowSwitcherHoverGate(at: .zero, manual: false, now: start)
        let crossed = CGPoint(x: 100, y: 120)
        let earlyMovement = hover.allowsSelection(at: crossed, now: start + .milliseconds(100))
        #expect(!earlyMovement)
        let stationaryPointer = hover.allowsSelection(at: crossed, now: start + .milliseconds(300))
        #expect(!stationaryPointer)
        let smallMovement = hover.allowsSelection(at: CGPoint(x: 110, y: 120), now: start + .milliseconds(310))
        #expect(!smallMovement)
        let next = CGPoint(x: 124, y: 120)
        let deliberateMovement = hover.allowsSelection(at: next, now: start + .milliseconds(320))
        #expect(deliberateMovement)
        let layoutCallback = hover.allowsSelection(at: next, now: start + .milliseconds(330))
        #expect(!layoutCallback)
        let continuedMovement = hover.allowsSelection(at: CGPoint(x: 125, y: 120), now: start + .milliseconds(340))
        #expect(continuedMovement)
    }

    @Test func mouseSwitcherAllowsImmediateMovementAndTabTakesBackSelection() {
        let start = ContinuousClock.now
        var hover = WindowSwitcherHoverGate(at: .zero, manual: true, now: start)
        let moved = CGPoint(x: 30, y: 0)
        let stationaryAtOpen = hover.allowsSelection(at: .zero, now: start)
        #expect(!stationaryAtOpen)
        let manualMovement = hover.allowsSelection(at: moved, now: start + .milliseconds(10))
        #expect(manualMovement)
        hover = WindowSwitcherHoverGate(at: moved, manual: false, now: start + .milliseconds(20))
        let movementAfterTab = hover.allowsSelection(at: .zero, now: start + .milliseconds(80))
        #expect(!movementAfterTab)
    }

    @Test func cyclingWrapsInBothDirections() {
        #expect(WindowSwitcherSelection.cycledIndex(current: 3, count: 4, offset: 1) == 0)
        #expect(WindowSwitcherSelection.cycledIndex(current: 0, count: 4, offset: -1) == 3)
        #expect(WindowSwitcherSelection.cycledIndex(current: 1, count: 0, offset: 1) == nil)
    }

    @Test func cachedWindowsAreReorderedWithoutRediscovery() {
        let ids = ["window-11", "window-11", "window-22", "window-33", "window-33"]

        #expect(WindowSwitcherOrdering.orderedIndices(
            ids: ids,
            recentIDs: ["window-22", "window-11"]
        ) == [2, 0, 1, 3, 4])
    }

    @Test func thumbnailCacheRetainsOnlyWindowsInTheCurrentSnapshot() {
        #expect(WindowSwitcherThumbnailCachePolicy.retainedIDs(
            currentIDs: ["window-current", "window-new"],
            cachedIDs: ["window-current", "window-removed"]
        ) == ["window-current"])
    }

    @Test func thumbnailCacheIsBoundedToFiftyWindows() {
        let currentIDs = (0..<60).map { "window-\($0)" }
        let cachedIDs = Set(currentIDs)

        #expect(WindowSwitcherThumbnailCachePolicy.retainedIDs(
            currentIDs: currentIDs,
            cachedIDs: cachedIDs
        ).count == 50)
    }

    @Test func thumbnailTaskIsReusedForTheSameWindowSetRegardlessOfOrder() {
        #expect(WindowSwitcherThumbnailTaskPolicy.canReuseTask(
            hasTask: true,
            activeWindowIDs: ["window-a", "window-b"],
            requestedWindowIDs: ["window-b", "window-a"]
        ))
        #expect(!WindowSwitcherThumbnailTaskPolicy.canReuseTask(
            hasTask: false,
            activeWindowIDs: ["window-a", "window-b"],
            requestedWindowIDs: ["window-a", "window-b"]
        ))
        #expect(!WindowSwitcherThumbnailTaskPolicy.canReuseTask(
            hasTask: true,
            activeWindowIDs: ["window-a"],
            requestedWindowIDs: ["window-a", "window-b"]
        ))
    }

    @Test func thumbnailTaskInvalidatesOnlyWhenTheWindowSetChanges() {
        #expect(!WindowSwitcherThumbnailTaskPolicy.shouldInvalidateTask(
            previousWindowIDs: ["window-a", "window-b"],
            currentWindowIDs: ["window-b", "window-a"]
        ))
        #expect(WindowSwitcherThumbnailTaskPolicy.shouldInvalidateTask(
            previousWindowIDs: ["window-a"],
            currentWindowIDs: ["window-b"]
        ))
    }

    @Test func overlayWindowDoesNotBorrowAnUnrelatedWindowServerRecord() {
        let overlayFrame = CGRect(x: 2223, y: 572, width: 777, height: 325)
        let mainWindowFrame = CGRect(x: 1017, y: 281, width: 900, height: 652)

        #expect(WindowSwitcherWindowMatching.matchingFrameIndex(
            windowFrame: overlayFrame,
            candidateFrames: [mainWindowFrame]
        ) == nil)
        #expect(WindowSwitcherWindowMatching.matchingFrameIndex(
            windowFrame: mainWindowFrame.offsetBy(dx: 1, dy: -1),
            candidateFrames: [mainWindowFrame]
        ) == 0)
        #expect(!WindowSwitcherWindowMatching.shouldIncludeAXWindow(
            hasMatchingServerRecord: false,
            isOnScreen: false,
            allowsOffscreenWindow: false
        ))
        #expect(!WindowSwitcherWindowMatching.shouldIncludeAXWindow(
            hasMatchingServerRecord: false,
            isOnScreen: false,
            allowsOffscreenWindow: true
        ))
    }

    @Test func currentSpaceAndExplicitlyAllowedOffscreenWindowsEnterTheInventory() {
        #expect(!WindowSwitcherWindowMatching.shouldIncludeAXWindow(
            hasMatchingServerRecord: true,
            isOnScreen: false,
            allowsOffscreenWindow: false
        ))
        #expect(WindowSwitcherWindowMatching.shouldIncludeAXWindow(
            hasMatchingServerRecord: true,
            isOnScreen: true,
            allowsOffscreenWindow: false
        ))
        #expect(WindowSwitcherWindowMatching.shouldIncludeAXWindow(
            hasMatchingServerRecord: true,
            isOnScreen: false,
            allowsOffscreenWindow: true
        ))
    }

    @Test func minimizedWindowsRespectTheirExplicitSetting() {
        var settings = WindowSwitcherSettings()
        settings.includeMinimizedWindows = true
        #expect(WindowSwitcherWindowMatching.allowsOffscreenWindow(
            isMinimized: true,
            applicationIsHidden: false,
            settings: settings
        ))

        settings.includeMinimizedWindows = false
        #expect(!WindowSwitcherWindowMatching.allowsOffscreenWindow(
            isMinimized: true,
            applicationIsHidden: false,
            settings: settings
        ))
    }

    @Test func hiddenApplicationsRespectTheirExplicitSetting() {
        var settings = WindowSwitcherSettings()
        settings.includeHiddenApplications = true
        #expect(WindowSwitcherWindowMatching.allowsOffscreenWindow(
            isMinimized: false,
            applicationIsHidden: true,
            settings: settings
        ))

        settings.includeHiddenApplications = false
        #expect(!WindowSwitcherWindowMatching.allowsOffscreenWindow(
            isMinimized: false,
            applicationIsHidden: true,
            settings: settings
        ))
    }

    @Test func offscreenRecordMatchRequiresExplicitPermission() {
        let frame = CGRect(x: 243, y: 131, width: 1280, height: 820)
        let record = WindowSwitcherServerRecord(
            windowID: 242,
            processID: 2040,
            title: "DeepSeek Harness",
            frame: frame,
            order: 0,
            isOnScreen: false
        )

        #expect(WindowSwitcherInventory.matchingRecord(
            title: record.title,
            frame: frame,
            records: [record],
            usedWindowIDs: [],
            allowsOffscreenWindow: false
        ) == nil)
        #expect(WindowSwitcherInventory.matchingRecord(
            title: record.title,
            frame: frame,
            records: [record],
            usedWindowIDs: [],
            allowsOffscreenWindow: true
        )?.windowID == record.windowID)
    }

    @Test func sameTitleChromeWindowsMatchTheRequestedFrameInsteadOfTheFirstRecord() {
        let normalFrame = CGRect(x: 80, y: 90, width: 1_200, height: 800)
        let incognitoFrame = CGRect(x: 180, y: 160, width: 1_000, height: 700)
        let normalRecord = serverRecord(windowID: 301, title: "Google Chrome", frame: normalFrame)
        let incognitoRecord = serverRecord(windowID: 302, title: "Google Chrome", frame: incognitoFrame, order: 1)
        let records = [normalRecord, incognitoRecord]

        #expect(WindowSwitcherInventory.matchingRecord(
            title: "Google Chrome",
            frame: incognitoFrame,
            records: records,
            usedWindowIDs: [],
            allowsOffscreenWindow: false
        )?.windowID == incognitoRecord.windowID)
    }

    @Test func knownWindowNumberWinsWhenTitleAndFrameMatchAnotherRecord() {
        let frame = CGRect(x: 100, y: 120, width: 900, height: 640)
        let first = serverRecord(windowID: 401, title: "Google Chrome", frame: frame, order: 0)
        let second = serverRecord(windowID: 402, title: "Google Chrome", frame: frame, order: 1)

        #expect(WindowSwitcherInventory.matchingRecord(
            title: second.title,
            frame: second.frame,
            records: [first, second],
            usedWindowIDs: [],
            allowsOffscreenWindow: false
        ) == nil, "Identical windows without an ID cannot be paired by list order")

        #expect(WindowSwitcherInventory.matchingRecord(
            title: second.title,
            frame: second.frame,
            windowNumber: second.windowID,
            records: [first, second],
            usedWindowIDs: [],
            allowsOffscreenWindow: false
        )?.windowID == second.windowID)
    }

    @Test func knownWindowNumberWinsWhenTitleIsEmpty() {
        let firstFrame = CGRect(x: 100, y: 120, width: 900, height: 640)
        let secondFrame = CGRect(x: 200, y: 180, width: 800, height: 600)
        let first = serverRecord(windowID: 403, title: "", frame: firstFrame, order: 0)
        let second = serverRecord(windowID: 404, title: "", frame: secondFrame, order: 1)

        #expect(WindowSwitcherInventory.matchingRecord(
            title: "",
            frame: firstFrame,
            windowNumber: second.windowID,
            records: [first, second],
            usedWindowIDs: [],
            allowsOffscreenWindow: false
        )?.windowID == second.windowID)
    }

    @Test func unavailableKnownWindowNumberDoesNotBorrowAnotherSameTitleRecord() {
        let frame = CGRect(x: 100, y: 120, width: 900, height: 640)
        let fallback = serverRecord(windowID: 501, title: "Google Chrome", frame: frame, order: 0)
        let used = serverRecord(windowID: 502, title: "Google Chrome", frame: frame, order: 1)
        let offscreen = serverRecord(
            windowID: 503,
            title: "Google Chrome",
            frame: frame,
            order: 2,
            isOnScreen: false
        )
        let records = [fallback, used, offscreen]

        #expect(WindowSwitcherInventory.matchingRecord(
            title: fallback.title,
            frame: fallback.frame,
            windowNumber: used.windowID,
            records: records,
            usedWindowIDs: [used.windowID],
            allowsOffscreenWindow: false
        ) == nil)
        #expect(WindowSwitcherInventory.matchingRecord(
            title: fallback.title,
            frame: fallback.frame,
            windowNumber: offscreen.windowID,
            records: records,
            usedWindowIDs: [],
            allowsOffscreenWindow: false
        ) == nil)
        #expect(WindowSwitcherInventory.matchingRecord(
            title: fallback.title,
            frame: fallback.frame,
            windowNumber: 599,
            records: records,
            usedWindowIDs: [],
            allowsOffscreenWindow: false
        ) == nil)
    }

    @Test func allowedMinimizedWindowMatchesKnownWindowNumber() {
        let frame = CGRect(x: 120, y: 140, width: 900, height: 640)
        let visible = serverRecord(windowID: 600, title: "DeepSeek Harness", frame: frame, order: 0)
        let minimized = serverRecord(
            windowID: 601,
            title: "DeepSeek Harness",
            frame: frame,
            order: 1,
            isOnScreen: false
        )

        #expect(WindowSwitcherInventory.matchingRecord(
            title: minimized.title,
            frame: minimized.frame,
            windowNumber: minimized.windowID,
            records: [visible, minimized],
            usedWindowIDs: [],
            allowsOffscreenWindow: true
        )?.windowID == minimized.windowID)
    }

    @Test func newlyOpenedWindowsSortBeforeNeverActivatedOnes() {
        // w3 was just opened and promoted to the front of recentIDs, so it sorts
        // first; w2 was never activated and goes to the end.
        let ids = ["w1", "w2", "w3"]
        #expect(WindowSwitcherOrdering.orderedIndices(ids: ids, recentIDs: ["w3", "w1"]) == [2, 0, 1])
    }

    @Test func macPilotActivationPromotesItsOnlyWindow() {
        #expect(WindowSwitcherActivationRouting.promotedWindowID(
            applicationProcessID: ProcessInfo.processInfo.processIdentifier,
            candidateWindowIDs: ["window-macpilot"],
            focusedWindowID: nil
        ) == "window-macpilot")
    }

    @Test func missingFocusedWindowDoesNotPromoteAnExistingMultiWindowApplication() {
        #expect(WindowSwitcherActivationRouting.promotedWindowID(
            applicationProcessID: 100,
            candidateWindowIDs: ["browser-a1", "browser-a2"],
            focusedWindowID: nil
        ) == nil)
    }

    @Test func inventoryPromotionOnlyConsidersNewlyObservedWindows() {
        let candidates = ["browser-a1", "browser-a2"]

        #expect(WindowSwitcherActivationRouting.newlyObservedWindowID(
            applicationProcessID: 100,
            candidateWindowIDs: candidates,
            newlyObservedWindowIDs: []
        ) == nil)
        #expect(WindowSwitcherActivationRouting.newlyObservedWindowID(
            applicationProcessID: 100,
            candidateWindowIDs: candidates,
            newlyObservedWindowIDs: ["browser-a2"]
        ) == "browser-a2")
    }

    @Test func focusedWindowChangeRefreshesInventoryEvenWhenTheApplicationIsAlreadyCached() {
        #expect(WindowSwitcherFocusedWindowChangePolicy.requiresInventoryRefresh(
            cachedCandidateCount: 1
        ))
    }

    @Test func previewingIdeaWindowDoesNotPromoteItBeforeCommit() {
        let recentIDs = ["zed", "idea-secondary", "idea-primary"]

        #expect(WindowSwitcherRecentWindowIDs.afterPreviewSelection(
            recentIDs: recentIDs,
            windowID: "idea-primary"
        ) == recentIDs)
        #expect(WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: recentIDs,
            windowID: "idea-primary"
        ) == ["idea-primary", "zed", "idea-secondary"])
    }

    @Test func editingTheActiveWindowDoesNotChangeCommittedWindowOrder() {
        let initialOrder = ["text-b1", "browser-a1", "browser-a2"]
        let afterSelection = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: initialOrder,
            windowID: "browser-a1"
        )
        #expect(afterSelection == ["browser-a1", "text-b1", "browser-a2"])

        let afterRefresh = WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: afterSelection,
            previousIDs: Set(initialOrder),
            // WindowServer may report a different order after content/input
            // activity, but no window was activated or created.
            snapshotIDs: ["browser-a2", "browser-a1", "text-b1"]
        )
        #expect(afterRefresh == afterSelection)
    }

    @Test func editingTheActiveWindowDoesNotChangeOrderAfterIdentityRefresh() {
        let frame = CGRect(x: 40, y: 80, width: 900, height: 640)
        let initialOrder = ["text-b1", "browser-a1", "browser-a2"]
        let afterSelection = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: initialOrder,
            windowID: "browser-a1"
        )
        let previousWindows = [
            WindowSwitcherWindowIdentity(
                id: "text-b1",
                processID: 20,
                windowNumber: 20,
                title: "Notes",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "browser-a1",
                processID: 10,
                windowNumber: 10,
                title: "Form",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "browser-a2",
                processID: 10,
                windowNumber: 11,
                title: "Dashboard",
                frame: frame
            )
        ]
        let refreshedWindows = [
            WindowSwitcherWindowIdentity(
                id: "browser-a2",
                processID: 10,
                windowNumber: 11,
                title: "Dashboard",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "browser-a1",
                processID: 10,
                windowNumber: 10,
                title: "Form — edited",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "text-b1",
                processID: 20,
                windowNumber: 20,
                title: "Notes",
                frame: frame
            )
        ]

        let afterRefresh = WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: afterSelection,
            previousIDs: Set(initialOrder),
            previousWindows: previousWindows,
            snapshotWindows: refreshedWindows
        )

        #expect(afterRefresh == afterSelection)
    }

    @Test func activatingAnotherWindowInTheSameApplicationMovesOnlyThatWindowToFront() {
        let afterFirstSelection = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: ["text-b1", "browser-a1", "browser-a2"],
            windowID: "browser-a1"
        )

        #expect(WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: afterFirstSelection,
            windowID: "browser-a2"
        ) == ["browser-a2", "browser-a1", "text-b1"])
    }

    @Test func newlySeenWindowsDoNotDisplaceCommittedRecency() {
        let afterA = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: ["background", "a", "e"],
            windowID: "a"
        )
        let afterInventory = WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: afterA,
            previousIDs: ["background", "a", "e"],
            snapshotIDs: ["background", "a", "e", "new-1", "new-2"]
        )
        let afterE = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: afterInventory,
            windowID: "e"
        )

        #expect(Array(afterE.prefix(2)) == ["e", "a"])
    }

    @Test func newlySeenWindowsPreserveSnapshotOrderAfterKnownRecency() {
        #expect(WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: ["a"],
            previousIDs: ["a"],
            snapshotIDs: ["a", "new-2", "new-1"]
        ) == ["a", "new-2", "new-1"])
    }

    @Test func newlyLaunchedApplicationMovesItsWindowToTheFront() {
        let previousWindows = [
            WindowSwitcherWindowIdentity(id: "a", processID: 10, windowNumber: 10, title: "A", frame: nil),
            WindowSwitcherWindowIdentity(id: "b", processID: 20, windowNumber: 20, title: "B", frame: nil),
            WindowSwitcherWindowIdentity(id: "c", processID: 30, windowNumber: 30, title: "C", frame: nil)
        ]
        let snapshotWindows = previousWindows + [
            WindowSwitcherWindowIdentity(id: "d", processID: 40, windowNumber: 40, title: "D", frame: nil)
        ]

        #expect(WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: ["a", "b", "c"],
            previousIDs: ["a", "b", "c"],
            previousWindows: previousWindows,
            snapshotWindows: snapshotWindows
        ) == ["d", "a", "b", "c"])
    }

    @Test func newWindowInAnExistingApplicationDoesNotDisplaceCommittedRecency() {
        let previousWindows = [
            WindowSwitcherWindowIdentity(id: "a1", processID: 10, windowNumber: 10, title: "A1", frame: nil),
            WindowSwitcherWindowIdentity(id: "b", processID: 20, windowNumber: 20, title: "B", frame: nil)
        ]
        let snapshotWindows = previousWindows + [
            WindowSwitcherWindowIdentity(id: "a2", processID: 10, windowNumber: 11, title: "A2", frame: nil)
        ]

        #expect(WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: ["b", "a1"],
            previousIDs: ["a1", "b"],
            previousWindows: previousWindows,
            snapshotWindows: snapshotWindows
        ) == ["b", "a1", "a2"])
    }

    @Test func initialInventoryDoesNotTreatEveryRunningApplicationAsNew() {
        let snapshotWindows = [
            WindowSwitcherWindowIdentity(id: "a", processID: 10, windowNumber: 10, title: "A", frame: nil),
            WindowSwitcherWindowIdentity(id: "b", processID: 20, windowNumber: 20, title: "B", frame: nil)
        ]

        #expect(WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: ["b", "a"],
            previousIDs: [],
            previousWindows: [],
            snapshotWindows: snapshotWindows
        ) == ["b", "a"])
    }

    @Test func recreatedDBeaverWindowRemainsSecondAfterSwitchingAnotherWindow() {
        // DBeaver can recreate its WindowServer surface while starting. The
        // same visible window then has a new ID and a slightly different title.
        let recentIDs = ["window-chatgpt", "window-11723", "window-code"]
        let frame = CGRect(x: 80, y: 120, width: 1_200, height: 760)
        let previousWindows = [
            WindowSwitcherWindowIdentity(
                id: "window-chatgpt",
                processID: 10,
                windowNumber: 10,
                title: "ChatGPT",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "window-11723",
                processID: 20,
                windowNumber: nil,
                title: "DBeaver Community",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "window-code",
                processID: 30,
                windowNumber: 30,
                title: "Code",
                frame: frame
            )
        ]
        let snapshotWindows = [
            WindowSwitcherWindowIdentity(
                id: "window-chatgpt",
                processID: 10,
                windowNumber: 10,
                title: "ChatGPT",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "window-11733",
                processID: 20,
                windowNumber: nil,
                title: "DBeaver",
                frame: frame
            ),
            WindowSwitcherWindowIdentity(
                id: "window-code",
                processID: 30,
                windowNumber: 30,
                title: "Code",
                frame: frame
            )
        ]

        #expect(WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: recentIDs,
            previousIDs: Set(recentIDs),
            previousWindows: previousWindows,
            snapshotWindows: snapshotWindows
        ) == ["window-chatgpt", "window-11733", "window-code"])
    }

    @Test func openingNewVSCodeWindowPromotesItAboveFinder() {
        let afterFinder = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: ["vscode-old", "finder"],
            windowID: "finder"
        )
        #expect(afterFinder == ["finder", "vscode-old"])

        #expect(WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
            recentIDs: afterFinder,
            previousIDs: Set(afterFinder),
            snapshotIDs: ["finder", "vscode-old", "vscode-new"],
            activatedWindowID: "vscode-new"
        ) == ["vscode-new", "finder", "vscode-old"])
    }

    @Test func thumbnailWorkStartsAtTheSelectionAndFansOut() {
        #expect(WindowSwitcherThumbnailPriority.orderedIndices(count: 5, selectedIndex: 2) == [2, 3, 1, 4, 0])
        #expect(WindowSwitcherThumbnailPriority.orderedIndices(count: 0, selectedIndex: 0).isEmpty)
    }

    @Test func thumbnailPrefetchIsBoundedToEightWindows() {
        let indices = WindowSwitcherThumbnailPriority.prefetchedIndices(count: 40, selectedIndex: 20)

        #expect(indices.count == 8)
        #expect(indices.first == 20)
    }

    @Test func thumbnailCaptureOutputIsBoundedBeforeWindowServerTransfer() {
        let output = WindowSwitcherThumbnailCapturePolicy.outputPixelSize(
            windowSize: CGSize(width: 1_920, height: 1_080),
            maximumPixelSize: CGSize(width: 256, height: 160)
        )

        #expect(output == CGSize(width: 256, height: 144))
        #expect(output.width <= 256)
        #expect(output.height <= 160)
    }

    @Test func cancelledThumbnailWorkCannotRepopulateDisabledCache() {
        #expect(!WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
            taskIsCancelled: true,
            revisionMatches: true,
            showThumbnails: true
        ))
        #expect(!WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
            taskIsCancelled: false,
            revisionMatches: false,
            showThumbnails: true
        ))
        #expect(!WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
            taskIsCancelled: false,
            revisionMatches: true,
            showThumbnails: false
        ))
        #expect(!WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
            taskIsCancelled: false,
            revisionMatches: true,
            showThumbnails: true,
            showIconsOnly: true
        ))
        #expect(WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
            taskIsCancelled: false,
            revisionMatches: true,
            showThumbnails: true
        ))
    }

    @Test func selectedThumbnailRefreshesOnlyForVisibleCapturableSelection() {
        #expect(WindowSwitcherSelectedThumbnailPolicy.shouldRefreshSelectedThumbnail(
            isShowing: true,
            showThumbnails: true,
            showIconsOnly: false,
            hasCapturableWindow: true
        ))
        #expect(!WindowSwitcherSelectedThumbnailPolicy.shouldRefreshSelectedThumbnail(
            isShowing: false,
            showThumbnails: true,
            showIconsOnly: false,
            hasCapturableWindow: true
        ))
        #expect(!WindowSwitcherSelectedThumbnailPolicy.shouldRefreshSelectedThumbnail(
            isShowing: true,
            showThumbnails: false,
            showIconsOnly: false,
            hasCapturableWindow: true
        ))
        #expect(!WindowSwitcherSelectedThumbnailPolicy.shouldRefreshSelectedThumbnail(
            isShowing: true,
            showThumbnails: true,
            showIconsOnly: true,
            hasCapturableWindow: true
        ))
        #expect(!WindowSwitcherSelectedThumbnailPolicy.shouldRefreshSelectedThumbnail(
            isShowing: true,
            showThumbnails: true,
            showIconsOnly: false,
            hasCapturableWindow: false
        ))
    }

    @Test func settingsDecodeMissingFieldsWithSafeDefaults() throws {
        let settings = try JSONDecoder().decode(
            WindowSwitcherSettings.self,
            from: Data(#"{"isEnabled":false}"#.utf8)
        )

        #expect(!settings.isEnabled)
        #expect(settings.includeMinimizedWindows)
        #expect(!settings.includeHiddenApplications)
        #expect(settings.showThumbnails)
        #expect(settings.showWindowTitles)
        #expect(settings.autoMergeApplicationWindows)
    }

    @Test func settingsRoundTripThroughCodable() throws {
        var settings = WindowSwitcherSettings()
        settings.isEnabled = false
        settings.includeMinimizedWindows = false
        settings.includeHiddenApplications = true
        settings.showThumbnails = false
        settings.showWindowTitles = false
        settings.mergeApplicationBundleIdentifiers = ["com.apple.Safari", "com.apple.finder"]
        settings.autoMergeApplicationWindows = false

        let decoded = try JSONDecoder().decode(
            WindowSwitcherSettings.self,
            from: JSONEncoder().encode(settings)
        )
        #expect(decoded == settings)
    }

    @Test @MainActor func changingMergeListInvalidatesInventoryEvenWithoutWindowServerChanges() {
        let model = WindowSwitcherModel(isTrusted: { false })
        let original = model.inventoryRevision
        model.setMergeApplication("com.example.editor", enabled: true)
        let merged = model.inventoryRevision
        #expect(merged > original)
        model.setMergeApplication("com.example.editor", enabled: true)
        #expect(model.inventoryRevision == merged)
        model.setMergeApplication("com.example.editor", enabled: false)
        #expect(model.inventoryRevision > merged)
        #expect(model.diagnosticTaskCount == 0)
    }

    @Test func mergedApplicationsDisplayOnlyOneRepresentativeWindow() {
        var settings = WindowSwitcherSettings()
        settings.mergeApplicationBundleIdentifiers = ["com.cmuxterm.app"]

        #expect(WindowSwitcherApplicationGrouping.displayedIndices(
            isMinimized: [false, true, true, true],
            applicationBundleIdentifier: "com.cmuxterm.app",
            settings: settings
        ) == [0])
        #expect(WindowSwitcherApplicationGrouping.displayedIndices(
            isMinimized: [true, false, true],
            applicationBundleIdentifier: "com.cmuxterm.app",
            settings: settings
        ) == [1])
        #expect(WindowSwitcherApplicationGrouping.displayedIndices(
            isMinimized: [false, true, false],
            applicationBundleIdentifier: "com.apple.Terminal",
            settings: settings
        ) == [0, 1, 2])
    }

    @Test func hiddenMinimizedWindowsStillRespectTheGlobalSettingForUnmergedApplications() {
        var settings = WindowSwitcherSettings()
        settings.includeMinimizedWindows = false

        #expect(WindowSwitcherApplicationGrouping.displayedIndices(
            isMinimized: [false, true, false],
            applicationBundleIdentifier: "com.apple.Terminal",
            settings: settings
        ) == [0, 2])
        #expect(WindowSwitcherApplicationGrouping.displayedIndices(
            isMinimized: [false, true],
            applicationBundleIdentifier: "com.cmuxterm.app",
            settings: settings
        ) == [0])
    }

    @Test func mergeApplicationListSurvivesMissingKeyDecode() throws {
        let settings = try JSONDecoder().decode(
            WindowSwitcherSettings.self,
            from: Data(#"{"isEnabled":false}"#.utf8)
        )
        #expect(settings.mergeApplicationBundleIdentifiers.isEmpty)
    }

    private func serverRecord(
        windowID: CGWindowID,
        title: String,
        frame: CGRect,
        order: Int = 0,
        isOnScreen: Bool = true
    ) -> WindowSwitcherServerRecord {
        WindowSwitcherServerRecord(
            windowID: windowID,
            processID: 4242,
            title: title,
            frame: frame,
            order: order,
            isOnScreen: isOnScreen
        )
    }
}
