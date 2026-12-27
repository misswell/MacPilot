//
//  SnapzyAreaSelectionController.swift
//  MacPilot adapter for Snapzy's AreaSelectionWindow/AreaSelectionOverlayView.
//
//  The window and overlay implementation is migrated from Snapzy unchanged;
//  this small coordinator connects selection callbacks to MacPilot's capture
//  pipeline and keeps the PixPin-style post-selection HUD alive until an
//  explicit action is chosen.
//

import AppKit
import Foundation
import SwiftUI

enum SnapzyInlineAnnotationShortcutRouting {
    /// While a chrome-less annotation session is live, every terminal action
    /// (pin/copy/save/ocr) commits the session instead of hitting the HUD.
    static func shouldCommitInlineAnnotation(
        action: AreaSelectionAction,
        hasInlineAnnotationEditor: Bool
    ) -> Bool {
        hasInlineAnnotationEditor && Self.terminalActions.contains(action)
    }

    static let terminalActions: [AreaSelectionAction] = [
        .pin, .copy, .save, .ocr, .upload, .capture,
    ]
}

/// Output post-processing applied when the capture is committed (iShot's
/// 圆角截图 / 阴影或边框 side-bar toggles).
nonisolated struct SmartCaptureOutputStyle: Equatable, Sendable {
    var roundedCorners: Bool
    var cornerRadius: CGFloat
    var shadow: Bool

    static let inactive = SmartCaptureOutputStyle(roundedCorners: false, cornerRadius: 0, shadow: false)
}

/// Reference-counted hide ownership for 刷新截图. Each refresh takes a token;
/// panels are hidden on the first token and revealed only when the last one
/// for the *visible* session is released. A cancelled session's late
/// completion therefore cannot reveal a newer session's panels.
nonisolated struct RefreshHideLedger {
    private var tokensBySession: [UUID: Set<UUID>] = [:]

    enum ReleaseResult: Equatable {
        case untouched
        case stillHidden
        case reveal
    }

    mutating func begin(sessionID: UUID) -> (token: UUID, hide: Bool) {
        let token = UUID()
        let shouldHide = tokensBySession[sessionID]?.isEmpty ?? true
        tokensBySession[sessionID, default: []].insert(token)
        return (token, shouldHide)
    }

    mutating func end(token: UUID, sessionID: UUID) -> ReleaseResult {
        guard var tokens = tokensBySession[sessionID],
              tokens.remove(token) != nil else { return .untouched }
        guard tokens.isEmpty else {
            tokensBySession[sessionID] = tokens
            return .stillHidden
        }
        tokensBySession[sessionID] = nil
        return .reveal
    }

    mutating func endAll(sessionID: UUID) -> ReleaseResult {
        guard let tokens = tokensBySession.removeValue(forKey: sessionID),
              !tokens.isEmpty else { return .untouched }
        return .reveal
    }

    func isHolding(sessionID: UUID) -> Bool {
        !(tokensBySession[sessionID]?.isEmpty ?? true)
    }
}

/// 刷新截图 coverage gate: a refresh only replaces the frozen snapshots when
/// every display the session holds returned a fresh frame in the same round.
/// A partial result would otherwise splice two moments together.
nonisolated enum SnapzyRefreshSnapshotGate {
    static func accepts(
        requested: Set<CGDirectDisplayID>,
        captured: Set<CGDirectDisplayID>
    ) -> Bool {
        !requested.isEmpty && requested.isSubset(of: captured)
    }
}

@MainActor
final class SnapzyAreaSelectionController: NSObject, AreaSelectionWindowDelegate {
    static let shared = SnapzyAreaSelectionController()

    /// Tests exercise real multi-display selection without presenting windows
    /// or changing the user's cursor. The shipping instance uses AppKit.
    private let presentationEffect: (([AreaSelectionWindow]) -> Void)?
    private let cursorSetEffect: (NSCursor) -> Void

    init(
        presentationEffect: (([AreaSelectionWindow]) -> Void)? = nil,
        cursorSetEffect: @escaping (NSCursor) -> Void = { cursor in
            guard !SmartCaptureToast.isTestHost else { return }
            cursor.set()
        }
    ) {
        self.presentationEffect = presentationEffect
        self.cursorSetEffect = cursorSetEffect
        super.init()
    }

    private var windows: [AreaSelectionWindow] = []
    private var completion: AreaSelectionResultCompletion?
    private var selectionPreview: ((AreaSelectionResult) -> Void)?
    private var actionHandler: ((AreaSelectionResult, AreaSelectionAction) -> Void)?
    /// Supplies the exact pixel size of the crop a result will produce, so the
    /// dimension badge can show real pixels instead of the point size.
    private var selectionPixelSizeProvider: ((AreaSelectionResult) -> CGSize?)?
    private var selectedResult: AreaSelectionResult?
    private weak var selectedWindow: AreaSelectionWindow?
    private var selectionMode: SelectionMode = .screenshot
    private var recordingSelectionConfiguration: RecordingSelectionBarConfiguration?
    private var interactionMode: AreaSelectionInteractionMode = .manualRegion
    private var manualStart: CGPoint?
    private var manualRect: CGRect?
    private var postSelectionPinShortcut = ScreenCaptureShortcutKind.postSelectionPin.defaultBinding
    private var sessionID = UUID()
    /// Resolves the application-window candidate list. Cancelled on every
    /// teardown so a late answer can never touch a newer session.
    private var windowSelectionTask: Task<Void, Never>?
    private var inlineAnnotationModel: SmartAnnotationModel?
    private var inlineAnnotationImage: CGImage?
    private var inlineAnnotationScaleFactor: CGFloat = 1
    private var inlineAnnotationLanguage: AppLanguage = .system
    private var inlineAnnotationActionHandler: ((CGImage, AreaSelectionAction, @escaping (Bool) -> Void) -> Void)?
    private var inlineAnnotationCancelHandler: (() -> Void)?
    private var inlineAnnotationCloseHandler: (() -> Void)?
    private var inlineAnnotationBusy = false
    private var inlineAnnotationGeneration = 0
    /// Clipboard surface for inline Copy / Copy & Close. Production always uses
    /// the system pasteboard; tests inject an isolated pasteboard so a capture
    /// test can never clear or overwrite the user's clipboard.
    var clipboardPasteboard: NSPasteboard = .general
    #if DEBUG
    /// Test seam: force the clipboard write to fail without building a
    /// persistent fake pasteboard.
    var testFailInlineClipboardWrite = false
    #endif
    private(set) var isRoundedCornersEnabled = false
    private(set) var isShadowEnabled = false
    static let defaultOutputCornerRadius: CGFloat = 12

