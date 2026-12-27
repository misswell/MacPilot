//
//  QuickAccessPinWindowState.swift
//  Snapzy
//
//  Observable state for independent pinned screenshot windows.
//

import AppKit
import Combine
import Foundation

enum QuickAccessPinZoomAnimation {
  /// Preserve the former 120 Hz easing duration on 60 Hz and variable-rate screens.
  static func nextFactor(current: CGFloat, target: CGFloat, elapsed: TimeInterval) -> CGFloat {
    let fraction = 1 - pow(0.8, max(0, elapsed) * 120)
    return current + (target - current) * fraction
  }
}

/// The single pinned-window model. A pin holds either an image (a screenshot or
/// a pasted clipboard image) or clipboard text; the text case has no file to
/// drag out and nothing to zoom, so the chrome adapts via `supportsZoom`.
@MainActor
final class QuickAccessPinWindowState: ObservableObject {
  let id: UUID
  let language: AppLanguage

  @Published private(set) var url: URL?
  @Published private(set) var image: NSImage?
  @Published private(set) var thumbnail: NSImage?
  @Published private(set) var text: String?
  /// True when the pixels in `image` are not the bytes at `url`: an in-memory
  /// pin, an annotated pin, or a file that has gone missing. Drag-out must
  /// export those pixels and must never fall back to the stale file.
  @Published private(set) var requiresImageExport = false
  @Published var isLocked = false
  @Published private(set) var isMouseInside = false
  /// Corner shape of the pin's own window.  Published because it is drawn twice:
  /// SwiftUI clips the image with it and the AppKit panel shapes its shadow.
  @Published var cornerStyle: ScreenCapturePinCornerStyle = .rounded
  /// Whether the pointer is inside the locked pin's top-trailing hotspot.  Only
  /// that square is clickable while the image lets the mouse through, so the
  /// unlock control is drawn exactly there and nowhere else.
  @Published var isPointerInLockHotspot = false
  @Published private(set) var zoomFactor: CGFloat = 1
  /// Whether the scale moved recently enough that the zoom HUD still belongs on
  /// the image.
  @Published private(set) var isZoomInteractionLive = false

  private(set) var baseSize: CGSize
  private(set) var maxSize: CGSize

  private let absoluteMinimumZoomFactor: CGFloat = 0.4
  private(set) var zoomInteractionTimer: Timer?
  private var zoomInteractionTimerToken: UUID?

  /// Image pins can be zoomed; a text pin has no raster to scale.
  var supportsZoom: Bool { image != nil }

  var isText: Bool { text != nil }

  func updateMouseInside(_ inside: Bool) {
    guard isMouseInside != inside else { return }
    isMouseInside = inside
  }

  /// Image pin. `url` supplies the drag-out file name/extension and may be a
  /// reserved temp path that is only written when the user actually drags.
  init(
    id: UUID,
    url: URL?,
    image: NSImage,
    thumbnail: NSImage,
    baseSize: CGSize,
    maxSize: CGSize,
    language: AppLanguage = .system
  ) {
    self.id = id
    self.language = language
    self.url = url
    self.image = image
    self.thumbnail = thumbnail
    self.text = nil
    self.baseSize = baseSize
    self.maxSize = maxSize
    self.requiresImageExport = url.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true
  }

  /// Text pin (clipboard text pasted onto the screen).
  init(id: UUID, text: String, baseSize: CGSize, language: AppLanguage = .system) {
    self.id = id
    self.language = language
    self.url = nil
    self.image = nil
    self.thumbnail = nil
    self.text = text
    self.baseSize = baseSize
    self.maxSize = baseSize
  }

  var displaySize: CGSize {
    CGSize(width: baseSize.width * zoomFactor, height: baseSize.height * zoomFactor)
  }

  var zoomPercent: Int {
    Int((zoomFactor * 100).rounded())
  }

  var minimumZoomFactor: CGFloat {
    guard supportsZoom, baseSize.width > 0, baseSize.height > 0 else { return 1 }
    let interactiveSize = QuickAccessPinWindowSizing.minimumInteractiveSize
    let interactiveFloor = max(
      interactiveSize.width / baseSize.width,
      interactiveSize.height / baseSize.height
    )
    // Capped at 1 so 100 % is always reachable: a pin whose base is already
    // below the interactive minimum must not be pushed back up by the zoom
    // clamp, or `resetZoom()` would stop meaning "the size you captured".
    return min(1, max(absoluteMinimumZoomFactor, interactiveFloor))
  }

