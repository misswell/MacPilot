//
//  SnapzyQuickAccessSupport.swift
//  MacPilot integration seams for the Snapzy QuickAccess sources.
//
//  The QuickAccess files in this directory are copied from Snapzy and kept
//  deliberately close to the upstream types.  This file only supplies the
//  small application-specific seams that Snapzy normally gets from its
//  preferences, cloud, history and file-access layers.
//
//  Upstream: https://github.com/duongductrong/Snapzy
//  Copyright (c) Trong Duong Duc. BSD 3-Clause License.
//

import AppKit
import Carbon.HIToolbox
import Combine
import Darwin
import Foundation
import ImageIO
import os.log

// MARK: - ShortcutConfig (copied from Snapzy's KeyboardShortcutManager)

/// Represents a keyboard shortcut configuration
struct ShortcutConfig: Equatable, Codable {
    let keyCode: UInt32
    let modifiers: UInt32

    typealias KeyboardLayoutTranslator = @MainActor (
        UnsafePointer<UCKeyboardLayout>, Int, UInt16, inout UInt32, inout [UniChar], inout Int
    ) -> OSStatus

    /// Custom bit used to store the Fn modifier flag.
    /// Carbon does not provide a native Fn constant, so we use an otherwise-unused bit internally.
    static let functionCarbonModifier: UInt32 = 0x2000

    /// Memberwise initializer
    init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    @MainActor var displayString: String {
        var parts: [String] = []

        if modifiers & UInt32(cmdKey) != 0 { parts.append("⌘") }
        if modifiers & UInt32(shiftKey) != 0 { parts.append("⇧") }
        if modifiers & UInt32(optionKey) != 0 { parts.append("⌥") }
        if modifiers & UInt32(controlKey) != 0 { parts.append("⌃") }
        if modifiers & Self.functionCarbonModifier != 0 { parts.append("fn") }

        let keyChar = Self.keyCodeToDisplayString(keyCode)
        parts.append(keyChar)
        return parts.joined(separator: " ")
    }

    /// Individual key parts for keycap-style rendering
    @MainActor var displayParts: [String] {
        var parts: [String] = []
        if modifiers & UInt32(cmdKey) != 0 { parts.append("⌘") }
        if modifiers & UInt32(shiftKey) != 0 { parts.append("⇧") }
        if modifiers & UInt32(optionKey) != 0 { parts.append("⌥") }
        if modifiers & UInt32(controlKey) != 0 { parts.append("⌃") }
        if modifiers & Self.functionCarbonModifier != 0 { parts.append("fn") }
        parts.append(Self.keyCodeToDisplayString(keyCode))
        return parts
    }

