//
//  AreaSelectionWindow.swift
//  Migrated from Snapzy/Services/Capture/AreaSelectionWindow.swift (window and overlay source).
//
import AppKit
import Foundation
import QuartzCore
import SwiftUI
@MainActor
protocol AreaSelectionWindowDelegate: AnyObject {
  func areaSelectionWindow(_ window: AreaSelectionWindow, didSelectRect rect: CGRect)
  func areaSelectionWindow(_ window: AreaSelectionWindow, didSelectWindow target: WindowCaptureTarget)
  func areaSelectionWindow(_ window: AreaSelectionWindow, didRequestAction action: AreaSelectionAction)
  func areaSelectionWindow(_ window: AreaSelectionWindow, didChangeSelectionRect rect: CGRect)
  func areaSelectionWindowDidCancel(_ window: AreaSelectionWindow)
  func areaSelectionWindowDidBecomeActive(_ window: AreaSelectionWindow)
  func areaSelectionWindow(_ window: AreaSelectionWindow, didReceiveKeyEvent event: NSEvent) -> Bool
  func areaSelectionWindowDidRequestDisplayActivation(_ window: AreaSelectionWindow)
  /// User pressed inside the overlay before the per-display backdrop snapshot arrived. The
  /// controller should enable live-fallback selection for the window's display so the click
  /// is not dropped if the user releases before the snapshot completes.
  func areaSelectionWindowDidRequestImmediateManualSelection(_ window: AreaSelectionWindow)
  func areaSelectionWindow(_ window: AreaSelectionWindow, manualSelectionBeganAt screenPoint: CGPoint)
  func areaSelectionWindow(_ window: AreaSelectionWindow, manualSelectionChangedTo screenPoint: CGPoint)
  func areaSelectionWindow(_ window: AreaSelectionWindow, manualSelectionEndedAt screenPoint: CGPoint)
}

// MARK: - AreaSelectionWindow

/// Full-screen overlay panel for area selection
/// Uses NSPanel with .nonactivatingPanel to prevent background windows from deactivating/blurring
/// Supports pooled mode for instant activation
@MainActor
final class AreaSelectionWindow: NSPanel {
  weak var selectionDelegate: AreaSelectionWindowDelegate?

  let overlayView: AreaSelectionOverlayView
  private let targetScreen: NSScreen
  private var receivesKeyboardInput = false

  #if DEBUG
    private(set) var testPresentationEvents: [String] = []

    override func orderFrontRegardless() {
      testPresentationEvents.append("orderFrontRegardless")
      guard !SmartCaptureToast.isTestHost else { return }
      super.orderFrontRegardless()
    }

    override func makeKeyAndOrderFront(_ sender: Any?) {
      testPresentationEvents.append("makeKeyAndOrderFront")
      guard !SmartCaptureToast.isTestHost else { return }
      super.makeKeyAndOrderFront(sender)
    }

    override func makeKey() {
      testPresentationEvents.append("makeKey")
      guard !SmartCaptureToast.isTestHost else { return }
      super.makeKey()
    }
  #endif

  /// Initialize window for a screen
  /// - Parameters:
  ///   - screen: The screen this window covers
  ///   - pooled: If true, window starts hidden for pool pre-allocation
  init(screen: NSScreen, pooled: Bool = false) {
    targetScreen = screen
    overlayView = AreaSelectionOverlayView(frame: CGRect(origin: .zero, size: screen.frame.size))

    super.init(
      contentRect: screen.frame,
      styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )

    // Configure as non-activating panel to prevent background windows from blurring
    isFloatingPanel = true
    isOpaque = false
    backgroundColor = NSColor(white: 0, alpha: 0.005)
    sharingType = .none
    CaptureChromeWindowRegistry.shared.register(self, reason: "area-selection")
    level = .screenSaver
    ignoresMouseEvents = false
    acceptsMouseMovedEvents = true
    isReleasedWhenClosed = false
    hasShadow = false
    hidesOnDeactivate = false
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
    animationBehavior = .none // Disable window animations for instant appearance
    becomesKeyOnlyIfNeeded = true

    // Lock window movement and resizing
    isMovable = false
    isMovableByWindowBackground = false
    minSize = screen.frame.size
    maxSize = screen.frame.size

    // Set up content view
    contentView = overlayView
    overlayView.delegate = self
    overlayView.keyEventHandler = { [weak self] event in
      guard let self else { return false }
      if overlayView.copyMagnifierColorIfActive(for: event) { return true }
      return selectionDelegate?.areaSelectionWindow(self, didReceiveKeyEvent: event) ?? false
    }

    // Hide the panel from Accessibility so VoiceOver / assistive tech ignore
    // the overlay chrome (kept as hygiene for any future AX-aware capture work).
    setAccessibilityElement(false)
    setAccessibilityHidden(true)
    setAccessibilityRole(.unknown)

    if pooled {
      // Pooled windows start hidden
      orderOut(nil)
    } else {
      // Non-pooled windows show immediately without stealing focus
      orderFrontRegardless()
    }
  }

  @available(*, unavailable)
  required init?(coder _: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  func updateSelectionMode(_ mode: SelectionMode) {
    overlayView.selectionMode = mode
  }

  /// Hides/shows the panel without tearing the session down. Used by the
  /// 刷新截图 command so a fresh capture does not include the overlay itself.
  func setPanelHiddenForRefresh(_ hidden: Bool) {
    if hidden {
      overlayView.clearHelpHint()
      orderOut(nil)
    } else {
      orderFrontRegardless()
      activateKeyboardInputIfNeeded()
    }
  }

  func setLanguage(_ language: AppLanguage) {
    overlayView.setLanguage(language)
  }

  /// Switch between window-event input (default) and live-passthrough input.
  /// Passthrough makes the panel hit-transparent (clear background — fully transparent
  /// pixels are not hit-testable). This is REQUIRED for hover persistence: any hittable
  /// window under the pointer steals pointer ownership from the app beneath, which
  /// synthesizes tracking-exit and dismisses its visible hover UI. Interaction freeze
  /// comes from the event tap consuming every mouse event before delivery; if the tap
  /// is ever disabled by the system, events hit this panel whose handlers are inert in
  /// passthrough mode — the apps beneath never see them either way. The system cursor
  /// is hidden (`CGDisplayHideCursor`, unlocked from this background agent by
  /// `BackgroundCursorControl`) and the crosshair is rendered by the drawn proxy layer,
  /// never by cursor rects — cursor rects would require this panel to be hittable.
  func setLivePassthroughInputEnabled(_ enabled: Bool) {
    ignoresMouseEvents = enabled
    acceptsMouseMovedEvents = !enabled
    backgroundColor = enabled ? .clear : NSColor(white: 0, alpha: 0.005)
    overlayView.setLivePassthroughInputEnabled(enabled)
  }

  override func setFrame(_ frameRect: NSRect, display displayFlag: Bool) {
    minSize = frameRect.size
    maxSize = frameRect.size
    super.setFrame(frameRect, display: displayFlag)
  }

  func setReceivesKeyboardInput(_ receivesKeyboardInput: Bool) {
    self.receivesKeyboardInput = receivesKeyboardInput
  }

  func activateKeyboardInputIfNeeded() {
    guard receivesKeyboardInput else { return }
    // The overlay is already key for the whole drag. Re-ordering the panel on
    // every mouse event makes WindowServer briefly hand input back and forth,
    // which presents as a flashing/jumping selection frame.
    if !isKeyWindow {
      makeKey()
    }
    if firstResponder !== overlayView {
      makeFirstResponder(overlayView)
    }
  }

  var displayID: CGDirectDisplayID? {
    targetScreen.displayID
  }

  // Non-activating: prevent stealing focus from other apps
  override var canBecomeKey: Bool {
    receivesKeyboardInput
  }

  override var canBecomeMain: Bool {
    false
  }
}

// MARK: - AreaSelectionOverlayViewDelegate

extension AreaSelectionWindow: AreaSelectionOverlayViewDelegate {
  func overlayView(_: AreaSelectionOverlayView, didSelectRect rect: CGRect) {
    // Convert from view coordinates to screen coordinates
    let screenRect = convertToScreenCoordinates(rect)
    selectionDelegate?.areaSelectionWindow(self, didSelectRect: screenRect)
  }

  func overlayView(_: AreaSelectionOverlayView, didSelectWindow target: WindowCaptureTarget) {
    selectionDelegate?.areaSelectionWindow(self, didSelectWindow: target)
  }

  func overlayView(_: AreaSelectionOverlayView, didRequestAction action: AreaSelectionAction) {
    selectionDelegate?.areaSelectionWindow(self, didRequestAction: action)
  }

  func overlayView(_: AreaSelectionOverlayView, didChangeSelectionRect rect: CGRect) {
    selectionDelegate?.areaSelectionWindow(self, didChangeSelectionRect: convertToScreenCoordinates(rect))
  }

  func overlayViewDidCancel(_: AreaSelectionOverlayView) {
    selectionDelegate?.areaSelectionWindowDidCancel(self)
  }

  func overlayViewDidRequestDisplayActivation(_: AreaSelectionOverlayView) {
    selectionDelegate?.areaSelectionWindowDidRequestDisplayActivation(self)
  }

  func overlayViewDidRequestImmediateManualSelection(_: AreaSelectionOverlayView) {
    selectionDelegate?.areaSelectionWindowDidRequestImmediateManualSelection(self)
  }

  func overlayView(_: AreaSelectionOverlayView, manualSelectionBeganAt point: CGPoint) {
    selectionDelegate?.areaSelectionWindow(self, manualSelectionBeganAt: convertToScreenPoint(point))
  }

  func overlayView(_: AreaSelectionOverlayView, manualSelectionChangedTo point: CGPoint) {
    selectionDelegate?.areaSelectionWindow(self, manualSelectionChangedTo: convertToScreenPoint(point))
  }

  func overlayView(_: AreaSelectionOverlayView, manualSelectionEndedAt point: CGPoint) {
    selectionDelegate?.areaSelectionWindow(self, manualSelectionEndedAt: convertToScreenPoint(point))
  }

  private func convertToScreenCoordinates(_ rect: CGRect) -> CGRect {
    // Input is in overlay coordinates. Its origin can differ from the
    // window's content origin after AppKit layout (including screen insets).
    convertToScreen(overlayView.convert(rect, to: nil))
  }

  private func convertToScreenPoint(_ point: CGPoint) -> CGPoint {
    convertPoint(toScreen: overlayView.convert(point, to: nil))
  }
}

// MARK: - AreaSelectionOverlayViewDelegate Protocol

@MainActor
protocol AreaSelectionOverlayViewDelegate: AnyObject {
  func overlayView(_ view: AreaSelectionOverlayView, didSelectRect rect: CGRect)
  func overlayView(_ view: AreaSelectionOverlayView, didSelectWindow target: WindowCaptureTarget)
  func overlayView(_ view: AreaSelectionOverlayView, didRequestAction action: AreaSelectionAction)
  func overlayView(_ view: AreaSelectionOverlayView, didChangeSelectionRect rect: CGRect)
  func overlayViewDidCancel(_ view: AreaSelectionOverlayView)
  func overlayViewDidRequestDisplayActivation(_ view: AreaSelectionOverlayView)
  /// Signals that the user pressed inside the overlay before the per-display backdrop snapshot
  /// was ready. The controller should enable live-fallback selection for the overlay's display
  /// so the click is not silently dropped.
  func overlayViewDidRequestImmediateManualSelection(_ view: AreaSelectionOverlayView)
  func overlayView(_ view: AreaSelectionOverlayView, manualSelectionBeganAt point: CGPoint)
  func overlayView(_ view: AreaSelectionOverlayView, manualSelectionChangedTo point: CGPoint)
  func overlayView(_ view: AreaSelectionOverlayView, manualSelectionEndedAt point: CGPoint)
}

// MARK: - AreaSelectionOverlayView

/// The view that handles drawing and mouse interaction
/// Uses CALayer-based rendering for 60fps crosshair movement (Phase 2 optimization)
@MainActor
final class AreaSelectionOverlayView: NSView {
  weak var delegate: AreaSelectionOverlayViewDelegate?
  var keyEventHandler: ((NSEvent) -> Bool)?
  /// Extra text-editing signal for hosts whose inline editor owns text input
  /// without making the overlay's window first responder an `NSTextView`.
  var isTextEditingProvider: (() -> Bool)?
  private(set) var language: AppLanguage = .system
  var screenCapturePermissionProvider: () -> Bool = { CGPreflightScreenCaptureAccess() }
  var selectionMode: SelectionMode = .screenshot {
    didSet {
      needsDisplay = true
      updateModeHint()
    }
  }

  private var interactionMode: AreaSelectionInteractionMode = .manualRegion
  private var allowsApplicationWindowSelection = false
  private var elementTargetResolver: ((CGPoint) -> CGRect?)?

  // MARK: - Selection State

  private var isSelecting = false
  /// True while a non-empty selection rect is on screen (drag in progress with visible area).
  /// The coordinate label stays visible until this flips true, then the dimensions label
  /// owns the size indicator layers — mirroring native macOS / CleanShot X behavior.
  private var hasVisibleSelectionRect = false
  private var pendingSelectionStartPoint: CGPoint?
  private var currentMousePosition: CGPoint = .zero
  /// Set after the drag is released.  PixPin keeps this state alive until an
  /// explicit toolbar action is chosen, instead of immediately tearing down
  /// the capture overlay.
  private var finalizedSelectionRect: CGRect?
  private var finalizedSelectionDrag: FinalizedSelectionDrag?
  private var isShowingSelectionActions = false
  private(set) var isSelectionAdjustmentActive = false
  /// True while the chrome-less iShot-style annotation session covers the
  /// frame: the border/handles/bubble stay visible, the HUD toolbar commits,
  /// and the overlay swallows frame-drag gestures so the canvas stays aligned.
  private(set) var isAnnotationSessionActive = false
  private var embeddedAnnotationView: NSView?
  private var windowSelectionSnapshot: WindowSelectionSnapshot?
  private var windowSelectionLoadState: WindowSelectionLoadState = .ready
  private var pendingWindowSelectionClick: PendingWindowSelectionClick?
  private var isPrimaryMouseDown = false
  private var hasPointerPosition = false
  private var didDeliverWindowSelection = false
  private var isShowingHelpHint = false
  private var helpHintKeyCode: UInt16?
  private var selectionActionHandler: ((AreaSelectionAction) -> Void)?
  private var recordingSelectionConfiguration: RecordingSelectionBarConfiguration?
  private var recordingActionHandler: ((AreaSelectionAction) -> Void)?
  private var annotationSessionModel: SmartAnnotationModel?
  private var annotationSessionCommit: ((AreaSelectionAction) -> Void)?
  /// Exact pixel size of the crop this selection will produce, supplied by the
  /// frozen session. The point size must never be presented as pixels: on a
  /// Retina or mixed-DPI selection they differ.
  private var finalizedPixelSize: CGSize?
  private var hoveredWindowCandidate: WindowSelectionCandidate?
  private var hoveredElementRect: CGRect?
  private var lastElementHoverPoint: CGPoint?
  private var pendingElementHoverWork: DispatchWorkItem?
  private var elementHoverFollowUpDepth = 0
  /// Smart capture presents its panel before the first AX hit-test completes.
  /// Keep the dim layer hidden during that gap; otherwise its nil mask paints
  /// a full-screen dark frame immediately before the target cutout appears.
  private var isAwaitingInitialSmartElementTarget = false
  /// Generation used to invalidate already queued AX hover callbacks. A
  /// cancelled DispatchWorkItem may still be delivered by GCD, so cancellation
  /// alone is not enough when a smart-element drag becomes a manual drag.
  private var elementHoverGeneration: UInt = 0
  /// Smart-element mode keeps the AX hover preview, but once the pointer
  /// moves far enough it must behave like a normal frame drag so F1 can still
  /// draw an arbitrary rectangle.  A small movement threshold keeps a pure
  /// click on the hovered element as a smart-element commit.
  private var smartElementDragStart: CGPoint?
  private var smartElementDragActive = false
  private var smartElementDidDrag = false
  /// Exposed for tests: the last screen-space rect rendered on screen during a
  /// manual/smart drag (`renderManualSelection`). `nil` when the latest
  /// render carried no visible frame.
  private(set) var lastRenderedManualSelectionRect: CGRect?
  private static let smartElementDragThreshold: CGFloat = 3
  private var retainedMenuBarPopoverCaptures: [CGWindowID: ImmediateMenuBarPopoverCapture] = [:]
  private var retainedMenuBarPopoverWindowIDsStillOnScreen = Set<CGWindowID>()

  // MARK: - CALayer-based Rendering (Phase 2 Optimization)

  private var snapshotLayer: CALayer!
  private var retainedMenuBarPopoverLayers: [CGWindowID: CALayer] = [:]
  var dimLayer: CALayer!
  var insideSelectionOverlayLayer: CAShapeLayer!
  private var showSelectionAreaOverlay = true
  private var backdropPixelDataArray: [UInt8]?
  private var backdropWidth = 0
  private var backdropHeight = 0
  private var backdropScale: CGFloat = 1.0
  private var insideOverlayIsDark = true
  /// Throttles the "no luma pixel data" warning to once per selection (see `updateInsideOverlayAppearance`).
  private var didLogMissingLumaData = false

  // MARK: - Magnifying Glass Zoom (Pixel-level zoom)

