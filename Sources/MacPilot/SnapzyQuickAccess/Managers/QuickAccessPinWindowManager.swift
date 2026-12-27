//
//  QuickAccessPinWindowManager.swift
//  Snapzy
//
//  Manages independent always-on-top pinned screenshot windows.
//
//  This is the app's single pin surface: screenshots pinned from the Quick
//  Access card, the area-selection toolbar, the clipboard-pin shortcut and the
//  "pin after capture" setting all land on the same window.
//

import AppKit
import SwiftUI

private struct QuickAccessPinAnnotationSnapshot: @unchecked Sendable {
  let image: CGImage
  let annotations: [SmartAnnotation]
  let styles: [SmartAnnotationStyle]
}

@MainActor
final class QuickAccessPinWindowManager {
  static let shared = QuickAccessPinWindowManager()

  /// Corner shape every pin is drawn with, read from the capture settings.
  /// Pins created after a change pick it up at `show()`, and open pins re-shape
  /// here and now — the alternative is a setting that only works after the user
  /// unpins and pins again.
  var cornerStyle: ScreenCapturePinCornerStyle = .rounded {
    didSet {
      guard oldValue != cornerStyle else { return }
      for controller in controllers.values {
        controller.applyCornerStyle(cornerStyle)
      }
    }
  }

  private var controllers: [UUID: QuickAccessPinWindowController] = [:]
  private var activeDragFiles: Set<URL> = []
  private var lastEscapeAt: Date?
  private var lastEscapeEventTimestamp: TimeInterval?

  private init() {}

  @discardableResult
  func show(
    item: QuickAccessItem,
    language: AppLanguage = .system,
    onUserClose: @escaping (UUID) -> Void
  ) -> Bool {
    guard !item.isVideo else { return false }

    if let controller = controllers[item.id] {
      controller.update(item: item)
      controller.orderFront()
      return true
    }

    let controller = QuickAccessPinWindowController(item: item, language: language)
    controller.onUserClose = { [weak self] id in
      self?.controllers[id] = nil
      onUserClose(id)
    }
    controllers[item.id] = controller
    controller.show()
    return true
  }

  /// Pin an in-memory image (clipboard paste, annotated capture). The pin is
  /// transient: it never joins the Quick Access card stack, so callers that
  /// need lifecycle control pass `onUserClose`.
  @discardableResult
  func showImage(
    _ image: CGImage,
    scaleFactor: CGFloat = 1,
    at anchorRect: CGRect? = nil,
    language: AppLanguage = .system,
    onUserClose: ((UUID) -> Void)? = nil
  ) -> UUID {
    let controller = QuickAccessPinWindowController(
      image: image,
      scaleFactor: scaleFactor,
      anchorRect: anchorRect,
      language: language
    )
    let id = controller.id
    controller.onUserClose = { [weak self] closedId in
      self?.controllers[closedId] = nil
      onUserClose?(closedId)
    }
    controllers[id] = controller
    controller.show()
    return id
  }

  /// Pin clipboard text as a floating card.
  @discardableResult
  func showText(
    _ text: String,
    language: AppLanguage = .system,
    onUserClose: ((UUID) -> Void)? = nil
  ) -> UUID? {
    guard !text.isEmpty else { return nil }
    let controller = QuickAccessPinWindowController(text: text, language: language)
    let id = controller.id
    controller.onUserClose = { [weak self] closedId in
      self?.controllers[closedId] = nil
      onUserClose?(closedId)
    }
    controllers[id] = controller
    controller.show()
    return id
  }

  func update(item: QuickAccessItem, imageOverride: NSImage? = nil) {
    controllers[item.id]?.update(item: item, imageOverride: imageOverride)
  }

  func close(id: UUID) {
    controllers.removeValue(forKey: id)?.close()
  }

  /// Silent teardown used by the Quick Access stack when the panel is cleared.
  func closeAll() {
    let all = Array(controllers.values)
    controllers.removeAll()
    for controller in all {
      controller.close()
    }
  }

  /// User-initiated teardown (double ESC): every pin runs its normal close
  /// path so pinned Quick Access cards unpin with their windows.
  func dismissAllFromUser() {
    for controller in Array(controllers.values) {
      controller.requestUserClose()
    }
  }

  func suspendAllMouseMonitors() {
    for controller in controllers.values {
      controller.suspendMouseMonitors()
    }
  }

