//
//  SnapzyCaptureSupport.swift
//  MacPilot integration seams for the Snapzy capture sources.
//
//  The capture algorithms in this directory are copied from Snapzy and kept
//  deliberately close to the upstream types.  This file only supplies the
//  small application-specific seams that Snapzy normally gets from its
//  localization and capture coordinator layers.
//

import AppKit
import CoreGraphics
import Foundation
import os
@preconcurrency import ScreenCaptureKit

/// ScreenCaptureKit's shareable-content objects are Objective-C reference
/// types without a Sendable annotation.  Snapzy keeps the prefetch task as a
/// value passed between main-actor capture stages; this unchecked box is the
/// same seam, scoped to the task's lifetime and never mutated after creation.
struct ShareableContentBox: @unchecked Sendable {
    let value: SCShareableContent
}

struct ShareableContentPrefetchTask: @unchecked Sendable {
    let task: Task<ShareableContentBox, Error>

    var value: Task<ShareableContentBox, Error> { task }

    init(_ task: Task<ShareableContentBox, Error>) {
        self.task = task
    }
}

typealias SnapzyCaptureError = ScreenCaptureError

enum SelectionMode: Sendable {
    case screenshot
    case recording
    case scrollingCapture
}

enum DiagnosticLogLevel { case debug, info, warning, error }
enum DiagnosticLogCategory {
    case capture, ui, action, cloud, history, preferences, fileAccess, clipboard, recording, lifecycle
}

private extension DiagnosticLogCategory {
    var label: String {
        switch self {
        case .capture: "capture"
        case .ui: "ui"
        case .action: "action"
        case .cloud: "cloud"
        case .history: "history"
        case .preferences: "preferences"
        case .fileAccess: "fileAccess"
        case .clipboard: "clipboard"
        case .recording: "recording"
        case .lifecycle: "lifecycle"
        }
    }
}

/// Snapzy's capture sources log through a richer diagnostics service.  MacPilot
/// keeps that seam intentionally cheap; the app's existing os.Logger handles
/// user-visible failures while these high-frequency overlay diagnostics stay
/// allocation-free.
struct DiagnosticLogger {
    static let shared = DiagnosticLogger()
    private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "SnapzyCapture")

    #if DEBUG
    nonisolated(unsafe) static var testSink: ((String) -> Void)?
    #endif

    func log(
        _ level: DiagnosticLogLevel,
        _ category: DiagnosticLogCategory,
        _ message: String,
        context: [String: String] = [:]
    ) {
        let suffix = context.isEmpty
            ? ""
            : " " + context.keys.sorted().map { "\($0)=\(context[$0] ?? "")" }.joined(separator: " ")
        let line = "[\(category.label)] \(message)\(suffix)"
        #if DEBUG
        if let testSink = Self.testSink {
            testSink(line)
            return
        }
        #endif
        switch level {
        case .debug:
            Self.logger.debug("\(line, privacy: .public)")
        case .info:
            Self.logger.info("\(line, privacy: .public)")
        case .warning:
            Self.logger.notice("\(line, privacy: .public)")
        case .error:
            Self.logger.error("\(line, privacy: .public)")
        }
    }

    func logError(
        _ category: DiagnosticLogCategory,
        _ error: Error,
        _ message: String,
        context: [String: String] = [:]
    ) {
        let suffix = context.isEmpty
            ? ""
            : " " + context.keys.sorted().map { "\($0)=\(context[$0] ?? "")" }.joined(separator: " ")
        let line = "[\(category.label)] \(message): \(error.localizedDescription)\(suffix)"
        #if DEBUG
        if let testSink = Self.testSink {
            testSink(line)
            return
        }
        #endif
        Self.logger.error("\(line, privacy: .public)")
    }
}

nonisolated enum ShareableContentLoadError: Error, Equatable, Sendable {
    case permissionRequired
    case unavailable
}

