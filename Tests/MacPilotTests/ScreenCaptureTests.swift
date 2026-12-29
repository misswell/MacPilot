import Foundation
import AppKit
import CoreGraphics
import Carbon.HIToolbox
import Testing
@testable import MacPilot

private final class ScreenCaptureFrameLifetimeProbe: @unchecked Sendable {
    private(set) var activeFrameCount = 0
    private(set) var maximumActiveFrameCountDuringSave = 0

    func acquire() -> ScreenCaptureFrameToken {
        activeFrameCount += 1
        return ScreenCaptureFrameToken(probe: self)
    }

    func recordSave() {
        maximumActiveFrameCountDuringSave = max(
            maximumActiveFrameCountDuringSave,
            activeFrameCount
        )
    }

    fileprivate func releaseFrame() {
        activeFrameCount -= 1
    }
}

private final class ScreenCaptureFrameToken: @unchecked Sendable {
    private weak var probe: ScreenCaptureFrameLifetimeProbe?

    init(probe: ScreenCaptureFrameLifetimeProbe) {
        self.probe = probe
    }

    deinit {
        probe?.releaseFrame()
    }
}

private struct ScreenCaptureTestFrame: @unchecked Sendable {
    let token: ScreenCaptureFrameToken
}

struct ScreenCaptureTests {
    @Test @MainActor func retentionPreservesUnownedFilesAndSymlinks() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let day = root.appendingPathComponent("2020-01-01")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let names = ["notes.txt", "user.png", "MacPilot_2020-01-01_12-00-01.png", ".hidden"]
        for name in names { try Data([42]).write(to: day.appendingPathComponent(name)) }
        let owned = day.appendingPathComponent("MacPilot_2020-01-01_12-00-02.png")
        try Data([1, 2]).write(to: owned)
        ScheduledCaptureOwnership.mark(owned)
        let alias = root.appendingPathComponent("2020-01-02")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: day)
        let model = ScreenCaptureModel()
        model.testUpdateSettings { $0.outputFolder = root.path }
        let leases = ClipboardArtifactLeaseManager.shared
        leases.retain(url: owned, consumer: "retention-test")
        await model.cleanupOldScreenshots()
        #expect(FileManager.default.fileExists(atPath: owned.path))
        leases.release(url: owned, consumer: "retention-test")
        await model.cleanupOldScreenshots()
        #expect(!FileManager.default.fileExists(atPath: owned.path))
        for name in names { #expect(FileManager.default.fileExists(atPath: day.appendingPathComponent(name).path)) }
        #expect(FileManager.default.fileExists(atPath: alias.path))
    }

    @Test @MainActor func retentionOnlyDeletesScheduledCapturesAndPreservesManualEditedAndExternalFiles() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureRetention-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let calendar = Calendar.current
        let now = calendar.startOfDay(for: Date()).addingTimeInterval(12 * 60 * 60)
        let oldDate = try #require(calendar.date(byAdding: .day, value: -10, to: now))
        let boundaryDate = try #require(calendar.date(byAdding: .day, value: -5, to: now))
        let configuration = ScreenCaptureSaveConfiguration(
            outputFolder: root.path,
            imageFormat: .png,
            quality: 1
        )
        let image = SendableScreenCaptureImage(
            value: try #require(makeTestImage(width: 8, height: 8, color: .red))
        )

        let manual = try ScreenCaptureStorage.save(
            image: image,
            displayIndex: nil,
            date: oldDate,
            configuration: configuration,
            retention: .preserve
        )
        let scheduled = try ScreenCaptureStorage.save(
            image: image,
            displayIndex: nil,
            date: oldDate,
            configuration: configuration,
            retention: .scheduled
        )
        let edited = try ScreenCaptureStorage.save(
            image: image,
            displayIndex: nil,
            date: oldDate,
            configuration: configuration,
            retention: .scheduled
        )
        _ = try ScreenCaptureStorage.replace(
            image: image,
            at: edited.url,
            configuration: configuration
        )
        let boundary = try ScreenCaptureStorage.save(
            image: image,
            displayIndex: nil,
            date: boundaryDate,
            configuration: configuration,
            retention: .scheduled
        )
        let scheduledCanonicalURL = scheduled.url.standardizedFileURL
            .resolvingSymlinksInPath().standardizedFileURL

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        let oldDay = root.appendingPathComponent(formatter.string(from: oldDate), isDirectory: true)
        try FileManager.default.createDirectory(at: oldDay, withIntermediateDirectories: true)
        let external = oldDay.appendingPathComponent("MacPilot_external.png")
        try Data([1, 2, 3]).write(to: external)

        let deleted = await ScreenCaptureStorage.cleanup(
            folder: root.path,
            maximumAgeInDays: 5,
            now: now
        )

        #expect(!FileManager.default.fileExists(atPath: scheduled.url.path))
        #expect(FileManager.default.fileExists(atPath: manual.url.path))
        #expect(FileManager.default.fileExists(atPath: edited.url.path))
        #expect(FileManager.default.fileExists(atPath: boundary.url.path))
        #expect(FileManager.default.fileExists(atPath: external.path))
        let deletedCanonicalURLs = deleted.deletedURLs.map {
            $0.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        }
        #expect(deletedCanonicalURLs == [scheduledCanonicalURL])
    }

    @Test @MainActor func legacyScheduledOwnershipMarkerIsNeverDeletedAndClearRemovesBothMarkers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureLegacyOwnership-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let day = root.appendingPathComponent("2020-01-01", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)

        let legacyKey = "com.misswell.macpilot.scheduled-capture"
        let legacy = day.appendingPathComponent("MacPilot_legacy.png")
        try Data([1, 2]).write(to: legacy)
        let legacyMarker = Data("legacy-owner".utf8)
        legacyMarker.withUnsafeBytes {
            _ = setxattr(legacy.path, legacyKey, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }

        let owned = day.appendingPathComponent("MacPilot_owned.png")
        try Data([3, 4]).write(to: owned)
        ScheduledCaptureOwnership.mark(owned)

        let cleared = day.appendingPathComponent("MacPilot_cleared.png")
        try Data([5, 6]).write(to: cleared)
        ScheduledCaptureOwnership.mark(cleared)
        legacyMarker.withUnsafeBytes {
            _ = setxattr(cleared.path, legacyKey, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        ScheduledCaptureOwnership.clear(at: cleared)
        #expect(!ScheduledCaptureOwnership.matches(cleared))
        let legacyValueLength = legacyKey.withCString { name in
            getxattr(cleared.path, name, nil, 0, 0, XATTR_NOFOLLOW)
        }
        #expect(legacyValueLength < 0)

        let model = ScreenCaptureModel()
        model.testUpdateSettings { $0.outputFolder = root.path }
        await model.cleanupOldScreenshots()

        #expect(FileManager.default.fileExists(atPath: legacy.path))
        #expect(!FileManager.default.fileExists(atPath: owned.path))
        #expect(FileManager.default.fileExists(atPath: cleared.path))
    }

    @Test @MainActor func cleanupMatchesHistoryAcrossPrivateVarAliases() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureCanonicalCleanup-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = UserDefaults.standard
        let historyKey = "MacPilot.smartCapture.history.v1"
        let previousHistory = defaults.object(forKey: historyKey)
        defer {
            try? FileManager.default.removeItem(at: root)
            if let previousHistory {
                defaults.set(previousHistory, forKey: historyKey)
            } else {
                defaults.removeObject(forKey: historyKey)
            }
        }
        let calendar = Calendar.current
        let now = calendar.startOfDay(for: Date()).addingTimeInterval(12 * 60 * 60)
        let oldDate = try #require(calendar.date(byAdding: .day, value: -10, to: now))
        let configuration = ScreenCaptureSaveConfiguration(
            outputFolder: root.path,
            imageFormat: .png,
            quality: 1
        )
        let saved = try ScreenCaptureStorage.save(
            image: SendableScreenCaptureImage(
                value: try #require(makeTestImage(width: 12, height: 8, color: .green))
            ),
            displayIndex: nil,
            date: oldDate,
            configuration: configuration,
            retention: .scheduled
        )
        SmartCaptureHistoryStore.save([
            SmartCaptureHistoryItem(
                url: saved.url,
                date: oldDate,
                width: 12,
                height: 8,
                byteCount: saved.size
            )
        ])

        let model = ScreenCaptureModel()
        defer { model.shutdown() }
        model.testUpdateSettings {
            $0.outputFolder = root.path
            $0.maxRetentionDays = 5
            $0.smartCaptureEnabled = false
        }
        model.activateFromConfiguration()
        await model.cleanupOldScreenshots()

        #expect(model.captureHistory.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: saved.url.path))
    }

    @Test @MainActor func reEnablingCaptureDoesNotRepeatOrphanTempCleanup() {
        let model = ScreenCaptureModel()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureHousekeeping-\(UUID().uuidString)",
            isDirectory: true
        )
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.testUpdateSettings { $0.smartCaptureEnabled = false }
        model.testDefaultOutputFolderURL = { folder }
        var cleanupCount = 0
        model.testCleanupOrphanedTempCaptures = { cleanupCount += 1 }

        model.activateFromConfiguration()
        model.setEnabled(true)
        model.setEnabled(false)
        model.setEnabled(true)
        model.setScreenshotEnabled(false)
        model.setScreenshotEnabled(true)

        #expect(cleanupCount == 1)
        model.shutdown()
    }

    @Test func failedPermanentSaveKeepsRetryableTemporaryFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureFallback-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let blocker = root.appendingPathComponent("not-a-directory")
        try Data([1]).write(to: blocker)
        let fallbackURL = root.appendingPathComponent("fallback.png")
        let image = SendableScreenCaptureImage(
            value: try #require(makeTestImage(width: 10, height: 10, color: .blue))
        )
        let configuration = ScreenCaptureSaveConfiguration(
            outputFolder: blocker.path,
            imageFormat: .png,
            quality: 1
        )

        let result = ScreenCaptureModel.persistCapture(
            image: image,
            configuration: configuration,
            temporaryURL: fallbackURL,
            fallbackURL: fallbackURL,
            displayIndex: nil,
            retention: .preserve
        )
        let outcome = try result.get()
        #expect(outcome.isTemporary)
        #expect(outcome.warning != nil)
        #expect(outcome.url == fallbackURL)
        #expect(FileManager.default.fileExists(atPath: fallbackURL.path))
        #expect(!outcome.satisfiesDestination(for: .annotatedSave))
        #expect(!outcome.satisfiesDestination(for: .explicitSave))
        #expect(outcome.satisfiesDestination(for: .explicitCopy))
        #expect(outcome.satisfiesDestination(for: .automatic))
    }

    @Test @MainActor func openAnnotationWithoutQuickAccessKeepsResultAndPresentsEditor() async throws {
        let model = ScreenCaptureModel()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureAnnotation-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.testDefaultOutputFolderURL = { folder }
        model.testUpdateSettings { settings in
            settings.saveAfterCapture = false
            settings.copyAfterCapture = false
            settings.showQuickAccess = false
            settings.pinAfterCapture = false
            settings.postCaptureConfiguration.perModeActions[CaptureMode.area.rawValue] = PostCaptureActionSet(
                saveToDisk: false,
                copyToClipboard: false,
                showQuickAccess: false,
                pinToScreen: false,
                openAnnotation: true
            )
        }
        var presentedURL: URL?
        model.testAnnotationPresenter = { _, url in
            presentedURL = url
            return true
        }
        var delivered: Bool?
        model.handleCapturedImage(
            try #require(makeTestImage(width: 10, height: 8, color: .green)),
            request: CaptureRequest(mode: .area, trigger: .shortcut, intent: .automatic),
            completion: { delivered = $0 }
        )
        await waitUntil { delivered != nil && presentedURL != nil }
        defer {
            if let presentedURL { try? FileManager.default.removeItem(at: presentedURL) }
        }

        #expect(delivered == true)
        #expect(presentedURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)
    }

    @Test @MainActor func clipboardChangedDuringEncodingKeepsNewTextAndOffersImageRecovery() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = ScreenCaptureModel()
        model.clipboardPasteboard = board
        model.testUpdateSettings { settings in
            settings.postCaptureConfiguration.perModeActions[CaptureMode.area.rawValue] = PostCaptureActionSet(
                saveToDisk: false, copyToClipboard: true, showQuickAccess: false,
                pinToScreen: false, openAnnotation: false
            )
        }
        let manager = QuickAccessManager.shared
        let originalIDs = Set(manager.items.map(\.id))
        var delivered: Bool?
        model.handleCapturedImage(
            try #require(makeTestImage(width: 8, height: 8, color: .orange)),
            request: CaptureRequest(mode: .area, trigger: .shortcut, intent: .automatic),
            completion: { delivered = $0 }
        )
        #expect(SmartCaptureClipboard.copyText("a later copy", to: board))
        await waitUntil { delivered != nil }
        #expect(delivered == false)
        #expect(board.string(forType: .string) == "a later copy")
        let recovered = try #require(manager.items.first { !originalIDs.contains($0.id) })
        defer { manager.removeItem(id: recovered.id) }
        #expect(FileManager.default.fileExists(atPath: recovered.url.path))
    }

    @Test @MainActor func clipboardFailureDoesNotSuppressOpenAnnotation() async throws {
        let model = ScreenCaptureModel()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureAnnotationCopyFailure-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        model.clipboardPasteboard = pasteboard
        model.testFailClipboardWrite = true
        model.testDefaultOutputFolderURL = { folder }
        model.testUpdateSettings { settings in
            settings.saveAfterCapture = false
            settings.copyAfterCapture = false
            settings.showQuickAccess = false
            settings.pinAfterCapture = false
            settings.postCaptureConfiguration.perModeActions[CaptureMode.area.rawValue] = PostCaptureActionSet(
                saveToDisk: false,
                copyToClipboard: true,
                showQuickAccess: false,
                pinToScreen: false,
                openAnnotation: true
            )
        }
        var presentedURL: URL?
        model.testAnnotationPresenter = { _, url in
            presentedURL = url
            return true
        }
        var delivered: Bool?
        model.handleCapturedImage(
            try #require(makeTestImage(width: 10, height: 8, color: .orange)),
            request: CaptureRequest(mode: .area, trigger: .shortcut, intent: .automatic),
            completion: { delivered = $0 }
        )
        await waitUntil { delivered != nil && presentedURL != nil }
        defer {
            if let presentedURL { try? FileManager.default.removeItem(at: presentedURL) }
        }

        #expect(delivered == false)
        #expect(presentedURL != nil)
        #expect(model.errorMessage == AppText.value("qaClipboardFailed", language: model.language))
    }

    @Test @MainActor func shortcutToggleKeepsControllerAndMediaEditorLoadsOnDemand() {
        let model = ScreenCaptureModel()
        defer { model.shutdown() }
        let controller = SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onError: { _ in },
            screenCaptureAccessProvider: { true }
        )
        model.testInstallSmartCaptureController(controller)

        model.setSmartCaptureEnabled(false)
        #expect(model.testSmartCaptureController === controller)

        model.setScreenshotEnabled(false)
        #expect(model.testSmartCaptureController == nil)

        let onDemand = ScreenCaptureModel()
        defer { onDemand.shutdown() }
        onDemand.testUpdateSettings {
            $0.screenshotEnabled = true
            $0.smartCaptureEnabled = false
        }
        let mediaURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ScreenCaptureEditor-\(UUID().uuidString).mov")
        var openedURL: URL?
        onDemand.testOpenMediaEditor = { openedURL = $0 }
        onDemand.editHistoryItem(SmartCaptureHistoryItem(
            url: mediaURL,
            width: 640,
            height: 360,
            byteCount: 1,
            kind: .video
        ))
        #expect(openedURL == mediaURL)
    }

    @Test @MainActor func repeatCaptureReportsPermissionBeforeMissingArea() {
        let model = ScreenCaptureModel()
        let defaults = UserDefaults.standard
        let key = "MacPilot.smartCapture.lastArea"
        let previous = defaults.object(forKey: key)
        defer {
            if let previous {
                defaults.set(previous, forKey: key)
            } else {
                defaults.removeObject(forKey: key)
            }
        }
        defaults.removeObject(forKey: key)

        model.testScreenPermission = { false }
        model.repeatSmartCapture()
        #expect(model.isPermissionError)
        #expect(model.errorMessage == ScreenCaptureError.permissionRequired.errorDescription)

        model.testScreenPermission = { true }
        model.repeatSmartCapture()
        #expect(!model.isPermissionError)
        #expect(model.errorMessage == AppText.value("scNoLastArea", language: model.language))
    }

    @Test @MainActor func ocrTextDeliveryRejectsStalePasteboardGeneration() {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        #expect(ScreenCaptureModel.deliverOCRText(
            "older OCR",
            expectedChangeCount: pasteboard.changeCount,
            to: pasteboard
        ))
        let generation = pasteboard.changeCount
        #expect(ScreenCaptureModel.deliverOCRText(
            "newer selection",
            expectedChangeCount: generation,
            to: pasteboard
        ))
        #expect(!ScreenCaptureModel.deliverOCRText(
            "stale OCR",
            expectedChangeCount: generation,
            to: pasteboard
        ))
        #expect(pasteboard.string(forType: .string) == "newer selection")
    }

    @Test @MainActor func standaloneAnnotationDoneSavesNewVisibleCopyAndKeepsSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureStandaloneAnnotation-\(UUID().uuidString)",
            isDirectory: true
        )
        let defaults = UserDefaults.standard
        let historyKey = "MacPilot.smartCapture.history.v1"
        let previousHistory = defaults.object(forKey: historyKey)
        defer {
            try? FileManager.default.removeItem(at: root)
            if let previousHistory {
                defaults.set(previousHistory, forKey: historyKey)
            } else {
                defaults.removeObject(forKey: historyKey)
            }
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.png")
        let sourceBytes = Data([1, 2, 3])
        try sourceBytes.write(to: source)

        let model = ScreenCaptureModel()
        model.testUpdateSettings { settings in
            settings.outputFolder = root.path
            settings.imageFormat = .png
            settings.saveAfterCapture = false
        }
        let image = try #require(makeTestImage(width: 12, height: 9, color: .blue))
        var delivered: Bool?
        model.completeIndependentAnnotation(image, mode: .area) { delivered = $0 }
        await waitUntil { delivered != nil }

        #expect(delivered == true)
        #expect(try Data(contentsOf: source) == sourceBytes)
        let saved = try #require(model.captureHistory.first)
        #expect(saved.url.standardizedFileURL != source.standardizedFileURL)
        #expect(FileManager.default.fileExists(atPath: saved.url.path))
        try? FileManager.default.removeItem(at: saved.url)
    }

    @Test @MainActor func pinFailureIsReportedInsteadOfSilentSuccess() async throws {
        let model = ScreenCaptureModel()
        model.testUpdateSettings { settings in
            settings.saveAfterCapture = false
            settings.copyAfterCapture = false
            settings.showQuickAccess = false
            settings.pinAfterCapture = true
        }
        var pinnedURL: URL?
        defer {
            if let pinnedURL { try? FileManager.default.removeItem(at: pinnedURL) }
        }
        model.testPinScreenshot = { url in
            pinnedURL = url
            return false
        }
        var delivered: Bool?
        let image = try #require(makeTestImage(width: 10, height: 8, color: .purple))
        model.handleCapturedImage(
            image,
            request: CaptureRequest(mode: .area, trigger: .shortcut, intent: .automatic),
            completion: { delivered = $0 }
        )
        await waitUntil { delivered != nil }

        #expect(delivered == false)
        #expect(pinnedURL != nil)
        if let card = QuickAccessManager.shared.items.first(where: { $0.url == pinnedURL }) {
            QuickAccessManager.shared.removeItem(id: card.id)
        }
        #expect(model.errorMessage == AppText.value("scPinFailed", language: model.language))
    }

    @Test @MainActor func selectingFolderStartsScheduledLoopAndRescheduleDoesNotCaptureImmediately() async throws {
        let firstFolder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureSchedule-\(UUID().uuidString)",
            isDirectory: true
        )
        let secondFolder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureSchedule2-\(UUID().uuidString)",
            isDirectory: true
        )
        defer {
            try? FileManager.default.removeItem(at: firstFolder)
            try? FileManager.default.removeItem(at: secondFolder)
        }
        try FileManager.default.createDirectory(at: firstFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondFolder, withIntermediateDirectories: true)
        let fixedNow = try #require(
            Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())
        )
        let model = ScreenCaptureModel()
        defer { model.shutdown() }
        model.testUpdateSettings {
            $0.smartCaptureEnabled = false
            $0.busyStartHour = 9
            $0.busyEndHour = 18
            $0.busyIntervalMinutes = 10
            $0.idleIntervalMinutes = 30
        }
        model.testDefaultOutputFolderURL = { firstFolder }
        model.testScreenPermission = { true }
        model.testNow = { fixedNow }
        var captures = 0
        model.testScheduledCapture = { captures += 1 }

        model.activateFromConfiguration()
        model.setEnabled(true)
        #expect(!model.isLoopRunning)
        #expect(captures == 0)

        model.setOutputFolder(firstFolder)
        await waitUntil { model.isLoopRunning && captures == 1 && model.nextCaptureDate != nil }
        #expect(captures == 1)

        model.setBusyIntervalMinutes(15)
        await waitUntil {
            model.nextCaptureDate == fixedNow.addingTimeInterval(15 * 60)
        }
        #expect(captures == 1)

        model.setOutputFolder(secondFolder)
        await Task.yield()
        #expect(captures == 1)
        #expect(model.isLoopRunning)
    }

    @Test @MainActor func unavailableChosenFolderNeverSilentlyChangesDestination() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let selected = root.appendingPathComponent("Disconnected", isDirectory: true)
        let model = ScreenCaptureModel()
        model.testDefaultOutputFolderURL = { root.appendingPathComponent("Default") }
        model.testUpdateSettings { $0.outputFolder = selected.path }
        #expect(model.smartCaptureOutputFolder() == selected.path)
        let card = QuickAccessSaveConfiguration(
            outputDirectory: selected, format: .png, quality: 1, requiresExistingDirectory: true
        )
        #expect(throws: ScreenCaptureError.self) { try card.validateDestination() }
        #expect(!FileManager.default.fileExists(atPath: root.path))
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        try card.validateDestination()
    }

    @Test @MainActor func diskUsageUsesDefaultFolderAndSeparatesGeneratedCount() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(
            "ScreenCaptureDefaultUsage-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: folder) }
        let day = folder.appendingPathComponent("2026-01-01", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 20).write(
            to: day.appendingPathComponent("MacPilot_2026-01-01_12-00-00.png")
        )
        try Data(repeating: 2, count: 11).write(
            to: day.appendingPathComponent("unrelated.png")
        )
        let model = ScreenCaptureModel()
        model.testUpdateSettings { $0.outputFolder = "" }
        model.testDefaultOutputFolderURL = { folder }

        await model.refreshDiskUsage()
        #expect(model.screenshotCount == 1)
        #expect(model.totalDiskUsage == 31)
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 2.0,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func consumeSignal(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }


    @Test @MainActor func smartSelectionPresentsSnapzyOverlayBeforeInitialAXQueryCompletes() async throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }
        // 这条走的是**真实**弹窗探针：桌面上有别的进程的弹出层（含 loginwindow
        // 在 1999–2001 层的面板）时，快路径本就应该把覆盖层压到冻结帧之后——
        // 那不是失败，是这个前提不成立。同族性质由下面注入探针的那条钉住。
        guard !ScreenshotPopupWindowProbe.hasOpenPopup() else { return }

        let resolverStarted = DispatchSemaphore(value: 0)
        let controller = SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onError: { _ in },
            screenCaptureAccessProvider: { true },
            initialTargetResolver: { _, _ in
                resolverStarted.signal()
                return nil
            }
        )
        defer {
            controller.cancelSelection()
            controller.stop()
        }

        controller.startSelection(mode: .smartElement)
        #expect(!consumeSignal(resolverStarted))
        #expect(controller.testOverlayCount == 0)
        #expect(SnapzyAreaSelectionController.shared.isPresenting)

        var resolutionStarted = false
        let deadline = Date().addingTimeInterval(2)
        while !resolutionStarted && Date() < deadline {
            resolutionStarted = consumeSignal(resolverStarted)
            if !resolutionStarted {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        #expect(resolutionStarted)
    }

    /// 与上面同族，但把弹窗探针注入成「没有别的弹出层」，因此与环境无关、必定评估：
    /// 冻结帧准备挂住 30 秒时覆盖层仍必须已经在屏。`bdb038d` 钉住的就是这一点——
    /// 选区绝不能退化成等冻结帧/AX 查询回来再显示。
    @Test @MainActor func smartElementFastPathPresentsOverlayWhileFrozenFramePreparationHangs() async throws {
        _ = NSApplication.shared
        guard !NSScreen.screens.isEmpty else { return }

        let controller = SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onError: { _ in },
            screenCaptureAccessProvider: { true },
            initialTargetResolver: { _, _ in nil }
        )
        defer {
            controller.cancelSelection()
            controller.stop()
        }

        let startedAt = Date()
        let sessionID = controller.startSnapzySelection(
            mode: .smartElement,
            popupIsOnScreen: { false },
            preparation: {
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            }
        )
        let elapsed = Date().timeIntervalSince(startedAt)

        #expect(sessionID != nil)
        #expect(elapsed < 0.1)
        #expect(SnapzyAreaSelectionController.shared.isPresenting)
    }

    @Test func smartCapturePrefersTheSmallestMeaningfulElement() {
        let window = CGRect(x: 100, y: 100, width: 900, height: 700)
        let chain = [
            SmartCaptureElement(role: "AXButton", frame: CGRect(x: 180, y: 160, width: 120, height: 36)),
            SmartCaptureElement(role: "AXGroup", frame: CGRect(x: 150, y: 140, width: 500, height: 300))
        ]

        #expect(SmartCaptureTargetResolver.resolve(elementChain: chain, windowFrame: window) == chain[0].frame)
    }

    @Test func smartCaptureSkipsTinyAndWindowSizedElements() {
        let window = CGRect(x: 100, y: 100, width: 900, height: 700)
        let expected = CGRect(x: 160, y: 140, width: 420, height: 260)
        let chain = [
            SmartCaptureElement(role: "AXImage", frame: CGRect(x: 170, y: 150, width: 7, height: 7)),
            SmartCaptureElement(role: "AXGroup", frame: expected),
            SmartCaptureElement(role: "AXScrollArea", frame: CGRect(x: 105, y: 105, width: 890, height: 690))
        ]

        #expect(SmartCaptureTargetResolver.resolve(elementChain: chain, windowFrame: window) == expected)
    }

    @Test func smartCaptureFallsBackToTheWindow() {
        let window = CGRect(x: -700, y: 80, width: 640, height: 520)
        let chain = [SmartCaptureElement(role: "AXApplication", frame: window)]

        #expect(SmartCaptureTargetResolver.resolve(elementChain: chain, windowFrame: window) == window)
    }

    @Test func smartCaptureShortcutMatchesPlainF1Only() {
        #expect(SmartCaptureShortcut.matches(keyCode: 122, flags: CGEventFlags(), isRepeat: false))
        #expect(!SmartCaptureShortcut.matches(keyCode: 120, flags: CGEventFlags(), isRepeat: false))
        #expect(!SmartCaptureShortcut.matches(keyCode: 122, flags: [.maskCommand], isRepeat: false))
        #expect(!SmartCaptureShortcut.matches(keyCode: 122, flags: CGEventFlags(), isRepeat: true))
    }

    @Test func smartCaptureShortcutMatchesCustomKeyAndModifiers() {
        let binding = SmartCaptureShortcutBinding(keyCode: 0, modifiers: [.command, .option])
        #expect(binding.displayName == "⌥⌘A")
        #expect(binding.matches(keyCode: 0, flags: [.maskCommand, .maskAlternate], isRepeat: false))
        #expect(!binding.matches(keyCode: 0, flags: [.maskCommand], isRepeat: false))
        #expect(!binding.matches(keyCode: 1, flags: [.maskCommand, .maskAlternate], isRepeat: false))
    }

    @Test @MainActor func startupShortcutRegistrationRetriesTransientFailure() async throws {
        var attempts = 0
        let controller = SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onError: { _ in },
            shortcutRegistrationAttempt: {
                attempts += 1
                return attempts == 1 ? .registrationFailed : nil
            }
        )
        defer { controller.stop() }

        controller.start()
        await waitUntil(timeout: 6.0) {
            attempts >= 2 && controller.testShortcutRegistrationAttemptCount == 2
        }

        #expect(attempts >= 2)
        #expect(controller.testShortcutRegistrationAttemptCount == 2)
    }

    @Test func shortcutEventRoutingFindsTheConfiguredAreaBinding() {
        let bindings = [
            SmartCaptureShortcutEventBinding(
                id: 3,
                binding: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .shift])
            ),
            SmartCaptureShortcutEventBinding(
                id: 10,
                binding: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.control, .command, .shift])
            ),
            SmartCaptureShortcutEventBinding(
                id: 11,
                binding: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_A), modifiers: [.control, .command])
            )
        ]

        #expect(SmartCaptureShortcutRouting.matchingID(
            keyCode: UInt16(kVK_ANSI_4),
            flags: [.maskCommand, .maskShift],
            isRepeat: false,
            bindings: bindings
        ) == 3)
        #expect(SmartCaptureShortcutRouting.matchingID(
            keyCode: UInt16(kVK_ANSI_4),
            flags: [.maskControl, .maskCommand, .maskShift],
            isRepeat: false,
            bindings: bindings
        ) == 10)
        #expect(SmartCaptureShortcutRouting.matchingID(
            keyCode: UInt16(kVK_ANSI_A),
            flags: [.maskControl, .maskCommand],
            isRepeat: false,
            bindings: bindings
        ) == 11)
    }

    @Test func shortcutEventRoutingIgnoresRepeatsAndUnconfiguredCombinations() {
        let binding = SmartCaptureShortcutEventBinding(
            id: 3,
            binding: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .shift])
        )

        #expect(SmartCaptureShortcutRouting.matchingID(
            keyCode: UInt16(kVK_ANSI_4),
            flags: [.maskCommand, .maskShift],
            isRepeat: true,
            bindings: [binding]
        ) == nil)
        #expect(SmartCaptureShortcutRouting.matchingID(
            keyCode: UInt16(kVK_ANSI_5),
            flags: [.maskCommand, .maskShift],
            isRepeat: false,
            bindings: [binding]
        ) == nil)
    }

    @Test func systemScreenshotShortcutDetectorFindsEnabledAreaConflict() {
        let hotkeys: [String: Any] = [
            "28": [
                "enabled": true,
                "value": ["parameters": [NSNumber(value: 65535), NSNumber(value: kVK_ANSI_4), NSNumber(value: 1179648)]]
            ],
            "30": [
                "enabled": false,
                "value": ["parameters": [NSNumber(value: 65535), NSNumber(value: kVK_ANSI_3), NSNumber(value: 1179648)]]
            ]
        ]
        let binding = SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .shift])
        #expect(SmartCaptureSystemShortcutDetector.conflicts(for: binding, hotkeys: hotkeys) == [.area])
    }

    @Test func systemScreenshotShortcutConflictIsARejectedShortcutError() {
        let hotkeys: [String: Any] = [
            "28": [
                "enabled": true,
                "value": ["parameters": [NSNumber(value: 65535), NSNumber(value: kVK_ANSI_4), NSNumber(value: 1179648)]]
            ]
        ]
        let binding = SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .shift])
        #expect(SmartCaptureSystemShortcutDetector.conflicts(for: binding, hotkeys: hotkeys) == [.area])
        #expect(SmartCaptureShortcutError.systemShortcutConflict.messageKey == "scShortcutSystemConflict")
    }

    @Test func smartCaptureShortcutBindingRoundTripsThroughCodable() throws {
        let binding = SmartCaptureShortcutBinding(keyCode: 18, modifiers: [.control, .shift])
        let data = try JSONEncoder().encode(binding)
        #expect(try JSONDecoder().decode(SmartCaptureShortcutBinding.self, from: data) == binding)
    }

    @Test func smartCaptureShortcutRejectsUnmodifiedRegularKeysButAllowsFunctionKeys() {
        #expect(SmartCaptureShortcutBinding(keyCode: UInt16(kVK_F1), modifiers: []).isValid)
        #expect(!SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_A), modifiers: []).isValid)
        #expect(SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_A), modifiers: [.command]).isValid)
        #expect(!SmartCaptureShortcutBinding(keyCode: UInt16(kVK_Escape), modifiers: []).isValid)
        #expect(!SmartCaptureShortcutBinding(keyCode: UInt16(kVK_Escape), modifiers: [.command, .shift]).isValid)
    }

    @Test func snapzyStyleScreenshotShortcutDefaultsAreConfigurableAndPersisted() throws {
        #expect(ScreenCaptureShortcutKind.area.defaultBinding.displayName == "⌥⌘4")
        #expect(ScreenCaptureShortcutKind.repeatArea.defaultBinding.displayName == "⌥⇧⌘4")
        #expect(ScreenCaptureShortcutKind.applicationWindow.defaultBinding.displayName == "⌃⌘A")
        #expect(ScreenCaptureShortcutKind.fullscreen.defaultBinding.displayName == "⌥⌘3")
        #expect(ScreenCaptureShortcutKind.activeWindow.defaultBinding.displayName == "⇧⌘9")
        #expect(ScreenCaptureShortcutKind.areaAnnotate.defaultBinding.displayName == "⇧⌘7")
        #expect(ScreenCaptureShortcutKind.ocr.defaultBinding.displayName == "⇧⌘2")
        #expect(ScreenCaptureShortcutKind.scrolling.defaultBinding.displayName == "⇧⌘6")
        #expect(ScreenCaptureShortcutKind.objectCutout.defaultBinding.displayName == "⇧⌘1")
        #expect(ScreenCaptureShortcutKind.pin.defaultBinding.displayName == "F3")
        #expect(ScreenCaptureShortcutKind.postSelectionPin.defaultBinding.displayName == "⌘T")

        let settings = ScreenCaptureSettings(
            areaCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_6), modifiers: [.command, .option]),
            repeatAreaCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_R), modifiers: [.control, .command]),
            applicationWindowCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_W), modifiers: [.option, .command]),
            fullscreenCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_F8), modifiers: [.control]),
            activeWindowCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_X), modifiers: [.option, .command]),
            areaAnnotateShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_A), modifiers: [.control, .shift]),
            ocrShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_O), modifiers: [.command, .shift]),
            scrollingCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_6), modifiers: [.control, .shift]),
            objectCutoutShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_1), modifiers: [.option, .shift]),
            pinCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_F9), modifiers: []),
            postSelectionPinShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_T), modifiers: [.control, .option])
        )
        let decoded = try JSONDecoder().decode(ScreenCaptureSettings.self, from: JSONEncoder().encode(settings))
        #expect(decoded.areaCaptureShortcut == settings.areaCaptureShortcut)
        #expect(decoded.repeatAreaCaptureShortcut == settings.repeatAreaCaptureShortcut)
        #expect(decoded.applicationWindowCaptureShortcut == settings.applicationWindowCaptureShortcut)
        #expect(decoded.fullscreenCaptureShortcut == settings.fullscreenCaptureShortcut)
        #expect(decoded.activeWindowCaptureShortcut == settings.activeWindowCaptureShortcut)
        #expect(decoded.areaAnnotateShortcut == settings.areaAnnotateShortcut)
        #expect(decoded.ocrShortcut == settings.ocrShortcut)
        #expect(decoded.scrollingCaptureShortcut == settings.scrollingCaptureShortcut)
        #expect(decoded.objectCutoutShortcut == settings.objectCutoutShortcut)
        #expect(decoded.pinCaptureShortcut == settings.pinCaptureShortcut)
        #expect(decoded.postSelectionPinShortcut == settings.postSelectionPinShortcut)
    }

    @Test func postCapturePreferencesDefaultToCopyAndQuickAccess() throws {
        let defaults = ScreenCaptureSettings()
        #expect(defaults.saveAfterCapture)
        #expect(defaults.copyAfterCapture)
        #expect(defaults.showQuickAccess)
        #expect(!defaults.pinAfterCapture)

        let customized = ScreenCaptureSettings(
            saveAfterCapture: false,
            copyAfterCapture: false,
            showQuickAccess: false,
            pinAfterCapture: true
        )
        let decoded = try JSONDecoder().decode(
            ScreenCaptureSettings.self,
            from: JSONEncoder().encode(customized)
        )
        #expect(decoded.saveAfterCapture == false)
        #expect(decoded.copyAfterCapture == false)
        #expect(decoded.showQuickAccess == false)
        #expect(decoded.pinAfterCapture)
    }

    @Test func autoSavePreferenceKeepsDefaultOnForExistingConfigurations() throws {
        // 旧配置里没有 saveAfterCapture 时保持默认开启，升级后截图仍然自动落盘。
        let legacy = try JSONDecoder().decode(ScreenCaptureSettings.self, from: Data("{}".utf8))
        #expect(legacy.saveAfterCapture)
    }

    @Test func pinCornerStyleKeepsRoundedCornersForOlderConfigurations() throws {
        // 升级前存下来的配置没有这个键，贴图必须还是圆角，不能莫名变成直角。
        let legacy = try JSONDecoder().decode(ScreenCaptureSettings.self, from: Data("{}".utf8))
        #expect(legacy.pinCornerStyle == .rounded)
        #expect(ScreenCaptureSettings().pinCornerStyle == .rounded)

        // 直角就是真的直角：圆角值仍然是系统窗口半径，两份半径各自有主。
        #expect(ScreenCapturePinCornerStyle.rounded.cornerRadius == NSWindow.defaultCornerRadius)
        #expect(ScreenCapturePinCornerStyle.square.cornerRadius == 0)

        let roundTrip = try JSONDecoder().decode(
            ScreenCaptureSettings.self,
            from: JSONEncoder().encode(ScreenCaptureSettings(pinCornerStyle: .square))
        )
        #expect(roundTrip.pinCornerStyle == .square)
    }

    @Test func quickAccessStackKeepsTheFiveNewestItemsInOrder() {
        var stack = SmartQuickAccessStackState()
        let ids = (0..<6).map { _ in UUID() }

        for id in ids.prefix(5) {
            #expect(stack.insert(id) == nil)
        }
        #expect(stack.ids == Array(ids.prefix(5).reversed()))

        #expect(stack.insert(ids[5]) == ids[0])
        #expect(stack.ids == Array(ids.dropFirst().reversed()))

        stack.remove(ids[3])
        #expect(!stack.ids.contains(ids[3]))
        #expect(stack.ids.count == 4)

        #expect(stack.insert(ids[4]) == nil)
        #expect(stack.ids.first == ids[4])
        #expect(stack.ids.count == 4)
    }

    @Test @MainActor func screenCaptureModelAppliesAndPersistsEveryShortcutKind() {
        let model = ScreenCaptureModel()
        model.setSmartCaptureEnabled(false)
        var didPersist = false
        model.persist = { didPersist = true }

        let bindings: [(ScreenCaptureShortcutKind, SmartCaptureShortcutBinding)] = [
            (.smartElement, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_F8), modifiers: [])),
            (.area, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_A), modifiers: [.control, .option])),
            (.repeatArea, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_R), modifiers: [.control, .command])),
            (.applicationWindow, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_W), modifiers: [.command, .option])),
            (.fullscreen, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_B), modifiers: [.command, .shift])),
            (.activeWindow, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_C), modifiers: [.command, .option])),
            (.areaAnnotate, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_D), modifiers: [.control, .shift])),
            (.ocr, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_E), modifiers: [.command, .control])),
            (.scrolling, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_F), modifiers: [.command, .control])),
            (.objectCutout, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_G), modifiers: [.command, .control])),
            (.pin, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_F9), modifiers: [])),
            (.postSelectionPin, SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_T), modifiers: [.command]))
        ]

        for (kind, binding) in bindings {
            #expect(model.setShortcut(kind, binding: binding))
            #expect(model.shortcutBinding(for: kind) == binding)
        }
        #expect(didPersist)
    }

    @Test @MainActor func screenCaptureModelRejectsDuplicateAndInvalidShortcuts() {
        let model = ScreenCaptureModel()
        model.setSmartCaptureEnabled(false)
        let originalArea = model.shortcutBinding(for: .area)

        #expect(!model.setShortcut(.area, binding: model.shortcutBinding(for: .smartElement)))
        #expect(model.shortcutBinding(for: .area) == originalArea)
        #expect(!model.setShortcut(.smartElement, binding: model.shortcutBinding(for: .pin)))
        #expect(!model.setShortcut(.postSelectionPin, binding: model.shortcutBinding(for: .pin)))
        #expect(!model.setShortcut(
            .fullscreen,
            binding: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_A), modifiers: [])
        ))
        #expect(model.shortcutBinding(for: .fullscreen) == ScreenCaptureShortcutKind.fullscreen.defaultBinding)
    }

    @Test func legacyScreenCaptureSettingsUseSnapzyStyleShortcutDefaults() throws {
        let decoded = try JSONDecoder().decode(ScreenCaptureSettings.self, from: Data("{}".utf8))
        #expect(decoded.areaCaptureShortcut == ScreenCaptureShortcutKind.area.defaultBinding)
        #expect(decoded.repeatAreaCaptureShortcut == ScreenCaptureShortcutKind.repeatArea.defaultBinding)
        #expect(decoded.applicationWindowCaptureShortcut == ScreenCaptureShortcutKind.applicationWindow.defaultBinding)
        #expect(decoded.fullscreenCaptureShortcut == ScreenCaptureShortcutKind.fullscreen.defaultBinding)
        #expect(decoded.activeWindowCaptureShortcut == ScreenCaptureShortcutKind.activeWindow.defaultBinding)
        #expect(decoded.areaAnnotateShortcut == ScreenCaptureShortcutKind.areaAnnotate.defaultBinding)
        #expect(decoded.ocrShortcut == ScreenCaptureShortcutKind.ocr.defaultBinding)
        #expect(decoded.scrollingCaptureShortcut == ScreenCaptureShortcutKind.scrolling.defaultBinding)
        #expect(decoded.objectCutoutShortcut == ScreenCaptureShortcutKind.objectCutout.defaultBinding)
    }

    @Test func legacyMacOSScreenshotDefaultsMigrateToWorkingMacPilotShortcuts() throws {
        let legacyJSON = """
        {
          "areaCaptureShortcut": { "keyCode": 21, "modifiers": 9 },
          "repeatAreaCaptureShortcut": { "keyCode": 21, "modifiers": 11 },
          "fullscreenCaptureShortcut": { "keyCode": 20, "modifiers": 9 }
        }
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(ScreenCaptureSettings.self, from: legacyJSON)

        #expect(legacy.areaCaptureShortcut == ScreenCaptureShortcutKind.area.defaultBinding)
        #expect(legacy.repeatAreaCaptureShortcut == ScreenCaptureShortcutKind.repeatArea.defaultBinding)
        #expect(legacy.fullscreenCaptureShortcut == ScreenCaptureShortcutKind.fullscreen.defaultBinding)

        let intermediateJSON = """
        {
          "areaCaptureShortcut": { "keyCode": 21, "modifiers": 14 },
          "repeatAreaCaptureShortcut": { "keyCode": 21, "modifiers": 15 },
          "fullscreenCaptureShortcut": { "keyCode": 20, "modifiers": 14 }
        }
        """.data(using: .utf8)!
        let intermediate = try JSONDecoder().decode(ScreenCaptureSettings.self, from: intermediateJSON)
        #expect(intermediate.areaCaptureShortcut == ScreenCaptureShortcutKind.area.defaultBinding)
        #expect(intermediate.repeatAreaCaptureShortcut == ScreenCaptureShortcutKind.repeatArea.defaultBinding)
        #expect(intermediate.fullscreenCaptureShortcut == ScreenCaptureShortcutKind.fullscreen.defaultBinding)
    }

    @Test func settingsReplaceAnUnsafePersistedShortcutWithF1() {
        let settings = ScreenCaptureSettings(
            smartCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_A), modifiers: [])
        )
        #expect(settings.smartCaptureShortcut == .default)
    }

    @Test func storedSmartCaptureRectRoundTripsAndRejectsInvalidSizes() throws {
        let stored = SmartCaptureStoredRect(CGRect(x: -20, y: 42, width: 320, height: 180))
        let data = try JSONEncoder().encode(stored)
        let decoded = try JSONDecoder().decode(SmartCaptureStoredRect.self, from: data)
        #expect(decoded == stored)
        #expect(decoded.isValid)
        #expect(!SmartCaptureStoredRect(CGRect(x: 0, y: 0, width: 3, height: 20)).isValid)
    }

    @Test @MainActor func smartCaptureClipboardCopiesAnImageAsPNG() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: 4,
            height: 4,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let pasteboard = NSPasteboard(name: .init("MacPilotTests-\(UUID().uuidString)"))
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacPilotTests-\(UUID().uuidString)", isDirectory: true)
        let cacheURL = cacheDirectory.appendingPathComponent("LastScreenCapture.png")
        defer { try? FileManager.default.removeItem(at: cacheDirectory) }

        SmartCaptureClipboard.copy(
            image: try #require(context.makeImage()),
            to: pasteboard,
            cacheURL: cacheURL
        )
        #expect(pasteboard.data(forType: .png) != nil)
        #expect(pasteboard.pasteboardItems?.contains { $0.types.contains(.fromMacPilot) } == true)
    }

    @Test func displaySnapshotCropUsesRetinaScaleAndFlippedCoordinates() throws {
        let image = try #require(makeTestImage(width: 200, height: 100, color: .systemBlue))
        let screenFrame = CGRect(x: 0, y: 0, width: 100, height: 50)
        let selection = CGRect(x: 10, y: 5, width: 20, height: 10)

        #expect(SmartDisplaySnapshotCrop.pixelCropRect(
            image: image,
            screenFrame: screenFrame,
            selection: selection
        ) == CGRect(x: 20, y: 70, width: 40, height: 20))

        let cropped = try #require(SmartDisplaySnapshotCrop.crop(
            image: image,
            screenFrame: screenFrame,
            selection: selection
        ))
        #expect(cropped.width == 40)
        #expect(cropped.height == 20)
    }

    @Test func displaySnapshotCropClampsSelectionToDisplayBounds() throws {
        let image = try #require(makeTestImage(width: 100, height: 50, color: .systemRed))
        let cropped = try #require(SmartDisplaySnapshotCrop.crop(
            image: image,
            screenFrame: CGRect(x: 100, y: 200, width: 100, height: 50),
            selection: CGRect(x: 180, y: 230, width: 60, height: 40)
        ))

        #expect(cropped.width == 20)
        #expect(cropped.height == 20)
    }

    @Test func displaySnapshotCropComposesAcrossDisplays() throws {
        let left = try #require(makeTestImage(width: 100, height: 100, color: .systemRed))
        let right = try #require(makeTestImage(width: 100, height: 100, color: .systemBlue))
        let snapshots = [
            SmartDisplaySnapshot(image: left, screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100)),
            SmartDisplaySnapshot(image: right, screenFrame: CGRect(x: 100, y: 0, width: 100, height: 100))
        ]

        let composite = try #require(SmartDisplaySnapshotCrop.composite(
            snapshots: snapshots,
            selection: CGRect(x: 50, y: 20, width: 100, height: 40)
        ))
        #expect(composite.width == 100)
        #expect(composite.height == 40)
        let bitmap = NSBitmapImageRep(cgImage: composite)
        let leftPixel = try #require(bitmap.colorAt(x: 0, y: 20)?.usingColorSpace(.deviceRGB))
        let rightPixel = try #require(bitmap.colorAt(x: 99, y: 20)?.usingColorSpace(.deviceRGB))
        #expect(leftPixel.redComponent > 0.8)
        #expect(rightPixel.blueComponent > 0.8)
    }

    @Test func scrollingStitcherFindsStableVerticalOverlap() throws {
        let first = try #require(makeTestImage(width: 40, height: 80, color: .systemBlue))
        let second = try #require(makeTestImage(width: 40, height: 80, color: .systemBlue))
        #expect(ScreenCaptureVerticalStitcher.bestOverlap(previous: first, current: second, minimumOverlap: 8, tolerance: 1) == 80)
    }

    @Test func scrollingStitcherRejectsDifferentWidths() throws {
        let first = try #require(makeTestImage(width: 20, height: 20, color: .systemBlue))
        let second = try #require(makeTestImage(width: 21, height: 20, color: .systemBlue))
        #expect(ScreenCaptureVerticalStitcher.stitch([first, second]) == nil)
    }

    @Test func scrollingStitcherReturnsSingleFrameUnchanged() throws {
        let image = try #require(makeTestImage(width: 20, height: 20, color: .systemRed))
        #expect(ScreenCaptureVerticalStitcher.stitch([image]) === image)
    }

    @Test func historyStoreTrimsAndRemovesMissingFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacPilotHistory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("capture.png")
        try Data([1, 2, 3]).write(to: url)
        let suiteName = "MacPilotHistoryTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let item = SmartCaptureHistoryItem(url: url, width: 10, height: 20, byteCount: 3)
        SmartCaptureHistoryStore.save([item], defaults: defaults)
        #expect(SmartCaptureHistoryStore.load(defaults: defaults) == [item])
        try FileManager.default.removeItem(at: url)
        #expect(SmartCaptureHistoryStore.load(defaults: defaults).isEmpty)
    }

    @Test func legacyHistoryDefaultsMissingKindToScreenshot() throws {
        let data = Data(#"{"path":"/tmp/legacy-capture.png","width":10,"height":20,"byteCount":3}"#.utf8)
        let item = try JSONDecoder().decode(SmartCaptureHistoryItem.self, from: data)
        #expect(item.kind == .screenshot)
        #expect(item.duration == nil)
    }

    @Test func mediaHistoryRoundTripsKindAndDuration() throws {
        let item = SmartCaptureHistoryItem(
            url: URL(fileURLWithPath: "/tmp/recording.mp4"),
            date: Date(timeIntervalSince1970: 123),
            width: 1920,
            height: 1080,
            byteCount: 456,
            kind: .video,
            duration: 12.5
        )
        let data = try JSONEncoder().encode(item)
        let decoded = try JSONDecoder().decode(SmartCaptureHistoryItem.self, from: data)
        #expect(decoded == item)
        #expect(decoded.kind == .video)
        #expect(decoded.duration == 12.5)
    }

    @Test func mediaHistoryIsSortedAndCappedAtSixtyItems() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacPilotMediaHistory-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suiteName = "MacPilotMediaHistoryTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let items = try (0..<61).map { index -> SmartCaptureHistoryItem in
            let url = directory.appendingPathComponent("recording-\(index).mp4")
            try Data([UInt8(index & 0xff)]).write(to: url)
            return SmartCaptureHistoryItem(
                url: url,
                date: Date(timeIntervalSince1970: TimeInterval(index)),
                width: 640,
                height: 360,
                byteCount: 1,
                kind: .video,
                duration: TimeInterval(index)
            )
        }
        SmartCaptureHistoryStore.save(items, defaults: defaults)
        let loaded = SmartCaptureHistoryStore.load(defaults: defaults)
        #expect(loaded.count == 60)
        #expect(loaded.first?.duration == 60)
        #expect(loaded.last?.duration == 1)
        #expect(loaded.allSatisfy { $0.kind == .video })
    }

    private func makeTestImage(width: Int, height: Int, color: NSColor) -> CGImage? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    @Test @MainActor func quickCopyAutoSaveWritesFileAndRecordsStats() async throws {
        let model = ScreenCaptureModel()
        model.setSmartCaptureEnabled(false)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("macpilot-quickcopy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.setOutputFolder(folder)

        let image = try #require(makeTestImage(width: 12, height: 9, color: .systemBlue))
        model.saveSmartCaptureQuickCopy(image)

        // 落盘在后台任务执行，轮询等待历史记录出现
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline, model.captureHistory.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(model.screenshotCount == 1)
        #expect(model.captureHistory.count == 1)
        let item = try #require(model.captureHistory.first)
        #expect(item.width == 12)
        #expect(item.height == 9)
        #expect(item.byteCount > 0)
        #expect(FileManager.default.fileExists(atPath: item.path))
        // 保存到指定输出目录下按日期命名的子目录中
        #expect(item.url.deletingLastPathComponent().path.hasPrefix(folder.path))
    }

    @Test @MainActor func screenCaptureModelPersistsTheAutoSavePreference() {
        let model = ScreenCaptureModel()
        model.setSmartCaptureEnabled(false)
        var didPersist = false
        model.persist = { didPersist = true }

        model.setSaveAfterCapture(false)
        #expect(!model.settings.saveAfterCapture)
        #expect(didPersist)

        model.setSaveAfterCapture(true)
        #expect(model.settings.saveAfterCapture)
    }

    @Test @MainActor func disablingAutoSaveSkipsQuickCopyWriteAndStats() throws {
        let model = ScreenCaptureModel()
        model.setSmartCaptureEnabled(false)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("macpilot-nosave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.setOutputFolder(folder)
        model.setSaveAfterCapture(false)

        let image = try #require(makeTestImage(width: 8, height: 6, color: .systemGreen))
        model.saveSmartCaptureQuickCopy(image)

        // 关闭自动保存后不再产生文件，也不写入历史与磁盘统计。
        #expect(model.captureHistory.isEmpty)
        #expect(model.screenshotCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test @MainActor func disablingAutoSaveKeepsCapturesOutOfTheOutputFolder() async throws {
        let model = ScreenCaptureModel()
        model.setSmartCaptureEnabled(false)
        model.setShowQuickAccess(false)
        model.setCopyAfterCapture(false)
        model.setPinAfterCapture(false)
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("macpilot-nosave-capture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        model.setOutputFolder(folder)
        model.setSaveAfterCapture(false)

        let image = try #require(makeTestImage(width: 8, height: 6, color: .systemOrange))
        model.handleCapturedImage(image)

        // 关闭自动保存且没有剪贴板/快捷操作/贴图需求时，截图不应留下任何文件。
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.captureHistory.isEmpty)
        #expect(model.screenshotCount == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func selectionGeometryNormalizesBothDragDirections() {
        #expect(SmartCaptureSelectionGeometry.rect(from: CGPoint(x: 40, y: 80), to: CGPoint(x: 10, y: 20)) == CGRect(x: 10, y: 20, width: 30, height: 60))
        #expect(SmartCaptureSelectionGeometry.isMeaningful(CGRect(x: 0, y: 0, width: 4, height: 4)))
        #expect(!SmartCaptureSelectionGeometry.isMeaningful(CGRect(x: 0, y: 0, width: 3.9, height: 20)))
    }

    @Test func areaSelectionStateCommitsDraggedRectangle() {
        var state = SmartCaptureSelectionState()
        #expect(state.pointerDown(at: CGPoint(x: 240, y: 180), target: nil) == .selectionChanged(.zero))
        #expect(state.pointerDragged(to: CGPoint(x: 80, y: 40)) == .selectionChanged(CGRect(x: 80, y: 40, width: 160, height: 140)))
        #expect(state.pointerUp(at: CGPoint(x: 80, y: 40)) == .commit(CGRect(x: 80, y: 40, width: 160, height: 140)))
        #expect(!state.isDragging)
    }

    @Test func areaSelectionStateSupportsSpaceMoveAndArrowNudge() {
        var state = SmartCaptureSelectionState()
        _ = state.pointerDown(at: CGPoint(x: 100, y: 100), target: nil)
        _ = state.pointerDragged(to: CGPoint(x: 200, y: 180))
        #expect(state.keyDown(keyCode: UInt16(kVK_RightArrow)) == .selectionChanged(CGRect(x: 101, y: 100, width: 100, height: 80)))
        #expect(state.keyDown(keyCode: UInt16(kVK_DownArrow), modifiers: [.shift]) == .selectionChanged(CGRect(x: 101, y: 90, width: 100, height: 80)))
        #expect(state.pointerUp(at: CGPoint(x: 200, y: 180)) == .commit(CGRect(x: 101, y: 90, width: 100, height: 80)))

        var moved = SmartCaptureSelectionState()
        _ = moved.pointerDown(at: CGPoint(x: 100, y: 100), target: nil)
        _ = moved.pointerDragged(to: CGPoint(x: 200, y: 180))
        #expect(moved.keyDown(keyCode: UInt16(kVK_Space)) == .none)
        #expect(moved.pointerDragged(to: CGPoint(x: 220, y: 200)) == .selectionChanged(CGRect(x: 120, y: 120, width: 100, height: 80)))
        moved.keyUp(keyCode: UInt16(kVK_Space))
        #expect(moved.pointerUp(at: CGPoint(x: 220, y: 200)) == .commit(CGRect(x: 120, y: 120, width: 100, height: 80)))
    }

    @Test func areaSelectionStateTogglesApplicationModeAndCommitsWindowTarget() {
        var state = SmartCaptureSelectionState()
        #expect(state.keyDown(keyCode: UInt16(kVK_ANSI_A)) == .modeChanged(.applicationWindow))
        #expect(state.mode == .applicationWindow)
        #expect(state.pointerDown(at: CGPoint(x: 200, y: 200), target: CGRect(x: 40, y: 60, width: 500, height: 300)) == .selectionChanged(.zero))
        #expect(state.pointerUp(at: CGPoint(x: 200, y: 200)) == .commit(CGRect(x: 40, y: 60, width: 500, height: 300)))
    }

    @Test func areaSelectionStateEscapeCancelsAndReturnRequestsRepeat() {
        var state = SmartCaptureSelectionState()
        #expect(state.keyDown(keyCode: UInt16(kVK_Escape)) == .cancel)
        #expect(state.keyDown(keyCode: UInt16(kVK_Return)) == .repeatLastArea)
    }

    @Test func smartAnnotationRendererBurnsRedShapesIntoTheImage() throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(CGContext(
            data: nil,
            width: 200,
            height: 120,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        let source = try #require(context.makeImage())

        let rendered = try #require(SmartAnnotationRenderer.render(
            image: source,
            annotations: [.rectangle(CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5))]
        ))
        let bitmap = NSBitmapImageRep(cgImage: rendered)
        var redPixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.redComponent > 0.75,
                   color.redComponent > color.greenComponent * 1.7,
                   color.redComponent > color.blueComponent * 1.7 {
                    redPixels += 1
                }
            }
        }

        #expect(redPixels > 300)
    }

    @Test func smartAnnotationRendererSupportsSnapzyToolsAndCrop() throws {
        let source = try #require(makeTestImage(width: 200, height: 120, color: .white))
        let rendered = try #require(SmartAnnotationRenderer.render(
            image: source,
            annotations: [
                .ellipse(CGRect(x: 0.05, y: 0.05, width: 0.2, height: 0.2)),
                .line(CGPoint(x: 0.1, y: 0.3), CGPoint(x: 0.8, y: 0.3)),
                .filledRectangle(CGRect(x: 0.3, y: 0.05, width: 0.2, height: 0.2)),
                .blur(CGRect(x: 0.55, y: 0.05, width: 0.2, height: 0.2)),
                .spotlight(CGRect(x: 0.1, y: 0.45, width: 0.5, height: 0.35)),
                .counter(3, CGPoint(x: 0.75, y: 0.75)),
                .highlighter(CGPoint(x: 0.1, y: 0.9), CGPoint(x: 0.8, y: 0.9)),
                .pencil([
                    CGPoint(x: 0.1, y: 0.8),
                    CGPoint(x: 0.2, y: 0.75),
                    CGPoint(x: 0.3, y: 0.8)
                ]),
                .watermark(
                    "MacPilot",
                    CGRect(x: 0.35, y: 0.6, width: 0.5, height: 0.25)
                )
            ]
        ))
        #expect(rendered.width == source.width)
        #expect(rendered.height == source.height)

        let cropped = try #require(SmartAnnotationRenderer.render(
            image: source,
            annotations: [.crop(CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8))]
        ))
        #expect(cropped.width == 160)
        #expect(cropped.height == 96)
    }

    @Test func annotationFillHonorsOpacityForShapesAndStaysHollowWhenDisabled() throws {
        let source = try #require(makeTestImage(width: 40, height: 40, color: .black))
        let bounds = CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        let styles: [(SmartAnnotationStyle, CGFloat)] = [
            (SmartAnnotationStyle(opacity: 1, color: .white, fillEnabled: true), 255),
            (SmartAnnotationStyle(opacity: 0.5, color: .white, fillEnabled: true), 128),
            (SmartAnnotationStyle(opacity: 1, color: .white, fillEnabled: false), 0)
        ]
        for shape in [SmartAnnotation.filledRectangle(bounds), .rectangle(bounds), .ellipse(bounds)] {
            for (style, expected) in styles {
                let rendered = try #require(SmartAnnotationRenderer.render(
                    image: source, annotations: [shape], styles: [style]
                ))
                let bitmap = NSBitmapImageRep(cgImage: rendered)
                let center = try #require(bitmap.colorAt(x: 20, y: 20)?.usingColorSpace(.deviceRGB))
                #expect(abs(center.redComponent * 255 - expected) <= 3)
            }
        }
    }

    @Test func smartAnnotationTextIsBareGlyphsWithoutABackgroundPlate() throws {
        let source = try #require(makeTestImage(width: 240, height: 160, color: .black))
        let rendered = try #require(SmartAnnotationRenderer.render(
            image: source,
            annotations: [.text("Bare", CGPoint(x: 0.2, y: 0.6))],
            styles: [SmartAnnotationStyle(lineWidth: 3, opacity: 1, color: .red)]
        ))
        let bitmap = NSBitmapImageRep(cgImage: rendered)
        var whitePixels = 0
        var redPixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                if color.redComponent > 0.9,
                   color.greenComponent > 0.9,
                   color.blueComponent > 0.9 {
                    whitePixels += 1
                }
                if color.redComponent > 0.5,
                   color.redComponent > color.greenComponent * 1.7,
                   color.redComponent > color.blueComponent * 1.7 {
                    redPixels += 1
                }
            }
        }
        #expect(redPixels > 20, "the text glyphs must still be rendered")
        #expect(whitePixels < 20, "the text must not paint a white background plate")
    }

    @Test func watermarkRendersAFaintCenteredRegionMark() throws {
        let source = try #require(makeTestImage(width: 320, height: 200, color: .black))
        let region = CGRect(x: 0.25, y: 0.35, width: 0.5, height: 0.3)
        let rendered = try #require(SmartAnnotationRenderer.render(
            image: source,
            annotations: [.watermark("WATERMARK", region)],
            styles: [.default(for: .watermark)]
        ))
        let bitmap = NSBitmapImageRep(cgImage: rendered)
        var changedPixels = 0
        var opaqueWhitePixels = 0
        var minX = bitmap.pixelsWide
        var minY = bitmap.pixelsHigh
        var maxX = 0
        var maxY = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?
                    .usingColorSpace(.deviceRGB) else { continue }
                let luminance = max(color.redComponent, color.greenComponent, color.blueComponent)
                if luminance > 0.05 {
                    changedPixels += 1
                    minX = min(minX, x)
                    minY = min(minY, y)
                    maxX = max(maxX, x)
                    maxY = max(maxY, y)
                }
                if color.redComponent > 0.9,
                   color.greenComponent > 0.9,
                   color.blueComponent > 0.9 {
                    opaqueWhitePixels += 1
                }
            }
        }

        #expect(changedPixels > 20)
        #expect(opaqueWhitePixels == 0, "a watermark must stay semi-transparent")
        if changedPixels > 0 {
            #expect(abs(CGFloat(minX + maxX) / 2 - 160) < 24)
            #expect(abs(CGFloat(minY + maxY) / 2 - 100) < 24)
            #expect(maxX - minX <= Int(region.width * 320) + 2)
            #expect(maxY - minY <= Int(region.height * 200) + 2)
        }
    }

    @Test func highlighterFillsTheDraggedRectangleAndRemainsEditable() throws {
        let mark = SmartAnnotation.highlighter(CGPoint(x: 0.8, y: 0.7), CGPoint(x: 0.2, y: 0.3))
        #expect(mark.hitTest(CGPoint(x: 0.3, y: 0.6)))
        #expect(!mark.hitTest(CGPoint(x: 0.1, y: 0.1)))
        let resized = mark.resized(from: mark.normalizedBounds, to: CGRect(x: 0.1, y: 0.1, width: 0.4, height: 0.2))
        #expect(abs(resized.normalizedBounds.width - 0.4) < 0.0001)
        #expect(abs(resized.normalizedBounds.height - 0.2) < 0.0001)

        let source = try #require(makeTestImage(width: 100, height: 100, color: .white))
        let output = try #require(SmartAnnotationRenderer.render(
            image: source, annotations: [mark],
            styles: [SmartAnnotationStyle(opacity: 0.45, color: .red)]
        ))
        let bitmap = NSBitmapImageRep(cgImage: output)
        let inside = try #require(bitmap.colorAt(x: 30, y: 50)?.usingColorSpace(.deviceRGB))
        let outside = try #require(bitmap.colorAt(x: 10, y: 10)?.usingColorSpace(.deviceRGB))
        #expect(inside.redComponent > inside.greenComponent + 0.2)
        #expect(inside.greenComponent > 0.3)
        #expect(outside.greenComponent > 0.95)

        let darkSource = try #require(makeTestImage(width: 100, height: 100, color: .black))
        let darkOutput = try #require(SmartAnnotationRenderer.render(
            image: darkSource, annotations: [mark],
            styles: [SmartAnnotationStyle(opacity: 0.45, color: .red)]
        ))
        let darkPixel = try #require(NSBitmapImageRep(cgImage: darkOutput).colorAt(x: 30, y: 50)?.usingColorSpace(.deviceRGB))
        #expect(darkPixel.redComponent < 0.05)
    }

    @Test func smartAnnotationStylesClampToSafeBounds() {
        let minimum = SmartAnnotationStyle(lineWidth: -10, opacity: -1)
        #expect(minimum.lineWidth == 1)
        #expect(minimum.opacity == 0.05)

        let maximum = SmartAnnotationStyle(lineWidth: 100, opacity: 2)
        #expect(maximum.lineWidth == 48)
        #expect(maximum.opacity == 1)
    }

    @Test @MainActor func smartAnnotationModelStoresCurrentStyleWithUndoAndRedo() {
        let model = SmartAnnotationModel(initialTool: .arrow)
        model.adjustLineWidth(by: 7)
        model.adjustOpacity(by: -0.2)
        let annotation = SmartAnnotation.arrow(CGPoint(x: 0.1, y: 0.1), CGPoint(x: 0.8, y: 0.8))
        model.append(annotation)

        let style = model.styledAnnotations[0].style
        #expect(style.lineWidth == 10)
        #expect(style.opacity == 0.8)

        model.undo()
        #expect(model.annotations.isEmpty)
        model.redo()
        #expect(model.styledAnnotations[0].style == style)
    }

    @Test @MainActor func smartAnnotationModelAcceptsDirectStyleControlValues() {
        let model = SmartAnnotationModel(initialTool: .rectangle)

        model.setLineWidth(18)
        model.setOpacity(0.65)

        #expect(model.currentStyle.lineWidth == 18)
        #expect(model.currentStyle.opacity == 0.65)
    }

    @Test @MainActor func smartAnnotationModelSelectsExistingObjectsAndUpdatesTheirStyle() {
        let model = SmartAnnotationModel(initialTool: .rectangle)
        let rectangle = SmartAnnotation.rectangle(CGRect(x: 0.2, y: 0.2, width: 0.35, height: 0.25))
        model.append(rectangle)

        #expect(model.selectAnnotation(at: CGPoint(x: 0.3, y: 0.3)) == 0)
        model.setColor(.blue)
        model.setFillEnabled(true)
        model.setLineStyle(.dashed)

        #expect(model.selectedIndex == 0)
        #expect(model.currentStyle.color == .blue)
        #expect(model.styledAnnotations[0].style.fillEnabled)
        #expect(model.styledAnnotations[0].style.lineStyle == .dashed)
    }

    @Test @MainActor func smartAnnotationModelRecordsMoveAndResizeAsOneUndoableEdit() {
        let model = SmartAnnotationModel(initialTool: .rectangle)
        let original = SmartAnnotation.rectangle(CGRect(x: 0.2, y: 0.2, width: 0.3, height: 0.2))
        model.append(original)

        model.beginEditing(at: 0)
        let moved = original.translated(by: CGPoint(x: 0.1, y: 0.05))
        let resized = moved.resized(
            from: moved.normalizedBounds,
            to: CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.3)
        )
        model.updateAnnotation(at: 0, to: resized)
        model.endEditing()

        #expect(model.annotations[0] == resized)
        model.undo()
        #expect(model.annotations[0] == original)
        model.redo()
        #expect(model.annotations[0] == resized)
    }

    @Test func smartAnnotationGeometryHitTestsAndResizesLineObjects() {
        let arrow = SmartAnnotation.arrow(CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.8, y: 0.8))
        #expect(arrow.hitTest(CGPoint(x: 0.5, y: 0.5), tolerance: 0.02))
        #expect(!arrow.hitTest(CGPoint(x: 0.5, y: 0.7), tolerance: 0.02))

        let resized = arrow.resized(
            from: arrow.normalizedBounds,
            to: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.4)
        )
        guard case .arrow(let start, let end) = resized else {
            Issue.record("Expected the resized annotation to remain an arrow")
            return
        }
        #expect(abs(start.x - 0.1) < 0.001)
        #expect(abs(start.y - 0.2) < 0.001)
        #expect(abs(end.x - 0.9) < 0.001)
        #expect(abs(end.y - 0.6) < 0.001)
    }

    @Test func smartAnnotationEditorDisplaysStyleValuesInsteadOfSourceExpressions() {
        #expect(SmartAnnotationEditor.lineWidthDisplayText(for: 18) == "18")
        #expect(SmartAnnotationEditor.opacityDisplayText(for: 0.65) == "65%")
    }

    @Test func smartAnnotationRendererHonorsLineWidthAndOpacity() throws {
        let source = try #require(makeTestImage(width: 200, height: 120, color: .white))
        let annotation = SmartAnnotation.rectangle(CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5))
        let thin = try #require(SmartAnnotationRenderer.render(
            image: source,
            annotations: [annotation],
            styles: [SmartAnnotationStyle(lineWidth: 1, opacity: 0.25)]
        ))
        let thick = try #require(SmartAnnotationRenderer.render(
            image: source,
            annotations: [annotation],
            styles: [SmartAnnotationStyle(lineWidth: 12, opacity: 1)]
        ))

        func redPixelCount(_ image: CGImage) -> Int {
            let bitmap = NSBitmapImageRep(cgImage: image)
            return (0..<bitmap.pixelsHigh).reduce(into: 0) { count, y in
                for x in 0..<bitmap.pixelsWide {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if color.redComponent > color.greenComponent * 1.3,
                       color.redComponent > color.blueComponent * 1.3 {
                        count += 1
                    }
                }
            }
        }

        #expect(redPixelCount(thick) > redPixelCount(thin))
    }

    @Test func smartAnnotationPreviewLineWidthMatchesRenderedScale() {
        let style = SmartAnnotationStyle(lineWidth: 3)
        let imageWidth: CGFloat = 1_920
        let displayWidth: CGFloat = 900
        let renderedWidth = SmartAnnotationRenderer.renderedLineWidth(style, outputWidth: imageWidth)
        let previewWidth = SmartAnnotationRenderer.previewLineWidth(
            style,
            imageWidth: imageWidth,
            displayWidth: displayWidth
        )

        #expect(abs(previewWidth - renderedWidth * displayWidth / imageWidth) < 0.001)
    }

    @Test @MainActor func theAnnotationModelIsTheSingleUndoHistory() {
        // The former value-type seam was a second history implementation next
        // to the model. The model is the only source of truth now; this pins
        // the same append/undo/redo contract against it.
        let model = SmartAnnotationModel(initialTool: .rectangle)
        let rectangle = SmartAnnotation.rectangle(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        let arrow = SmartAnnotation.arrow(CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.8, y: 0.8))

        model.append(rectangle)
        model.append(arrow)
        #expect(model.annotations == [rectangle, arrow])
        model.undo()
        #expect(model.annotations == [rectangle])
        #expect(model.canRedo)
        model.redo()
        #expect(model.annotations == [rectangle, arrow])
    }

    @Test func screenCaptureResetUsesCurrentBundleIdentifier() {
        let command = ScreenCaptureResetCommand(bundleIdentifier: "com.misswell.macpilot")

        #expect(command.executableURL == URL(fileURLWithPath: "/usr/bin/tccutil"))
        #expect(command.arguments == ["reset", "ScreenCapture", "com.misswell.macpilot"])
    }

    // MARK: - Busy/idle hour detection

    @Test func normalRangeDetectsBusyHours() {
        let settings = ScreenCaptureSettings(busyStartHour: 9, busyEndHour: 18)
        #expect(settings.isBusyHour(9) == true)
        #expect(settings.isBusyHour(12) == true)
        #expect(settings.isBusyHour(17) == true)
        #expect(settings.isBusyHour(18) == false)
        #expect(settings.isBusyHour(8) == false)
        #expect(settings.isBusyHour(23) == false)
        #expect(settings.isBusyHour(0) == false)
    }

    @Test func wrapAroundMidnightDetectsBusyHours() {
        let settings = ScreenCaptureSettings(busyStartHour: 22, busyEndHour: 6)
        #expect(settings.isBusyHour(22) == true)
        #expect(settings.isBusyHour(23) == true)
        #expect(settings.isBusyHour(0) == true)
        #expect(settings.isBusyHour(3) == true)
        #expect(settings.isBusyHour(5) == true)
        #expect(settings.isBusyHour(6) == false)
        #expect(settings.isBusyHour(12) == false)
        #expect(settings.isBusyHour(21) == false)
    }

    @Test func equalStartAndEndMeansNoBusyPeriod() {
        let settings = ScreenCaptureSettings(busyStartHour: 9, busyEndHour: 9)
        for hour in 0..<24 {
            #expect(settings.isBusyHour(hour) == false, "Hour \(hour) should not be busy when start == end")
        }
    }

    // MARK: - Interval selection

    @Test func busyIntervalUsedDuringBusyHours() {
        let settings = ScreenCaptureSettings(
            busyStartHour: 9, busyEndHour: 18,
            busyIntervalMinutes: 5, idleIntervalMinutes: 30
        )
        let calendar = Calendar.current
        var busyDate = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date())!
        #expect(settings.currentIntervalMinutes(at: busyDate) == 5)

        busyDate = calendar.date(bySettingHour: 9, minute: 30, second: 0, of: Date())!
        #expect(settings.currentIntervalMinutes(at: busyDate) == 5)
    }

    @Test func idleIntervalUsedDuringIdleHours() {
        let settings = ScreenCaptureSettings(
            busyStartHour: 9, busyEndHour: 18,
            busyIntervalMinutes: 5, idleIntervalMinutes: 30
        )
        let calendar = Calendar.current
        let idleDate = calendar.date(bySettingHour: 20, minute: 0, second: 0, of: Date())!
        #expect(settings.currentIntervalMinutes(at: idleDate) == 30)
    }

    @Test func idleIntervalUsedAtBoundaryEnd() {
        let settings = ScreenCaptureSettings(
            busyStartHour: 9, busyEndHour: 18,
            busyIntervalMinutes: 5, idleIntervalMinutes: 30
        )
        let calendar = Calendar.current
        let boundaryDate = calendar.date(bySettingHour: 18, minute: 0, second: 0, of: Date())!
        // 18:00 is the first idle hour (busy range is [9, 18))
        #expect(settings.currentIntervalMinutes(at: boundaryDate) == 30)
    }

    // MARK: - Defaults

    @Test func defaultsAreSensible() {
        let settings = ScreenCaptureSettings()
        #expect(settings.isEnabled == false)
        #expect(settings.screenshotEnabled == true)
        #expect(settings.outputFolder == "")
        #expect(settings.busyIntervalMinutes == 10)
        #expect(settings.idleIntervalMinutes == 30)
        #expect(settings.imageFormat == .heic)
        #expect(settings.quality == 0.7)
        #expect(settings.maxRetentionDays == 30)
        #expect(settings.captureAllDisplays == false)
        #expect(settings.showsCursor == true)
        #expect(settings.smartCaptureEnabled == true)
        #expect(settings.smartCaptureShortcut == .default)
        #expect(settings.areaCaptureShortcut == ScreenCaptureShortcutKind.area.defaultBinding)
        #expect(settings.repeatAreaCaptureShortcut == ScreenCaptureShortcutKind.repeatArea.defaultBinding)
        #expect(settings.applicationWindowCaptureShortcut == ScreenCaptureShortcutKind.applicationWindow.defaultBinding)
        #expect(settings.fullscreenCaptureShortcut == ScreenCaptureShortcutKind.fullscreen.defaultBinding)
        #expect(settings.activeWindowCaptureShortcut == ScreenCaptureShortcutKind.activeWindow.defaultBinding)
        #expect(settings.areaAnnotateShortcut == ScreenCaptureShortcutKind.areaAnnotate.defaultBinding)
        #expect(settings.ocrShortcut == ScreenCaptureShortcutKind.ocr.defaultBinding)
        #expect(settings.scrollingCaptureShortcut == ScreenCaptureShortcutKind.scrolling.defaultBinding)
        #expect(settings.objectCutoutShortcut == ScreenCaptureShortcutKind.objectCutout.defaultBinding)
        #expect(settings.pinCaptureShortcut == ScreenCaptureShortcutKind.pin.defaultBinding)
        #expect(settings.postSelectionPinShortcut == ScreenCaptureShortcutKind.postSelectionPin.defaultBinding)
    }

    @Test func qualityIsClampedToValidRange() {
        let high = ScreenCaptureSettings(quality: 2.0)
        #expect(high.quality == 1.0)
        let low = ScreenCaptureSettings(quality: -1.0)
        #expect(low.quality == 0.05)
    }

    @Test func hoursAreClampedToValidRange() {
        let settings = ScreenCaptureSettings(busyStartHour: 30, busyEndHour: -5)
        #expect(settings.busyStartHour == 23)
        #expect(settings.busyEndHour == 0)
    }

    @Test func intervalsAreAtLeastOneMinute() {
        let settings = ScreenCaptureSettings(busyIntervalMinutes: 0, idleIntervalMinutes: -10)
        #expect(settings.busyIntervalMinutes == 1)
        #expect(settings.idleIntervalMinutes == 1)
    }

    // MARK: - Codable round-trip

    @Test func settingsRoundTripThroughCodable() throws {
        let original = ScreenCaptureSettings(
            isEnabled: true,
            outputFolder: "/tmp/screenshots",
            busyStartHour: 8,
            busyEndHour: 20,
            busyIntervalMinutes: 15,
            idleIntervalMinutes: 60,
            imageFormat: .jpeg,
            quality: 0.85,
            maxRetentionDays: 7,
            captureAllDisplays: true,
            showsCursor: false,
            smartCaptureShortcut: SmartCaptureShortcutBinding(keyCode: 0, modifiers: [.command, .shift]),
            areaCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_6), modifiers: [.command, .shift]),
            repeatAreaCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_R), modifiers: [.control, .command]),
            applicationWindowCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_W), modifiers: [.option, .command]),
            fullscreenCaptureShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_F8), modifiers: [.control]),
            ocrShortcut: SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_O), modifiers: [.option, .shift])
        )
        let encoder = JSONEncoder()
        let data = try encoder.encode(original)
        let decoder = JSONDecoder()
        let decoded = try decoder.decode(ScreenCaptureSettings.self, from: data)
        #expect(decoded == original)
    }

    @Test func settingsDecodeFromMinimalJSON() throws {
        // Simulates loading a config written before screen capture existed (all fields absent).
        let json = "{}".data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ScreenCaptureSettings.self, from: json)
        #expect(decoded.isEnabled == false)
        #expect(decoded.screenshotEnabled == true)
        #expect(decoded.busyIntervalMinutes == 10)
        #expect(decoded.imageFormat == .heic)
        #expect(decoded.quality == 0.7)
        #expect(decoded.smartCaptureEnabled == true)
        #expect(decoded.smartCaptureShortcut == .default)
    }

    @Test func smartCaptureSettingsRoundTripWhenDisabled() throws {
        let original = ScreenCaptureSettings(screenshotEnabled: false, smartCaptureEnabled: false)
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(ScreenCaptureSettings.self, from: data)

        #expect(decoded.screenshotEnabled == false)
        #expect(decoded.smartCaptureEnabled == false)
    }

    // MARK: - Output folder validation

    @Test func emptyFolderIsInvalid() {
        let settings = ScreenCaptureSettings(outputFolder: "")
        #expect(settings.isOutputFolderValid == false)
    }

    @Test func whitespaceOnlyFolderIsInvalid() {
        let settings = ScreenCaptureSettings(outputFolder: "   ")
        #expect(settings.isOutputFolderValid == false)
    }

    @Test func nonexistentFolderIsInvalid() {
        let settings = ScreenCaptureSettings(outputFolder: "/this/path/should/not/exist/abcdef12345")
        #expect(settings.isOutputFolderValid == false)
    }

    @Test func tempFolderIsValid() {
        let settings = ScreenCaptureSettings(outputFolder: NSTemporaryDirectory())
        #expect(settings.isOutputFolderValid == true)
    }

    @Test @MainActor func multiDisplayCaptureDoesNotRetainEarlierFullSizeFramesWhileSaving() async throws {
        let probe = ScreenCaptureFrameLifetimeProbe()

        _ = try await ScreenCaptureImageCapturePipeline.captureAndSave(
            displayIndices: 0..<3,
            multiDisplay: true,
            capture: { _ in
                ScreenCaptureTestFrame(token: probe.acquire())
            },
            save: { frame, _ in
                _ = frame.token
                probe.recordSave()
                return true
            }
        )

        #expect(probe.maximumActiveFrameCountDuringSave == 1)
    }
}
