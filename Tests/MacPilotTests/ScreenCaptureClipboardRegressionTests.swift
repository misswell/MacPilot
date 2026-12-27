import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MacPilot

struct ScreenCaptureClipboardRegressionTests {
    @MainActor @Test func scrollingRailSeparatesStartingAStitchFromCopyingOneFrame() throws {
        var actions: [AreaSelectionAction] = []
        let rail = AreaSelectionActionBar(mode: .actions, language: .simplifiedChinese, scrolling: true) {
            actions.append($0)
        }
        let start = try #require(rail.saveControl)
        let copy = try #require(rail.copyControl)
        #expect(start.toolTip == "开始拼接（回车）")
        #expect(copy.toolTip == "仅复制当前帧")
        start.performClick(nil)
        copy.performClick(nil)
        let model = SmartAnnotationModel(initialTool: .counter)
        defer { withExtendedLifetime(model) {} }
        rail.bindAnnotationSession(.init(model: model) {
            actions.append($0)
        })
        #expect(copy.toolTip == "复制")
        start.performClick(nil)
        #expect(actions == [.scrollingCapture, .copy, .save])
    }

    @MainActor @Test func uploadHUDKeepsTheNewClipboardUntilTheUserRequestsTheLink() throws {
        let clipboard = NSPasteboard.withUniqueName()
        defer { clipboard.releaseGlobally() }
        let hud = ImageHostingUploadHUD(clipboard: clipboard)
        let url = try #require(URL(string: "https://example.invalid/first.png"))
        #expect(hud.begin(language: .simplifiedChinese))
        #expect(!hud.begin(language: .english))
        #expect(SmartCaptureClipboard.copyText("later", to: clipboard))
        hud.succeed(url: url, language: .simplifiedChinese)
        #expect(clipboard.string(forType: .string) == "later")
        #expect(!hud.isUploading)
        hud.copyPendingLink()
        #expect(clipboard.string(forType: .string) == url.absoluteString)
        let change = clipboard.changeCount
        hud.copyPendingLink()
        #expect(clipboard.changeCount == change)
        #expect(hud.begin(language: .english))
        hud.fail(error: CancellationError(), language: .english)
        #expect(!hud.isUploading)
        #expect(clipboard.changeCount == change)
    }

    @MainActor @Test func importedHoverBindingsCannotConsumeTypingOrRegisterTwice() throws {
        let name = "capture.shortcuts.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let keys = QuickAccessActionShortcutStore(defaults: defaults)
        keys.setShortcut(ShortcutConfig(keyCode: 8, modifiers: 0), for: .copy)
        keys.setShortcut(SmartCaptureShortcutBinding.displayRecovery.cardShortcut, for: .edit)
        let shared = SmartCaptureShortcutBinding(keyCode: 1, modifiers: .command).cardShortcut
        keys.setShortcut(shared, for: .saveOrOpen)
        keys.setShortcut(shared, for: .dismiss)
        let loaded = QuickAccessActionShortcutStore(defaults: defaults)
        let actions = QuickAccessActionConfigurationStore(defaults: defaults)
        let registry = QuickAccessHoverShortcutRegistry(store: loaded, actions: actions)
        actions.setEnabled(.pinToScreen, enabled: true)
        #expect(registry.eligibleBindings.contains { $0.action == .pinToScreen })
        actions.setEnabled(.pinToScreen, enabled: false)
        #expect(!registry.eligibleBindings.contains { $0.action == .pinToScreen })
        #expect(!loaded.activeBindings.contains { $0.action == .copy || $0.action == .edit })
        #expect(loaded.activeBindings.filter { $0.shortcut == shared }.count == 1)
        loaded.isEnabled = false
        #expect(loaded.activeBindings.isEmpty)
    }

    @Test @MainActor func delayedPasteReadsTheCopiedVersionEvenWhenTheFileIsReplaced() throws {
        let board = NSPasteboard.withUniqueName()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            board.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let file = root.appendingPathComponent("last.png")
        let image = try makeImage(width: 20, height: 10, color: NSColor.blue.cgColor)
        #expect(SmartCaptureClipboard.copy(image: image, to: board, cacheURL: file))
        let original = try Data(contentsOf: file)
        // No pasteboard read until the file has been atomically replaced.
        try Data([42]).write(to: file, options: .atomic)
        #expect(board.data(forType: .png) == original)
        let generation = board.changeCount
        #expect(!SmartCaptureClipboard.copy(imageURL: root, to: board))
        #expect(board.changeCount == generation)
    }