/// Shared, bounded ScreenCaptureKit shareable-content lookup. A prefetched
/// task gets one fresh retry; a missing prefetch gets one initial query plus
/// one retry. Permission failures and cancellation stop immediately so a
/// cancelled selection never keeps enumerating windows in the background.
nonisolated enum ShareableContentRetryPolicy {
    static let maximumAttempts = 2

    static func load<T: Sendable>(
        prefetched: (@Sendable () async throws -> T)?,
        freshQuery: @escaping @Sendable () async throws -> T,
        preflightPermission: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        waitBeforeRetry: @escaping @Sendable () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(60))
        }
    ) async throws -> T {
        if Task.isCancelled { throw CancellationError() }
        var attempts = 0
        if let prefetched {
            attempts += 1
            do {
                let value = try await prefetched()
                if Task.isCancelled { throw CancellationError() }
                return value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Fall through to the single fresh retry.
            }
        }

        while attempts < maximumAttempts {
            if Task.isCancelled { throw CancellationError() }
            if !preflightPermission() { throw ShareableContentLoadError.permissionRequired }
            if attempts > 0 {
                do {
                    try await waitBeforeRetry()
                } catch is CancellationError {
                    throw CancellationError()
                }
            }
            if Task.isCancelled { throw CancellationError() }
            attempts += 1
            do {
                let value = try await freshQuery()
                if Task.isCancelled { throw CancellationError() }
                return value
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Retry once, then surface the bounded failure below.
            }
        }
        if !preflightPermission() { throw ShareableContentLoadError.permissionRequired }
        throw ShareableContentLoadError.unavailable
    }
}

nonisolated enum ShareableContentLoader {
    static func load(prefetchedContentTask: ShareableContentPrefetchTask?) async throws -> ShareableContentBox {
        let prefetched: (@Sendable () async throws -> ShareableContentBox)?
        if let prefetchedContentTask {
            let task: Task<ShareableContentBox, Error> = prefetchedContentTask.task
            prefetched = { @Sendable in
                try await task.value
            }
        } else {
            prefetched = nil
        }
        return try await ShareableContentRetryPolicy.load(
            prefetched: prefetched,
            freshQuery: { ShareableContentBox(value: try await SCShareableContent.current) }
        )
    }
}

nonisolated enum SnapzyDisplaySnapshotError: LocalizedError, Equatable, Sendable {
    case displayDisconnected([CGDirectDisplayID], language: AppLanguage)
    case displaysTemporarilyUnavailable([CGDirectDisplayID], language: AppLanguage)

    var errorDescription: String? {
        switch self {
        case .displayDisconnected(let ids, let language):
            let template = L10n.localized(
                "scSnapshotDisplayDisconnected",
                language: language,
                chinese: "显示器已断开（%@），无法刷新截图。请重新选择区域。",
                english: "A display was disconnected (%@), so the screenshot couldn't be refreshed. Select the area again."
            )
            let joined = ids.map(String.init).joined(separator: ", ")
            return template.replacingOccurrences(of: "%@", with: joined)
        case .displaysTemporarilyUnavailable(let ids, let language):
            let template = L10n.localized(
                "scSnapshotDisplayUnavailable",
                language: language,
                chinese: "显示器暂时没有返回画面（%@）。请稍后重试。",
                english: "A display didn't return a frame (%@). Try again in a moment."
            )
            let joined = ids.map(String.init).joined(separator: ", ")
            return template.replacingOccurrences(of: "%@", with: joined)
        }
    }
}

nonisolated enum SnapzyDisplaySnapshotCoverage {
    static func validate(
        requested: Set<CGDirectDisplayID>,
        captured: Set<CGDirectDisplayID>,
        availableDisplayIDs: Set<CGDirectDisplayID>,
        language: AppLanguage = .system
    ) throws {
        let disconnected = requested.subtracting(availableDisplayIDs).sorted()
        guard disconnected.isEmpty else {
            throw SnapzyDisplaySnapshotError.displayDisconnected(disconnected, language: language)
        }
        let missing = requested.subtracting(captured).sorted()
        guard missing.isEmpty else {
            throw SnapzyDisplaySnapshotError.displaysTemporarilyUnavailable(missing, language: language)
        }
    }
}