  func resumeAllMouseMonitors() {
    for controller in controllers.values {
      controller.resumeMouseMonitors()
    }
  }

  /// A pin (or an in-flight drag file) still depends on this path; orphan temp
  /// cleanup must leave it alone until the pin closes or the drag finishes.
  func isHoldingFile(_ url: URL) -> Bool {
    let key = url.standardizedFileURL
    if activeDragFiles.contains(key) { return true }
    return controllers.values.contains { $0.holdsFile(key) }
  }

  func retainDragFile(_ url: URL) {
    activeDragFiles.insert(url.standardizedFileURL)
  }

  func releaseDragFile(_ url: URL) {
    activeDragFiles.remove(url.standardizedFileURL)
    TempCaptureManager.shared.reclaimPendingIfReleased()
  }

  func showPinExportFailed(language: AppLanguage) {
    let error = NSError(
      domain: "MacPilot.PinDrag",
      code: -1,
      userInfo: [NSLocalizedDescriptionKey: AppText.value("qaPinExportFailed", language: language)]
    )
    guard !SmartCaptureToast.isTestHost else { return }
    SmartCaptureToast.shared.showFailure(error: error, language: language)
  }

  /// Records an ESC press on a pin and reports whether it completed the
  /// double-press window that dismisses every pin.
  func registerEscapePress() -> Bool {
    registerEscapePress(now: Date())
  }

  func registerEscapePress(now: Date) -> Bool {
    guard QuickAccessPinEscapeRouting.shouldDismissPins(lastEscapeAt: lastEscapeAt, now: now) else {
      lastEscapeAt = now
      return false
    }
    lastEscapeAt = nil
    return true
  }

  /// Single entry point for every pin's Esc monitor. The same physical key
  /// event reaches several monitors; the timestamp guard lets it advance the
  /// shared double-press state once, and the router picks one topmost exposed,
  /// unlocked pin as the sole target.
  @discardableResult
  func routeEscape(eventTimestamp: TimeInterval, sourceWindow: NSWindow? = nil) -> Bool {
    if let lastEscapeEventTimestamp, abs(eventTimestamp - lastEscapeEventTimestamp) < 0.001 {
      return true
    }
    guard let target = escapeTarget(preferring: sourceWindow) else { return false }
    lastEscapeEventTimestamp = eventTimestamp
    if registerEscapePress() {
      dismissAllFromUser()
    } else {
      target.requestUserClose()
    }
    return true
  }

  private func escapeTarget(preferring sourceWindow: NSWindow?) -> QuickAccessPinWindowController? {
    let candidates = controllers.values.filter { $0.isVisible && !$0.isLocked }
    guard !candidates.isEmpty else { return nil }
    let surfaces = QuickAccessPinHoverCoverage.liveSurfaces()
    let exposed = candidates.filter { !$0.isCovered(by: surfaces) }
    guard !exposed.isEmpty else { return nil }
    if let sourceWindow,
       let source = exposed.first(where: { $0.window === sourceWindow }),
       sourceWindow.isKeyWindow {
      return source
    }
    if let key = exposed.first(where: { $0.isKeyWindow }) {
      return key
    }
    let ordered = NSApp.orderedWindows
    return exposed.sorted { lhs, rhs in
      let leftIndex = ordered.firstIndex(of: lhs.window) ?? Int.max
      let rightIndex = ordered.firstIndex(of: rhs.window) ?? Int.max
      if leftIndex != rightIndex { return leftIndex < rightIndex }
      return lhs.window.windowNumber > rhs.window.windowNumber
    }.first
  }
}

/// 双击 ESC 退出贴图的时间窗判定（可测纯函数）：两次 ESC 间隔不超过
/// `doublePressInterval` 视为「连按两次」。
enum QuickAccessPinEscapeRouting {
  static let doublePressInterval: TimeInterval = 0.8

  static func shouldDismissPins(lastEscapeAt: Date?, now: Date) -> Bool {
    guard let lastEscapeAt, now >= lastEscapeAt else { return false }
    return now.timeIntervalSince(lastEscapeAt) <= doublePressInterval
  }
}

@MainActor
private final class QuickAccessPinWindowController: NSObject {
  var onUserClose: ((UUID) -> Void)?

  let id: UUID
  private let state: QuickAccessPinWindowState
  fileprivate let window: QuickAccessPinWindow
  private let language: AppLanguage