  var maximumZoomFactor: CGFloat {
    guard supportsZoom, baseSize.width > 0, baseSize.height > 0 else { return 1 }
    let screenLimit = min(maxSize.width / baseSize.width, maxSize.height / baseSize.height)
    return max(1, min(2, screenLimit))
  }

  func setZoomPercent(_ percent: Int) -> CGSize {
    setZoomFactor(CGFloat(percent) / 100)
  }

  func resetZoom() -> CGSize {
    setZoomFactor(1)
  }

  func applyZoomStep(_ step: CGFloat) -> CGSize {
    guard step.isFinite, step != 0 else { return displaySize }
    return setZoomFactor(zoomFactor + step)
  }

  /// Replace the pinned bitmap in place (used after in-pin annotation).
  func updateImage(_ image: NSImage) {
    self.image = image
    self.thumbnail = image
    self.requiresImageExport = true
  }

  func update(
    url: URL,
    image: NSImage,
    thumbnail: NSImage,
    baseSize: CGSize,
    maxSize: CGSize,
    requiresImageExport: Bool = false
  ) -> CGSize {
    self.url = url
    self.image = image
    self.thumbnail = thumbnail
    self.requiresImageExport = requiresImageExport
    return updateSizing(baseSize: baseSize, maxSize: maxSize)
  }

  func updateSizing(baseSize: CGSize, maxSize: CGSize) -> CGSize {
    guard self.baseSize != baseSize || self.maxSize != maxSize else { return displaySize }
    self.baseSize = baseSize
    self.maxSize = maxSize
    zoomFactor = clampedZoomFactor(zoomFactor)
    return displaySize
  }

  func updateZoomFactor(_ factor: CGFloat) {
    let clamped = clampedZoomFactor(factor)
    if zoomFactor != clamped { zoomFactor = clamped }
    markZoomInteraction()
  }

  @discardableResult
  private func setZoomFactor(_ factor: CGFloat) -> CGSize {
    guard supportsZoom else { return displaySize }
    updateZoomFactor(factor)
    return displaySize
  }

  func clampedZoomFactor(_ factor: CGFloat) -> CGFloat {
    guard supportsZoom else { return 1 }
    return min(max(factor, minimumZoomFactor), maximumZoomFactor)
  }

  /// Wheel, pinch and the HUD's own buttons all end up changing the scale, so
  /// the scale is what the HUD listens to.  It holds for a beat after the last
  /// change — a burst of scrolling should read as one gesture — and then gets
  /// out of the picture.
  private func markZoomInteraction() {
    if !isZoomInteractionLive {
      isZoomInteractionLive = true
    }
    if let zoomInteractionTimer {
      // Extend the same timer through the gesture instead of allocating a
      // timer, UUID and registry entry on every animation frame.
      zoomInteractionTimer.fireDate = Date(timeIntervalSinceNow: PinnedScreenshotChromeStyle.zoomHUDIdleInterval)
      return
    }
    let token = UUID()
    let timer = Timer(
      timeInterval: PinnedScreenshotChromeStyle.zoomHUDIdleInterval,
      repeats: false
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.isZoomInteractionLive = false
        self?.zoomInteractionTimer = nil
        self?.zoomInteractionTimerToken = nil
        TimerRegistry.unregister(token)
      }
    }
    zoomInteractionTimer = timer
    zoomInteractionTimerToken = token
    TimerRegistry.register(token)
    RunLoop.main.add(timer, forMode: .common)
  }
}

/// Layout policy for clipboard-text pins, mirroring the text bubble the pin
/// window used to render itself before the two pin paths were unified.
@MainActor
enum QuickAccessPinTextMetrics {
  static let font = NSFont.systemFont(ofSize: 14, weight: .regular)
  static let maximumTextWidth: CGFloat = 360
  static let topPadding: CGFloat = 14
  static let horizontalPadding: CGFloat = 16
  static let bottomPadding: CGFloat = 16
  static let minimumSize = CGSize(width: 140, height: 78)

  static func baseSize(for text: String) -> CGSize {
    let measured = (text as NSString).boundingRect(
      with: NSSize(width: maximumTextWidth, height: .greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      attributes: [.font: font]
    ).size
    return CGSize(
      width: max(minimumSize.width, ceil(measured.width) + horizontalPadding * 2),
      height: max(minimumSize.height, ceil(measured.height) + topPadding + bottomPadding)
    )
  }
}