    /// Map key code to display character
    static func keyCodeToString(_ keyCode: UInt32) -> String {
        switch Int(keyCode) {
        case kVK_ANSI_0: return "0"
        case kVK_ANSI_1: return "1"
        case kVK_ANSI_2: return "2"
        case kVK_ANSI_3: return "3"
        case kVK_ANSI_4: return "4"
        case kVK_ANSI_5: return "5"
        case kVK_ANSI_6: return "6"
        case kVK_ANSI_7: return "7"
        case kVK_ANSI_8: return "8"
        case kVK_ANSI_9: return "9"
        case kVK_ANSI_A: return "A"
        case kVK_ANSI_B: return "B"
        case kVK_ANSI_C: return "C"
        case kVK_ANSI_D: return "D"
        case kVK_ANSI_E: return "E"
        case kVK_ANSI_F: return "F"
        case kVK_ANSI_G: return "G"
        case kVK_ANSI_H: return "H"
        case kVK_ANSI_I: return "I"
        case kVK_ANSI_J: return "J"
        case kVK_ANSI_K: return "K"
        case kVK_ANSI_L: return "L"
        case kVK_ANSI_M: return "M"
        case kVK_ANSI_N: return "N"
        case kVK_ANSI_O: return "O"
        case kVK_ANSI_P: return "P"
        case kVK_ANSI_Q: return "Q"
        case kVK_ANSI_R: return "R"
        case kVK_ANSI_S: return "S"
        case kVK_ANSI_T: return "T"
        case kVK_ANSI_U: return "U"
        case kVK_ANSI_V: return "V"
        case kVK_ANSI_W: return "W"
        case kVK_ANSI_X: return "X"
        case kVK_ANSI_Y: return "Y"
        case kVK_ANSI_Z: return "Z"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        case kVK_Space: return "Space"
        case kVK_Return: return "↩"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_UpArrow: return "↑"
        case kVK_DownArrow: return "↓"
        // Punctuation & symbol keys
        case kVK_ANSI_Semicolon: return ";"
        case kVK_ANSI_Quote: return "'"
        case kVK_ANSI_Comma: return ","
        case kVK_ANSI_Period: return "."
        case kVK_ANSI_Slash: return "/"
        case kVK_ANSI_Backslash: return "\\"
        case kVK_ANSI_LeftBracket: return "["
        case kVK_ANSI_RightBracket: return "]"
        case kVK_ANSI_Minus: return "-"
        case kVK_ANSI_Equal: return "="
        case kVK_ANSI_Grave: return "`"
        // Keypad keys
        case kVK_ANSI_KeypadDecimal: return "."
        case kVK_ANSI_KeypadMultiply: return "*"
        case kVK_ANSI_KeypadPlus: return "+"
        case kVK_ANSI_KeypadDivide: return "/"
        case kVK_ANSI_KeypadMinus: return "-"
        case kVK_ANSI_KeypadEquals: return "="
        case kVK_ANSI_KeypadEnter: return "↩"
        case kVK_ANSI_Keypad0: return "0"
        case kVK_ANSI_Keypad1: return "1"
        case kVK_ANSI_Keypad2: return "2"
        case kVK_ANSI_Keypad3: return "3"
        case kVK_ANSI_Keypad4: return "4"
        case kVK_ANSI_Keypad5: return "5"
        case kVK_ANSI_Keypad6: return "6"
        case kVK_ANSI_Keypad7: return "7"
        case kVK_ANSI_Keypad8: return "8"
        case kVK_ANSI_Keypad9: return "9"
        // Navigation keys
        case kVK_ForwardDelete: return "⌦"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        case 0x3F: return "fn"
        default: return "?"
        }
    }

    /// Map key code to the key label users see on their active keyboard layout.
    @MainActor static func keyCodeToDisplayString(_ keyCode: UInt32) -> String {
        let fallback = keyCodeToString(keyCode)
        if fallback.count != 1, fallback != "?" {
            return fallback
        }
        return currentLayoutPrintableKeyDisplayString(for: keyCode) ?? fallback
    }

    @MainActor private static func currentLayoutPrintableKeyDisplayString(for keyCode: UInt32) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else { return nil }
        guard let layoutData = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let data = unsafeBitCast(layoutData, to: CFData.self) as Data
        return printableKeyDisplayString(for: keyCode, layoutData: data) { layout, _, virtualKeyCode, deadKeyState, unicodeString, length in
            unicodeString.withUnsafeMutableBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return OSStatus(paramErr) }
                return UCKeyTranslate(
                    layout,
                    virtualKeyCode,
                    UInt16(kUCKeyActionDisplay),
                    0,
                    UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit),
                    &deadKeyState,
                    buffer.count,
                    &length,
                    baseAddress
                )
            }
        }
    }

    @MainActor static func printableKeyDisplayString(
        for keyCode: UInt32,
        layoutData: Data,
        translator: KeyboardLayoutTranslator
    ) -> String? {
        guard let virtualKeyCode = UInt16(exactly: keyCode) else { return nil }
        return layoutData.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> String? in
            let headerSize = MemoryLayout<UCKeyboardLayout>.size
            guard bytes.count >= headerSize, let source = bytes.baseAddress else { return nil }

            // `UCKeyboardLayout` is only a header. Its offsets point into the
            // remainder of the variable-length `uchr` blob, so pass aligned
            // storage containing every byte for the whole UCKeyTranslate call.
            let storage = UnsafeMutableRawPointer.allocate(
                byteCount: bytes.count,
                alignment: MemoryLayout<UCKeyboardLayout>.alignment
            )
            defer { storage.deallocate() }
            storage.copyMemory(from: source, byteCount: bytes.count)
            let layout = storage.assumingMemoryBound(to: UCKeyboardLayout.self)

            var deadKeyState: UInt32 = 0
            var unicodeString = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = translator(layout, bytes.count, virtualKeyCode, &deadKeyState, &unicodeString, &length)
            guard status == noErr, length > 0, length <= unicodeString.count else { return nil }
            let string = String(utf16CodeUnits: unicodeString, count: length)
            return string.isEmpty ? nil : string
        }
    }
}