  private var annotationHostView: NSView?
  private var savedFrameBeforeAnnotation: NSRect?
  private var annotationSessionID: UUID?
  private var annotationRenderSessionID: UUID?
  private var targetZoomFactor: CGFloat = 1
  private var zoomTimer: Timer?
  private var lastZoomFrameTime: TimeInterval?
  private var zoomCenter: CGPoint?

  init(item: QuickAccessItem, language: AppLanguage) {
    id = item.id
    self.language = language

    let image = Self.loadImage(for: item)
    let screen = ScreenUtility.activeScreen()
    let sizes = QuickAccessPinWindowSizing.sizes(for: image.size, on: screen)
    let pinState = QuickAccessPinWindowState(
      id: item.id,
      url: item.url,
      image: image,
      thumbnail: item.thumbnail,
      baseSize: sizes.base,
      maxSize: sizes.max,
      language: language
    )
    state = pinState

    let frame = QuickAccessPinWindowSizing.centeredFrame(size: pinState.displaySize, on: screen)
    window = QuickAccessPinWindow(contentRect: frame, state: pinState)
    super.init()
    window.contentView = hostingView(size: pinState.displaySize)
    configureWindowCallbacks()
  }

  /// Pin an in-memory image. `anchorRect` places the pin back over the screen
  /// region it was captured from; `nil` centers it on the active screen.
  init(image cgImage: CGImage, scaleFactor: CGFloat, anchorRect: CGRect?, language: AppLanguage) {
    id = UUID()
    self.language = language

    let scale = max(0.25, scaleFactor)
    let pointSize = CGSize(
      width: CGFloat(cgImage.width) / scale,
      height: CGFloat(cgImage.height) / scale
    )
    let image = NSImage(cgImage: cgImage, size: pointSize)
    let screen = anchorRect
      .flatMap { rect in NSScreen.screens.first { $0.frame.intersects(rect) } }
      ?? ScreenUtility.activeScreen()
    let sizes = QuickAccessPinWindowSizing.sizes(for: pointSize, on: screen)
    let pinState = QuickAccessPinWindowState(
      id: id,
      // Reserved temp path: it names the drag-out file, and is only written
      // when the user actually drags the pin into another app.
      url: TempCaptureManager.shared.makeScreenshotURL(),
      image: image,
      thumbnail: image,
      baseSize: sizes.base,
      maxSize: sizes.max,
      language: language
    )
    state = pinState

    let frame = Self.frame(anchorRect: anchorRect, size: pinState.displaySize, on: screen)
    window = QuickAccessPinWindow(contentRect: frame, state: pinState)
    super.init()
    window.contentView = hostingView(size: pinState.displaySize)
    configureWindowCallbacks()
  }

  init(text: String, language: AppLanguage) {
    id = UUID()
    self.language = language

    let size = QuickAccessPinTextMetrics.baseSize(for: text)
    let pinState = QuickAccessPinWindowState(id: id, text: text, baseSize: size, language: language)
    state = pinState

    let pointer = NSEvent.mouseLocation
    let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? ScreenUtility.activeScreen()
    let frame = Self.frame(near: pointer, size: size, on: screen)
    window = QuickAccessPinWindow(contentRect: frame, state: pinState)
    super.init()
    window.contentView = hostingView(size: size)
    configureWindowCallbacks()
  }

  func show() {
    window.alphaValue = 1.0
    // The window comes up with whatever the setting says now, not with the
    // rounded default its own initialiser baked in.
    applyCornerStyle(QuickAccessPinWindowManager.shared.cornerStyle)
    orderFront()
  }

  /// Reshapes the pin in place.  Both surfaces need it: the panel's layer and
  /// native shadow via AppKit, the image clip and hairline via the observable
  /// state the SwiftUI surface already reads.
  func applyCornerStyle(_ style: ScreenCapturePinCornerStyle) {
    state.cornerStyle = style
    window.applyCornerRadius(style.cornerRadius)
  }

  func orderFront() {
    window.orderFrontRegardless()
    window.updateMousePassthrough()
  }