    @Test func offlineHistorySurvivesNewCapturesAndRelocatesOnlyTheOriginal() throws {
        let name = "MacPilot.OfflineHistory." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: folder)
        }
        let a = folder.appendingPathComponent("a.png")
        let b = folder.appendingPathComponent("b.png")
        let renamed = folder.appendingPathComponent("original.png")
        try Data([1, 2, 3]).write(to: a)
        let original = SmartCaptureHistoryStore.record(url: a, width: 2, height: 1, byteCount: 3, defaults: defaults)
        try FileManager.default.moveItem(at: a, to: renamed)
        #expect(SmartCaptureHistoryStore.load(defaults: defaults).isEmpty)
        #expect(SmartCaptureHistoryStore.entries(defaults: defaults) == [original])
        try Data([3, 2, 1]).write(to: b)
        SmartCaptureHistoryStore.record(url: b, width: 2, height: 1, byteCount: 3, defaults: defaults)
        #expect(SmartCaptureHistoryStore.entries(defaults: defaults).count == 2)
        #expect(throws: CaptureHistoryFile.Failure.self) { try CaptureHistoryFile.relocated(original, to: b) }
        let moved = try CaptureHistoryFile.relocated(original, to: renamed)
        #expect(moved.id == original.id)
        #expect(moved.date == original.date)
        #expect(CaptureHistoryFileStatus.check(moved) == .available)
        #expect(SmartCaptureHistoryStore.remove(original.id, from: [moved]).isEmpty)
        #expect(try Data(contentsOf: renamed) == Data([1, 2, 3]))
    }

    @Test func trashFailureAndPathReplacementPreserveFilesWithoutInvokingRealTrash() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: folder) }
        let file = folder.appendingPathComponent("item.png")
        let moved = folder.appendingPathComponent("moved.png")
        try Data([1, 2]).write(to: file)
        let item = SmartCaptureHistoryItem(url: file, width: 1, height: 1, byteCount: 2)
        #expect(throws: CocoaError.self) {
            try CaptureHistoryFile.trash(item) { _ in throw CocoaError(.fileWriteNoPermission) }
        }
        #expect(CaptureHistoryFileStatus.check(item) == .available)
        try CaptureHistoryFile.trash(item) { try manager.moveItem(at: $0, to: moved) }
        func verifyRefusal() {
            #expect(throws: CaptureHistoryFile.Failure.self) {
                try CaptureHistoryFile.trash(item) { _ in Issue.record("An unrelated file would be removed") }
            }
        }
        verifyRefusal()
        try Data([1, 2]).write(to: file)
        #expect(CaptureHistoryFileStatus.check(item) == .changed)
        verifyRefusal()
        try manager.removeItem(at: file)
        try manager.createSymbolicLink(at: file, withDestinationURL: moved)
        verifyRefusal()
        try manager.removeItem(at: file)
        try manager.createDirectory(at: file, withIntermediateDirectories: true)
        verifyRefusal()
        #expect(try Data(contentsOf: moved) == Data([1, 2]))
        let legacy = try JSONDecoder().decode(SmartCaptureHistoryItem.self, from: JSONSerialization.data(
            withJSONObject: ["path": moved.path, "width": 1, "height": 1, "byteCount": 2]
        ))
        #expect(CaptureHistoryFileStatus.check(legacy) == .unverified)
        #expect(throws: CaptureHistoryFile.Failure.self) {
            try CaptureHistoryFile.trash(legacy) { _ in Issue.record("A legacy path must not be trusted") }
        }
    }

    @Test func actionPresetsDescribeExactlyWhatTheSelectedModeWillReceive() throws {
        let modes: [CaptureMode] = [.area, .smartElement, .fullscreen, .activeWindow, .applicationWindow, .scrolling]
        for mode in modes {
            for preset in ScreenCaptureActionPreset.allCases {
                if mode == .scrolling && preset == .annotate {
                    #expect(preset.actions(for: mode) == nil)
                    continue
                }
                let actions = try #require(preset.actions(for: mode))
                #expect(actions.copyToClipboard == (preset == .copy || preset == .saveAndCopy))
                #expect(actions.saveToDisk == (preset == .saveAndCopy))
                #expect(actions.openAnnotation == (preset == .annotate))
                #expect(actions.showQuickAccess == (preset == .review))
                #expect(!actions.pinToScreen)
                let labels = actions.summaryKeys(for: mode)
                #expect(labels.count == (preset == .saveAndCopy ? 2 : 1))
                for key in labels + [preset.titleKey] {
                    #expect(AppText.value(key, language: .english) != key)
                    #expect(AppText.value(key, language: .simplifiedChinese) != key)
                }
                let stored = PostCaptureConfiguration(perModeActions: [mode.rawValue: actions])
                let roundTrip = try JSONDecoder().decode(
                    PostCaptureConfiguration.self, from: JSONEncoder().encode(stored)
                )
                #expect(roundTrip.sanitized() == stored)
            }
        }
    }

    @Test @MainActor func cardButtonMovesSwapAndPersistWithoutLosingOtherSlots() throws {
        let name = "MacPilot.CardPositions." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = QuickAccessActionConfigurationStore(defaults: defaults)
        store.moveButton(.copy, to: .bottomTrailing)
        #expect(store.action(in: .centerTop) == .pinToScreen)
        #expect(store.action(in: .bottomTrailing) == .copy)
        #expect(Set(store.slotAssignments.values) == Set(QuickAccessActionKind.allCases))
        store.moveButton(.copy, to: nil)
        let restored = QuickAccessActionConfigurationStore(defaults: defaults)
        #expect(restored.action(in: .bottomTrailing) == nil)
        #expect(restored.isEnabled(.copy))
        #expect(restored.action(in: .centerTop) == .pinToScreen)
        restored.resetToDefaults()
        #expect(restored.slotAssignments == QuickAccessActionSlot.defaultAssignments)
        for key in QuickAccessActionKind.allCases.map({ "scQAAction_" + $0.rawValue })
            + QuickAccessActionSlot.allCases.map({ "scQASlot_" + $0.rawValue }) {
            #expect(AppText.value(key, language: .english) != key)
            #expect(AppText.value(key, language: .simplifiedChinese) != key)
        }
    }

    @Test @MainActor func lateOCRAndUploadResultsLeaveNewerClipboardContentAlone() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let url = try #require(URL(string: "https://example.invalid/screenshot.png"))
        let initial = board.changeCount
        #expect(SmartCaptureClipboard.copyText("newer selection", to: board))
        let afterCopy = board.changeCount
        #expect(!SmartCaptureClipboard.copyText("old OCR", expectedChangeCount: initial, to: board))
        #expect(!ImageHostingClipboard.copy(urls: [url], expectedChangeCount: initial, to: board))
        #expect(!ImageHostingClipboard.copy(urls: [], expectedChangeCount: afterCopy, to: board))
        #expect(!SmartCaptureClipboard.copyText("", to: board))
        #expect(board.changeCount == afterCopy)
        #expect(board.string(forType: .string) == "newer selection")
        #expect(ImageHostingClipboard.copy(urls: [url], expectedChangeCount: afterCopy, to: board))
        #expect(board.string(forType: .string) == url.absoluteString)
    }

    @Test func importedPinShortcutsCannotStealSelectionOrEditorCommands() throws {
        for (keyCode, modifiers): (UInt16, InputSourceShortcutModifiers) in [
            (8, .command), (8, .control), (8, [.command, .shift]),
            (1, .command), (1, .control), (6, .command), (6, [.command, .shift]),
            (123, .control), (125, .shift)
        ] {
            let binding = SmartCaptureShortcutBinding(keyCode: keyCode, modifiers: modifiers)
            var settings = ScreenCaptureSettings()
            settings.postSelectionPinShortcut = binding
            let decoded = try JSONDecoder().decode(ScreenCaptureSettings.self, from: JSONEncoder().encode(settings))
            #expect(decoded.postSelectionPinShortcut == ScreenCaptureShortcutKind.postSelectionPin.defaultBinding)
        }
        let custom = SmartCaptureShortcutBinding(keyCode: 8, modifiers: [.option, .command])
        #expect(ScreenCaptureSettings(postSelectionPinShortcut: custom).postSelectionPinShortcut == custom)
    }

    @Test func screenshotFeedbackHasExplicitChineseAndEnglishCopy() {
        for key in ["scCaptureCropFailed", "scSelectionShortcutReserved", "scUploadLinkPending",
                    "scHistoryRemoveOnly", "scClipboardPreserved", "scActionsEmpty"] {
            let chinese = AppText.value(key, language: .simplifiedChinese)
            let english = AppText.value(key, language: .english)
            #expect(chinese != key && english != key)
            #expect(chinese != english)
        }
    }

    @Test @MainActor func screenshotCopiesReachHistoryImmediatelyAndSurviveCacheReplacement() throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let cache = directory.appendingPathComponent("LastScreenCapture.png")
        let storage = directory.appendingPathComponent("history.json")
        let monitor = ClipboardMonitor(pasteboard: board, pasteAction: { Issue.record("Unexpected paste") })
        let model = ClipboardModel(historyStorageURL: storage, monitor: monitor)
        defer { model.shutdown() }
        monitor.start()
        #expect(model.diagnosticObserverCount == 1)
        let blue = try makeImage(width: 20, height: 10, color: NSColor.blue.cgColor)
        #expect(SmartCaptureClipboard.copy(image: blue, to: board, cacheURL: cache))
        let bytes = try #require(board.data(forType: .png))
        let first = try #require(model.history.items.first)
        #expect(first.isImage)
        #expect(first.contents.first?.isExternal == true)
        #expect(first.imageData == bytes)
        monitor.checkForChangesInPasteboard()
        #expect(model.history.items.first?.numberOfCopies == 1)

        let red = try makeImage(width: 20, height: 10, color: NSColor.red.cgColor)
        #expect(SmartCaptureClipboard.copy(image: red, to: board, cacheURL: cache))
        #expect(model.history.items.count == 2)
        #expect(model.history.items.first?.imageData == board.data(forType: .png))
        monitor.copy(first)
        #expect(board.data(forType: .png) == bytes)
        #expect(model.history.items.count == 2)
        #expect(model.history.allItems.first(where: { $0.id == first.id })?.numberOfCopies == 1)
        try FileManager.default.removeItem(at: cache)
        model.history.flush()
        let reloaded = ClipboardHistory(storageURL: storage)
        #expect(reloaded.items.count == 2)
        #expect(reloaded.items.first(where: { $0.id == first.id })?.imageData == bytes)
        model.shutdown()
        #expect(model.diagnosticObserverCount == 0)
    }

    @Test(arguments: [ScreenCaptureImageFormat.jpeg, .heic])
    @MainActor func historyKeepsEncodedBytesAndReplaysPNG(format: ScreenCaptureImageFormat) throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        var received: ClipboardItem?
        monitor.onNewCopy { received = $0 }
        monitor.start()
        defer { monitor.stop() }
        let image = try makeImage(width: 64, height: 64, color: NSColor.red.cgColor)
        let source = directory.appendingPathComponent("shot.\(format.fileExtension)")
        let destination = try #require(CGImageDestinationCreateWithURL(
            source as CFURL, format.utType.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        let bytes = try Data(contentsOf: source)
        #expect(SmartCaptureClipboard.copy(imageURL: source, to: board))
        let item = try #require(received)
        #expect(item.contents.first?.type == format.utType.identifier)
        #expect(item.imageData == bytes)
        #expect(item.thumbnailImage != nil)
        let originalPNG = try #require(board.data(forType: .png))
        try FileManager.default.removeItem(at: source)
        received = nil
        monitor.copy(item)
        ClipboardContentStore.delete(itemID: item.id)
        #expect(board.data(forType: .png) == originalPNG)
        #expect(board.data(forType: NSPasteboard.PasteboardType(format.utType.identifier)) == bytes)
        #expect(received == nil)
    }

    @Test @MainActor func screenshotHistoryOnlyObservesSuccessfulCopiesWhileRunningOnItsBoard() throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let board = NSPasteboard.withUniqueName()
        let other = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); other.releaseGlobally() }
        let cache = directory.appendingPathComponent("shot.png")
        let monitor = ClipboardMonitor(pasteboard: board)
        var received = [ClipboardItem]()
        monitor.onNewCopy { received.append($0) }
        defer { monitor.stop() }
        let image = try makeImage(width: 4, height: 5, color: NSColor.blue.cgColor)
        #expect(SmartCaptureClipboard.copy(image: image, to: board, cacheURL: cache))
        monitor.start()
        monitor.start()
        monitor.isSuspended = true
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        monitor.isSuspended = false
        #expect(!SmartCaptureClipboard.copy(imageURL: directory.appendingPathComponent("missing.png"), to: board))
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: other))
        monitor.checkForChangesInPasteboard()
        #expect(received.isEmpty)
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        #expect(received.count == 1)
        monitor.stop()
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        #expect(received.count == 1)
        monitor.start()
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        #expect(received.count == 2)
    }

    private func makeImage(width: Int, height: Int, color: CGColor) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func retinaCropUsesNegativeVirtualDisplayOrigin() throws {
        let image = try makeImage(
            width: 200,
            height: 100,
            color: CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        )
        let screenFrame = CGRect(x: -200, y: -50, width: 100, height: 50)
        let selection = CGRect(x: -190, y: -45, width: 20, height: 10)
        let snapshot = FrozenDisplaySnapshot(
            displayID: 101,
            screenFrame: screenFrame,
            scaleFactor: 2,
            colorSpaceName: nil,
            image: image
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)
        let result = try session.cropImage(for: AreaSelectionResult(
            target: .rect(selection),
            displayID: 101,
            mode: .screenshot
        ))

        #expect(result.image.width == 40)
        #expect(result.image.height == 20)
        #expect(result.screenRect == selection)
    }

    @Test func rotatedPortraitDisplayCropUsesItsOwnFrameAndScale() throws {
        let image = try makeImage(
            width: 100,
            height: 200,
            color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        )
        let screenFrame = CGRect(x: -1_000, y: 50, width: 50, height: 100)
        let selection = CGRect(x: -975, y: 75, width: 20, height: 30)
        let snapshot = FrozenDisplaySnapshot(
            displayID: 102,
            screenFrame: screenFrame,
            scaleFactor: 2,
            colorSpaceName: nil,
            image: image
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)
        let result = try session.cropImage(for: AreaSelectionResult(
            target: .rect(selection),
            displayID: 102,
            mode: .screenshot
        ))

        #expect(result.image.width == 40)
        #expect(result.image.height == 60)
        #expect(result.screenRect == selection)
    }

    @Test func mixedDisplayScaleCompositeKeepsEachDisplayAtItsGlobalPosition() throws {
        let retinaImage = try makeImage(
            width: 200,
            height: 200,
            color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        )
        let standardImage = try makeImage(
            width: 100,
            height: 100,
            color: CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        )
        let snapshots = [
            FrozenDisplaySnapshot(
                displayID: 201,
                screenFrame: CGRect(x: -100, y: 0, width: 100, height: 100),
                scaleFactor: 2,
                colorSpaceName: nil,
                image: retinaImage
            ),
            FrozenDisplaySnapshot(
                displayID: 202,
                screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
                scaleFactor: 1,
                colorSpaceName: nil,
                image: standardImage
            )
        ]

        let session = FrozenAreaCaptureSession.fromSnapshots(snapshots)
        let selection = CGRect(x: -50, y: 20, width: 100, height: 40)
        let result = try session.cropCompositeImage(for: AreaSelectionResult(
            target: .rect(selection),
            displayID: 201,
            mode: .screenshot,
            displayIDs: [201, 202]
        ))
        let bitmap = NSBitmapImageRep(cgImage: result.image)
        let leftPixel = try #require(bitmap.colorAt(x: 20, y: 40)?.usingColorSpace(.deviceRGB))
        let rightPixel = try #require(bitmap.colorAt(x: 180, y: 40)?.usingColorSpace(.deviceRGB))

        #expect(result.image.width == 200)
        #expect(result.image.height == 80)
        #expect(result.screenRect == selection)
        #expect(leftPixel.redComponent > 0.8)
        #expect(rightPixel.blueComponent > 0.8)
    }
}