// MARK: - L10n strings used by the QuickAccess sources

extension L10n {
    enum Common {
        static let save = "保存"
        static let open = "打开"
        static let deleteAction = "删除"
        static let moveToTrash = "移到废纸篓"
        static let copy = "复制"
        static let close = "关闭"
        static let ok = "好"
        static let none = "无"
    }

    enum QuickAccess {
        static let editVideo = "编辑视频"
        static let unlockPinnedWindow = "解锁固定窗口"
        static let lockPinnedWindow = "锁定固定窗口"
        static let zoomPinnedWindow = "缩放固定窗口"
        static let zoomInPinnedWindow = "放大"
        static let zoomOutPinnedWindow = "缩小"
        static let fitPinnedWindow = "适合窗口"
    }

    enum AnnotateUI {
        static let modeAnnotate = "标注"
        static let uploadedToCloud = "已上传"
        static let reuploadToCloud = "重新上传"
        static let uploadToCloud = "上传到云端"
        static let dragToAppHelp = "拖到应用中以共享"
    }

    enum PreferencesQuickAccess {
        static let slotCenterTop = "中央上方"
        static let slotCenterBottom = "中央下方"
        static let slotTopRight = "右上角"
        static let slotTopLeft = "左上角"
        static let slotBottomLeft = "左下角"
        static let slotBottomRight = "右下角"
        static let saveOrOpenAction = "保存或打开"
        static let editAction = "编辑"
        static let pinToScreenAction = "固定到屏幕"
        static let unpinAction = "取消固定"
        static let primaryActionBadge = "主要操作"
        static let cornerActionBadge = "边角操作"
        static let animationStyleSlide = "滑动"
        static let animationStyleScale = "缩放"
        static let swipeLeftAction = "左滑操作"
        static let swipeRightAction = "右滑操作"
        static let trackpadSwipeModeNatural = "自然"
        static let trackpadSwipeModeInverted = "反向"
    }

    enum KeystrokePosition {
        static let topLeft = "左上"
        static let topRight = "右上"
        static let bottomLeft = "左下"
        static let bottomRight = "右下"
    }
}

// MARK: - PreferencesKeys additions

extension PreferencesKeys {
    static let quickAccessActionOrder = "quickAccess.actionOrder"
    static let quickAccessEnabledActions = "quickAccess.enabledActions"
    static let quickAccessActionSlotAssignments = "quickAccess.actionSlotAssignments"
    static let quickAccessSwipeLeftAction = "quickAccess.swipeLeftAction"
    static let quickAccessSwipeRightAction = "quickAccess.swipeRightAction"
    static let quickAccessTrackpadSwipeMode = "quickAccess.trackpadSwipeMode"
    static let playSounds = "MacPilot.playSounds"
}

// MARK: - ScreenUtility

/// Screen helpers used by the QuickAccess panel and pin windows.
enum ScreenUtility {
    static func activeScreen() -> NSScreen {
        let mouseLocation = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
            return screen
        }
        return NSScreen.main ?? NSScreen.screens.first ?? NSScreen()
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        screen.snapzyDisplayID
    }

    static func screen(withDisplayID displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { $0.snapzyDisplayID == displayID }
    }
}

// MARK: - SandboxFileAccessManager (non-sandboxed no-op seam)

/// MacPilot runs outside the sandbox, so security-scoped access is a no-op.
/// Kept under Snapzy's original name so the migrated sources compile unchanged.
@MainActor
final class SandboxFileAccessManager {
    static let shared = SandboxFileAccessManager()

    struct ScopedAccess: Sendable {
        let url: URL
        nonisolated func stop() {}
    }