  func update(item: QuickAccessItem, imageOverride: NSImage? = nil) {
    stopZoomAnimationLoop()
    let image = imageOverride ?? Self.loadImage(for: item)
    let needsExport = imageOverride != nil || !FileManager.default.fileExists(atPath: item.url.path)
    let screen = window.screen ?? ScreenUtility.activeScreen()
    let sizes = QuickAccessPinWindowSizing.sizes(for: image.size, on: screen)
    let newSize = state.update(
      url: item.url,
      image: image,
      thumbnail: item.thumbnail,
      baseSize: sizes.base,
      maxSize: sizes.max,
      requiresImageExport: needsExport
    )
    targetZoomFactor = state.zoomFactor
    resize(to: newSize, animated: false)
  }

  func close() {
    stopZoomAnimationLoop()
    annotationHostView = nil
    window.close()
  }

  func requestUserClose() {
    handleUserClose()
  }

  func suspendMouseMonitors() {
    window.suspendMouseMonitors()
  }

  func resumeMouseMonitors() {
    window.resumeMouseMonitors()
  }

  var isVisible: Bool { window.isVisible }
  var isLocked: Bool { state.isLocked }
  var isKeyWindow: Bool { window.isKeyWindow }

  func holdsFile(_ url: URL) -> Bool {
    guard let stateURL = state.url?.standardizedFileURL else { return false }
    return stateURL == url
  }

  func isCovered(by surfaces: [QuickAccessPinHoverCoverage.Surface]) -> Bool {
    guard let number = CGWindowID.identifiable(window.windowNumber) else { return false }
    let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
    return !QuickAccessPinHoverCoverage.isPinExposed(
      at: center,
      pinWindowNumber: number,
      surfaces: surfaces
    )
  }

  // MARK: - Window wiring

  private func configureWindowCallbacks() {
    window.onZoomStepRequested = { [weak self] step in
      self?.handleZoomStep(step)
    }
  }

  private func hostingView(size: CGSize) -> QuickAccessPinHostingView {
    let view = QuickAccessPinWindowView(
      state: state,
      onClose: { [weak self] in
        self?.handleUserClose()
      },
      onDoubleClick: { [weak self] in
        self?.copyToPasteboard()
      },
      onContextMenu: { [weak self] event in
        self?.presentContextMenu(with: event)
      },
      onZoomSizeChange: { [weak self] _, animated in
        self?.resizeForCurrentZoom(animated: animated)
      },
      onLockChanged: { [weak self] in
        self?.window.updateMousePassthrough()
      }
    )
    let hostingView = QuickAccessPinHostingView(rootView: view)
    hostingView.onMagnify = { [weak self] magnification in
      self?.window.requestMagnifyZoom(magnification: magnification)
    }
    hostingView.frame = NSRect(origin: .zero, size: size)
    return hostingView
  }

  private func handleUserClose() {
    QuickAccessManager.shared.setWindowOpen(id: id, isOpen: false)
    close()
    onUserClose?(id)
  }

  // MARK: - Pin actions (shared by the context menu and double-click)

  private func copyToPasteboard() {
    if let text = state.text {
      _ = QuickAccessPinTextCopy.deliver(
        text,
        to: .general,
        onFallback: { fallback in
          SmartCaptureClipboard.showCopyFallback(fallback, language: language)
        }
      )
      return
    }
    guard let image = state.image else { return }
    if let cgImage = Self.cgImage(from: image) {
      if !SmartCaptureClipboard.copy(image: cgImage) {
        showAnnotationClipboardFailure()
      }
    } else {
      let pasteboard = NSPasteboard.general
      pasteboard.clearContents()
      if !pasteboard.writeObjects([image]) {
        showAnnotationClipboardFailure()
      }
    }
  }

  private func recognizeText() {
    guard let image = state.image, let cgImage = Self.cgImage(from: image) else { return }
    let generation = NSPasteboard.general.changeCount
    Task { [weak self] in
      guard let self else { return }
      let text: String
      do {
        text = try await SmartOCRService.recognize(image: cgImage)
      } catch {
        SmartCaptureToast.shared.showOCRFailed(error: error, language: self.language)
        return
      }
      guard !text.isEmpty else {
        SmartCaptureToast.shared.showOCRNoText(language: self.language)
        return
      }
      _ = QuickAccessPinTextCopy.deliver(
        text,
        expectedChangeCount: generation,
        to: .general,
        onCopied: { _ in
          SmartCaptureToast.shared.showOCRCopied(text: text, language: self.language)
        },
        onFallback: { fallback in
          SmartCaptureClipboard.showCopyFallback(fallback, language: self.language)
        }
      )
    }
  }

