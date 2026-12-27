//
//  QuickAccessManager.swift
//  Snapzy
//
//  State management for quick access screenshot stack
//

import AppKit
import Carbon.HIToolbox
import Combine
import Foundation
import ImageIO
import os.log
import SwiftUI

private let logger = Logger(subsystem: "Snapzy", category: "QuickAccessManager")

private enum QuickAccessDeleteError: Error {
  case fileChanged
  case notRegularFile
}

/// Immutable annotation snapshot handed to a detached renderer. SmartAnnotation
/// predates Sendable annotations, so the snapshot documents why crossing the
/// actor boundary is safe here (value-only geometry, strings and styles).
private struct QuickAccessAnnotationSnapshot: @unchecked Sendable {
  let image: CGImage
  let annotations: [SmartAnnotation]
  let styles: [SmartAnnotationStyle]
}

enum QuickAccessAnimationStyle: String, CaseIterable, Identifiable {
  case slide
  case scale

  var id: String {
    rawValue
  }

  var displayName: String {
    switch self {
    case .slide: L10n.PreferencesQuickAccess.animationStyleSlide
    case .scale: L10n.PreferencesQuickAccess.animationStyleScale
    }
  }
}

/// Manages the quick access screenshot preview stack
@MainActor
final class QuickAccessManager: ObservableObject {
  static let shared = QuickAccessManager()

  /// Clipboard surface for card and annotation copies. Production uses the
  /// system pasteboard; tests inject a named pasteboard so they exercise the
  /// real write/lease path without touching the user's clipboard.
  var clipboardPasteboard: NSPasteboard = SmartCaptureToast.isTestHost
    ? NSPasteboard(name: NSPasteboard.Name("MacPilotQuickAccessTests-\(UUID().uuidString)"))
    : .general

  /// App language used for card/pin copy and error messages. Wired by the app
  /// model so Quick Access never disagrees with the rest of Settings.
  @Published var language: AppLanguage = .system

  /// When enabled, a card saved to the export folder is encoded as PNG even if
  /// the screenshot format setting is HEIC/JPEG (lossless copy preference).
  @Published var keepsLosslessCopy: Bool = false {
    didSet {
      UserDefaults.standard.set(keepsLosslessCopy, forKey: Keys.keepsLosslessCopy)
    }
  }

  /// Supplies the screenshot feature's output folder, format and quality.
  /// Unset falls back to the same defaults as `ScreenCaptureSettings`.
  var saveConfigurationProvider: (@MainActor () -> QuickAccessSaveConfiguration)?

  /// Test seam: when false the manager updates state without creating a panel
  /// window (headless tests must not draw GUI).
  var presentsPanel = !SmartCaptureToast.isTestHost
  /// Logical panel visibility for the headless host so copy/dismiss state
  /// transitions stay testable without creating an NSWindow.
  private var headlessPanelVisible = false

  // MARK: - Published State

  @Published private(set) var items: [QuickAccessItem] = [] {
    didSet {
      refreshPanelInteractionMetrics()
      invalidateHoverIfItemGone()
    }
  }

  @Published var position: QuickAccessPosition = .bottomRight {
    didSet {
      UserDefaults.standard.set(position.rawValue, forKey: Keys.position)
      panelController.updatePosition(position)
    }
  }

  @Published var isEnabled: Bool = true {
    didSet {
      UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
      if !isEnabled {
        dismissAll()
      }
    }
  }

  @Published var autoDismissEnabled: Bool = true {
    didSet {
      UserDefaults.standard.set(autoDismissEnabled, forKey: Keys.autoDismissEnabled)
    }
  }

  @Published var hideCardWhenWindowOpen: Bool = true {
    didSet {
      UserDefaults.standard.set(hideCardWhenWindowOpen, forKey: Keys.hideCardWhenWindowOpen)
      refreshPanelInteractionMetrics()
    }
  }

  @Published var animationStyle: QuickAccessAnimationStyle = .slide {
    didSet {
      UserDefaults.standard.set(animationStyle.rawValue, forKey: Keys.quickAccessAnimationStyle)
    }
  }

  @Published var autoDismissDelay: TimeInterval = 10 {
    didSet {
      UserDefaults.standard.set(autoDismissDelay, forKey: Keys.autoDismissDelay)
    }
  }

  @Published var overlayScale: Double = 1.0 {
    didSet {
      UserDefaults.standard.set(overlayScale, forKey: Keys.overlayScale)
      // Live-resize panel when slider changes
      if panelController.isVisible {
        panelController.updateSize(calculateMaxPanelSize())
      }
      refreshPanelInteractionMetrics()
    }
  }

  @Published var dragDropEnabled: Bool = true {
    didSet {
      UserDefaults.standard.set(dragDropEnabled, forKey: Keys.dragDropEnabled)
    }
  }

  @Published var twoFingerSwipeToDismissEnabled: Bool = true {
    didSet {
      UserDefaults.standard.set(twoFingerSwipeToDismissEnabled, forKey: Keys.twoFingerSwipeToDismissEnabled)
    }
  }

  @Published var swipeSensitivity: Double = 1.0 {
    didSet {
      UserDefaults.standard.set(swipeSensitivity, forKey: Keys.swipeSensitivity)
    }
  }

  @Published var pauseCountdownOnHover: Bool = true {
    didSet {
      UserDefaults.standard.set(pauseCountdownOnHover, forKey: Keys.pauseCountdownOnHover)
    }
  }

  @Published private(set) var openEditorShortcut: ShortcutConfig?
  @Published var openEditorShortcutEnabled: Bool = false {
    didSet {
      UserDefaults.standard.set(openEditorShortcutEnabled, forKey: Keys.openEditorShortcutEnabled)
      if openEditorShortcutEnabled {
        if panelController.isVisible {
          installEditHotKeyIfNeeded()
        }
      } else {
        removeEditHotKey()
      }
    }
  }

  static let defaultOpenEditorShortcut = ShortcutConfig(
    keyCode: UInt32(kVK_Return),
    modifiers: UInt32(cmdKey)
  )

  /// Card the pointer is currently over. Card action shortcuts are only live
  /// while this is non-nil, so it must be cleared on every path that ends a hover.
  ///
  /// Deliberately NOT `@Published`: only this manager reads it (shortcut
  /// targeting), and publishing it would invalidate every manager observer —
  /// including `QuickAccessStackView` and all visible cards — on every hover
  /// enter/exit, re-rendering the stack without changing anything visible.
  private(set) var hoveredItemID: UUID?

  /// Emits when a card action shortcut fires, targeted at the hovered card.
  /// `QuickAccessCardView` owns the availability rules, so it runs the action.
  let cardShortcutTrigger = PassthroughSubject<QuickAccessCardShortcutTrigger, Never>()

  // MARK: - Configuration

  let maxVisibleItems = 5

  // MARK: - Private

  private let panelController = QuickAccessPanelController()
  private let pinWindowManager = QuickAccessPinWindowManager.shared
  private let fileAccessManager = SandboxFileAccessManager.shared
  private let tempCaptureManager = TempCaptureManager.shared
  private var dismissTimers: [UUID: QuickAccessCountdownTimer] = [:]
  private var artifactRetryHandlers: [UUID: @MainActor () -> Void] = [:]
  @Published var lastOperationError: String?
  /// Monotonic per-item save tokens; guards the async save-and-close thumbnail push
  /// against out-of-order arrival when the same item is saved twice quickly.
  private var thumbnailSaveGenerations: [UUID: UInt64] = [:]
  /// Tracks which item IDs are currently being edited (paused by editor)
  private var editingItemIds: Set<UUID> = []
  /// The current annotation editor replaces the existing Quick Access panel
  /// content in-place, so no second centered editor window is needed.
  private var annotationEditingItemID: UUID?
  private var annotationEditingURL: URL?
  private var annotationSourceIdentity: CaptureHistoryFileIdentity?
  private var annotationEditorLanguage: AppLanguage = .system
  private var annotationEditorSessionID: UUID?
  private var annotationRenderInFlight: Set<UUID> = []
  private var annotationWriteInFlight: Set<UUID> = []
  /// Tracks items doing async work, such as GIF conversion or cloud upload.
  private var activityHoldItemIds: Set<UUID> = []
  private let hoverShortcutRegistry = QuickAccessHoverShortcutRegistry()
  private var editHotKeyRef: EventHotKeyRef?
  private var editHotKeyHandler: EventHandlerRef?
  fileprivate let editHotKeyID = EventHotKeyID(signature: OSType(0x5A51_4145), id: 1)

  #if DEBUG
  var testAnnotationWriteDelay: TimeInterval = 0
  var testTextCopyHandler: ((String, Int?, NSPasteboard) -> Bool)?
  var testShowCopyFallback: ((String, AppLanguage) -> Void)?
  #endif

  // MARK: - UserDefaults Keys (preserved for backward compatibility)

  private enum Keys {
    static let enabled = "floatingScreenshot.enabled"
    static let position = "floatingScreenshot.position"
    static let autoDismissEnabled = "floatingScreenshot.autoDismissEnabled"
    static let hideCardWhenWindowOpen = "quickAccess.hideCardWhenWindowOpen"
    static let quickAccessAnimationStyle = "quickAccess.animationStyle"
    static let autoDismissDelay = "floatingScreenshot.autoDismissDelay"
    static let overlayScale = "floatingScreenshot.overlayScale"
    static let dragDropEnabled = "floatingScreenshot.dragDropEnabled"
    static let twoFingerSwipeToDismissEnabled = "floatingScreenshot.twoFingerSwipeToDismissEnabled"
    static let swipeSensitivity = "floatingScreenshot.swipeSensitivity"
    static let pauseCountdownOnHover = "floatingScreenshot.pauseCountdownOnHover"
    static let openEditorShortcut = "quickAccess.openEditorShortcut"
    static let openEditorShortcutEnabled = "quickAccess.openEditorShortcutEnabled"
    static let keepsLosslessCopy = "quickAccess.keepLosslessCopy"
  }

  private let explicitEmptyShortcutData = Data("null".utf8)

  // MARK: - Init

  private init() {
    loadSettings()
    hoverShortcutRegistry.onTrigger = { [weak self] action in
      self?.handleCardShortcut(action)
    }
  }