    var defaultExportDirectory: URL {
        if let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first {
            return desktop.appendingPathComponent("MacPilot", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("MacPilot", isDirectory: true)
    }

    func resolvedExportDirectoryURL() -> URL {
        let path = UserDefaults.standard.string(forKey: PreferencesKeys.exportLocation)
            ?? defaultExportDirectory.path
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func beginAccessingURL(_ targetURL: URL) -> ScopedAccess {
        ScopedAccess(url: targetURL)
    }
}

@MainActor
protocol SandboxFileAccessing {
    func resolvedExportDirectoryURL() -> URL
    func beginAccessingURL(_ targetURL: URL) -> SandboxFileAccessManager.ScopedAccess
}

extension SandboxFileAccessManager: SandboxFileAccessing {}

// MARK: - QuickAccessSaveConfiguration

/// Where and how a Quick Access card is promoted into a permanent file.
/// `ScreenCaptureModel` supplies the user's screenshot folder/format through
/// `QuickAccessManager.saveConfigurationProvider`; the fallback mirrors the
/// capture defaults so a card never silently lands in a different folder.
struct QuickAccessSaveConfiguration: Equatable, Sendable {
    var outputDirectory: URL
    var format: ScreenCaptureImageFormat
    var quality: Double
    var requiresExistingDirectory = false

    func validateDestination() throws {
        guard requiresExistingDirectory else { return }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: outputDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { throw ScreenCaptureError.outputFolderUnavailable }
    }

    static var `default`: QuickAccessSaveConfiguration {
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        return QuickAccessSaveConfiguration(
            outputDirectory: pictures.appendingPathComponent("MacPilot Screenshots", isDirectory: true),
            format: .heic,
            quality: 0.7
        )
    }
}

/// Shared size policy for hosting the embedded annotation editor in a compact
/// card or pin window. The editor switches to its compact toolbar below 560 pt
/// and needs at least 320 pt to keep every control reachable; the host expands
/// to that width and reserves vertical room for the toolbar, clamped to the
/// visible display so a small screen never gets an off-screen panel.
@MainActor
enum QuickAccessAnnotationEditorLayout {
    static let minimumWidth = SmartAnnotationEditor.embeddedToolbarMinimumWidth
    static let minimumCanvasHeight: CGFloat = 120

    static var minimumHeight: CGFloat {
        SmartAnnotationEditor.embeddedToolbarExtent + minimumCanvasHeight
    }

    static func editorSize(for contentSize: CGSize, visibleFrame: CGRect) -> CGSize {
        let maxWidth = max(1, visibleFrame.width)
        let maxHeight = max(1, visibleFrame.height)
        let width = min(max(contentSize.width, minimumWidth), maxWidth)
        let height = min(max(contentSize.height, minimumHeight), maxHeight)
        return CGSize(width: width, height: height)
    }

    static func centeredFrame(size: CGSize, in visibleFrame: CGRect) -> CGRect {
        let origin = CGPoint(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2
        )
        return QuickAccessPinWindowSizing.constrainedFrame(
            CGRect(origin: origin, size: size),
            visibleFrame: visibleFrame
        )
    }
}

// MARK: - PreferencesKeys additions

extension PreferencesKeys {
    static let exportLocation = "MacPilot.exportLocation"
}

// MARK: - PreferencesManager (minimal ObservableObject stub)

/// Snapzy's QuickAccessCardView observes this singleton but does not read any
/// of its state on the card surface; keep the same seam so the view compiles.
@MainActor
final class PreferencesManager: ObservableObject {
    static let shared = PreferencesManager()
    private init() {}
}

// MARK: - CaptureType

enum CaptureType: String, Equatable {
    case screenshot
    case recording
}

enum CaptureHistoryType: String, Codable, Equatable, CaseIterable {
    case screenshot
    case video
    case gif
}

// MARK: - CaptureHistoryStore

struct CaptureHistoryRecord {
    var fileURL: URL
    var fileName: String
    var captureType: CaptureHistoryType
    var capturedAt: Date
    var duration: TimeInterval?
}

/// Bridges the Quick Access sources onto MacPilot's one persisted capture
/// history (`SmartCaptureHistoryStore`). There is deliberately no second
/// database: reads, removals and path moves all go through the same file the
/// capture model displays, and the model reloads on the change notification.
@MainActor
final class CaptureHistoryStore {
    static let shared = CaptureHistoryStore()
    private let defaults: UserDefaults
    var isDatabaseAvailable = true

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func hasRecord(forFilePath path: String) -> Bool {
        SmartCaptureHistoryStore.contains(path: path, defaults: defaults)
    }

    func removeByFilePath(_ path: String) {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        let items = SmartCaptureHistoryStore.entries(defaults: defaults)
        let remaining = items.filter {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL != target
        }
        guard remaining.count != items.count else { return }
        SmartCaptureHistoryStore.save(remaining, defaults: defaults)
        NotificationCenter.default.post(name: SmartCaptureHistoryStore.externalChangeNotification, object: nil)
    }

    func recordSavedCapture(
        url: URL,
        width: Int,
        height: Int,
        byteCount: Int64,
        previousPath: String?,
        isVideo: Bool
    ) {
        SmartCaptureHistoryStore.record(
            url: url,
            width: width,
            height: height,
            byteCount: byteCount,
            kind: isVideo ? .video : .screenshot,
            previousPath: previousPath,
            defaults: defaults
        )
    }

    /// Keep the existing record (id, date, kind) while syncing the metrics of
    /// an in-place annotated write back to the history list.
    func updateMetrics(url: URL, width: Int, height: Int, byteCount: Int64) {
        let targetURL = url.resolvingSymlinksInPath().standardizedFileURL
        var items = SmartCaptureHistoryStore.entries(defaults: defaults)
        guard let index = items.firstIndex(where: {
            URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().standardizedFileURL == targetURL
        }) else {
            return
        }
        let existing = items[index]
        items[index] = SmartCaptureHistoryItem(
            id: existing.id,
            url: existing.url,
            date: existing.date,
            width: width,
            height: height,
            byteCount: byteCount,
            kind: existing.kind,
            duration: existing.duration,
            fileIdentity: CaptureHistoryFileIdentity(existing.url) ?? CaptureHistoryFileIdentity(url)
        )
        SmartCaptureHistoryStore.save(items, defaults: defaults)
        NotificationCenter.default.post(name: SmartCaptureHistoryStore.externalChangeNotification, object: nil)
    }

}

extension UserDefaults {
    var snapzyHistoryEnabled: Bool {
        object(forKey: "MacPilot.historyEnabled") as? Bool ?? false
    }
}

// MARK: - AnnotateManager (bridge to the app's annotation editor)

/// The QuickAccess card's annotation action is handled by the app's editor,
/// which replaces the existing floating panel content in place.
@MainActor
final class AnnotateManager {
    static let shared = AnnotateManager()

    /// Registered by the app at startup so the card's "标注" action can open
    /// the annotation editor with the captured item.
    var onOpenAnnotation: ((QuickAccessItem) -> Void)?

    func openAnnotation(for item: QuickAccessItem) {
        onOpenAnnotation?(item)
    }
}

// MARK: - VideoEditorManager (no-op seam; video editing is not part of the migrated slice)

@MainActor
final class VideoEditorManager {
    static let shared = VideoEditorManager()

    func openEditor(for item: QuickAccessItem) {
        NSWorkspace.shared.open(item.url)
    }
}

// MARK: - PostCaptureActionHandler (delegates to the screenshot feature's provider)

@MainActor
final class PostCaptureActionHandler {
    static let shared = PostCaptureActionHandler()

    /// Registered by the screenshot feature so this helper never guesses the
    /// user's preference. Unset means "do not copy".
    var copyActionProvider: (@MainActor (CaptureType, URL) -> Void)?

    func copyEditedCaptureToClipboardIfEnabled(for type: CaptureType, url: URL) {
        copyActionProvider?(type, url)
    }
}

// MARK: - SoundManager

enum SoundManager {
    static func play(_ name: String) {
        if name == "Pop" {
            QuickAccessSound.copy.play()
        } else {
            QuickAccessSound.complete.play()
        }
    }
}

// MARK: - PerfSignpost (no-op seam)

enum PerfSignpost {
    static func event(_ name: String) {}
    static func measure<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        try body()
    }
}

// MARK: - RecordingMetadataStore (no-op seam)

enum RecordingMetadataStore {
    static func delete(for url: URL) throws {}
    static func load(for url: URL) -> Data? { nil }
    static func save(_ data: Data, for url: URL) throws {}
}

// MARK: - ClipboardHelper

/// Clipboard helpers matching Snapzy's file-based paste semantics: the temp
/// file is registered on the pasteboard so the receiving app can read it at
/// paste time, and it must stay on disk until then.
enum ClipboardHelper {
    static func copyImage(from url: URL) {
        guard let image = NSImage(contentsOf: url) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }

    @discardableResult
    static func copyMediaFile(from url: URL) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.writeObjects([url as NSURL])
    }

    @MainActor
    static func isReferencedByGeneralPasteboard(_ url: URL) -> Bool {
        // The lease manager is the authority: it tracks both file-URL writes
        // and image copies whose provider can still read the file.
        ClipboardArtifactLeaseManager.shared.synchronizeWithGeneralPasteboard()
        if !ClipboardArtifactLeaseManager.shared.canReclaim(url: url) {
            return true
        }

        let pasteboard = NSPasteboard.general
        for item in pasteboard.pasteboardItems ?? [] {
            if let string = item.string(forType: .fileURL), string == url.absoluteString {
                return true
            }
            if let fileURL = item.propertyList(forType: .fileURL) as? String,
               fileURL == url.absoluteString {
                return true
            }
        }
        return false
    }
}

// MARK: - TempCaptureManager (Snapzy temp-capture lifecycle, MacPilot paths)

/// Manages temporary capture files, mirroring Snapzy's flow: fresh captures
/// land in the temp directory, the QuickAccess card offers save/delete, and
/// dismissed temp files are reclaimed unless history or the pasteboard needs
/// them.  MacPilot keeps its own Application Support root and export folder.
@MainActor
final class TempCaptureManager {
    static let shared = TempCaptureManager()