  private func uploadImage() {
    guard let image = state.image, let cgImage = Self.cgImage(from: image) else { return }
    let language = self.language
    guard ImageHostingUploadCoordinator.confirm(image: cgImage, language: language) else { return }
    guard ImageHostingUploadHUD.shared.begin(language: language) else {
      showMessage(
        title: AppText.value("scImageHostingUploadFailed", language: language),
        message: ImageHostingError.uploadInProgress.localizedDescription(language: language)
      )
      return
    }
    let progressHandler = ImageHostingUploadHUD.makeProgressHandler(language: language)
    Task { @MainActor in
      do {
        let result = try await ImageHostingUploadCoordinator.upload(
          image: cgImage,
          onProgress: progressHandler
        )
        ImageHostingUploadHUD.shared.succeed(url: result.publicURL, language: language)
      } catch {
        ImageHostingUploadHUD.shared.fail(error: error, language: language)
      }
    }
  }

  /// Annotate the pinned image in place: the pin window plays host to the
  /// annotation editor and swaps back to the pin surface when the edit ends.
  private func openAnnotation() {
    guard annotationHostView == nil,
          annotationRenderSessionID == nil,
          let image = state.image,
          let cgImage = Self.cgImage(from: image) else { return }
    let screen = window.screen ?? ScreenUtility.activeScreen()
    savedFrameBeforeAnnotation = window.frame
    let editorSize = QuickAccessAnnotationEditorLayout.editorSize(
      for: window.frame.size,
      visibleFrame: screen.visibleFrame
    )
    let editorFrame = QuickAccessAnnotationEditorLayout.centeredFrame(
      size: editorSize,
      in: screen.visibleFrame
    )
    window.setFrame(editorFrame, display: true, animate: false)
    let sessionID = UUID()
    annotationSessionID = sessionID
    let model = SmartAnnotationModel(initialTool: .rectangle)
    let editor = NSHostingView(rootView: SmartAnnotationEditor(
      image: cgImage,
      language: language,
      model: model,
      embedded: true,
      onCancel: { [weak self] in
        self?.restorePinContent()
      },
      onComplete: { [weak self] in
        guard let self,
              self.annotationSessionID == sessionID,
              self.annotationHostView != nil,
              self.annotationRenderSessionID == nil,
              !model.blocksExportForPendingPrivacy else { return }
        self.annotationRenderSessionID = sessionID
        let snapshot = QuickAccessPinAnnotationSnapshot(
          image: cgImage,
          annotations: model.annotations,
          styles: model.styledAnnotations.map(\.style)
        )
        Task { [weak self] in
          let annotated = await Task.detached(priority: .userInitiated) {
            SmartAnnotationRenderer.render(
              image: snapshot.image,
              annotations: snapshot.annotations,
              styles: snapshot.styles
            )
          }.value
          guard let self else { return }
          if self.annotationRenderSessionID == sessionID {
            self.annotationRenderSessionID = nil
          }
          guard self.annotationSessionID == sessionID,
                self.annotationHostView != nil,
                let annotated else { return }
          self.state.updateImage(NSImage(
            cgImage: annotated,
            size: NSSize(width: annotated.width, height: annotated.height)
          ))
          self.restorePinContent()
        }
      },
      onCopyAndClose: { [weak self] in
        self?.copyAndCloseAnnotation(image: cgImage, model: model, sessionID: sessionID)
      }
    ))
    annotationHostView = editor
    window.contentView = editor
    editor.frame = NSRect(origin: .zero, size: editorFrame.size)
    window.makeKeyAndOrderFront(nil)
    window.updateMousePassthrough()
  }