  private func loadSettings() {
    isEnabled = UserDefaults.standard.object(forKey: Keys.enabled) as? Bool ?? true

    if let positionRaw = UserDefaults.standard.string(forKey: Keys.position),
       let savedPosition = QuickAccessPosition(rawValue: positionRaw) {
      position = savedPosition
    }

    autoDismissEnabled =
      UserDefaults.standard.object(forKey: Keys.autoDismissEnabled) as? Bool ?? true
    hideCardWhenWindowOpen =
      UserDefaults.standard.object(forKey: Keys.hideCardWhenWindowOpen) as? Bool ?? true

    if let savedAnimStyle = UserDefaults.standard.string(forKey: Keys.quickAccessAnimationStyle),
       let style = QuickAccessAnimationStyle(rawValue: savedAnimStyle) {
      animationStyle = style
    }

    autoDismissDelay =
      UserDefaults.standard.object(forKey: Keys.autoDismissDelay) as? Double ?? 10
    overlayScale =
      UserDefaults.standard.object(forKey: Keys.overlayScale) as? Double ?? 1.0
    dragDropEnabled =
      UserDefaults.standard.object(forKey: Keys.dragDropEnabled) as? Bool ?? true
    twoFingerSwipeToDismissEnabled =
      UserDefaults.standard.object(forKey: Keys.twoFingerSwipeToDismissEnabled) as? Bool ?? true
    swipeSensitivity =
      UserDefaults.standard.object(forKey: Keys.swipeSensitivity) as? Double ?? 1.0
    pauseCountdownOnHover =
      UserDefaults.standard.object(forKey: Keys.pauseCountdownOnHover) as? Bool ?? true
    openEditorShortcutEnabled =
      UserDefaults.standard.object(forKey: Keys.openEditorShortcutEnabled) as? Bool ?? false
    keepsLosslessCopy =
      UserDefaults.standard.object(forKey: Keys.keepsLosslessCopy) as? Bool ?? false
    loadOpenEditorShortcut()
    DiagnosticLogger.shared.log(
      .debug,
      .ui,
      "Quick access settings loaded",
      context: [
        "enabled": isEnabled ? "true" : "false",
        "position": position.rawValue,
        "autoDismiss": autoDismissEnabled ? "true" : "false",
        "delay": "\(autoDismissDelay)",
        "twoFingerSwipeToDismiss": twoFingerSwipeToDismissEnabled ? "true" : "false",
        "swipeSensitivity": "\(swipeSensitivity)",
      ]
    )
  }

  // MARK: - Save configuration & occupancy

  /// Effective folder/format for saving a card. The screenshot feature injects
  /// its own settings; without a provider the defaults match ScreenCapture.
  func resolvedSaveConfiguration() -> QuickAccessSaveConfiguration {
    var configuration = saveConfigurationProvider?() ?? .default
    if keepsLosslessCopy {
      configuration.format = .png
      configuration.quality = 1
    }
    return configuration
  }

  /// Whether a history record's URL may be moved to the Trash right now.
  /// A URL with no open card is always allowed; a card that is editing,
  /// writing back annotations, promoting or still waiting for its file is not.
  func canTrashFromHistory(_ url: URL) -> Bool {
    guard let item = item(matching: url) else { return true }
    if annotationEditingItemID == item.id
      || annotationWriteInFlight.contains(item.id)
      || annotationRenderInFlight.contains(item.id) {
      return false
    }
    switch item.artifactState {
    case .ready, .failed:
      return true
    case .reserved, .writing, .promoting, .deleted:
      return false
    }
  }

  /// Used by `TempCaptureManager` so orphan cleanup never removes a file a
  /// live card or its annotation editor still points at.
  func isHoldingFile(_ url: URL) -> Bool {
    let key = url.standardizedFileURL
    return items.contains { $0.url.standardizedFileURL == key }
  }

  private func retainCardFile(_ item: QuickAccessItem) {
    ClipboardArtifactLeaseManager.shared.retain(
      url: item.url,
      consumer: "quick-access-card:\(item.id.uuidString)"
    )
  }

  private func releaseCardFile(_ item: QuickAccessItem) {
    ClipboardArtifactLeaseManager.shared.release(
      url: item.url,
      consumer: "quick-access-card:\(item.id.uuidString)"
    )
  }

  private func isClipboardReferencing(_ url: URL) -> Bool {
    ClipboardArtifactLeaseManager.shared.synchronize(changeCount: clipboardPasteboard.changeCount)
    let key = url.standardizedFileURL
    if !ClipboardArtifactLeaseManager.shared.canReclaim(url: key) { return true }
    for item in clipboardPasteboard.pasteboardItems ?? [] {
      if let string = item.string(forType: .fileURL),
         URL(string: string)?.standardizedFileURL == key {
        return true
      }
      if let fileURL = item.propertyList(forType: .fileURL) as? String,
         URL(string: fileURL)?.standardizedFileURL == key {
        return true
      }
    }
    return false
  }

  // MARK: - Text copy

  @discardableResult
  private func copyText(_ text: String, to pasteboard: NSPasteboard) -> Bool {
    #if DEBUG
    if let testTextCopyHandler {
      return testTextCopyHandler(text, nil, pasteboard)
    }
    #endif
    return SmartCaptureClipboard.copyText(text, to: pasteboard)
  }

  private func showTextCopyFallback(_ text: String, language: AppLanguage? = nil) {
    #if DEBUG
    if let testShowCopyFallback {
      testShowCopyFallback(text, language ?? self.language)
      return
    }
    #endif
    guard !SmartCaptureToast.isTestHost else { return }
    SmartCaptureClipboard.showCopyFallback(text, language: language ?? self.language)
  }

  // MARK: - Public Methods

  /// Add a new screenshot to the quick access stack
  @discardableResult
  func addScreenshot(url: URL) async -> QuickAccessItem? {
    guard isEnabled else {
      DiagnosticLogger.shared.log(
        .debug,
        .action,
        "Quick access screenshot skipped; feature disabled",
        context: ["fileName": url.lastPathComponent]
      )
      return nil
    }
    let fileAccess = fileAccessManager.beginAccessingURL(url)
    defer { fileAccess.stop() }
    let result = await ThumbnailGenerator.generate(from: url)

    // Use placeholder if thumbnail generation failed
    let thumbnail: NSImage
    let needsRetry: Bool
    if let generated = result.thumbnail {
      thumbnail = generated
      needsRetry = false
    } else {
      logger.warning("Thumbnail failed for \(url.lastPathComponent), using placeholder")
      DiagnosticLogger.shared.log(
        .warning,
        .ui,
        "Quick access screenshot thumbnail failed; using placeholder",
        context: ["fileName": url.lastPathComponent]
      )
      thumbnail = ThumbnailGenerator.placeholderThumbnail()
      needsRetry = true
    }

    var item = QuickAccessItem(url: url, thumbnail: thumbnail)
    item.isTemporaryArtifact = tempCaptureManager.isTempFile(url)

    insertScreenshotItem(item, retryURL: needsRetry ? url : nil)

    return item
  }

  /// Insert a screenshot with a caller-provided in-memory thumbnail.
  ///
  /// Fresh screen captures use this path so the preview can appear before the
  /// original image and temporary card file finish encoding on disk.
  @discardableResult
  func addScreenshot(url: URL, thumbnail: NSImage) -> QuickAccessItem? {
    guard isEnabled else {
      DiagnosticLogger.shared.log(
        .debug,
        .action,
        "Quick access screenshot skipped; feature disabled",
        context: ["fileName": url.lastPathComponent]
      )
      return nil
    }

    var item = QuickAccessItem(url: url, thumbnail: thumbnail)
    item.isTemporaryArtifact = tempCaptureManager.isTempFile(url)
    insertScreenshotItem(item)
    return item
  }

  // MARK: - Capture Artifact Lifecycle

  /// Insert a card whose file is still being written. The card shows the
  /// in-memory thumbnail; every file-backed action stays disabled until the
  /// artifact reaches `.ready`, so a card can never point at a missing file.
  @discardableResult
  func addCaptureArtifactPlaceholder(
    artifactID: UUID,
    captureID: UUID,
    url: URL,
    thumbnail: NSImage,
    pixelWidth: Int,
    pixelHeight: Int
  ) -> QuickAccessItem? {
    guard isEnabled else { return nil }
    let item = QuickAccessItem(
      url: url,
      thumbnail: thumbnail,
      artifactID: artifactID,
      captureID: captureID,
      artifactState: .reserved,
      isTemporaryArtifact: true,
      pixelWidth: pixelWidth,
      pixelHeight: pixelHeight
    )
    insertCapturePlaceholderItem(item)
    return item
  }

  func markArtifactWriting(id: UUID) {
    updateArtifactState(id: id, state: .writing, error: nil)
  }