    private let defaults = UserDefaults.standard
    private let fileAccess = SandboxFileAccessManager.shared

    /// Files created in this run are never swept by the launch/feature-enable
    /// housekeeping pass; only leftovers from earlier sessions are candidates.
    let sessionStartedAt: Date
    private var pendingReclaimURLs: Set<URL> = []

    /// Temp directory for unsaved captures (Application Support/MacPilot/Captures/).
    /// Uses Application Support instead of /tmp/ so macOS won't purge files
    /// during drag-and-drop — same pattern as CleanShot X and Snapzy.
    let tempCaptureDirectory: URL

    init(tempCaptureDirectory: URL? = nil, sessionStartedAt: Date = Date()) {
        if let tempCaptureDirectory {
            self.tempCaptureDirectory = tempCaptureDirectory
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.tempCaptureDirectory = base
                .appendingPathComponent("MacPilot", isDirectory: true)
                .appendingPathComponent("Captures", isDirectory: true)
        }
        self.sessionStartedAt = sessionStartedAt
        try? FileManager.default.createDirectory(at: self.tempCaptureDirectory, withIntermediateDirectories: true)
    }

    /// Write a captured image to the temp directory as a PNG file.
    @discardableResult
    func saveScreenshot(_ image: CGImage) -> URL? {
        let url = makeScreenshotURL()
        return Self.writeScreenshot(SendableScreenCaptureImage(value: image), to: url) ? url : nil
    }