  /// Copy the final render and leave the annotation editor only after the
  /// clipboard accepted it. The pin keeps the annotated image, so a successful
  /// Copy & Close never shows the pre-annotation picture afterwards.
  private func copyAndCloseAnnotation(
    image: CGImage,
    model: SmartAnnotationModel,
    sessionID: UUID
  ) {
    guard annotationHostView != nil,
          annotationSessionID == sessionID,
          annotationRenderSessionID == nil,
          !model.blocksExportForPendingPrivacy else { return }
    annotationRenderSessionID = sessionID
    let snapshot = QuickAccessPinAnnotationSnapshot(
      image: image,
      annotations: model.annotations,
      styles: model.styledAnnotations.map(\.style)
    )
    Task { [weak self] in
      let annotated = await Task.detached(priority: .userInitiated) {
        SmartAnnotationRenderer.render(
          image: snapshot.image,
          annotations: snapshot.annotations,
          styles: snapshot.styles
        )
      }.value
      guard let self else { return }
      if self.annotationRenderSessionID == sessionID {
        self.annotationRenderSessionID = nil
      }
      guard self.annotationSessionID == sessionID,
            self.annotationHostView != nil else { return }
      guard let annotated else {
        self.showAnnotationClipboardFailure()
        return
      }
      guard SmartCaptureClipboard.copy(image: annotated) else {
        self.showAnnotationClipboardFailure()
        return
      }
      self.state.updateImage(NSImage(
        cgImage: annotated,
        size: NSSize(width: annotated.width, height: annotated.height)
      ))
      self.restorePinContent()
    }
  }

  private func showAnnotationClipboardFailure() {
    let error = NSError(
      domain: "MacPilot.Clipboard",
      code: -1,
      userInfo: [NSLocalizedDescriptionKey: AppText.value("qaClipboardFailed", language: language)]
    )
    SmartCaptureToast.shared.showFailure(error: error, language: language)
  }

  private func restorePinContent() {
    annotationHostView = nil
    annotationSessionID = nil
    annotationRenderSessionID = nil
    if let savedFrameBeforeAnnotation {
      window.setFrame(savedFrameBeforeAnnotation, display: true, animate: false)
      self.savedFrameBeforeAnnotation = nil
    }
    window.contentView = hostingView(size: window.frame.size)
    window.makeKeyAndOrderFront(nil)
    window.updateMousePassthrough()
  }