  private let magnifier = AreaSelectionMagnifier()
  private var currentBackdropImage: CGImage?
  /// A display frame can finish capturing while the user is already dragging.
  /// Swapping a full-screen layer in that event window makes WindowServer
  /// repaint underneath the pointer and produces a visible selection flash.
  /// Keep the newest frame until the gesture has ended, then install it with
  /// the stable post-selection state.
  private var pendingBackdrop: AreaSelectionBackdrop?

  private lazy var reusableDimMaskLayer: CAShapeLayer = {
    let layer = CAShapeLayer()
    layer.fillRule = .evenOdd
    return layer
  }()

  private var reusableCrosshairPath = CGMutablePath()
  private var horizontalCrosshairLayer: CAShapeLayer!
  private var verticalCrosshairLayer: CAShapeLayer!
  private var selectionBorderLayer: CAShapeLayer!
  private var selectionHandleLayers: [CAShapeLayer] = []
  private var crosshairIndicatorLayer: CAShapeLayer!
  /// Drawn replacement for the system cursor in live-passthrough sessions (the legacy
  /// cursor image is drawn at the pointer — pixel-parity with the window-event path's
  /// `NSCursor`; the system cursor itself stays where it is, since no public API can
  /// hide it from a background agent — see `LivePassthroughCursorHider`).
  private var cursorProxyLayer: CALayer!
  /// Source image currently assigned to `cursorProxyLayer.contents`. Assigning an
  /// NSImage forces Core Animation to re-render it into a texture, so the per-tick
  /// hover update only re-assigns when the cursor image actually changes (identity)
  /// and otherwise moves the layer via `frame` alone.
  private var cursorProxySourceImage: NSImage?
  private var sizeIndicatorBackgroundLayer: CALayer!
  private var sizeIndicatorTextLayer: CATextLayer!
  private var lastSizeIndicatorText: String?
  private var lastSizeIndicatorTextSize: CGSize = .zero
  private var modeHintBackgroundLayer: CALayer!
  private var modeHintTextLayer: CATextLayer!
  private var selectionDimensionBackgroundLayer: CALayer!
  private var selectionDimensionTextLayer: CATextLayer!
  private var selectionActionBar: AreaSelectionActionBar?
  private var selectionActionRail: AreaSelectionActionBar?
  private var recordingSelectionActionBar: NSView?
  /// User drag from the tool deck's grip, stored relative to the automatic
  /// placement so layout changes (the options row expanding, model updates)
  /// cannot snap the deck back over the screenshot.
  private var actionBarDragOffset = CGSize.zero

  private enum SelectionHandle: CaseIterable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left
  }

  private enum FinalizedSelectionDrag {
    case move(startPoint: CGPoint, originalRect: CGRect)
    case resize(handle: SelectionHandle, startPoint: CGPoint, originalRect: CGRect)
  }

  private struct PendingWindowSelectionClick {
    let localPoint: CGPoint
    let screenPoint: CGPoint
  }

  // Appearance constants
  private let dimColor = NSColor.black.withAlphaComponent(0.4)
  private let crosshairColor = NSColor.white.withAlphaComponent(0.6)
  private let selectionBorderColor = NSColor.white
  private let selectionBorderWidth: CGFloat = 2.0
  private let crosshairIndicatorSize: CGFloat = 10.0
  private let crosshairIndicatorLineWidth: CGFloat = 1.5
  private let crosshairIndicatorCenterRadius: CGFloat = 6.0
  private let overlayFont = NSFont.systemFont(ofSize: 12, weight: .medium)
  private var selectionEnabled = true
  /// Live-passthrough sessions drive the selection gesture from the capture event tap;
  /// the view's own mouse handlers stay inert (the panel gets no events anyway). The dim
  /// layer starts hidden here; the controller drives its visibility afterwards via
  /// `setLivePassthroughDimHidden(_:)`.
  private var isLivePassthroughInput = false
  /// Set once the event tap has delivered a real pointer position. While a passthrough
  /// session runs, the tap consumes every mouse move, so `NSEvent.mouseLocation` stays
  /// frozen at the session-start position — code that needs the pointer must read the
  /// tap-tracked `currentMousePosition` instead of the stale system location.
  private var hasLivePassthroughPointerPosition = false

  /// Disabled animations for instant layer updates
  private var disabledActions: [String: CAAction] {
    [
      "position": NSNull(),
      "bounds": NSNull(),
      "path": NSNull(),
      "hidden": NSNull(),
      "opacity": NSNull(),
      "backgroundColor": NSNull(),
      "frame": NSNull(),
      "contents": NSNull(),
      "contentsScale": NSNull(),
    ]
  }

  // MARK: - Initialization

  override init(frame: CGRect) {
    super.init(frame: frame)
    wantsLayer = true
    setupLayers()
    setupTrackingArea()
    configureAccessibilityInvisibility()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    wantsLayer = true
    setupLayers()
    setupTrackingArea()
    configureAccessibilityInvisibility()
  }

  private func configureAccessibilityInvisibility() {
    setAccessibilityElement(false)
    setAccessibilityHidden(true)
    setAccessibilityRole(.unknown)
  }

  // MARK: - Layer Setup

  private func setupLayers() {
    guard let rootLayer = layer else { return }

    CATransaction.begin()
    CATransaction.setDisableActions(true)

    snapshotLayer = CALayer()
    snapshotLayer.frame = bounds
    snapshotLayer.contentsGravity = .resize
    snapshotLayer.actions = disabledActions
    snapshotLayer.isHidden = true
    rootLayer.addSublayer(snapshotLayer)

    // Local retained popover images sit above any full-display backdrop but below the dim
    // layer, so the existing application-window cutout makes them look like live content.
    // They remain absent while the matching WindowServer window is still on screen.

    // Dim overlay layer (full screen semi-transparent)
    dimLayer = CALayer()
    dimLayer.backgroundColor = dimColor.cgColor
    dimLayer.frame = bounds
    dimLayer.actions = disabledActions
    rootLayer.addSublayer(dimLayer)

    // Inside selection dark overlay layer (when backdrop overlay is disabled)
    insideSelectionOverlayLayer = CAShapeLayer()
    insideSelectionOverlayLayer.fillColor = NSColor.black.withAlphaComponent(0.12).cgColor
    insideSelectionOverlayLayer.strokeColor = NSColor.black.withAlphaComponent(0.3).cgColor
    insideSelectionOverlayLayer.lineWidth = 4.0
    insideSelectionOverlayLayer.isHidden = true
    insideSelectionOverlayLayer.actions = disabledActions
    rootLayer.addSublayer(insideSelectionOverlayLayer)

    // Horizontal crosshair line (hidden - using compact indicator instead)
    horizontalCrosshairLayer = CAShapeLayer()
    horizontalCrosshairLayer.strokeColor = crosshairColor.cgColor
    horizontalCrosshairLayer.lineWidth = 1.0
    horizontalCrosshairLayer.isHidden = true
    horizontalCrosshairLayer.actions = disabledActions
    rootLayer.addSublayer(horizontalCrosshairLayer)

    // Vertical crosshair line (hidden - using compact indicator instead)
    verticalCrosshairLayer = CAShapeLayer()
    verticalCrosshairLayer.strokeColor = crosshairColor.cgColor
    verticalCrosshairLayer.lineWidth = 1.0
    verticalCrosshairLayer.isHidden = true
    verticalCrosshairLayer.actions = disabledActions
    rootLayer.addSublayer(verticalCrosshairLayer)

    // Selection border layer
    selectionBorderLayer = CAShapeLayer()
    selectionBorderLayer.strokeColor = selectionBorderColor.cgColor
    selectionBorderLayer.fillColor = nil
    selectionBorderLayer.lineWidth = selectionBorderWidth
    selectionBorderLayer.isHidden = true
    selectionBorderLayer.actions = disabledActions
    rootLayer.addSublayer(selectionBorderLayer)

    // Eight blue resize handles match the post-selection state used by
    // PixPin.  They are layer-backed so moving the selection never causes a
    // full-screen view redraw.
    selectionHandleLayers = SelectionHandle.allCases.map { _ in
      let handle = CAShapeLayer()
      handle.fillColor = NSColor.systemBlue.cgColor
      handle.strokeColor = NSColor.white.cgColor
      handle.lineWidth = 2
      handle.isHidden = true
      handle.actions = disabledActions
      handle.zPosition = 20
      rootLayer.addSublayer(handle)
      return handle
    }

    // Crosshair indicator at mouse position (like CleanShot X)
    crosshairIndicatorLayer = CAShapeLayer()
    crosshairIndicatorLayer.strokeColor = NSColor.white.cgColor
    crosshairIndicatorLayer.fillColor = nil
    crosshairIndicatorLayer.lineWidth = crosshairIndicatorLineWidth
    crosshairIndicatorLayer.lineCap = .round
    crosshairIndicatorLayer.actions = disabledActions
    configureShadow(
      for: crosshairIndicatorLayer,
      color: .black,
      offset: .zero,
      radius: 2,
      opacity: 0.5
    )
    rootLayer.addSublayer(crosshairIndicatorLayer)

    // Drawn cursor proxy (live passthrough only; see `updateCursorProxy`). Starts hidden;
    // positioned at the pointer on every hover/drag update.
    cursorProxyLayer = CALayer()
    cursorProxyLayer.actions = disabledActions
    cursorProxyLayer.isHidden = true
    rootLayer.addSublayer(cursorProxyLayer)

    sizeIndicatorBackgroundLayer = CALayer()
    sizeIndicatorBackgroundLayer.backgroundColor = CoordinateBubbleStyle.backgroundColor.cgColor
    sizeIndicatorBackgroundLayer.cornerRadius = CoordinateBubbleStyle.cornerRadius
    sizeIndicatorBackgroundLayer.actions = disabledActions
    sizeIndicatorBackgroundLayer.isHidden = true
    // The magnifier's own layers are added lazily, well after this one, and would otherwise
    // stack on top of (and fully hide) this indicator whenever the two overlap on screen —
    // easy to hit, since the magnifier grew considerably and now near screen edges/corners
    // (exactly where users lean on this indicator most) it can flip to the same side as this
    // label. Pin both indicator layers above the magnifier's default z-position (0).
    sizeIndicatorBackgroundLayer.zPosition = 10
    rootLayer.addSublayer(sizeIndicatorBackgroundLayer)

    sizeIndicatorTextLayer = CATextLayer()
    configureOverlayTextLayer(sizeIndicatorTextLayer)
    sizeIndicatorTextLayer.font = coordinateIndicatorFont as CTFont
    sizeIndicatorTextLayer.fontSize = coordinateIndicatorFont.pointSize
    sizeIndicatorTextLayer.foregroundColor = CoordinateBubbleStyle.textColor.cgColor
    configureShadow(
      for: sizeIndicatorTextLayer,
      color: CoordinateBubbleStyle.shadowColor,
      offset: CoordinateBubbleStyle.shadowOffset,
      radius: CoordinateBubbleStyle.shadowRadius,
      opacity: CoordinateBubbleStyle.shadowOpacity
    )
    sizeIndicatorTextLayer.zPosition = 10
    rootLayer.addSublayer(sizeIndicatorTextLayer)

    modeHintBackgroundLayer = CALayer()
    modeHintBackgroundLayer.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
    modeHintBackgroundLayer.cornerRadius = 8
    modeHintBackgroundLayer.actions = disabledActions
    modeHintBackgroundLayer.isHidden = true
    rootLayer.addSublayer(modeHintBackgroundLayer)

    modeHintTextLayer = CATextLayer()
    configureOverlayTextLayer(modeHintTextLayer)
    rootLayer.addSublayer(modeHintTextLayer)

    selectionDimensionBackgroundLayer = CALayer()
    selectionDimensionBackgroundLayer.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
    selectionDimensionBackgroundLayer.cornerRadius = 16
    selectionDimensionBackgroundLayer.actions = disabledActions
    selectionDimensionBackgroundLayer.isHidden = true
    selectionDimensionBackgroundLayer.zPosition = 21
    rootLayer.addSublayer(selectionDimensionBackgroundLayer)

    selectionDimensionTextLayer = CATextLayer()
    configureOverlayTextLayer(selectionDimensionTextLayer)
    selectionDimensionTextLayer.font = NSFont.systemFont(ofSize: 15, weight: .semibold) as CTFont
    selectionDimensionTextLayer.fontSize = 15
    selectionDimensionTextLayer.alignmentMode = .center
    selectionDimensionTextLayer.zPosition = 22
    rootLayer.addSublayer(selectionDimensionTextLayer)

    CATransaction.commit()
  }

  // MARK: - Tracking Area

