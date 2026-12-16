import Foundation
import Testing
@testable import MacPilotRightClickKit

@MainActor
struct RightClickOpenWithTests {
    @Test func deletionRequiresSelectedItemsAndNeverFallsBackToTheBrowsedFolder() {
        for trigger: MenuTrigger in [.toolbar, .contextualItems, .contextualContainer, .contextualSidebar] {
            let event = ClickEventPayload.finderAction(
                "delete-direct", trigger: trigger, selected: [], targeted: "/Projects"
            )
            #expect(event.target.isEmpty)
        }
        let files = ["/Projects/first", "/Projects/literal%20"]
        let event = ClickEventPayload.finderAction(
            "delete-direct", trigger: .toolbar, selected: files, targeted: "/Projects"
        )
        #expect(event.target == files)
        #expect(event.trigger == .contextualItems)
        let background = ClickEventPayload.finderAction(
            "delete-direct", trigger: .contextualContainer, selected: files, targeted: "/Projects"
        )
        #expect(background.target.isEmpty)
        let copy = ClickEventPayload.finderAction(
            "copy-path", trigger: .toolbar, selected: [], targeted: "/Projects"
        )
        #expect(copy.target == ["/Projects"])
    }

    @Test func unhideAffectsEverySelectedItemButOnlyEnumeratesAnExplicitBackgroundClick() {
        let files = ["/Projects/folder", "/Projects/literal%20"]
        for trigger: MenuTrigger in [.contextualItems, .toolbar] {
            let event = ClickEventPayload.finderAction(
                "unhide", trigger: trigger, selected: files, targeted: "/Projects"
            )
            let items = RightClickFileOperations.visibilityTargets(event.target, trigger: event.trigger.rawValue) { _ in
                Issue.record("Selecting a folder must not change the visibility of its children")
                return []
            }
            #expect(items.map(\.path) == files)
        }
        let background = ClickEventPayload.finderAction(
            "unhide", trigger: .contextualContainer, selected: files, targeted: "/Projects"
        )
        let items = RightClickFileOperations.visibilityTargets(background.target, trigger: background.trigger.rawValue) { url in
            #expect(url.path == "/Projects")
            return [url.appendingPathComponent("one"), url.appendingPathComponent("two")]
        }
        #expect(items.map(\.path) == ["/Projects/one", "/Projects/two"])
    }

    @Test func submitsFiveSelectedFilesInOneRequestAndPreservesLiteralPaths() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = ["my photo.jpg", "literal%20.png", "照片.heic", "anim.webp", "pages.pdf"].map {
            directory.appending(path: $0, directoryHint: .notDirectory)
        }
        for file in files { try Data().write(to: file) }
        let viewer = URL(filePath: "/Applications/MacPilot.app", directoryHint: .isDirectory)
        var batches: [[URL]] = []
        RightClickFileOperations.openSelection(files.map(\.path), with: viewer) { urls, app in
            #expect(app == viewer)
            batches.append(urls)
        }
        #expect(batches == [files])
        #expect(batches.flatMap { $0 }.allSatisfy { !$0.hasDirectoryPath })
    }

    @Test func anotherApplicationStillReceivesRealDirectoriesAndEmptySelectionDoesNotLaunchIt() {
        let app = URL(filePath: "/Applications/Other.app", directoryHint: .isDirectory)
        let directory = FileManager.default.temporaryDirectory
        RightClickFileOperations.openSelection([], with: app) { _, _ in
            Issue.record("An empty Finder selection must not launch an application")
        }
        RightClickFileOperations.openSelection([directory.path], with: app) { urls, target in
            #expect(target == app)
            #expect(urls.map(\.path) == [directory.path])
            #expect(urls.first?.hasDirectoryPath == true)
        }
    }
}