nonisolated enum SnapzyWindowCaptureError: LocalizedError, Equatable, Sendable {
    case unavailable(language: AppLanguage)
    case changed(language: AppLanguage)
    case permissionRequired(language: AppLanguage)

    var errorDescription: String? {
        switch self {
        case .unavailable(let language):
            return L10n.localized(
                "scWindowCaptureUnavailable",
                language: language,
                chinese: "目标窗口已关闭或无法单独截取，请重新选择。",
                english: "The selected window is closed or can't be captured on its own. Select it again."
            )
        case .changed(let language):
            return L10n.localized(
                "scWindowCaptureChanged",
                language: language,
                chinese: "目标窗口在截图期间发生了变化，请重试。",
                english: "The selected window changed while capturing. Try again."
            )
        case .permissionRequired(let language):
            return L10n.localized(
                "scCapturePermissionRequired",
                language: language,
                chinese: "需要屏幕录制权限才能截图。",
                english: "Screen Recording permission is required to take a screenshot."
            )
        }
    }
}

enum PreferencesKeys {
    static let screenshotShowSelectionAreaOverlay = "MacPilot.screenshotShowSelectionAreaOverlay"
    static let screenshotReverseMagnifierZoomDirection = "MacPilot.screenshotReverseMagnifierZoomDirection"
    static let screenshotShowMagnifierByDefault = "MacPilot.screenshotShowMagnifierByDefault"
    static let screenshotShowMagnifierColorPanel = "MacPilot.screenshotShowMagnifierColorPanel"
    static let screenshotLastAreaRect = "MacPilot.screenshotLastAreaRect"
}

struct CaptureOverlayShortcut: Equatable {
    let displayString: String
    let isIndependent: Bool
}

enum CaptureOverlayShortcutSettings {
    static let applicationCaptureShortcut: CaptureOverlayShortcut? = nil
    static let recordingApplicationCaptureShortcut: CaptureOverlayShortcut? = nil
}

/// Visibility policy for the frozen display used by interactive screenshots.
///
/// `AreaSelectionWindow` marks the temporary selection panels as non-shareable,
/// so the display capture can include the user's other MacPilot windows without
/// capturing the selection overlay itself. Application-window hit testing filters
/// the same way: `SnapzyAreaSelectionController` removes only the panels it created
/// for the current session, which keeps MacPilot's own windows selectable.
enum SnapzyCaptureApplicationVisibilityPolicy {
    static let excludesOwnApplicationFromDisplaySnapshot = false
}

@MainActor
enum ScreenshotLastAreaStore {
    static func save(_ rect: CGRect) {
        UserDefaults.standard.set(
            ["x": rect.origin.x, "y": rect.origin.y, "width": rect.width, "height": rect.height],
            forKey: PreferencesKeys.screenshotLastAreaRect
        )
    }

    static func load() -> CGRect? {
        guard let values = UserDefaults.standard.dictionary(forKey: PreferencesKeys.screenshotLastAreaRect),
              let x = values["x"] as? CGFloat,
              let y = values["y"] as? CGFloat,
              let width = values["width"] as? CGFloat,
              let height = values["height"] as? CGFloat
        else { return nil }
        let rect = CGRect(x: x, y: y, width: width, height: height)
        return NSScreen.screens.contains { $0.frame.intersects(rect) } ? rect : nil
    }
}

enum L10n {
    static func localized(
        _ key: String,
        language: AppLanguage,
        chinese: String,
        english: String
    ) -> String {
        let value = AppText.value(key, language: language)
        if value != key { return value }
        let useChinese: Bool
        switch language {
        case .simplifiedChinese:
            useChinese = true
        case .english:
            useChinese = false
        case .system:
            useChinese = Locale.autoupdatingCurrent.language.languageCode?.identifier == "zh"
        }
        return useChinese ? chinese : english
    }

    enum ScreenCapture {
        static func magnifierCopyColorHintPrefixText(language: AppLanguage) -> String {
            L10n.localized(
                "scMagnifierCopyColorPrefix",
                language: language,
                chinese: "按",
                english: "Press"
            )
        }

        static func magnifierCopyColorHintSuffixText(language: AppLanguage) -> String {
            L10n.localized(
                "scMagnifierCopyColorSuffix",
                language: language,
                chinese: "复制色值",
                english: "to Copy"
            )
        }