    /// Reserve a temp URL without encoding the image. This lets Quick Access
    /// publish its in-memory preview while the PNG is written in the background.
    func makeScreenshotURL() -> URL {
        CaptureOutputNaming.makeUniqueFileURL(
            in: tempCaptureDirectory,
            baseName: "MacPilotCapture",
            fileExtension: "png"
        )
    }

    /// Encode and write a temp capture off the main actor.
    ///
    /// The URL is reserved before the bytes exist, so the store writes to that
    /// exact path — but still through its staging → decode validation → atomic
    /// commit sequence, keeping the one owner of screenshot bytes.
    @discardableResult
    nonisolated static func writeScreenshot(_ image: SendableScreenCaptureImage, to url: URL) -> Bool {
        autoreleasepool {
            let format = ScreenCaptureImageFormat(fileExtension: url.pathExtension) ?? .png
            guard let artifact = try? CaptureArtifactStore.shared.write(
                to: url,
                image: image,
                format: format,
                quality: 1,
                isTemporary: true
            ) else { return false }
            return artifact.state == .ready
        }
    }

    /// Check if a URL is in the temp capture directory
    func isTempFile(_ url: URL) -> Bool {
        let tempPath = tempCaptureDirectory.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        return filePath == tempPath || filePath.hasPrefix(tempPath + "/")
    }

    /// Move a temp file to the permanent export location.
    /// Returns the new URL on success, nil on failure.
    func saveToExportLocation(tempURL: URL) -> URL? {
        guard isTempFile(tempURL) else { return nil }
        let exportDir = fileAccess.resolvedExportDirectoryURL()
        do {
            try FileManager.default.createDirectory(
                at: exportDir,
                withIntermediateDirectories: true
            )
            let destinationURL = exportDir.appendingPathComponent(tempURL.lastPathComponent)
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
            return destinationURL
        } catch {
            return nil
        }
    }

    /// Delete a temp file
    func deleteTempFile(at url: URL) {
        guard isTempFile(url), Self.isRegularFileNotSymlink(url) else { return }
        try? FileManager.default.removeItem(at: url)
        pendingReclaimURLs.remove(url.standardizedFileURL)
    }