    var outputStyle: SmartCaptureOutputStyle {
        SmartCaptureOutputStyle(
            roundedCorners: isRoundedCornersEnabled,
            cornerRadius: isRoundedCornersEnabled ? Self.defaultOutputCornerRadius : 0,
            shadow: isShadowEnabled
        )
    }

    var hasInlineAnnotationSession: Bool {
        inlineAnnotationModel != nil
    }

    private override init() {
        presentationEffect = nil
        cursorSetEffect = { cursor in
            guard !SmartCaptureToast.isTestHost else { return }
            cursor.set()
        }
        super.init()
    }

    var isPresenting: Bool { !windows.isEmpty }

    #if DEBUG
      var testWindows: [AreaSelectionWindow] { windows }
      var testSessionID: UUID { sessionID }
      var testLastFinalizedPixelSize: CGSize?
    #endif

    /// Post-selection pin is a convenience shortcut; it must never take over
    /// the copy/save/undo combinations the selection editor depends on.
    static func effectivePostSelectionPinShortcut(
        _ binding: SmartCaptureShortcutBinding
    ) -> SmartCaptureShortcutBinding {
        binding.isValid && !binding.conflictsWithSelectionAction
            ? binding
            : ScreenCaptureShortcutKind.postSelectionPin.defaultBinding
    }

    @discardableResult
    func startSelection(
        mode: SelectionMode = .screenshot,
        backdrops: [CGDirectDisplayID: AreaSelectionBackdrop] = [:],
        applicationConfiguration: AreaSelectionApplicationConfiguration? = nil,
        initialInteractionMode: AreaSelectionInteractionMode = .manualRegion,
        postSelectionPinShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.postSelectionPin.defaultBinding,
        elementTargetResolver: ((CGPoint) -> CGRect?)? = nil,
        language: AppLanguage = .system,
        sessionID requestedSessionID: UUID? = nil,
        recordingConfiguration: RecordingSelectionBarConfiguration? = nil,
        pixelSizeProvider: ((AreaSelectionResult) -> CGSize?)? = nil,
        selectionPreview: ((AreaSelectionResult) -> Void)? = nil,
        actionHandler: ((AreaSelectionResult, AreaSelectionAction) -> Void)? = nil,
        completion: @escaping AreaSelectionResultCompletion
    ) -> UUID {
        cancelSelection()

        selectionMode = mode
        interactionMode = initialInteractionMode
        self.completion = completion
        self.selectionPreview = selectionPreview
        self.actionHandler = actionHandler
        self.selectionPixelSizeProvider = pixelSizeProvider
        self.postSelectionPinShortcut = Self.effectivePostSelectionPinShortcut(postSelectionPinShortcut)
        self.recordingSelectionConfiguration = recordingConfiguration
        selectedResult = nil
        selectedWindow = nil
        manualStart = nil
        manualRect = nil
        clearInlineAnnotationSession()
        isRoundedCornersEnabled = false
        isShadowEnabled = false
        sessionID = requestedSessionID ?? UUID()

        let sessionID = self.sessionID
        let screens = NSScreen.screens
        windows = screens.map { screen in
            // Build the panel completely while hidden.  The non-pooled
            // initializer orders the window immediately, and the old path
            // then ordered it again after configuring the backdrop/mode.  On
            // a shortcut-driven capture that produced a visible flash before
            // the frozen frame had arrived.
            let window = AreaSelectionWindow(screen: screen, pooled: true)
            window.selectionDelegate = self
            window.setLanguage(language)
            window.updateSelectionMode(mode)
            window.setReceivesKeyboardInput(true)
            window.overlayView.setAllowsApplicationWindowSelection(applicationConfiguration != nil)
            if applicationConfiguration != nil {
                window.overlayView.setWindowSelectionSnapshot(nil, state: .loading)
            }
            window.overlayView.setElementTargetResolver(elementTargetResolver)
            window.overlayView.setInteractionMode(initialInteractionMode)
            if let displayID = screen.displayID,
               let backdrop = backdrops[displayID] {
                window.overlayView.applyBackdrop(backdrop)
            }
            return window
        }

        if applicationConfiguration != nil {
            let task = applicationConfiguration?.prefetchedContentTask
            let sessionPanels = windows
            windowSelectionTask?.cancel()
            windowSelectionTask = Task { @MainActor [weak self] in
                // These panels are the only windows removed from the candidate list, so
                // the hit test can never land on the selection overlay while still
                // reaching MacPilot's own windows.  Window numbers are read here rather
                // than above because WindowServer assigns them on presentation.
                let excludedWindowIDs = Set(
                    sessionPanels.map(\.windowNumber).filter { $0 > 0 }.map(CGWindowID.init)
                )
                let outcome = await WindowSelectionQueryService.prepareSnapshot(
                    prefetchedContentTask: task,
                    excludedWindowIDs: excludedWindowIDs
                )
                guard let self, self.sessionID == sessionID, !Task.isCancelled else { return }
                self.windowSelectionTask = nil
                for window in self.windows {
                    switch outcome {
                    case .ready(let snapshot):
                        window.overlayView.setWindowSelectionSnapshot(snapshot, state: .ready)
                    case .failed:
                        window.overlayView.setWindowSelectionSnapshot(nil, state: .failed)
                    }
                }
            }
        }

        if let presentationEffect {
            presentationEffect(windows)
        } else {
            let pointer = NSEvent.mouseLocation
            let activeWindow = windows.first(where: { $0.frame.contains(pointer) }) ?? windows.first
            // Order the non-active display panels first, then present the panel
            // under the pointer with one combined order+key operation. Keeping
            // those operations together avoids a WindowServer composition frame
            // where the shortcut overlay is visible but not yet the key window.
            for window in windows where window !== activeWindow {
                window.orderFrontRegardless()
            }
            activeWindow?.makeKeyAndOrderFront(nil)
            activeWindow?.activateKeyboardInputIfNeeded()
        }
        cursorSetEffect(.crosshair)
        return sessionID
    }