        static func magnifierColorCopiedFeedbackText(language: AppLanguage) -> String {
            L10n.localized(
                "scMagnifierColorCopied",
                language: language,
                chinese: "已复制",
                english: "Copied"
            )
        }

        static func applicationModeHint(_ shortcut: String, language: AppLanguage = .system) -> String {
            let template = L10n.localized(
                "scApplicationModeHint",
                language: language,
                chinese: "应用窗口 · %@",
                english: "Application window · %@"
            )
            return String(format: template, locale: language.locale, arguments: [shortcut])
        }

        static func manualModeHint(_ shortcut: String, language: AppLanguage = .system) -> String {
            let template = L10n.localized(
                "scManualModeHint",
                language: language,
                chinese: "手动框选 · %@",
                english: "Area selection · %@"
            )
            return String(format: template, locale: language.locale, arguments: [shortcut])
        }

        static func windowSelectionLoadingHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scWindowSelectionLoadingHint",
                language: language,
                chinese: "正在识别窗口…",
                english: "Identifying windows…"
            )
        }

        static func windowSelectionUnavailableHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scWindowSelectionUnavailableHint",
                language: language,
                chinese: "窗口列表不可用 · 拖动选择区域",
                english: "Window list unavailable · drag to select an area"
            )
        }

        static func windowSelectionPermissionHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scWindowSelectionPermissionHint",
                language: language,
                chinese: "需要屏幕录制权限 · 拖动选择区域",
                english: "Screen Recording permission is required · drag to select an area"
            )
        }

        static func windowSelectionEmptyHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scWindowSelectionEmptyHint",
                language: language,
                chinese: "此处没有窗口 · 拖动选择区域",
                english: "No window here · drag to select an area"
            )
        }

        static func selectionHelpHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scHelpSelection",
                language: language,
                chinese: "框选：拖动选择区域 · 点击窗口 · 方向键微调（⌥ 按像素）· 回车确认 · Esc 取消",
                english: "Selection: drag an area or click a window · arrows nudge (⌥ = pixel) · Enter confirms · Esc cancels"
            )
        }

        static func applicationHelpHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scHelpApplication",
                language: language,
                chinese: "应用窗口：点击选择窗口 · 空白处拖动框选 · 回车确认 · Esc 取消",
                english: "Windows: click a window or drag on empty space · Enter confirms · Esc cancels"
            )
        }

        static func scrollingHelpHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scHelpScrolling",
                language: language,
                chinese: "长图：拖选滚动区域 · 回车开始拼接 · Esc 取消",
                english: "Scrolling: drag the scroll area · Enter starts stitching · Esc cancels"
            )
        }

        static func annotationHelpHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scHelpAnnotation",
                language: language,
                chinese: "标注：拖动绘制 · 字母键切换工具 · ⌘Z 撤销 · 回车确认 · Esc 取消",
                english: "Annotate: drag to draw · letter keys switch tools · ⌘Z undo · Enter confirms · Esc cancels"
            )
        }

        static func resultHelpHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scHelpResult",
                language: language,
                chinese: "选区：拖动边框调整 · 方向键移动 · ⌥+方向键按像素微调 · 回车复制 · Esc 取消",
                english: "Selection: drag edges · arrows move · ⌥+arrows nudge by pixel · Enter copies · Esc cancels"
            )
        }

        static func recordingHelpHintText(language: AppLanguage = .system) -> String {
            L10n.localized(
                "scHelpRecording",
                language: language,
                chinese: "录屏：拖动选择录制区域 · 回车确认 · Esc 取消",
                english: "Recording: drag the recording area · Enter confirms · Esc cancels"
            )
        }
    }
}

extension SelectionNudgeModifiers {
    init(eventFlags: NSEvent.ModifierFlags) {
        var value: SelectionNudgeModifiers = []
        if eventFlags.contains(.shift) { value.insert(.shrink) }
        if eventFlags.contains(.control) { value.insert(.expand) }
        if eventFlags.contains(.option) { value.insert(.pixelFine) }
        self = value
    }
}

// Kept under Snapzy's original property name so the migrated window/query
// sources can be used without a second coordinate-conversion layer.
extension NSScreen {
    var displayID: CGDirectDisplayID? {
        guard let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(number.uint32Value)
    }
}