  private func setupTrackingArea() {
    let trackingArea = NSTrackingArea(
      rect: bounds,
      options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect, .cursorUpdate],
      owner: self,
      userInfo: nil
    )
    addTrackingArea(trackingArea)
  }

  // MARK: - Cursor

  override func cursorUpdate(with _: NSEvent) {
    guard !isLivePassthroughInput else { return }
    applyActiveCursor()
  }

  override func mouseEntered(with event: NSEvent) {
    guard !isLivePassthroughInput else { return }
    // The controller has already made the panel key before showing the
    // selection UI. Re-activating it while the shortcut's first pointer event
    // is arriving races WindowServer and makes an immediate drag flash.
    // Post-selection dragging may legitimately need to reclaim key status.
    if isShowingSelectionActions {
      delegate?.overlayViewDidRequestDisplayActivation(self)
    }
    applyActiveCursor()
    let point = convert(event.locationInWindow, from: nil)
    currentMousePosition = point
    updateCoordinateIndicator(at: point)
    if selectionEnabled, !isSelecting {
      switch interactionMode {
      case .manualRegion:
        updateCrosshairLayers()
        updateMagnifier(at: point)
      case .smartElement:
        updateElementHover(at: point)
      case .applicationWindow:
        updateWindowHover(at: point)
      }
    }
  }

  override func mouseExited(with _: NSEvent) {
    guard !isLivePassthroughInput else { return }
    cursorSetEffect(.arrow)
    hideSizeIndicator()
    hideMagnifier()
  }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: activeCursor)
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    for area in trackingAreas {
      removeTrackingArea(area)
    }
    setupTrackingArea()
  }

  private func refreshActiveCursor() {
    window?.invalidateCursorRects(for: self)
    applyActiveCursor()
  }

  func refreshCursor() {
    refreshActiveCursor()
    initializeCrosshairAtCurrentMousePosition()
    updateCoordinateIndicator(at: currentMousePosition)
  }

  /// Re-assert the crosshair while a manual drag is in progress. On a nonactivating panel the
  /// system can reset the cursor to the default arrow mid-drag (e.g. a background screen-composition
  /// capture); the panel never becomes key, so AppKit's cursor-rect machinery does not self-heal it.
  /// The selection drag monitors call this on every drag update to keep the crosshair sticky.
  func reassertCursorDuringDrag() {
    guard isManualSelectionInProgress else { return }
    applyActiveCursor()
  }

  /// Effect seam for the real-cursor set in `applyActiveCursor()` — production applies
  /// the cursor to the system, tests record it. Mirrors the injectable-effect pattern
  /// of `LivePassthroughCursorHider` / `BackgroundCursorControl`.
  var cursorSetEffect: (NSCursor) -> Void = { cursor in
    guard !SmartCaptureToast.isTestHost else { return }
    cursor.set()
  }

  /// Apply the mode's cursor image to the *real* system cursor — but never during live
  /// passthrough. There the real cursor is hidden and the crosshair is drawn by
  /// `cursorProxyLayer`, so setting the real cursor is pointless; and now that
  /// `BackgroundCursorControl` makes background cursor changes stick, doing so would leak
  /// the crosshair image onto the system cursor after the session ends (e.g. onto the Quick
  /// Access card). The window-event fallback path still sets the cursor normally.
  ///
  /// Also never while the overlay is off screen: its `.activeAlways` + `.mouseMoved`
  /// tracking area keeps delivering `mouseMoved`/`cursorUpdate` to this view after the
  /// session ends and the window is ordered out (`isVisible == false`), and the passthrough
  /// flag is already cleared by `resetPooledWindows()` at that point — so without this
  /// guard every stray event re-applies the crosshair and leaks it onto whatever the
  /// pointer hovers next (observed over the Quick Access card).
  private func applyActiveCursor() {
    guard !isLivePassthroughInput else { return }
    guard window?.isVisible ?? true else { return }
    cursorSetEffect(activeCursor)
  }

  // MARK: - Public Methods

  /// Reset selection state for window pool reuse
  func resetSelection() {
    selectionEnabled = true
    isSelecting = false
    hasVisibleSelectionRect = false
    pendingSelectionStartPoint = nil
    pendingWindowSelectionClick = nil
    isPrimaryMouseDown = false
    didDeliverWindowSelection = false
    isShowingHelpHint = false
    helpHintKeyCode = nil
    pendingBackdrop = nil
    finalizedSelectionRect = nil
    finalizedPixelSize = nil
    finalizedSelectionDrag = nil
    isShowingSelectionActions = false
    isSelectionAdjustmentActive = false
    removeEmbeddedAnnotationEditor()
    hoveredWindowCandidate = nil
    hoveredElementRect = nil
    invalidatePendingElementHoverWork()
    lastElementHoverPoint = nil
    elementHoverFollowUpDepth = 0
    isAwaitingInitialSmartElementTarget = interactionMode == .smartElement
    smartElementDragStart = nil
    smartElementDragActive = false
    smartElementDidDrag = false
    removeSelectionActionBars()

    // Initialize crosshair at current mouse position immediately
    if selectionEnabled {
      initializeCrosshairAtCurrentMousePosition()
    } else {
      currentMousePosition = .zero
    }

    // Rebuild tracking areas for current bounds (prevents stale hit-testing)
    updateTrackingAreas()

    CATransaction.begin()
    CATransaction.setDisableActions(true)

    // Keep crosshair layers hidden (using indicator instead)
    horizontalCrosshairLayer.isHidden = true
    verticalCrosshairLayer.isHidden = true
    selectionBorderLayer.isHidden = true
    selectionBorderLayer.strokeColor = selectionBorderColor.cgColor
    for handle in selectionHandleLayers {
      handle.isHidden = true
    }
    selectionDimensionBackgroundLayer.isHidden = true
    selectionDimensionTextLayer.isHidden = true
    crosshairIndicatorLayer.isHidden = true
    cursorProxyLayer.isHidden = true
    updateCoordinateIndicator(at: currentMousePosition)
    showSelectionAreaOverlay = UserDefaults.standard
      .object(forKey: PreferencesKeys.screenshotShowSelectionAreaOverlay) as? Bool ?? true
    magnifier.reverseZoomDirection = UserDefaults.standard
      .object(forKey: PreferencesKeys.screenshotReverseMagnifierZoomDirection) as? Bool ?? false
    dimLayer.backgroundColor = showSelectionAreaOverlay ? dimColor.cgColor : nil
    dimLayer.mask = nil
    dimLayer.frame = bounds
    dimLayer.isHidden = isLivePassthroughInput || isAwaitingInitialSmartElementTarget
    insideSelectionOverlayLayer.isHidden = true
    insideOverlayIsDark = true
    didLogMissingLumaData = false

    CATransaction.commit()
    refreshCursor()

    // Update interaction state immediately
    if selectionEnabled {
      refreshInteractionState()
      refreshActiveCursor()
    }

    updateModeHint()
  }

  /// Switch between window-event input (default) and live-passthrough input.
  /// In passthrough mode the dim layer starts hidden — the controller drives its
  /// visibility afterwards via `setLivePassthroughDimHidden(_:)`.
  func setLivePassthroughInputEnabled(_ enabled: Bool) {
    isLivePassthroughInput = enabled
    dimLayer.isHidden = enabled
    if !enabled {
      hasLivePassthroughPointerPosition = false
      hideCursorProxy()
    }
  }

  /// Set dim layer visibility in a live-passthrough session. Driven by the controller's
  /// `updateLivePassthroughDimVisibility()` — in manual mode visible from session start when
  /// the selection-area-overlay preference is on (otherwise revealed by the first drag),
  /// always visible in window-selection mode (mirroring the legacy window-event appearance).
  /// No-op outside passthrough mode.
  func setLivePassthroughDimHidden(_ hidden: Bool) {
    guard isLivePassthroughInput else { return }
    dimLayer.isHidden = hidden
  }

  func setSelectionEnabled(_ enabled: Bool) {
    let wasSelectionEnabled = selectionEnabled
    selectionEnabled = enabled
    if enabled, !wasSelectionEnabled {
      initializeCrosshairAtCurrentMousePosition()
      refreshInteractionState()
    } else if !enabled {
      isSelecting = false
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      crosshairIndicatorLayer.isHidden = true
      selectionBorderLayer.isHidden = true
      insideSelectionOverlayLayer.isHidden = true
      dimLayer.mask = nil
      CATransaction.commit()
    }
    refreshActiveCursor()
  }

  /// Switches the overlay from the drag state to PixPin's post-selection
  /// state.  The backdrop and dim mask stay in place, while the crosshair and
  /// magnifier are replaced by a blue border, resize handles and action bars.
  /// A backdrop that arrives after the drag is kept pending until this result
  /// state is dismissed, so the full-display layer never swaps underneath a
  /// visible selection result.
  func showSelectionResult(
    screenRect: CGRect,
    pixelSize: CGSize? = nil,
    showsActions: Bool,
    actionHandler: @escaping (AreaSelectionAction) -> Void
  ) {
    removeEmbeddedAnnotationEditor()
    invalidatePendingElementHoverWork()
    hoveredElementRect = nil
    isSelecting = false
    selectionEnabled = false
    isShowingSelectionActions = true
    isSelectionAdjustmentActive = false
    finalizedSelectionDrag = nil
    finalizedSelectionRect = convertToLocalRect(screenRect).intersection(bounds)
    finalizedPixelSize = pixelSize
    actionBarDragOffset = .zero
    pendingSelectionStartPoint = nil
    pendingWindowSelectionClick = nil
    hideMagnifier()
    hideSizeIndicator()
    crosshairIndicatorLayer.isHidden = true
    horizontalCrosshairLayer.isHidden = true
    verticalCrosshairLayer.isHidden = true
    updateFinalizedSelectionVisuals()

    if showsActions {
      installSelectionActionBars(actionHandler: actionHandler)
    } else {
      removeSelectionActionBars()
    }
    refreshActiveCursor()
    updateModeHint()
  }

  /// Switches the overlay into the recording-ready state. The frozen display,
  /// dim mask, selection frame, resize handles, and dimension badge remain
  /// visible while the recording-specific pill is anchored to the selection.
  func showRecordingSelectionResult(
    screenRect: CGRect,
    pixelSize: CGSize? = nil,
    configuration: RecordingSelectionBarConfiguration,
    actionHandler: @escaping (AreaSelectionAction) -> Void
  ) {
    removeEmbeddedAnnotationEditor()
    invalidatePendingElementHoverWork()
    hoveredElementRect = nil
    isSelecting = false
    selectionEnabled = false
    isShowingSelectionActions = true
    isSelectionAdjustmentActive = false
    finalizedSelectionDrag = nil
    finalizedSelectionRect = convertToLocalRect(screenRect).intersection(bounds)
    finalizedPixelSize = pixelSize
    pendingSelectionStartPoint = nil
    hideMagnifier()
    hideSizeIndicator()
    crosshairIndicatorLayer.isHidden = true
    horizontalCrosshairLayer.isHidden = true
    verticalCrosshairLayer.isHidden = true
    updateFinalizedSelectionVisuals()

    removeSelectionActionBars()
    installRecordingSelectionBar(configuration: configuration, actionHandler: actionHandler)
    if configuration.windowOnly { selectionHandleLayers.forEach { $0.isHidden = true } }
    refreshActiveCursor()
  }

  /// Updates the selected frame while it is being moved/resized.  This is
  /// intentionally separate from `showSelectionResult` so the active drag is
  /// not reset when the coordinator broadcasts the new rect to every display.
  func updateSelectionResult(screenRect: CGRect, pixelSize: CGSize? = nil) {
    guard isShowingSelectionActions else { return }
    finalizedSelectionRect = convertToLocalRect(screenRect).intersection(bounds)
    finalizedPixelSize = pixelSize
    updateFinalizedSelectionVisuals()
    positionSelectionActionBars()
  }

  /// Recomputes only the dimension badge once the frozen snapshot (or a
  /// refreshed snapshot) can predict the committed pixel size. The backdrop
  /// itself is left untouched so the result frame never flashes.
  func updateFinalizedPixelSize(_ pixelSize: CGSize?) {
    guard isShowingSelectionActions else { return }
    finalizedPixelSize = pixelSize
    updateFinalizedSelectionVisuals()
  }

  /// Activates the explicit "调整选区" command.  Resize handles already use
  /// the same drag path, but keeping an explicit state makes the command
  /// functional and gives the user immediate visual feedback.
  func beginSelectionAdjustment() {
    guard isShowingSelectionActions, finalizedSelectionRect != nil else { return }
    isSelectionAdjustmentActive = true
    selectionEnabled = true
    updateFinalizedSelectionVisuals()
    refreshActiveCursor()
  }

  /// Adds a SwiftUI editor as a child of this full-screen overlay.  In the
  /// iShot-style in-place flow (`showsToolbar: false`) the canvas sits exactly
  /// over the selected frame while the blue border, handles, coordinate bubble
  /// and the bottom HUD toolbar stay visible — the toolbar owns the tool and
  /// style controls and the commit buttons.
  func showEmbeddedAnnotationEditor(
    _ editorView: NSView,
    screenRect: CGRect,
    toolbarPlacement: SmartAnnotationToolbarPlacement = .above,
    showsToolbar: Bool = true
  ) {
    guard finalizedSelectionRect != nil else { return }
    isSelecting = false
    selectionEnabled = false
    isShowingSelectionActions = false
    isSelectionAdjustmentActive = false
    finalizedSelectionRect = convertToLocalRect(screenRect).intersection(bounds)
    finalizedSelectionDrag = nil
    pendingSelectionStartPoint = nil
    hideMagnifier()
    hideSizeIndicator()

    if showsToolbar {
      // Legacy chrome: the editor carries its own toolbar, so the frame
      // visuals and the HUD toolbar get out of the way.
      removeSelectionActionBars()
      selectionBorderLayer.isHidden = true
      for handle in selectionHandleLayers { handle.isHidden = true }
      selectionDimensionBackgroundLayer.isHidden = true
      selectionDimensionTextLayer.isHidden = true
    } else {
      updateFinalizedSelectionVisuals()
    }

    removeEmbeddedAnnotationEditor()
    if let hostingView = editorView as? NSHostingView<SmartAnnotationEditor> {
      setLanguage(hostingView.rootView.language)
    }
    if !showsToolbar {
      // Set after the removal above, which clears the flag as a side effect.
      isAnnotationSessionActive = true
    }
    let selectionFrame = finalizedSelectionRect ?? .zero
    editorView.autoresizingMask = []
    editorView.wantsLayer = true
    editorView.layer?.cornerRadius = 0
    editorView.layer?.masksToBounds = false
    embeddedAnnotationView = editorView
    addSubview(editorView, positioned: .above, relativeTo: nil)
    // The editor is a full-selection canvas and was added last, so AppKit's
    // hit-testing put it above the HUD cards even though their layers had a
    // higher zPosition. Dragging the deck inside the selection then landed on
    // the canvas instead of the grip. Re-raise the cards after every editor
    // installation; layer order alone is not hit-test order.
    bringSelectionActionBarsToFront()
    editorView.frame = selectionFrame
    editorView.layoutSubtreeIfNeeded()

    if showsToolbar {
      let fittingSize = editorView.fittingSize
      let desiredWidth = max(
        selectionFrame.width,
        max(0, fittingSize.width),
        SmartAnnotationEditor.embeddedToolbarMinimumWidth
      )
      // Compact hosts (320pt cards/pins) cannot fit a fixed minimum width
      // plus side margins; keep the editor inside the overlay so its toolbar
      // remains clickable instead of extending past the window edge.
      let availableWidth = bounds.width > 0 ? bounds.width : desiredWidth
      let editorWidth = min(desiredWidth, max(availableWidth, selectionFrame.width))
      let editorHeight = max(
        selectionFrame.height + SmartAnnotationEditor.embeddedToolbarExtent,
        max(0, fittingSize.height)
      )
      let horizontalMargin: CGFloat = bounds.width >= editorWidth + 16 ? 8 : 0
      let editorX = max(
        horizontalMargin,
        min(
          bounds.width - editorWidth - horizontalMargin,
          selectionFrame.midX - editorWidth / 2
        )
      )
      if let hostingView = editorView as? NSHostingView<SmartAnnotationEditor> {
        var rootView = hostingView.rootView
        if rootView.embeddedCanvasSize != nil {
          let centeredCanvasX = editorX + (editorWidth - selectionFrame.width) / 2
          rootView.embeddedCanvasHorizontalOffset = selectionFrame.minX - centeredCanvasX
          hostingView.rootView = rootView
          editorView.layoutSubtreeIfNeeded()
        }
      }
      let editorY: CGFloat = switch toolbarPlacement {
      case .above:
        selectionFrame.minY
      case .below:
        selectionFrame.maxY - editorHeight
      }
      editorView.frame = CGRect(
        x: editorX,
        y: editorY,
        width: editorWidth,
        height: editorHeight
      )
    } else {
      // Chrome-less: keep the editor in the selection's unified global
      // coordinate space. On a cross-display selection the window clips this
      // frame to its own bounds, so the visible slice still matches the full
      // canvas instead of being squeezed into the per-display intersection.
      let fullLocalSelectionFrame = convertToLocalRect(screenRect)
      if let hostingView = editorView as? NSHostingView<SmartAnnotationEditor> {
        var rootView = hostingView.rootView
        rootView.embeddedCanvasHorizontalOffset = 0
        hostingView.rootView = rootView
      }
      editorView.frame = fullLocalSelectionFrame
      editorView.layoutSubtreeIfNeeded()
    }
    refreshActiveCursor()
    updateModeHint()
  }

  /// Hands the live annotation model to the tool deck and the side action
  /// column so their controls switch tools and commit the same session.
  func attachAnnotationSession(
    model: SmartAnnotationModel,
    commit: @escaping (AreaSelectionAction) -> Void
  ) {
    annotationSessionModel = model
    annotationSessionCommit = commit
    let binding = AreaSelectionActionBar.AnnotationBinding(
      model: model,
      language: language,
      commit: commit
    )
    selectionActionBar?.bindAnnotationSession(binding)
    selectionActionRail?.bindAnnotationSession(binding)
    bringSelectionActionBarsToFront()
    positionSelectionActionBars()
  }

  private func bringSelectionActionBarsToFront() {
    if let selectionActionRail {
      addSubview(selectionActionRail, positioned: .above, relativeTo: nil)
    }
    if let selectionActionBar {
      addSubview(selectionActionBar, positioned: .above, relativeTo: nil)
    }
  }

  /// Mirrors the output-style toggle state into the action column's 「更多」
  /// menu (圆角截图 / 阴影或边框), which now hosts the former side-bar toggles.
  func syncOutputStyleToggles(roundedCorners: Bool, shadow: Bool) {
    selectionActionRail?.outputStyleState = (roundedCorners, shadow)
  }

  func hideSelectionResult() {
    guard isShowingSelectionActions || finalizedSelectionRect != nil else { return }
    isShowingSelectionActions = false
    selectionEnabled = true
    isSelectionAdjustmentActive = false
    finalizedSelectionRect = nil
    finalizedPixelSize = nil
    finalizedSelectionDrag = nil
    removeEmbeddedAnnotationEditor()
    removeSelectionActionBars()
    for handle in selectionHandleLayers {
      handle.isHidden = true
    }
    selectionDimensionBackgroundLayer.isHidden = true
    selectionDimensionTextLayer.isHidden = true
    selectionBorderLayer.strokeColor = selectionBorderColor.cgColor
    selectionBorderLayer.isHidden = true
    dimLayer.mask = nil
    insideSelectionOverlayLayer.isHidden = true
    // A backdrop that arrived while the result toolbar was visible must not
    // be installed from `applyBackdrop` in that visible state: swapping a
    // full-display layer behind the toolbar causes the shortcut-start flash.
    // The next selection is a stable point at which the frozen frame can be
    // installed before interaction resumes.
    installPendingBackdropIfPossible()
    refreshInteractionState()
    refreshActiveCursor()
    updateModeHint()
  }

  private func installPendingBackdropIfPossible() {
    guard !isSelecting,
          finalizedSelectionDrag == nil,
          !isShowingSelectionActions,
          let pendingBackdrop else { return }
    self.pendingBackdrop = nil
    installBackdrop(pendingBackdrop)
  }

  private func removeSelectionActionBars() {
    removeSelectionActionBarViews()
    recordingSelectionActionBar?.removeFromSuperview()
    recordingSelectionActionBar = nil
    selectionActionHandler = nil
    recordingSelectionConfiguration = nil
    recordingActionHandler = nil
    actionBarDragOffset = .zero
  }

  private func removeSelectionActionBarViews() {
    selectionActionBar?.bindAnnotationSession(nil)
    selectionActionBar?.removeFromSuperview()
    selectionActionRail?.bindAnnotationSession(nil)
    selectionActionRail?.removeFromSuperview()
    selectionActionBar = nil
    selectionActionRail = nil
  }

  private func installSelectionActionBars(actionHandler: @escaping (AreaSelectionAction) -> Void) {
    removeSelectionActionBarViews()
    selectionActionHandler = actionHandler

    let actionBar = AreaSelectionActionBar(mode: .tools, language: language, onAction: actionHandler)
    actionBar.layoutDidChange = { [weak self] in
      self?.positionSelectionActionBars()
    }
    actionBar.onMoveToolbar = { [weak self] delta in
      self?.moveSelectionActionBar(by: delta)
    }
    actionBar.layer?.zPosition = 100
    selectionActionBar = actionBar
    addSubview(actionBar)

    let actionRail = AreaSelectionActionBar(
      mode: .actions, language: language, scrolling: selectionMode == .scrollingCapture,
      onAction: actionHandler
    )
    actionRail.layoutDidChange = { [weak self] in
      self?.positionSelectionActionBars()
    }
    actionRail.layer?.zPosition = 100
    selectionActionRail = actionRail
    addSubview(actionRail)

    if let model = annotationSessionModel, let commit = annotationSessionCommit {
      let binding = AreaSelectionActionBar.AnnotationBinding(
        model: model,
        language: language,
        commit: commit
      )
      actionBar.bindAnnotationSession(binding)
      actionRail.bindAnnotationSession(binding)
    }
    positionSelectionActionBars()
  }

  private func installRecordingSelectionBar(
    configuration: RecordingSelectionBarConfiguration,
    actionHandler: @escaping (AreaSelectionAction) -> Void
  ) {
    recordingSelectionConfiguration = configuration
    recordingActionHandler = actionHandler
    recordingSelectionActionBar?.removeFromSuperview()
    let actionBar = NSHostingView(
      rootView: RecordingSelectionActionBarView(
        configuration: configuration,
        onAction: actionHandler
      )
    )
    actionBar.frame = CGRect(
      origin: .zero,
      size: RecordingSelectionActionBarView.preferredSize
    )
    actionBar.wantsLayer = true
    actionBar.layer?.zPosition = 100
    recordingSelectionActionBar = actionBar
    addSubview(actionBar)
    positionSelectionActionBars()
  }

  private func removeEmbeddedAnnotationEditor() {
    embeddedAnnotationView?.removeFromSuperview()
    embeddedAnnotationView = nil
    isAnnotationSessionActive = false
    annotationSessionModel = nil
    annotationSessionCommit = nil
  }

  private func updateFinalizedSelectionVisuals() {
    guard let localRect = finalizedSelectionRect, !localRect.isEmpty else {
      selectionBorderLayer.isHidden = true
      for handle in selectionHandleLayers { handle.isHidden = true }
      selectionDimensionBackgroundLayer.isHidden = true
      selectionDimensionTextLayer.isHidden = true
      return
    }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    hasVisibleSelectionRect = true
    selectionBorderLayer.strokeColor = isSelectionAdjustmentActive
      ? NSColor.systemOrange.cgColor
      : NSColor.systemBlue.cgColor
    selectionBorderLayer.lineWidth = 3
    selectionBorderLayer.path = CGPath(rect: localRect, transform: nil)
    selectionBorderLayer.isHidden = false
    if showSelectionAreaOverlay {
      updateDimLayerMask(for: localRect)
      insideSelectionOverlayLayer.isHidden = true
    } else {
      dimLayer.mask = nil
      insideSelectionOverlayLayer.path = CGPath(rect: localRect, transform: nil)
      updateInsideOverlayAppearance(for: localRect)
      insideSelectionOverlayLayer.isHidden = false
    }

    let handleRadius: CGFloat = 10
    for (index, handleLayer) in selectionHandleLayers.enumerated() {
      let handle = SelectionHandle.allCases[index]
      let center = selectionHandleCenter(handle, in: localRect)
      handleLayer.path = CGPath(
        ellipseIn: CGRect(
          x: center.x - handleRadius,
          y: center.y - handleRadius,
          width: handleRadius * 2,
          height: handleRadius * 2
        ),
        transform: nil
      )
      handleLayer.isHidden = recordingSelectionConfiguration?.windowOnly == true
    }

    let originX = Int(localRect.minX)
    let originY = Int(bounds.height - localRect.maxY)
    let sizeText: String
    if let finalizedPixelSize {
      sizeText = "\(Int(finalizedPixelSize.width.rounded())) × \(Int(finalizedPixelSize.height.rounded())) px"
    } else {
      sizeText = "\(Int(localRect.width.rounded())) × \(Int(localRect.height.rounded())) pt"
    }
    let text = "\(originX),\(originY) \(sizeText)"
    let attributes: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
      .foregroundColor: NSColor.white,
    ]
    let measured = text.size(withAttributes: attributes)
    let bubbleRect = CGRect(
      x: localRect.minX,
      y: localRect.maxY + 8,
      width: measured.width + 20,
      height: measured.height + 10
    )
    let inset: CGFloat = 6
    let clampedLabelRect = CGRect(
      x: max(inset, min(bounds.width - bubbleRect.width - inset, bubbleRect.minX)),
      y: bubbleRect.maxY > bounds.height - inset
        ? max(inset, localRect.minY - bubbleRect.height - inset)
        : bubbleRect.minY,
      width: bubbleRect.width,
      height: bubbleRect.height
    )
    selectionDimensionBackgroundLayer.frame = clampedLabelRect
    updateTextLayerScales()
    selectionDimensionTextLayer.frame = clampedLabelRect.insetBy(dx: 10, dy: 5)
    selectionDimensionTextLayer.string = text
    selectionDimensionBackgroundLayer.isHidden = false
    selectionDimensionTextLayer.isHidden = false
    CATransaction.commit()
  }

  private func selectionHandleCenter(_ handle: SelectionHandle, in rect: CGRect) -> CGPoint {
    switch handle {
    case .topLeft: return CGPoint(x: rect.minX, y: rect.maxY)
    case .top: return CGPoint(x: rect.midX, y: rect.maxY)
    case .topRight: return CGPoint(x: rect.maxX, y: rect.maxY)
    case .right: return CGPoint(x: rect.maxX, y: rect.midY)
    case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
    case .bottom: return CGPoint(x: rect.midX, y: rect.minY)
    case .bottomLeft: return CGPoint(x: rect.minX, y: rect.minY)
    case .left: return CGPoint(x: rect.minX, y: rect.midY)
    }
  }

  private func hitTestSelectionHandle(at point: CGPoint) -> SelectionHandle? {
    guard let rect = finalizedSelectionRect else { return nil }
    let radius: CGFloat = 16
    return SelectionHandle.allCases.first { handle in
      hypot(
        point.x - selectionHandleCenter(handle, in: rect).x,
        point.y - selectionHandleCenter(handle, in: rect).y
      ) <= radius
    }
  }

  private func positionSelectionActionBars() {
    guard let rect = finalizedSelectionRect else { return }
    if let recordingSelectionActionBar {
      recordingSelectionActionBar.frame = RecordingSelectionBarLayout.resolve(
        selectionRect: rect,
        barSize: RecordingSelectionActionBarView.preferredSize,
        bounds: bounds.size
      )
      return
    }
    // 双栏布局：工具栏贴在选区下方（放不下换上方），动作栏竖直贴在选区右侧
    // 或用左侧/内侧兜底；两者互相避让，动作按钮不再挤进工具栏右侧。
    let railFrame: CGRect?
    if let rail = selectionActionRail {
      let frame = AreaSelectionRailLayout.resolve(
        selectionRect: rect,
        railSize: rail.intrinsicContentSize,
        bounds: bounds.size
      )
      rail.frame = frame
      railFrame = frame
    } else {
      railFrame = nil
    }
    if let bar = selectionActionBar {
      let baseFrame = if let railFrame {
        AreaSelectionBarLayout.resolve(
          selectionRect: rect,
          barSize: bar.intrinsicContentSize,
          bounds: bounds.size,
          avoiding: railFrame
        )
      } else {
        AreaSelectionBarLayout.resolve(
          selectionRect: rect,
          barSize: bar.intrinsicContentSize,
          bounds: bounds.size
        )
      }
      let offset = AreaSelectionBarLayout.clampedDragOffset(
        proposedOffset: actionBarDragOffset,
        baseFrame: baseFrame,
        barSize: bar.intrinsicContentSize,
        bounds: bounds.size,
        avoiding: railFrame
      )
      bar.frame = baseFrame.offsetBy(dx: offset.width, dy: offset.height)
    }
  }

  /// The grip moves the deck freely inside the overlay. Offsets are stored
  /// against the automatic anchor, not the live frame, so a later layout pass
  /// keeps the user's placement instead of undoing the drag.
  private func moveSelectionActionBar(by delta: CGSize) {
    guard let rect = finalizedSelectionRect, let bar = selectionActionBar else { return }
    let railFrame = selectionActionRail?.frame
    let baseFrame = if let railFrame {
      AreaSelectionBarLayout.resolve(
        selectionRect: rect,
        barSize: bar.intrinsicContentSize,
        bounds: bounds.size,
        avoiding: railFrame
      )
    } else {
      AreaSelectionBarLayout.resolve(
        selectionRect: rect,
        barSize: bar.intrinsicContentSize,
        bounds: bounds.size
      )
    }
    let proposedOffset = CGSize(
      width: bar.frame.minX - baseFrame.minX + delta.width,
      height: bar.frame.minY - baseFrame.minY + delta.height
    )
    let offset = AreaSelectionBarLayout.clampedDragOffset(
      proposedOffset: proposedOffset,
      baseFrame: baseFrame,
      barSize: bar.intrinsicContentSize,
      bounds: bounds.size,
      avoiding: railFrame
    )
    bar.frame = baseFrame.offsetBy(dx: offset.width, dy: offset.height)
    actionBarDragOffset = offset
  }

  func activatePendingSelectionIfNeeded() {
    guard selectionEnabled, interactionMode == .manualRegion else { return }
    guard let pendingSelectionStartPoint else { return }
    self.pendingSelectionStartPoint = nil
    isSelecting = true
    delegate?.overlayView(self, manualSelectionBeganAt: pendingSelectionStartPoint)
    delegate?.overlayView(self, manualSelectionChangedTo: currentMousePosition)
  }

  /// Max long-edge of the cached backdrop bitmap. The cache only feeds the 5×5 average-luminance
  /// sample grid, so a tiny image is plenty; this avoids a ~59 MB main-thread raster + copy on
  /// 5K Retina displays.
  private static let backdropPixelCacheMaxLongEdge: CGFloat = 512

  private func cacheBackdropPixels(from cgImage: CGImage, scale: CGFloat) {
    let startedAt = Date()
    let sourceWidth = cgImage.width
    let sourceHeight = cgImage.height
    guard sourceWidth > 0, sourceHeight > 0 else {
      backdropWidth = 0
      backdropHeight = 0
      backdropScale = scale
      backdropPixelDataArray = nil
      return
    }

    let downscale = min(1, Self.backdropPixelCacheMaxLongEdge / CGFloat(max(sourceWidth, sourceHeight)))
    let width = max(1, Int((CGFloat(sourceWidth) * downscale).rounded()))
    let height = max(1, Int((CGFloat(sourceHeight) * downscale).rounded()))
    backdropWidth = width
    backdropHeight = height
    backdropScale = scale

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
      data: nil,
      width: width,
      height: height,
      bitsPerComponent: 8,
      bytesPerRow: width * 4,
      space: colorSpace,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    ) else {
      backdropPixelDataArray = nil
      DiagnosticLogger.shared.log(
        .error,
        .capture,
        "Failed to create CGContext for backdrop pixel caching",
        context: ["width": "\(width)", "height": "\(height)"]
      )
      return
    }

    context.interpolationQuality = .medium
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    if let dataPtr = context.data {
      let totalBytes = width * height * 4
      let bufferPointer = UnsafeBufferPointer(start: dataPtr.assumingMemoryBound(to: UInt8.self), count: totalBytes)
      backdropPixelDataArray = Array(bufferPointer)
    } else {
      backdropPixelDataArray = nil
    }

    DiagnosticLogger.shared.log(
      .debug,
      .capture,
      "cacheBackdropPixels completed",
      context: [
        "width": "\(width)",
        "height": "\(height)",
        "sourceWidth": "\(sourceWidth)",
        "sourceHeight": "\(sourceHeight)",
        "scale": "\(scale)",
        "cachedBytes": "\(backdropPixelDataArray?.count ?? 0)",
        "duration_ms": "\(Date().timeIntervalSince(startedAt) * 1000)",
      ]
    )
  }

  private func calculateAverageLuminance(for rect: CGRect) -> Double? {
    guard let pixelData = backdropPixelDataArray,
          backdropWidth > 0,
          backdropHeight > 0,
          !rect.isEmpty else {
      return nil
    }

    // Map the selection rect (view points) into backdrop pixels. Derive the scale from the ACTUAL
    // cached image dimensions vs the view bounds rather than trusting `backdropScale`: the live luma
    // backdrop is captured at `.nominalResolution` (point-sized), so a stored `backingScaleFactor`
    // (2× on Retina) overshoots and clamps the sample grid to the screen edge — which made small /
    // centered selections mis-detect the background. Deriving from real dims is correct for both
    // nominal (ratio ≈ 1) and best-resolution (ratio ≈ backingScale) images.
    let scaleX = bounds.width > 0 ? CGFloat(backdropWidth) / bounds.width : backdropScale
    let scaleY = bounds.height > 0 ? CGFloat(backdropHeight) / bounds.height : backdropScale
    let pixelRect = CGRect(
      x: rect.origin.x * scaleX,
      y: rect.origin.y * scaleY,
      width: rect.width * scaleX,
      height: rect.height * scaleY
    )

    let gridCount = 5
    var totalLuma = 0.0
    var sampleCount = 0

    for row in 0 ..< gridCount {
      for col in 0 ..< gridCount {
        let pctX = Double(col + 1) / Double(gridCount + 1)
        let pctY = Double(row + 1) / Double(gridCount + 1)

        let sampleX = Int(pixelRect.origin.x + pixelRect.width * CGFloat(pctX))
        let sampleYInCocoa = Int(pixelRect.origin.y + pixelRect.height * CGFloat(pctY))

        let x = max(0, min(backdropWidth - 1, sampleX))
        // Invert y because Cocoa origin is bottom-left, while CGImage origin is top-left
        let y = max(0, min(backdropHeight - 1, backdropHeight - 1 - sampleYInCocoa))

        let pixelOffset = (y * backdropWidth + x) * 4
        if pixelOffset + 2 < pixelData.count {
          let r = Double(pixelData[pixelOffset]) / 255.0
          let g = Double(pixelData[pixelOffset + 1]) / 255.0
          let b = Double(pixelData[pixelOffset + 2]) / 255.0
          // BT.601 luminance formula
          let luma = 0.299 * r + 0.587 * g + 0.114 * b
          totalLuma += luma
          sampleCount += 1
        }
      }
    }

    return sampleCount > 0 ? (totalLuma / Double(sampleCount)) : nil
  }

  private func updateInsideOverlayAppearance(for localRect: CGRect) {
    if let avgLuma = calculateAverageLuminance(for: localRect) {
      didLogMissingLumaData = false
      let wasDark = insideOverlayIsDark
      if insideOverlayIsDark {
        if avgLuma < 0.4 {
          insideOverlayIsDark = false
        }
      } else {
        if avgLuma > 0.6 {
          insideOverlayIsDark = true
        }
      }

      // Log only on an actual light/dark flip. This runs per drag frame (60+ fps), so logging
      // every frame would add string-building + I/O to the hot path and risk dropped frames.
      if wasDark != insideOverlayIsDark {
        DiagnosticLogger.shared.log(
          .debug,
          .capture,
          "updateInsideOverlayAppearance flipped",
          context: [
            "avgLuma": String(format: "%.3f", avgLuma),
            "isDark": "\(insideOverlayIsDark)",
          ]
        )
      }
    } else if !didLogMissingLumaData {
      // Log the missing-data case at most once per selection: while the async luma backdrop is still
      // being captured the user can already drag, and logging every frame would spam warnings.
      didLogMissingLumaData = true
      DiagnosticLogger.shared.log(
        .warning,
        .capture,
        "updateInsideOverlayAppearance failed to calculate average luma (no pixel data cached)",
        context: [
          "hasPixelData": "\(backdropPixelDataArray != nil)",
          "width": "\(backdropWidth)",
          "height": "\(backdropHeight)",
        ]
      )
    }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if insideOverlayIsDark {
      insideSelectionOverlayLayer.fillColor = NSColor.black.withAlphaComponent(0.12).cgColor
      insideSelectionOverlayLayer.strokeColor = NSColor.black.withAlphaComponent(0.3).cgColor
    } else {
      insideSelectionOverlayLayer.fillColor = NSColor.white.withAlphaComponent(0.15).cgColor
      insideSelectionOverlayLayer.strokeColor = NSColor.white.withAlphaComponent(0.35).cgColor
    }
    CATransaction.commit()
  }

  func applyBackdrop(_ backdrop: AreaSelectionBackdrop, animated: Bool = false) {
    if isSelecting || finalizedSelectionDrag != nil || isShowingSelectionActions {
      pendingBackdrop = backdrop
      return
    }
    installBackdrop(backdrop, animated: animated)
  }

  /// An explicit 「刷新截图」 success swaps both the visible frozen frame and
  /// the session snapshot together. Unlike a late first frame, this must not
  /// stay deferred behind the visible result toolbar: otherwise the preview
  /// shows the old image while Copy/Save already read the new one.
  func applyRefreshedBackdrop(_ backdrop: AreaSelectionBackdrop, animated: Bool = false) {
    pendingBackdrop = nil
    installBackdrop(backdrop, animated: animated)
  }

  private func installBackdrop(_ backdrop: AreaSelectionBackdrop, animated: Bool = false) {
    let shouldAnimate = animated
      && BackdropTransitionEffect.shouldCrossfade(
        isReapplication: currentBackdropImage != nil,
        isVisible: backdrop.isVisible
      )

    // Frame, scale, and visibility are never animated.
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    snapshotLayer.frame = bounds
    snapshotLayer.contentsScale = backdrop.scaleFactor
    snapshotLayer.isHidden = !backdrop.isVisible
    CATransaction.commit()

    // Contents swap: crossfade on re-apply when opted-in, hard swap otherwise.
    CATransaction.begin()
    if shouldAnimate {
      BackdropTransitionEffect.addCrossfade(to: snapshotLayer)
    } else {
      CATransaction.setDisableActions(true)
    }
    snapshotLayer.contents = backdrop.image
    CATransaction.commit()

    currentBackdropImage = backdrop.image
    cacheBackdropPixels(from: backdrop.image, scale: backdrop.scaleFactor)
    if magnifier.zoom > 1.0 {
      updateMagnifier(at: currentMousePosition)
    }
    if selectionEnabled {
      updateCoordinateIndicator(at: currentMousePosition)
    }
  }

  func clearBackdrop() {
    pendingBackdrop = nil
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    snapshotLayer.contents = nil
    snapshotLayer.contentsScale = 1.0
    snapshotLayer.isHidden = true
    magnifier.removeLayers()
    CATransaction.commit()

    backdropPixelDataArray = nil
    backdropWidth = 0
    backdropHeight = 0
    backdropScale = 1.0
    currentBackdropImage = nil
    magnifier.zoom = 1.0
  }

  /// Applies the magnifier's session-start preferences ("show magnifier by default", "show
  /// color picker panel") to a window newly entering a selection session. Called from
  /// `configureSessionWindow` — shared by session start and mid-session display attach —
  /// rather than from `applyBackdrop`/`clearBackdrop` directly, since a frozen session (e.g.
  /// screenshot-and-annotate) already has its backdrop ready and takes the `applyBackdrop`
  /// path, which must not reset these on every reapplication.
  func resetMagnifierZoomForNewSession() {
    let showsMagnifierByDefault = UserDefaults.standard
      .object(forKey: PreferencesKeys.screenshotShowMagnifierByDefault) as? Bool ?? false
    magnifier.resetZoom(showByDefault: showsMagnifierByDefault)
    magnifier.showsColorPanel = UserDefaults.standard
      .object(forKey: PreferencesKeys.screenshotShowMagnifierColorPanel) as? Bool ?? true
    // Coordinates live in the panel, not the separate `updateCoordinateIndicator` bubble, once
    // the magnifier is active — see the comment there. Same behavior as screenshot-and-annotate.
    magnifier.showsCoordinatesInPanel = true
  }

  // MARK: - Magnifying Glass Zoom Implementation

  private func updateMagnifier(at point: CGPoint) {
    guard isMouseOver else {
      magnifier.removeLayers()
      return
    }
    magnifier.update(
      at: point,
      bounds: bounds,
      backdropImage: currentBackdropImage,
      contentsScale: screenScaleFactor,
      in: layer ?? CALayer()
    )
  }

  override func scrollWheel(with event: NSEvent) {
    if event.modifierFlags.contains(.command) {
      let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.deltaY
      if delta != 0 {
        applyMagnifierScroll(delta: delta, hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas)
      }
    } else {
      super.scrollWheel(with: event)
    }
  }

  /// Shared magnifier-zoom step for both input paths (window scroll events and
  /// the live-passthrough event tap). Redraws at the tracked pointer position
  /// when the zoom actually changed.
  func applyMagnifierScroll(delta: CGFloat, hasPreciseScrollingDeltas: Bool) {
    if magnifier.handleScroll(delta: delta, hasPreciseScrollingDeltas: hasPreciseScrollingDeltas) {
      updateMagnifier(at: currentMousePosition)
    }
  }

  /// Live-passthrough input: the event tap consumes scroll-wheel events before
  /// they can become `NSEvent`s, so the controller forwards them here. Applies
  /// the same ⌘ gate as `scrollWheel(with:)`.
  func handleLivePassthroughScroll(deltaY: CGFloat, hasPreciseScrollingDeltas: Bool, isCommandDown: Bool) {
    guard isCommandDown, deltaY != 0 else { return }
    applyMagnifierScroll(delta: deltaY, hasPreciseScrollingDeltas: hasPreciseScrollingDeltas)
  }

  #if DEBUG

    var testTreatsMouseAsOver = false
    var testCopyColorEffect: (() -> Bool)?

    var testMagnifierLanguage: AppLanguage? {
      magnifier.language
    }

    var testCurrentBackdropImage: CGImage? {
      currentBackdropImage
    }

    var testSelectionDimensionText: String? {
      selectionDimensionTextLayer.string as? String
    }

    var testModeHintText: String? {
      modeHintTextLayer.isHidden ? nil : modeHintTextLayer.string as? String
    }

    var testSnapshotLayer: CALayer {
      snapshotLayer
    }

    var testBackdropPixelDataArray: [UInt8]? {
      backdropPixelDataArray
    }

    var testMagnifierZoom: CGFloat {
      get { magnifier.zoom }
      set { magnifier.zoom = newValue }
    }

    func testUpdateMagnifier(at point: CGPoint) {
      updateMagnifier(at: point)
    }

    var testMagnifierContainerLayer: CALayer? {
      magnifier.containerLayer
    }

    var testMagnifierImageLayer: CALayer? {
      magnifier.imageLayer
    }

    var testMagnifierGridLayer: CAShapeLayer? {
      magnifier.gridLayer
    }

    var testMagnifierCrosshairLayer: CAShapeLayer? {
      magnifier.crosshairLayer
    }

    var testMagnifierPanelLayer: CALayer? {
      magnifier.panelLayer
    }

    var testMagnifierColorTextLayer: CATextLayer? {
      magnifier.colorTextLayer
    }

    var testMagnifierCoordinateTextLayer: CATextLayer? {
      magnifier.coordinateTextLayer
    }

    var testMagnifierImageOuterBorderLayer: CALayer? {
      magnifier.imageOuterBorderLayer
    }

    var testMagnifierShowsColorPanel: Bool {
      get { magnifier.showsColorPanel }
      set { magnifier.showsColorPanel = newValue }
    }

    var testMagnifierShowsCoordinatesInPanel: Bool {
      get { magnifier.showsCoordinatesInPanel }
      set { magnifier.showsCoordinatesInPanel = newValue }
    }

    var testMagnifierHintPrefixTextLayer: CATextLayer? {
      magnifier.hintPrefixTextLayer
    }

    var testMagnifierHintTextLayer: CATextLayer? {
      magnifier.hintTextLayer
    }

    var testMagnifierKeyCapBackgroundLayer: CALayer? {
      magnifier.hintKeyCapBackgroundLayer
    }

    var testMagnifierTotalHeight: CGFloat {
      magnifier.totalHeight
    }

    var testMagnifierLastHexColor: String? {
      magnifier.lastHexColor
    }

    @discardableResult
    func testCopyMagnifierColor() -> Bool {
      magnifier.copyColorToClipboard()
    }

    var testReverseMagnifierZoomDirection: Bool {
      get { magnifier.reverseZoomDirection }
      set { magnifier.reverseZoomDirection = newValue }
    }

    func testScrollWheel(
      deltaY: CGFloat,
      modifierFlags: NSEvent.ModifierFlags,
      hasPreciseScrollingDeltas: Bool = false
    ) {
      if modifierFlags.contains(.command) {
        if deltaY != 0 {
          applyMagnifierScroll(delta: deltaY, hasPreciseScrollingDeltas: hasPreciseScrollingDeltas)
        }
      }
    }

    var testSizeIndicatorTextLayer: CATextLayer {
      sizeIndicatorTextLayer
    }

    var testSizeIndicatorBackgroundLayer: CALayer {
      sizeIndicatorBackgroundLayer
    }

    var testCurrentMousePosition: CGPoint {
      currentMousePosition
    }

    var testCursorProxyLayer: CALayer {
      cursorProxyLayer
    }

    var testSelectionBorderPathBounds: CGRect? {
      selectionBorderLayer.path?.boundingBox
    }

    var testDimLayerIsHidden: Bool {
      dimLayer.isHidden
    }

    var testDimLayerHasMask: Bool {
      dimLayer.mask != nil
    }
  #endif

  /// Initialize crosshair at current mouse position (called on activation)
  private func initializeCrosshairAtCurrentMousePosition() {
    // Live passthrough: the event tap consumes every mouse move, so `NSEvent.mouseLocation`
    // is frozen at the session-start position. Once the tap has delivered a real position
    // keep it — re-reading the stale system location would snap the crosshair and the
    // coordinate indicator back to where the session started (observed after a tap).
    guard !(isLivePassthroughInput && hasLivePassthroughPointerPosition) else { return }
    // Get the current mouse location in screen coordinates
    let mouseLocationInScreen = NSEvent.mouseLocation

    // Convert to window coordinates, then to view coordinates
    if let window {
      let mouseLocationInWindow = window.convertPoint(fromScreen: mouseLocationInScreen)
      currentMousePosition = convert(mouseLocationInWindow, from: nil)
    } else {
      // Fallback: use screen coordinates relative to view frame
      currentMousePosition = CGPoint(
        x: mouseLocationInScreen.x - frame.origin.x,
        y: mouseLocationInScreen.y - frame.origin.y
      )
    }
  }

  /// Current mouse location converted to view coordinates, falling back to the last
  /// tracked position when the view has no window (e.g. unit tests).
  private func currentLocalMousePoint() -> CGPoint {
    // Live passthrough: `NSEvent.mouseLocation` is stale (see
    // `initializeCrosshairAtCurrentMousePosition`); the tap-tracked position is fresh.
    if isLivePassthroughInput, hasLivePassthroughPointerPosition {
      return currentMousePosition
    }
    if let window {
      return convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
    }
    return currentMousePosition
  }

  /// Re-evaluates the coordinate indicator after a non-mouse event (layout pass, bounds
  /// change, selection re-render). `updateCoordinateIndicator(at:)` applies its own guards
  /// (mouse-over, interaction mode, visible selection rect), so this only restores the label
  /// where it belongs on screen and keeps it hidden everywhere else — including during a
  /// drag, where the dimensions label owns the size indicator layers.
  private func refreshCoordinateIndicatorAfterPassiveUpdate() {
    updateCoordinateIndicator(at: currentLocalMousePoint())
  }

  /// Update bounds when screen configuration changes
  func updateBounds(_ newFrame: CGRect) {
    frame = CGRect(origin: .zero, size: newFrame.size)

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    snapshotLayer.frame = bounds
    updateRetainedMenuBarPopoverLayers()
    dimLayer.frame = bounds
    refreshCoordinateIndicatorAfterPassiveUpdate()
    if isShowingSelectionActions {
      updateFinalizedSelectionVisuals()
      positionSelectionActionBars()
    }
    CATransaction.commit()

    // Rebuild tracking areas for new bounds
    updateTrackingAreas()
    updateModeHint()
  }

  /// Diagnostic snapshot of the layer tree for the presentation watchdog's anomaly logs —
  /// answers "would anything paint?" without exposing the private layers. The keys are
  /// merged into the watchdog's log context so a field report shows the exact rendering
  /// state at the moment the window failed to present.
  func presentationDiagnostics() -> [String: String] {
    [
      "overlayBounds": "\(bounds)",
      "overlayLayerAttached": "\(layer != nil)",
      "overlaySublayerCount": "\(layer?.sublayers?.count ?? 0)",
      "snapshotLayerHidden": "\(snapshotLayer?.isHidden ?? true)",
      "snapshotLayerHasContents": "\(snapshotLayer?.contents != nil)",
      "dimLayerHidden": "\(dimLayer?.isHidden ?? true)",
      "dimLayerFrame": "\(dimLayer?.frame ?? .zero)",
      "cursorProxyHidden": "\(cursorProxyLayer?.isHidden ?? true)",
      "selectionBorderHidden": "\(selectionBorderLayer?.isHidden ?? true)",
      "backdropImagePresent": "\(currentBackdropImage != nil)",
      "isLivePassthroughInput": "\(isLivePassthroughInput)",
      "showSelectionAreaOverlay": "\(showSelectionAreaOverlay)",
    ]
  }

  // MARK: - First Mouse

  override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
    true
  }

  override var acceptsFirstResponder: Bool {
    true
  }

  override func keyDown(with event: NSEvent) {
    if keyEventHandler?(event) == true {
      return
    }
    if handleHelpKeyDown(event) {
      return
    }
    if confirmApplicationWindowSelectionIfNeeded(for: event) {
      return
    }
    super.keyDown(with: event)
  }

  override func keyUp(with event: NSEvent) {
    if handleHelpKeyUp(event) {
      return
    }
    super.keyUp(with: event)
  }

  // MARK: - Layout

  override func layout() {
    super.layout()

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    snapshotLayer.frame = bounds
    updateRetainedMenuBarPopoverLayers()
    dimLayer.frame = bounds
    insideSelectionOverlayLayer.frame = bounds
    refreshCoordinateIndicatorAfterPassiveUpdate()
    if isShowingSelectionActions {
      updateFinalizedSelectionVisuals()
      positionSelectionActionBars()
    }
    CATransaction.commit()
    updateModeHint()
  }

  // MARK: - CALayer Updates (60fps performance)

  private func updateCrosshairLayers() {
    guard selectionEnabled, interactionMode == .manualRegion else {
      crosshairIndicatorLayer.isHidden = true
      hideSizeIndicator()
      return
    }

    crosshairIndicatorLayer.isHidden = true
    updateCoordinateIndicator(at: currentMousePosition)
  }

  /// Updates and returns the reusable crosshair indicator path centered at the given point
  private func createCrosshairIndicatorPath(at point: CGPoint) -> CGPath {
    let size = crosshairIndicatorSize
    reusableCrosshairPath = CGMutablePath()

    // Vertical line
    reusableCrosshairPath.move(to: CGPoint(x: point.x, y: point.y - size))
    reusableCrosshairPath.addLine(to: CGPoint(x: point.x, y: point.y + size))

    // Horizontal line
    reusableCrosshairPath.move(to: CGPoint(x: point.x - size, y: point.y))
    reusableCrosshairPath.addLine(to: CGPoint(x: point.x + size, y: point.y))

    return reusableCrosshairPath
  }

  private func updateDimLayerMask(for selectionRect: CGRect) {
    // Reuse mask layer to avoid per-frame CAShapeLayer allocation
    let path = CGMutablePath()
    path.addRect(bounds)
    path.addRect(selectionRect)
    reusableDimMaskLayer.path = path
    if dimLayer.mask !== reusableDimMaskLayer {
      dimLayer.mask = reusableDimMaskLayer
    }
  }

  private var screenScaleFactor: CGFloat {
    window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
  }

  private var overlayTextAttributes: [NSAttributedString.Key: Any] {
    [
      .font: overlayFont,
      .foregroundColor: NSColor.white,
    ]
  }

  private let coordinateIndicatorFont = CoordinateBubbleStyle.font

  private var coordinateTextAttributes: [NSAttributedString.Key: Any] {
    [
      .font: coordinateIndicatorFont,
      .foregroundColor: CoordinateBubbleStyle.textColor,
    ]
  }

  private func multiLineTextSize(_ text: String, attributes: [NSAttributedString.Key: Any]) -> CGSize {
    let lines = text.components(separatedBy: "\n")
    let maxWidth = lines.map { $0.size(withAttributes: attributes).width }.max() ?? 0
    let lineHeight = "0".size(withAttributes: attributes).height
    let totalHeight = lineHeight * CGFloat(lines.count) + 2.0
    return CGSize(width: maxWidth, height: totalHeight)
  }

  private func configureShadow(
    for layer: CALayer,
    color: NSColor,
    offset: CGSize,
    radius: CGFloat,
    opacity: Float
  ) {
    layer.shadowColor = color.cgColor
    layer.shadowOffset = offset
    layer.shadowRadius = radius
    layer.shadowOpacity = opacity
  }

  private func configureOverlayTextLayer(_ textLayer: CATextLayer) {
    textLayer.actions = disabledActions
    textLayer.font = overlayFont as CTFont
    textLayer.fontSize = overlayFont.pointSize
    textLayer.foregroundColor = NSColor.white.cgColor
    textLayer.alignmentMode = .left
    textLayer.contentsScale = screenScaleFactor
    textLayer.truncationMode = .none
    textLayer.isWrapped = false
    textLayer.isHidden = true
  }

  private func updateTextLayerScales() {
    let scale = screenScaleFactor
    sizeIndicatorTextLayer.contentsScale = scale
    modeHintTextLayer.contentsScale = scale
    selectionDimensionTextLayer.contentsScale = scale
  }

  func hideSizeIndicator() {
    sizeIndicatorBackgroundLayer.isHidden = true
    sizeIndicatorTextLayer.isHidden = true
    lastSizeIndicatorText = nil
  }

  func hideMagnifier() {
    magnifier.removeLayers()
  }

  /// Copies the magnifier's currently sampled pixel color to the clipboard if the plain "C"
  /// key (no modifiers) was pressed while the magnifier is active. Returns false — and leaves
  /// the event unhandled — for any other key or when the magnifier is inactive, so normal
  /// typing (e.g. future shortcuts sharing this key) is never swallowed.
  func copyMagnifierColorIfActive(for event: NSEvent) -> Bool {
    guard event.keyCode == 8 else { return false } // kVK_ANSI_C
    guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
    guard !event.isARepeat else { return false }
    guard !isAnnotationSessionActive, !isShowingSelectionActions else { return false }
    guard !(window?.firstResponder is NSTextView) else { return false }
    guard magnifier.showsColorPanel, magnifier.zoom > 1.0, magnifier.lastHexColor != nil else {
      return false
    }
    #if DEBUG
      if let testCopyColorEffect { return testCopyColorEffect() }
    #endif
    return magnifier.copyColorToClipboard()
  }

  /// Hide the drawn cursor proxy (pointer left this display, session ended, or
  /// passthrough disabled). No-op when already hidden.
  func hideCursorProxy() {
    cursorProxyLayer.isHidden = true
  }

  /// Drawn replacement for the system cursor in live-passthrough sessions. The system
  /// cursor is hidden for the session (`BackgroundCursorControl` +
  /// `LivePassthroughCursorHider`), so this proxy renders the visible cursor: the exact
  /// legacy cursor image (`activeCursor` — crosshair in manual mode, camera in window
  /// mode, arrow fallback) is drawn at the pointer with the same hotspot, giving
  /// pixel-parity with the window-event path. The position follows `currentMousePosition`,
  /// which hover and drag renders keep fresh.
  private func updateCursorProxy() {
    guard isLivePassthroughInput, isMouseOver else {
      cursorProxyLayer.isHidden = true
      return
    }
    let cursor = activeCursor
    let image = cursor.image
    let hotSpot = cursor.hotSpot
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if image !== cursorProxySourceImage {
      cursorProxyLayer.contents = image
      cursorProxySourceImage = image
    }
    cursorProxyLayer.frame = CGRect(
      x: currentMousePosition.x - hotSpot.x,
      y: currentMousePosition.y - (image.size.height - hotSpot.y),
      width: image.size.width,
      height: image.size.height
    )
    cursorProxyLayer.isHidden = false
    CATransaction.commit()
  }

  #if DEBUG
    var testMouseLocationOverride: CGPoint?
  #endif

  private var isMouseOver: Bool {
    #if DEBUG
      if testTreatsMouseAsOver { return true }
      if NSClassFromString("XCTestCase") != nil, self.window == nil {
        return true
      }
    #endif
    // Live passthrough: `NSEvent.mouseLocation` is frozen at the session-start position
    // (the tap consumes every move), so hit-test the tap-tracked pointer position
    // instead — otherwise the coordinate indicator and cursor proxy follow the stale
    // point, and vanish entirely once the pointer is on another display.
    if isLivePassthroughInput, hasLivePassthroughPointerPosition {
      guard let window, window.isVisible else { return false }
      let pointerOnScreen = window.convertPoint(toScreen: convert(currentMousePosition, to: nil))
      return window.frame.contains(pointerOnScreen)
    }
    #if DEBUG
      let mouseLocation = testMouseLocationOverride ?? NSEvent.mouseLocation
    #else
      let mouseLocation = NSEvent.mouseLocation
    #endif
    guard let window,
          window.isVisible,
          window.frame.contains(mouseLocation) else {
      return false
    }
    return true
  }

  /// iShot-style live bubble: "x,y W×H pt" anchored above the selection's
  /// top-left corner. Points are shown while dragging because the final pixel
  /// size is not known until the frozen crop exists; claiming `px` here lied
  /// on every Retina or mixed-DPI selection.
  private func updateSizeIndicator(for rect: CGRect, measuredSize: CGSize? = nil) {
    let displayedSize = measuredSize ?? rect.size
    let originX = Int(rect.minX)
    let originY = Int(bounds.height - rect.maxY)
    let text = "\(originX),\(originY) \(Int(displayedSize.width.rounded())) × \(Int(displayedSize.height.rounded())) pt"
    updateCoordinateBubbleText(text)
    positionBubbleAboveTopLeft(of: rect)
  }

  /// Shared text update for the single coordinate bubble layer pair; re-raster
  /// guarded by comparing the last rendered string.
  private func updateCoordinateBubbleText(_ text: String) {
    let attributes = coordinateTextAttributes
    let textChanged = text != lastSizeIndicatorText
    if textChanged {
      lastSizeIndicatorTextSize = multiLineTextSize(text, attributes: attributes)
      lastSizeIndicatorText = text
      sizeIndicatorTextLayer.string = text
    }
  }

  private func positionBubbleAboveTopLeft(of rect: CGRect) {
    let size = lastSizeIndicatorTextSize
    let inset: CGFloat = 6
    var bubbleRect = CGRect(
      x: rect.minX,
      y: rect.maxY + inset,
      width: size.width + 16,
      height: size.height + 8
    )
    if bubbleRect.maxY > bounds.height - inset {
      bubbleRect.origin.y = max(inset, rect.minY - bubbleRect.height - inset)
    }
    bubbleRect.origin.x = max(inset, min(bounds.width - bubbleRect.width - inset, bubbleRect.minX))

    updateTextLayerScales()
    sizeIndicatorBackgroundLayer.frame = bubbleRect
    sizeIndicatorBackgroundLayer.isHidden = false
    sizeIndicatorTextLayer.frame = bubbleRect.insetBy(dx: 8, dy: 4)
    sizeIndicatorTextLayer.isHidden = false
  }

  private func updateCoordinateIndicator(at point: CGPoint) {
    // While the magnifier is active, its own panel shows coordinates (see
    // `AreaSelectionMagnifier.showsCoordinatesInPanel`) — matching screenshot-and-annotate,
    // which has no indicator of its own and relies on that panel exclusively. Showing this
    // indicator too would just duplicate it, so this one stands down and leaves the panel as
    // the single source once the magnifier takes over.
    guard isMouseOver, interactionMode == .manualRegion, !hasVisibleSelectionRect,
          magnifier.zoom <= 1.0 else {
      hideSizeIndicator()
      return
    }

    let localX = Int(point.x)
    let localY = Int(bounds.height - point.y)
    let text = "\(localX)\n\(localY)"

    let attributes = coordinateTextAttributes
    let textSize: CGSize
    // Same per-tick re-raster guard as `updateSizeIndicator` (shared layer + cache).
    let textChanged = text != lastSizeIndicatorText
    if textChanged {
      textSize = multiLineTextSize(text, attributes: attributes)
      lastSizeIndicatorText = text
      lastSizeIndicatorTextSize = textSize
    } else {
      textSize = lastSizeIndicatorTextSize
    }

    let offset: CGFloat = 12
    var textRect = CGRect(
      x: point.x + offset,
      y: point.y - textSize.height - 4,
      width: textSize.width,
      height: textSize.height
    )

    if textRect.maxX > bounds.maxX {
      textRect.origin.x = point.x - textSize.width - offset
    }
    if textRect.minY < bounds.minY {
      textRect.origin.y = point.y + offset
    }

    updateTextLayerScales()
    sizeIndicatorBackgroundLayer.frame = textRect.insetBy(dx: -4, dy: -2)
    sizeIndicatorBackgroundLayer.isHidden = false

    if textChanged {
      sizeIndicatorTextLayer.string = text
    }
    sizeIndicatorTextLayer.frame = textRect
    sizeIndicatorTextLayer.isHidden = false
  }

  private func updateModeHint() {
    if isShowingHelpHint {
      if !isTextEditingActive, let help = helpHintText() {
        showModeHint(help)
        return
      }
      isShowingHelpHint = false
      helpHintKeyCode = nil
    }
    guard allowsApplicationWindowSelection else {
      modeHintBackgroundLayer.isHidden = true
      modeHintTextLayer.isHidden = true
      return
    }

    let text = modeHintText()
    guard let text else {
      modeHintBackgroundLayer.isHidden = true
      modeHintTextLayer.isHidden = true
      return
    }
    showModeHint(text)
  }

  private var isTextEditingActive: Bool {
    if window?.firstResponder is NSTextView { return true }
    return isTextEditingProvider?() ?? false
  }

  private func isHelpKeyDownEvent(_ event: NSEvent) -> Bool {
    guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
      return false
    }
    return event.characters == "?" || event.charactersIgnoringModifiers == "?"
  }

  private func handleHelpKeyDown(_ event: NSEvent) -> Bool {
    guard !isTextEditingActive, isHelpKeyDownEvent(event) else { return false }
    isShowingHelpHint = true
    helpHintKeyCode = event.keyCode
    updateModeHint()
    return true
  }

  private func handleHelpKeyUp(_ event: NSEvent) -> Bool {
    guard isShowingHelpHint || helpHintKeyCode == event.keyCode else { return false }
    if let helpHintKeyCode, event.keyCode != helpHintKeyCode, !isHelpKeyDownEvent(event) {
      return false
    }
    isShowingHelpHint = false
    helpHintKeyCode = nil
    updateModeHint()
    return true
  }

  func clearHelpHint() {
    guard isShowingHelpHint || helpHintKeyCode != nil else { return }
    isShowingHelpHint = false
    helpHintKeyCode = nil
    if window != nil {
      updateModeHint()
    }
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window == nil {
      clearHelpHint()
    }
  }

  private func helpHintText() -> String? {
    if isAnnotationSessionActive || embeddedAnnotationView != nil {
      return L10n.ScreenCapture.annotationHelpHintText(language: language)
    }
    if selectionMode == .scrollingCapture {
      return L10n.ScreenCapture.scrollingHelpHintText(language: language)
    }
    if selectionMode == .recording {
      return L10n.ScreenCapture.recordingHelpHintText(language: language)
    }
    if isShowingSelectionActions {
      return L10n.ScreenCapture.resultHelpHintText(language: language)
    }
    if interactionMode == .applicationWindow {
      return L10n.ScreenCapture.applicationHelpHintText(language: language)
    }
    return L10n.ScreenCapture.selectionHelpHintText(language: language)
  }

  private func modeHintText() -> String? {
    if interactionMode == .applicationWindow {
      switch windowSelectionLoadState {
      case .loading:
        return L10n.ScreenCapture.windowSelectionLoadingHintText(language: language)
      case .failed:
        return screenCapturePermissionProvider()
          ? L10n.ScreenCapture.windowSelectionUnavailableHintText(language: language)
          : L10n.ScreenCapture.windowSelectionPermissionHintText(language: language)
      case .ready:
        // An empty ready snapshot is not an error: nothing selectable is here.
        if windowSelectionSnapshot?.isEmpty == true {
          return L10n.ScreenCapture.windowSelectionEmptyHintText(language: language)
        }
      }
    }

    let shortcut: CaptureOverlayShortcut? = switch selectionMode {
    case .screenshot, .scrollingCapture:
      CaptureOverlayShortcutSettings.applicationCaptureShortcut
    case .recording:
      CaptureOverlayShortcutSettings.recordingApplicationCaptureShortcut
    }

    guard let shortcut, !shortcut.isIndependent else { return nil }
    return interactionMode == .manualRegion || interactionMode == .smartElement
      ? L10n.ScreenCapture.applicationModeHint(shortcut.displayString, language: language)
      : L10n.ScreenCapture.manualModeHint(shortcut.displayString, language: language)
  }

  private func showModeHint(_ hint: String) {
    let attributes = overlayTextAttributes
    let hintSize = hint.size(withAttributes: attributes)
    let padding = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
    let backgroundRect = CGRect(
      x: (bounds.width - hintSize.width) / 2 - padding.left,
      y: 24,
      width: hintSize.width + padding.left + padding.right,
      height: hintSize.height + padding.top + padding.bottom
    )

    updateTextLayerScales()
    modeHintBackgroundLayer.frame = backgroundRect
    modeHintBackgroundLayer.isHidden = false
    modeHintTextLayer.string = hint
    modeHintTextLayer.frame = CGRect(
      x: backgroundRect.minX + padding.left,
      y: backgroundRect.minY + padding.bottom - 1,
      width: hintSize.width,
      height: hintSize.height
    )
    modeHintTextLayer.isHidden = false
  }

  func setAllowsApplicationWindowSelection(_ allowsApplicationWindowSelection: Bool) {
    self.allowsApplicationWindowSelection = allowsApplicationWindowSelection
    updateModeHint()
  }

  func setLanguage(_ language: AppLanguage) {
    let changed = self.language != language
    self.language = language
    magnifier.language = language
    updateModeHint()
    if changed {
      if let config = recordingSelectionConfiguration,
         let handler = recordingActionHandler,
         recordingSelectionActionBar != nil {
        let updated = RecordingSelectionBarConfiguration(
          language: language,
          capturesMicrophone: config.capturesMicrophone,
          capturesSystemAudio: config.capturesSystemAudio,
          videoQuality: config.videoQuality,
          cameraEnabled: config.cameraEnabled,
          windowOnly: config.windowOnly
        )
        recordingSelectionActionBar?.removeFromSuperview()
        recordingSelectionActionBar = nil
        installRecordingSelectionBar(configuration: updated, actionHandler: handler)
      }
      if let handler = selectionActionHandler,
         selectionActionBar != nil || selectionActionRail != nil {
        installSelectionActionBars(actionHandler: handler)
      }
    }
    if let hostingView = embeddedAnnotationView as? NSHostingView<SmartAnnotationEditor> {
      let old = hostingView.rootView
      if old.language != language {
        hostingView.rootView = SmartAnnotationEditor(
          image: old.image,
          language: language,
          model: old.model,
          embedded: old.embedded,
          showsToolbar: old.showsToolbar,
          embeddedToolbarPlacement: old.embeddedToolbarPlacement,
          embeddedCanvasSize: old.embeddedCanvasSize,
          embeddedCanvasHorizontalOffset: old.embeddedCanvasHorizontalOffset,
          onCancel: old.onCancel,
          onComplete: old.onComplete,
          onDoubleClickCanvas: old.onDoubleClickCanvas,
          onCopyAndClose: old.onCopyAndClose,
          onPin: old.onPin,
          onDelete: old.onDelete
        )
        hostingView.layoutSubtreeIfNeeded()
      }
    }
  }

  /// Supplies the accessibility hit-test used by the F1 smart capture entry
  /// point.  The resolver is called on the main actor, matching AppKit's AX
  /// contract, and the resulting frame is rendered by the same selection
  /// layers used by the window-selection mode.
  func setElementTargetResolver(_ resolver: ((CGPoint) -> CGRect?)?) {
    elementTargetResolver = resolver
    if interactionMode == .smartElement {
      refreshInteractionState()
    }
  }

  func setInteractionMode(
    _ interactionMode: AreaSelectionInteractionMode,
    resetSelection: Bool = true
  ) {
    self.interactionMode = interactionMode
    if resetSelection {
      self.resetSelection()
    } else {
      refreshInteractionState()
    }
    refreshActiveCursor()
    updateModeHint()
  }

  func renderManualSelection(screenRect: CGRect?, currentScreenPoint: CGPoint?) {
    // Smart-element drags pin to the hovered element until they cross the
    // movement threshold; afterwards they are routed through the exact same
    // manual-selection callbacks as `.manualRegion` (see the smartElement
    // branch of `handlePrimaryMouseDragged`), so the live frame box must be
    // rendered here too. The controller only reaches this renderer once
    // `smartElementDidDrag` is set, which keeps the hover-only phase using
    // the AX element preview border instead.
    guard interactionMode == .manualRegion
      || (interactionMode == .smartElement && smartElementDidDrag) else { return }

    let localCurrentPoint: CGPoint?
    if let currentScreenPoint, let window {
      let pointInWindow = window.convertPoint(fromScreen: currentScreenPoint)
      localCurrentPoint = convert(pointInWindow, from: nil)
      currentMousePosition = localCurrentPoint ?? currentMousePosition
    } else {
      localCurrentPoint = nil
    }

    if magnifier.zoom > 1.0 {
      updateMagnifier(at: currentMousePosition)
    }

    // Keep the drawn cursor proxy glued to the pointer during drags (passthrough only;
    // no-op otherwise). Hover updates position it via `handlePrimaryMouseMoved`.
    updateCursorProxy()

    guard let screenRect, !screenRect.isEmpty else {
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      lastRenderedManualSelectionRect = nil
      hasVisibleSelectionRect = false
      selectionBorderLayer.isHidden = true
      dimLayer.mask = nil
      insideSelectionOverlayLayer.isHidden = true
      crosshairIndicatorLayer.isHidden = true
      if selectionEnabled {
        // No drag point: fall back to the fresh mouse location so the coordinate
        // indicator survives re-renders triggered before the first mouse move
        // (e.g. an async backdrop landing right after the session starts, or the
        // mouseDown that begins a selection before the first drag movement).
        updateCoordinateIndicator(at: localCurrentPoint ?? currentLocalMousePoint())
      } else {
        hideSizeIndicator()
      }
      CATransaction.commit()
      return
    }

    let localRect = convertToLocalRect(screenRect).intersection(bounds)
    let showsCurrentPointer = localCurrentPoint.map { bounds.contains($0) } == true

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    lastRenderedManualSelectionRect = localRect.isEmpty ? nil : screenRect
    hasVisibleSelectionRect = !localRect.isEmpty
    horizontalCrosshairLayer.isHidden = true
    verticalCrosshairLayer.isHidden = true
    crosshairIndicatorLayer.isHidden = true

    if localRect.isEmpty {
      selectionBorderLayer.isHidden = true
      dimLayer.mask = nil
      insideSelectionOverlayLayer.isHidden = true
      hideSizeIndicator()
    } else {
      selectionBorderLayer.isHidden = false
      selectionBorderLayer.path = CGPath(rect: localRect, transform: nil)
      if showSelectionAreaOverlay {
        updateDimLayerMask(for: localRect)
        insideSelectionOverlayLayer.isHidden = true
      } else {
        dimLayer.mask = nil
        insideSelectionOverlayLayer.path = CGPath(rect: localRect, transform: nil)
        updateInsideOverlayAppearance(for: localRect)
        insideSelectionOverlayLayer.isHidden = false
      }
      if !isLivePassthroughInput {
        // A fast drag can beat the initial AX target query. Reveal only after
        // this first valid manual cutout exists, never as an empty dark layer.
        dimLayer.isHidden = false
      }
      if showsCurrentPointer {
        updateSizeIndicator(for: localRect, measuredSize: screenRect.size)
      } else {
        hideSizeIndicator()
      }
    }
    CATransaction.commit()
  }

  func setWindowSelectionSnapshot(_ windowSelectionSnapshot: WindowSelectionSnapshot?, state: WindowSelectionLoadState) {
    self.windowSelectionSnapshot = windowSelectionSnapshot
    windowSelectionLoadState = state
    if interactionMode == .applicationWindow {
      refreshInteractionState()
      if (state == .ready || state == .failed), let pending = pendingWindowSelectionClick {
        pendingWindowSelectionClick = nil
        replayWindowSelectionClick(at: pending, state: state)
      }
    }
    updateModeHint()
  }

  func setRetainedMenuBarPopoverCaptures(_ captures: [ImmediateMenuBarPopoverCapture]) {
    retainedMenuBarPopoverCaptures = Dictionary(
      uniqueKeysWithValues: captures.map { ($0.target.windowID, $0) }
    )
    // Hide every retained crop until the controller has performed its post-activation
    // WindowServer liveness check.
    retainedMenuBarPopoverWindowIDsStillOnScreen = Set(retainedMenuBarPopoverCaptures.keys)
    updateRetainedMenuBarPopoverLayers()
  }

  func setRetainedMenuBarPopoverWindowIDsStillOnScreen(_ windowIDs: Set<CGWindowID>) {
    retainedMenuBarPopoverWindowIDsStillOnScreen = windowIDs
    updateRetainedMenuBarPopoverLayers()
  }

  private func updateRetainedMenuBarPopoverLayers() {
    guard let rootLayer = layer, let window, let displayID = window.screen?.displayID else { return }

    let capturesForDisplay = retainedMenuBarPopoverCaptures.values.filter {
      $0.target.displayID == displayID
    }
    let captureIDs = Set(capturesForDisplay.map(\.target.windowID))
    for windowID in retainedMenuBarPopoverLayers.keys.filter({ !captureIDs.contains($0) }) {
      retainedMenuBarPopoverLayers[windowID]?.removeFromSuperlayer()
      retainedMenuBarPopoverLayers[windowID] = nil
    }

    CATransaction.begin()
    CATransaction.setDisableActions(true)
    for capture in capturesForDisplay {
      let popoverLayer: CALayer
      if let existing = retainedMenuBarPopoverLayers[capture.target.windowID] {
        popoverLayer = existing
      } else {
        let created = CALayer()
        created.contentsGravity = .resize
        created.actions = disabledActions
        rootLayer.insertSublayer(created, above: snapshotLayer)
        retainedMenuBarPopoverLayers[capture.target.windowID] = created
        popoverLayer = created
      }
      popoverLayer.frame = convertToLocalRect(capture.target.frame).intersection(bounds)
      popoverLayer.contents = capture.image
      popoverLayer.contentsScale = capture.scaleFactor
      popoverLayer.isHidden = !WindowCaptureSelectionPolicy.shouldShowRetainedMenuBarPopover(
        isWindowStillOnScreen: retainedMenuBarPopoverWindowIDsStillOnScreen.contains(capture.target.windowID)
      )
    }
    CATransaction.commit()
  }

  private func refreshInteractionState() {
    switch interactionMode {
    case .manualRegion:
      hoveredWindowCandidate = nil
      hoveredElementRect = nil
      dimLayer.mask = nil
      if !isSelecting {
        selectionBorderLayer.isHidden = true
        updateCrosshairLayers()
      }
    case .smartElement:
      hoveredWindowCandidate = nil
      if !isSelecting {
        refreshElementHover()
      } else if !smartElementDidDrag {
        updateElementSelectionLayers()
      }
    case .applicationWindow:
      hoveredElementRect = nil
      refreshWindowHover()
    }
  }

  private func refreshWindowHover() {
    guard selectionEnabled, interactionMode == .applicationWindow else {
      hoveredWindowCandidate = nil
      updateApplicationSelectionLayers()
      return
    }
    let localPoint: CGPoint
    if hasPointerPosition {
      localPoint = currentMousePosition
    } else if let window {
      let mouseLocationInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
      localPoint = convert(mouseLocationInWindow, from: nil)
    } else {
      localPoint = currentMousePosition
    }
    updateWindowHover(at: localPoint)
  }

  /// A click made while the window list was still loading is replayed against
  /// the finished list instead of being silently dropped.
  private func replayWindowSelectionClick(at pending: PendingWindowSelectionClick, state: WindowSelectionLoadState) {
    if state == .ready, let candidate = windowSelectionSnapshot?.hitTest(at: pending.screenPoint) {
      deliverWindowSelection(candidate)
      return
    }
    beginManualFallbackSelection(at: pending.localPoint)
  }

  private func deliverWindowSelection(_ candidate: WindowSelectionCandidate) {
    guard !didDeliverWindowSelection else { return }
    didDeliverWindowSelection = true
    hoveredWindowCandidate = candidate
    updateApplicationSelectionLayers()
    delegate?.overlayView(self, didSelectWindow: candidate.target)
  }

  /// Application-window mode falls back to a normal area drag when no app
  /// window covers the click, so the gesture is never a dead end.
  private func beginManualFallbackSelection(at point: CGPoint) {
    interactionMode = .manualRegion
    isSelecting = isPrimaryMouseDown
    currentMousePosition = point
    hasPointerPosition = true
    applyActiveCursor()
    updateModeHint()
    delegate?.overlayView(self, manualSelectionBeganAt: point)
    if !isPrimaryMouseDown {
      updateCrosshairLayers()
    }
  }

  private func refreshElementHover() {
    guard selectionEnabled, interactionMode == .smartElement else {
      hoveredElementRect = nil
      updateElementSelectionLayers()
      return
    }
    let localPoint: CGPoint
    if let window {
      let mouseLocationInWindow = window.convertPoint(fromScreen: NSEvent.mouseLocation)
      localPoint = convert(mouseLocationInWindow, from: nil)
    } else {
      localPoint = currentMousePosition
    }
    updateElementHover(at: localPoint)
  }

  private func updateWindowHover(at point: CGPoint) {
    currentMousePosition = point
    hasPointerPosition = true
    let screenPoint = globalScreenPoint(fromLocal: point)
    hoveredWindowCandidate = windowSelectionSnapshot?.hitTest(at: screenPoint)
    if interactionMode == .applicationWindow {
      updateApplicationSelectionLayers()
    }
  }

  private func globalScreenPoint(fromLocal point: CGPoint) -> CGPoint {
    guard let window else { return NSEvent.mouseLocation }
    return window.convertPoint(toScreen: convert(point, to: nil))
  }

  private func updateElementHover(at point: CGPoint, immediately: Bool = false) {
    currentMousePosition = point
    guard interactionMode == .smartElement,
          let elementTargetResolver else {
      hoveredElementRect = nil
      updateElementSelectionLayers()
      return
    }

    let screenPoint: CGPoint
    if let window {
      screenPoint = window.convertPoint(toScreen: convert(point, to: nil))
    } else {
      screenPoint = point
    }
    guard immediately || isSelecting else {
      guard lastElementHoverPoint != screenPoint else { return }
      lastElementHoverPoint = screenPoint
      invalidatePendingElementHoverWork()
      let generation = elementHoverGeneration
      let work = DispatchWorkItem { [weak self] in
        guard let self,
              self.elementHoverGeneration == generation,
              !self.smartElementDidDrag,
              !self.isShowingSelectionActions else { return }
        self.pendingElementHoverWork = nil
        self.resolveElementHover(
          at: screenPoint,
          using: elementTargetResolver,
          expectedGeneration: generation
        )
      }
      pendingElementHoverWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
      return
    }
    invalidatePendingElementHoverWork()
    let generation = elementHoverGeneration
    resolveElementHover(
      at: screenPoint,
      using: elementTargetResolver,
      expectedGeneration: generation
    )
  }

  private func invalidatePendingElementHoverWork() {
    elementHoverGeneration &+= 1
    pendingElementHoverWork?.cancel()
    pendingElementHoverWork = nil
  }

  private func resolveElementHover(
    at screenPoint: CGPoint,
    using resolver: @escaping (CGPoint) -> CGRect?,
    expectedGeneration: UInt
  ) {
    guard elementHoverGeneration == expectedGeneration,
          interactionMode == .smartElement,
          !smartElementDidDrag,
          !isShowingSelectionActions else { return }
    let previous = hoveredElementRect
    let resolved = resolver(screenPoint)?.standardized

    // AX hit-testing can synchronously pump the main run loop. Pointer events
    // may therefore begin a manual drag while the resolver is still running.
    // Re-check ownership immediately before committing the result so an
    // in-flight recognition cannot restore its stale border after the drag
    // invalidated its generation.
    guard elementHoverGeneration == expectedGeneration,
          interactionMode == .smartElement,
          !smartElementDidDrag,
          !isShowingSelectionActions else { return }
    hoveredElementRect = resolved.flatMap { $0.isEmpty ? nil : $0 }
    if hoveredElementRect != nil {
      isAwaitingInitialSmartElementTarget = false
    }
    lastElementHoverPoint = screenPoint
    updateElementSelectionLayers()

    // AX providers can initially expose the containing group while the inner
    // element is being materialized. Re-query the same point twice after a
    // short delay so the user does not have to nudge the pointer.
    if let resolved,
       resolved == previous,
       elementHoverFollowUpDepth < 2 {
      elementHoverFollowUpDepth += 1
      invalidatePendingElementHoverWork()
      let generation = elementHoverGeneration
      let work = DispatchWorkItem { [weak self] in
        guard let self,
              self.elementHoverGeneration == generation,
              self.interactionMode == .smartElement,
              self.selectionEnabled,
              !self.smartElementDidDrag,
              !self.isShowingSelectionActions else { return }
        self.pendingElementHoverWork = nil
        self.resolveElementHover(
          at: screenPoint,
          using: resolver,
          expectedGeneration: generation
        )
      }
      pendingElementHoverWork = work
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    } else if resolved != previous {
      elementHoverFollowUpDepth = 0
    }
  }

  private func updateApplicationSelectionLayers() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)

    crosshairIndicatorLayer.isHidden = true
    horizontalCrosshairLayer.isHidden = true
    verticalCrosshairLayer.isHidden = true
    hideSizeIndicator()

    if let hoveredWindowCandidate {
      let localRect = convertToLocalRect(hoveredWindowCandidate.target.frame).intersection(bounds)
      if localRect.isEmpty {
        selectionBorderLayer.isHidden = true
        dimLayer.mask = nil
        insideSelectionOverlayLayer.isHidden = true
      } else {
        selectionBorderLayer.isHidden = false
        selectionBorderLayer.path = CGPath(rect: localRect, transform: nil)
        if showSelectionAreaOverlay {
          updateDimLayerMask(for: localRect)
          insideSelectionOverlayLayer.isHidden = true
        } else {
          dimLayer.mask = nil
          insideSelectionOverlayLayer.path = CGPath(rect: localRect, transform: nil)
          updateInsideOverlayAppearance(for: localRect)
          insideSelectionOverlayLayer.isHidden = false
        }
      }
    } else {
      selectionBorderLayer.isHidden = true
      dimLayer.mask = nil
      insideSelectionOverlayLayer.isHidden = true
    }

    CATransaction.commit()
    updateModeHint()
  }

  private func updateElementSelectionLayers() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)

    crosshairIndicatorLayer.isHidden = true
    horizontalCrosshairLayer.isHidden = true
    verticalCrosshairLayer.isHidden = true
    hideSizeIndicator()

    guard let hoveredElementRect else {
      selectionBorderLayer.isHidden = true
      dimLayer.mask = nil
      insideSelectionOverlayLayer.isHidden = true
      CATransaction.commit()
      return
    }

    let localRect = convertToLocalRect(hoveredElementRect).intersection(bounds)
    if localRect.isEmpty {
      selectionBorderLayer.isHidden = true
      dimLayer.mask = nil
      insideSelectionOverlayLayer.isHidden = true
    } else {
      selectionBorderLayer.isHidden = false
      selectionBorderLayer.path = CGPath(roundedRect: localRect.insetBy(dx: -1, dy: -1), cornerWidth: 5, cornerHeight: 5, transform: nil)
      selectionBorderLayer.strokeColor = NSColor.systemBlue.cgColor
      selectionBorderLayer.lineWidth = 3
      if showSelectionAreaOverlay {
        updateDimLayerMask(for: localRect)
        insideSelectionOverlayLayer.isHidden = true
      } else {
        dimLayer.mask = nil
        insideSelectionOverlayLayer.path = CGPath(rect: localRect, transform: nil)
        updateInsideOverlayAppearance(for: localRect)
        insideSelectionOverlayLayer.isHidden = false
      }
    }
    if !isAwaitingInitialSmartElementTarget, !isLivePassthroughInput {
      // The target mask/path is already installed in this disabled-animation
      // transaction, so revealing the layer cannot expose a full-screen dim
      // frame to WindowServer.
      dimLayer.isHidden = false
    }
    CATransaction.commit()
    updateModeHint()
  }

  private func convertToLocalRect(_ screenRect: CGRect) -> CGRect {
    guard let window else { return screenRect }
    return convert(window.convertFromScreen(screenRect), from: nil)
  }

  // MARK: - Mouse Events

  override func mouseDown(with event: NSEvent) {
    guard !isLivePassthroughInput else { return }
    handlePrimaryMouseDown(
      at: convert(event.locationInWindow, from: nil),
      clickCount: event.clickCount
    )
  }

  override func mouseDragged(with event: NSEvent) {
    guard !isLivePassthroughInput else { return }
    handlePrimaryMouseDragged(at: convert(event.locationInWindow, from: nil))
  }

  override func mouseUp(with event: NSEvent) {
    guard !isLivePassthroughInput else { return }
    handlePrimaryMouseUp(at: convert(event.locationInWindow, from: nil))
  }

  override func mouseMoved(with event: NSEvent) {
    guard !isLivePassthroughInput else { return }
    handlePrimaryMouseMoved(at: convert(event.locationInWindow, from: nil))
  }

  override func rightMouseDown(with _: NSEvent) {
    guard !isLivePassthroughInput, !isAnnotationSessionActive else { return }
    delegate?.overlayViewDidCancel(self)
  }

  // MARK: - Live Passthrough Input

  /// Feed a pointer event from the capture event tap (live-passthrough sessions only).
  /// `screenPoint` is in AppKit global coordinates; the shared point-based handlers keep
  /// tap-driven input on the exact same code path as the window-event fallback.
  func handleLivePassthroughMouseDown(atScreenPoint screenPoint: CGPoint) {
    guard isLivePassthroughInput, let localPoint = localPoint(fromScreenPoint: screenPoint) else { return }
    hasLivePassthroughPointerPosition = true
    handlePrimaryMouseDown(at: localPoint)
  }

  func handleLivePassthroughMouseDragged(atScreenPoint screenPoint: CGPoint) {
    guard isLivePassthroughInput, let localPoint = localPoint(fromScreenPoint: screenPoint) else { return }
    hasLivePassthroughPointerPosition = true
    handlePrimaryMouseDragged(at: localPoint)
  }

  func handleLivePassthroughMouseUp(atScreenPoint screenPoint: CGPoint) {
    guard isLivePassthroughInput, let localPoint = localPoint(fromScreenPoint: screenPoint) else { return }
    hasLivePassthroughPointerPosition = true
    handlePrimaryMouseUp(at: localPoint)
  }

  func handleLivePassthroughMouseMoved(atScreenPoint screenPoint: CGPoint) {
    guard isLivePassthroughInput, let localPoint = localPoint(fromScreenPoint: screenPoint) else { return }
    hasLivePassthroughPointerPosition = true
    handlePrimaryMouseMoved(at: localPoint)
  }

  private func localPoint(fromScreenPoint screenPoint: CGPoint) -> CGPoint? {
    guard let window else { return nil }
    return convert(window.convertPoint(fromScreen: screenPoint), from: nil)
  }

  // MARK: - Shared Mouse Handling

  private func handlePrimaryMouseDown(at point: CGPoint, clickCount: Int = 1) {
    currentMousePosition = point
    hasPointerPosition = true
    if isAnnotationSessionActive {
      // The canvas owns frame interactions during the in-place annotation
      // session; the overlay must not start reselect/move gestures underneath
      // it when the pointer lands on the border or handles.
      return
    }
    if !isShowingSelectionActions {
      didDeliverWindowSelection = false
    }
    isPrimaryMouseDown = true
    if let areaWindow = window as? AreaSelectionWindow {
      DiagnosticLogger.shared.log(
        .debug,
        .capture,
        "Area selection mouseDown received",
        context: [
          "displayID": "\(areaWindow.displayID.map(String.init(describing:)) ?? "nil")",
          "selectionEnabled": "\(selectionEnabled)",
          "point": "\(point)",
          "interactionMode": "\(interactionMode)",
        ]
      )
    }
    if isShowingSelectionActions {
      delegate?.overlayViewDidRequestDisplayActivation(self)
      if clickCount >= 2 {
        delegate?.overlayView(self, didRequestAction: recordingSelectionActionBar == nil ? .copy : .recordingStart)
        return
      }
      if recordingSelectionConfiguration?.windowOnly == true, let finalizedSelectionRect,
         finalizedSelectionRect.contains(point) || hitTestSelectionHandle(at: point) != nil {
        return
      }
      if let handle = hitTestSelectionHandle(at: point), let finalizedSelectionRect {
        finalizedSelectionDrag = .resize(
          handle: handle,
          startPoint: point,
          originalRect: finalizedSelectionRect
        )
      } else if let finalizedSelectionRect, finalizedSelectionRect.contains(point) {
        finalizedSelectionDrag = .move(startPoint: point, originalRect: finalizedSelectionRect)
      } else {
        // A drag that starts outside the current frame begins a fresh area
        // selection, matching PixPin's quick reselect gesture.
        hideSelectionResult()
        isSelecting = true
        selectionEnabled = true
        switch interactionMode {
        case .manualRegion:
          delegate?.overlayView(self, manualSelectionBeganAt: point)
        case .smartElement:
          isSelecting = true
          smartElementDragStart = point
          smartElementDragActive = true
          smartElementDidDrag = false
          updateElementHover(at: point)
        case .applicationWindow:
          handleApplicationWindowClick(at: point)
        }
      }
      return
    }
    guard selectionEnabled else {
      if interactionMode == .manualRegion {
        pendingSelectionStartPoint = point
        // Backdrop snapshot is still being prepared for this display. Ask the controller to
        // enable live-fallback selection so the click isn't silently dropped if the user
        // releases before the snapshot arrives. The lazy snapshot continues in the background
        // and will replace the live view via applyBackdrop() once ready.
        delegate?.overlayViewDidRequestImmediateManualSelection(self)
      }
      return
    }
    applyActiveCursor()
    switch interactionMode {
    case .manualRegion:
      isSelecting = true
      delegate?.overlayView(self, manualSelectionBeganAt: point)
    case .smartElement:
      isSelecting = true
      smartElementDragStart = point
      smartElementDragActive = true
      smartElementDidDrag = false
      updateElementHover(at: point)
    case .applicationWindow:
      handleApplicationWindowClick(at: point)
    }
  }

  private func handleApplicationWindowClick(at point: CGPoint) {
    updateWindowHover(at: point)
    guard hoveredWindowCandidate == nil else { return }
    switch windowSelectionLoadState {
    case .ready, .failed:
      beginManualFallbackSelection(at: point)
    case .loading:
      // Keep the original click so the finished window list can answer it
      // even if the pointer has moved elsewhere by then.
      if pendingWindowSelectionClick == nil {
        pendingWindowSelectionClick = PendingWindowSelectionClick(
          localPoint: point,
          screenPoint: globalScreenPoint(fromLocal: point)
        )
      }
      updateModeHint()
    }
  }

  @discardableResult
  func confirmApplicationWindowSelectionIfNeeded(for event: NSEvent) -> Bool {
    // Return (36) and keypad Enter (76), matching Carbon's virtual key codes.
    guard event.keyCode == 36 || event.keyCode == 76,
          event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
          selectionEnabled,
          interactionMode == .applicationWindow,
          !isShowingSelectionActions,
          !isAnnotationSessionActive
    else { return false }
    let localPoint = hasPointerPosition ? currentMousePosition : currentLocalMousePoint()
    let screenPoint = globalScreenPoint(fromLocal: localPoint)
    switch windowSelectionLoadState {
    case .ready:
      if let candidate = windowSelectionSnapshot?.hitTest(at: screenPoint) {
        deliverWindowSelection(candidate)
      } else {
        beginManualFallbackSelection(at: localPoint)
      }
    case .failed:
      beginManualFallbackSelection(at: localPoint)
    case .loading:
      if pendingWindowSelectionClick == nil {
        pendingWindowSelectionClick = PendingWindowSelectionClick(
          localPoint: localPoint,
          screenPoint: screenPoint
        )
      }
      updateModeHint()
    }
    return true
  }

  private func handlePrimaryMouseDragged(at point: CGPoint) {
    currentMousePosition = point
    hasPointerPosition = true
    if isAnnotationSessionActive { return }
    if isShowingSelectionActions {
      guard let drag = finalizedSelectionDrag else { return }
      let updatedRect: CGRect
      switch drag {
      case .move(let startPoint, let originalRect):
        updatedRect = originalRect.offsetBy(
          dx: point.x - startPoint.x,
          dy: point.y - startPoint.y
        )
      case .resize(let handle, let startPoint, let originalRect):
        updatedRect = resizedSelectionRect(
          handle: handle,
          originalRect: originalRect,
          delta: CGPoint(x: point.x - startPoint.x, y: point.y - startPoint.y)
        )
      }
      delegate?.overlayView(self, didChangeSelectionRect: updatedRect)
      return
    }
    guard selectionEnabled else {
      if pendingSelectionStartPoint != nil {
        currentMousePosition = point
      }
      return
    }
    applyActiveCursor()
    switch interactionMode {
    case .manualRegion:
      guard isSelecting else { return }
      delegate?.overlayView(self, manualSelectionChangedTo: point)
      updateMagnifier(at: point)
    case .smartElement:
      guard isSelecting, smartElementDragActive, let dragStart = smartElementDragStart else { return }
      if !smartElementDidDrag {
        let dx = point.x - dragStart.x
        let dy = point.y - dragStart.y
        if hypot(dx, dy) >= Self.smartElementDragThreshold {
          smartElementDidDrag = true
          isAwaitingInitialSmartElementTarget = false
          invalidatePendingElementHoverWork()
          hoveredElementRect = nil
          elementHoverFollowUpDepth = 0
          delegate?.overlayView(self, manualSelectionBeganAt: dragStart)
        }
      }
      if smartElementDidDrag {
        delegate?.overlayView(self, manualSelectionChangedTo: point)
      } else {
        updateElementHover(at: point)
      }
    case .applicationWindow:
      updateWindowHover(at: point)
    }
  }

  private func handlePrimaryMouseUp(at point: CGPoint) {
    currentMousePosition = point
    hasPointerPosition = true
    isPrimaryMouseDown = false
    if isAnnotationSessionActive { return }
    if isShowingSelectionActions {
      finalizedSelectionDrag = nil
      return
    }
    guard selectionEnabled else {
      pendingSelectionStartPoint = nil
      return
    }

    switch interactionMode {
    case .manualRegion:
      guard isSelecting else { return }
      isSelecting = false

      delegate?.overlayView(self, manualSelectionEndedAt: point)
    case .smartElement:
      guard isSelecting, smartElementDragActive else { return }
      isSelecting = false
      let didDrag = smartElementDidDrag
      if didDrag {
        invalidatePendingElementHoverWork()
        hoveredElementRect = nil
        elementHoverFollowUpDepth = 0
      }
      smartElementDragStart = nil
      smartElementDragActive = false
      smartElementDidDrag = false
      if didDrag {
        delegate?.overlayView(self, manualSelectionEndedAt: point)
      } else {
        updateElementHover(at: point, immediately: true)
        if let hoveredElementRect {
          // The resolver returns screen coordinates; the delegate accepts view coordinates.
          delegate?.overlayView(self, didSelectRect: convertToLocalRect(hoveredElementRect))
        }
      }
    case .applicationWindow:
      switch windowSelectionLoadState {
      case .ready:
        if didDeliverWindowSelection {
          didDeliverWindowSelection = false
          return
        }
        updateWindowHover(at: point)
        if let hoveredWindowCandidate {
          deliverWindowSelection(hoveredWindowCandidate)
        } else {
          updateModeHint()
        }
      case .failed:
        if let pending = pendingWindowSelectionClick {
          pendingWindowSelectionClick = nil
          beginManualFallbackSelection(at: pending.localPoint)
        } else {
          beginManualFallbackSelection(at: point)
        }
      case .loading:
        // The click outlives the gesture; keep the original down point and
        // replay it once the list arrives (or fails).
        if pendingWindowSelectionClick == nil {
          pendingWindowSelectionClick = PendingWindowSelectionClick(
            localPoint: point,
            screenPoint: globalScreenPoint(fromLocal: point)
          )
        }
        updateModeHint()
      }
    }
  }

  private func handlePrimaryMouseMoved(at point: CGPoint) {
    currentMousePosition = point
    hasPointerPosition = true
    applyActiveCursor()
    if isShowingSelectionActions {
      return
    }
    updateCoordinateIndicator(at: point)
    updateCursorProxy()
    guard selectionEnabled else { return }
    switch interactionMode {
    case .manualRegion:
      if !isSelecting {
        updateCrosshairLayers()
        updateMagnifier(at: point)
      }
    case .smartElement:
      if !isSelecting {
        updateElementHover(at: point)
      }
    case .applicationWindow:
      updateWindowHover(at: point)
    }
  }

  private var activeCursor: NSCursor {
    switch interactionMode {
    case .manualRegion:
      guard selectionEnabled else { return .arrow }
      return selectionCrosshairCursor
    case .smartElement:
      guard selectionEnabled else { return .arrow }
      return selectionCrosshairCursor
    case .applicationWindow:
      guard selectionEnabled else { return .arrow }
      return NSCursor.applicationWindowCursor
    }
  }

  private var selectionCrosshairCursor: NSCursor {
    showSelectionAreaOverlay
      ? NSCursor.vectorScreenshotCrosshairLight
      : NSCursor.vectorScreenshotCrosshairHighContrast
  }

  var isManualSelectionInProgress: Bool {
    interactionMode == .manualRegion && isSelecting
  }

  private func resizedSelectionRect(
    handle: SelectionHandle,
    originalRect: CGRect,
    delta: CGPoint
  ) -> CGRect {
    var minX = originalRect.minX
    var maxX = originalRect.maxX
    var minY = originalRect.minY
    var maxY = originalRect.maxY

    switch handle {
    case .topLeft:
      minX += delta.x
      maxY += delta.y
    case .top:
      maxY += delta.y
    case .topRight:
      maxX += delta.x
      maxY += delta.y
    case .right:
      maxX += delta.x
    case .bottomRight:
      maxX += delta.x
      minY += delta.y
    case .bottom:
      minY += delta.y
    case .bottomLeft:
      minX += delta.x
      minY += delta.y
    case .left:
      minX += delta.x
    }

    let minimumSize: CGFloat = 4
    switch handle {
    case .topLeft, .bottomLeft, .left:
      minX = min(minX, maxX - minimumSize)
    default:
      maxX = max(maxX, minX + minimumSize)
    }
    switch handle {
    case .bottomLeft, .bottom, .bottomRight:
      minY = min(minY, maxY - minimumSize)
    default:
      maxY = max(maxY, minY + minimumSize)
    }
    return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).standardized
  }
}