    /// Throwing variant for explicit delete, so a failure reaches the card.
    func deleteTempFileIfPresent(at url: URL) throws {
        guard isTempFile(url) else { return }
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return }
        guard (info.st_mode & S_IFMT) == S_IFREG else {
            throw TempCaptureDeleteError.notRegularFile
        }
        try FileManager.default.removeItem(at: url)
        pendingReclaimURLs.remove(url.standardizedFileURL)
    }

    /// Never remove a directory, symlink or replaced special file that happens
    /// to live at a temp capture path.
    nonisolated static func isRegularFileNotSymlink(_ url: URL) -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return false }
        return (info.st_mode & S_IFMT) == S_IFREG
    }

    /// Whether anything still depends on this temp file: the pasteboard lease,
    /// a named consumer (open card, editor, pin window, drag), or a live card.
    func isOccupied(_ url: URL) -> Bool {
        let key = url.standardizedFileURL
        if !ClipboardArtifactLeaseManager.shared.canReclaim(url: key) { return true }
        if QuickAccessManager.shared.isHoldingFile(key) { return true }
        if QuickAccessPinWindowManager.shared.isHoldingFile(key) { return true }
        return false
    }

    /// Reclaim a dismissed/retired temp file now when nobody references it,
    /// otherwise remember it and retry once its lease is released.
    func scheduleReclaimIfUnused(_ url: URL) {
        let key = url.standardizedFileURL
        guard isTempFile(key) else { return }
        if isOccupied(key) {
            pendingReclaimURLs.insert(key)
            return
        }
        pendingReclaimURLs.remove(key)
        guard Self.isRegularFileNotSymlink(key) else { return }
        try? FileManager.default.removeItem(at: key)
    }

    /// Called after pasteboard/consumer releases to finish deferred reclamation.
    func reclaimPendingIfReleased() {
        for url in Array(pendingReclaimURLs) {
            guard !isOccupied(url) else { continue }
            guard Self.isRegularFileNotSymlink(url) else {
                pendingReclaimURLs.remove(url)
                continue
            }
            try? FileManager.default.removeItem(at: url)
            pendingReclaimURLs.remove(url)
        }
    }

    /// Cleanup only genuinely orphaned temp files (call on app launch / after
    /// housekeeping). Files created in this session and anything still leased
    /// by the pasteboard, an open card, an editor, a pin window or a drag stay.
    func cleanupOrphanedFiles() {
        ClipboardArtifactLeaseManager.shared.synchronizeWithGeneralPasteboard()
        reclaimPendingIfReleased()
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: tempCaptureDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .creationDateKey]),
                  values.isRegularFile == true else { continue }
            if let createdAt = values.creationDate, createdAt >= sessionStartedAt { continue }
            guard !isOccupied(fileURL) else { continue }
            guard Self.isRegularFileNotSymlink(fileURL) else { continue }
            try? fm.removeItem(at: fileURL)
        }
    }
}

enum TempCaptureDeleteError: Error {
    case notRegularFile
}

// MARK: - CaptureOutputNaming (Snapzy naming helper, kept small)

enum CaptureOutputNaming {
    static func makeUniqueFileURL(in directory: URL, baseName: String, fileExtension: String) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss_SSS"
        let stamp = formatter.string(from: Date())
        var url = directory.appendingPathComponent("\(baseName)_\(stamp).\(fileExtension)")
        var counter = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(baseName)_\(stamp)_\(counter).\(fileExtension)")
            counter += 1
        }
        return url
    }
}

// MARK: - Size (Snapzy design-system radii used by the pin window)

enum Size {
    static let radiusMd: CGFloat = 8
    static let radiusLg: CGFloat = 12
}

// MARK: - AnnotateExporter (PNG/JPEG encoding used by the pinned drag handle)

/// Confirmed text delivery for pins (copy action and delayed OCR). A stale
/// pasteboard generation or refused write never claims success; callers show
/// the selectable fallback so the user can retry or copy by hand.
@MainActor
enum QuickAccessPinTextCopy {
    @discardableResult
    static func deliver(
        _ text: String,
        expectedChangeCount: Int? = nil,
        to pasteboard: NSPasteboard = .general,
        onCopied: (String) -> Void = { _ in },
        onFallback: (String) -> Void
    ) -> Bool {
        guard !text.isEmpty else { return false }
        let copied = SmartCaptureClipboard.copyText(
            text,
            expectedChangeCount: expectedChangeCount,
            to: pasteboard
        )
        if copied {
            onCopied(text)
        } else {
            onFallback(text)
        }
        return copied
    }
}