    func isPresenting(sessionID: UUID) -> Bool {
        self.sessionID == sessionID && !windows.isEmpty
    }

    /// 刷新截图 support: temporarily hides every selection panel so a fresh
    /// capture cannot include the overlay itself.
    func setPanelsHiddenForRefresh(_ hidden: Bool) {
        for window in windows {
            window.setPanelHiddenForRefresh(hidden)
        }
    }

    // Refresh hides are token owned: a late completion may only release the
    // hide it took, and a cancelled session can never reveal a newer one's
    // still-hidden panels.
    private var refreshHideLedger = RefreshHideLedger()

    func beginRefreshHide(for sessionID: UUID) -> UUID? {
        guard self.sessionID == sessionID, !windows.isEmpty else { return nil }
        let grant = refreshHideLedger.begin(sessionID: sessionID)
        if grant.hide { setPanelsHiddenForRefresh(true) }
        return grant.token
    }

    func endRefreshHide(_ token: UUID, for sessionID: UUID) {
        switch refreshHideLedger.end(token: token, sessionID: sessionID) {
        case .untouched, .stillHidden:
            return
        case .reveal:
            // Only the session that owns the visible panels may reveal them.
            guard self.sessionID == sessionID else { return }
            setPanelsHiddenForRefresh(false)
        }
    }

    func endAllRefreshHides(for sessionID: UUID) {
        guard refreshHideLedger.endAll(sessionID: sessionID) == .reveal else { return }
        guard self.sessionID == sessionID else { return }
        setPanelsHiddenForRefresh(false)
    }

    func updateBackdrops(
        _ backdrops: [CGDirectDisplayID: AreaSelectionBackdrop],
        for sessionID: UUID
    ) {
        guard self.sessionID == sessionID, !windows.isEmpty else { return }
        for window in windows {
            guard let displayID = window.displayID,
                  let backdrop = backdrops[displayID] else { continue }
            window.overlayView.applyBackdrop(backdrop)
        }
        // The first frozen frame can arrive after the selection was committed.
        // Recompute the real pixel size so the badge stops showing points,
        // without swapping the visible backdrop (anti-flash stays intact).
        updateFinalizedPixelSizeIfNeeded()
    }

    /// 刷新截图: an explicit user refresh replaces the visible frozen frame
    /// immediately (the late first-frame path keeps its anti-flash deferral),
    /// recalculates the pixel-size badge and restores keyboard focus.
    func applyRefreshedBackdrops(
        _ backdrops: [CGDirectDisplayID: AreaSelectionBackdrop],
        pixelSize: CGSize? = nil,
        for sessionID: UUID
    ) {
        guard self.sessionID == sessionID, !windows.isEmpty else { return }
        for window in windows {
            guard let displayID = window.displayID,
                  let backdrop = backdrops[displayID] else { continue }
            window.overlayView.applyRefreshedBackdrop(backdrop)
        }
        updateFinalizedPixelSizeIfNeeded(explicit: pixelSize)
    }

    private func updateFinalizedPixelSizeIfNeeded(explicit: CGSize? = nil) {
        guard let selectedResult else { return }
        guard let size = explicit ?? selectionPixelSizeProvider?(selectedResult) else { return }
        for window in windows {
            window.overlayView.updateFinalizedPixelSize(size)
        }
        #if DEBUG
        testLastFinalizedPixelSize = size
        #endif
    }