// MARK: - Recreated macOS Crosshair Cursors

@MainActor
extension NSCursor {
  static let vectorScreenshotCrosshairHighContrast: NSCursor = {
    let size = NSSize(width: 32, height: 32)
    let image = NSImage(size: size)
    image.isTemplate = false

    image.lockFocus()
    NSColor.clear.set()
    NSRect(origin: .zero, size: size).fill()

    let verticalPath = NSBezierPath()
    // Bottom segment (y: 5 to 16)
    verticalPath.move(to: NSPoint(x: 15.5, y: 5))
    verticalPath.line(to: NSPoint(x: 15.5, y: 16))
    // Top segment (y: 17 to 28)
    verticalPath.move(to: NSPoint(x: 15.5, y: 17))
    verticalPath.line(to: NSPoint(x: 15.5, y: 28))

    let horizontalPath = NSBezierPath()
    // Left segment (x: 4 to 15)
    horizontalPath.move(to: NSPoint(x: 4, y: 16.5))
    horizontalPath.line(to: NSPoint(x: 15, y: 16.5))
    // Right segment (x: 16 to 27)
    horizontalPath.move(to: NSPoint(x: 16, y: 16.5))
    horizontalPath.line(to: NSPoint(x: 27, y: 16.5))

    let circleRect = NSRect(x: 9.5, y: 10.5, width: 12.0, height: 12.0)
    let circlePath = NSBezierPath(ovalIn: circleRect)

    // Circle fill (no shadow) - black with alpha 0.15 matching native A=38
    NSColor.black.withAlphaComponent(0.15).setFill()
    circlePath.fill()

    // Configure white shadow for high contrast on dark backgrounds
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.white.withAlphaComponent(0.65)
    shadow.shadowOffset = .zero
    shadow.shadowBlurRadius = 1.5

    NSGraphicsContext.current?.saveGraphicsState()
    shadow.set()

    // Draw dark core lines (width 1.0) with shadow - white 0.20, alpha 0.85 matching native (51,51,51,217)
    let lineColor = NSColor(white: 0.20, alpha: 0.85)
    lineColor.setStroke()
    verticalPath.lineWidth = 1.0
    verticalPath.stroke()
    horizontalPath.lineWidth = 1.0
    horizontalPath.stroke()

    // Circle dark stroke - black with alpha 0.32 matching native A=81
    NSColor.black.withAlphaComponent(0.32).setStroke()
    circlePath.lineWidth = 1.0
    circlePath.stroke()

    NSGraphicsContext.current?.restoreGraphicsState()

    image.unlockFocus()
    return NSCursor(image: image, hotSpot: NSPoint(x: 15, y: 15))
  }()