/// Writes the pin's current pixels for drag-out. A pin that was annotated or
/// created in memory has no trustworthy file at `fileURL`: encoding must
/// succeed, otherwise the drag is aborted instead of handing out the old file.
@MainActor
enum QuickAccessPinDragExporter {
    static func prepareDragFile(
        image: NSImage,
        fileURL: URL,
        requiresExport: Bool,
        directory: URL? = nil
    ) -> URL? {
        let fileManager = FileManager.default
        if !requiresExport, fileManager.fileExists(atPath: fileURL.path) {
            return fileURL
        }
        let targetDirectory = directory
            ?? TempCaptureManager.shared.tempCaptureDirectory
                .appendingPathComponent("PinDrags", isDirectory: true)
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            DiagnosticLogger.shared.log(
                .error,
                .fileAccess,
                "Pinned screenshot drag export could not decode the current image",
                context: ["fileName": fileURL.lastPathComponent]
            )
            return nil
        }
        let ext = fileURL.pathExtension.lowercased()
        let format: ScreenCaptureImageFormat
        switch ext {
        case "jpg", "jpeg": format = .jpeg
        case "heic": format = .heic
        default: format = .png
        }
        let baseName = fileURL.deletingPathExtension().lastPathComponent + "-pinned"
        do {
            let artifact = try CaptureArtifactStore.shared.write(
                CaptureArtifactStore.WriteRequest(
                    captureID: UUID(),
                    image: SendableScreenCaptureImage(value: cgImage),
                    directory: targetDirectory,
                    baseName: baseName,
                    format: format,
                    quality: 1,
                    isTemporary: true
                )
            )
            return artifact.url
        } catch {
            DiagnosticLogger.shared.logError(
                .fileAccess,
                error,
                "Pinned screenshot drag file preparation failed",
                context: ["fileName": fileURL.lastPathComponent]
            )
            return nil
        }
    }
}

enum AnnotateExporter {
    nonisolated static func imageData(from image: NSImage, for fileExtension: String) -> Data? {
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            return nil
        }

        let ext = fileExtension.lowercased()
        let utType: CFString
        switch ext {
        case "jpg", "jpeg":
            utType = "public.jpeg" as CFString
        default:
            utType = "public.png" as CFString
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, utType, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }
}

/// AppKit delivers local event-monitor callbacks on the main thread, but
/// `NSEvent` is non-Sendable. This box carries the event across the
/// `MainActor.assumeIsolated` boundary used by the QuickAccess monitor views.
final class UncheckedEventBox: @unchecked Sendable {
    let event: NSEvent
    init(_ event: NSEvent) { self.event = event }
}

// MARK: - NSWindow + CornerRadius (Snapzy's window styling extension)

extension NSWindow {
    /// Default corner radius for app windows.
    ///
    /// `nonisolated` because a stored style setting (`ScreenCapturePinCornerStyle`)
    /// is pure value data that has to answer its own geometry without a main-actor
    /// hop — a release build with whole-module concurrency checking otherwise
    /// rejects the reference out of `Sendable` types.
    nonisolated static let defaultCornerRadius: CGFloat = 24

    /// Apply custom corner radius to the window
    /// - Parameter radius: The corner radius to apply (default: 24)
    func applyCornerRadius(_ radius: CGFloat = NSWindow.defaultCornerRadius) {
        // Apply corner radius to the window itself using setValue
        // This modifies the actual window frame corner radius
        setValue(radius, forKey: "cornerRadius")

        // Access the window's content view and apply corner radius
        if let contentView = contentView {
            contentView.wantsLayer = true
            contentView.layer?.cornerRadius = radius
            contentView.layer?.masksToBounds = true
        }

        // Apply to the window's frame view (NSThemeFrame) for border consistency
        if let frameView = contentView?.superview {
            frameView.wantsLayer = true
            frameView.layer?.cornerRadius = radius
            frameView.layer?.masksToBounds = true

            // Find and update any visual effect views within the frame
            for subview in frameView.subviews {
                if let visualEffectView = subview as? NSVisualEffectView {
                    visualEffectView.wantsLayer = true
                    visualEffectView.layer?.cornerRadius = radius
                    visualEffectView.layer?.masksToBounds = true
                }
            }
        }
    }
}
