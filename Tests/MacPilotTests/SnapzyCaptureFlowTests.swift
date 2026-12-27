import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import MacPilot

/// Regression coverage for the screenshot flow slice: delivery failure retry,
/// stale session isolation, inline annotation termination, Enter routing,
/// shortcut conflicts, refresh coverage and magnifier color copying.
extension SnapzyCaptureTests {
    private func flowImage(width: Int = 64, height: Int = 64, red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0) throws -> CGImage {
        // Build the fixture in sRGB so the sampled hex matches the authored
        // components instead of a generic-RGB conversion (FF2600 for pure red).
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let color = try #require(CGColor(colorSpace: colorSpace, components: [red, green, blue, 1]))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    private func flowKeyEvent(_ keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: keyCode
        ))
    }

    private struct FlowWaitTimeout: Error, CustomStringConvertible {
        let description: String
    }

    /// Bounded async wait: a failed delivery assertion must fail the test
    /// promptly instead of spinning `Task.yield()` forever in CI.
    @MainActor
    private func flowWait(
        for description: String,
        timeout: TimeInterval = 5,
        until condition: @MainActor () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline {
                Issue.record("Timed out waiting for \(description)")
                throw FlowWaitTimeout(description: description)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func flowController(
        onCaptureReporting: ((CGImage, CaptureDeliveryIntent, CaptureMode, @escaping (Bool) -> Void) -> Void)? = nil,
        onError: @escaping (Error) -> Void = { _ in }
    ) -> SmartScreenshotController {
        SmartScreenshotController(
            language: { .simplifiedChinese },
            onCapture: { _, _, _ in },
            onCaptureReporting: onCaptureReporting,
            onError: onError,
            screenCaptureAccessProvider: { true }
        )
    }

    // MARK: - A03 / A04: delivery failure keeps the selection retryable

    @Test @MainActor func failedSelectionCopyKeepsSessionAndRetryDeliversOnce() async throws {
        _ = NSApplication.shared
        var errors: [Error] = []
        var completions: [(Bool) -> Void] = []
        let controller = flowController(
            onCaptureReporting: { _, _, _, completion in completions.append(completion) },
            onError: { errors.append($0) }
        )
        defer {
            controller.cancelSelection()
            controller.stop()
        }
        let session = controller.testBeginSnapzySession(
            image: try flowImage(),
            rect: CGRect(x: 10, y: 10, width: 40, height: 30),
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            requestedMode: .manualArea
        )
        let dismissalsBefore = SnapzyAreaSelectionController.shared.testDismissSelectionCount

        controller.testRequestSnapzyAction(.copy, session: session, requestedMode: .manualArea)
        try await flowWait(for: "first copy delivery to start") { !completions.isEmpty }
        completions[0](false)

        #expect(errors.count == 1, "a failed copy has to be reported")
        #expect(controller.testHasActiveSnapzySession, "failure must keep the selection and frozen frame for retry")
        #expect(!controller.testSnapzyDeliveryInFlight, "failure must clear the busy state")
        #expect(SnapzyAreaSelectionController.shared.testDismissSelectionCount == dismissalsBefore)

        controller.testRequestSnapzyAction(.copy, session: session, requestedMode: .manualArea)
        try await flowWait(for: "retry copy delivery to start") { completions.count >= 2 }
        completions[1](true)

        #expect(completions.count == 2, "the retry must actually deliver once")
        #expect(!controller.testHasActiveSnapzySession, "a confirmed delivery ends the session")
        #expect(SnapzyAreaSelectionController.shared.testDismissSelectionCount == dismissalsBefore + 1)
    }

    @Test @MainActor func lateCompletionFromCancelledSessionCannotDismissNewSelection() async throws {
        _ = NSApplication.shared
        var completions: [(Bool) -> Void] = []
        let controller = flowController(
            onCaptureReporting: { _, _, _, completion in completions.append(completion) }
        )
        defer {
            controller.cancelSelection()
            controller.stop()
        }
        let sessionA = controller.testBeginSnapzySession(
            image: try flowImage(),
            rect: CGRect(x: 10, y: 10, width: 40, height: 30),
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            requestedMode: .manualArea
        )
        controller.testRequestSnapzyAction(.copy, session: sessionA, requestedMode: .manualArea)
        try await flowWait(for: "session A copy delivery to start") { !completions.isEmpty }

        // A is cancelled and B starts while A's crop/delivery is still in flight.
        let sessionB = controller.testBeginSnapzySession(
            image: try flowImage(),
            rect: CGRect(x: 20, y: 20, width: 30, height: 20),
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            requestedMode: .manualArea
        )
        let dismissalsBefore = SnapzyAreaSelectionController.shared.testDismissSelectionCount
        completions[0](true)

        #expect(controller.testHasActiveSnapzySession)
        #expect(controller.testActiveSnapzySessionID == sessionB.sessionID)
        #expect(SnapzyAreaSelectionController.shared.testDismissSelectionCount == dismissalsBefore)
    }

    @Test @MainActor func failedSelectionSaveKeepsSessionAndReportsError() async throws {
        _ = NSApplication.shared
        var errors: [Error] = []
        var completions: [(Bool) -> Void] = []
        let controller = flowController(
            onCaptureReporting: { _, _, _, completion in completions.append(completion) },
            onError: { errors.append($0) }
        )
        defer {
            controller.cancelSelection()
            controller.stop()
        }
        let session = controller.testBeginSnapzySession(
            image: try flowImage(),
            rect: CGRect(x: 10, y: 10, width: 40, height: 30),
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            requestedMode: .manualArea
        )

        controller.testRequestSnapzyAction(.save, session: session, requestedMode: .manualArea)
        try await flowWait(for: "save delivery to start") { !completions.isEmpty }
        completions[0](false)

        #expect(errors.count == 1)
        #expect(controller.testHasActiveSnapzySession, "a failed save must keep the draft and frozen image")
        #expect(!controller.testSnapzyDeliveryInFlight)
    }

    @Test @MainActor func unconfiguredUploadKeepsSelectionWithoutStartingUpload() async throws {
        _ = NSApplication.shared
        var errors: [Error] = []
        let controller = flowController(onError: { errors.append($0) })
        defer {
            controller.cancelSelection()
            controller.stop()
        }
        controller.testCloudConfiguredOverride = false
        let session = controller.testBeginSnapzySession(
            image: try flowImage(),
            rect: CGRect(x: 10, y: 10, width: 40, height: 30),
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            requestedMode: .manualArea
        )
        var uploadStarted = false
        controller.testCloudUploadOverride = { _, completion in
            uploadStarted = true
            completion(true)
        }
        let dismissalsBefore = SnapzyAreaSelectionController.shared.testDismissSelectionCount

        controller.testRequestSnapzyAction(.upload, session: session, requestedMode: .manualArea)
        try await flowWait(for: "unconfigured upload rejection") {
            errors.count == 1 && !controller.testSnapzyDeliveryInFlight
        }

        #expect(!uploadStarted, "an unconfigured image host must not start an upload")
        #expect(errors.count == 1)
        #expect(controller.testHasActiveSnapzySession)
        #expect(SnapzyAreaSelectionController.shared.testDismissSelectionCount == dismissalsBefore)
    }

    @Test @MainActor func failedUploadKeepsSelectionAndRetrySucceeds() async throws {
        _ = NSApplication.shared
        var errors: [Error] = []
        let controller = flowController(onError: { errors.append($0) })
        defer {
            controller.cancelSelection()
            controller.stop()
        }
        controller.testCloudConfiguredOverride = true
        var uploadCompletions: [(Bool) -> Void] = []
        controller.testCloudUploadOverride = { _, completion in uploadCompletions.append(completion) }
        let session = controller.testBeginSnapzySession(
            image: try flowImage(),
            rect: CGRect(x: 10, y: 10, width: 40, height: 30),
            screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
            requestedMode: .manualArea
        )

        controller.testRequestSnapzyAction(.upload, session: session, requestedMode: .manualArea)
        try await flowWait(for: "first upload attempt to start") { !uploadCompletions.isEmpty }
        uploadCompletions[0](false)

        #expect(errors.count == 1)
        #expect(controller.testHasActiveSnapzySession)
        #expect(!controller.testSnapzyDeliveryInFlight)

        controller.testRequestSnapzyAction(.upload, session: session, requestedMode: .manualArea)
        try await flowWait(for: "retry upload attempt to start") { uploadCompletions.count >= 2 }
        uploadCompletions[1](true)

        #expect(!controller.testHasActiveSnapzySession)
    }

    // MARK: - A06: every terminal path resumes Quick Access once

    @Test @MainActor func inlineCopyAndCloseSuccessInvokesTerminationCallback() throws {
        _ = NSApplication.shared
        let controller = SnapzyAreaSelectionController(presentationEffect: { _ in }, cursorSetEffect: { _ in })
        let pasteboard = NSPasteboard.withUniqueName()
        controller.clipboardPasteboard = pasteboard
        defer {
            controller.cancelSelection()
            pasteboard.releaseGlobally()
        }
        var closed = 0
        var delivered: [(CGImage, AreaSelectionAction)] = []
        controller.testInstallInlineAnnotationSession(
            image: try flowImage(),
            onAction: { image, action in delivered.append((image, action)) },
            onClose: { closed += 1 }
        )

        #expect(controller.handleInlineAnnotationKey(keyCode: 8, modifiers: [.command, .shift]))
        #expect(!controller.testHasInlineAnnotationSession)
        #expect(closed == 1, "copy-and-close must run the shared session termination callback")
        #expect(delivered.isEmpty)
    }

    @Test @MainActor func quickAccessSuspendAndResumeArePairedPerSession() async throws {
        _ = NSApplication.shared
        let controller = flowController()
        defer {
            controller.cancelSelection()
            controller.stop()
        }
        var events: [String] = []
        controller.testQuickAccessLifecycle = { suspended in events.append(suspended ? "suspend" : "resume") }

        _ = controller.startSnapzySelection(
            mode: .manualArea,
            popupIsOnScreen: { false },
            presentSelection: { _ in },
            preparation: {
                FrozenAreaCaptureSession.fromSnapshot(FrozenDisplaySnapshot(
                    displayID: CGDirectDisplayID(1),
                    screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
                    scaleFactor: 1,
                    colorSpaceName: nil,
                    image: try self.flowImage()
                ))
            }
        )
        #expect(events == ["suspend"])
        controller.cancelSelection()
        #expect(events == ["suspend", "resume"], "a cancelled session resumes exactly once")
        #expect(!controller.testIsQuickAccessSuspendedForCapture)
    }

    // MARK: - B02 / B04 / B10: selection key routing

    @MainActor
    private func flowSelectionController(
        mode: SelectionMode = .screenshot,
        postSelectionPinShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.postSelectionPin.defaultBinding,
        actions: @escaping (AreaSelectionAction) -> Void
    ) throws -> (SnapzyAreaSelectionController, AreaSelectionWindow, CGRect) {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let controller = SnapzyAreaSelectionController(presentationEffect: { _ in }, cursorSetEffect: { _ in })
        controller.startSelection(
            mode: mode,
            postSelectionPinShortcut: postSelectionPinShortcut,
            selectionPreview: { _ in },
            actionHandler: { _, action in actions(action) },
            completion: { _ in }
        )
        let window = try #require(controller.testWindows.first)
        let rect = CGRect(x: screen.frame.minX + 20, y: screen.frame.minY + 20, width: 120, height: 80)
        controller.areaSelectionWindow(window, didSelectRect: rect)
        return (controller, window, rect)
    }

    @Test @MainActor func plainSelectionEnterCopies() throws {
        var actions: [AreaSelectionAction] = []
        let (controller, window, _) = try flowSelectionController { actions.append($0) }
        defer { controller.cancelSelection() }
        #expect(controller.areaSelectionWindow(window, didReceiveKeyEvent: try flowKeyEvent(36)))
        #expect(actions == [.copy])
    }

    @Test @MainActor func inlineAnnotationEnterMatchesCheckmark() throws {
        var actions: [AreaSelectionAction] = []
        let (controller, window, _) = try flowSelectionController { actions.append($0) }
        defer { controller.cancelSelection() }
        var delivered: [(CGImage, AreaSelectionAction)] = []
        let sourceImage = try flowImage()
        controller.testInstallInlineAnnotationSession(image: sourceImage) { image, action in
            delivered.append((image, action))
        }
        #expect(controller.areaSelectionWindow(window, didReceiveKeyEvent: try flowKeyEvent(36)))
        #expect(delivered.map(\.1) == [.capture], "Enter during inline annotation must use the checkmark path")
        #expect(actions.isEmpty)
    }

    @Test @MainActor func scrollingSelectionEnterStartsStitching() throws {
        var actions: [AreaSelectionAction] = []
        let (controller, window, _) = try flowSelectionController(mode: .scrollingCapture) { actions.append($0) }
        defer { controller.cancelSelection() }
        #expect(controller.areaSelectionWindow(window, didReceiveKeyEvent: try flowKeyEvent(36)))
        #expect(actions == [.scrollingCapture])
    }

    @Test @MainActor func conflictingPostSelectionPinShortcutCannotStealCopy() throws {
        var actions: [AreaSelectionAction] = []
        let conflicting = SmartCaptureShortcutBinding(keyCode: 8, modifiers: [.command]) // C
        let (controller, window, _) = try flowSelectionController(postSelectionPinShortcut: conflicting) { actions.append($0) }
        defer { controller.cancelSelection() }
        #expect(controller.areaSelectionWindow(window, didReceiveKeyEvent: try flowKeyEvent(8, modifiers: [.command])))
        #expect(actions == [.copy], "a conflicting pin shortcut must not steal Command-C")
        #expect(SnapzyAreaSelectionController.effectivePostSelectionPinShortcut(conflicting) == ScreenCaptureShortcutKind.postSelectionPin.defaultBinding)
    }

    @Test @MainActor func nonConflictingPostSelectionPinShortcutStillPins() throws {
        var actions: [AreaSelectionAction] = []
        let pin = SmartCaptureShortcutBinding(keyCode: 17, modifiers: [.command, .option]) // T
        let (controller, window, _) = try flowSelectionController(postSelectionPinShortcut: pin) { actions.append($0) }
        defer { controller.cancelSelection() }
        #expect(controller.areaSelectionWindow(window, didReceiveKeyEvent: try flowKeyEvent(17, modifiers: [.command, .option])))
        #expect(actions == [.pin])
    }

    // MARK: - B06: text input wins over image shortcuts

    @Test @MainActor func textEditingBlocksImageShortcutsAndExactModifiersAreRequired() throws {
        _ = NSApplication.shared
        let controller = SnapzyAreaSelectionController(presentationEffect: { _ in }, cursorSetEffect: { _ in })
        let pasteboard = NSPasteboard.withUniqueName()
        controller.clipboardPasteboard = pasteboard
        defer {
            controller.cancelSelection()
            pasteboard.releaseGlobally()
        }
        controller.testInstallInlineAnnotationSession(image: try flowImage())
        let model = try #require(controller.testInlineAnnotationModel)
        model.append(.rectangle(CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)))

        #expect(!controller.handleInlineAnnotationKey(keyCode: 8, modifiers: [.command], editingText: true))
        #expect(pasteboard.data(forType: .png) == nil, "Command-C while typing must not copy the picture")
        #expect(!controller.handleInlineAnnotationKey(keyCode: 8, modifiers: [.command, .shift], editingText: true))
        #expect(controller.testHasInlineAnnotationSession)
        #expect(!controller.handleInlineAnnotationKey(keyCode: 6, modifiers: [.command, .option], editingText: false))
        #expect(model.canUndo == false || model.annotations.count == 1, "extra modifiers must not trigger undo")
        #expect(!controller.handleInlineAnnotationKey(keyCode: 6, modifiers: [.command, .option], editingText: true))
    }

    // MARK: - B05 / B07: magnifier color copy reports real clipboard result

    @Test @MainActor func magnifierCopiesSampledHexToInjectedPasteboard() throws {
        let magnifier = AreaSelectionMagnifier()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        magnifier.clipboardPasteboard = pasteboard
        magnifier.zoom = 7
        magnifier.showsColorPanel = true
        let rootLayer = CALayer()
        magnifier.update(
            at: CGPoint(x: 0.5, y: 0.5),
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            backdropImage: try flowImage(width: 1, height: 1, red: 1, green: 0, blue: 0),
            contentsScale: 1,
            in: rootLayer
        )
        #expect(magnifier.lastHexColor == "#FF0000")
        #expect(magnifier.copyColorToClipboard())
        #expect(pasteboard.string(forType: .string) == "#FF0000")
    }

    @Test @MainActor func magnifierCopyFailureOffersSelectableFallback() throws {
        let magnifier = AreaSelectionMagnifier()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        magnifier.clipboardPasteboard = pasteboard
        var fallbackText: String?
        magnifier.copyFallbackHandler = { fallbackText = $0 }
        magnifier.forceCopyFailureForTesting = true
        magnifier.zoom = 7
        magnifier.showsColorPanel = true
        let rootLayer = CALayer()
        magnifier.update(
            at: CGPoint(x: 0.5, y: 0.5),
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            backdropImage: try flowImage(width: 1, height: 1, red: 0, green: 1, blue: 0),
            contentsScale: 1,
            in: rootLayer
        )
        #expect(!magnifier.copyColorToClipboard())
        #expect(fallbackText == "#00FF00", "a failed write must offer the real sampled value")
        #expect(pasteboard.string(forType: .string) == nil)
    }

    // MARK: - A26 / A27 / A28: explicit refresh vs late first frame

    @Test @MainActor func lateFirstFrameKeepsDeferredBackdropButUpdatesPixelSize() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first, let displayID = screen.displayID else { return }
        let controller = SnapzyAreaSelectionController(presentationEffect: { _ in }, cursorSetEffect: { _ in })
        defer { controller.cancelSelection() }
        let size = CGSize(width: 240, height: 160)
        controller.startSelection(
            mode: .screenshot,
            pixelSizeProvider: { _ in size },
            selectionPreview: { _ in },
            actionHandler: { _, _ in },
            completion: { _ in }
        )
        let window = try #require(controller.testWindows.first)
        let rect = CGRect(x: screen.frame.minX + 20, y: screen.frame.minY + 20, width: 120, height: 80)
        controller.areaSelectionWindow(window, didSelectRect: rect)

        controller.updateBackdrops(
            [displayID: AreaSelectionBackdrop(displayID: displayID, image: try flowImage(red: 0, green: 1, blue: 0), scaleFactor: 2)],
            for: controller.testSessionID
        )
        #expect(window.overlayView.testSnapshotLayer.contents == nil, "the late first frame must keep the anti-flash deferral")
        #expect(controller.testLastFinalizedPixelSize == size, "the badge must switch from points to real pixels")
    }

    @Test @MainActor func explicitRefreshReplacesVisibleBackdropAndSize() throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.screens.first, let displayID = screen.displayID else { return }
        let controller = SnapzyAreaSelectionController(presentationEffect: { _ in }, cursorSetEffect: { _ in })
        defer { controller.cancelSelection() }
        controller.startSelection(
            mode: .screenshot,
            pixelSizeProvider: { _ in CGSize(width: 120, height: 80) },
            selectionPreview: { _ in },
            actionHandler: { _, _ in },
            completion: { _ in }
        )
        let window = try #require(controller.testWindows.first)
        let rect = CGRect(x: screen.frame.minX + 20, y: screen.frame.minY + 20, width: 120, height: 80)
        controller.areaSelectionWindow(window, didSelectRect: rect)
        let refreshed = try flowImage(red: 1, green: 0, blue: 0)
        let refreshedSize = CGSize(width: 240, height: 160)

        controller.applyRefreshedBackdrops(
            [displayID: AreaSelectionBackdrop(displayID: displayID, image: refreshed, scaleFactor: 2)],
            pixelSize: refreshedSize,
            for: controller.testSessionID
        )
        #expect(window.overlayView.testSnapshotLayer.contents != nil, "an explicit refresh must replace the visible frozen frame")
        let refreshedObject: AnyObject = refreshed
        #expect(window.overlayView.testSnapshotLayer.contents.map { $0 as AnyObject === refreshedObject } == true)
        #expect(controller.testLastFinalizedPixelSize == refreshedSize)
    }

    @Test func refreshRequiresEveryRequestedDisplayInTheSameRound() {
        let requested: Set<CGDirectDisplayID> = [1, 2]
        #expect(SnapzyRefreshSnapshotGate.accepts(requested: requested, captured: Set([1, 2])))
        #expect(!SnapzyRefreshSnapshotGate.accepts(requested: requested, captured: Set([1])), "a partial multi-display refresh would stitch two moments together")
        #expect(!SnapzyRefreshSnapshotGate.accepts(requested: requested, captured: Set<CGDirectDisplayID>()))
    }
}