  private func presentContextMenu(with event: NSEvent) {
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.addItem(menuItem("scCopy", action: #selector(copyRequested)))
    if state.image != nil {
      menu.addItem(menuItem("scOCR", action: #selector(ocrRequested)))
      menu.addItem(menuItem("scAnnotate", action: #selector(annotateRequested)))
      menu.addItem(menuItem("scImageHostingUpload", action: #selector(uploadRequested)))
    }
    menu.addItem(.separator())
    menu.addItem(menuItem("scClose", action: #selector(closeRequested)))
    guard let view = window.contentView else { return }
    NSMenu.popUpContextMenu(menu, with: event, for: view)
  }

  private func menuItem(_ key: String, action: Selector) -> NSMenuItem {
    let item = NSMenuItem(
      title: AppText.value(key, language: language),
      action: action,
      keyEquivalent: ""
    )
    item.target = self
    return item
  }

  @objc private func copyRequested() { copyToPasteboard() }
  @objc private func ocrRequested() { recognizeText() }
  @objc private func annotateRequested() { openAnnotation() }
  @objc private func uploadRequested() { uploadImage() }
  @objc private func closeRequested() { handleUserClose() }

  private func showMessage(title: String, message: String) {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = String(message.prefix(1_000))
    alert.addButton(withTitle: AppText.value("scOK", language: language))
    alert.runModal()
  }

  // MARK: - Geometry

  private static func frame(anchorRect: CGRect?, size: CGSize, on screen: NSScreen) -> NSRect {
    guard let anchorRect else {
      return QuickAccessPinWindowSizing.centeredFrame(size: size, on: screen)
    }
    let proposed = NSRect(
      x: anchorRect.midX - size.width / 2,
      y: anchorRect.midY - size.height / 2,
      width: size.width,
      height: size.height
    )
    return QuickAccessPinWindowSizing.constrainedFrame(proposed, on: screen)
  }

  /// Text pins land next to the pointer (the Snipaste/iShot paste habit),
  /// clamped back inside the visible screen.
  private static func frame(near point: CGPoint, size: CGSize, on screen: NSScreen) -> NSRect {
    let proposed = NSRect(
      x: point.x + 8,
      y: point.y - size.height - 8,
      width: size.width,
      height: size.height
    )
    return QuickAccessPinWindowSizing.constrainedFrame(proposed, visibleFrame: screen.visibleFrame)
  }

  private func resize(to size: CGSize, animated: Bool) {
    let currentFrame = window.frame
    let center = zoomCenter ?? CGPoint(x: currentFrame.midX, y: currentFrame.midY)
    let proposedFrame = NSRect(
      x: center.x - size.width / 2,
      y: center.y - size.height / 2,
      width: size.width,
      height: size.height
    )
    let screen = window.screen ?? ScreenUtility.activeScreen()
    let targetFrame = QuickAccessPinWindowSizing.constrainedFrame(proposedFrame, on: screen)
    window.setFrame(targetFrame, display: true, animate: animated)
    window.contentView?.frame = NSRect(origin: .zero, size: targetFrame.size)
    window.updateMousePassthrough()
  }

  private func handleZoomStep(_ step: CGFloat) {
    guard state.supportsZoom else { return }
    if zoomTimer == nil {
      targetZoomFactor = state.zoomFactor
      let currentFrame = window.frame
      zoomCenter = CGPoint(x: currentFrame.midX, y: currentFrame.midY)
    }
    syncSizingForCurrentScreen()
    let newTarget = targetZoomFactor + step
    targetZoomFactor = state.clampedZoomFactor(newTarget)
    startZoomAnimationLoop()
  }

  private func startZoomAnimationLoop() {
    guard zoomTimer == nil else { return }
    let frameRate = min(120, max(1, window.screen?.maximumFramesPerSecond ?? 60))
    lastZoomFrameTime = ProcessInfo.processInfo.systemUptime
    let timer = Timer(timeInterval: 1.0 / Double(frameRate), repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.tickZoomAnimation()
      }
    }
    zoomTimer = timer
    TimerRegistry.register(timer)
    RunLoop.main.add(timer, forMode: .common)
  }

  private func stopZoomAnimationLoop() {
    TimerRegistry.unregister(zoomTimer)
    zoomTimer?.invalidate()
    zoomTimer = nil
    lastZoomFrameTime = nil
    zoomCenter = nil
  }

  private func tickZoomAnimation() {
    let now = ProcessInfo.processInfo.systemUptime
    let elapsed = max(0, now - (lastZoomFrameTime ?? now))
    lastZoomFrameTime = now
    let diff = targetZoomFactor - state.zoomFactor
    if abs(diff) < 0.001 {
      state.updateZoomFactor(targetZoomFactor)
      stopZoomAnimationLoop()
    } else {
      state.updateZoomFactor(QuickAccessPinZoomAnimation.nextFactor(
        current: state.zoomFactor, target: targetZoomFactor, elapsed: elapsed
      ))
    }
    resize(to: state.displaySize, animated: false)
  }

  private func resizeForCurrentZoom(animated: Bool) {
    stopZoomAnimationLoop()
    targetZoomFactor = state.zoomFactor
    syncSizingForCurrentScreen()
    resize(to: state.displaySize, animated: animated)
  }

  private func syncSizingForCurrentScreen() {
    guard let image = state.image else { return }
    let screen = window.screen ?? ScreenUtility.activeScreen()
    let sizes = QuickAccessPinWindowSizing.sizes(for: image.size, on: screen)
    _ = state.updateSizing(baseSize: sizes.base, maxSize: sizes.max)
  }

  // MARK: - Helpers

  private static func loadImage(for item: QuickAccessItem) -> NSImage {
    let access = SandboxFileAccessManager.shared.beginAccessingURL(item.url)
    defer { access.stop() }
    return NSImage(contentsOf: item.url) ?? item.thumbnail
  }

  private static func cgImage(from image: NSImage) -> CGImage? {
    var rect = CGRect(origin: .zero, size: image.size)
    return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
  }
}

@MainActor
private final class QuickAccessPinHostingView: NSHostingView<QuickAccessPinWindowView> {
  var onMagnify: ((CGFloat) -> Void)?

  private var lastMagnification: CGFloat = 0

  required init(rootView: QuickAccessPinWindowView) {
    super.init(rootView: rootView)
    setupGestureRecognizer()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    setupGestureRecognizer()
  }

  private func setupGestureRecognizer() {
    let recognizer = NSMagnificationGestureRecognizer(target: self, action: #selector(handleMagnificationGesture(_:)))
    addGestureRecognizer(recognizer)
  }

  @objc private func handleMagnificationGesture(_ sender: NSMagnificationGestureRecognizer) {
    switch sender.state {
    case .began:
      lastMagnification = 0
    case .changed:
      let delta = sender.magnification - lastMagnification
      lastMagnification = sender.magnification
      onMagnify?(delta)
    case .ended, .cancelled:
      lastMagnification = 0
    default:
      break
    }
  }
}