  static let vectorScreenshotCrosshairLight: NSCursor = {
    let size = NSSize(width: 32, height: 32)
    let image = NSImage(size: size)
    image.isTemplate = false

    image.lockFocus()
    NSColor.clear.set()
    NSRect(origin: .zero, size: size).fill()

    let verticalPath = NSBezierPath()
    // Bottom segment (y: 5 to 16)
    verticalPath.move(to: NSPoint(x: 15.5, y: 5))
    verticalPath.line(to: NSPoint(x: 15.5, y: 16))
    // Top segment (y: 17 to 28)
    verticalPath.move(to: NSPoint(x: 15.5, y: 17))
    verticalPath.line(to: NSPoint(x: 15.5, y: 28))

    let horizontalPath = NSBezierPath()
    // Left segment (x: 4 to 15)
    horizontalPath.move(to: NSPoint(x: 4, y: 16.5))
    horizontalPath.line(to: NSPoint(x: 15, y: 16.5))
    // Right segment (x: 16 to 27)
    horizontalPath.move(to: NSPoint(x: 16, y: 16.5))
    horizontalPath.line(to: NSPoint(x: 27, y: 16.5))

    let circleRect = NSRect(x: 9.5, y: 10.5, width: 12.0, height: 12.0)
    let circlePath = NSBezierPath(ovalIn: circleRect)

    let lightColor = NSColor.white

    // Circle fill (no shadow)
    lightColor.withAlphaComponent(0.15).setFill()
    circlePath.fill()

    // Configure black shadow for white lines
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowOffset = NSSize(width: 0, height: -1.0)
    shadow.shadowBlurRadius = 1.0

    NSGraphicsContext.current?.saveGraphicsState()
    shadow.set()

    // Draw clean single light-colored line with shadow
    lightColor.withAlphaComponent(0.85).setStroke()
    verticalPath.lineWidth = 1.0
    verticalPath.stroke()
    horizontalPath.lineWidth = 1.0
    horizontalPath.stroke()

    // Circle stroke - white with alpha 0.30 matching native A=81 proportion
    lightColor.withAlphaComponent(0.30).setStroke()
    circlePath.lineWidth = 1.0
    circlePath.stroke()

    NSGraphicsContext.current?.restoreGraphicsState()

    image.unlockFocus()
    return NSCursor(image: image, hotSpot: NSPoint(x: 15, y: 15))
  }()