    func cancelSelection() {
        guard !windows.isEmpty || completion != nil else { return }
        windowSelectionTask?.cancel()
        windowSelectionTask = nil
        let oldWindows = windows
        windows.removeAll(keepingCapacity: false)
        completion = nil
        selectionPreview = nil
        actionHandler = nil
        recordingSelectionConfiguration = nil
        selectedResult = nil
        selectedWindow = nil
        manualStart = nil
        manualRect = nil
        clearInlineAnnotationSession()
        refreshHideLedger = RefreshHideLedger()
        selectionPixelSizeProvider = nil
        sessionID = UUID()
        for window in oldWindows {
            window.overlayView.clearBackdrop()
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        cursorSetEffect(.arrow)
    }

    /// Closes a post-selection HUD after an action has been handed to the
    /// capture coordinator.  Unlike `cancelSelection`, this does not invoke
    /// the completion callback a second time.
    #if DEBUG
    /// Test seam: how many times a real dismissal was requested. The copy
    /// failure path must not increment it.
    private(set) var testDismissSelectionCount = 0
    #endif

    func dismissSelection() {
        #if DEBUG
        testDismissSelectionCount += 1
        #endif
        guard !windows.isEmpty else { return }
        windowSelectionTask?.cancel()
        windowSelectionTask = nil
        let oldWindows = windows
        windows.removeAll(keepingCapacity: false)
        completion = nil
        selectionPreview = nil
        actionHandler = nil
        recordingSelectionConfiguration = nil
        selectedResult = nil
        selectedWindow = nil
        manualStart = nil
        manualRect = nil
        clearInlineAnnotationSession()
        refreshHideLedger = RefreshHideLedger()
        selectionPixelSizeProvider = nil
        sessionID = UUID()
        for window in oldWindows {
            window.overlayView.hideSelectionResult()
            window.overlayView.clearBackdrop()
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        cursorSetEffect(.arrow)
    }

    /// Closes the HUD only while it still belongs to `sessionID`. A late
    /// completion from a cancelled session must never close a newer one.
    @discardableResult
    func dismissSelection(for sessionID: UUID) -> Bool {
        if !windows.isEmpty, self.sessionID != sessionID { return false }
        dismissSelection()
        return true
    }

    private func complete(_ result: AreaSelectionResult?) {
        windowSelectionTask?.cancel()
        windowSelectionTask = nil
        guard let completion else {
            cancelSelection()
            return
        }
        let currentWindows = windows
        self.completion = nil
        selectionPreview = nil
        actionHandler = nil
        recordingSelectionConfiguration = nil
        selectedResult = nil
        selectedWindow = nil
        windows.removeAll(keepingCapacity: false)
        manualStart = nil
        manualRect = nil
        clearInlineAnnotationSession()
        refreshHideLedger = RefreshHideLedger()
        selectionPixelSizeProvider = nil
        for window in currentWindows {
            // A committed selection follows a different teardown path from
            // cancel/dismiss. Clear the layer contents and the cached luma
            // bitmap before closing so a full-display frozen frame cannot be
            // retained by the window/layer tree after the HUD is gone.
            window.overlayView.clearBackdrop()
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }
        cursorSetEffect(.arrow)
        completion(result)
    }

    private func result(for target: AreaSelectionTarget, in window: AreaSelectionWindow) -> AreaSelectionResult? {
        guard let displayID = window.displayID else { return nil }
        let rect = target.rect
        let displayIDs = Set(
            NSScreen.screens.compactMap { screen -> CGDirectDisplayID? in
                guard let candidateID = screen.displayID,
                      screen.frame.intersects(rect)
                else { return nil }
                return candidateID
            }
        )
        return AreaSelectionResult(
            target: target,
            displayID: displayID,
            mode: selectionMode,
            displayIDs: displayIDs.isEmpty ? [displayID] : displayIDs
        )
    }

    private func presentSelection(_ result: AreaSelectionResult, in window: AreaSelectionWindow) {
        guard let selectionPreview else {
            complete(result)
            return
        }

        selectedResult = result
        selectedWindow = window
        let pixelSize = selectionPixelSizeProvider?(result)
        for candidate in windows {
            let actionHandler: (AreaSelectionAction) -> Void = { [weak self, weak candidate] action in
                guard let self, let candidate else { return }
                self.areaSelectionWindow(candidate, didRequestAction: action)
            }
            if selectionMode == .recording,
               candidate === window,
               let recordingSelectionConfiguration {
                candidate.overlayView.showRecordingSelectionResult(
                    screenRect: result.rect,
                    pixelSize: pixelSize,
                    configuration: recordingSelectionConfiguration,
                    actionHandler: actionHandler
                )
            } else {
                candidate.overlayView.showSelectionResult(
                    screenRect: result.rect,
                    pixelSize: pixelSize,
                    showsActions: candidate === window,
                    actionHandler: actionHandler
                )
            }
        }
        selectionPreview(result)
        // The HUD's 「更多」 menu renders the style toggles, so mirror the
        // session-scoped state into the freshly installed bar.
        syncOutputStyleToggles()
    }

    // MARK: - AreaSelectionWindowDelegate

    func areaSelectionWindow(_ window: AreaSelectionWindow, didSelectRect rect: CGRect) {
        guard let result = result(for: .rect(rect), in: window) else {
            complete(nil)
            return
        }
        presentSelection(result, in: window)
    }

    func areaSelectionWindow(_ window: AreaSelectionWindow, didSelectWindow target: WindowCaptureTarget) {
        guard let result = result(for: .window(target), in: window) else {
            complete(nil)
            return
        }
        presentSelection(result, in: window)
    }

    func areaSelectionWindow(_ window: AreaSelectionWindow, didRequestAction action: AreaSelectionAction) {
        guard let selectedResult else {
            if action == .cancel { complete(nil) }
            return
        }
        if action == .cancel {
            complete(nil)
            return
        }
        if action == .newSelection {
            // PixPin keeps the same frozen-display session alive while the
            // user starts another drag. Do not send this through the capture
            // pipeline or dismiss the overlay.
            //
            // Drop a live annotation session here. `hideSelectionResult()`
            // only tears down the editor view; leaving `inlineAnnotationModel`
            // set would make the next commit render and deliver the abandoned
            // annotation image. The HUD no longer offers 重新选择 while a
            // session is live, but the state machine must not rely on that.
            clearInlineAnnotationSession()
            self.selectedResult = nil
            self.selectedWindow = nil
            for candidate in windows {
                candidate.overlayView.hideSelectionResult()
            }
            return
        }
        if action == .adjustSelection {
            // Make the button observable and enter the same frame-editing
            // state used by the resize handles.  Previously this branch was
            // a no-op, so the button appeared dead even though the handles
            // happened to work when grabbed directly.
            selectedWindow?.overlayView.beginSelectionAdjustment()
            return
        }
        if action == .more {
            // Adjustment is performed directly by dragging the frame/handles;
            // the More button opens its own menu and never tears down the HUD.
            return
        }
        if selectionMode == .recording {
            switch action {
            case .recordingAspectLandscape:
                guard recordingSelectionConfiguration?.windowOnly != true else { return }
                reframeRecordingSelection(to: 16.0 / 9.0)
                return
            case .recordingAspectPortrait:
                guard recordingSelectionConfiguration?.windowOnly != true else { return }
                reframeRecordingSelection(to: 9.0 / 16.0)
                return
            default:
                break
            }
        }
        if action == .toggleRoundedCorners || action == .toggleShadow {
            setOutputStyleToggle(action)
            return
        }
        guard let actionHandler else {
            complete(selectedResult)
            return
        }
        actionHandler(selectedResult, action)
    }

    /// Single source of truth for the output-style toggles (圆角截图 / 阴影或边框).
    /// The HUD's 「更多」 menu ticks them from this state, and both the
    /// post-selection pipeline and a live inline annotation session commit
    /// through `outputStyle`.
    private func setOutputStyleToggle(_ action: AreaSelectionAction) {
        if action == .toggleRoundedCorners { isRoundedCornersEnabled.toggle() }
        if action == .toggleShadow { isShadowEnabled.toggle() }
        syncOutputStyleToggles()
    }

    private func reframeRecordingSelection(to aspect: CGFloat) {
        guard let selectedWindow, let selectedResult else { return }
        let fitted = RecordingRegionFraming.rectFitting(
            selectedResult.rect,
            aspect: aspect,
            in: selectedWindow.frame
        )
        guard fitted.width >= 4, fitted.height >= 4,
              let updated = result(for: .rect(fitted), in: selectedWindow) else { return }
        self.selectedResult = updated
        let pixelSize = selectionPixelSizeProvider?(updated)
        for candidate in windows {
            candidate.overlayView.updateSelectionResult(screenRect: updated.rect, pixelSize: pixelSize)
        }
        selectionPreview?(updated)
    }

    private func syncOutputStyleToggles() {
        selectedWindow?.overlayView.syncOutputStyleToggles(
            roundedCorners: isRoundedCornersEnabled,
            shadow: isShadowEnabled
        )
    }

    func areaSelectionWindow(_ window: AreaSelectionWindow, didChangeSelectionRect rect: CGRect) {
        if selectionMode == .recording, recordingSelectionConfiguration?.windowOnly == true {
            return
        }
        guard selectedWindow === window,
              let updated = result(for: .rect(rect), in: window) else { return }
        selectedResult = updated
        let pixelSize = selectionPixelSizeProvider?(updated)
        for candidate in windows {
            candidate.overlayView.updateSelectionResult(screenRect: updated.rect, pixelSize: pixelSize)
        }
        selectionPreview?(updated)
    }

    /// Installs the chrome-less annotation editor directly over the selected
    /// frame (iShot-style in-place editing).  The blue border, resize handles,
    /// coordinate bubble and the HUD toolbar stay visible; the toolbar's tool
    /// buttons switch tools on the live model and its action buttons route the
    /// rendered image through `onAction`.  No second window is created.
    @discardableResult
    func presentInlineAnnotationSession(
        image: CGImage,
        scaleFactor: CGFloat,
        language: AppLanguage,
        initialTool: AreaSelectionAnnotationTool,
        onAction: @escaping (CGImage, AreaSelectionAction, @escaping (Bool) -> Void) -> Void,
        onCancel: @escaping () -> Void,
        onClose: @escaping () -> Void = {}
    ) -> Bool {
        guard let selectedWindow, let selectedResult else { return false }
        let toolbarPlacement = SmartAnnotationEditor.toolbarPlacement(
            for: selectedResult.rect,
            in: selectedWindow.frame
        )
        let model = SmartAnnotationModel(initialTool: initialTool.smartAnnotationTool)
        inlineAnnotationModel = model
        inlineAnnotationImage = image
        inlineAnnotationScaleFactor = scaleFactor
        inlineAnnotationLanguage = language
        inlineAnnotationActionHandler = onAction
        inlineAnnotationCancelHandler = onCancel
        inlineAnnotationCloseHandler = onClose
        inlineAnnotationBusy = false
        inlineAnnotationGeneration += 1

        let commit: (AreaSelectionAction) -> Void = { [weak self] action in
            self?.commitInlineAnnotation(as: action)
        }
        // A cross-display selection needs the same live canvas installed on
        // every panel that intersects the frame, not only the active one.
        for window in windows {
            let editor = NSHostingView(rootView: SmartAnnotationEditor(
                image: image,
                language: language,
                model: model,
                embedded: true,
                showsToolbar: false,
                embeddedToolbarPlacement: toolbarPlacement,
                embeddedCanvasSize: selectedResult.rect.size,
                onCancel: { [weak self] in
                    self?.commitInlineAnnotation(as: .cancel)
                },
                onComplete: { [weak self] in
                    // The checkmark ends the annotation session and hands the
                    // rendered pixels to the configured post-capture actions.
                    self?.commitInlineAnnotation(as: .capture)
                },
                onDoubleClickCanvas: { [weak self] in
                    self?.commitInlineAnnotation(as: .copyAndClose)
                }
            ))
            window.overlayView.isTextEditingProvider = { [weak self] in
                self?.inlineAnnotationModel?.isEditingText ?? false
            }
            window.overlayView.showEmbeddedAnnotationEditor(
                editor,
                screenRect: selectedResult.rect,
                toolbarPlacement: toolbarPlacement,
                showsToolbar: false
            )
            window.overlayView.attachAnnotationSession(model: model, commit: commit)
        }
        return true
    }

    #if DEBUG
    /// Test seam: installs an inline session without a live selection window so
    /// the copy/undo semantics can be exercised headlessly.
    func testInstallInlineAnnotationSession(
        image: CGImage,
        initialTool: SmartAnnotationTool = .rectangle,
        onAction: @escaping (CGImage, AreaSelectionAction) -> Void = { _, _ in },
        onCancel: @escaping () -> Void = {},
        onClose: @escaping () -> Void = {}
    ) {
        testInstallInlineAnnotationSessionWithResult(
            image: image,
            initialTool: initialTool,
            onAction: { rendered, action, completion in
                onAction(rendered, action)
                completion(true)
            },
            onCancel: onCancel,
            onClose: onClose
        )
    }

    /// Test seam: installs an inline session whose terminal delivery reports
    /// its result asynchronously (save/upload/copy confirmation).
    func testInstallInlineAnnotationSessionWithResult(
        image: CGImage,
        initialTool: SmartAnnotationTool = .rectangle,
        onAction: @escaping (CGImage, AreaSelectionAction, @escaping (Bool) -> Void) -> Void,
        onCancel: @escaping () -> Void = {},
        onClose: @escaping () -> Void = {}
    ) {
        inlineAnnotationModel = SmartAnnotationModel(initialTool: initialTool)
        inlineAnnotationImage = image
        inlineAnnotationScaleFactor = 1
        inlineAnnotationLanguage = .system
        inlineAnnotationActionHandler = onAction
        inlineAnnotationCancelHandler = onCancel
        inlineAnnotationCloseHandler = onClose
        inlineAnnotationBusy = false
        inlineAnnotationGeneration += 1
    }

    var testInlineAnnotationModel: SmartAnnotationModel? { inlineAnnotationModel }
    var testHasInlineAnnotationSession: Bool { hasInlineAnnotationSession }
    func testResetOutputStyle() {
        isRoundedCornersEnabled = false
        isShadowEnabled = false
    }
    #endif

    private func clearInlineAnnotationSession() {
        inlineAnnotationGeneration += 1
        inlineAnnotationBusy = false
        inlineAnnotationModel = nil
        inlineAnnotationImage = nil
        inlineAnnotationScaleFactor = 1
        inlineAnnotationLanguage = .system
        inlineAnnotationActionHandler = nil
        inlineAnnotationCancelHandler = nil
        inlineAnnotationCloseHandler = nil
    }

    /// Images up to this size render synchronously so Copy / Copy & Close give
    /// instant feedback; larger images render off the main actor.
    private static let inlineSynchronousRenderPixelLimit = 1_000_000

    private nonisolated static func renderInlineOutput(
        image: CGImage,
        annotations: [SmartAnnotation],
        styles: [SmartAnnotationStyle],
        style: SmartCaptureOutputStyle,
        scaleFactor: CGFloat
    ) -> CGImage? {
        guard let rendered = SmartAnnotationRenderer.render(
            image: image,
            annotations: annotations,
            styles: styles
        ) else { return nil }
        return SmartCaptureOutputStyling.apply(
            to: rendered,
            style: style,
            scaleFactor: scaleFactor
        )
    }

    private nonisolated static func renderInlineOutputOffMain(
        image: CGImage,
        annotations: [SmartAnnotation],
        styles: [SmartAnnotationStyle],
        style: SmartCaptureOutputStyle,
        scaleFactor: CGFloat
    ) async -> CGImage? {
        await Task.detached(priority: .userInitiated) {
            await CaptureImageWorkGate.shared.withPermit {
                renderInlineOutput(
                    image: image,
                    annotations: annotations,
                    styles: styles,
                    style: style,
                    scaleFactor: scaleFactor
                )
            }
        }.value
    }

    /// Shared termination for a successful inline annotation delivery or
    /// Copy & Close: tears down the editor, closes the HUD and runs the one
    /// session-termination callback that resumes Quick Access (A06).
    private func finishInlineAnnotationSession() {
        let closeHandler = inlineAnnotationCloseHandler
        clearInlineAnnotationSession()
        dismissSelection()
        closeHandler?()
    }

    /// Copies the current annotated render while keeping the inline session
    /// alive (Snapzy's Inline `Copy`). Only the clipboard is touched: no
    /// Quick Access card is created for a non-terminal copy. The round-corner /
    /// shadow toggles apply here exactly as they do for Done, so Copy and
    /// Copy & Close never disagree about the delivered pixels.
    @discardableResult
    func copyInlineAnnotationWithoutClosing() -> Bool {
        performInlineCopy(closeOnSuccess: false) ?? false
    }

    /// Renders, styles and copies the current inline annotation. Small images
    /// take a synchronous path for instant feedback; large images render off
    /// the main actor. Returns `nil` while an asynchronous render is in flight.
    @discardableResult
    private func performInlineCopy(closeOnSuccess: Bool) -> Bool? {
        guard let model = inlineAnnotationModel,
              let image = inlineAnnotationImage,
              !inlineAnnotationBusy else { return false }
        // Pending smart-redaction detection or unapplied candidates must never
        // be bypassed by Copy / Copy & Close (including keyboard shortcuts).
        guard !model.blocksExportForPendingPrivacy else { return false }
        SmartAnnotationEditor.prepareForOutputExit(
            closeOnSuccess ? .copyAndClose : .copy,
            model: model
        )
        let annotations = model.annotations
        let styles = model.styledAnnotations.map(\.style)
        let style = outputStyle
        let scaleFactor = inlineAnnotationScaleFactor
        let generation = inlineAnnotationGeneration
        let pasteboard = clipboardPasteboard

        func deliver(_ output: CGImage?) -> Bool {
            guard !model.blocksExportForPendingPrivacy else { return false }
            guard let output else {
                showInlineClipboardFailure()
                return false
            }
            #if DEBUG
            if testFailInlineClipboardWrite {
                showInlineClipboardFailure()
                return false
            }
            #endif
            guard SmartCaptureClipboard.copy(image: output, to: pasteboard) else {
                showInlineClipboardFailure()
                return false
            }
            if closeOnSuccess {
                finishInlineAnnotationSession()
            }
            return true
        }

        if image.width * image.height <= Self.inlineSynchronousRenderPixelLimit {
            let output = Self.renderInlineOutput(
                image: image,
                annotations: annotations,
                styles: styles,
                style: style,
                scaleFactor: scaleFactor
            )
            return deliver(output)
        }

        inlineAnnotationBusy = true
        Task { [weak self] in
            let output = await Self.renderInlineOutputOffMain(
                image: image,
                annotations: annotations,
                styles: styles,
                style: style,
                scaleFactor: scaleFactor
            )
            guard let self, self.inlineAnnotationGeneration == generation else { return }
            self.inlineAnnotationBusy = false
            _ = deliver(output)
        }
        return nil
    }

    private func showInlineClipboardFailure() {
        let language = inlineAnnotationLanguage
        let error = NSError(
            domain: "MacPilot.Clipboard",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: AppText.value("qaClipboardFailed", language: language)]
        )
        SmartCaptureToast.shared.showFailure(error: error, language: language)
    }

    /// Renders the live annotations and routes the final image through the
    /// capture coordinator for the requested action.  Non-terminal actions
    /// (toggles/refresh) are ignored here — they never end the session.
    func commitInlineAnnotation(as action: AreaSelectionAction) {
        guard let model = inlineAnnotationModel, !inlineAnnotationBusy else { return }
        switch action {
        case .cancel:
            model.cancelPendingText()
            let onCancel = inlineAnnotationCancelHandler
            clearInlineAnnotationSession()
            dismissSelection()
            onCancel?()
            return
        case .toggleRoundedCorners, .toggleShadow:
            // The style toggles are non-terminal and shared with the
            // post-selection HUD. Before, they were swallowed here, so the
            // 「更多」 menu's 圆角截图 / 阴影或边框 did nothing during a live
            // session even though the commit path honours `outputStyle`.
            setOutputStyleToggle(action)
            return
        case .copy:
            // The visible Copy action keeps the inline session alive, matching
            // Snapzy. Only Copy & Close / Done end the session.
            performInlineCopy(closeOnSuccess: false)
            return
        case .copyAndClose:
            // Copy first, close only when the clipboard write succeeded: a
            // failed copy must leave the user's annotations on screen.
            performInlineCopy(closeOnSuccess: true)
            return
        case .refreshCapture, .scrollingCapture, .newSelection, .adjustSelection, .more, .annotate, .annotateTool:
            return
        default:
            break
        }
        // Cancel and non-terminal toggles above still work; every export path
        // below must wait until pending privacy redaction is confirmed.
        guard !model.blocksExportForPendingPrivacy else { return }
        guard let image = inlineAnnotationImage else { return }
        SmartAnnotationEditor.prepareForOutputExit(
            action == .save ? .save : .complete,
            model: model
        )
        let annotations = model.annotations
        let styles = model.styledAnnotations.map(\.style)
        let style = outputStyle
        let scaleFactor = inlineAnnotationScaleFactor
        let generation = inlineAnnotationGeneration
        let handler = inlineAnnotationActionHandler

        let deliver: (CGImage?) -> Void = { [weak self] output in
            guard let self, self.inlineAnnotationGeneration == generation else { return }
            guard !model.blocksExportForPendingPrivacy else {
                self.inlineAnnotationBusy = false
                return
            }
            guard let output else {
                self.inlineAnnotationBusy = false
                self.showInlineClipboardFailure()
                return
            }
            guard let handler else {
                self.inlineAnnotationBusy = false
                self.finishInlineAnnotationSession()
                return
            }
            // Busy stays set until the delivery pipeline reports its result;
            // a failed save/upload keeps the annotations and the session alive.
            handler(output, action) { [weak self] succeeded in
                guard let self, self.inlineAnnotationGeneration == generation else { return }
                self.inlineAnnotationBusy = false
                if succeeded {
                    self.finishInlineAnnotationSession()
                }
            }
        }

        inlineAnnotationBusy = true
        if image.width * image.height <= Self.inlineSynchronousRenderPixelLimit {
            let output = Self.renderInlineOutput(
                image: image,
                annotations: annotations,
                styles: styles,
                style: style,
                scaleFactor: scaleFactor
            )
            deliver(output)
        } else {
            Task {
                let output = await Self.renderInlineOutputOffMain(
                    image: image,
                    annotations: annotations,
                    styles: styles,
                    style: style,
                    scaleFactor: scaleFactor
                )
                deliver(output)
            }
        }
    }

    func areaSelectionWindowDidCancel(_: AreaSelectionWindow) {
        complete(nil)
    }

    func areaSelectionWindowDidBecomeActive(_ window: AreaSelectionWindow) {
        window.activateKeyboardInputIfNeeded()
    }

    func areaSelectionWindow(_ window: AreaSelectionWindow, didReceiveKeyEvent event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // While a text field is the first responder, or an inline text/watermark
        // draft is active, the text input owns the keyboard (B06).
        let editingText = window.firstResponder is NSTextView
            || (inlineAnnotationModel?.isEditingText ?? false)
        if event.keyCode == 53 {
            guard !editingText else { return false }
            if hasInlineAnnotationSession {
                // Esc during the in-place session discards the annotations and
                // tears the capture down through the cancel path.
                commitInlineAnnotation(as: .cancel)
            } else {
                // Notify the capture coordinator so it can resume Quick Access
                // and release the frozen display session.  `cancelSelection()`
                // is intentionally silent because it is also used while starting
                // a replacement session.
                complete(nil)
            }
            return true
        }
        // B05: an active magnifier owns plain C for color sampling; Command-C
        // remains the image copy below.
        if !hasInlineAnnotationSession, !editingText, modifiers.isEmpty,
           window.overlayView.copyMagnifierColorIfActive(for: event) {
            return true
        }
        let eventModifiers = InputSourceShortcutModifiers(event.modifierFlags)
        if !editingText, !event.isARepeat,
           !postSelectionPinShortcut.conflictsWithSelectionAction,
           event.keyCode == postSelectionPinShortcut.keyCode,
           eventModifiers == postSelectionPinShortcut.modifiers {
            if hasInlineAnnotationSession {
                commitInlineAnnotation(as: .pin)
            } else if selectedResult != nil {
                areaSelectionWindow(window, didRequestAction: .pin)
            }
            return true
        }
        if handleInlineAnnotationKey(keyCode: event.keyCode, modifiers: modifiers, editingText: editingText) {
            return true
        }
        // Text input wins: never copy/save/arrow/confirm the picture while a
        // text field or inline text draft is active.
        guard !editingText else { return false }
        guard let selectedResult else { return false }
        if event.keyCode == 8, modifiers == [.command] || modifiers == [.control] {
            commitOrRequest(.copy, window: window)
            return true
        }
        if event.keyCode == 1, modifiers == [.command] || modifiers == [.control] {
            commitOrRequest(.save, window: window)
            return true
        }
        if hasInlineAnnotationSession, [123, 124, 125, 126].contains(event.keyCode) {
            // Arrow keys nudge the text caret while typing; never move the
            // frame underneath a live annotation session.
            return true
        }
        if [123, 124, 125, 126].contains(event.keyCode) {
            guard let direction = SelectionNudgeDirection(keyCode: event.keyCode) else { return true }
            let nudgeModifiers = SelectionNudgeModifiers(eventFlags: event.modifierFlags)
            let scaleFactor = selectedWindow?.backingScaleFactor ?? window.backingScaleFactor
            guard let adjusted = SelectionNudgePolicy.adjustedRect(
                selectedResult.rect,
                direction: direction,
                modifiers: nudgeModifiers,
                scaleFactor: scaleFactor
            ) else { return true }
            areaSelectionWindow(window, didChangeSelectionRect: adjusted)
            return true
        }
        if event.keyCode == 36, modifiers.isEmpty {
            // Enter follows the visible primary action: plain selections copy,
            // inline annotation matches the checkmark, scrolling starts stitching.
            let action: AreaSelectionAction
            if selectionMode == .recording {
                action = .recordingStart
            } else if hasInlineAnnotationSession {
                action = .capture
            } else if selectionMode == .scrollingCapture {
                action = .scrollingCapture
            } else {
                action = .copy
            }
            commitOrRequest(action, window: window)
            return true
        }
        return false
    }

    /// Single router for annotation keyboard commands. Both the real key event
    /// path and the tests call this, so "the button works but the shortcut
    /// doesn't" cannot slip through.
    @discardableResult
    func handleInlineAnnotationKey(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        editingText: Bool = false
    ) -> Bool {
        guard hasInlineAnnotationSession else { return false }
        if !editingText, keyCode == 6, modifiers == [.command] || modifiers == [.command, .shift] {
            if modifiers == [.command, .shift] {
                inlineAnnotationModel?.redo()
            } else {
                inlineAnnotationModel?.undo()
            }
            return true
        }
        if !editingText, keyCode == 8, modifiers == [.command, .shift] {
            commitInlineAnnotation(as: .copyAndClose)
            return true
        }
        if !editingText, keyCode == 8, modifiers == [.command] || modifiers == [.control] {
            // Snapzy's inline Copy keeps the session alive so the user can keep
            // annotating. Closing is a separate, explicit action.
            copyInlineAnnotationWithoutClosing()
            return true
        }
        if !editingText, modifiers.isEmpty, let tool = Self.toolShortcut(for: keyCode) {
            inlineAnnotationModel?.selectTool(tool)
            return true
        }
        return false
    }

    /// Plain-letter tool shortcuts for the inline HUD (Snapzy parity). They only
    /// fire without modifiers and never while a text field owns the keyboard.
    static func toolShortcut(for keyCode: UInt16) -> SmartAnnotationTool? {
        SmartAnnotationToolShortcuts.tool(forKeyCode: keyCode)
    }

    /// Routes a terminal action through the inline session commit when one is
    /// live, otherwise to the post-selection action pipeline.
    private func commitOrRequest(_ action: AreaSelectionAction, window: AreaSelectionWindow) {
        if hasInlineAnnotationSession {
            commitInlineAnnotation(as: action)
        } else {
            areaSelectionWindow(window, didRequestAction: action)
        }
    }

    func areaSelectionWindowDidRequestDisplayActivation(_ window: AreaSelectionWindow) {
        window.activateKeyboardInputIfNeeded()
    }

    func areaSelectionWindowDidRequestImmediateManualSelection(_: AreaSelectionWindow) {}

    func areaSelectionWindow(_ window: AreaSelectionWindow, manualSelectionBeganAt screenPoint: CGPoint) {
        manualStart = screenPoint
        manualRect = .zero
        window.overlayView.renderManualSelection(screenRect: .zero, currentScreenPoint: screenPoint)
    }

    func areaSelectionWindow(_ window: AreaSelectionWindow, manualSelectionChangedTo screenPoint: CGPoint) {
        guard let manualStart else { return }
        let rect = CGRect(
            x: min(manualStart.x, screenPoint.x),
            y: min(manualStart.y, screenPoint.y),
            width: abs(screenPoint.x - manualStart.x),
            height: abs(screenPoint.y - manualStart.y)
        )
        manualRect = rect
        window.overlayView.renderManualSelection(screenRect: rect, currentScreenPoint: screenPoint)
    }

    func areaSelectionWindow(_ window: AreaSelectionWindow, manualSelectionEndedAt screenPoint: CGPoint) {
        guard let manualStart else {
            complete(nil)
            return
        }
        let rect = CGRect(
            x: min(manualStart.x, screenPoint.x),
            y: min(manualStart.y, screenPoint.y),
            width: abs(screenPoint.x - manualStart.x),
            height: abs(screenPoint.y - manualStart.y)
        )
        guard rect.width >= 2, rect.height >= 2 else {
            complete(nil)
            return
        }
        guard let result = result(for: .rect(rect), in: window) else {
            complete(nil)
            return
        }
        presentSelection(result, in: window)
    }
}