  /// Commit the artifact URL. `byteCount` and `warning` describe the finished
  /// file; the auto-dismiss countdown starts only now.
  func artifactDidBecomeReady(
    id: UUID,
    url: URL,
    isTemporary: Bool,
    warning: String? = nil
  ) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    let previousURL = items[index].url
    if previousURL.standardizedFileURL != url.standardizedFileURL {
      ClipboardArtifactLeaseManager.shared.release(
        url: previousURL,
        consumer: "quick-access-card:\(id.uuidString)"
      )
    }
    items[index].url = url
    items[index].artifactState = .ready
    items[index].artifactErrorDescription = warning
    items[index].isTemporaryArtifact = isTemporary
    ClipboardArtifactLeaseManager.shared.retain(
      url: url,
      consumer: "quick-access-card:\(id.uuidString)"
    )
    artifactRetryHandlers.removeValue(forKey: id)
    if warning != nil {
      lastOperationError = warning
    }
    if autoDismissEnabled, QuickAccessOperationCoordinator.shouldRunCountdown(state: .ready) {
      startDismissTimer(for: id)
    }
  }

  func artifactDidFail(id: UUID, error: String) {
    updateArtifactState(id: id, state: .failed, error: error)
    lastOperationError = error
  }

  func setArtifactRetryHandler(for id: UUID, handler: @escaping @MainActor () -> Void) {
    artifactRetryHandlers[id] = handler
  }

  /// Retry a failed artifact write. The handler re-runs only the persistence
  /// step for the original capture, never a new capture.
  func retryArtifact(id: UUID) {
    guard let item = items.first(where: { $0.id == id }) else { return }
    let retryable = item.artifactState == .failed
      || (item.artifactState == .ready && item.artifactErrorDescription != nil)
    guard retryable else { return }
    guard let handler = artifactRetryHandlers[id] else { return }
    lastOperationError = nil
    if item.artifactState == .failed {
      updateArtifactState(id: id, state: .writing, error: nil)
    } else {
      cancelDismissTimer(for: id)
      if let index = items.firstIndex(where: { $0.id == id }) {
        items[index].artifactErrorDescription = nil
      }
    }
    handler()
  }

  func canRetryArtifact(id: UUID) -> Bool {
    guard let item = items.first(where: { $0.id == id }) else { return false }
    let retryable = item.artifactState == .failed
      || (item.artifactState == .ready && item.artifactErrorDescription != nil)
    return retryable && artifactRetryHandlers[id] != nil
  }

  private func updateArtifactState(
    id: UUID,
    state: CaptureArtifactState,
    error: String?
  ) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    items[index].artifactState = state
    items[index].artifactErrorDescription = error
    if QuickAccessOperationCoordinator.shouldRunCountdown(state: state), autoDismissEnabled {
      startDismissTimer(for: id)
    } else {
      cancelDismissTimer(for: id)
    }
  }

  /// Add a new video recording to the quick access stack
  @discardableResult
  func addVideo(url: URL) async -> QuickAccessItem? {
    guard isEnabled else {
      DiagnosticLogger.shared.log(
        .debug,
        .action,
        "Quick access video skipped; feature disabled",
        context: ["fileName": url.lastPathComponent]
      )
      return nil
    }
    let fileAccess = fileAccessManager.beginAccessingURL(url)
    defer { fileAccess.stop() }
    let result = await ThumbnailGenerator.generate(from: url)

    // Use placeholder if thumbnail generation failed
    let thumbnail: NSImage
    let needsRetry: Bool
    if let generated = result.thumbnail {
      thumbnail = generated
      needsRetry = false
    } else {
      logger.warning("Video thumbnail failed for \(url.lastPathComponent), using placeholder")
      DiagnosticLogger.shared.log(
        .warning,
        .ui,
        "Quick access video thumbnail failed; using placeholder",
        context: ["fileName": url.lastPathComponent]
      )
      thumbnail = ThumbnailGenerator.placeholderThumbnail()
      needsRetry = true
    }

    // Use actual duration or nil (will show no badge if duration unavailable)
    let item = QuickAccessItem(url: url, thumbnail: thumbnail, duration: result.duration ?? 0)

    // Animate insertion explicitly — no implicit .animation on the stack
    withAnimation(QuickAccessAnimations.cardInsert) {
      if items.count >= maxVisibleItems, let oldestId = items.last?.id {
        cancelDismissTimer(for: oldestId)
        pinWindowManager.close(id: oldestId)
        items.removeLast()
        DiagnosticLogger.shared.log(
          .debug,
          .ui,
          "Quick access trimmed oldest item",
          context: ["maxVisibleItems": "\(maxVisibleItems)"]
        )
      }
      items.insert(item, at: 0)
    }

    // Ensure the panel window exists — heals any state where items outlived
    // the panel (e.g. a previously interrupted show/hide transition).
    showPanelIfNeeded()

    if autoDismissEnabled {
      startDismissTimer(for: item.id)
    }

    // Schedule background thumbnail retry if needed
    if needsRetry {
      scheduleThumbnailRetry(for: item.id, url: url)
    }
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access video added",
      context: [
        "fileName": url.lastPathComponent,
        "itemCount": "\(items.count)",
        "duration": "\(result.duration ?? 0)",
      ]
    )

    return item
  }

  /// Present a history record as a Quick Access card and return the session item.
  /// This intentionally restores through Quick Access even for manually opened
  /// history records, so editors get the same item-scoped save/session behavior
  /// as fresh captures.
  func restoreHistoryItem(_ record: CaptureHistoryRecord) async -> QuickAccessItem? {
    let url = record.fileURL

    if let existingItem = item(matching: url) {
      showPanelIfNeeded()
      DiagnosticLogger.shared.log(
        .info,
        .history,
        "History restore reused quick access item",
        context: [
          "fileName": record.fileName,
          "type": record.captureType.rawValue,
          "itemId": existingItem.id.uuidString,
        ]
      )
      return existingItem
    }

    let fileAccess = fileAccessManager.beginAccessingURL(url)
    defer { fileAccess.stop() }

    guard FileManager.default.fileExists(atPath: url.path) else {
      DiagnosticLogger.shared.log(
        .warning,
        .history,
        "History restore skipped; file missing",
        context: ["fileName": record.fileName, "type": record.captureType.rawValue]
      )
      return nil
    }

    let result = await ThumbnailGenerator.generate(from: url)
    let thumbnail: NSImage
    let needsRetry: Bool
    if let generated = result.thumbnail {
      thumbnail = generated
      needsRetry = false
    } else {
      thumbnail = ThumbnailGenerator.placeholderThumbnail()
      needsRetry = true
      DiagnosticLogger.shared.log(
        .warning,
        .ui,
        "History restore thumbnail failed; using placeholder",
        context: ["fileName": record.fileName, "type": record.captureType.rawValue]
      )
    }

    let item = switch record.captureType {
    case .screenshot:
      QuickAccessItem(
        id: UUID(),
        url: url,
        thumbnail: thumbnail,
        capturedAt: record.capturedAt,
        itemType: .screenshot,
        duration: nil
      )
    case .video, .gif:
      QuickAccessItem(
        id: UUID(),
        url: url,
        thumbnail: thumbnail,
        capturedAt: record.capturedAt,
        itemType: .video,
        duration: record.duration ?? result.duration ?? 0
      )
    }

    insertRestoredHistoryItem(item, needsRetry: needsRetry, retryURL: url)
    DiagnosticLogger.shared.log(
      .info,
      .history,
      "History restored into quick access",
      context: [
        "fileName": record.fileName,
        "type": record.captureType.rawValue,
        "itemId": item.id.uuidString,
      ]
    )
    return item
  }

  /// Remove an item (screenshot or video) from the stack
  func removeItem(id: UUID) {
    guard let item = items.first(where: { $0.id == id }) else {
      cancelDismissTimer(for: id)
      editingItemIds.remove(id)
      activityHoldItemIds.remove(id)
      DiagnosticLogger.shared.log(
        .debug,
        .action,
        "Quick access remove requested for missing item",
        context: ["itemId": id.uuidString]
      )
      return
    }

    let url = item.url
    let isTempFile = tempCaptureManager.isTempFile(url)

    cancelDismissTimer(for: id)
    pinWindowManager.close(id: id)
    editingItemIds.remove(id)
    activityHoldItemIds.remove(id)
    artifactRetryHandlers.removeValue(forKey: id)
    releaseCardFile(item)
    ClipboardArtifactLeaseManager.shared.release(
      url: item.url,
      consumer: "quick-access-annotation:\(item.id.uuidString)"
    )
    // Fast animation (0.15s) for immediate perceived response
    withAnimation(.spring(response: 0.15, dampingFraction: 0.8)) {
      items.removeAll { $0.id == id }
    }

    if items.isEmpty {
      hidePanel()
    }

    scheduleDismissCleanup(for: url, isTempFile: isTempFile)
  }

  /// Remove a screenshot from the stack (backward compatible alias)
  func removeScreenshot(id: UUID) {
    removeItem(id: id)
  }

  private func scheduleDismissCleanup(for url: URL, isTempFile: Bool) {
    guard isTempFile else {
      DiagnosticLogger.shared.log(
        .info,
        .action,
        "Quick access item dismissed; saved file retained",
        context: ["fileName": url.lastPathComponent]
      )
      return
    }

    // Let SwiftUI commit the card removal before checking history or touching disk.
    Task { @MainActor in
      await Task.yield()

      // Auto-delete temp files on dismiss (unsaved captures).
      // Skip deletion if history is enabled and the file has a history record —
      // the retention service will clean it up when the record ages out.
      let historyEnabled = UserDefaults.standard.snapzyHistoryEnabled
      let hasHistoryRecord = historyEnabled && CaptureHistoryStore.shared.hasRecord(forFilePath: url.path)

      if hasHistoryRecord {
        DiagnosticLogger.shared.log(
          .info,
          .action,
          "Quick access item dismissed; temp file preserved for history",
          context: ["fileName": url.lastPathComponent]
        )
      } else if self.isClipboardReferencing(url) {
        // The capture was auto-copied to the clipboard and nothing has been
        // copied since: receivers resolve the file URL at paste time, so
        // deleting it now would break the paste (#234). Leave reclamation to
        // launch-time orphan cleanup.
        DiagnosticLogger.shared.log(
          .info,
          .action,
          "Quick access item dismissed; temp file preserved while referenced by pasteboard",
          context: ["fileName": url.lastPathComponent]
        )
        self.tempCaptureManager.scheduleReclaimIfUnused(url)
      } else {
        DiagnosticLogger.shared.log(
          .info,
          .action,
          "Quick access item dismissed; temp file auto-delete requested",
          context: ["fileName": url.lastPathComponent]
        )
        self.tempCaptureManager.scheduleReclaimIfUnused(url)
      }
    }
  }

  /// Remove card from UI only — does NOT delete the underlying file.
  /// Used after drag-to-app so the receiving app can still read the file.
  /// Orphaned temp files get cleaned up on next launch via cleanupOrphanedFiles().
  func dismissCard(id: UUID) {
    DiagnosticLogger.shared.log(
      .debug,
      .action,
      "Quick access card dismissed without deleting file",
      context: ["itemId": id.uuidString]
    )
    cancelDismissTimer(for: id)
    pinWindowManager.close(id: id)
    editingItemIds.remove(id)
    activityHoldItemIds.remove(id)
    artifactRetryHandlers.removeValue(forKey: id)
    if let item = items.first(where: { $0.id == id }) {
      releaseCardFile(item)
      ClipboardArtifactLeaseManager.shared.release(
        url: item.url,
        consumer: "quick-access-annotation:\(id.uuidString)"
      )
    }
    withAnimation(.spring(response: 0.15, dampingFraction: 0.8)) {
      items.removeAll { $0.id == id }
    }
    if items.isEmpty {
      hidePanel()
    }
  }

  /// Toggle pin state for an item. Pinned items bypass auto-dismiss.
  func togglePin(id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .action,
        "Quick access toggle pin missed item",
        context: ["itemId": id.uuidString]
      )
      return
    }

    setPinState(id: id, isPinned: !items[index].isPinned, closePinWindow: true)
  }

  /// Pin a screenshot item without toggling it back off.
  func pinScreenshot(id: UUID) {
    setPinState(id: id, isPinned: true, closePinWindow: false)
  }

  /// Pin a saved screenshot URL, creating a transient pin window if no Quick Access item owns it.
  @discardableResult
  func pinScreenshot(url: URL) async -> QuickAccessItem? {
    guard isEnabled else {
      DiagnosticLogger.shared.log(
        .debug,
        .action,
        "Quick access pin skipped; feature disabled",
        context: ["fileName": url.lastPathComponent]
      )
      return nil
    }
    if let existingItem = item(matching: url) {
      pinScreenshot(id: existingItem.id)
      return item(matching: url) ?? existingItem
    }

    let fileAccess = fileAccessManager.beginAccessingURL(url)
    defer { fileAccess.stop() }

    guard FileManager.default.fileExists(atPath: url.path) else {
      DiagnosticLogger.shared.log(
        .warning,
        .action,
        "Quick access direct pin skipped; file missing",
        context: ["fileName": url.lastPathComponent]
      )
      return nil
    }

    let result = await ThumbnailGenerator.generate(from: url)
    let thumbnail = result.thumbnail ?? ThumbnailGenerator.placeholderThumbnail()
    let item = QuickAccessItem(url: url, thumbnail: thumbnail)
    let didShowWindow = pinWindowManager.show(item: item, language: language) { closedId in
      DiagnosticLogger.shared.log(
        .debug,
        .action,
        "Transient pinned screenshot closed",
        context: ["itemId": closedId.uuidString]
      )
    }

    guard didShowWindow else { return nil }

    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Screenshot URL pinned directly",
      context: ["fileName": url.lastPathComponent, "itemId": item.id.uuidString]
    )
    return item
  }

  func setWindowOpen(id: UUID, isOpen: Bool) {
    if let index = items.firstIndex(where: { $0.id == id }) {
      PerfSignpost.event("setWindowOpenCommit")
      // No inline withAnimation here: QuickAccessStackView's
      // `.animation(value: visibleItems.count)` is the single driver for the
      // hide/reappear spring. Wrapping this mutation too would compound two springs.
      items[index].isWindowOpen = isOpen

      if !isOpen {
        // An editor window just closed and the card reappeared: self-heal the
        // hover monitors in case the runloop stall got the global event tap killed.
        panelController.reinstallMouseMonitors()
      }
    }
  }

  private func setPinState(id: UUID, isPinned: Bool, closePinWindow: Bool) {
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      if closePinWindow {
        pinWindowManager.close(id: id)
      }
      return
    }

    guard !items[index].isVideo else {
      items[index].isPinned = false
      pinWindowManager.close(id: id)
      return
    }

    items[index].isPinned = isPinned

    if isPinned {
      let didShowWindow = pinWindowManager.show(item: items[index], language: language) { [weak self] closedId in
        self?.handlePinWindowClosed(id: closedId)
      }

      guard didShowWindow else {
        items[index].isPinned = false
        return
      }

      cancelDismissTimer(for: id)
      setWindowOpen(id: id, isOpen: true)

      DiagnosticLogger.shared.log(
        .info,
        .action,
        "Quick access item pinned",
        context: ["itemId": id.uuidString]
      )
    } else {
      if closePinWindow {
        pinWindowManager.close(id: id)
      }
      if autoDismissEnabled {
        startDismissTimer(for: id)
      }
      DiagnosticLogger.shared.log(
        .info,
        .action,
        "Quick access item unpinned",
        context: ["itemId": id.uuidString]
      )
    }
  }

  private func handlePinWindowClosed(id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    items[index].isPinned = false
    if autoDismissEnabled {
      startDismissTimer(for: id)
    }
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Pin window closed, item unpinned",
      context: ["itemId": id.uuidString]
    )
  }

  /// Update processing state for an item (used during GIF conversion)
  func updateProcessingState(id: UUID, state: QuickAccessProcessingState) {
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .action,
        "Quick access processing state update missed item",
        context: ["itemId": id.uuidString, "state": "\(state)"]
      )
      return
    }
    items[index].processingState = state
    DiagnosticLogger.shared.log(
      .debug,
      .action,
      "Quick access processing state changed",
      context: ["itemId": id.uuidString, "state": "\(state)"]
    )
    if state == .idle {
      resumeCountdownForActivity(id)
    } else {
      pauseCountdownForActivity(id)
    }
  }

  /// Replace item URL and thumbnail after processing (e.g. GIF conversion)
  func updateItemURL(id: UUID, newURL: URL, newThumbnail: NSImage? = nil) {
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .action,
        "Quick access item URL update missed item",
        context: ["itemId": id.uuidString, "fileName": newURL.lastPathComponent]
      )
      return
    }
    let existing = items[index]
    if existing.url.standardizedFileURL != newURL.standardizedFileURL {
      releaseCardFile(existing)
    }
    items[index].url = newURL
    if let newThumbnail {
      items[index].thumbnail = newThumbnail
      items[index].thumbnailVersion = UUID()
    }
    items[index].isTemporaryArtifact = tempCaptureManager.isTempFile(newURL)
    retainCardFile(items[index])
    pinWindowManager.update(item: items[index])
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access item URL updated",
      context: ["itemId": id.uuidString, "fileName": newURL.lastPathComponent]
    )
  }

  /// Update thumbnail directly from an already-rendered image (synchronous, instant)
  /// Used after annotation save — avoids the slow ThumbnailGenerator pipeline.
  /// Preserves existing isCloudStale — callers should use markCloudStale(id:) if needed.
  func updateItemThumbnail(id: UUID, image: NSImage) {
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    let maxSize: CGFloat = 200
    let thumbnail = Self.cgScaleThumbnail(image, maxSize: maxSize)
    items[index].thumbnail = thumbnail
    items[index].thumbnailVersion = UUID()
    pinWindowManager.update(item: items[index], imageOverride: image)
    logger.info("Thumbnail updated directly for item \(id)")
  }

  /// Update thumbnail directly with an already-scaled thumbnail and an optional full-resolution image.
  /// Skips lockFocus scaling on the main thread.
  /// - `fullResImage`: when non-nil, also pushed to the pin window as `imageOverride`
  ///   (pin sizing derives from it, so never pass a downscaled thumb here).
  /// - `generation`: stale-write guard from `nextThumbnailGeneration(for:)`; a late
  ///   off-main render with an older generation is dropped so last-save-wins holds.
  func updateItemThumbnail(id: UUID, thumbnail: NSImage, fullResImage: NSImage?, generation: UInt64? = nil) {
    if let generation {
      guard generation >= thumbnailSaveGenerations[id, default: 0] else { return }
    }
    guard let index = items.firstIndex(where: { $0.id == id }) else { return }
    items[index].thumbnail = thumbnail
    items[index].thumbnailVersion = UUID()
    if let fullResImage {
      pinWindowManager.update(item: items[index], imageOverride: fullResImage)
    }
    logger.info("Thumbnail updated directly with pre-scaled image for item \(id)")
  }

  /// Monotonic per-item token for the save-and-close async thumbnail push.
  /// Call on main when the save starts; pass the token to the async `updateItemThumbnail`
  /// so a slower earlier render can never overwrite a newer one.
  func nextThumbnailGeneration(for id: UUID) -> UInt64 {
    let next = thumbnailSaveGenerations[id, default: 0] + 1
    thumbnailSaveGenerations[id] = next
    return next
  }

  /// Scale image to thumbnail size using CGContext (thread-safe, runs on any queue)
  nonisolated static func cgScaleThumbnail(_ image: NSImage, maxSize: CGFloat) -> NSImage {
    let originalSize = image.size
    guard originalSize.width > 0, originalSize.height > 0 else { return image }

    let scale = min(maxSize / max(originalSize.width, originalSize.height), 1.0)
    if scale >= 1.0 { return image }

    let newSize = CGSize(
      width: originalSize.width * scale,
      height: originalSize.height * scale
    )

    var rect = CGRect(origin: .zero, size: originalSize)
    guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return image }
    let width = Int(newSize.width)
    let height = Int(newSize.height)

    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return image }

    context.interpolationQuality = .high
    context.draw(cgImage, in: CGRect(origin: .zero, size: newSize))

    guard let scaledCgImage = context.makeImage() else { return image }
    return NSImage(cgImage: scaledCgImage, size: newSize)
  }

  /// Build a Quick Access thumbnail directly from a captured frame without
  /// waiting for a temporary file or ImageIO decode.
  nonisolated static func cgImageThumbnail(_ image: CGImage, maxSize: CGFloat = 200) -> NSImage {
    autoreleasepool {
      let nsImage = NSImage(
        cgImage: image,
        size: NSSize(width: CGFloat(image.width), height: CGFloat(image.height))
      )
      return cgScaleThumbnail(nsImage, maxSize: maxSize)
    }
  }

  /// Scale image to thumbnail size (synchronous, no file I/O)
  private func scaleThumbnail(_ image: NSImage, maxSize: CGFloat) -> NSImage {
    PerfSignpost.measure("scaleThumbnailInner") {
      let originalSize = image.size
      guard originalSize.width > 0, originalSize.height > 0 else { return image }

      let scale: CGFloat = if originalSize.width > originalSize.height {
        min(maxSize / originalSize.width, 1.0)
      } else {
        min(maxSize / originalSize.height, 1.0)
      }
      if scale >= 1.0 { return image }

      let newSize = CGSize(
        width: originalSize.width * scale,
        height: originalSize.height * scale
      )
      let thumbnail = NSImage(size: newSize)
      thumbnail.lockFocus()
      NSGraphicsContext.current?.imageInterpolation = .high
      image.draw(
        in: NSRect(origin: .zero, size: newSize),
        from: NSRect(origin: .zero, size: originalSize),
        operation: .copy,
        fraction: 1.0
      )
      thumbnail.unlockFocus()
      return thumbnail
    }
  }

  /// Refresh thumbnail for an item after its image was updated on disk (e.g. annotation saved)
  func refreshItemThumbnail(id: UUID) async {
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .debug,
        .ui,
        "Quick access thumbnail refresh skipped; item missing",
        context: ["itemId": id.uuidString]
      )
      return
    }
    let url = items[index].url
    let fileAccess = fileAccessManager.beginAccessingURL(url)
    defer { fileAccess.stop() }
    let result = await ThumbnailGenerator.generate(from: url)
    guard let newThumbnail = result.thumbnail else {
      logger.warning("Thumbnail refresh failed for \(url.lastPathComponent)")
      DiagnosticLogger.shared.log(
        .warning,
        .ui,
        "Quick access thumbnail refresh failed",
        context: ["fileName": url.lastPathComponent]
      )
      return
    }
    // Re-check index (item may have been removed during async thumbnail generation)
    guard let freshIndex = items.firstIndex(where: { $0.id == id }) else { return }
    items[freshIndex].thumbnail = newThumbnail
    items[freshIndex].thumbnailVersion = UUID()
    pinWindowManager.update(item: items[freshIndex])
    logger.info("Thumbnail refreshed for \(url.lastPathComponent)")
    DiagnosticLogger.shared.log(
      .debug,
      .ui,
      "Quick access thumbnail refreshed",
      context: ["fileName": url.lastPathComponent]
    )
  }

  // MARK: - Card Action Shortcuts

  /// Single writer for hover state. Card action shortcuts shadow the frontmost
  /// app's keyboard while registered, so hover-exit must always reach here.
  func setHoveredItem(id: UUID, hovering: Bool) {
    if hovering {
      guard items.contains(where: { $0.id == id }) else { return }
      hoveredItemID = id
    } else {
      guard hoveredItemID == id else { return }
      hoveredItemID = nil
    }
    hoverShortcutRegistry.setHoverActive(hoveredItemID != nil)
  }

  func clearHoveredItem() {
    guard hoveredItemID != nil else { return }
    hoveredItemID = nil
    hoverShortcutRegistry.setHoverActive(false)
  }

  /// A card can vanish under the pointer (countdown, delete, editor open) without
  /// SwiftUI reporting hover-exit, which would leave the bindings registered.
  private func invalidateHoverIfItemGone() {
    guard let hoveredItemID else { return }
    guard !items.contains(where: { $0.id == hoveredItemID }) else { return }
    clearHoveredItem()
  }

  private func handleCardShortcut(_ action: QuickAccessActionKind) {
    guard let hoveredItemID, items.contains(where: { $0.id == hoveredItemID }) else { return }
    guard QuickAccessActionConfigurationStore.shared.isEnabled(action) else { return }

    cardShortcutTrigger.send(
      QuickAccessCardShortcutTrigger(itemID: hoveredItemID, action: action)
    )
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access card action triggered via shortcut",
      context: ["itemId": hoveredItemID.uuidString, "action": action.rawValue]
    )
  }

  func suspendForCapture() {
    clearHoveredItem()
    panelController.suspendMouseMonitors()
    pinWindowManager.suspendAllMouseMonitors()
  }

  func resumeAfterCapture() {
    panelController.resumeMouseMonitors()
    pinWindowManager.resumeAllMouseMonitors()
  }

  /// Dismiss all screenshots
  func dismissAll() {
    let count = items.count
    if annotationEditingItemID != nil {
      annotationEditingItemID = nil
      annotationEditingURL = nil
      annotationSourceIdentity = nil
      annotationEditorSessionID = nil
      panelController.setAnnotationEditorInteractionEnabled(false)
    }
    for item in items {
      cancelDismissTimer(for: item.id)
      releaseCardFile(item)
      ClipboardArtifactLeaseManager.shared.release(
        url: item.url,
        consumer: "quick-access-annotation:\(item.id.uuidString)"
      )
    }
    pinWindowManager.closeAll()
    items.removeAll()
    editingItemIds.removeAll()
    annotationWriteInFlight.removeAll()
    annotationRenderInFlight.removeAll()
    activityHoldItemIds.removeAll()
    artifactRetryHandlers.removeAll()
    hidePanel()
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access dismissed all items",
      context: ["itemCount": "\(count)"]
    )
  }

  /// Copy item to clipboard (cloud link if available, otherwise image or video file URL)
  func copyToClipboard(id: UUID) {
    guard let item = items.first(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .clipboard,
        "Quick access clipboard copy missed item",
        context: ["itemId": id.uuidString]
      )
      return
    }

    // If cloud URL is available, copy the cloud link as text
    if let cloudURL = item.cloudURL {
      guard item.allows(.copy) else {
        reportNotReady(item, operation: .copy)
        return
      }
      let pasteboard = clipboardPasteboard
      guard copyText(cloudURL.absoluteString, to: pasteboard) else {
        lastOperationError = AppText.value("qaClipboardFailed", language: language)
        showTextCopyFallback(cloudURL.absoluteString)
        return
      }
      DiagnosticLogger.shared.log(
        .info,
        .clipboard,
        "Quick access copied cloud link to clipboard",
        context: ["fileName": item.url.lastPathComponent]
      )
      dismissCard(id: id)
      SoundManager.play("Pop")
      return
    }

    guard item.allows(.copy) else {
      reportNotReady(item, operation: .copy)
      return
    }

    let url = item.url
    let isVideo = item.isVideo

    // Write to the clipboard BEFORE removing the card. Image copies register a
    // lease so the temp file survives dismissal and stays readable until the
    // pasteboard changes.
    let copied: Bool
    if isVideo {
      copied = ClipboardHelper.copyMediaFile(from: url)
    } else {
      copied = SmartCaptureClipboard.copy(
        imageURL: url,
        artifactID: item.artifactID,
        captureID: item.captureID,
        to: clipboardPasteboard
      )
    }

    guard copied else {
      lastOperationError = AppText.value("qaClipboardFailed", language: language)
      DiagnosticLogger.shared.log(
        .error,
        .clipboard,
        "Quick access clipboard copy failed; card kept",
        context: ["fileName": url.lastPathComponent]
      )
      return
    }

    DiagnosticLogger.shared.log(
      .info,
      .clipboard,
      isVideo
        ? "Quick access copied video file to clipboard"
        : "Quick access copied image to clipboard",
      context: ["fileName": url.lastPathComponent]
    )

    // Remove card from UI without deleting the temp file (same as drag-to-app).
    dismissCard(id: id)

    // File-based clipboard: the file must stay on disk so the receiving app
    // can read it at paste time. The lease is released when the pasteboard
    // changeCount moves past this copy.

    tempCaptureManager.reclaimPendingIfReleased()
    SoundManager.play("Pop")
  }

  private func reportNotReady(_ item: QuickAccessItem, operation: QuickAccessFileOperation) {
    guard let key = QuickAccessOperationCoordinator.userMessageKey(for: item.artifactState) else { return }
    let message = AppText.value(key, language: language)
    lastOperationError = message
    DiagnosticLogger.shared.log(
      .warning,
      .action,
      "Quick access \(operation.rawValue) rejected before artifact became ready",
      context: [
        "itemId": item.id.uuidString,
        "state": item.artifactState.rawValue,
      ]
    )
  }

  /// Delete item from disk and remove from stack.
  ///
  /// The card is removed only after the file operation succeeded, so a failed
  /// delete never leaves the user with no way to retry.
  @discardableResult
  func deleteItem(id: UUID) -> Bool {
    guard let item = items.first(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .action,
        "Quick access delete missed item",
        context: ["itemId": id.uuidString]
      )
      return false
    }
    guard QuickAccessOperationCoordinator.mayStartDelete(state: item.artifactState) else {
      reportNotReady(item, operation: .delete)
      return false
    }
    guard !annotationWriteInFlight.contains(id), !annotationRenderInFlight.contains(id) else {
      reportNotReady(item, operation: .delete)
      return false
    }

    let url = item.url
    let isTempFile = item.isTemporaryArtifact || tempCaptureManager.isTempFile(url)
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access delete requested",
      context: ["fileName": url.lastPathComponent, "temp": isTempFile ? "true" : "false"]
    )

    cancelDismissTimer(for: id)
    do {
      if isTempFile {
        try tempCaptureManager.deleteTempFileIfPresent(at: url)
      } else if FileManager.default.fileExists(atPath: url.path) {
        let fileAccess = fileAccessManager.beginAccessingURL(url)
        defer { fileAccess.stop() }
        let historyEntry = SmartCaptureHistoryStore.entries().first {
          $0.url.standardizedFileURL == url.standardizedFileURL
        }
        if let historyEntry {
          switch CaptureHistoryFileStatus.check(historyEntry) {
          case .available:
            try CaptureHistoryFile.trash(historyEntry)
          case .unverified:
            guard CaptureHistoryFileIdentity(url) != nil else {
              throw QuickAccessDeleteError.notRegularFile
            }
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
          case .changed:
            throw QuickAccessDeleteError.fileChanged
          case .unavailable:
            if FileManager.default.fileExists(atPath: url.path) {
              throw QuickAccessDeleteError.fileChanged
            }
          }
        } else {
          // No history identity to compare: still refuse directories and
          // symlinks (lstat must report a regular file).
          guard CaptureHistoryFileIdentity(url) != nil else {
            throw QuickAccessDeleteError.notRegularFile
          }
          try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        if item.isVideo {
          try? RecordingMetadataStore.delete(for: url)
        }
      }
    } catch {
      let isIdentityFailure = error is QuickAccessDeleteError || error is CaptureHistoryFile.Failure
      let message = AppText.value(
        isIdentityFailure ? "qaDeleteChanged" : "qaDeleteFailed",
        language: language
      )
      if let index = items.firstIndex(where: { $0.id == id }) {
        items[index].artifactErrorDescription = message
      }
      lastOperationError = message
      logger.error("Failed to delete item \(url.lastPathComponent): \(error.localizedDescription)")
      DiagnosticLogger.shared.logError(
        .fileAccess,
        error,
        "Quick access delete failed; card kept",
        context: ["fileName": url.lastPathComponent]
      )
      return false
    }

    CaptureHistoryStore.shared.removeByFilePath(url.path)
    removeItem(id: id)
    return true
  }

  /// Open screenshot in Finder
  func openInFinder(id: UUID) {
    guard let item = items.first(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .action,
        "Quick access reveal in Finder missed item",
        context: ["itemId": id.uuidString]
      )
      return
    }
    guard item.allows(.open) else {
      reportNotReady(item, operation: .open)
      return
    }

    guard !item.isTemporaryArtifact else {
      // Revealing a temp file in Finder used to delete it right after the
      // card dismissal. Promote first, then reveal the permanent artifact.
      promoteItem(id: id, revealInFinder: true)
      return
    }

    let url = item.url
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access reveal in Finder requested",
      context: ["fileName": url.lastPathComponent]
    )
    dismissCard(id: id)
    Task { @MainActor in
      let fileAccess = fileAccessManager.beginAccessingURL(url)
      defer { fileAccess.stop() }
      NSWorkspace.shared.selectFile(url.path, inFileViewerRootedAtPath: "")
    }
  }

  func saveItem(id: UUID) {
    promoteItem(id: id, revealInFinder: false)
  }

  /// Promote a temporary artifact into the export folder. The card, history
  /// path and Finder reveal are committed only after the file operation
  /// succeeded; on failure the card stays and shows a retryable error.
  private func promoteItem(id: UUID, revealInFinder: Bool) {
    guard let item = items.first(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .action,
        "Quick access save missed item",
        context: ["itemId": id.uuidString]
      )
      return
    }
    guard QuickAccessOperationCoordinator.mayStartSave(state: item.artifactState) else {
      reportNotReady(item, operation: revealInFinder ? .open : .save)
      return
    }
    guard !annotationWriteInFlight.contains(id), !annotationRenderInFlight.contains(id) else {
      reportNotReady(item, operation: revealInFinder ? .open : .save)
      return
    }

    guard item.isTemporaryArtifact else {
      // Already permanent: never copy it a second time.
      if revealInFinder {
        lastOperationError = nil
        dismissCard(id: id)
        Task { @MainActor in
          NSWorkspace.shared.selectFile(item.url.path, inFileViewerRootedAtPath: "")
        }
      } else {
        NSWorkspace.shared.selectFile(item.url.path, inFileViewerRootedAtPath: "")
      }
      return
    }

    let tempURL = item.url
    let configuration = resolvedSaveConfiguration()
    let baseName = tempURL.deletingPathExtension().lastPathComponent
    let captureID = item.captureID
    let isVideo = item.isVideo
    let fallbackWidth = item.pixelWidth
    let fallbackHeight = item.pixelHeight
    cancelDismissTimer(for: id)
    updateArtifactState(id: id, state: .promoting, error: nil)

    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access manual save requested",
      context: ["fileName": tempURL.lastPathComponent]
    )

    Task { @MainActor [weak self] in
      let result = await Task.detached(priority: .utility) {
        Result {
          try Self.promoteTemporaryFile(
            sourceURL: tempURL,
            isVideo: isVideo,
            configuration: configuration,
            baseName: baseName,
            captureID: captureID,
            fallbackWidth: fallbackWidth,
            fallbackHeight: fallbackHeight
          )
        }
      }.value

      guard let self else { return }
      switch result {
      case .success(let promoted):
        CaptureHistoryStore.shared.recordSavedCapture(
          url: promoted.url,
          width: promoted.pixelWidth,
          height: promoted.pixelHeight,
          byteCount: promoted.byteCount,
          previousPath: tempURL.path,
          isVideo: isVideo
        )

        if let index = self.items.firstIndex(where: { $0.id == id }) {
          let previousURL = self.items[index].url
          if previousURL.standardizedFileURL != promoted.url.standardizedFileURL {
            ClipboardArtifactLeaseManager.shared.release(
              url: previousURL,
              consumer: "quick-access-card:\(id.uuidString)"
            )
          }
          self.items[index].url = promoted.url
          self.items[index].artifactState = .ready
          self.items[index].artifactErrorDescription = nil
          self.items[index].isTemporaryArtifact = false
          self.items[index].pixelWidth = promoted.pixelWidth
          self.items[index].pixelHeight = promoted.pixelHeight
          ClipboardArtifactLeaseManager.shared.retain(
            url: promoted.url,
            consumer: "quick-access-card:\(id.uuidString)"
          )
          self.pinWindowManager.update(item: self.items[index])
        }
        self.artifactRetryHandlers.removeValue(forKey: id)
        self.lastOperationError = nil

        if tempURL.standardizedFileURL != promoted.url.standardizedFileURL {
          self.tempCaptureManager.scheduleReclaimIfUnused(tempURL)
        }

        if revealInFinder {
          let fileAccess = self.fileAccessManager.beginAccessingURL(promoted.url)
          defer { fileAccess.stop() }
          NSWorkspace.shared.selectFile(promoted.url.path, inFileViewerRootedAtPath: "")
        }
        self.dismissCard(id: id)
        DiagnosticLogger.shared.log(
          .info,
          .action,
          "Quick access manual save completed",
          context: ["fileName": promoted.url.lastPathComponent]
        )

      case .failure(let error):
        let message = AppText.value("qaArtifactFailed", language: self.language)
        self.updateArtifactState(id: id, state: .ready, error: message)
        self.lastOperationError = message
        DiagnosticLogger.shared.logError(
          .fileAccess,
          error,
          "Quick access manual save failed; card kept",
          context: ["fileName": tempURL.lastPathComponent]
        )
      }
    }
  }

  private struct QuickAccessPromotionResult: Sendable {
    let url: URL
    let pixelWidth: Int
    let pixelHeight: Int
    let byteCount: Int64
  }

  private enum QuickAccessPromotionError: Error {
    case unreadableSource
    case destinationCollision
  }

  /// Re-encode (or copy, for recordings) a temporary capture into the unified
  /// save folder. The temporary source is never removed here: a pasteboard
  /// lease may still need it after the card has been promoted.
  private nonisolated static func promoteTemporaryFile(
    sourceURL: URL,
    isVideo: Bool,
    configuration: QuickAccessSaveConfiguration,
    baseName: String,
    captureID: UUID,
    fallbackWidth: Int,
    fallbackHeight: Int
  ) throws -> QuickAccessPromotionResult {
    try configuration.validateDestination()
    if isVideo {
      let fileManager = FileManager.default
      let directory = configuration.outputDirectory
      try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
      guard fileManager.isWritableFile(atPath: directory.path) else {
        throw CaptureArtifactError.destinationNotWritable
      }
      let ext = sourceURL.pathExtension.isEmpty ? "mov" : sourceURL.pathExtension
      var index = 1
      while true {
        let suffix = index == 1 ? "" : "_\(index)"
        let candidate = directory.appendingPathComponent("\(baseName)\(suffix).\(ext)")
        do {
          try fileManager.copyItem(at: sourceURL, to: candidate)
          let attributes = try? fileManager.attributesOfItem(atPath: candidate.path)
          let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
          return QuickAccessPromotionResult(
            url: candidate.resolvingSymlinksInPath(),
            pixelWidth: fallbackWidth,
            pixelHeight: fallbackHeight,
            byteCount: size
          )
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
          index += 1
          if index > 10_000 { throw QuickAccessPromotionError.destinationCollision }
        } catch {
          throw error
        }
      }
    }

    guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
      throw QuickAccessPromotionError.unreadableSource
    }
    let artifact = try CaptureArtifactStore.shared.write(
      CaptureArtifactStore.WriteRequest(
        captureID: captureID,
        image: SendableScreenCaptureImage(value: image),
        directory: configuration.outputDirectory,
        baseName: baseName,
        format: configuration.format,
        quality: configuration.quality,
        isTemporary: false
      )
    )
    return QuickAccessPromotionResult(
      url: artifact.url.resolvingSymlinksInPath(),
      pixelWidth: artifact.pixelWidth,
      pixelHeight: artifact.pixelHeight,
      byteCount: artifact.byteCount
    )
  }

  /// Update position setting
  func setPosition(_ newPosition: QuickAccessPosition) {
    position = newPosition
    DiagnosticLogger.shared.log(
      .info,
      .preferences,
      "Quick access position changed",
      context: ["position": newPosition.rawValue]
    )
  }

  // MARK: - Private Methods

  private func showPanel() {
    guard presentsPanel else {
      headlessPanelVisible = true
      DiagnosticLogger.shared.log(
        .debug,
        .ui,
        "Quick access panel suppressed in headless host",
        context: ["itemCount": "\(items.count)"]
      )
      return
    }
    let stackView = QuickAccessStackView(manager: self)
    let size = calculateMaxPanelSize()
    panelController.show(
      stackView,
      size: size,
      itemCount: visiblePanelItemCount,
      scale: CGFloat(overlayScale)
    )
    installEditHotKeyIfNeeded()
    DiagnosticLogger.shared.log(
      .debug,
      .ui,
      "Quick access panel shown",
      context: ["itemCount": "\(items.count)"]
    )
  }

  /// Ensure a panel exists for the capture that just landed, on the display that
  /// capture happened on. A panel already sliding out is not reusable — it would
  /// finish closing and swallow the new card — so that case gets a fresh show.
  private func showPanelIfNeeded() {
    guard presentsPanel else {
      headlessPanelVisible = true
      return
    }
    guard panelController.isVisible, !panelController.isDismissing else {
      showPanel()
      return
    }
    panelController.moveToActiveScreenIfNeeded()
  }

  #if DEBUG
  /// Test seam: panel visibility is private state, but "last card copied closes
  /// the panel" is a product guarantee that needs a real assertion.
  var testIsPanelVisible: Bool { presentsPanel ? panelController.isVisible : headlessPanelVisible }
  var testAnnotationEditingItemID: UUID? { annotationEditingItemID }

  func testCopyAndCloseAnnotatedItem(id: UUID, image: CGImage) -> Bool {
    guard let item = items.first(where: { $0.id == id }) else { return false }
    return copyAndCloseAnnotatedItem(item, annotated: image)
  }

  func testCompleteAnnotatedItem(id: UUID, image: CGImage, saveCopy: Bool = false) -> Bool {
    guard annotationEditingItemID == id,
          !annotationWriteInFlight.contains(id),
          let item = items.first(where: { $0.id == id }) else { return false }
    persistAnnotatedImage(image, for: item, saveCopy: saveCopy)
    return true
  }

  func testCancelAnnotationEditing() {
    restoreAnnotationEditor()
  }
  #endif

  private func hidePanel() {
    clearHoveredItem()
    removeEditHotKey()
    guard presentsPanel else {
      headlessPanelVisible = false
      return
    }
    panelController.hide()
  }

  /// Replace the visible Quick Access stack with the annotation editor in the
  /// same floating panel. This keeps the screenshot at its current screen
  /// position and avoids opening a second centered window.
  @discardableResult
  func presentAnnotationEditor(for item: QuickAccessItem, language: AppLanguage) -> Bool {
    // The caller may still hold the placeholder snapshot returned before the
    // artifact became ready. Resolve the live card by identity so its current
    // state and URL are authoritative.
    guard let liveItem = items.first(where: { $0.id == item.id }) else { return false }
    guard !liveItem.isVideo,
          !annotationWriteInFlight.contains(liveItem.id),
          !annotationRenderInFlight.contains(liveItem.id),
          liveItem.artifactState == .ready,
          let source = CGImageSourceCreateWithURL(liveItem.url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
      return false
    }

    if annotationEditingItemID != nil {
      restoreAnnotationEditor()
    }
    if presentsPanel, !panelController.isVisible {
      showPanel()
    }

    annotationEditingItemID = liveItem.id
    annotationEditingURL = liveItem.url
    annotationSourceIdentity = CaptureHistoryFileIdentity(liveItem.url)
    annotationEditorLanguage = language
    let sessionID = UUID()
    annotationEditorSessionID = sessionID
    ClipboardArtifactLeaseManager.shared.retain(
      url: liveItem.url,
      consumer: "quick-access-annotation:\(liveItem.id.uuidString)"
    )
    setWindowOpen(id: liveItem.id, isOpen: true)
    pauseCountdownForEditingItem(liveItem.id)
    let model = SmartAnnotationModel(initialTool: .rectangle)
    let editor = SmartAnnotationEditor(
      image: image,
      language: language,
      model: model,
      embedded: true,
      onCancel: { [weak self] in
        self?.restoreAnnotationEditor()
      },
      onComplete: { [weak self] in
        guard let self,
              self.annotationEditorSessionID == sessionID,
              self.annotationEditingItemID == liveItem.id,
              !self.annotationWriteInFlight.contains(liveItem.id),
              !self.annotationRenderInFlight.contains(liveItem.id),
              !model.blocksExportForPendingPrivacy else { return }
        self.annotationRenderInFlight.insert(liveItem.id)
        let snapshot = QuickAccessAnnotationSnapshot(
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
          self.annotationRenderInFlight.remove(liveItem.id)
          guard self.annotationEditorSessionID == sessionID,
                self.annotationEditingItemID == liveItem.id else { return }
          guard let annotated else {
            let message = AppText.value("qaArtifactFailed", language: self.language)
            self.lastOperationError = message
            if let index = self.items.firstIndex(where: { $0.id == liveItem.id }) {
              self.items[index].artifactErrorDescription = message
            }
            return
          }
          self.completeAnnotationWriteback(id: liveItem.id, annotated: annotated)
        }
      },
      onCopyAndClose: { [weak self] in
        guard let self,
              self.annotationEditorSessionID == sessionID,
              self.annotationEditingItemID == liveItem.id,
              !self.annotationWriteInFlight.contains(liveItem.id),
              !self.annotationRenderInFlight.contains(liveItem.id),
              !model.blocksExportForPendingPrivacy else { return }
        self.annotationRenderInFlight.insert(liveItem.id)
        let snapshot = QuickAccessAnnotationSnapshot(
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
          self.annotationRenderInFlight.remove(liveItem.id)
          guard self.annotationEditorSessionID == sessionID,
                self.annotationEditingItemID == liveItem.id else { return }
          guard let annotated else {
            let message = AppText.value("qaArtifactFailed", language: self.language)
            self.lastOperationError = message
            return
          }
          _ = self.copyAndCloseAnnotatedItem(liveItem, annotated: annotated)
        }
      }
    )
    if presentsPanel {
      panelController.enterAnnotationEditorLayout()
    }
    panelController.updateContent(editor)
    panelController.setAnnotationEditorInteractionEnabled(true)
    return true
  }

  private func completeAnnotationWriteback(id: UUID, annotated: CGImage) {
    guard annotationEditingItemID == id,
          !annotationWriteInFlight.contains(id),
          let item = items.first(where: { $0.id == id }) else { return }
    if item.isTemporaryArtifact {
      persistAnnotatedImage(annotated, for: item)
      return
    }
    guard !SmartCaptureToast.isTestHost else { return }
    let session = annotationEditorSessionID
    let dialog = NSAlert()
    dialog.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
    dialog.messageText = AppText.value("qaSaveChangesQuestion", language: annotationEditorLanguage)
    dialog.informativeText = item.url.lastPathComponent
    dialog.addButton(withTitle: AppText.value("qaSaveCopy", language: annotationEditorLanguage))
    dialog.addButton(withTitle: AppText.value("cancel", language: annotationEditorLanguage)).keyEquivalent = "\u{1b}"
    dialog.addButton(withTitle: AppText.value("qaUpdateOriginal", language: annotationEditorLanguage))
    let choice = dialog.runModal()
    guard annotationEditorSessionID == session, annotationEditingItemID == id else { return }
    switch choice {
    case .alertFirstButtonReturn: persistAnnotatedImage(annotated, for: item, saveCopy: true)
    case .alertThirdButtonReturn: persistAnnotatedImage(annotated, for: item)
    default: return
    }
  }

  /// Copy leaves permanent originals intact. A temporary card still needs the
  /// edited pixels so a subsequent Save exports the same picture.
  @discardableResult
  private func copyAndCloseAnnotatedItem(
    _ item: QuickAccessItem,
    annotated: CGImage
  ) -> Bool {
    guard annotationEditingItemID == item.id, !annotationWriteInFlight.contains(item.id) else {
      return false
    }
    guard let currentItem = items.first(where: { $0.id == item.id }) else { return false }
    guard SmartCaptureClipboard.copy(
      image: annotated,
      to: clipboardPasteboard
    ) else {
      lastOperationError = AppText.value("qaClipboardFailed", language: language)
      DiagnosticLogger.shared.log(
        .error,
        .clipboard,
        "Quick access annotate Copy & Close failed; editor kept"
      )
      return false
    }
    if currentItem.isTemporaryArtifact {
      persistAnnotatedImage(annotated, for: currentItem)
    }
    restoreAnnotationEditor()
    return true
  }

  private func persistAnnotatedImage(
    _ annotated: CGImage, for item: QuickAccessItem, saveCopy: Bool = false,
    retryIdentity: CaptureHistoryFileIdentity? = nil
  ) {
    guard !annotationWriteInFlight.contains(item.id),
          let currentIndex = items.firstIndex(where: { $0.id == item.id }) else { return }
    let current = items[currentIndex]
    guard current.artifactState == .ready || current.artifactState == .failed else { return }
    let targetURL = current.url
    let selectedIdentity = retryIdentity ?? annotationSourceIdentity
    let saveDestination = saveCopy ? resolvedSaveConfiguration() : nil
    let captureID = current.captureID
    annotationWriteInFlight.insert(item.id)
    cancelDismissTimer(for: item.id)
    updateArtifactState(id: item.id, state: .promoting, error: nil)
    lastOperationError = nil
    #if DEBUG
    let delay = testAnnotationWriteDelay
    #else
    let delay: TimeInterval = 0
    #endif
    let language = self.annotationEditorLanguage == .system
      ? self.language
      : self.annotationEditorLanguage
    Task { [weak self] in
      let result: Result<CaptureArtifact, Error> = await Task.detached(priority: .userInitiated) {
        if delay > 0 {
          try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        return await CaptureImageWorkGate.shared.withPermit {
          Result {
            if let destination = saveDestination {
              try destination.validateDestination()
              return try CaptureArtifactStore.shared.write(.init(
                captureID: captureID,
                image: SendableScreenCaptureImage(value: annotated),
                directory: destination.outputDirectory,
                baseName: "MacPilotCapture_edited_" + UUID().uuidString,
                format: destination.format,
                quality: destination.quality,
                isTemporary: false
              ))
            }
            guard let selectedIdentity, CaptureHistoryFileIdentity(targetURL) == selectedIdentity else {
              throw CaptureHistoryFile.Failure.changed
            }
            let updated = try Self.writeAnnotatedImage(annotated, to: targetURL)
            ScheduledCaptureOwnership.clear(at: targetURL)
            return updated
          }
        }
      }.value
      guard let self else { return }
      self.annotationWriteInFlight.remove(item.id)
      switch result {
      case .success(let artifact):
        self.artifactRetryHandlers.removeValue(forKey: item.id)
        if saveCopy {
          CaptureHistoryStore.shared.recordSavedCapture(
            url: artifact.url, width: artifact.pixelWidth, height: artifact.pixelHeight,
            byteCount: artifact.byteCount, previousPath: nil, isVideo: false
          )
          self.updateItemURL(id: item.id, newURL: artifact.url)
        } else {
          CaptureHistoryStore.shared.updateMetrics(
            url: targetURL, width: artifact.pixelWidth, height: artifact.pixelHeight,
            byteCount: artifact.byteCount
          )
        }
        if let index = self.items.firstIndex(where: { $0.id == item.id }) {
          self.items[index].thumbnail = Self.cgImageThumbnail(annotated, maxSize: 200)
          self.items[index].thumbnailVersion = UUID()
          self.items[index].pixelWidth = artifact.pixelWidth
          self.items[index].pixelHeight = artifact.pixelHeight
          self.updateArtifactState(id: item.id, state: .ready, error: nil)
          self.markCloudStale(id: item.id)
          let fullImage = NSImage(
            cgImage: annotated,
            size: NSSize(width: annotated.width, height: annotated.height)
          )
          self.pinWindowManager.update(item: self.items[index], imageOverride: fullImage)
        }
        self.lastOperationError = nil
        if self.annotationEditingItemID == item.id {
          self.restoreAnnotationEditor()
        }
        DiagnosticLogger.shared.log(
          .info,
          .action,
          "Quick access annotation write completed",
          context: ["fileName": targetURL.lastPathComponent]
        )
      case .failure(let error):
        let message = AppText.value("qaArtifactFailed", language: language)
        self.lastOperationError = message
        if let index = self.items.firstIndex(where: { $0.id == item.id }) {
          self.items[index].artifactState = .ready
          self.items[index].artifactErrorDescription = message
          self.cancelDismissTimer(for: item.id)
        }
        self.artifactRetryHandlers[item.id] = { [weak self] in
          guard let self, let retryItem = self.items.first(where: { $0.id == item.id }) else { return }
          self.persistAnnotatedImage(
            annotated, for: retryItem, saveCopy: saveCopy, retryIdentity: selectedIdentity
          )
        }
        DiagnosticLogger.shared.logError(
          .fileAccess,
          error,
          "Quick access annotate Copy & Close save failed; original kept",
          context: ["fileName": targetURL.lastPathComponent]
        )
      }
    }
  }

  /// Encode and replace the capture only after the new bytes decode at the
  /// expected pixel size. A failure leaves the original file untouched; the
  /// staging file never outlives the attempt.
  ///
  /// This is still one artifact-store write: the store owns staging, decode
  /// validation and the atomic replacement, so an annotation save cannot grow
  /// a second, weaker file-writing path beside the capture pipeline.
  @discardableResult
  nonisolated static func writeAnnotatedImage(_ image: CGImage, to url: URL) throws -> CaptureArtifact {
    let format = ScreenCaptureImageFormat(fileExtension: url.pathExtension) ?? .png
    return try CaptureArtifactStore.shared.write(
      to: url,
      image: SendableScreenCaptureImage(value: image),
      format: format,
      quality: 1
    )
  }

  private func restoreAnnotationEditor() {
    guard let id = annotationEditingItemID else { return }
    annotationEditingItemID = nil
    annotationEditorSessionID = nil
    annotationSourceIdentity = nil
    if let url = annotationEditingURL {
      ClipboardArtifactLeaseManager.shared.release(
        url: url,
        consumer: "quick-access-annotation:\(id.uuidString)"
      )
    }
    annotationEditingURL = nil
    panelController.setAnnotationEditorInteractionEnabled(false)
    setWindowOpen(id: id, isOpen: false)
    resumeCountdownForEditingItem(id)
    guard !items.isEmpty else {
      hidePanel()
      return
    }
    if presentsPanel {
      panelController.restoreCardLayout(size: calculateMaxPanelSize())
    }
    panelController.updateContent(QuickAccessStackView(manager: self))
    refreshPanelInteractionMetrics()
  }

  @discardableResult
  func openEditorForNewestItem() -> Bool {
    guard isEnabled, panelController.isVisible, let item = items.first else { return false }
    if item.isVideo {
      VideoEditorManager.shared.openEditor(for: item)
    } else {
      AnnotateManager.shared.openAnnotation(for: item)
    }
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access editor opened via keyboard shortcut",
      context: ["itemId": item.id.uuidString, "isVideo": item.isVideo ? "true" : "false"]
    )
    return true
  }

  private func installEditHotKeyIfNeeded() {
    guard openEditorShortcutEnabled else { return }
    guard editHotKeyRef == nil, let shortcut = openEditorShortcut else { return }

    if editHotKeyHandler == nil {
      var spec = EventTypeSpec(
        eventClass: OSType(kEventClassKeyboard),
        eventKind: OSType(kEventHotKeyPressed)
      )
      let callback: EventHandlerUPP = { _, event, userData in
        guard let userData, let event else { return OSStatus(eventNotHandledErr) }
        var hotKeyID = EventHotKeyID()
        GetEventParameter(
          event,
          EventParamName(kEventParamDirectObject),
          EventParamType(typeEventHotKeyID),
          nil,
          MemoryLayout<EventHotKeyID>.size,
          nil,
          &hotKeyID
        )
        let manager = Unmanaged<QuickAccessManager>.fromOpaque(userData).takeUnretainedValue()
        guard hotKeyID.signature == manager.editHotKeyID.signature else {
          return OSStatus(eventNotHandledErr)
        }
        DispatchQueue.main.async {
          MainActor.assumeIsolated { _ = manager.openEditorForNewestItem() }
        }
        return noErr
      }
      InstallEventHandler(
        GetApplicationEventTarget(),
        callback,
        1,
        &spec,
        Unmanaged.passUnretained(self).toOpaque(),
        &editHotKeyHandler
      )
    }

    RegisterEventHotKey(
      shortcut.keyCode,
      shortcut.modifiers,
      editHotKeyID,
      GetApplicationEventTarget(),
      0,
      &editHotKeyRef
    )
  }

  private func removeEditHotKey() {
    if let editHotKeyRef {
      UnregisterEventHotKey(editHotKeyRef)
      self.editHotKeyRef = nil
    }
  }

  func setOpenEditorShortcut(_ config: ShortcutConfig?) {
    openEditorShortcut = config
    if let config, let data = try? JSONEncoder().encode(config) {
      UserDefaults.standard.set(data, forKey: Keys.openEditorShortcut)
    } else {
      UserDefaults.standard.set(explicitEmptyShortcutData, forKey: Keys.openEditorShortcut)
    }
    if editHotKeyRef != nil || openEditorShortcutEnabled {
      removeEditHotKey()
      installEditHotKeyIfNeeded()
    }
  }

  private func loadOpenEditorShortcut() {
    guard let data = UserDefaults.standard.data(forKey: Keys.openEditorShortcut) else {
      openEditorShortcut = Self.defaultOpenEditorShortcut
      return
    }
    if data == explicitEmptyShortcutData {
      openEditorShortcut = nil
      return
    }
    openEditorShortcut =
      (try? JSONDecoder().decode(ShortcutConfig.self, from: data)) ?? Self.defaultOpenEditorShortcut
  }

  private var visiblePanelItemCount: Int {
    let actuallyVisibleItems = items.filter { !(hideCardWhenWindowOpen && $0.isWindowOpen) }
    return min(actuallyVisibleItems.count, maxVisibleItems)
  }

  private func refreshPanelInteractionMetrics() {
    panelController.updateInteractionMetrics(
      itemCount: visiblePanelItemCount,
      scale: CGFloat(overlayScale)
    )
  }

  private func item(matching url: URL) -> QuickAccessItem? {
    let standardizedURL = url.standardizedFileURL
    return items.first { $0.url.standardizedFileURL == standardizedURL }
  }

  private func insertRestoredHistoryItem(
    _ item: QuickAccessItem,
    needsRetry: Bool,
    retryURL: URL
  ) {
    retainCardFile(item)
    withAnimation(QuickAccessAnimations.cardInsert) {
      if items.count >= maxVisibleItems, let oldest = items.last {
        cancelDismissTimer(for: oldest.id)
        pinWindowManager.close(id: oldest.id)
        releaseCardFile(oldest)
        items.removeLast()
        DiagnosticLogger.shared.log(
          .debug,
          .ui,
          "Quick access trimmed oldest item for history restore",
          context: ["maxVisibleItems": "\(maxVisibleItems)"]
        )
      }
      items.insert(item, at: 0)
    }

    showPanelIfNeeded()

    if autoDismissEnabled {
      startDismissTimer(for: item.id)
    }

    if needsRetry {
      scheduleThumbnailRetry(for: item.id, url: retryURL)
    }
  }

  private func insertCapturePlaceholderItem(_ item: QuickAccessItem) {
    retainCardFile(item)
    withAnimation(QuickAccessAnimations.cardInsert) {
      if items.count >= maxVisibleItems, let oldest = items.last {
        cancelDismissTimer(for: oldest.id)
        pinWindowManager.close(id: oldest.id)
        releaseCardFile(oldest)
        items.removeLast()
      }
      items.insert(item, at: 0)
    }
    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access placeholder added",
      context: [
        "fileName": item.url.lastPathComponent,
        "itemCount": "\(items.count)",
        "artifactId": item.artifactID.uuidString,
      ]
    )
    showPanelIfNeeded()
    // No countdown until the artifact reaches .ready.
  }

  private func insertScreenshotItem(_ item: QuickAccessItem, retryURL: URL? = nil) {
    retainCardFile(item)
    // Animate insertion explicitly — no implicit .animation on the stack.
    withAnimation(QuickAccessAnimations.cardInsert) {
      if items.count >= maxVisibleItems, let oldest = items.last {
        cancelDismissTimer(for: oldest.id)
        pinWindowManager.close(id: oldest.id)
        releaseCardFile(oldest)
        items.removeLast()
        DiagnosticLogger.shared.log(
          .debug,
          .ui,
          "Quick access trimmed oldest item",
          context: ["maxVisibleItems": "\(maxVisibleItems)"]
        )
      }
      items.insert(item, at: 0)
    }

    DiagnosticLogger.shared.log(
      .info,
      .action,
      "Quick access screenshot added",
      context: ["fileName": item.url.lastPathComponent, "itemCount": "\(items.count)"]
    )

    // Ensure the panel window exists — heals any state where items outlived
    // the panel (e.g. a previously interrupted show/hide transition).
    showPanelIfNeeded()

    if autoDismissEnabled {
      startDismissTimer(for: item.id)
    }

    if let retryURL {
      scheduleThumbnailRetry(for: item.id, url: retryURL)
    }
  }

  /// Fixed max-size panel — never resizes, prevents SwiftUI re-layout jitter
  private func calculateMaxPanelSize() -> CGSize {
    let itemCount = maxVisibleItems
    let scale = CGFloat(overlayScale)
    let cardW = QuickAccessLayout.scaledCardWidth(scale)
    let cardH = QuickAccessLayout.scaledCardHeight(scale)
    let height =
      CGFloat(itemCount) * cardH
        + CGFloat(itemCount - 1) * QuickAccessLayout.cardSpacing
        + QuickAccessLayout.containerPadding * 2
    let width = cardW + QuickAccessLayout.containerPadding * 2
    return CGSize(width: width, height: height)
  }

  private func startDismissTimer(for id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }), !items[index].isPinned else { return }
    guard QuickAccessOperationCoordinator.shouldRunCountdown(state: items[index].artifactState) else { return }
    let delay = autoDismissDelay
    let timer = QuickAccessCountdownTimer(duration: delay) { [weak self] in
      self?.removeScreenshot(id: id)
    }
    dismissTimers[id] = timer
    timer.start()

    if isItemCountdownHeld(id) {
      timer.pause()
    }
  }

  private func cancelDismissTimer(for id: UUID) {
    dismissTimers[id]?.cancel()
    dismissTimers.removeValue(forKey: id)
  }

  // MARK: - Pause / Resume Countdown

  /// Pause countdown for a single item (used by hover)
  func pauseCountdown(for id: UUID) {
    dismissTimers[id]?.pause()
  }

  /// Resume countdown for a single item (used by hover un-hover)
  func resumeCountdown(for id: UUID) {
    // Don't resume if an editor, upload, or conversion still owns the countdown.
    guard !isItemCountdownHeld(id) else { return }
    dismissTimers[id]?.resume()
  }

  /// Pause countdown while an async activity is running for an item.
  func pauseCountdownForActivity(_ id: UUID) {
    activityHoldItemIds.insert(id)
    dismissTimers[id]?.pause()
  }

  /// Resume countdown after an async activity finishes, unless another hold remains.
  func resumeCountdownForActivity(_ id: UUID) {
    activityHoldItemIds.remove(id)
    guard !isItemCountdownHeld(id) else { return }
    dismissTimers[id]?.resume()
  }

  private func isItemCountdownHeld(_ id: UUID) -> Bool {
    activityHoldItemIds.contains(id) || isItemPausedByEditing(id)
  }

  /// Check if an item should remain paused because of an active editing session.
  /// True if the item itself is being edited, OR if it's newer (above) than any edited item.
  private func isItemPausedByEditing(_ id: UUID) -> Bool {
    guard !editingItemIds.isEmpty else { return false }
    if editingItemIds.contains(id) { return true }
    guard let itemIndex = items.firstIndex(where: { $0.id == id }) else { return false }
    for editId in editingItemIds {
      if let editIndex = items.firstIndex(where: { $0.id == editId }), itemIndex < editIndex {
        return true
      }
    }
    return false
  }

  /// Pause countdown for an item being edited + all items captured after it (newer/above)
  func pauseCountdownForEditingItem(_ id: UUID) {
    editingItemIds.insert(id)
    guard let editIndex = items.firstIndex(where: { $0.id == id }) else { return }
    DiagnosticLogger.shared.log(
      .debug,
      .action,
      "Quick access countdown paused for editing",
      context: ["itemId": id.uuidString, "affectedCount": "\(editIndex + 1)"]
    )

    // Pause the edited item + items at lower indices (captured after, newer)
    for i in 0 ... editIndex {
      dismissTimers[items[i].id]?.pause()
    }
  }

  /// Resume countdown for an item done editing + all items captured after it (newer/above)
  func resumeCountdownForEditingItem(_ id: UUID) {
    editingItemIds.remove(id)
    DiagnosticLogger.shared.log(
      .debug,
      .action,
      "Quick access countdown resumed after editing",
      context: ["itemId": id.uuidString]
    )

    if let editIndex = items.firstIndex(where: { $0.id == id }) {
      // Item still exists — restart it + items at lower indices (newer) with a fresh countdown
      for i in 0 ... editIndex {
        let itemId = items[i].id
        guard !isItemCountdownHeld(itemId) else { continue }
        dismissTimers[itemId]?.restart(duration: autoDismissDelay)
      }
    } else {
      // Edited item was already removed (swiped/dismissed during editing).
      // Resume all remaining items that aren't held by another editor.
      for item in items {
        guard !isItemCountdownHeld(item.id) else { continue }
        dismissTimers[item.id]?.resume()
      }
    }
  }

  /// Retry thumbnail generation in background and update item if successful
  private func scheduleThumbnailRetry(for id: UUID, url: URL) {
    Task { @MainActor in
      // Wait 500ms then retry
      try? await Task.sleep(nanoseconds: 500_000_000)
      guard !Task.isCancelled else { return }
      guard items.contains(where: { $0.id == id }) else { return }

      let fileAccess = fileAccessManager.beginAccessingURL(url)
      defer { fileAccess.stop() }

      let result = await ThumbnailGenerator.generate(from: url)
      guard let newThumbnail = result.thumbnail else {
        logger.error("Thumbnail retry also failed for \(url.lastPathComponent)")
        DiagnosticLogger.shared.log(
          .error,
          .ui,
          "Quick access thumbnail retry failed",
          context: ["fileName": url.lastPathComponent]
        )
        return
      }

      if let index = items.firstIndex(where: { $0.id == id }) {
        items[index].thumbnail = newThumbnail
        items[index].thumbnailVersion = UUID()
        logger.info("Thumbnail retry succeeded for \(url.lastPathComponent)")
        DiagnosticLogger.shared.log(
          .debug,
          .ui,
          "Quick access thumbnail retry succeeded",
          context: ["fileName": url.lastPathComponent]
        )
      }
    }
  }

  /// Set cloud URL and key for an item after successful upload
  func setCloudURL(id: UUID, url: URL, key: String) {
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .cloud,
        "Quick access cloud URL update missed item",
        context: ["itemId": id.uuidString]
      )
      return
    }
    items[index].cloudURL = url
    items[index].cloudKey = key
    items[index].isCloudStale = false
    DiagnosticLogger.shared.log(
      .info,
      .cloud,
      "Quick access cloud URL attached",
      context: ["itemId": id.uuidString, "fileName": items[index].url.lastPathComponent]
    )
  }

  /// Mark an item's cloud state as stale (local differs from cloud)
  func markCloudStale(id: UUID) {
    guard let index = items.firstIndex(where: { $0.id == id }) else {
      DiagnosticLogger.shared.log(
        .warning,
        .cloud,
        "Quick access cloud stale mark missed item",
        context: ["itemId": id.uuidString]
      )
      return
    }
    guard items[index].cloudURL != nil else { return }
    items[index].isCloudStale = true
    DiagnosticLogger.shared.log(
      .debug,
      .cloud,
      "Quick access cloud state marked stale",
      context: ["itemId": id.uuidString, "fileName": items[index].url.lastPathComponent]
    )
  }
}