  static let applicationWindowCursor: NSCursor = {
    let pointSize: CGFloat = 16
    let baseConfig = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
    let whiteConfig = baseConfig.applying(
      NSImage.SymbolConfiguration(paletteColors: [.white])
    )
    let blackConfig = baseConfig.applying(
      NSImage.SymbolConfiguration(paletteColors: [.black])
    )

    guard
      let whiteSymbol = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(whiteConfig),
      let blackSymbol = NSImage(systemSymbolName: "camera.fill", accessibilityDescription: nil)?
      .withSymbolConfiguration(blackConfig)
    else {
      return .pointingHand
    }

    let padding: CGFloat = 5
    let canvasSize = NSSize(
      width: whiteSymbol.size.width + padding * 2,
      height: whiteSymbol.size.height + padding * 2
    )
    let composed = NSImage(size: canvasSize)
    composed.lockFocus()

    // Stamp the black symbol at 1px offsets around the center to form a dark
    // outline halo. This guarantees contrast against both bright and dark
    // window backgrounds without relying on a soft shadow that can wash out
    // against pure white.
    let haloOffsets: [(CGFloat, CGFloat)] = [
      (-1, 0), (1, 0), (0, -1), (0, 1),
      (-1, -1), (1, -1), (-1, 1), (1, 1),
    ]
    for (dx, dy) in haloOffsets {
      blackSymbol.draw(
        at: NSPoint(x: padding + dx, y: padding + dy),
        from: .zero,
        operation: .sourceOver,
        fraction: 1.0
      )
    }

    whiteSymbol.draw(
      at: NSPoint(x: padding, y: padding),
      from: .zero,
      operation: .sourceOver,
      fraction: 1.0
    )

    composed.unlockFocus()

    return NSCursor(
      image: composed,
      hotSpot: NSPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
    )
  }()
}
