import AVFoundation
import AVKit
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Combine
import CoreGraphics
import CoreImage
import Darwin
import ImageIO
import OSLog
@preconcurrency import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

struct SmartCaptureElement: Equatable, Sendable {
    let role: String
    let frame: CGRect
}

enum SmartCaptureTargetResolver {
    private static let acceptedRoles: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea",
        "AXPopUpButton", "AXMenuItem", "AXImage", "AXCell", "AXStaticText", "AXGroup",
        "AXScrollArea", "AXSheet", "AXWebArea", "AXMenu", "AXMenuBar", "AXSplitGroup",
        "AXTable", "AXOutline", "AXRow", "AXColumn", "AXToolbar", "AXHeading", "AXParagraph",
        "AXList", "AXForm", "AXGrid", "AXDocument", "AXLandmark", "AXRegion", "AXBlockQuote",
        "AXComboBox", "AXSlider", "AXDisclosureTriangle", "AXTabGroup"
    ]

    static func resolve(elementChain: [SmartCaptureElement], windowFrame: CGRect?) -> CGRect? {
        for element in elementChain where acceptedRoles.contains(element.role) {
            guard element.frame.width >= 12, element.frame.height >= 12 else { continue }
            if let windowFrame, windowFrame.width > 0, windowFrame.height > 0 {
                let ratio = element.frame.width * element.frame.height
                    / (windowFrame.width * windowFrame.height)
                guard ratio <= 0.95 else { continue }
            }
            return element.frame.integral
        }
        return windowFrame?.integral
    }
}

struct SmartCaptureShortcutBinding: Codable, Equatable, Hashable, Sendable {
    var keyCode: UInt16
    var modifiers: InputSourceShortcutModifiers

    static let `default` = Self(keyCode: UInt16(kVK_F1), modifiers: [])
    static let displayRecovery = Self(keyCode: UInt16(kVK_ANSI_9), modifiers: [.control, .option, .command])

    init(keyCode: UInt16 = UInt16(kVK_F1), modifiers: InputSourceShortcutModifiers = []) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    var displayName: String {
        modifiers.symbolDescription + MacPilotKeyCode.displayName(for: keyCode)
    }

    var validationError: SmartCaptureShortcutError? {
        // The independent display recovery agent owns this fixed escape hatch.
        // Keep application shortcuts from consuming it before Carbon receives it.
        if self == Self.displayRecovery {
            return .reservedKey
        }
        // Escape is reserved by every selection overlay for cancellation;
        // keeping it unavailable with modifiers avoids an ambiguous cancel
        // versus capture gesture while a selection is active.
        if keyCode == UInt16(kVK_Escape) {
            return .reservedKey
        }
        if modifiers.isEmpty && !Self.functionKeyCodes.contains(keyCode) {
            return .modifierRequired
        }
        return nil
    }

    var isValid: Bool { validationError == nil }

    private static let functionKeyCodes: Set<UInt16> = [
        UInt16(kVK_F1), UInt16(kVK_F2), UInt16(kVK_F3), UInt16(kVK_F4),
        UInt16(kVK_F5), UInt16(kVK_F6), UInt16(kVK_F7), UInt16(kVK_F8),
        UInt16(kVK_F9), UInt16(kVK_F10), UInt16(kVK_F11), UInt16(kVK_F12),
        UInt16(kVK_F13), UInt16(kVK_F14), UInt16(kVK_F15), UInt16(kVK_F16),
        UInt16(kVK_F17), UInt16(kVK_F18), UInt16(kVK_F19), UInt16(kVK_F20)
    ]

    func matches(keyCode: UInt16, flags: CGEventFlags, isRepeat: Bool) -> Bool {
        guard self.keyCode == keyCode, !isRepeat else { return false }
        return InputSourceShortcutModifiers(flags) == modifiers
    }
}

/// Screenshot entry points exposed by the capture settings. Smart Element
/// keeps the original F1 behaviour. The area/fullscreen defaults retain the
/// familiar 3/4 key positions but add Option, because macOS owns the plain
/// Command-Shift screenshot shortcuts.
enum ScreenCaptureShortcutKind: String, CaseIterable, Hashable, Identifiable, Sendable {
    case smartElement
    case area
    case repeatArea
    /// Runs the pre-capture countdown (settings `delayedCaptureSeconds`) and
    /// then opens the regular area selector.
    case delayedArea
    case applicationWindow
    case fullscreen
    case activeWindow
    case areaAnnotate
    case ocr
    case scrolling
    case objectCutout
    /// Pastes the current clipboard image into a floating pin window. This is
    /// a global shortcut, unlike the post-selection pin shortcut below.
    case pin
    /// Handles the key combination while the post-selection HUD is active;
    /// it is persisted with the other screenshot shortcuts but is not
    /// registered as a global Carbon hot key.
    case postSelectionPin

    var defaultBinding: SmartCaptureShortcutBinding {
        switch self {
        case .smartElement:
            return .default
        case .area:
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .option])
        case .repeatArea:
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .option, .shift])
        case .delayedArea:
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_7), modifiers: [.command, .option])
        case .applicationWindow:
            // A separate global entry point complements the in-overlay `A`
            // mode switch while keeping the action reachable from any app.
            return SmartCaptureShortcutBinding(
                keyCode: UInt16(kVK_ANSI_A),
                modifiers: [.control, .command]
            )
        case .fullscreen:
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_3), modifiers: [.command, .option])
        case .activeWindow:
            return SmartCaptureShortcutBinding(
                keyCode: UInt16(kVK_ANSI_9),
                modifiers: [.command, .shift]
            )
        case .areaAnnotate:
            return SmartCaptureShortcutBinding(
                keyCode: UInt16(kVK_ANSI_7),
                modifiers: [.command, .shift]
            )
        case .ocr:
            return SmartCaptureShortcutBinding(
                keyCode: UInt16(kVK_ANSI_2),
                modifiers: [.command, .shift]
            )
        case .scrolling:
            return SmartCaptureShortcutBinding(
                keyCode: UInt16(kVK_ANSI_6),
                modifiers: [.command, .shift]
            )
        case .objectCutout:
            return SmartCaptureShortcutBinding(
                keyCode: UInt16(kVK_ANSI_1),
                modifiers: [.command, .shift]
            )
        case .pin:
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_F3), modifiers: [])
        case .postSelectionPin:
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_T), modifiers: [.command])
        }
    }

    /// Values written by the first configurable-screenshot releases used the
    /// macOS symbolic screenshot combinations. Migrate only those exact
    /// shipped defaults; a user-selected binding must remain untouched.
    func migratedBinding(_ binding: SmartCaptureShortcutBinding) -> SmartCaptureShortcutBinding {
        switch self {
        case .area where binding == SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .shift])
            || binding == SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .option, .control]):
            return defaultBinding
        case .repeatArea where binding == SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.control, .command, .shift])
            || binding == SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: [.command, .option, .control, .shift]):
            return defaultBinding
        case .fullscreen where binding == SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_3), modifiers: [.command, .shift])
            || binding == SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_3), modifiers: [.command, .option, .control]):
            return defaultBinding
        default:
            return binding
        }
    }

    var titleKey: String {
        switch self {
        case .smartElement: return "scSmartCaptureShortcut"
        case .area: return "scAreaCaptureShortcut"
        case .repeatArea: return "scRepeatAreaShortcut"
        case .delayedArea: return "scDelayedCaptureShortcut"
        case .applicationWindow: return "scApplicationWindowShortcut"
        case .fullscreen: return "scFullscreenCaptureShortcut"
        case .activeWindow: return "scActiveWindowCaptureShortcut"
        case .areaAnnotate: return "scAreaAnnotateShortcut"
        case .ocr: return "scOCRShortcut"
        case .scrolling: return "scScrollingShortcut"
        case .objectCutout: return "scObjectCutoutShortcut"
        case .pin: return "scPinCaptureShortcut"
        case .postSelectionPin: return "scPostSelectionPinShortcut"
        }
    }

    var editorTitleKey: String { "scChangeShortcut" }

    var id: String { rawValue }
}

enum SmartCaptureSelectionMode: Equatable, Sendable {
    case smartElement
    case manualArea
    case applicationWindow
    case recordingArea
    case recordingApplication
    case areaAnnotate
    case ocr
    case scrolling
    case objectCutout
}

enum SmartCaptureShortcutError: Error, Equatable {
    case reservedKey
    case modifierRequired
    case systemShortcutConflict
    case registrationFailed

    var messageKey: String {
        switch self {
        case .reservedKey: return "scShortcutReserved"
        case .modifierRequired: return "scShortcutModifierRequired"
        case .systemShortcutConflict: return "scShortcutSystemConflict"
        case .registrationFailed: return "scShortcutRegistrationFailed"
        }
    }
}

struct SmartCaptureStoredRect: Codable, Equatable, Sendable {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat

    init(_ rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.width
        height = rect.height
    }

    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }

    var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite && width >= 4 && height >= 4
    }
}

enum SmartCaptureSelectionGeometry {
    static func rect(from start: CGPoint, to end: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        ).integral
    }

    static func isMeaningful(_ rect: CGRect, minimumSize: CGFloat = 4) -> Bool {
        rect.width >= minimumSize && rect.height >= minimumSize
    }
}

/// The small, platform-independent state machine behind the live area
/// selection gesture.  Snapzy keeps the overlay visible while the user is
/// drawing, moving, or switching to application-window mode; keeping those
/// transitions in a value type makes the same behaviour available to both the
/// CGEvent tap and the AppKit fallback view.
enum SmartCaptureSelectionInteractionMode: Equatable, Sendable {
    case area
    case applicationWindow
}

enum SmartCaptureSelectionAction: Equatable, Sendable {
    case none
    case selectionChanged(CGRect)
    case commit(CGRect)
    case cancel
    case repeatLastArea
    case modeChanged(SmartCaptureSelectionInteractionMode)
}

struct SmartCaptureSelectionState: Equatable, Sendable {
    private(set) var mode: SmartCaptureSelectionInteractionMode = .area
    private(set) var selectionRect: CGRect?
    private(set) var dragStart: CGPoint?
    private(set) var lastPointer: CGPoint?
    private(set) var isDragging = false
    private var isSpacePressed = false
    private var clickTarget: CGRect?
    private var hasDrawnSelection = false
    private var nudgeOffset = CGPoint.zero

    mutating func reset(mode: SmartCaptureSelectionInteractionMode = .area) {
        self.mode = mode
        selectionRect = nil
        dragStart = nil
        lastPointer = nil
        isDragging = false
        isSpacePressed = false
        clickTarget = nil
        hasDrawnSelection = false
        nudgeOffset = .zero
    }

    mutating func pointerDown(at point: CGPoint, target: CGRect?) -> SmartCaptureSelectionAction {
        lastPointer = point
        clickTarget = target?.integral
        if mode == .applicationWindow {
            dragStart = nil
            selectionRect = nil
            isDragging = true
            isSpacePressed = false
            return .selectionChanged(.zero)
        }
        dragStart = point
        selectionRect = CGRect(origin: point, size: .zero)
        isDragging = true
        isSpacePressed = false
        nudgeOffset = .zero
        return .selectionChanged(.zero)
    }

    mutating func pointerDragged(to point: CGPoint) -> SmartCaptureSelectionAction {
        guard isDragging else { return .none }
        let previous = lastPointer ?? point
        lastPointer = point
        if mode == .applicationWindow {
            return .none
        }
        if isSpacePressed, let selectionRect, !selectionRect.isEmpty {
            let delta = CGPoint(x: point.x - previous.x, y: point.y - previous.y)
            let moved = selectionRect.offsetBy(dx: delta.x, dy: delta.y)
            self.selectionRect = moved
            if let dragStart {
                self.dragStart = CGPoint(x: dragStart.x + delta.x, y: dragStart.y + delta.y)
            }
            return .selectionChanged(moved)
        }
        guard let dragStart else { return .none }
        let rect = SmartCaptureSelectionGeometry.rect(from: dragStart, to: point)
            .offsetBy(dx: nudgeOffset.x, dy: nudgeOffset.y)
        selectionRect = rect
        hasDrawnSelection = !rect.isEmpty
        return .selectionChanged(rect)
    }

    mutating func pointerUp(at point: CGPoint) -> SmartCaptureSelectionAction {
        lastPointer = point
        guard isDragging else { return .none }
        if mode == .applicationWindow {
            isDragging = false
            isSpacePressed = false
            dragStart = nil
            selectionRect = nil
            if let clickTarget, SmartCaptureSelectionGeometry.isMeaningful(clickTarget) {
                self.clickTarget = nil
                return .commit(clickTarget)
            }
            return .none
        }
        _ = pointerDragged(to: point)
        isDragging = false
        isSpacePressed = false
        dragStart = nil
        guard let selectionRect,
              SmartCaptureSelectionGeometry.isMeaningful(selectionRect) else {
            if let clickTarget, SmartCaptureSelectionGeometry.isMeaningful(clickTarget) {
                self.clickTarget = nil
                return .commit(clickTarget)
            }
            if hasDrawnSelection {
                clickTarget = nil
                return .none
            }
            return .none
        }
        clickTarget = nil
        hasDrawnSelection = false
        return .commit(selectionRect.integral)
    }

    mutating func keyDown(keyCode: UInt16, modifiers: InputSourceShortcutModifiers = []) -> SmartCaptureSelectionAction {
        switch keyCode {
        case UInt16(kVK_Escape):
            return .cancel
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter):
            guard !isDragging, mode == .area else { return .none }
            return .repeatLastArea
        case UInt16(kVK_Space):
            guard isDragging else { return .none }
            isSpacePressed = true
            return .none
        case UInt16(kVK_ANSI_A):
            guard !isDragging else { return .none }
            mode = mode == .area ? .applicationWindow : .area
            selectionRect = nil
            return .modeChanged(mode)
        case UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow), UInt16(kVK_UpArrow), UInt16(kVK_DownArrow):
            guard isDragging, let selectionRect, !selectionRect.isEmpty else { return .none }
            let distance: CGFloat = modifiers.contains(.shift) ? 10 : 1
            let dx: CGFloat = keyCode == UInt16(kVK_LeftArrow) ? -distance : keyCode == UInt16(kVK_RightArrow) ? distance : 0
            let dy: CGFloat = keyCode == UInt16(kVK_DownArrow) ? -distance : keyCode == UInt16(kVK_UpArrow) ? distance : 0
            nudgeOffset.x += dx
            nudgeOffset.y += dy
            let moved = selectionRect.offsetBy(dx: dx, dy: dy)
            self.selectionRect = moved
            return .selectionChanged(moved)
        default:
            return .none
        }
    }

    mutating func keyUp(keyCode: UInt16) {
        if keyCode == UInt16(kVK_Space) {
            isSpacePressed = false
        }
    }
}

enum SmartCaptureClipboard {
    @MainActor private static let copies = PassthroughSubject<(board: NSPasteboard.Name, url: URL), Never>()

    /// Deliver synchronously, before another capture can reuse the cache URL.
    @MainActor
    static func observeCopies(on pasteboard: NSPasteboard, receive: @escaping (URL) -> Void) -> AnyCancellable {
        let name = pasteboard.name
        return copies.sink { copy in
            if copy.board == name { receive(copy.url) }
        }
    }

    /// Put a file-backed, lazy image provider on the pasteboard.
    ///
    /// The caller is expected to have written the capture bytes once already;
    /// this path exists for callers that only hold an image and is kept as a
    /// single encode into the cache directory.
    @discardableResult
    @MainActor
    static func copy(
        image: CGImage,
        to pasteboard: NSPasteboard = .general,
        cacheURL: URL? = nil
    ) -> Bool {
        let sourceURL = autoreleasepool {
            ScreenCaptureClipboardCache.write(image, to: cacheURL)
        }
        guard let sourceURL else { return false }
        return copy(imageURL: sourceURL, to: pasteboard)
    }

    /// Copy an image file without loading its full contents into long-lived
    /// application state. The source file is retained by URL only, and a lease
    /// tied to the pasteboard generation keeps temp files alive until the
    /// pasteboard changes.
    @discardableResult
    @MainActor
    static func copy(
        imageURL: URL,
        artifactID: UUID = UUID(),
        captureID: UUID = UUID(),
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard FileManager.default.fileExists(atPath: imageURL.path) else {
            DiagnosticLogger.shared.log(
                .error,
                .clipboard,
                "Clipboard copy failed; source file missing",
                context: ["fileName": imageURL.lastPathComponent]
            )
            return false
        }

        let provider = FileBackedClipboardImageProvider(sourceURL: imageURL)
        provider.failureHandler = { error in
            Task { @MainActor in
                ClipboardArtifactLeaseManager.shared.providerDidFail(
                    artifactID: artifactID,
                    error: error
                )
            }
        }

        let item = NSPasteboardItem()
        guard item.setDataProvider(provider, forTypes: [.png]) else {
            DiagnosticLogger.shared.log(
                .error,
                .clipboard,
                "Clipboard copy failed; pasteboard rejected the image provider",
                context: ["fileName": imageURL.lastPathComponent]
            )
            return false
        }

        // History receives the original file after a successful write. Polling
        // must not fetch the lazy PNG or record the same copy a second time.
        item.setString("", forType: .fromMacPilot)

        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else {
            DiagnosticLogger.shared.log(
                .error,
                .clipboard,
                "Clipboard copy failed; pasteboard write refused",
                context: ["fileName": imageURL.lastPathComponent]
            )
            return false
        }

        let artifact = CaptureArtifact(
            id: artifactID,
            captureID: captureID,
            url: imageURL,
            isTemporary: TempCaptureManager.shared.isTempFile(imageURL),
            format: ScreenCaptureImageFormat(fileExtension: imageURL.pathExtension) ?? .png,
            pixelWidth: 0,
            pixelHeight: 0,
            state: .ready
        )
        ClipboardArtifactLeaseManager.shared.recordCopy(
            artifact: artifact,
            changeCount: pasteboard.changeCount,
            providedTypes: [.png]
        )
        copies.send((board: pasteboard.name, url: imageURL))
        return true
    }

    /// Read only an image representation from the pasteboard.
    ///
    /// A pin shortcut is a clipboard-paste action, not another screenshot
    /// selection. Text, URLs, and other pasteboard payloads are intentionally
    /// ignored. The representation data is scoped to this call and is not
    /// retained by the controller after the decoded image is returned.
    ///
    /// `scaleFactor` is the density the encoded file declares (pixels per
    /// screen point), so a Retina screenshot's 2× pixels pin at the points the
    /// user actually captured instead of at double size.
    static func image(
        from pasteboard: NSPasteboard = .general
    ) -> (image: CGImage, scaleFactor: CGFloat)? {
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .jpeg, .heic]
        for item in pasteboard.pasteboardItems ?? [] {
            for type in imageTypes {
                guard let data = item.data(forType: type) else { continue }
                let decoded: (image: CGImage, scaleFactor: CGFloat)? = autoreleasepool {
                    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                    else { return nil }
                    return (image, declaredScaleFactor(of: source))
                }
                if let decoded {
                    return decoded
                }
            }
        }
        return nil
    }

    /// ImageIO reports 72 DPI when a format carries no density, and a macOS
    /// Retina screenshot carries 144 — that ratio *is* the display scale.
    /// Anything unusable falls back to 1, which is the pre-DPI behaviour.
    private static func declaredScaleFactor(of source: CGImageSource) -> CGFloat {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any] else { return 1 }
        var densities: [Double] = []
        for key in [kCGImagePropertyDPIWidth, kCGImagePropertyDPIHeight] {
            if let dpi = (properties[key] as? NSNumber)?.doubleValue, dpi > 0 {
                densities.append(dpi)
            }
        }
        guard let smallest = densities.min() else { return 1 }
        let factor = CGFloat(smallest / 72)
        return factor.isFinite && factor >= 0.25 ? factor : 1
    }
}

/// System share-sheet entry point for the annotation editors' bottom action bar.
/// The rendered image is written once through the artifact store so the share
/// service keeps a stable file even after the editor closes.
@MainActor
enum SmartCaptureSharing {
    private static var activePicker: NSSharingServicePicker?

    @discardableResult
    static func prepareShareFile(image: CGImage, language: AppLanguage = .system) -> URL? {
        guard let url = TempCaptureManager.shared.saveScreenshot(image) else {
            let error = NSError(
                domain: "MacPilot.Sharing",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: AppText.value("scShareFailed", language: language)]
            )
            SmartCaptureToast.shared.showFailure(error: error, language: language)
            return nil
        }
        return url
    }

    static func share(image: CGImage, language: AppLanguage = .system) {
        guard let url = prepareShareFile(image: image, language: language),
              let anchor = NSApp.keyWindow?.contentView else { return }
        let picker = NSSharingServicePicker(items: [url])
        activePicker = picker
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }
}

private enum ScreenCaptureClipboardCache {
    private static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("MacPilot/Clipboard", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }()

    private static let defaultURL = directory.appendingPathComponent("LastScreenCapture.png")

    static func write(_ image: CGImage, to requestedURL: URL?) -> URL? {
        let url = requestedURL ?? defaultURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return url
    }
}

private final class FileBackedClipboardImageProvider: NSObject, NSPasteboardItemDataProvider {
    private let sourceURL: URL
    var failureHandler: (@Sendable (Error) -> Void)?

    init(sourceURL: URL) {
        self.sourceURL = sourceURL
    }

    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .png else { return }
        guard let data = autoreleasepool(invoking: { pngData() }) else {
            failureHandler?(ClipboardProviderError.unreadable(sourceURL))
            return
        }
        item.setData(data, forType: type)
    }

    private func pngData() -> Data? {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return nil }
        if sourceURL.pathExtension.caseInsensitiveCompare("png") == .orderedSame {
            return try? Data(contentsOf: sourceURL, options: .mappedIfSafe)
        }
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return nil }
        return Self.pngData(from: source)
    }

    static func pngData(from source: CGImageSource) -> Data? {
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

/// The pasteboard item owns the encoded bytes, so clearing history cannot
/// break a later paste and the provider does not need to retain a second copy.
final class HistoryClipboardPNGProvider: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(
        _ pasteboard: NSPasteboard?,
        item: NSPasteboardItem,
        provideDataForType type: NSPasteboard.PasteboardType
    ) {
        guard type == .png,
              let bytes = item.data(forType: .heic) ?? item.data(forType: .jpeg),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let png = FileBackedClipboardImageProvider.pngData(from: source) else { return }
        item.setData(png, forType: .png)
    }
}

private enum ClipboardProviderError: LocalizedError {
    case unreadable(URL)

    var errorDescription: String? {
        switch self {
        case .unreadable(let url):
            return "Clipboard image source could not be read: \(url.lastPathComponent)"
        }
    }
}

enum SmartCaptureShortcut {
    static func matches(
        keyCode: UInt16,
        flags: CGEventFlags,
        isRepeat: Bool,
        binding: SmartCaptureShortcutBinding = .default
    ) -> Bool {
        binding.matches(keyCode: keyCode, flags: flags, isRepeat: isRepeat)
    }
}

/// A shortcut binding paired with the Carbon/event-tap identifier used to
/// dispatch it. Keeping this tiny value type separate from the registration
/// handles makes the fallback path deterministic and unit-testable.
struct SmartCaptureShortcutEventBinding: Equatable, Sendable {
    let id: UInt32
    let binding: SmartCaptureShortcutBinding
}

enum SmartCaptureShortcutRouting {
    static let eventMask: CGEventMask = {
        var mask: CGEventMask = 0
        for type in [CGEventType.keyDown, .keyUp, .flagsChanged] {
            mask |= CGEventMask(1) << type.rawValue
        }
        return mask
    }()

    static func matchingID(
        keyCode: UInt16,
        flags: CGEventFlags,
        isRepeat: Bool,
        bindings: [SmartCaptureShortcutEventBinding]
    ) -> UInt32? {
        bindings.first {
            $0.binding.matches(keyCode: keyCode, flags: flags, isRepeat: isRepeat)
        }?.id
    }
}

private final class SmartShortcutContext: @unchecked Sendable {
    weak var controller: SmartScreenshotController?

    init(controller: SmartScreenshotController) {
        self.controller = controller
    }
}

private final class SmartCaptureShortcutEventTapContext: @unchecked Sendable {
    weak var controller: SmartScreenshotController?
    private let lock = NSLock()
    private var bindings: [SmartCaptureShortcutEventBinding]
    private var eventTap: CFMachPort?
    private var suppressedKeyCode: UInt16?
    private var suppressedModifiers: CGEventFlags = []
    private var suppressedKeyUpReceived = false
    private var suppressionDeadline: CFAbsoluteTime = 0

    init(
        controller: SmartScreenshotController,
        bindings: [SmartCaptureShortcutEventBinding]
    ) {
        self.controller = controller
        self.bindings = bindings
    }

    func update(bindings: [SmartCaptureShortcutEventBinding]) {
        lock.lock()
        self.bindings = bindings
        suppressedKeyCode = nil
        suppressedModifiers = []
        suppressedKeyUpReceived = false
        suppressionDeadline = 0
        lock.unlock()
    }

    func matchingID(keyCode: UInt16, flags: CGEventFlags, isRepeat: Bool) -> UInt32? {
        lock.lock()
        let bindings = self.bindings
        lock.unlock()
        return SmartCaptureShortcutRouting.matchingID(
            keyCode: keyCode,
            flags: flags,
            isRepeat: isRepeat,
            bindings: bindings
        )
    }

    /// Once a fallback shortcut has matched, consume the matching key-up and
    /// modifier transitions as well. This keeps the helper safe for any
    /// future non-system fallback without pretending it can override macOS's
    /// screenshot service.
    func beginSuppressing(keyCode: UInt16, flags: CGEventFlags) {
        lock.lock()
        suppressedKeyCode = keyCode
        suppressedModifiers = flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand])
        suppressedKeyUpReceived = false
        suppressionDeadline = CFAbsoluteTimeGetCurrent() + 1.0
        lock.unlock()
    }

    func shouldConsumeKeyDown(keyCode: UInt16) -> Bool {
        lock.lock()
        clearExpiredSuppressionIfNeeded()
        let shouldConsume = suppressedKeyCode == keyCode
        lock.unlock()
        return shouldConsume
    }

    func finishSuppressing(keyCode: UInt16) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        clearExpiredSuppressionIfNeeded()
        guard suppressedKeyCode == keyCode else { return false }
        suppressedKeyUpReceived = true
        if suppressedModifiers.isEmpty {
            suppressedKeyCode = nil
        }
        return true
    }

    func consumeModifierTransition(flags: CGEventFlags) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        clearExpiredSuppressionIfNeeded()
        guard suppressedKeyCode != nil else { return false }
        if suppressedKeyUpReceived,
           flags.intersection(suppressedModifiers).isEmpty {
            suppressedKeyCode = nil
            suppressedModifiers = []
            suppressedKeyUpReceived = false
        }
        return true
    }

    func resetSuppression() {
        lock.lock()
        suppressedKeyCode = nil
        suppressedModifiers = []
        suppressedKeyUpReceived = false
        suppressionDeadline = 0
        lock.unlock()
    }

    private func clearExpiredSuppressionIfNeeded() {
        guard suppressedKeyCode != nil, suppressionDeadline > 0,
              CFAbsoluteTimeGetCurrent() >= suppressionDeadline else { return }
        suppressedKeyCode = nil
        suppressedModifiers = []
        suppressedKeyUpReceived = false
        suppressionDeadline = 0
    }

    func setEventTap(_ eventTap: CFMachPort?) {
        lock.lock()
        self.eventTap = eventTap
        lock.unlock()
    }

    func reenableEventTap() {
        lock.lock()
        let eventTap = self.eventTap
        lock.unlock()
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
    }
}

private final class SmartCaptureSelectionEventTapContext: @unchecked Sendable {
    weak var controller: SmartScreenshotController?
    private let lock = NSLock()
    private var eventTap: CFMachPort?

    init(controller: SmartScreenshotController) {
        self.controller = controller
    }

    func setEventTap(_ eventTap: CFMachPort?) {
        lock.lock()
        self.eventTap = eventTap
        lock.unlock()
    }

    func reenableEventTap() {
        lock.lock()
        let eventTap = self.eventTap
        lock.unlock()
        if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
    }
}

private enum SmartCaptureCarbonHotKey {
    static let signature: OSType = 0x4D504341 // "MPCA"
    static let captureID: UInt32 = 1
    static let cancelID: UInt32 = 2
    static let areaID: UInt32 = 3
    static let fullscreenID: UInt32 = 4
    static let ocrID: UInt32 = 5
    static let activeWindowID: UInt32 = 6
    static let areaAnnotateID: UInt32 = 7
    static let scrollingID: UInt32 = 8
    static let objectCutoutID: UInt32 = 9
    static let repeatAreaID: UInt32 = 10
    static let applicationWindowID: UInt32 = 11
    static let pinID: UInt32 = 12
    static let delayedAreaID: UInt32 = 13

    static func identifier(_ id: UInt32) -> EventHotKeyID {
        EventHotKeyID(signature: signature, id: id)
    }

    static func modifiers(for binding: SmartCaptureShortcutBinding) -> UInt32 {
        var modifiers: UInt32 = 0
        if binding.modifiers.contains(.command) { modifiers |= UInt32(cmdKey) }
        if binding.modifiers.contains(.option) { modifiers |= UInt32(optionKey) }
        if binding.modifiers.contains(.control) { modifiers |= UInt32(controlKey) }
        if binding.modifiers.contains(.shift) { modifiers |= UInt32(shiftKey) }
        return modifiers
    }

    static func identifier(for kind: ScreenCaptureShortcutKind) -> EventHotKeyID {
        switch kind {
        case .smartElement: return identifier(captureID)
        case .area: return identifier(areaID)
        case .repeatArea: return identifier(repeatAreaID)
        case .delayedArea: return identifier(delayedAreaID)
        case .applicationWindow: return identifier(applicationWindowID)
        case .fullscreen: return identifier(fullscreenID)
        case .activeWindow: return identifier(activeWindowID)
        case .areaAnnotate: return identifier(areaAnnotateID)
        case .ocr: return identifier(ocrID)
        case .scrolling: return identifier(scrollingID)
        case .objectCutout: return identifier(objectCutoutID)
        case .pin: return identifier(pinID)
        case .postSelectionPin:
            // Contextual only: this key is handled by the selection HUD and
            // is intentionally not registered with Carbon.
            return identifier(0)
        }
    }
}

/// macOS screenshot symbolic hotkeys use the same key combinations as the
/// Snapzy-style defaults. Carbon cannot claim those combinations, so the
/// settings UI reports the conflict and requires a different binding instead
/// of silently racing the system screenshot service.
enum SmartCaptureSystemShortcutConflict: Equatable {
    case area
    case fullscreen
    case screenshotOptions

    var titleKey: String {
        switch self {
        case .area: return "scSystemShortcutArea"
        case .fullscreen: return "scSystemShortcutFullscreen"
        case .screenshotOptions: return "scSystemShortcutOptions"
        }
    }
}

enum SmartCaptureSystemShortcutDetector {
    enum SystemHotkeyID: Int, CaseIterable {
        case saveAreaToFile = 28
        case copyAreaToClipboard = 29
        case saveScreenToFile = 30
        case copyScreenToClipboard = 31
        case screenshotOptions = 184
    }

    static func conflicts(for candidate: SmartCaptureShortcutBinding) -> [SmartCaptureSystemShortcutConflict] {
        guard let hotkeys = readHotkeys() else { return [] }
        return conflicts(for: candidate, hotkeys: hotkeys)
    }

    static func openSystemSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension?Screenshots",
            "x-apple.systempreferences:com.apple.preference.keyboard?Shortcuts",
            "x-apple.systempreferences:com.apple.Keyboard-Settings.extension"
        ]
        for value in urls {
            guard let url = URL(string: value), NSWorkspace.shared.open(url) else { continue }
            return
        }
    }

    private static func readHotkeys() -> [String: Any]? {
        if let prefs = UserDefaults(suiteName: "com.apple.symbolichotkeys"),
           let hotkeys = prefs.dictionary(forKey: "AppleSymbolicHotKeys") {
            return hotkeys
        }
        guard let value = CFPreferencesCopyAppValue(
            "AppleSymbolicHotKeys" as CFString,
            "com.apple.symbolichotkeys" as CFString
        ) else { return nil }
        return value as? [String: Any]
    }

    private static func isEnabled(id: SystemHotkeyID, in hotkeys: [String: Any]) -> Bool {
        guard let entry = hotkeys[String(id.rawValue)] as? [String: Any] else { return false }
        if let enabled = entry["enabled"] as? Bool { return enabled }
        if let enabled = entry["enabled"] as? NSNumber { return enabled.boolValue }
        return true
    }

    private static func binding(for id: SystemHotkeyID, in hotkeys: [String: Any]) -> SmartCaptureShortcutBinding? {
        guard let entry = hotkeys[String(id.rawValue)] as? [String: Any],
              let value = entry["value"] as? [String: Any],
              let parameters = value["parameters"] as? [Any],
              parameters.count >= 3,
              let keyCode = integerValue(parameters[1]),
              let flags = integerValue(parameters[2]) else {
            return id.defaultBinding
        }
        // AppleSymbolicHotKeys stores modifier flags as NSEvent raw values
        // (e.g. 1_179_648 for ⌘⇧), not Carbon's cmdKey/shiftKey bits.
        return SmartCaptureShortcutBinding(
            keyCode: UInt16(clamping: keyCode),
            modifiers: modifiers(fromSystemFlags: UInt64(flags))
        )
    }

    private static func integerValue(_ value: Any) -> Int? {
        switch value {
        case let number as NSNumber: return number.intValue
        case let value as Int: return value
        case let value as Int32: return Int(value)
        case let value as UInt32: return Int(value)
        case let value as UInt64: return Int(value)
        default: return nil
        }
    }

    private static func modifiers(fromSystemFlags flags: UInt64) -> InputSourceShortcutModifiers {
        var result: InputSourceShortcutModifiers = []
        if flags & UInt64(NSEvent.ModifierFlags.shift.rawValue) != 0 { result.insert(.shift) }
        if flags & UInt64(NSEvent.ModifierFlags.control.rawValue) != 0 { result.insert(.control) }
        if flags & UInt64(NSEvent.ModifierFlags.option.rawValue) != 0 { result.insert(.option) }
        if flags & UInt64(NSEvent.ModifierFlags.command.rawValue) != 0 { result.insert(.command) }
        return result
    }
}

extension SmartCaptureSystemShortcutDetector {
    /// Test seam for symbolic-hotkey dictionaries. The production detector
    /// reads the same AppleSymbolicHotKeys structure via UserDefaults/CFPreferences.
    static func conflicts(
        for candidate: SmartCaptureShortcutBinding,
        hotkeys: [String: Any]
    ) -> [SmartCaptureSystemShortcutConflict] {
        var conflicts: [SmartCaptureSystemShortcutConflict] = []
        for id in SystemHotkeyID.allCases {
            guard isEnabled(id: id, in: hotkeys),
                  let systemBinding = binding(for: id, in: hotkeys),
                  systemBinding == candidate else { continue }
            let conflict: SmartCaptureSystemShortcutConflict
            switch id {
            case .saveAreaToFile, .copyAreaToClipboard: conflict = .area
            case .saveScreenToFile, .copyScreenToClipboard: conflict = .fullscreen
            case .screenshotOptions: conflict = .screenshotOptions
            }
            if !conflicts.contains(conflict) { conflicts.append(conflict) }
        }
        return conflicts
    }
}

private extension SmartCaptureSystemShortcutDetector.SystemHotkeyID {
    var defaultBinding: SmartCaptureShortcutBinding {
        switch self {
        case .saveAreaToFile, .copyAreaToClipboard:
            var modifiers: InputSourceShortcutModifiers = [.command, .shift]
            if self == .copyAreaToClipboard { modifiers.insert(.control) }
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_4), modifiers: modifiers)
        case .saveScreenToFile, .copyScreenToClipboard:
            var modifiers: InputSourceShortcutModifiers = [.command, .shift]
            if self == .copyScreenToClipboard { modifiers.insert(.control) }
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_3), modifiers: modifiers)
        case .screenshotOptions:
            return SmartCaptureShortcutBinding(keyCode: UInt16(kVK_ANSI_5), modifiers: [.command, .shift])
        }
    }
}

private func smartCaptureShortcutEventTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent?,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return event.map(Unmanaged.passUnretained) }
    let context = Unmanaged<SmartCaptureShortcutEventTapContext>
        .fromOpaque(userInfo)
        .takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        context.resetSuppression()
        context.reenableEventTap()
        return event.map(Unmanaged.passUnretained)
    }
    guard let event else {
        return event.map(Unmanaged.passUnretained)
    }
    switch type {
    case .keyDown:
        let keyCode = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if let id = context.matchingID(keyCode: keyCode, flags: event.flags, isRepeat: isRepeat) {
            context.beginSuppressing(keyCode: keyCode, flags: event.flags)
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    context.controller?.handleShortcutEvent(id: id)
                }
            } else {
                Task { @MainActor in
                    context.controller?.handleShortcutEvent(id: id)
                }
            }
            return nil
        }
        // A held fallback key can generate repeat key-down events. They must
        // not leak to the system after the first event was consumed.
        return context.shouldConsumeKeyDown(keyCode: keyCode)
            ? nil
            : Unmanaged.passUnretained(event)
    case .keyUp:
        let keyCode = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        return context.finishSuppressing(keyCode: keyCode)
            ? nil
            : Unmanaged.passUnretained(event)
    case .flagsChanged:
        return context.consumeModifierTransition(flags: event.flags)
            ? nil
            : Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
}

private func smartCaptureSelectionEventTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent?,
    _ userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return event.map(Unmanaged.passUnretained) }
    let context = Unmanaged<SmartCaptureSelectionEventTapContext>
        .fromOpaque(userInfo)
        .takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        context.reenableEventTap()
        return event.map(Unmanaged.passUnretained)
    }
    guard let event else { return nil }
    let controller = context.controller
    switch type {
    case .mouseMoved:
        let point = event.location
        if Thread.isMainThread {
            MainActor.assumeIsolated { controller?.handleSelectionMouseMoved(atQuartzPoint: point) }
        } else {
            Task { @MainActor in controller?.handleSelectionMouseMoved(atQuartzPoint: point) }
        }
        return nil
    case .leftMouseDown:
        let point = event.location
        if Thread.isMainThread {
            MainActor.assumeIsolated { controller?.handleSelectionMouseDown(atQuartzPoint: point) }
        } else {
            Task { @MainActor in controller?.handleSelectionMouseDown(atQuartzPoint: point) }
        }
        return nil
    case .leftMouseDragged:
        let point = event.location
        if Thread.isMainThread {
            MainActor.assumeIsolated { controller?.handleSelectionMouseDragged(atQuartzPoint: point) }
        } else {
            Task { @MainActor in controller?.handleSelectionMouseDragged(atQuartzPoint: point) }
        }
        return nil
    case .leftMouseUp:
        let point = event.location
        if Thread.isMainThread {
            MainActor.assumeIsolated { controller?.handleSelectionMouseUp(atQuartzPoint: point) }
        } else {
            Task { @MainActor in controller?.handleSelectionMouseUp(atQuartzPoint: point) }
        }
        return nil
    case .rightMouseDown:
        if Thread.isMainThread {
            MainActor.assumeIsolated { controller?.cancelSelection() }
        } else {
            Task { @MainActor in controller?.cancelSelection() }
        }
        return nil
    case .keyDown:
        let keyCode = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        let modifiers = InputSourceShortcutModifiers(event.flags)
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                _ = controller?.handleSelectionKeyDown(keyCode: keyCode, modifiers: modifiers)
            }
            return nil
        }
        Task { @MainActor in
            _ = controller?.handleSelectionKeyDown(keyCode: keyCode, modifiers: modifiers)
        }
        return nil
    case .keyUp:
        let keyCode = UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode))
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                _ = controller?.handleSelectionKeyUp(keyCode: keyCode)
            }
            return nil
        }
        Task { @MainActor in controller?.handleSelectionKeyUp(keyCode: keyCode) }
        return nil
    default:
        return Unmanaged.passUnretained(event)
    }
}

private func smartShortcutCarbonEventHandler(
    _ callRef: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    let context = Unmanaged<SmartShortcutContext>.fromOpaque(userData).takeUnretainedValue()
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr,
          hotKeyID.signature == SmartCaptureCarbonHotKey.signature
    else { return status == noErr ? OSStatus(eventNotHandledErr) : status }

    // Carbon delivers application hot-key events on the main run loop.  Do
    // not enqueue the first event behind launch-time MainActor work: that can
    // make a freshly launched app appear to require a second key press.
    let id = hotKeyID.id
    if Thread.isMainThread {
        MainActor.assumeIsolated {
            context.controller?.handleShortcutEvent(id: id)
        }
    } else {
        Task { @MainActor in context.controller?.handleShortcutEvent(id: id) }
    }
    return noErr
}

@MainActor
final class ImageHostingUploadHUD {
    static let shared = ImageHostingUploadHUD()

    private var panel: NSPanel?
    private var titleLabel: NSTextField?
    private var detailLabel: NSTextField?
    private var progressIndicator: NSProgressIndicator?
    private var dismissTask: Task<Void, Never>?
    private(set) var isUploading = false

    @discardableResult
    func begin(language: AppLanguage) -> Bool {
        guard !isUploading else { return false }
        dismissTask?.cancel()
        dismissTask = nil
        isUploading = true

        let panel = makePanelIfNeeded()
        resizePanel(height: 98)
        titleLabel?.stringValue = AppText.value("scImageHostingUploading", language: language)
        detailLabel?.stringValue = AppText.value("scImageHostingPreparing", language: language)
        progressIndicator?.isHidden = false
        progressIndicator?.doubleValue = 0
        panel.alphaValue = 1
        position(panel)
        panel.orderFrontRegardless()
        return true
    }

    /// Creates a sendable bridge from the URLSession worker to the main-actor
    /// HUD without capturing the non-Sendable language enum in that worker.
    static func makeProgressHandler(language: AppLanguage) -> @Sendable (ImageHostingUploadProgress) -> Void {
        let languageRawValue = language.rawValue
        return { progress in
            Task { @MainActor in
                let language = AppLanguage(rawValue: languageRawValue) ?? .system
                ImageHostingUploadHUD.shared.update(progress, language: language)
            }
        }
    }

    func update(_ progress: ImageHostingUploadProgress, language: AppLanguage) {
        guard isUploading else { return }
        progressIndicator?.isHidden = false
        progressIndicator?.doubleValue = progress.fraction

        switch progress {
        case .preparing:
            detailLabel?.stringValue = AppText.value("scImageHostingPreparing", language: language)
        case .uploading(let fraction):
            let percent = Int((max(0, min(1, fraction)) * 100).rounded())
            detailLabel?.stringValue = AppText.value(
                "scImageHostingUploadProgress",
                language: language,
                percent
            )
        case .finalizing:
            detailLabel?.stringValue = AppText.value("scImageHostingFinalizing", language: language)
        }
    }

    func succeed(url: URL, language: AppLanguage) {
        guard isUploading else { return }
        isUploading = false
        titleLabel?.stringValue = AppText.value("scImageHostingUploadSuccess", language: language)
        detailLabel?.stringValue = AppText.value(
            "scImageHostingUploadSuccessMessage",
            language: language,
            url.absoluteString
        )
        progressIndicator?.isHidden = false
        progressIndicator?.doubleValue = 1
        resizePanel(height: 126)
        scheduleDismiss(after: 3)
    }

    func fail(error: Error, language: AppLanguage) {
        guard isUploading else { return }
        isUploading = false
        titleLabel?.stringValue = AppText.value("scImageHostingUploadFailed", language: language)
        detailLabel?.stringValue = AppText.value(
            "scImageHostingUploadFailureMessage",
            language: language,
            ImageHostingUploadHUD.localizedError(error, language: language)
        )
        progressIndicator?.isHidden = true
        resizePanel(height: 126)
        scheduleDismiss(after: 6)
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 98),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false

        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .withinWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 14
        effectView.layer?.masksToBounds = true

        let titleLabel = NSTextField(labelWithString: "")
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.alignment = .center

        let detailLabel = NSTextField(labelWithString: "")
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.lineBreakMode = .byCharWrapping
        detailLabel.maximumNumberOfLines = 3

        let progressIndicator = NSProgressIndicator()
        progressIndicator.style = .bar
        progressIndicator.controlSize = .small
        progressIndicator.isIndeterminate = false
        progressIndicator.minValue = 0
        progressIndicator.maxValue = 1

        let stack = NSStackView(views: [titleLabel, detailLabel, progressIndicator])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 7
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 18, bottom: 14, right: 18)
        stack.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(stack)
        panel.contentView = effectView

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: effectView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
            progressIndicator.heightAnchor.constraint(equalToConstant: 8),
        ])

        self.panel = panel
        self.titleLabel = titleLabel
        self.detailLabel = detailLabel
        self.progressIndicator = progressIndicator
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            panel.center()
            return
        }
        let visibleFrame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(
            x: visibleFrame.midX - panel.frame.width / 2,
            y: visibleFrame.maxY - panel.frame.height - 42
        ))
    }

    private func resizePanel(height: CGFloat) {
        guard let panel else { return }
        guard abs(panel.frame.height - height) > 0.5 else {
            position(panel)
            return
        }
        panel.setContentSize(NSSize(width: panel.frame.width, height: height))
        position(panel)
    }

    private func scheduleDismiss(after seconds: Int) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            self?.dismiss()
        }
    }

    private func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
    }

    private static func localizedError(_ error: Error, language: AppLanguage) -> String {
        if let error = error as? ImageHostingError {
            return error.localizedDescription(language: language)
        }
        return error.localizedDescription
    }
}

/// 截图流程里一次性结果的轻提示（快速复制落盘、OCR 复制成功等）：
/// 不抢焦点、不拦截鼠标，自动消失。
@MainActor
final class SmartCaptureToast {
    static let shared = SmartCaptureToast()

    /// 落盘与 OCR 的回调在模型层直接弹这层 UI，测试跑起来会把提示画到用户桌面上。
    /// 只在能确认是测试宿主时静默，`swift run` 调试不受影响。
    nonisolated static let isTestHost = NSClassFromString("XCTestCase") != nil
        || Bundle.main.bundleURL.pathExtension == "xctest"
        || CommandLine.arguments.contains("--test-bundle-path")

    private var panel: NSPanel?
    private var hosting: NSHostingView<SmartCaptureToastView>?
    private var dismissTask: Task<Void, Never>?

    func showSaved(url: URL, language: AppLanguage) {
        show(
            symbol: "checkmark.circle.fill",
            tint: .green,
            title: AppText.value("scQuickCopySavedTitle", language: language),
            detail: Self.displayPath(for: url),
            truncation: .middle,
            autoDismissAfter: 4
        )
    }

    func showFailure(error: Error, language: AppLanguage) {
        show(
            symbol: "xmark.octagon.fill",
            tint: .red,
            title: AppText.value("scQuickCopySaveFailedTitle", language: language),
            detail: error.localizedDescription,
            truncation: .tail,
            autoDismissAfter: 6
        )
    }

    /// A shortcut-driven capture fails outside the settings page, so the
    /// reason has to be shown where the user is looking. `ScreenCapture`'s
    /// `errorMessage` only reaches the capture page.
    func showCaptureFailure(error: Error, language: AppLanguage) {
        show(
            symbol: "xmark.octagon.fill",
            tint: .red,
            title: AppText.value("scCaptureFailedTitle", language: language),
            detail: error.localizedDescription,
            truncation: .tail,
            autoDismissAfter: 6
        )
    }

    /// OCR 文字已写入剪贴板；副标题用识别结果的一行摘要。
    func showOCRCopied(text: String, language: AppLanguage) {
        show(
            symbol: "text.viewfinder",
            tint: .secondary,
            title: AppText.value("scOCRCopied", language: language),
            detail: Self.preview(of: text),
            truncation: .tail,
            autoDismissAfter: 3
        )
    }

    /// OCR 没有识别到可复制的内容。
    func showOCRNoText(language: AppLanguage) {
        show(
            symbol: "exclamationmark.circle.fill",
            tint: .orange,
            title: AppText.value("scOCR", language: language),
            detail: AppText.value("scOCRNoText", language: language),
            truncation: .tail,
            autoDismissAfter: 3
        )
    }

    /// OCR 本身失败了（Vision 抛错）。识别没跑成，剪贴板保持原样。
    func showOCRFailed(error: Error, language: AppLanguage) {
        show(
            symbol: "xmark.octagon.fill",
            tint: .red,
            title: AppText.value("scOCRFailed", language: language),
            detail: error.localizedDescription,
            truncation: .tail,
            autoDismissAfter: 6
        )
    }

    /// 把识别结果压成一行摘要，避免长文本把轻提示撑开。
    nonisolated static func preview(of text: String, limit: Int = 80) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }

    /// 家目录写成 `~`，剩下的交给中间省略号——文件名比目录前缀更值得看见。
    nonisolated static func displayPath(for url: URL) -> String {
        let home = NSHomeDirectory()
        guard url.path.hasPrefix(home + "/") else { return url.path }
        return "~" + url.path.dropFirst(home.count)
    }

    private func show(
        symbol: String,
        tint: Color,
        title: String,
        detail: String,
        truncation: Text.TruncationMode,
        autoDismissAfter seconds: Int
    ) {
        guard !Self.isTestHost else { return }
        let panel = makePanelIfNeeded()
        hosting?.rootView = SmartCaptureToastView(
            symbol: symbol,
            tint: tint,
            title: title,
            detail: detail,
            truncation: truncation
        )
        hosting?.invalidateIntrinsicContentSize()
        panel.layoutIfNeeded()
        if let size = hosting?.fittingSize {
            panel.setContentSize(NSSize(width: ceil(size.width), height: ceil(size.height)))
        }
        position(panel)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = 1
        }
        scheduleDismiss(after: seconds)
    }

    private func makePanelIfNeeded() -> NSPanel {
        if let panel { return panel }
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 48),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false

        let effectView = NSVisualEffectView()
        effectView.material = .hudWindow
        effectView.blendingMode = .withinWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 12
        effectView.layer?.masksToBounds = true

        let hosting = NSHostingView(rootView: SmartCaptureToastView(
            symbol: "checkmark.circle.fill",
            tint: .green,
            title: "",
            detail: "",
            truncation: .middle
        ))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effectView.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effectView.bottomAnchor),
        ])
        panel.contentView = effectView

        self.panel = panel
        self.hosting = hosting
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            panel.center()
            return
        }
        let visibleFrame = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(
            x: visibleFrame.midX - panel.frame.width / 2,
            y: visibleFrame.maxY - panel.frame.height - 42
        ))
    }

    private func scheduleDismiss(after seconds: Int) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(seconds))
            } catch {
                return
            }
            self?.dismiss()
        }
    }

    private func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        panel?.orderOut(nil)
    }
}

private struct SmartCaptureToastView: View {
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    var truncation: Text.TruncationMode = .middle

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(truncation)
            }
            .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: 380, alignment: .leading)
    }
}

@MainActor
final class SmartScreenshotController {
    var activeEventTapCount: Int {
        (shortcutEventTap == nil ? 0 : 1) + (selectionEventTap == nil ? 0 : 1)
    }
    /// Pasteboard used by the standalone annotation editor's Copy & Close.
    /// Production keeps the system pasteboard; tests inject a named one.
    var clipboardPasteboard: NSPasteboard = .general
    nonisolated private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "SmartCapture")
    private let language: () -> AppLanguage
    private let onCapture: (CGImage, CaptureDeliveryIntent, CaptureMode) -> Void
    /// Optional delivery variant that reports whether the clipboard copy
    /// succeeded. The selection HUD uses it to close only after a confirmed
    /// copy; callers that ignore the result keep using `onCapture`.
    private let onCaptureReporting: ((CGImage, CaptureDeliveryIntent, CaptureMode, @escaping (Bool) -> Void) -> Void)?
    private let onError: (Error) -> Void
    /// 双击快速复制后的自动落盘回调；nil 时仅复制不保存。
    private let onQuickCopySave: ((CGImage) -> Void)?
    private let onSelectionRect: (CGRect) -> Void
    private let onRecordingSelection: (CGRect, SmartCaptureSelectionMode) -> Void
    private let onRecordingSelectionAction: (CGRect, SmartCaptureSelectionMode, AreaSelectionAction) -> Void
    private let onRepeatLastArea: () -> Void
    private let onDelayedAreaCapture: () -> Void
    private let onFullscreenCapture: () -> Void
    private let onActiveWindowCapture: () -> Void
    private let onAreaAnnotateCapture: (CGImage, CGRect?, AreaSelectionAnnotationTool) -> Void
    private let onOCRCapture: (CGImage) -> Void
    private let onScrollingCapture: (CGImage) -> Void
    private let onObjectCutoutCapture: (CGImage) -> Void
    private let screenCaptureAccessProvider: @Sendable () -> Bool
    private let initialTargetResolver: @Sendable (SmartCaptureSelectionMode, CGPoint) -> CGRect?
    /// Test seam for the clipboard-paste pin entry point. Production reads
    /// the image from the general pasteboard; tests can verify shortcut
    /// dispatch without creating a floating AppKit window.
    private let pinClipboardShortcutOverride: (() -> Void)?
    /// Test seam for the launch-registration race. Production uses Carbon;
    /// tests can model a transient first registration failure without
    /// requiring a live global hot-key reservation.
    private let shortcutRegistrationAttemptOverride: (() -> SmartCaptureShortcutError?)?
    private var shortcutContext: SmartShortcutContext?
    nonisolated(unsafe) private var shortcutHotKey: EventHotKeyRef?
    nonisolated(unsafe) private var selectionCancelHotKey: EventHotKeyRef?
    nonisolated(unsafe) private var shortcutEventHandler: EventHandlerRef?
    private var shortcutEventHandlerIsTransient = false
    private var shortcutRegistrationRetryTask: Task<Void, Never>?
    private var shortcutRegistrationAttemptCount = 0
    private var shortcutRegistrationOverrideIsRegistered = false
    private var lastPrimaryShortcutHandledAt: CFAbsoluteTime = -.greatestFiniteMagnitude
    private var overlays: [SmartCaptureOverlayPanel] = []
    private var currentTarget: CGRect?
    private var manualSelectionStart: CGPoint?
    private var manualSelectionRect: CGRect?
    /// Pins this controller opened from the capture UI, so disabling the
    /// screenshot feature can close exactly those (the unified pin manager also
    /// owns Quick Access card pins, which are not ours to close).
    private var directPinWindowIDs: Set<UUID> = []
    private var quickAccessControllers: [UUID: SmartQuickAccessWindowController] = [:]
    private var mediaQuickAccessControllers: [UUID: SmartMediaQuickAccessWindowController] = [:]
    private var quickAccessStack = SmartQuickAccessStackState()
    private var mediaEditorControllers: [UUID: SmartMediaEditorWindowController] = [:]
    private var inlineAnnotationControllers: [UUID: SmartAnnotationWindowController] = [:]
    private var scrollingControllers: [UUID: SmartScrollingCaptureWindowController] = [:]
    private var isSelecting = false
    private var pendingTargetUpdate: DispatchWorkItem?
    private var latestPointerLocation: CGPoint?
    private var lastTargetMoveAt: CFAbsoluteTime = 0
    private var pendingTargetFollowUp: DispatchWorkItem?
    private var targetFollowUpDepth = 0
    private static let elementTargetRefreshDelay: TimeInterval = 0.18
    private var lastSelectionCoordinateFailureLogAt: CFAbsoluteTime = 0
    private var manualSelectionCoordinateFailure = false
    private var shortcutBinding: SmartCaptureShortcutBinding
    private var postSelectionPinShortcut: SmartCaptureShortcutBinding
    private var shortcutSuspended = false
    /// Whether the feature is enabled and expects a Carbon registration.
    /// This is distinct from the registration handles because registration
    /// can fail when another app or macOS already owns the combination.
    private var shortcutRegistrationRequested = false
    private var additionalShortcutBindings: [ScreenCaptureShortcutKind: SmartCaptureShortcutBinding]
    nonisolated(unsafe) private var additionalShortcutHotKeys: [ScreenCaptureShortcutKind: EventHotKeyRef] = [:]
    private var fallbackShortcutBindings: [SmartCaptureShortcutEventBinding] = []
    nonisolated(unsafe) private var shortcutEventTap: CFMachPort?
    nonisolated(unsafe) private var shortcutEventTapSource: CFRunLoopSource?
    nonisolated(unsafe) private var shortcutEventTapContext: SmartCaptureShortcutEventTapContext?
    nonisolated(unsafe) private var selectionEventTap: CFMachPort?
    nonisolated(unsafe) private var selectionEventTapSource: CFRunLoopSource?
    nonisolated(unsafe) private var selectionEventTapContext: SmartCaptureSelectionEventTapContext?
    nonisolated(unsafe) private var selectionLocalMonitor: Any?
    nonisolated(unsafe) private var selectionGlobalMonitor: Any?
    private var selectionMode: SmartCaptureSelectionMode = .smartElement
    private var selectionInteraction = SmartCaptureSelectionState()
    private var initialTargetUpdateTask: Task<Void, Never>?
    private var snapzyPreparationTask: Task<Void, Never>?
    private var snapzySessionID: UUID?
    private var snapzyRefreshTask: Task<Void, Never>?
    private var snapzyRefreshToken: UUID?
    private var snapzyRefreshHideToken: UUID?
    private var snapzyFrozenSession: FrozenAreaCaptureSession?
    /// A frozen frame normally arrives in well under a second, but
    /// `ScreenCaptureKit` can stall indefinitely (display asleep or mid
    /// topology change, another capture in flight). There is no timeout inside
    /// `FrozenAreaCaptureSession.prepare`, and without this deadline the overlay
    /// stays on screen while every terminal action — double-click, 复制, 保存 —
    /// is queued in `pendingSnapzyAction` behind a frame that never arrives.
    private let snapzyBackdropDeadline: Duration
    private var snapzyDeadlineTask: Task<Void, Never>?
    private var pendingSnapzyResult: (
        result: AreaSelectionResult,
        requestedMode: SmartCaptureSelectionMode,
        sessionID: UUID
    )?
    private var pendingSnapzyAction: (
        result: AreaSelectionResult,
        action: AreaSelectionAction,
        requestedMode: SmartCaptureSelectionMode,
        sessionID: UUID
    )?

    init(
        language: @escaping () -> AppLanguage,
        onCapture: @escaping (CGImage, CaptureDeliveryIntent, CaptureMode) -> Void,
        onCaptureReporting: ((CGImage, CaptureDeliveryIntent, CaptureMode, @escaping (Bool) -> Void) -> Void)? = nil,
        onError: @escaping (Error) -> Void,
        onSelectionRect: @escaping (CGRect) -> Void = { _ in },
        onRecordingSelection: @escaping (CGRect, SmartCaptureSelectionMode) -> Void = { _, _ in },
        onRecordingSelectionAction: @escaping (CGRect, SmartCaptureSelectionMode, AreaSelectionAction) -> Void = { _, _, _ in },
        onRepeatLastArea: @escaping () -> Void = {},
        shortcutBinding: SmartCaptureShortcutBinding = .default,
        additionalShortcutBindings: [ScreenCaptureShortcutKind: SmartCaptureShortcutBinding] = [:],
        postSelectionPinShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.postSelectionPin.defaultBinding,
        onFullscreenCapture: @escaping () -> Void = {},
        onActiveWindowCapture: @escaping () -> Void = {},
        onAreaAnnotateCapture: @escaping (CGImage, CGRect?, AreaSelectionAnnotationTool) -> Void = { _, _, _ in },
        onOCRCapture: @escaping (CGImage) -> Void = { _ in },
        onScrollingCapture: @escaping (CGImage) -> Void = { _ in },
        onObjectCutoutCapture: @escaping (CGImage) -> Void = { _ in },
        onDelayedAreaCapture: @escaping () -> Void = {},
        screenCaptureAccessProvider: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        initialTargetResolver: @escaping @Sendable (SmartCaptureSelectionMode, CGPoint) -> CGRect? = {
            mode,
            point in
            switch mode {
            case .smartElement, .recordingArea:
                SmartAXTargetQuery.target(at: point)
            case .applicationWindow, .recordingApplication:
                SmartAXTargetQuery.applicationWindowTarget(at: point)
            default:
                nil
            }
        },
        shortcutRegistrationAttempt: (() -> SmartCaptureShortcutError?)? = nil,
        pinClipboardShortcutOverride: (() -> Void)? = nil,
        onQuickCopySave: ((CGImage) -> Void)? = nil,
        snapzyBackdropDeadline: Duration = .seconds(8)
    ) {
        self.language = language
        self.onCapture = onCapture
        self.onCaptureReporting = onCaptureReporting
        self.onError = onError
        self.onQuickCopySave = onQuickCopySave
        self.onSelectionRect = onSelectionRect
        self.onRecordingSelection = onRecordingSelection
        self.onRecordingSelectionAction = onRecordingSelectionAction
        self.onRepeatLastArea = onRepeatLastArea
        self.onDelayedAreaCapture = onDelayedAreaCapture
        self.shortcutBinding = shortcutBinding
        self.additionalShortcutBindings = additionalShortcutBindings
        self.postSelectionPinShortcut = postSelectionPinShortcut
        self.onFullscreenCapture = onFullscreenCapture
        self.onActiveWindowCapture = onActiveWindowCapture
        self.onAreaAnnotateCapture = onAreaAnnotateCapture
        self.onOCRCapture = onOCRCapture
        self.onScrollingCapture = onScrollingCapture
        self.onObjectCutoutCapture = onObjectCutoutCapture
        self.screenCaptureAccessProvider = screenCaptureAccessProvider
        self.initialTargetResolver = initialTargetResolver
        self.pinClipboardShortcutOverride = pinClipboardShortcutOverride
        self.shortcutRegistrationAttemptOverride = shortcutRegistrationAttempt
        self.snapzyBackdropDeadline = snapzyBackdropDeadline
    }

    #if DEBUG
    func testDeliverRecordingSelection(
        rect: CGRect,
        mode: SmartCaptureSelectionMode,
        action: AreaSelectionAction? = nil
    ) {
        if let action {
            onRecordingSelectionAction(rect, mode, action)
        } else {
            onRecordingSelection(rect, mode)
        }
    }

    var testOverlayCount: Int { overlays.count }
    var testShortcutRegistrationAttemptCount: Int { shortcutRegistrationAttemptCount }
    /// Test seam: the in-flight frozen-backdrop task. The popup ordering tests
    /// await it instead of sleeping on a clock, and hold the reference after the
    /// controller clears its own on completion.
    var testSnapzyPreparationTask: Task<Void, Never>? { snapzyPreparationTask }
    /// Test seam: the frozen-frame deadline. A stalled preparation never
    /// completes, so the deadline is the only observable that settles.
    var testSnapzyDeadlineTask: Task<Void, Never>? { snapzyDeadlineTask }
    /// Test seam: drives the real selection-result path (crop → delivery →
    /// copy-result callback) with a synthetic frozen snapshot, so Copy/close
    /// behavior can be exercised without ScreenCaptureKit.
    func testFinishAreaSelectionAction(
        image: CGImage,
        rect: CGRect,
        screenFrame: CGRect,
        action: AreaSelectionAction
    ) {
        let displayID = CGMainDisplayID()
        let snapshot = FrozenDisplaySnapshot(
            displayID: displayID,
            screenFrame: screenFrame,
            scaleFactor: 1,
            colorSpaceName: nil,
            image: image
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)
        let result = AreaSelectionResult(
            target: .rect(rect),
            displayID: displayID,
            mode: .screenshot
        )
        let sessionID = UUID()
        snapzySessionID = sessionID
        finishSnapzySelectionAction(
            result,
            action: action,
            requestedMode: .manualArea,
            sessionID: sessionID,
            frozenSession: session
        )
    }
    #endif

    func start() {
        guard !shortcutSuspended else { return }
        shortcutRegistrationRequested = true
        guard !isPrimaryShortcutRegistered, shortcutEventTap == nil,
              shortcutRegistrationRetryTask == nil else { return }
        fallbackShortcutBindings.removeAll(keepingCapacity: true)
        attemptPrimaryShortcutRegistration()
    }

    private static let shortcutRegistrationRetryDelays: [Duration] = [
        .milliseconds(20), .milliseconds(80), .milliseconds(240), .milliseconds(600)
    ]

    private var isPrimaryShortcutRegistered: Bool {
        shortcutHotKey != nil || shortcutRegistrationOverrideIsRegistered
    }

    private func attemptPrimaryShortcutRegistration() {
        guard shortcutRegistrationRequested,
              !shortcutSuspended,
              !isPrimaryShortcutRegistered else { return }
        if let error = registerShortcut() {
            guard error == .registrationFailed else {
                onError(error)
                return
            }
            scheduleShortcutRegistrationRetry()
            return
        }
        finishPrimaryShortcutRegistration()
    }

    private func finishPrimaryShortcutRegistration() {
        shortcutRegistrationRetryTask = nil
        // Optional entry points may be disabled by a system conflict; the
        // settings editor marks those bindings and lets the user replace them
        // without affecting the working primary shortcut.
        _ = registerAdditionalShortcuts()
        _ = refreshShortcutEventTap()
    }

    private func scheduleShortcutRegistrationRetry() {
        guard shortcutRegistrationRetryTask == nil else { return }
        shortcutRegistrationRetryTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in Self.shortcutRegistrationRetryDelays {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard self.shortcutRegistrationRequested,
                      !self.shortcutSuspended,
                      !self.isPrimaryShortcutRegistered else { return }
                if let error = self.registerShortcut() {
                    guard error == .registrationFailed else {
                        self.shortcutRegistrationRetryTask = nil
                        self.onError(error)
                        return
                    }
                    continue
                }
                self.finishPrimaryShortcutRegistration()
                return
            }
            guard self.shortcutRegistrationRequested,
                  !self.shortcutSuspended,
                  !self.isPrimaryShortcutRegistered else { return }
            self.shortcutRegistrationRetryTask = nil
            self.onError(SmartCaptureShortcutError.registrationFailed)
        }
    }

    /// Temporarily releases the global registration while the shortcut recorder
    /// is focused, so recording the current shortcut cannot also start capture.
    func suspendShortcut() {
        shortcutSuspended = true
        unregisterShortcut()
        unregisterAdditionalShortcuts()
    }

    /// Ends shortcut-editing mode. Registration is optional because the
    /// settings sheet can also be opened while the feature itself is off.
    /// In that case we must not silently re-enable the global shortcut when
    /// the sheet is dismissed.
    func resumeShortcut(register: Bool = true) {
        shortcutSuspended = false
        if register {
            start()
        }
    }

    private func registerShortcut() -> SmartCaptureShortcutError? {
        if let shortcutRegistrationAttemptOverride {
            shortcutRegistrationAttemptCount += 1
            let error = shortcutRegistrationAttemptOverride()
            shortcutRegistrationOverrideIsRegistered = error == nil
            return error
        }
        guard let validationError = shortcutBinding.validationError else {
            return registerValidatedShortcut()
        }
        return validationError
    }

    private func registerValidatedShortcut() -> SmartCaptureShortcutError? {
        // Carbon cannot claim a shortcut that macOS owns for its screenshot
        // service.  Do not install an event-tap fallback here: on current
        // macOS releases the screenshot service can run before third-party
        // taps, which would make the setting look saved while the shortcut
        // still launches Apple's UI.  The editor asks the user to choose a
        // non-conflicting combination instead.
        guard SmartCaptureSystemShortcutDetector.conflicts(for: shortcutBinding).isEmpty else {
            Self.logger.error("System screenshot shortcut conflict for \(self.shortcutBinding.displayName, privacy: .public)")
            return .systemShortcutConflict
        }
        let context = SmartShortcutContext(controller: self)
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handler: EventHandlerRef?
        let handlerStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            smartShortcutCarbonEventHandler,
            1,
            &eventType,
            Unmanaged.passUnretained(context).toOpaque(),
            &handler
        )
        guard handlerStatus == noErr, let handler else {
            Self.logger.error("Could not install Carbon shortcut event handler: \(handlerStatus, privacy: .public)")
            return .registrationFailed
        }

        var hotKey: EventHotKeyRef?
        let hotKeyStatus: OSStatus = RegisterEventHotKey(
            UInt32(shortcutBinding.keyCode),
            SmartCaptureCarbonHotKey.modifiers(for: shortcutBinding),
            SmartCaptureCarbonHotKey.identifier(SmartCaptureCarbonHotKey.captureID),
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &hotKey
        )
        shortcutContext = context
        shortcutEventHandler = handler
        shortcutEventHandlerIsTransient = false
        if hotKeyStatus == noErr, let hotKey {
            shortcutHotKey = hotKey
            Self.logger.info("Global shortcut registered: \(self.shortcutBinding.displayName, privacy: .public)")
            return nil
        }

        if let shortcutEventHandler { RemoveEventHandler(shortcutEventHandler) }
        shortcutEventHandler = nil
        shortcutContext = nil
        Self.logger.error("Could not register shortcut \(self.shortcutBinding.displayName, privacy: .public): \(hotKeyStatus, privacy: .public)")
        return .registrationFailed
    }

    private func unregisterShortcut() {
        shortcutRegistrationRetryTask?.cancel()
        shortcutRegistrationRetryTask = nil
        unregisterSelectionCancelShortcut()
        unregisterAdditionalShortcuts()
        stopShortcutEventTap()
        fallbackShortcutBindings.removeAll(keepingCapacity: false)
        if let shortcutHotKey {
            UnregisterEventHotKey(shortcutHotKey)
        }
        if let shortcutEventHandler {
            RemoveEventHandler(shortcutEventHandler)
        }
        shortcutHotKey = nil
        shortcutEventHandler = nil
        shortcutContext = nil
        shortcutRegistrationOverrideIsRegistered = false
    }

    func updateAdditionalShortcutBindings(_ bindings: [ScreenCaptureShortcutKind: SmartCaptureShortcutBinding]) {
        _ = updateAdditionalShortcutBindingsReturningError(bindings)
    }

    func updatePostSelectionPinShortcut(_ binding: SmartCaptureShortcutBinding) {
        guard binding.isValid else { return }
        postSelectionPinShortcut = binding
    }

    @discardableResult
    private func registerAdditionalShortcuts() -> Set<ScreenCaptureShortcutKind> {
        guard shortcutContext != nil, shortcutEventHandler != nil else { return [] }
        var registeredBindings: [SmartCaptureShortcutBinding] = []
        var registeredKinds: Set<ScreenCaptureShortcutKind> = []
        fallbackShortcutBindings.removeAll(keepingCapacity: true)
        unregisterAdditionalShortcuts()
        for kind in [ScreenCaptureShortcutKind.area, .repeatArea, .delayedArea, .applicationWindow, .fullscreen, .activeWindow, .areaAnnotate, .ocr, .scrolling, .objectCutout, .pin] {
            guard let binding = additionalShortcutBindings[kind], binding.isValid else { continue }
            guard !registeredBindings.contains(binding), binding != shortcutBinding else {
                Self.logger.error("Skipping duplicate screenshot shortcut \(kind.rawValue, privacy: .public)")
                continue
            }
            // Track both Carbon and fallback registrations so a malformed
            // legacy config cannot install the same key sequence twice.
            registeredBindings.append(binding)
            let id: UInt32
            switch kind {
            case .area: id = SmartCaptureCarbonHotKey.areaID
            case .repeatArea: id = SmartCaptureCarbonHotKey.repeatAreaID
            case .delayedArea: id = SmartCaptureCarbonHotKey.delayedAreaID
            case .applicationWindow: id = SmartCaptureCarbonHotKey.applicationWindowID
            case .fullscreen: id = SmartCaptureCarbonHotKey.fullscreenID
            case .activeWindow: id = SmartCaptureCarbonHotKey.activeWindowID
            case .areaAnnotate: id = SmartCaptureCarbonHotKey.areaAnnotateID
            case .ocr: id = SmartCaptureCarbonHotKey.ocrID
            case .scrolling: id = SmartCaptureCarbonHotKey.scrollingID
            case .objectCutout: id = SmartCaptureCarbonHotKey.objectCutoutID
            case .pin: id = SmartCaptureCarbonHotKey.pinID
            case .smartElement: continue
            case .postSelectionPin: continue
            }
            let systemConflicts = SmartCaptureSystemShortcutDetector.conflicts(for: binding)
            if !systemConflicts.isEmpty {
                Self.logger.error("Skipping \(kind.rawValue, privacy: .public) shortcut \(binding.displayName, privacy: .public) because macOS owns it")
                continue
            }
            var hotKey: EventHotKeyRef?
            let status: OSStatus = RegisterEventHotKey(
                UInt32(binding.keyCode),
                SmartCaptureCarbonHotKey.modifiers(for: binding),
                SmartCaptureCarbonHotKey.identifier(id),
                GetApplicationEventTarget(),
                OptionBits(kEventHotKeyNoOptions),
                &hotKey
            )
            guard status == noErr, let hotKey else {
                Self.logger.error("Could not register \(kind.rawValue) shortcut \(binding.displayName, privacy: .public): \(status, privacy: .public)")
                continue
            }
            additionalShortcutHotKeys[kind] = hotKey
            registeredKinds.insert(kind)
        }
        return registeredKinds
    }

    private func unregisterAdditionalShortcuts() {
        for hotKey in additionalShortcutHotKeys.values { UnregisterEventHotKey(hotKey) }
        additionalShortcutHotKeys.removeAll(keepingCapacity: false)
    }

    private func refreshShortcutEventTap() -> Bool {
        var bindings = fallbackShortcutBindings
        if shortcutRegistrationRequested,
           shortcutBinding.isValid,
           SmartCaptureSystemShortcutDetector.conflicts(for: shortcutBinding).isEmpty,
           !bindings.contains(where: { $0.id == SmartCaptureCarbonHotKey.captureID }) {
            // The primary shortcut also gets a HID-tap fallback. Carbon is
            // registered normally, but a freshly launched app can miss its
            // first event if the Carbon run-loop target is not fully ready.
            // The debounce in handleShortcutEvent prevents double-triggering.
            bindings.append(SmartCaptureShortcutEventBinding(
                id: SmartCaptureCarbonHotKey.captureID,
                binding: shortcutBinding
            ))
        }
        guard !bindings.isEmpty else {
            stopShortcutEventTap()
            return true
        }
        guard AXIsProcessTrusted() else {
            Self.logger.error("Shortcut fallback requires Accessibility permission")
            stopShortcutEventTap()
            return false
        }
        if let context = shortcutEventTapContext {
            context.update(bindings: bindings)
            return true
        }
        let context = SmartCaptureShortcutEventTapContext(controller: self, bindings: bindings)
        guard let eventTap = CGEvent.tapCreate(
            // Use the HID tap for the earliest possible observation. Some
            // macOS symbolic hotkeys still run before third-party taps; the UI
            // therefore offers a direct link to disable the system shortcut.
            tap: .cghidEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: SmartCaptureShortcutRouting.eventMask,
            callback: smartCaptureShortcutEventTapCallback,
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, eventTap, 0) else {
            Self.logger.error("Could not create screenshot shortcut fallback event tap")
            return false
        }
        shortcutEventTapContext = context
        shortcutEventTap = eventTap
        shortcutEventTapSource = source
        context.setEventTap(eventTap)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return true
    }

    private func stopShortcutEventTap() {
        if let source = shortcutEventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        if let eventTap = shortcutEventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            // The mach port must be invalidated or the window-server tap
            // registration outlives this teardown and every restart adds one.
            CFMachPortInvalidate(eventTap)
        }
        shortcutEventTapSource = nil
        shortcutEventTap = nil
        shortcutEventTapContext = nil
    }

    private func refreshSelectionEventTap() -> Bool {
        guard isSelecting else {
            stopSelectionEventTap()
            return true
        }
        guard AXIsProcessTrusted() else { return false }
        guard selectionEventTap == nil else { return true }
        let context = SmartCaptureSelectionEventTapContext(controller: self)
        var eventMask: CGEventMask = 0
        for type in [
            CGEventType.mouseMoved,
            CGEventType.leftMouseDown,
            CGEventType.leftMouseDragged,
            CGEventType.leftMouseUp,
            CGEventType.rightMouseDown,
            CGEventType.keyDown,
            CGEventType.keyUp
        ] {
            eventMask |= CGEventMask(1) << type.rawValue
        }
        guard let eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: smartCaptureSelectionEventTapCallback,
            userInfo: Unmanaged.passUnretained(context).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, eventTap, 0) else {
            Self.logger.error("Could not create screenshot selection event tap")
            return false
        }
        selectionEventTapContext = context
        selectionEventTap = eventTap
        selectionEventTapSource = source
        context.setEventTap(eventTap)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return true
    }

    private func stopSelectionEventTap() {
        if let source = selectionEventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            CFRunLoopSourceInvalidate(source)
        }
        if let eventTap = selectionEventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        selectionEventTapSource = nil
        selectionEventTap = nil
        selectionEventTapContext = nil
    }

    private func installSelectionEventMonitors() {
        guard selectionLocalMonitor == nil, selectionGlobalMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [
            .mouseMoved,
            .leftMouseDown,
            .leftMouseDragged,
            .leftMouseUp,
            .rightMouseDown,
            .keyDown,
            .keyUp
        ]
        selectionLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self else { return event }
            return self.handleSelectionMonitorEvent(event) ? nil : event
        }
        selectionGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handleSelectionMonitorEvent(event)
        }
    }

    private func removeSelectionEventMonitors() {
        if let selectionLocalMonitor { NSEvent.removeMonitor(selectionLocalMonitor) }
        if let selectionGlobalMonitor { NSEvent.removeMonitor(selectionGlobalMonitor) }
        selectionLocalMonitor = nil
        selectionGlobalMonitor = nil
    }

    /// Routes monitor fallback events through the same selection state machine
    /// used by the CGEvent tap and overlay view. Global monitors are
    /// observe-only, while local events are consumed once handled.
    @discardableResult
    private func handleSelectionMonitorEvent(_ event: NSEvent) -> Bool {
        guard isSelecting else { return false }
        // `NSEvent.mouseLocation` is sampled at callback time and can lag a
        // queued drag event. Prefer the event's own window location when it
        // is available; global monitor events still use the current pointer.
        let point = event.window.map { window in
            let local = event.locationInWindow
            return window.convertPoint(toScreen: local)
        } ?? NSEvent.mouseLocation
        switch event.type {
        case .mouseMoved:
            updateTarget(at: point)
            return true
        case .leftMouseDown:
            handleSelectionMouseDown(atAppKitPoint: point)
            return true
        case .leftMouseDragged:
            handleSelectionMouseDragged(atAppKitPoint: point)
            return true
        case .leftMouseUp:
            handleSelectionMouseUp(atAppKitPoint: point)
            return true
        case .rightMouseDown:
            cancelSelection()
            return true
        case .keyDown:
            return handleSelectionKeyDown(
                keyCode: event.keyCode,
                modifiers: InputSourceShortcutModifiers(event.modifierFlags)
            )
        case .keyUp:
            return handleSelectionKeyUp(keyCode: event.keyCode)
        default:
            return false
        }
    }

    @discardableResult
    func updateAdditionalShortcutBindingsReturningError(
        _ bindings: [ScreenCaptureShortcutKind: SmartCaptureShortcutBinding],
        requiredKind: ScreenCaptureShortcutKind? = nil
    ) -> SmartCaptureShortcutError? {
        for binding in bindings.values {
            if let error = binding.validationError { return error }
        }
        if let requiredKind,
           let candidate = bindings[requiredKind],
           !SmartCaptureSystemShortcutDetector.conflicts(for: candidate).isEmpty {
            return .systemShortcutConflict
        }
        if let requiredKind,
           let candidate = bindings[requiredKind],
           shortcutRegistrationRequested {
            if candidate == shortcutBinding {
                return .registrationFailed
            }
            if !probeShortcut(candidate, kind: requiredKind) {
                return .registrationFailed
            }
        }
        let previous = additionalShortcutBindings
        additionalShortcutBindings = bindings
        // When the feature is disabled, or when its primary shortcut could
        // not be registered, keep the new value in memory and let a later
        // activation retry registration. This makes shortcut editing usable
        // even if another app temporarily owns the old combination.
        guard !shortcutSuspended,
              shortcutRegistrationRequested,
              shortcutContext != nil,
              shortcutEventHandler != nil else { return nil }
        unregisterAdditionalShortcuts()
        let registeredKinds = registerAdditionalShortcuts()
        let fallbackReady = refreshShortcutEventTap()
        if let requiredKind,
           bindings[requiredKind] != nil,
           (!registeredKinds.contains(requiredKind) || !fallbackReady) {
            additionalShortcutBindings = previous
            _ = registerAdditionalShortcuts()
            _ = refreshShortcutEventTap()
            return .registrationFailed
        }
        return nil
    }

    /// Probe a candidate while the shortcut editor has suspended all live
    /// registrations. Carbon lets us reserve the combination briefly without
    /// installing a handler; immediately releasing it leaves the editor
    /// suspended while still detecting macOS/other-app conflicts.
    private func probeShortcut(_ binding: SmartCaptureShortcutBinding, kind: ScreenCaptureShortcutKind) -> Bool {
        guard binding.isValid, binding != shortcutBinding else { return false }
        var hotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(binding.keyCode),
            SmartCaptureCarbonHotKey.modifiers(for: binding),
            SmartCaptureCarbonHotKey.identifier(for: kind),
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &hotKey
        )
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if status == noErr { return true }
        return false
    }

    private func registerSelectionCancelShortcut() {
        guard selectionCancelHotKey == nil else { return }
        if shortcutContext == nil || shortcutEventHandler == nil {
            let context = SmartShortcutContext(controller: self)
            var eventType = EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            )
            var handler: EventHandlerRef?
            let status = InstallEventHandler(
                GetApplicationEventTarget(),
                smartShortcutCarbonEventHandler,
                1,
                &eventType,
                Unmanaged.passUnretained(context).toOpaque(),
                &handler
            )
            guard status == noErr, let handler else { return }
            shortcutContext = context
            shortcutEventHandler = handler
            shortcutEventHandlerIsTransient = true
        }
        var hotKey: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(kVK_Escape),
            0,
            SmartCaptureCarbonHotKey.identifier(SmartCaptureCarbonHotKey.cancelID),
            GetApplicationEventTarget(),
            OptionBits(kEventHotKeyNoOptions),
            &hotKey
        )
        guard status == noErr, let hotKey else {
            Self.logger.error("Could not register Escape cancellation shortcut: \(status, privacy: .public)")
            if shortcutEventHandlerIsTransient {
                if let shortcutEventHandler { RemoveEventHandler(shortcutEventHandler) }
                shortcutEventHandler = nil
                shortcutContext = nil
                shortcutEventHandlerIsTransient = false
            }
            return
        }
        selectionCancelHotKey = hotKey
    }

    private func unregisterSelectionCancelShortcut() {
        if let selectionCancelHotKey {
            UnregisterEventHotKey(selectionCancelHotKey)
        }
        selectionCancelHotKey = nil
        if shortcutEventHandlerIsTransient {
            if let shortcutEventHandler { RemoveEventHandler(shortcutEventHandler) }
            shortcutEventHandler = nil
            shortcutContext = nil
            shortcutEventHandlerIsTransient = false
        }
    }

    func updateShortcutBinding(_ binding: SmartCaptureShortcutBinding) {
        _ = updateShortcutBindingReturningError(binding)
    }

    @discardableResult
    func updateShortcutBindingReturningError(_ binding: SmartCaptureShortcutBinding) -> SmartCaptureShortcutError? {
        guard binding.validationError == nil else { return binding.validationError }
        if !SmartCaptureSystemShortcutDetector.conflicts(for: binding).isEmpty {
            return .systemShortcutConflict
        }
        guard binding != shortcutBinding else { return nil }
        let previousBinding = shortcutBinding
        let wasRegistered = isPrimaryShortcutRegistered || shortcutEventHandler != nil
        if shortcutSuspended {
            guard shortcutRegistrationRequested else {
                shortcutBinding = binding
                return nil
            }
            shortcutBinding = binding
            if let error = registerShortcut() {
                shortcutBinding = previousBinding
                return error
            }
            unregisterShortcut()
            return nil
        }
        // If the feature is enabled but its previous registration failed,
        // changing the binding must still probe/register the new candidate.
        // Otherwise a conflicting shortcut could be persisted as if it had
        // been activated successfully.
        guard wasRegistered || shortcutRegistrationRequested else {
            shortcutBinding = binding
            return nil
        }
        if wasRegistered { unregisterShortcut() }
        shortcutBinding = binding
        if let error = registerShortcut() {
            shortcutBinding = previousBinding
            if wasRegistered {
                _ = registerShortcut()
                if isSelecting { registerSelectionCancelShortcut() }
            }
            return error
        }
        // Optional entry points may be claimed by macOS. Keep the newly
        // registered primary shortcut usable even
        // when one of those optional registrations cannot be restored.
        _ = registerAdditionalShortcuts()
        _ = refreshShortcutEventTap()
        if isSelecting {
            registerSelectionCancelShortcut()
        }
        return nil
    }

    func stop() {
        shortcutRegistrationRequested = false
        cancelSelection()
        initialTargetUpdateTask?.cancel()
        initialTargetUpdateTask = nil
        resetSnapzyPreparationState()
        pendingTargetUpdate?.cancel()
        pendingTargetUpdate = nil
        pendingTargetFollowUp?.cancel()
        pendingTargetFollowUp = nil
        latestPointerLocation = nil
        manualSelectionStart = nil
        manualSelectionRect = nil
        selectionMode = .smartElement
        unregisterShortcut()
        let pinWindowIDs = Array(directPinWindowIDs)
        directPinWindowIDs.removeAll()
        for pinWindowID in pinWindowIDs {
            QuickAccessPinWindowManager.shared.close(id: pinWindowID)
        }
        let quickAccessControllers = Array(self.quickAccessControllers.values)
        self.quickAccessControllers.removeAll(keepingCapacity: false)
        for controller in quickAccessControllers { controller.close() }
        let mediaQuickAccessControllers = Array(self.mediaQuickAccessControllers.values)
        self.mediaQuickAccessControllers.removeAll(keepingCapacity: false)
        for controller in mediaQuickAccessControllers { controller.close() }
        quickAccessStack.removeAll()
        let mediaEditorControllers = Array(self.mediaEditorControllers.values)
        self.mediaEditorControllers.removeAll(keepingCapacity: false)
        for controller in mediaEditorControllers { controller.close() }
        let inlineAnnotationControllers = Array(self.inlineAnnotationControllers.values)
        self.inlineAnnotationControllers.removeAll(keepingCapacity: false)
        for controller in inlineAnnotationControllers { controller.close() }
        let scrollingControllers = Array(self.scrollingControllers.values)
        self.scrollingControllers.removeAll(keepingCapacity: false)
        for controller in scrollingControllers { controller.close() }
    }

    deinit {
        shortcutRegistrationRetryTask?.cancel()
        // Releasing the controller without `stop()` must not leave a
        // window-server tap registration and its run-loop source behind, so the
        // teardown is repeated here (this context cannot call the actor-isolated
        // `stop…EventTap()` helpers).
        if let shortcutEventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), shortcutEventTapSource, .commonModes)
            CFRunLoopSourceInvalidate(shortcutEventTapSource)
        }
        if let selectionEventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), selectionEventTapSource, .commonModes)
            CFRunLoopSourceInvalidate(selectionEventTapSource)
        }
        if let selectionEventTap {
            CGEvent.tapEnable(tap: selectionEventTap, enable: false)
            CFMachPortInvalidate(selectionEventTap)
        }
        if let shortcutEventTap {
            CGEvent.tapEnable(tap: shortcutEventTap, enable: false)
            CFMachPortInvalidate(shortcutEventTap)
        }
        if let selectionLocalMonitor { NSEvent.removeMonitor(selectionLocalMonitor) }
        if let selectionGlobalMonitor { NSEvent.removeMonitor(selectionGlobalMonitor) }
        if let selectionCancelHotKey { UnregisterEventHotKey(selectionCancelHotKey) }
        if let shortcutHotKey { UnregisterEventHotKey(shortcutHotKey) }
        for hotKey in additionalShortcutHotKeys.values { UnregisterEventHotKey(hotKey) }
        if let shortcutEventHandler { RemoveEventHandler(shortcutEventHandler) }
    }

    func startSelection(
        mode: SmartCaptureSelectionMode = .smartElement,
        recordingConfiguration: RecordingSelectionBarConfiguration? = nil
    ) {
        // Smart-element, manual/application screenshot and recording
        // selection all use the migrated Snapzy overlay. The remaining modes
        // keep their specialized MacPilot flows because they need a
        // post-capture editor.
        if mode == .smartElement || mode == .manualArea || mode == .applicationWindow ||
            mode == .recordingArea || mode == .recordingApplication || mode == .scrolling {
            startSnapzySelection(mode: mode, recordingConfiguration: recordingConfiguration)
            return
        }
        guard !isSelecting else { return }
        guard screenCaptureAccessProvider() else {
            Self.logger.error("Selection rejected because required permissions are unavailable")
            onError(ScreenCaptureError.permissionRequired)
            return
        }
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            Self.logger.error("Selection rejected because no display is available")
            onError(ScreenCaptureError.noDisplayFound)
            return
        }
        isSelecting = true
        selectionMode = mode
        let isApplicationMode = mode == .applicationWindow || mode == .recordingApplication
        selectionInteraction.reset(mode: isApplicationMode ? .applicationWindow : .area)
        manualSelectionCoordinateFailure = false
        lastSelectionCoordinateFailureLogAt = 0
        registerSelectionCancelShortcut()
        let initialPoint = NSEvent.mouseLocation
        currentTarget = nil
        Self.logger.info("Selection started; resolving initial target asynchronously")
        overlays = screens.map { screen in
            let panel = SmartCaptureOverlayPanel(screenFrame: screen.frame)
            panel.overlayView.targetFrame = currentTarget
            panel.overlayView.onMove = { [weak self] point in self?.updateTarget(at: point) }
            panel.overlayView.onMouseDown = { [weak self] point in self?.handleSelectionMouseDown(atAppKitPoint: point) }
            panel.overlayView.onMouseDragged = { [weak self] point in self?.handleSelectionMouseDragged(atAppKitPoint: point) }
            panel.overlayView.onMouseUp = { [weak self] point in self?.handleSelectionMouseUp(atAppKitPoint: point) }
            panel.overlayView.onCancel = { [weak self] in self?.cancelSelection() }
            panel.overlayView.onKeyDown = { [weak self] keyCode, modifiers in
                _ = self?.handleSelectionKeyDown(keyCode: keyCode, modifiers: modifiers)
            }
            panel.overlayView.onKeyUp = { [weak self] keyCode in
                _ = self?.handleSelectionKeyUp(keyCode: keyCode)
            }
            panel.orderFrontRegardless()
            return panel
        }
        let selectionEventTapReady = refreshSelectionEventTap()
        if !selectionEventTapReady {
            // Observe both events delivered to the overlay app and events
            // delivered to the previously frontmost app. Without
            // Accessibility, the first drag/up from another app otherwise
            // bypasses the non-activating panel and never commits.
            Self.logger.warning("Selection event tap unavailable; using foreground overlay input")
            installSelectionEventMonitors()
        }
        if let activePanel = overlays.first(where: { $0.frame.contains(initialPoint) }) ?? overlays.first {
            activePanel.makeKeyAndOrderFront(nil)
            activePanel.makeFirstResponder(activePanel.overlayView)
            if !selectionEventTapReady {
                // Give the non-activating panel a run-loop turn to become key
                // before taking the app foreground. This avoids stealing the
                // user's active app when the panel can already receive input.
                DispatchQueue.main.async { [weak activePanel] in
                    guard let activePanel, !activePanel.isKeyWindow else { return }
                    NSApp.activate(ignoringOtherApps: true)
                    activePanel.makeKeyAndOrderFront(nil)
                    activePanel.makeFirstResponder(activePanel.overlayView)
                }
            }
        }
        NSCursor.crosshair.set()
        scheduleInitialTargetResolution(mode: mode, at: initialPoint)
    }

    private func scheduleInitialTargetResolution(
        mode: SmartCaptureSelectionMode,
        at point: CGPoint
    ) {
        initialTargetUpdateTask?.cancel()
        let resolver = initialTargetResolver
        // AXUIElementCopyElementAtPosition can synchronously call an app's
        // accessibility provider.  Running it from a detached task lets
        // AppKit ask our SwiftUI hosting view for accessibility data on a
        // background executor, which violates MainActor isolation and traps
        // in Swift concurrency.  Keep the query asynchronous so the overlay
        // can be shown first, but perform the AX call on the main actor.
        initialTargetUpdateTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            let target = resolver(mode, point)
            guard !Task.isCancelled, let self,
                  self.isSelecting,
                  self.selectionMode == mode else { return }
            self.initialTargetUpdateTask = nil
            self.currentTarget = target
            for overlay in self.overlays {
                overlay.overlayView.targetFrame = target
            }
            Self.logger.info("Initial target resolution completed; target available: \(target != nil)")
        }
    }

    func captureStoredRect(_ rect: CGRect) {
        guard SmartCaptureSelectionGeometry.isMeaningful(rect),
              NSScreen.screens.contains(where: { $0.frame.intersection(rect).width > 0 && $0.frame.intersection(rect).height > 0 }) else {
            onError(ScreenCaptureError.captureFailed(AppText.value("scCaptureAreaUnavailable", language: language())))
            return
        }
        guard let quartzPoint = SmartAXTargetQuery.quartzPoint(fromAppKitPoint: CGPoint(x: rect.midX, y: rect.midY)) else {
            reportSelectionCoordinateFailure()
            return
        }
        selectionMode = .manualArea
        finishCapture(rect: rect, quartzClickPoint: quartzPoint)
    }

    func captureFullscreen() {
        guard !isSelecting else { cancelSelection(); return }
        onFullscreenCapture()
    }

    func captureActiveWindow() {
        guard !isSelecting else { cancelSelection(); return }
        onActiveWindowCapture()
    }

    func cancelSelection() {
        // Only the session this controller actually put on screen may cancel the
        // shared Snapzy controller. In the popup capture-first order the session
        // id exists while the overlay is still held back; cancelling the shared
        // controller then would tear down whatever session is on screen — a
        // second shortcut press racing the first one, or another instance in a
        // test run.
        if let snapzySessionID {
            if SnapzyAreaSelectionController.shared.isPresenting(sessionID: snapzySessionID) {
                SnapzyAreaSelectionController.shared.cancelSelection()
            }
            resetSnapzyPreparationState()
            QuickAccessManager.shared.resumeAfterCapture()
            return
        }
        if SnapzyAreaSelectionController.shared.isPresenting {
            SnapzyAreaSelectionController.shared.cancelSelection()
            resetSnapzyPreparationState()
            QuickAccessManager.shared.resumeAfterCapture()
            return
        }
        guard isSelecting || !overlays.isEmpty else { return }
        isSelecting = false
        initialTargetUpdateTask?.cancel()
        initialTargetUpdateTask = nil
        pendingTargetUpdate?.cancel()
        pendingTargetUpdate = nil
        pendingTargetFollowUp?.cancel()
        pendingTargetFollowUp = nil
        latestPointerLocation = nil
        manualSelectionStart = nil
        manualSelectionRect = nil
        selectionInteraction.reset()
        manualSelectionCoordinateFailure = false
        stopSelectionEventTap()
        removeSelectionEventMonitors()
        unregisterSelectionCancelShortcut()
        currentTarget = nil
        let current = overlays
        overlays.removeAll(keepingCapacity: false)
        for panel in current {
            panel.orderOut(nil)
            panel.contentView = nil
            panel.close()
        }
        NSCursor.arrow.set()
    }

    @discardableResult
    private func startSnapzySelection(
        mode: SmartCaptureSelectionMode,
        recordingConfiguration: RecordingSelectionBarConfiguration? = nil
    ) -> UUID? {
        guard !isSelecting, !SnapzyAreaSelectionController.shared.isPresenting else { return nil }
        guard screenCaptureAccessProvider() else {
            onError(ScreenCaptureError.permissionRequired)
            return nil
        }

        let interactionMode: AreaSelectionInteractionMode = switch mode {
        case .smartElement, .recordingArea:
            .smartElement
        case .applicationWindow, .recordingApplication:
            .applicationWindow
        default:
            .manualRegion
        }
        let applicationConfiguration: AreaSelectionApplicationConfiguration? =
            interactionMode == .applicationWindow
                ? AreaSelectionApplicationConfiguration(
                    prefetchedContentTask: SnapzyScreenCaptureManager.shared.prefetchShareableContent()
                )
                : nil

        let sessionID = startSnapzySelection(
            mode: mode,
            applicationConfiguration: applicationConfiguration,
            recordingConfiguration: recordingConfiguration
        ) {
            try await FrozenAreaCaptureSession.prepare(
                captureManager: SnapzyScreenCaptureManager.shared,
                showCursor: false,
                excludeDesktopIcons: false,
                excludeDesktopWidgets: false,
                excludeOwnApplication: SnapzyCaptureApplicationVisibilityPolicy.excludesOwnApplicationFromDisplaySnapshot,
                prefetchedContentTask: applicationConfiguration?.prefetchedContentTask
            )
        }
        if (mode == .smartElement || mode == .recordingArea), let sessionID {
            initialTargetUpdateTask?.cancel()
            let resolver = initialTargetResolver
            initialTargetUpdateTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled else { return }
                _ = resolver(mode, NSEvent.mouseLocation)
                guard let self,
                      self.snapzySessionID == sessionID else { return }
                self.initialTargetUpdateTask = nil
            }
        }
        return sessionID
    }

    /// Presents Snapzy's selection window before the expensive frozen-display
    /// capture finishes. The preparation closure is injectable so the ordering
    /// can be regression-tested without requiring a live ScreenCaptureKit
    /// permission or waiting for a real display snapshot.
    ///
    /// A popup that is already on screen when the shortcut arrives (menu-bar
    /// menu, combobox dropdown, context menu, popover) is dismissed by the
    /// overlay's presentation — `makeKeyAndOrderFront` ends that popup's
    /// tracking — so the present-first order can never contain it. In that case
    /// the frozen snapshot is taken first, and the overlay is presented only
    /// once the backdrops that still show the popup are in hand.
    ///
    /// `popupIsOnScreen` and `presentSelection` are the injection seams: tests
    /// prove the ordering without touching the real window server, a real
    /// ScreenCaptureKit capture or a visible overlay.
    @discardableResult
    func startSnapzySelection(
        mode: SmartCaptureSelectionMode,
        applicationConfiguration providedApplicationConfiguration: AreaSelectionApplicationConfiguration? = nil,
        recordingConfiguration: RecordingSelectionBarConfiguration? = nil,
        popupIsOnScreen: (@MainActor () -> Bool)? = nil,
        presentSelection: (@MainActor ([CGDirectDisplayID: AreaSelectionBackdrop]) -> Void)? = nil,
        preparation: @escaping @MainActor () async throws -> FrozenAreaCaptureSession
    ) -> UUID? {
        guard !isSelecting, !SnapzyAreaSelectionController.shared.isPresenting else { return nil }
        resetSnapzyPreparationState()

        // Suspend the QuickAccess panel's hover monitors while the selection
        // overlay is up so it never competes for the user's pointer.
        QuickAccessManager.shared.suspendForCapture()

        let snapzyMode: SelectionMode =
            (mode == .recordingArea || mode == .recordingApplication) ? .recording : .screenshot
        let interactionMode: AreaSelectionInteractionMode = switch mode {
        case .smartElement, .recordingArea:
            .smartElement
        case .applicationWindow, .recordingApplication:
            .applicationWindow
        default:
            .manualRegion
        }
        let applicationConfiguration: AreaSelectionApplicationConfiguration? =
            providedApplicationConfiguration
            ?? (interactionMode == .applicationWindow
                ? AreaSelectionApplicationConfiguration(
                    prefetchedContentTask: SnapzyScreenCaptureManager.shared.prefetchShareableContent()
                )
                : nil)

        let sessionID = UUID()
        let isRecordingMode = mode == .recordingArea || mode == .recordingApplication
        let presentsPostSelectionActions = isRecordingMode
            ? recordingConfiguration != nil
            : true
        let presentOverlay: @MainActor ([CGDirectDisplayID: AreaSelectionBackdrop]) -> Void =
            presentSelection ?? { [weak self] backdrops in
                guard let self else { return }
                SnapzyAreaSelectionController.shared.startSelection(
                    mode: snapzyMode,
                    backdrops: backdrops,
                    applicationConfiguration: applicationConfiguration,
                    initialInteractionMode: interactionMode,
                    postSelectionPinShortcut: self.postSelectionPinShortcut,
                    elementTargetResolver: interactionMode == .smartElement
                        ? { point in SmartAXTargetQuery.target(at: point) }
                        : nil,
                    sessionID: sessionID,
                    recordingConfiguration: recordingConfiguration,
                    pixelSizeProvider: { [weak self] result in
                        self?.snapzyFrozenSession?.expectedOutputPixelSize(for: result)
                    },
                    selectionPreview: presentsPostSelectionActions
                        ? { [weak self] result in
                            self?.handleSnapzySelectionPreview(
                                result,
                                requestedMode: mode,
                                sessionID: sessionID
                            )
                        }
                        : nil,
                    actionHandler: presentsPostSelectionActions
                        ? { [weak self] result, action in
                            self?.handleSnapzySelectionAction(
                                result,
                                action: action,
                                requestedMode: mode,
                                sessionID: sessionID
                            )
                        }
                        : nil
                ) { [weak self] result in
                    self?.handleSnapzySelectionResult(
                        result,
                        requestedMode: mode,
                        sessionID: sessionID
                    )
                }
            }
        snapzySessionID = sessionID

        // A popup on screen must be photographed before any window of ours takes
        // key status.  Without one, keep the fast present-first path: the overlay
        // shows up immediately and the frozen frame streams in behind it.
        let popupIsOpen = (popupIsOnScreen ?? ScreenshotPopupWindowProbe.hasOpenPopup)()
        if !popupIsOpen {
            presentOverlay([:])
        }
        snapzyPreparationTask = makeSnapzyBackdropTask(
            sessionID: sessionID,
            presentsAfterCapture: popupIsOpen,
            preparation: preparation,
            presentOverlay: presentOverlay
        )
        armSnapzyBackdropDeadline(sessionID: sessionID)
        return sessionID
    }

    /// Fails the session visibly when the frozen frame never arrives. Without
    /// it a stalled `ScreenCaptureKit` call leaves the overlay alive but inert:
    /// the selection can be drawn, yet double-click and the HUD buttons only
    /// fill `pendingSnapzyAction`, which nothing ever drains.
    private func armSnapzyBackdropDeadline(sessionID: UUID) {
        snapzyDeadlineTask?.cancel()
        let deadline = snapzyBackdropDeadline
        snapzyDeadlineTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: deadline)
            guard !Task.isCancelled, let self,
                  self.snapzySessionID == sessionID,
                  self.snapzyFrozenSession == nil else { return }
            let wasPresented = SnapzyAreaSelectionController.shared.isPresenting(sessionID: sessionID)
            self.resetSnapzyPreparationState()
            if wasPresented {
                SnapzyAreaSelectionController.shared.cancelSelection()
            }
            QuickAccessManager.shared.resumeAfterCapture()
            self.onError(ScreenCaptureError.captureFailed(
                AppText.value("scCapturePreparationTimedOut", language: self.language())
            ))
        }
    }

    private func clearSnapzyBackdropDeadline() {
        snapzyDeadlineTask?.cancel()
        snapzyDeadlineTask = nil
    }

    /// Runs the frozen-display preparation and settles the session state once the
    /// backdrops exist.  When the overlay was held back (`presentsAfterCapture`),
    /// this is also what presents it — with the finished backdrops, so the popup
    /// pixels are on screen from the first composition frame.
    private func makeSnapzyBackdropTask(
        sessionID: UUID,
        presentsAfterCapture: Bool,
        preparation: @escaping @MainActor () async throws -> FrozenAreaCaptureSession,
        presentOverlay: @escaping @MainActor ([CGDirectDisplayID: AreaSelectionBackdrop]) -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                let frozenSession = try await preparation()
                guard !frozenSession.backdrops.isEmpty else {
                    throw ScreenCaptureError.noDisplayFound
                }
                guard !Task.isCancelled,
                      let self,
                      self.snapzySessionID == sessionID
                else {
                    frozenSession.invalidate()
                    return
                }

                self.snapzyFrozenSession = frozenSession
                self.snapzyPreparationTask = nil
                self.clearSnapzyBackdropDeadline()
                if presentsAfterCapture {
                    presentOverlay(frozenSession.backdrops)
                } else {
                    SnapzyAreaSelectionController.shared.updateBackdrops(
                        frozenSession.backdrops,
                        for: sessionID
                    )
                }
                if let pendingAction = self.pendingSnapzyAction {
                    self.pendingSnapzyAction = nil
                    self.pendingSnapzyResult = nil
                    self.finishSnapzySelectionAction(
                        pendingAction.result,
                        action: pendingAction.action,
                        requestedMode: pendingAction.requestedMode,
                        sessionID: pendingAction.sessionID,
                        frozenSession: frozenSession
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.snapzySessionID == sessionID else { return }
                // Only a session that actually reached the screen may cancel the
                // shared controller. In the capture-first order nothing was
                // presented, so tearing down the shared controller here would
                // cancel somebody else's overlay.
                let wasPresented = SnapzyAreaSelectionController.shared.isPresenting(sessionID: sessionID)
                self.resetSnapzyPreparationState()
                if wasPresented {
                    SnapzyAreaSelectionController.shared.cancelSelection()
                }
                QuickAccessManager.shared.resumeAfterCapture()
                self.onError(error)
            }
        }
    }

    private func handleSnapzySelectionResult(
        _ result: AreaSelectionResult?,
        requestedMode: SmartCaptureSelectionMode,
        sessionID: UUID
    ) {
        guard snapzySessionID == sessionID else { return }
        guard let result else {
            resetSnapzyPreparationState()
            QuickAccessManager.shared.resumeAfterCapture()
            return
        }
        guard let frozenSession = snapzyFrozenSession else {
            pendingSnapzyResult = (result, requestedMode, sessionID)
            return
        }
        resetSnapzyPreparationState(invalidateFrozenSession: false)
        finishSnapzySelection(
            result,
            requestedMode: requestedMode,
            frozenSession: frozenSession
        )
    }

    private func handleSnapzySelectionPreview(
        _ result: AreaSelectionResult,
        requestedMode: SmartCaptureSelectionMode,
        sessionID: UUID
    ) {
        guard snapzySessionID == sessionID else { return }
        pendingSnapzyResult = (result, requestedMode, sessionID)
        // If the user resized the selection while an action was waiting for
        // the frozen backdrop, always use the latest frame.
        if let pendingAction = pendingSnapzyAction {
            self.pendingSnapzyAction = (
                result,
                pendingAction.action,
                requestedMode,
                sessionID
            )
        }
    }

    private func handleSnapzySelectionAction(
        _ result: AreaSelectionResult,
        action: AreaSelectionAction,
        requestedMode: SmartCaptureSelectionMode,
        sessionID: UUID
    ) {
        guard snapzySessionID == sessionID else { return }
        guard action != .cancel else {
            resetSnapzyPreparationState()
            SnapzyAreaSelectionController.shared.cancelSelection()
            QuickAccessManager.shared.resumeAfterCapture()
            return
        }
        let isRecordingMode = requestedMode == .recordingArea || requestedMode == .recordingApplication
        if isRecordingMode {
            // Recording controls do not need the frozen screenshot crop. Keep
            // the selection alive for non-terminal toggles, and only dismiss
            // it when the user starts recording or opens full settings.
            let isTerminal = action == .recordingStart || action == .recordingSettings
            if isTerminal {
                resetSnapzyPreparationState()
                SnapzyAreaSelectionController.shared.dismissSelection()
                QuickAccessManager.shared.resumeAfterCapture()
            }
            onRecordingSelectionAction(result.rect, requestedMode, action)
            return
        }
        if action == .refreshCapture {
            performSnapzyRefreshCapture(sessionID: sessionID)
            return
        }
        guard let frozenSession = snapzyFrozenSession else {
            pendingSnapzyAction = (result, action, requestedMode, sessionID)
            return
        }
        finishSnapzySelectionAction(
            result,
            action: action,
            requestedMode: requestedMode,
            sessionID: sessionID,
            frozenSession: frozenSession
        )
    }

    /// 刷新截图 (iShot): hides the panels, re-grabs the covered displays and
    /// swaps the frozen backdrop so the selection shows live pixels again.
    /// The task, its hide token and its session all move together: a late
    /// completion may never reveal a newer session's panels or replace its
    /// frozen snapshots.
    private func performSnapzyRefreshCapture(sessionID: UUID) {
        guard snapzySessionID == sessionID,
              let frozenSession = snapzyFrozenSession else { return }
        let controller = SnapzyAreaSelectionController.shared
        guard !controller.hasInlineAnnotationSession else { return }
        let displayIDs = frozenSession.displayIDs
        guard !displayIDs.isEmpty else { return }

        snapzyRefreshTask?.cancel()
        releaseSnapzyRefreshHide()

        let token = UUID()
        guard let hideToken = controller.beginRefreshHide(for: sessionID) else { return }
        snapzyRefreshToken = token
        snapzyRefreshHideToken = hideToken
        snapzyRefreshTask = Task { @MainActor [weak self] in
            defer {
                controller.endRefreshHide(hideToken, for: sessionID)
                if let self, self.snapzyRefreshToken == token {
                    self.snapzyRefreshTask = nil
                    self.snapzyRefreshToken = nil
                    self.snapzyRefreshHideToken = nil
                }
            }
            do {
                // Let WindowServer composite the panels away before grabbing,
                // otherwise the fresh backdrop includes the overlay itself.
                try await Task.sleep(for: .milliseconds(120))
                let snapshots = try await SnapzyScreenCaptureManager.shared.captureDisplaySnapshots(
                    displayIDs: displayIDs,
                    showCursor: false,
                    excludeDesktopIcons: false,
                    excludeDesktopWidgets: false,
                    excludeOwnApplication: SnapzyCaptureApplicationVisibilityPolicy.excludesOwnApplicationFromDisplaySnapshot,
                    prefetchedContentTask: nil
                )
                guard !snapshots.isEmpty,
                      let self,
                      !Task.isCancelled,
                      self.snapzySessionID == sessionID,
                      self.snapzyRefreshToken == token else { return }
                frozenSession.replaceSnapshots(Array(snapshots.values))
                controller.updateBackdrops(frozenSession.backdrops, for: sessionID)
            } catch is CancellationError {
                // A newer refresh or a dismissed session superseded this one.
            } catch {
                // Keep the previous frozen frame; surface the failure.
                guard let self, self.snapzySessionID == sessionID else { return }
                self.onError(error)
            }
        }
    }

    private func releaseSnapzyRefreshHide() {
        snapzyRefreshTask?.cancel()
        snapzyRefreshTask = nil
        snapzyRefreshToken = nil
        if let hideToken = snapzyRefreshHideToken, let sessionID = snapzySessionID {
            SnapzyAreaSelectionController.shared.endRefreshHide(hideToken, for: sessionID)
        }
        snapzyRefreshHideToken = nil
    }

    private func resetSnapzyPreparationState(invalidateFrozenSession: Bool = true) {
        snapzyPreparationTask?.cancel()
        snapzyPreparationTask = nil
        releaseSnapzyRefreshHide()
        clearSnapzyBackdropDeadline()
        snapzySessionID = nil
        if invalidateFrozenSession {
            snapzyFrozenSession?.invalidate()
        }
        snapzyFrozenSession = nil
        pendingSnapzyResult = nil
        pendingSnapzyAction = nil
    }

    private func finishSnapzySelectionAction(
        _ result: AreaSelectionResult,
        action: AreaSelectionAction,
        requestedMode: SmartCaptureSelectionMode,
        sessionID: UUID,
        frozenSession: FrozenAreaCaptureSession
    ) {
        guard snapzySessionID == sessionID else { return }

        let annotationTool: AreaSelectionAnnotationTool?
        switch action {
        case .annotate:
            annotationTool = .rectangle
        case .annotateTool(let tool):
            annotationTool = tool
        default:
            annotationTool = nil
        }

        // Annotation stays inside the selected frame (iShot-style in-place
        // editing).  Keep the frozen selection panel alive until the crop is
        // ready, then install the chrome-less editor over that same frame;
        // the HUD toolbar owns tool switching and the commit buttons.
        resetSnapzyPreparationState(invalidateFrozenSession: false)
        if let annotationTool {
            Task { [weak self] in
                defer { frozenSession.invalidate() }
                do {
                    let snapshots = frozenSession.allSnapshots()
                    let crop = try await Self.cropSnapzySelectionOffMain(
                        snapshots: snapshots,
                        selection: result
                    )
                    guard let self else { return }
                    if requestedMode == .manualArea {
                        self.onSelectionRect(result.rect)
                    }
                    let presented = SnapzyAreaSelectionController.shared.presentInlineAnnotationSession(
                        image: crop.image,
                        scaleFactor: crop.scaleFactor,
                        language: self.language(),
                        initialTool: annotationTool,
                        onAction: { [weak self] rendered, committedAction in
                            guard let self else { return }
                            self.resetSnapzyPreparationState()
                            QuickAccessManager.shared.resumeAfterCapture()
                            self.deliverAnnotatedCapture(
                                rendered,
                                scaleFactor: crop.scaleFactor,
                                screenRect: crop.screenRect,
                                action: committedAction,
                                requestedMode: requestedMode
                            )
                        },
                        onCancel: { [weak self] in
                            self?.resetSnapzyPreparationState()
                            QuickAccessManager.shared.resumeAfterCapture()
                        }
                    )
                    if !presented {
                        self.resetSnapzyPreparationState()
                        SnapzyAreaSelectionController.shared.cancelSelection()
                        QuickAccessManager.shared.resumeAfterCapture()
                        self.onError(ScreenCaptureError.captureFailed("无法在当前截图位置打开标注编辑器。"))
                    }
                } catch {
                    self?.resetSnapzyPreparationState()
                    SnapzyAreaSelectionController.shared.cancelSelection()
                    QuickAccessManager.shared.resumeAfterCapture()
                    self?.onError(error)
                }
            }
            return
        }

        // Copy routes are confirmed by the delivery pipeline: the HUD stays
        // until the clipboard write succeeds, and stays (with an error) if it
        // fails. Non-copy actions keep their historical immediate dismissal.
        let copyLike = action == .copy || action == .copyAndClose
        if !copyLike {
            SnapzyAreaSelectionController.shared.dismissSelection()
        }
        QuickAccessManager.shared.resumeAfterCapture()

        Task { [weak self] in
            defer { frozenSession.invalidate() }
            do {
                let snapshots = frozenSession.allSnapshots()
                var crop = try await Self.cropSnapzySelectionOffMain(
                    snapshots: snapshots,
                    selection: result
                )
                guard let self else { return }
                if requestedMode == .manualArea {
                    self.onSelectionRect(result.rect)
                }
                if action == .scrollingCapture ||
                    (requestedMode == .scrolling && (action == .capture || action == .save)) {
                    self.presentScrollingCapture(
                        initialImage: crop.image,
                        for: result.rect,
                        quartzClickPoint: .zero
                    )
                    return
                }
                // Side-bar output style (圆角/阴影) applies to the delivered
                // image only, never to the frozen backdrop.
                let style = SnapzyAreaSelectionController.shared.outputStyle
                let unstyledImage = crop.image
                let scaleFactor = crop.scaleFactor
                let screenRect = crop.screenRect
                let styled = await Task.detached(priority: .userInitiated) {
                    await CaptureImageWorkGate.shared.withPermit {
                        SmartCaptureOutputStyling.apply(
                            to: unstyledImage,
                            style: style,
                            scaleFactor: scaleFactor
                        )
                    }
                }.value
                crop = FrozenAreaCropResult(
                    image: styled,
                    scaleFactor: scaleFactor,
                    screenRect: screenRect
                )
                let mode = self.captureMode(for: requestedMode)
                switch action {
                case .capture:
                    self.onCapture(crop.image, .automatic, mode)
                case .save:
                    self.onCapture(crop.image, .explicitSave, mode)
                case .copy, .copyAndClose:
                    // One encode feeds the clipboard and the Quick Access card;
                    // copying straight from the CGImage re-encoded it a second time.
                    if let reporting = self.onCaptureReporting {
                        reporting(crop.image, .explicitCopy, mode) { copied in
                            self.respondToSelectionCopyResult(copied)
                        }
                    } else {
                        self.onCapture(crop.image, .explicitCopy, mode)
                    }
                case .upload:
                    self.uploadImageToCloud(crop.image)
                case .newSelection, .adjustSelection, .more, .scrollingCapture,
                     .toggleRoundedCorners, .toggleShadow, .refreshCapture,
                     .recordingStart, .recordingToggleMicrophone,
                     .recordingToggleSystemAudio, .recordingToggleQuality,
                     .recordingToggleCamera, .recordingSettings,
                     .recordingAspectLandscape, .recordingAspectPortrait:
                    break
                case .annotate:
                    self.onAreaAnnotateCapture(crop.image, result.rect, .rectangle)
                case .annotateTool(let tool):
                    self.onAreaAnnotateCapture(crop.image, result.rect, tool)
                case .ocr:
                    self.onOCRCapture(crop.image)
                case .pin:
                    // 贴图钉回框选的原位。
                    self.pin(image: crop.image, scaleFactor: crop.scaleFactor, at: crop.screenRect)
                case .cancel:
                    break
                }
            } catch {
                self?.onError(error)
            }
        }
    }

    /// Single decision point for "did the selection's Copy actually reach the
    /// clipboard?": success closes the HUD, failure keeps it and reports. Both
    /// the live pipeline and the test seam call this, so the two outcomes can
    /// never drift apart.
    func respondToSelectionCopyResult(_ copied: Bool) {
        if copied {
            SnapzyAreaSelectionController.shared.dismissSelection()
        } else {
            let language = self.language()
            self.onError(NSError(
                domain: "MacPilot.Clipboard",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: AppText.value("qaClipboardFailed", language: language)]
            ))
        }
    }

    #if DEBUG
    func testRespondToSelectionCopyResult(_ copied: Bool) {
        respondToSelectionCopyResult(copied)
    }
    #endif

    /// Crops the frozen snapshots off the main actor. The session hands over a
    /// value copy of its snapshots so later refreshes cannot race the crop.
    private nonisolated static func cropSnapzySelectionOffMain(
        snapshots: [CGDirectDisplayID: FrozenDisplaySnapshot],
        selection: AreaSelectionResult
    ) async throws -> FrozenAreaCropResult {
        try await Task.detached(priority: .userInitiated) {
            try await CaptureImageWorkGate.shared.withPermit {
                if selection.spansMultipleDisplays {
                    return try FrozenAreaCaptureSession.cropCompositeImage(
                        snapshots: snapshots,
                        for: selection
                    )
                }
                return try FrozenAreaCaptureSession.cropImage(
                    snapshots: snapshots,
                    for: selection
                )
            }
        }.value
    }

    /// Maps the selection mode the user started from onto the persisted
    /// capture mode, so per-mode post-processing overrides find their entry.
    private func captureMode(for mode: SmartCaptureSelectionMode) -> CaptureMode {
        switch mode {
        case .applicationWindow: return .applicationWindow
        case .scrolling: return .scrolling
        case .smartElement: return .smartElement
        case .areaAnnotate, .ocr, .manualArea: return .area
        case .objectCutout: return .smartElement
        case .recordingArea, .recordingApplication: return .other
        }
    }

    /// Routes a committed (already rendered + styled) annotation session image
    /// to the pipeline matching the toolbar button the user pressed.
    private func deliverAnnotatedCapture(
        _ image: CGImage,
        scaleFactor: CGFloat,
        screenRect: CGRect,
        action: AreaSelectionAction,
        requestedMode: SmartCaptureSelectionMode
    ) {
        let mode = captureMode(for: requestedMode)
        switch action {
        case .capture:
            onCapture(image, .automatic, mode)
        case .save:
            // Annotated saves are always a permanent file, whatever the
            // automatic-save switches say.
            onCapture(image, .annotatedSave, mode)
        case .copy, .copyAndClose:
            onCapture(image, .explicitCopy, mode)
        case .upload:
            uploadImageToCloud(image)
        case .ocr:
            onOCRCapture(image)
        case .pin:
            // 贴图钉回框选的原位。
            pin(image: image, scaleFactor: scaleFactor, at: screenRect)
        default:
            break
        }
    }

    private func finishSnapzySelection(
        _ result: AreaSelectionResult?,
        requestedMode: SmartCaptureSelectionMode,
        frozenSession: FrozenAreaCaptureSession
    ) {
        QuickAccessManager.shared.resumeAfterCapture()
        guard let result else {
            frozenSession.invalidate()
            return
        }
        if requestedMode == .recordingArea || requestedMode == .recordingApplication {
            frozenSession.invalidate()
            guard SmartCaptureCoordinateConversion.quartzRect(fromAppKitRect: result.rect) != nil else {
                onError(ScreenCaptureError.captureFailed(
                    AppText.value("scCaptureCoordinateUnavailable", language: language())
                ))
                return
            }
            onRecordingSelection(result.rect, requestedMode)
            return
        }

        Task { [weak self] in
            defer { frozenSession.invalidate() }
            do {
                let crop: FrozenAreaCropResult
                if result.spansMultipleDisplays {
                    crop = try frozenSession.cropCompositeImage(for: result)
                } else {
                    crop = try frozenSession.cropImage(for: result)
                }
                guard let self else { return }
                switch requestedMode {
                case .scrolling:
                    self.presentScrollingCapture(initialImage: crop.image, for: result.rect, quartzClickPoint: .zero)
                case .applicationWindow, .manualArea:
                    if requestedMode == .manualArea { self.onSelectionRect(result.rect) }
                    self.onCapture(crop.image, .automatic, self.captureMode(for: requestedMode))
                default:
                    self.onCapture(crop.image, .automatic, self.captureMode(for: requestedMode))
                }
            } catch {
                self?.onError(error)
            }
        }
    }

    /// `at` 传入框选的屏幕区域时，贴图显示在截取的原位；为 nil（剪贴板贴图）
    /// 时保持居中。所有贴图入口共用同一个贴图窗口。
    func pin(image: CGImage, scaleFactor: CGFloat = 1, at screenRect: CGRect? = nil) {
        let id = QuickAccessPinWindowManager.shared.showImage(
            image,
            scaleFactor: scaleFactor,
            at: screenRect,
            language: language()
        ) { [weak self] closedID in
            self?.directPinWindowIDs.remove(closedID)
        }
        directPinWindowIDs.insert(id)
    }

    /// Uploads only after the user explicitly selected the toolbar action.
    /// The crop is encoded to a temporary file first, then the network client
    /// streams that file so the upload never retains a second full image Data
    /// buffer on the main actor.
    private func uploadImageToCloud(_ image: CGImage) {
        let language = language()
        guard ImageHostingUploadHUD.shared.begin(language: language) else {
            onError(ImageHostingError.uploadInProgress)
            return
        }
        let progressHandler = ImageHostingUploadHUD.makeProgressHandler(language: language)
        Task { @MainActor [weak self] in
            do {
                let result = try await ImageHostingUploadCoordinator.upload(
                    image: image,
                    onProgress: progressHandler
                )
                ImageHostingClipboard.copy(urls: [result.publicURL])
                ImageHostingUploadHUD.shared.succeed(url: result.publicURL, language: language)
            } catch {
                ImageHostingUploadHUD.shared.fail(error: error, language: language)
                self?.onError(error)
            }
        }
    }

    /// Paste the current clipboard into a floating pin window. This is
    /// deliberately separate from area selection: F3 is the Snipaste-style
    /// clipboard paste shortcut, while ⌘T remains the contextual action for a
    /// screenshot that is already selected. Images pin as images; when the
    /// clipboard holds text, the text itself is pinned instead.
    func pinClipboardImage() {
        if isSelecting || SnapzyAreaSelectionController.shared.isPresenting {
            cancelSelection()
        }
        if let pinClipboardShortcutOverride {
            pinClipboardShortcutOverride()
            return
        }
        if let pasted = SmartCaptureClipboard.image(from: .general) {
            pin(image: pasted.image, scaleFactor: pasted.scaleFactor)
            return
        }
        if let text = Self.clipboardText(from: .general), !text.isEmpty {
            pinClipboardText(text)
            return
        }
        onError(ScreenCaptureError.captureFailed(
            AppText.value("scClipboardImageUnavailable", language: language())
        ))
    }

    private static func clipboardText(from pasteboard: NSPasteboard) -> String? {
        pasteboard.string(forType: .string)
    }

    /// 把剪贴板文字直接贴到屏幕上（文字贴图）。
    func pinClipboardText(_ text: String) {
        guard let id = QuickAccessPinWindowManager.shared.showText(
            text,
            language: language(),
            onUserClose: { [weak self] closedID in
                self?.directPinWindowIDs.remove(closedID)
            }
        ) else { return }
        directPinWindowIDs.insert(id)
    }

    func presentInlineAnnotation(
        for image: CGImage,
        at screenRect: CGRect? = nil,
        initialTool: AreaSelectionAnnotationTool = .rectangle
    ) {
        let id = UUID()
        let controller = SmartAnnotationWindowController(
            image: image,
            language: language(),
            initialTool: initialTool.smartAnnotationTool,
            onComplete: { [weak self] annotated in
                guard let self else { return }
                self.inlineAnnotationControllers.removeValue(forKey: id)
                self.onCapture(annotated, .automatic, .area)
            },
            onClose: { [weak self] in
                self?.inlineAnnotationControllers.removeValue(forKey: id)
            },
            onQuickCopy: { [weak self] annotated in
                SmartCaptureClipboard.copy(
                    image: annotated,
                    to: self?.clipboardPasteboard ?? .general
                )
                self?.onQuickCopySave?(annotated)
            },
            onCopyAndClose: { [weak self] annotated in
                let copied = SmartCaptureClipboard.copy(
                    image: annotated,
                    to: self?.clipboardPasteboard ?? .general
                )
                if copied { self?.onQuickCopySave?(annotated) }
                return copied
            },
            onPin: { [weak self] annotated in
                self?.pin(image: annotated)
            },
            // The area-annotate editor has no source file of its own; Delete
            // means "discard this unsaved capture", which the window performs
            // by closing without calling onComplete.
            onDelete: {}
        )
        inlineAnnotationControllers[id] = controller
        controller.show(at: screenRect)
    }

    /// Presents the annotation editor for a QuickAccess card item (Snapzy flow).
    /// The card's "标注" action routes here through `AnnotateManager`.
    func presentQuickAccessAnnotation(for item: QuickAccessItem) {
        _ = QuickAccessManager.shared.presentAnnotationEditor(
            for: item,
            language: language()
        )
    }

    func showQuickAccess(
        image: CGImage,
        savedURL: URL? = nil,
        onSave: ((CGImage, URL?) -> Void)? = nil,
        onDelete: ((URL?) -> Void)? = nil
    ) {
        let id = UUID()
        let controller = SmartQuickAccessWindowController(
            image: image,
            language: language(),
            savedURL: savedURL,
            onPin: { [weak self] image in self?.pin(image: image) },
            onClose: { [weak self] in
                self?.removeQuickAccess(id: id)
            },
            onSave: onSave,
            onDelete: onDelete
        )
        controller.clipboardPasteboard = clipboardPasteboard
        quickAccessControllers[id] = controller
        let evictedID = quickAccessStack.insert(id)
        if let evictedID { closeQuickAccess(id: evictedID) }
        controller.show()
        layoutQuickAccessStack()
    }

    func showQuickAccess(mediaURL: URL, onDelete: (() -> Void)? = nil) {
        let id = UUID()
        let controller = SmartMediaQuickAccessWindowController(
            url: mediaURL,
            language: language(),
            onEdit: { [weak self] in
                self?.setQuickAccessCountdownPaused(id: id, paused: true)
                self?.openMediaEditor(url: mediaURL) {
                    self?.setQuickAccessCountdownPaused(id: id, paused: false)
                }
            },
            onDelete: onDelete,
            onClose: { [weak self] in
                self?.removeQuickAccess(id: id)
            }
        )
        mediaQuickAccessControllers[id] = controller
        let evictedID = quickAccessStack.insert(id)
        if let evictedID { closeQuickAccess(id: evictedID) }
        controller.show()
        layoutQuickAccessStack()
    }

    func openMediaEditor(url: URL, onClose: (() -> Void)? = nil) {
        let id = UUID()
        let controller = SmartMediaEditorWindowController(
            url: url,
            language: language(),
            onExport: { [weak self] exportedURL in
                self?.showQuickAccess(mediaURL: exportedURL)
            },
            onClose: { [weak self] in
                self?.mediaEditorControllers.removeValue(forKey: id)
                onClose?()
            }
        )
        mediaEditorControllers[id] = controller
        controller.show()
    }

    private func removeQuickAccess(id: UUID) {
        quickAccessStack.remove(id)
        quickAccessControllers.removeValue(forKey: id)
        mediaQuickAccessControllers.removeValue(forKey: id)
        layoutQuickAccessStack()
    }

    private func setQuickAccessCountdownPaused(id: UUID, paused: Bool) {
        quickAccessControllers[id]?.setCountdownPaused(paused)
        mediaQuickAccessControllers[id]?.setCountdownPaused(paused)
    }

    private func closeQuickAccess(id: UUID) {
        if let controller = quickAccessControllers[id] {
            controller.close()
        } else if let controller = mediaQuickAccessControllers[id] {
            controller.close()
        } else {
            quickAccessStack.remove(id)
        }
    }

    private func layoutQuickAccessStack() {
        let ids = quickAccessStack.ids
        for (index, id) in ids.enumerated() {
            if let controller = quickAccessControllers[id] {
                controller.updateStackPosition(index: index)
            } else if let controller = mediaQuickAccessControllers[id] {
                controller.updateStackPosition(index: index)
            }
        }
        // The newest card is visually on top. Bring older cards forward first
        // so a later card cannot accidentally cover the newest one.
        for id in ids.reversed() {
            quickAccessControllers[id]?.bringToFront()
            mediaQuickAccessControllers[id]?.bringToFront()
        }
    }

    private func updateTarget(at appKitPoint: CGPoint) {
        guard isSelecting,
              (selectionMode == .smartElement || selectionMode == .applicationWindow || selectionMode == .recordingApplication),
              manualSelectionStart == nil else { return }
        latestPointerLocation = appKitPoint
        lastTargetMoveAt = CFAbsoluteTimeGetCurrent()
        targetFollowUpDepth = 0
        pendingTargetFollowUp?.cancel()
        pendingTargetFollowUp = nil
        guard pendingTargetUpdate == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isSelecting, let point = self.latestPointerLocation else { return }
            self.pendingTargetUpdate = nil
            self.resolveTarget(at: point)
        }
        pendingTargetUpdate = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.elementTargetRefreshDelay,
            execute: work
        )
    }

    func handleShortcutEvent(id: UInt32) {
        if id == SmartCaptureCarbonHotKey.captureID {
            let now = CFAbsoluteTimeGetCurrent()
            if now - lastPrimaryShortcutHandledAt < 0.2 {
                lastPrimaryShortcutHandledAt = now
                return
            }
            lastPrimaryShortcutHandledAt = now
        }
        switch id {
        case SmartCaptureCarbonHotKey.cancelID:
            cancelSelection()
        case SmartCaptureCarbonHotKey.captureID:
            startSelection(mode: .smartElement)
        case SmartCaptureCarbonHotKey.areaID:
            startSelection(mode: .manualArea)
        case SmartCaptureCarbonHotKey.repeatAreaID:
            onRepeatLastArea()
        case SmartCaptureCarbonHotKey.delayedAreaID:
            onDelayedAreaCapture()
        case SmartCaptureCarbonHotKey.applicationWindowID:
            startSelection(mode: .applicationWindow)
        case SmartCaptureCarbonHotKey.fullscreenID:
            captureFullscreen()
        case SmartCaptureCarbonHotKey.activeWindowID:
            captureActiveWindow()
        case SmartCaptureCarbonHotKey.areaAnnotateID:
            startSelection(mode: .areaAnnotate)
        case SmartCaptureCarbonHotKey.ocrID:
            startSelection(mode: .ocr)
        case SmartCaptureCarbonHotKey.scrollingID:
            startSelection(mode: .scrolling)
        case SmartCaptureCarbonHotKey.objectCutoutID:
            startSelection(mode: .objectCutout)
        case SmartCaptureCarbonHotKey.pinID:
            pinClipboardImage()
        default:
            break
        }
    }

    func handleSelectionMouseMoved(atQuartzPoint point: CGPoint) {
        guard isSelecting else { return }
        guard let appKitPoint = SmartAXTargetQuery.appKitPoint(fromQuartzPoint: point) else {
            logSelectionCoordinateFailureIfNeeded()
            return
        }
        updateTarget(at: appKitPoint)
    }

    func handleSelectionMouseDown(atQuartzPoint point: CGPoint) {
        guard isSelecting, !selectionInteraction.isDragging else { return }
        guard let appKitPoint = SmartAXTargetQuery.appKitPoint(fromQuartzPoint: point) else {
            reportSelectionCoordinateFailure()
            cancelSelection()
            return
        }
        manualSelectionCoordinateFailure = false
        if selectionMode == .smartElement || selectionMode == .applicationWindow {
            pendingTargetUpdate?.cancel()
            pendingTargetUpdate = nil
            pendingTargetFollowUp?.cancel()
            pendingTargetFollowUp = nil
            resolveTarget(at: appKitPoint)
        }
        let target = selectionMode == .smartElement || selectionMode == .applicationWindow ? currentTarget : nil
        applySelectionAction(selectionInteraction.pointerDown(at: appKitPoint, target: target))
    }

    private func handleSelectionMouseDown(atAppKitPoint point: CGPoint) {
        guard isSelecting, !selectionInteraction.isDragging else { return }
        if selectionMode == .smartElement || selectionMode == .applicationWindow {
            pendingTargetUpdate?.cancel()
            pendingTargetUpdate = nil
            pendingTargetFollowUp?.cancel()
            pendingTargetFollowUp = nil
            resolveTarget(at: point)
        }
        let target = selectionMode == .smartElement || selectionMode == .applicationWindow ? currentTarget : nil
        applySelectionAction(selectionInteraction.pointerDown(at: point, target: target))
    }

    func handleSelectionMouseDragged(atQuartzPoint point: CGPoint) {
        guard isSelecting else { return }
        guard let appKitPoint = SmartAXTargetQuery.appKitPoint(fromQuartzPoint: point) else {
            logSelectionCoordinateFailureIfNeeded()
            if manualSelectionStart != nil {
                manualSelectionCoordinateFailure = true
            }
            return
        }
        applySelectionAction(selectionInteraction.pointerDragged(to: appKitPoint))
    }

    private func handleSelectionMouseDragged(atAppKitPoint point: CGPoint) {
        guard isSelecting else { return }
        applySelectionAction(selectionInteraction.pointerDragged(to: point))
    }

    func handleSelectionMouseUp(atQuartzPoint point: CGPoint) {
        guard isSelecting else { return }
        guard !manualSelectionCoordinateFailure else {
            reportSelectionCoordinateFailure()
            cancelSelection()
            return
        }
        guard let appKitPoint = SmartAXTargetQuery.appKitPoint(fromQuartzPoint: point) else {
            reportSelectionCoordinateFailure()
            cancelSelection()
            return
        }
        let action = selectionInteraction.pointerUp(at: appKitPoint)
        if action == .none, selectionMode == .smartElement {
            commit(at: appKitPoint)
        } else {
            applySelectionAction(action)
        }
    }

    private func handleSelectionMouseUp(atAppKitPoint point: CGPoint) {
        guard isSelecting else { return }
        let action = selectionInteraction.pointerUp(at: point)
        if action == .none, selectionMode == .smartElement {
            commit(at: point)
        } else {
            applySelectionAction(action)
        }
    }

    @discardableResult
    func handleSelectionKeyDown(keyCode: UInt16, modifiers: InputSourceShortcutModifiers = []) -> Bool {
        guard isSelecting else { return false }
        if keyCode == UInt16(kVK_ANSI_A),
           selectionMode == .recordingArea || selectionMode == .recordingApplication {
            return false
        }
        if keyCode == UInt16(kVK_ANSI_A),
           selectionMode != .manualArea,
           selectionMode != .applicationWindow {
            return false
        }
        let action = selectionInteraction.keyDown(keyCode: keyCode, modifiers: modifiers)
        applySelectionAction(action)
        return action != .none
    }

    @discardableResult
    func handleSelectionKeyUp(keyCode: UInt16) -> Bool {
        guard isSelecting else { return false }
        selectionInteraction.keyUp(keyCode: keyCode)
        return keyCode == UInt16(kVK_Space)
    }

    private func reportSelectionCoordinateFailure() {
        Self.logger.error("Selection pointer could not be mapped to a display")
        lastSelectionCoordinateFailureLogAt = CFAbsoluteTimeGetCurrent()
        onError(ScreenCaptureError.captureFailed(
            AppText.value("scCaptureCoordinateUnavailable", language: language())
        ))
    }

    private func logSelectionCoordinateFailureIfNeeded() {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastSelectionCoordinateFailureLogAt >= 1 else { return }
        lastSelectionCoordinateFailureLogAt = now
        Self.logger.error("Selection pointer could not be mapped to a display")
    }

    private func resolveTarget(at appKitPoint: CGPoint) {
        pendingTargetFollowUp?.cancel()
        pendingTargetFollowUp = nil
        let target: CGRect?
        switch selectionMode {
        case .smartElement:
            target = SmartAXTargetQuery.target(at: appKitPoint)
        case .applicationWindow, .recordingApplication:
            target = SmartAXTargetQuery.applicationWindowTarget(at: appKitPoint)
        default:
            target = nil
        }
        if target != currentTarget {
            targetFollowUpDepth = 0
            currentTarget = target
            for overlay in overlays { overlay.overlayView.targetFrame = target }
            return
        }
        // AX can initially return the outer container when the pointer moves
        // onto a new interior element. Re-query twice after a short pause so
        // lazy AX trees have a chance to surface the inner element, instead of
        // requiring the user to nudge the mouse again.
        guard let target, !target.isNull, targetFollowUpDepth < 2 else { return }
        let point = appKitPoint
        targetFollowUpDepth += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isSelecting else { return }
            self.pendingTargetFollowUp = nil
            self.resolveTarget(at: point)
        }
        pendingTargetFollowUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: work)
    }

    private func applySelectionAction(_ action: SmartCaptureSelectionAction) {
        switch action {
        case .none:
            updateOverlaySelection()
        case .selectionChanged(let rect):
            manualSelectionRect = rect.isEmpty ? nil : rect
            manualSelectionStart = selectionInteraction.dragStart
            if selectionInteraction.mode == .area {
                currentTarget = nil
            }
            updateOverlaySelection()
        case .commit(let rect):
            manualSelectionRect = nil
            manualSelectionStart = nil
            if selectionMode == .manualArea { onSelectionRect(rect) }
            guard let quartzPoint = SmartAXTargetQuery.quartzPoint(fromAppKitPoint: CGPoint(x: rect.midX, y: rect.midY)) else {
                reportSelectionCoordinateFailure()
                cancelSelection()
                return
            }
            finishCapture(rect: rect, quartzClickPoint: quartzPoint)
        case .cancel:
            cancelSelection()
        case .repeatLastArea:
            onRepeatLastArea()
        case .modeChanged(let mode):
            switch selectionMode {
            case .recordingArea, .recordingApplication:
                // Recording mode is selected in the pre-record controls. Do
                // not silently turn an area recording into a screenshot when
                // the user presses the shared `A` overlay key.
                return
            default:
                selectionMode = mode == .applicationWindow ? .applicationWindow : .manualArea
            }
            currentTarget = nil
            manualSelectionRect = nil
            manualSelectionStart = nil
            updateOverlaySelection()
            if selectionMode == .applicationWindow, let point = latestPointerLocation {
                resolveTarget(at: point)
            }
        }
    }

    private func updateOverlaySelection() {
        for overlay in overlays {
            overlay.overlayView.selectionRect = manualSelectionRect
            overlay.overlayView.targetFrame = manualSelectionRect == nil ? currentTarget : nil
        }
    }

    private func commit(at point: CGPoint) {
        let target: CGRect?
        switch selectionMode {
        case .applicationWindow, .recordingApplication:
            target = currentTarget.flatMap { $0.contains(point) ? $0 : nil }
                ?? SmartAXTargetQuery.applicationWindowTarget(at: point)
        default:
            target = currentTarget.flatMap { $0.contains(point) ? $0 : nil }
                ?? SmartAXTargetQuery.target(at: point)
        }
        guard let target else {
            Self.logger.error("Selection click had no capture target")
            return
        }
        guard let quartzPoint = SmartAXTargetQuery.quartzPoint(fromAppKitPoint: point) else {
            reportSelectionCoordinateFailure()
            cancelSelection()
            return
        }
        Self.logger.info("Committing smart capture target \(String(describing: target), privacy: .public)")
        finishCapture(rect: target, quartzClickPoint: quartzPoint)
    }

    private func finishCapture(rect: CGRect, quartzClickPoint: CGPoint) {
        guard !rect.isEmpty else {
            cancelSelection()
            return
        }
        let captureMode = selectionMode
        cancelSelection()
        if captureMode == .recordingArea || captureMode == .recordingApplication {
            onRecordingSelection(rect, captureMode)
            return
        }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            do {
                let image = try await SmartScreenImageCapture.capture(
                    appKitRect: rect,
                    quartzClickPoint: quartzClickPoint
                )
                guard let self else { return }
                if captureMode == .ocr {
                    self.onOCRCapture(image)
                } else if captureMode == .areaAnnotate {
                    self.onAreaAnnotateCapture(image, rect, .rectangle)
                } else if captureMode == .scrolling {
                    self.presentScrollingCapture(
                        initialImage: image,
                        for: rect,
                        quartzClickPoint: quartzClickPoint
                    )
                } else if captureMode == .objectCutout {
                    self.onObjectCutoutCapture(image)
                } else {
                    self.onCapture(image, .automatic, self.captureMode(for: captureMode))
                }
            } catch {
                self?.onError(error)
            }
        }
    }

    private func presentScrollingCapture(
        initialImage: CGImage,
        for rect: CGRect,
        quartzClickPoint: CGPoint
    ) {
        let id = UUID()
        let controller = SmartScrollingCaptureWindowController(
            initialImage: initialImage,
            rect: rect,
            quartzClickPoint: quartzClickPoint,
            language: language(),
            onComplete: { [weak self] image in
                guard let self else { return }
                self.scrollingControllers.removeValue(forKey: id)
                self.onScrollingCapture(image)
            },
            onClose: { [weak self] in
                self?.scrollingControllers.removeValue(forKey: id)
            }
        )
        scrollingControllers[id] = controller
        controller.show()
    }
}

private extension CGRect {
    var area: CGFloat { isNull || isEmpty ? 0 : width * height }
}

/// Coordinate conversion seam shared by screenshot and recording selection.
/// The AX/window resolver remains private; only this geometry helper is
/// exposed to the recording model.
enum SmartCaptureCoordinateConversion {
    static func quartzRect(fromAppKitRect rect: CGRect) -> CGRect? {
        SmartAXTargetQuery.quartzRect(fromAppKitRect: rect)
    }

    static func appKitRect(fromQuartzRect rect: CGRect) -> CGRect? {
        SmartAXTargetQuery.appKitRect(fromQuartzRect: rect)
    }
}

private enum SmartAXTargetQuery {
    private static let maximumDepth = 25

    static func target(at appKitPoint: CGPoint) -> CGRect? {
        guard let quartzPoint = quartzPoint(fromAppKitPoint: appKitPoint) else { return windowFrame(at: appKitPoint) }
        let system = AXUIElementCreateSystemWide()
        var rawElement: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(quartzPoint.x), Float(quartzPoint.y), &rawElement) == .success,
              let rawElement else { return windowFrame(at: appKitPoint) }
        let window = windowFrame(at: appKitPoint)
        var chain: [SmartCaptureElement] = []
        var current: AXUIElement? = rawElement
        var depth = 0
        while let element = current, depth < maximumDepth {
            if let candidate = snapshot(element) { chain.append(candidate) }
            var parentValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parentValue) == .success,
                  let parentValue,
                  CFGetTypeID(parentValue) == AXUIElementGetTypeID() else { break }
            current = unsafeDowncast(parentValue, to: AXUIElement.self)
            depth += 1
        }
        return SmartCaptureTargetResolver.resolve(elementChain: chain, windowFrame: window)
    }

    static func applicationWindowTarget(at appKitPoint: CGPoint) -> CGRect? {
        windowFrame(at: appKitPoint)?.integral
    }

    private static func snapshot(_ element: AXUIElement) -> SmartCaptureElement? {
        var roleValue: CFTypeRef?
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let role = roleValue as? String,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(),
              CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(positionValue, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeDowncast(sizeValue, to: AXValue.self), .cgSize, &size),
              let frame = appKitRect(fromQuartzRect: CGRect(origin: origin, size: size)) else { return nil }
        return SmartCaptureElement(role: role, frame: frame)
    }

    private static func windowFrame(at point: CGPoint) -> CGRect? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for entry in info {
            // The layer-0 guard is what keeps this off MacPilot's own capture chrome,
            // which is presented above normal windows; its regular windows are therefore
            // recognised like any other application's.
            guard let layer = entry[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDictionary = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                  let frame = appKitRect(fromQuartzRect: bounds), frame.contains(point),
                  frame.width >= 40, frame.height >= 40 else { continue }
            return frame.integral
        }
        return nil
    }

    static func quartzPoint(fromAppKitPoint point: CGPoint) -> CGPoint? {
        guard let mapping = DisplayMapping.best(forAppKitPoint: point) else { return nil }
        return PiPCoordinateSpace.quartzPoint(
            fromAppKit: point,
            quartzScreen: mapping.quartzFrame,
            appKitScreen: mapping.appKitFrame
        )
    }

    static func appKitPoint(fromQuartzPoint point: CGPoint) -> CGPoint? {
        guard let mapping = DisplayMapping.best(forQuartzPoint: point) else { return nil }
        return CGPoint(
            x: mapping.appKitFrame.minX + point.x - mapping.quartzFrame.minX,
            y: mapping.appKitFrame.maxY - (point.y - mapping.quartzFrame.minY)
        )
    }

    static func quartzRect(fromAppKitRect rect: CGRect) -> CGRect? {
        let points = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)
        ]
        let converted = points.compactMap { point -> CGPoint? in
            guard let mapping = DisplayMapping.best(forAppKitPoint: point) else { return nil }
            return CGPoint(
                x: mapping.quartzFrame.minX + point.x - mapping.appKitFrame.minX,
                y: mapping.quartzFrame.maxY - (point.y - mapping.appKitFrame.minY)
            )
        }
        guard converted.count == points.count else { return nil }
        return boundingRect(of: converted)
    }

    static func displayCount(intersectingAppKitRect rect: CGRect) -> Int {
        NSScreen.screens.reduce(into: 0) { count, screen in
            let intersection = screen.frame.intersection(rect)
            if intersection.width > 0, intersection.height > 0 { count += 1 }
        }
    }

    static func appKitRect(fromQuartzRect rect: CGRect) -> CGRect? {
        let points = [
            CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)
        ]
        let converted = points.compactMap { point -> CGPoint? in
            guard let mapping = DisplayMapping.best(forQuartzPoint: point) else { return nil }
            return CGPoint(
                x: mapping.appKitFrame.minX + point.x - mapping.quartzFrame.minX,
                y: mapping.appKitFrame.maxY - (point.y - mapping.quartzFrame.minY)
            )
        }
        guard converted.count == points.count else { return nil }
        return boundingRect(of: converted)
    }

    private static func boundingRect(of points: [CGPoint]) -> CGRect? {
        guard let first = points.first else { return nil }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for point in points.dropFirst() {
            minX = min(minX, point.x)
            maxX = max(maxX, point.x)
            minY = min(minY, point.y)
            maxY = max(maxY, point.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY).integral
    }

    private struct DisplayMapping {
        let quartzFrame: CGRect
        let appKitFrame: CGRect

        static func all() -> [Self] {
            NSScreen.screens.compactMap { screen in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
                return Self(
                    quartzFrame: CGDisplayBounds(CGDirectDisplayID(number.uint32Value)),
                    appKitFrame: screen.frame
                )
            }
        }

        static func best(forAppKitPoint point: CGPoint) -> Self? {
            all().min { distance(point, to: $0.appKitFrame) < distance(point, to: $1.appKitFrame) }
        }

        static func best(forQuartzPoint point: CGPoint) -> Self? {
            all().min { distance(point, to: $0.quartzFrame) < distance(point, to: $1.quartzFrame) }
        }

        private static func distance(_ point: CGPoint, to rect: CGRect) -> CGFloat {
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            return dx * dx + dy * dy
        }
    }
}

private final class SmartCaptureOverlayPanel: NSPanel {
    let overlayView: SmartCaptureOverlayView

    init(screenFrame: CGRect) {
        overlayView = SmartCaptureOverlayView(screenFrame: screenFrame)
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        sharingType = .none
        CaptureChromeWindowRegistry.shared.register(self, reason: "smart-capture-overlay")
        contentView = overlayView
        setFrame(screenFrame, display: false)
    }

    override var canBecomeKey: Bool { true }
}

private final class SmartCaptureOverlayView: NSView {
    var onMove: ((CGPoint) -> Void)?
    var onMouseDown: ((CGPoint) -> Void)?
    var onMouseDragged: ((CGPoint) -> Void)?
    var onMouseUp: ((CGPoint) -> Void)?
    var onCancel: (() -> Void)?
    var onKeyDown: ((UInt16, InputSourceShortcutModifiers) -> Void)?
    var onKeyUp: ((UInt16) -> Void)?
    var targetFrame: CGRect? { didSet { needsDisplay = true } }
    var selectionRect: CGRect? { didSet { needsDisplay = true } }
    private let screenFrame: CGRect
    private var trackingAreaReference: NSTrackingArea?

    init(screenFrame: CGRect) {
        self.screenFrame = screenFrame
        super.init(frame: CGRect(origin: .zero, size: screenFrame.size))
    }

    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaReference { removeTrackingArea(trackingAreaReference) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeAlways, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaReference = area
    }

    override func mouseMoved(with event: NSEvent) { onMove?(globalPoint(event)) }
    override func mouseDown(with event: NSEvent) { onMouseDown?(globalPoint(event)) }
    override func mouseDragged(with event: NSEvent) { onMouseDragged?(globalPoint(event)) }
    override func mouseUp(with event: NSEvent) { onMouseUp?(globalPoint(event)) }
    override func rightMouseDown(with event: NSEvent) { onCancel?() }
    override func keyDown(with event: NSEvent) {
        let keyCode = event.keyCode
        let modifiers = InputSourceShortcutModifiers(event.modifierFlags)
        if keyCode == UInt16(kVK_Escape) || keyCode == UInt16(kVK_Space) ||
            keyCode == UInt16(kVK_ANSI_A) || keyCode == UInt16(kVK_Return) ||
            keyCode == UInt16(kVK_ANSI_KeypadEnter) ||
            [UInt16(kVK_LeftArrow), UInt16(kVK_RightArrow), UInt16(kVK_UpArrow), UInt16(kVK_DownArrow)].contains(keyCode) {
            onKeyDown?(keyCode, modifiers)
        } else {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Space) {
            onKeyUp?(event.keyCode)
        } else {
            super.keyUp(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.25).setFill()
        bounds.fill()
        if let selectionRect, !selectionRect.isEmpty {
            let local = selectionRect.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
            NSGraphicsContext.current?.saveGraphicsState()
            NSColor.clear.setFill()
            local.fill(using: .copy)
            NSGraphicsContext.current?.restoreGraphicsState()
            let path = NSBezierPath(rect: local.insetBy(dx: -1, dy: -1))
            path.lineWidth = 2
            NSColor.white.setStroke()
            path.stroke()
            let label = "\(Int(selectionRect.width)) × \(Int(selectionRect.height))"
            label.draw(
                at: CGPoint(x: local.minX + 8, y: max(8, local.minY - 24)),
                withAttributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
                    .foregroundColor: NSColor.white,
                    .backgroundColor: NSColor.black.withAlphaComponent(0.65)
                ]
            )
            return
        }
        guard let targetFrame else { return }
        let local = targetFrame.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
        NSGraphicsContext.current?.saveGraphicsState()
        NSColor.clear.setFill()
        local.fill(using: .copy)
        NSGraphicsContext.current?.restoreGraphicsState()
        let path = NSBezierPath(roundedRect: local.insetBy(dx: -1, dy: -1), xRadius: 5, yRadius: 5)
        path.lineWidth = 3
        NSColor.systemBlue.setStroke()
        path.stroke()
        let label = "\(Int(targetFrame.width)) × \(Int(targetFrame.height))"
        label.draw(
            at: CGPoint(x: local.minX + 8, y: max(8, local.minY - 24)),
            withAttributes: [
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .medium),
                .foregroundColor: NSColor.white,
                .backgroundColor: NSColor.black.withAlphaComponent(0.65)
            ]
        )
    }

    private func globalPoint(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: screenFrame.minX + local.x, y: screenFrame.minY + local.y)
    }
}

/// How many pixels a scrolling capture may hold at once.
///
/// A frame count is not a budget: one Retina full-display frame is ~24 MB, so a
/// cap of 30 of them allows a ~700 MB peak, while a narrow chat column needs
/// those same 30 frames to do its job and costs well under 100 MB. The byte
/// budget is what protects the machine; the frame cap only keeps the strip
/// count sane for small selections.
enum SmartScrollingCaptureBudget {
    static let maximumBytes = 256 * 1_024 * 1_024
    static let maximumFrames = 30

    static func bytes(of image: CGImage) -> Int {
        image.width * image.height * 4
    }

    static func accepts(capturedBytes: Int, frameCount: Int, adding bytes: Int) -> Bool {
        frameCount < maximumFrames && capturedBytes + bytes <= maximumBytes
    }
}

/// The floating HUD leaves the selected page interactive while the session
/// serializes sampling and completion away from AppKit window lifetime.
@MainActor
private final class SmartScrollingCaptureWindowController: NSObject, NSWindowDelegate {
    private let rect: CGRect
    private let quartzClickPoint: CGPoint
    private let language: AppLanguage
    private let onComplete: (CGImage) -> Void
    private let onClose: () -> Void
    private var panel: NSPanel?
    private var scrollMonitor: Any?
    private var localScrollMonitor: Any?
    private var settleTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var previewPanel: NSPanel?
    private var regionPanel: NSPanel?
    private let frameSource = ScrollingCaptureFrameSource()
    private var latestFrame: ScrollingCaptureLiveFrame?
    private var lastScrollAt: TimeInterval = 0
    private var lastCommitAt: TimeInterval = 0
    private let initialImage: CGImage
    private lazy var session: ScrollingCaptureSession = makeSession()

    private func makeSession() -> ScrollingCaptureSession {
        ScrollingCaptureSession(initialImage: initialImage) { @MainActor [weak self] in
            guard let self, self.panel != nil else { throw CancellationError() }
            try Task.checkCancellation()
            if !self.session.isFinishing, let frame = self.latestFrame,
               ProcessInfo.processInfo.systemUptime - frame.capturedAt < 0.3 {
                return frame.image
            }
            // Keep the controls visible without including MacPilot's preview
            // in either a region stream or the multi-display still fallback.
            guard let image = try await SnapzyScreenCaptureManager.shared.captureAreaAsImage(
                rect: self.rect, excludeOwnApplication: true
            ) else { throw CancellationError() }
            return image
        }
    }

    init(
        initialImage: CGImage,
        rect: CGRect,
        quartzClickPoint: CGPoint,
        language: AppLanguage,
        onComplete: @escaping (CGImage) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.initialImage = initialImage
        self.rect = rect
        self.quartzClickPoint = quartzClickPoint
        self.language = language
        self.onComplete = onComplete
        self.onClose = onClose
    }

    func show() {
        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 460, height: 156),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = AppText.value("scScrollingTitle", language: language)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        self.panel = panel
        session.onChange = { [weak self] in self?.refreshContent() }
        session.onError = { [weak self] error in
            guard let self, self.panel != nil, !self.session.isFinishing else { return }
            self.showError(error.localizedDescription)
        }
        refreshContent()
        panel.setFrameOrigin(Self.panelOrigin(for: rect, size: panel.frame.size))
        panel.orderFrontRegardless()
        installScrollMonitors()
        showPreview()
        startupTask = Task { [weak self] in
            guard let self else { return }
            await self.session.preparePreview()
            guard self.panel != nil, !Task.isCancelled else { return }
            do {
                try await self.frameSource.start(
                    rect: self.rect,
                    pixelSize: CGSize(width: self.initialImage.width, height: self.initialImage.height),
                    onFrame: { [weak self] frame in self?.received(frame) },
                    onFailure: { [weak self] in self?.latestFrame = nil }
                )
                if self.panel == nil || Task.isCancelled { self.frameSource.stop() }
            } catch {
                // The existing still capture path remains available.
                self.latestFrame = nil
            }
        }
    }

    func close() {
        session.cancel()
        settleTask?.cancel()
        finishTask?.cancel()
        stopPreview()
        removeScrollMonitors()
        panel?.close()
    }

    func windowWillClose(_ notification: Notification) {
        session.cancel()
        settleTask?.cancel()
        finishTask?.cancel()
        stopPreview()
        removeScrollMonitors()
        panel?.contentView = nil
        panel = nil
        onClose()
    }

    private func refreshContent() {
        panel?.contentView = NSHostingView(rootView: SmartScrollingCaptureView(
            frameCount: session.acceptedFrameCount,
            reachedLimit: session.reachedLimit,
            needsSmallerScroll: session.needsSmallerScroll,
            isStitching: session.isFinishing,
            isCapturing: session.isCapturing,
            language: language,
            onSample: { [weak self] in self?.sampleNow() },
            onFinish: { [weak self] in self?.finish() },
            onCancel: { [weak self] in self?.close() }
        ))
        previewPanel?.contentView = NSHostingView(rootView: SmartScrollingCapturePreviewView(
            image: session.previewImage, outputHeight: session.outputHeight,
            statusKey: session.isFinishing ? "scScrollingStitching" : session.needsSmallerScroll ? "scScrollingPaused" : session.isCapturing ? "scScrollingSyncing" : "scScrollingCaptured",
            language: language
        ))
    }

    private func showPreview() {
        let border = NSPanel(contentRect: rect.insetBy(dx: -3, dy: -3),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        border.isReleasedWhenClosed = false
        border.backgroundColor = .clear
        border.isOpaque = false
        border.hasShadow = false
        border.ignoresMouseEvents = true
        border.level = .floating
        border.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        border.contentView = NSHostingView(rootView: Rectangle().strokeBorder(Color.accentColor, lineWidth: 2))
        border.orderFrontRegardless()
        regionPanel = border
        let screen = NSScreen.screens.first { $0.frame.intersects(rect) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? rect
        let size = CGSize(width: 244, height: min(460, max(160, visible.height - 24)))
        let preview = NSPanel(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        preview.isReleasedWhenClosed = false
        preview.isOpaque = false
        preview.backgroundColor = .clear
        preview.ignoresMouseEvents = true
        preview.level = .floating
        preview.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let preferredX = rect.maxX + size.width + 12 <= visible.maxX ? rect.maxX + 12 : rect.minX - size.width - 12
        preview.setFrameOrigin(CGPoint(
            x: min(max(visible.minX + 8, preferredX), visible.maxX - size.width - 8),
            y: min(max(visible.minY + 8, rect.maxY - size.height), visible.maxY - size.height - 8)
        ))
        previewPanel = preview
        refreshContent()
        preview.orderFrontRegardless()
    }

    private func stopPreview() {
        startupTask?.cancel()
        frameSource.stop()
        latestFrame = nil
        previewPanel?.close()
        previewPanel = nil
        regionPanel?.close()
        regionPanel = nil
    }

    private func received(_ frame: ScrollingCaptureLiveFrame) {
        guard panel != nil, !session.isClosed else { return }
        latestFrame = frame
        let now = ProcessInfo.processInfo.systemUptime
        guard !session.isFinishing, !session.reachedLimit,
              now - lastScrollAt < 0.28, now - lastCommitAt >= 0.09 else { return }
        lastCommitAt = now
        Task { [weak self] in await self?.session.sample() }
    }

    private func installScrollMonitors() {
        let mask: NSEvent.EventTypeMask = [.scrollWheel]
        scrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor [weak self] in self?.handleScroll(event) }
        }
        localScrollMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            Task { @MainActor [weak self] in self?.handleScroll(event) }
            return event
        }
    }

    private func removeScrollMonitors() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        if let localScrollMonitor { NSEvent.removeMonitor(localScrollMonitor) }
        scrollMonitor = nil
        localScrollMonitor = nil
    }

    private func handleScroll(_ event: NSEvent) {
        guard panel != nil, !session.isFinishing, !session.reachedLimit,
              rect.contains(NSEvent.mouseLocation),
              abs(event.scrollingDeltaY) > 0.1,
              abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) else { return }
        lastScrollAt = ProcessInfo.processInfo.systemUptime
        // Even events arriving during a snapshot must schedule a later sample.
        settleTask?.cancel()
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await self?.session.sample()
        }
    }

    private func sampleNow() {
        settleTask?.cancel()
        settleTask = Task { [weak self] in await self?.session.sample() }
    }

    private func finish() {
        guard finishTask == nil else { return }
        settleTask?.cancel()
        removeScrollMonitors()
        finishTask = Task { [weak self] in
            guard let self else { return }
            let image = await self.session.finish()
            guard !Task.isCancelled, !self.session.isClosed, self.panel != nil else { return }
            if let image {
                self.close()
                self.onComplete(image)
            } else {
                self.finishTask = nil
                self.installScrollMonitors()
                self.showError(AppText.value("scScrollingStitchFailed", language: self.language))
            }
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = AppText.value("scScrollingTitle", language: language)
        alert.informativeText = message
        alert.addButton(withTitle: AppText.value("scOK", language: language))
        if let panel { alert.beginSheetModal(for: panel) }
    }

    private static func panelOrigin(for selection: CGRect, size: CGSize) -> CGPoint {
        let screen = NSScreen.screens.first { $0.frame.intersects(selection) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let x = min(max(selection.midX - size.width / 2, visible.minX + 8), visible.maxX - size.width - 8)
        let preferredY = selection.maxY + size.height + 12 <= visible.maxY
            ? selection.maxY + 12 : selection.minY - size.height - 12
        let y = min(max(preferredY, visible.minY + 8), visible.maxY - size.height - 8)
        return CGPoint(x: x, y: y)
    }
}

private struct SmartScrollingCaptureView: View {
    let frameCount: Int
    let reachedLimit: Bool
    let needsSmallerScroll: Bool
    let isStitching: Bool
    let isCapturing: Bool
    let language: AppLanguage
    let onSample: () -> Void
    let onFinish: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Replacing the hint keeps the HUD the same height; the panel is
            // sized for one caption block.
            Text(AppText.value(reachedLimit ? "scScrollingLimit" : needsSmallerScroll ? "scScrollingRetry" : "scScrollingHint", language: language))
                .font(.caption)
                .foregroundStyle(reachedLimit || needsSmallerScroll ? AnyShapeStyle(Color.orange) : AnyShapeStyle(HierarchicalShapeStyle.secondary))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Label(AppText.value("scScrollingFrames", language: language, frameCount), systemImage: "square.stack.3d.up")
                Spacer()
                Button(AppText.value("scScrollingSample", language: language), action: onSample)
                    .disabled(isStitching || isCapturing || reachedLimit)
                Button(AppText.value("scCancel", language: language), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(
                    AppText.value(isStitching ? "scScrollingStitching" : "scDone", language: language),
                    action: onFinish
                )
                .macPilotProminentButtonStyle()
                .disabled(isStitching)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SmartScrollingCapturePreviewView: View {
    let image: CGImage?
    let outputHeight: Int
    let statusKey: String
    let language: AppLanguage

    var body: some View {
        SettingsCard {
            HStack {
                Text(AppText.value("scScrollingPreview", language: language)).font(.headline)
                Spacer()
                Text(AppText.value(statusKey, language: language)).font(.caption).foregroundStyle(.secondary)
            }
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit().frame(maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text(AppText.value("scScrollingHeight", language: language, outputHeight)).font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor
private enum SmartScreenImageCapture {
    static func capture(appKitRect: CGRect, quartzClickPoint: CGPoint) async throws -> CGImage {
        // The previous implementation rebuilt the ScreenCaptureKit and
        // multi-display crop flow locally.  Route every interactive region
        // capture through Snapzy's migrated manager instead: it freezes the
        // displays, then uses the upstream FrozenAreaCaptureSession crop and
        // composite algorithms.
        _ = quartzClickPoint
        guard let image = try await SnapzyScreenCaptureManager.shared.captureAreaAsImage(
            rect: appKitRect
        ) else {
            throw ScreenCaptureError.captureFailed(
                AppText.value("scCaptureOutsideDisplay", language: .system)
            )
        }
        return image
    }

}

struct SmartDisplaySnapshot: @unchecked Sendable {
    let image: CGImage
    let screenFrame: CGRect
}

enum SmartDisplaySnapshotCrop {
    static func crop(image: CGImage, screenFrame: CGRect, selection: CGRect) -> CGImage? {
        let rect = pixelCropRect(image: image, screenFrame: screenFrame, selection: selection)
        guard !rect.isEmpty else { return nil }
        return image.cropping(to: rect)
    }

    static func composite(snapshots: [SmartDisplaySnapshot], selection: CGRect) -> CGImage? {
        let visible = snapshots.compactMap { snapshot -> (SmartDisplaySnapshot, CGRect, CGFloat)? in
            let intersection = snapshot.screenFrame.intersection(selection)
            guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return nil }
            let scale = pixelScale(image: snapshot.image, frame: snapshot.screenFrame)
            return (snapshot, intersection, scale)
        }
        guard !visible.isEmpty else { return nil }
        let outputScale = visible.map(\.2).max() ?? 1
        let clippedSelection = visible.reduce(CGRect.null) { $0.union($1.1) }
        let outputWidth = max(1, Int((clippedSelection.width * outputScale).rounded()))
        let outputHeight = max(1, Int((clippedSelection.height * outputScale).rounded()))
        guard let context = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))
        for (snapshot, intersection, _) in visible {
            guard let cropped = crop(image: snapshot.image, screenFrame: snapshot.screenFrame, selection: intersection) else { continue }
            let destination = CGRect(
                x: (intersection.minX - clippedSelection.minX) * outputScale,
                y: (intersection.minY - clippedSelection.minY) * outputScale,
                width: intersection.width * outputScale,
                height: intersection.height * outputScale
            )
            context.interpolationQuality = .none
            context.draw(cropped, in: destination)
        }
        return context.makeImage()
    }

    static func pixelCropRect(image: CGImage, screenFrame: CGRect, selection: CGRect) -> CGRect {
        let scale = pixelScale(image: image, frame: screenFrame)
        let relative = selection.offsetBy(dx: -screenFrame.minX, dy: -screenFrame.minY)
        let bounds = CGRect(origin: .zero, size: screenFrame.size)
        let clipped = relative.intersection(bounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else { return .null }
        let flippedY = screenFrame.height - clipped.minY - clipped.height
        return CGRect(
            x: (clipped.minX * scale).rounded(.down),
            y: (flippedY * scale).rounded(.down),
            width: max(1, (clipped.width * scale).rounded(.up)),
            height: max(1, (clipped.height * scale).rounded(.up))
        ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
    }

    private static func pixelScale(image: CGImage, frame: CGRect) -> CGFloat {
        max(1, CGFloat(image.width) / max(frame.width, 1), CGFloat(image.height) / max(frame.height, 1))
    }
}

enum SmartDisplaySnapshotCapture {
    typealias CaptureFunction = @convention(c) (CGDirectDisplayID) -> CGImage?
    private static let captureFunction: CaptureFunction? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            RTLD_LAZY
        ), let symbol = dlsym(handle, "CGDisplayCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CaptureFunction.self)
    }()

    static func capture(displayID: CGDirectDisplayID) -> CGImage? {
        captureFunction?(displayID)
    }

    /// Scheduled full-display captures use CoreGraphics to avoid the long-lived
    /// ScreenCaptureKit Mach-message allocations. Re-embed the current cursor
    /// from AppKit when requested so the setting keeps its existing behavior.
    @MainActor
    static func capture(
        displayID: CGDirectDisplayID,
        on screen: NSScreen,
        showsCursor: Bool
    ) -> CGImage? {
        autoreleasepool {
            guard let image = capture(displayID: displayID) else { return nil }
            guard showsCursor else { return image }
            let pointer = NSEvent.mouseLocation
            guard screen.frame.contains(pointer) else { return image }

            let cursor = NSCursor.current
            let cursorImage = cursor.image
            var proposedRect = NSRect(origin: .zero, size: cursorImage.size)
            guard let cursorCGImage = cursorImage.cgImage(
                forProposedRect: &proposedRect,
                context: nil,
                hints: nil
            ) else { return image }

            let scaleX = CGFloat(image.width) / max(screen.frame.width, 1)
            let scaleY = CGFloat(image.height) / max(screen.frame.height, 1)
            guard scaleX.isFinite, scaleY.isFinite, scaleX > 0, scaleY > 0,
                  let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                      data: nil,
                      width: image.width,
                      height: image.height,
                      bitsPerComponent: 8,
                      bytesPerRow: 0,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return image }

            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let cursorSize = CGSize(
                width: cursorImage.size.width * scaleX,
                height: cursorImage.size.height * scaleY
            )
            let cursorOrigin = CGPoint(
                x: (pointer.x - screen.frame.minX) * scaleX - cursor.hotSpot.x * scaleX,
                y: (pointer.y - screen.frame.minY) * scaleY
                    - cursorSize.height
                    + cursor.hotSpot.y * scaleY
            )
            context.interpolationQuality = .none
            context.draw(
                cursorCGImage,
                in: CGRect(origin: cursorOrigin, size: cursorSize)
            )
            return context.makeImage() ?? image
        }
    }
}

enum SmartWindowSnapshotCapture {
    typealias CaptureFunction = @convention(c) (
        CGRect, CGWindowListOption, CGWindowID, CGWindowImageOption
    ) -> CGImage?

    private static let captureFunction: CaptureFunction? = {
        guard let handle = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            RTLD_LAZY
        ), let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        return unsafeBitCast(symbol, to: CaptureFunction.self)
    }()

    static func capture(windowID: CGWindowID) -> CGImage? {
        captureFunction?(.null, .optionIncludingWindow, windowID, [.bestResolution, .boundsIgnoreFraming])
    }

    static func frontmostWindowID(processID: pid_t) -> CGWindowID? {
        guard let info = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        let candidates: [(CGWindowID, CGFloat)] = info.compactMap { entry in
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                  ownerPID == processID,
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  layer == 0,
                  let windowID = entry[kCGWindowNumber as String] as? NSNumber,
                  let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds),
                  rect.width >= 80, rect.height >= 60 else { return nil }
            return (CGWindowID(windowID.uint32Value), rect.width * rect.height)
        }
        return candidates.max(by: { $0.1 < $1.1 })?.0
    }
}

/// The lightweight state machine behind the Quick Access card stack. Keeping
/// this separate from AppKit windows makes the eviction/order rules testable
/// without creating panels or requiring screen-capture permissions.
struct SmartQuickAccessStackState: Equatable, Sendable {
    static let maxVisibleItems = 5

    /// IDs are ordered newest-first, matching the z-order of the floating
    /// cards and the order in which captures appear to the user.
    private(set) var ids: [UUID] = []

    @discardableResult
    mutating func insert(_ id: UUID) -> UUID? {
        ids.removeAll { $0 == id }
        ids.insert(id, at: 0)
        guard ids.count > Self.maxVisibleItems else { return nil }
        return ids.removeLast()
    }

    mutating func remove(_ id: UUID) {
        ids.removeAll { $0 == id }
    }

    mutating func removeAll() {
        ids.removeAll(keepingCapacity: false)
    }
}

@MainActor
final class SmartQuickAccessWindowController: NSObject, NSWindowDelegate, ObservableObject {
    private static let autoDismissDelay: TimeInterval = 10

    private var image: CGImage
    private let language: AppLanguage
    private let savedURL: URL?
    private let onPin: (CGImage) -> Void
    private let onClose: () -> Void
    private let onSave: ((CGImage, URL?) -> Void)?
    private let onDelete: ((URL?) -> Void)?
    private var panel: NSPanel?
    private var annotationHostView: NSView?
    #if DEBUG
    private var annotationModelForTesting: SmartAnnotationModel?
    #endif
    /// Clipboard surface for the annotation editor's Copy & Close. Production
    /// uses the system pasteboard; tests can inject a named one.
    var clipboardPasteboard: NSPasteboard = .general
    private var countdownTimer: BackgroundTask?
    private var isHovered = false
    private var countdownPaused = false
    @Published private(set) var remainingTime = SmartQuickAccessWindowController.autoDismissDelay

    init(
        image: CGImage,
        language: AppLanguage,
        savedURL: URL?,
        onPin: @escaping (CGImage) -> Void,
        onClose: @escaping () -> Void,
        onSave: ((CGImage, URL?) -> Void)?,
        onDelete: ((URL?) -> Void)?
    ) {
        self.image = image
        self.language = language
        self.savedURL = savedURL
        self.onPin = onPin
        self.onClose = onClose
        self.onSave = onSave
        self.onDelete = onDelete
    }

    func show() {
        let maxSize = CGSize(width: 420, height: 320)
        let scale = min(1, maxSize.width / CGFloat(image.width), maxSize.height / CGFloat(image.height))
        let size = CGSize(
            width: max(260, CGFloat(image.width) * scale),
            height: max(190, CGFloat(image.height) * scale + 48)
        )
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = AppText.value("scQuickAccessTitle", language: language)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        installContent(in: panel)
        panel.center()
        panel.orderFrontRegardless()
        self.panel = panel
        startCountdown()
    }

    func close() {
        countdownTimer?.stop()
        countdownTimer = nil
        panel?.close()
        panel = nil
    }

    func updateStackPosition(index: Int) {
        guard let panel else { return }
        let visibleFrame = panel.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let offset = CGFloat(index) * 14
        let margin: CGFloat = 24
        let x = visibleFrame.maxX - panel.frame.width - margin - offset
        let y = visibleFrame.minY + margin + offset
        panel.setFrameOrigin(NSPoint(x: max(visibleFrame.minX + margin, x), y: max(visibleFrame.minY + margin, y)))
        panel.alphaValue = max(0.58, 1 - CGFloat(index) * 0.08)
    }

    func bringToFront() {
        panel?.orderFrontRegardless()
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
    }

    func setCountdownPaused(_ paused: Bool) {
        countdownPaused = paused
    }

    func windowWillClose(_ notification: Notification) {
        countdownTimer?.stop()
        countdownTimer = nil
        annotationHostView = nil
        panel?.contentView = nil
        panel = nil
        onClose()
    }

    private func installContent(in panel: NSPanel) {
        panel.contentView = NSHostingView(rootView: SmartQuickAccessView(
            controller: self,
            image: image,
            language: language,
            onCopy: { [weak self] in self?.copyImage() },
            onOCR: { [weak self] in self?.recognizeText() },
            onAnnotate: { [weak self] in self?.openAnnotation() },
            onPin: { [weak self] in self?.pinImage() },
            onReveal: savedURL.map { _ in { [weak self] in self?.revealSavedImage() } },
            onDelete: { [weak self] in self?.deleteCapture() },
            onClose: { [weak self] in self?.close() }
        ))
    }

    private func startCountdown() {
        countdownTimer?.stop()
        remainingTime = Self.autoDismissDelay
        countdownTimer = BackgroundTask.repeating(every: 0.1) { [weak self] in
            self?.advanceCountdown()
        }
    }

    private func advanceCountdown() {
        guard !isHovered, !countdownPaused else { return }
        remainingTime = max(0, remainingTime - 0.1)
        if remainingTime <= 0 { close() }
    }

    private func copyImage() {
        if let savedURL {
            SmartCaptureClipboard.copy(imageURL: savedURL)
        } else {
            SmartCaptureClipboard.copy(image: image)
        }
    }

    private func recognizeText() {
        Task { [weak self] in
            guard let self else { return }
            let text: String
            do {
                text = try await SmartOCRService.recognize(image: image)
            } catch {
                SmartCaptureToast.shared.showOCRFailed(error: error, language: language)
                return
            }
            guard !text.isEmpty else {
                SmartCaptureToast.shared.showOCRNoText(language: language)
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            SmartCaptureToast.shared.showOCRCopied(text: text, language: language)
        }
    }

    private func revealSavedImage() {
        guard let savedURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([savedURL])
    }

    private func deleteCapture() {
        let url = savedURL
        close()
        onDelete?(url)
    }

    private func pinImage() {
        let image = image
        close()
        onPin(image)
    }

    private func openAnnotation() {
        guard let panel else { return }
        setCountdownPaused(true)
        let originalImage = image
        let model = SmartAnnotationModel(initialTool: .rectangle)
        #if DEBUG
        annotationModelForTesting = model
        #endif
        let editor = NSHostingView(rootView: SmartAnnotationEditor(
            image: originalImage,
            language: language,
            model: model,
            embedded: true,
            onCancel: { [weak self] in
                self?.restoreAnnotationEditor()
            },
            onComplete: { [weak self] in
                guard let self,
                      let annotated = SmartAnnotationRenderer.render(
                          image: originalImage,
                          annotations: model.annotations,
                          styles: model.styledAnnotations.map(\.style)
                      ) else { return }
                self.image = annotated
                self.onSave?(annotated, self.savedURL)
                self.restoreAnnotationEditor()
            },
            onCopyAndClose: { [weak self] in
                self?.copyAndCloseAnnotation(image: originalImage, model: model)
            }
        ))
        annotationHostView = editor
        panel.contentView = editor
        panel.makeKeyAndOrderFront(nil)
    }

    /// Copy the final render and close only after the clipboard accepted it.
    /// The Quick Access card keeps the annotated image and its save callback
    /// still runs, so copying cannot strand the card on the pre-annotation
    /// bytes.
    private func copyAndCloseAnnotation(image: CGImage, model: SmartAnnotationModel) {
        guard let annotated = SmartAnnotationRenderer.render(
            image: image,
            annotations: model.annotations,
            styles: model.styledAnnotations.map(\.style)
        ) else {
            showAnnotationClipboardFailure()
            return
        }
        guard SmartCaptureClipboard.copy(image: annotated, to: clipboardPasteboard) else {
            showAnnotationClipboardFailure()
            return
        }
        self.image = annotated
        onSave?(annotated, savedURL)
        restoreAnnotationEditor()
    }

    private func showAnnotationClipboardFailure() {
        let error = NSError(
            domain: "MacPilot.Clipboard",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: AppText.value("qaClipboardFailed", language: language)]
        )
        SmartCaptureToast.shared.showFailure(error: error, language: language)
    }

    #if DEBUG
    func testOpenAnnotationEditor() {
        openAnnotation()
    }

    var testAnnotationModel: SmartAnnotationModel? { annotationModelForTesting }

    func testCopyAndCloseCurrentAnnotation() -> Bool {
        guard let model = annotationModelForTesting, annotationHostView != nil else { return false }
        copyAndCloseAnnotation(image: image, model: model)
        return annotationHostView == nil
    }
    #endif

    private func restoreAnnotationEditor() {
        annotationHostView = nil
        #if DEBUG
        annotationModelForTesting = nil
        #endif
        guard let panel else { return }
        installContent(in: panel)
        setCountdownPaused(false)
        panel.makeKeyAndOrderFront(nil)
    }
}

private struct SmartQuickAccessView: View {
    @ObservedObject var controller: SmartQuickAccessWindowController
    let image: CGImage
    let language: AppLanguage
    let onCopy: () -> Void
    let onOCR: () -> Void
    let onAnnotate: () -> Void
    let onPin: () -> Void
    let onReveal: (() -> Void)?
    let onDelete: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button(action: onCopy) { Label(AppText.value("scCopy", language: language), systemImage: "doc.on.doc") }
                Button(action: onOCR) { Label(AppText.value("scOCR", language: language), systemImage: "text.viewfinder") }
                Button(action: onAnnotate) { Label(AppText.value("scAnnotate", language: language), systemImage: "pencil.tip.crop.circle") }
                Button(action: onPin) { Label(AppText.value("scPin", language: language), systemImage: "pin") }
                if let onReveal {
                    Button(action: onReveal) { Label(AppText.value("scReveal", language: language), systemImage: "folder") }
                }
                Button(role: .destructive, action: onDelete) {
                    Label(AppText.value("scDelete", language: language), systemImage: "trash")
                }
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(AppText.value("scClose", language: language))
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10)
            .frame(height: 42)
            .background(.ultraThinMaterial)

            Image(decorative: image, scale: 1)
                .resizable()
                .scaledToFit()
                .background(Color.black.opacity(0.04))
        }
        .overlay(alignment: .bottomTrailing) {
            Text("\(Int(ceil(controller.remainingTime)))s")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(8)
        }
        .onHover { controller.setHovered($0) }
        .onTapGesture(count: 2, perform: onAnnotate)
    }
}

private struct SendableMediaThumbnail: @unchecked Sendable {
    let image: CGImage
}

@MainActor
private final class SmartMediaQuickAccessWindowController: NSObject, NSWindowDelegate, ObservableObject {
    private static let autoDismissDelay: TimeInterval = 10

    private let url: URL
    private let language: AppLanguage
    private let onEdit: () -> Void
    private let onDelete: (() -> Void)?
    private let onClose: () -> Void
    private var panel: NSPanel?
    private var countdownTimer: BackgroundTask?
    private var isHovered = false
    private var countdownPaused = false
    @Published private(set) var remainingTime = SmartMediaQuickAccessWindowController.autoDismissDelay

    init(
        url: URL,
        language: AppLanguage,
        onEdit: @escaping () -> Void,
        onDelete: (() -> Void)?,
        onClose: @escaping () -> Void
    ) {
        self.url = url
        self.language = language
        self.onEdit = onEdit
        self.onDelete = onDelete
        self.onClose = onClose
    }

    func show() {
        let panel = NSPanel(
            contentRect: CGRect(x: 0, y: 0, width: 460, height: 340),
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = AppText.value("scRecordingActions", language: language)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: SmartMediaQuickAccessView(
            controller: self,
            url: url,
            language: language,
            onCopy: { [weak self] in self?.copyMedia() },
            onOpen: { [weak self] in self?.openMedia() },
            onEdit: { [weak self] in self?.editMedia() },
            onReveal: { [weak self] in self?.revealMedia() },
            onDelete: onDelete.map { action in { [weak self] in self?.deleteMedia(with: action) } },
            onClose: { [weak self] in self?.close() }
        ))
        panel.center()
        panel.orderFrontRegardless()
        self.panel = panel
        startCountdown()
    }

    func close() {
        countdownTimer?.stop()
        countdownTimer = nil
        panel?.close()
        panel = nil
    }

    func updateStackPosition(index: Int) {
        guard let panel else { return }
        let visibleFrame = panel.screen?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let offset = CGFloat(index) * 14
        let margin: CGFloat = 24
        let x = visibleFrame.maxX - panel.frame.width - margin - offset
        let y = visibleFrame.minY + margin + offset
        panel.setFrameOrigin(NSPoint(x: max(visibleFrame.minX + margin, x), y: max(visibleFrame.minY + margin, y)))
        panel.alphaValue = max(0.58, 1 - CGFloat(index) * 0.08)
    }

    func bringToFront() {
        panel?.orderFrontRegardless()
    }

    func setHovered(_ hovered: Bool) {
        isHovered = hovered
    }

    func setCountdownPaused(_ paused: Bool) {
        countdownPaused = paused
    }

    func windowWillClose(_ notification: Notification) {
        countdownTimer?.stop()
        countdownTimer = nil
        panel?.contentView = nil
        panel = nil
        onClose()
    }

    private func startCountdown() {
        countdownTimer?.stop()
        remainingTime = Self.autoDismissDelay
        countdownTimer = BackgroundTask.repeating(every: 0.1) { [weak self] in
            self?.advanceCountdown()
        }
    }

    private func advanceCountdown() {
        guard !isHovered, !countdownPaused else { return }
        remainingTime = max(0, remainingTime - 0.1)
        if remainingTime <= 0 { close() }
    }

    private func copyMedia() {
        NSPasteboard.general.clearContents()
        _ = NSPasteboard.general.writeObjects([url as NSURL])
    }

    private func openMedia() {
        NSWorkspace.shared.open(url)
    }

    private func editMedia() {
        setCountdownPaused(true)
        onEdit()
    }

    private func revealMedia() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func deleteMedia(with action: () -> Void) {
        close()
        action()
    }
}

private struct SmartMediaQuickAccessView: View {
    @ObservedObject var controller: SmartMediaQuickAccessWindowController
    let url: URL
    let language: AppLanguage
    let onCopy: () -> Void
    let onOpen: () -> Void
    let onEdit: () -> Void
    let onReveal: () -> Void
    let onDelete: (() -> Void)?
    let onClose: () -> Void
    @State private var thumbnail: NSImage?

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFit()
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: url.pathExtension.lowercased() == "gif" ? "photo.on.rectangle" : "film")
                            .font(.system(size: 42))
                            .foregroundStyle(.secondary)
                        Text(url.lastPathComponent)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.black.opacity(0.06))

            HStack(spacing: 8) {
                Button(action: onCopy) { Label(AppText.value("scCopy", language: language), systemImage: "doc.on.doc") }
                Button(action: onOpen) { Label(AppText.value("scOpen", language: language), systemImage: "arrow.up.right.square") }
                Button(action: onEdit) { Label(AppText.value("scEditMedia", language: language), systemImage: "scissors") }
                Button(action: onReveal) { Label(AppText.value("scReveal", language: language), systemImage: "folder") }
                if let onDelete {
                    Button(role: .destructive, action: onDelete) {
                        Label(AppText.value("scDelete", language: language), systemImage: "trash")
                    }
                }
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help(AppText.value("scClose", language: language))
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 10)
            .frame(height: 42)
            .background(.ultraThinMaterial)
        }
        .task(id: url) {
            guard let loaded = await Self.loadThumbnail(from: url) else {
                thumbnail = nil
                return
            }
            thumbnail = NSImage(
                cgImage: loaded.image,
                size: NSSize(width: loaded.image.width, height: loaded.image.height)
            )
        }
        .overlay(alignment: .bottomTrailing) {
            Text("\(Int(ceil(controller.remainingTime)))s")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(8)
        }
        .onHover { controller.setHovered($0) }
    }

    private static func loadThumbnail(from url: URL) async -> SendableMediaThumbnail? {
        await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 900, height: 620)
            guard let image = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
            return SendableMediaThumbnail(image: image)
        }.value
    }
}

private enum SmartMediaEditingError: Error, Equatable {
    case unsupportedGIF
    case invalidRange
    case exporterUnavailable
    case exportFailed

    var messageKey: String {
        switch self {
        case .unsupportedGIF: return "scMediaGIFEditorHint"
        case .invalidRange: return "scMediaInvalidTrimRange"
        case .exporterUnavailable: return "scMediaExporterUnavailable"
        case .exportFailed: return "scMediaExportFailed"
        }
    }
}

/// AVFoundation's exporter is callback-based and is not annotated Sendable.
/// The export callback is invoked exactly once by AVFoundation, so keeping the
/// reference in this small unchecked wrapper lets Swift's continuation bridge
/// remain explicit without leaking the non-Sendable object through a task.
private final class SmartAssetExporterBox: @unchecked Sendable {
    let exporter: AVAssetExportSession

    init(_ exporter: AVAssetExportSession) {
        self.exporter = exporter
    }
}

@MainActor
private enum SmartMediaEditing {
    static func duration(of url: URL) async -> TimeInterval {
        let seconds = (try? await AVURLAsset(url: url).load(.duration))?.seconds ?? 0
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }

    static func trim(url: URL, start: TimeInterval, end: TimeInterval) async throws -> URL {
        guard url.pathExtension.lowercased() != "gif" else {
            throw SmartMediaEditingError.unsupportedGIF
        }
        guard end > start, end - start >= 0.25 else {
            throw SmartMediaEditingError.invalidRange
        }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        guard duration.isValid, duration.seconds > 0 else {
            throw SmartMediaEditingError.invalidRange
        }
        let clampedStart = max(0, min(start, duration.seconds))
        let clampedEnd = max(clampedStart, min(end, duration.seconds))
        guard clampedEnd - clampedStart >= 0.25 else {
            throw SmartMediaEditingError.invalidRange
        }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw SmartMediaEditingError.exporterUnavailable
        }
        let exporterBox = SmartAssetExporterBox(exporter)

        let fileExtension = url.pathExtension.lowercased() == "mp4" ? "mp4" : "mov"
        let base = url.deletingPathExtension().appendingPathExtension("trimmed")
        var outputURL = base.appendingPathExtension(fileExtension)
        var suffix = 2
        while FileManager.default.fileExists(atPath: outputURL.path) {
            outputURL = url.deletingPathExtension()
                .appendingPathExtension("trimmed-\(suffix)")
                .appendingPathExtension(fileExtension)
            suffix += 1
        }

        exporter.outputURL = outputURL
        exporter.outputFileType = fileExtension == "mp4" ? .mp4 : .mov
        exporter.shouldOptimizeForNetworkUse = true
        exporter.timeRange = CMTimeRange(
            start: CMTime(seconds: clampedStart, preferredTimescale: 600),
            duration: CMTime(seconds: clampedEnd - clampedStart, preferredTimescale: 600)
        )
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            exporterBox.exporter.exportAsynchronously {
                switch exporterBox.exporter.status {
                case .completed:
                    continuation.resume(returning: ())
                case .failed, .cancelled:
                    continuation.resume(throwing: SmartMediaEditingError.exportFailed)
                default:
                    continuation.resume(throwing: SmartMediaEditingError.exportFailed)
                }
            }
        }
        return outputURL
    }
}

@MainActor
private final class SmartMediaEditorWindowController: NSObject, NSWindowDelegate {
    private let url: URL
    private let language: AppLanguage
    private let onExport: (URL) -> Void
    private let onClose: () -> Void
    private var panel: NSPanel?

    init(
        url: URL,
        language: AppLanguage,
        onExport: @escaping (URL) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.url = url
        self.language = language
        self.onExport = onExport
        self.onClose = onClose
    }

    func show() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 560),
            styleMask: [.titled, .closable, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = AppText.value("scMediaEditor", language: language)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: SmartMediaEditorView(
            url: url,
            language: language,
            onExport: { [weak self] exportedURL in
                self?.onExport(exportedURL)
            },
            onClose: { [weak self] in self?.close() }
        ))
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }

    func close() {
        panel?.close()
        panel = nil
    }

    func windowWillClose(_ notification: Notification) {
        panel?.contentView = nil
        panel = nil
        onClose()
    }
}

private struct SmartMediaEditorView: View {
    let url: URL
    let language: AppLanguage
    let onExport: (URL) -> Void
    let onClose: () -> Void
    @State private var startSeconds: Double
    @State private var endSeconds: Double
    @State private var mediaDuration: Double = 0
    @State private var isExporting = false
    @State private var message: String?
    @State private var player: AVPlayer

    init(
        url: URL,
        language: AppLanguage,
        onExport: @escaping (URL) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.url = url
        self.language = language
        self.onExport = onExport
        self.onClose = onClose
        _startSeconds = State(initialValue: 0)
        _endSeconds = State(initialValue: 0)
        _player = State(initialValue: AVPlayer(url: url))
    }

    private var isGIF: Bool { url.pathExtension.lowercased() == "gif" }
    private var duration: Double { max(mediaDuration, 0.25) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(AppText.value("scMediaEditor", language: language))
                        .font(.title2.bold())
                    Text(url.lastPathComponent)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text(url.pathExtension.uppercased())
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.quaternary, in: Capsule())
            }

            if isGIF {
                VStack(spacing: 10) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text(AppText.value("scMediaGIFEditorHint", language: language))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 280)
                .background(Color.black.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            } else {
                VideoPlayer(player: player)
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .background(Color.black, in: RoundedRectangle(cornerRadius: 10))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(AppText.value("scMediaTrimStart", language: language))
                        Slider(value: $startSeconds, in: 0...max(0.25, duration), step: 0.05)
                        Text(formatTime(startSeconds))
                            .font(.system(.caption, design: .monospaced))
                    }
                    HStack {
                        Text(AppText.value("scMediaTrimEnd", language: language))
                        Slider(value: $endSeconds, in: 0...max(0.25, duration), step: 0.05)
                        Text(formatTime(endSeconds))
                            .font(.system(.caption, design: .monospaced))
                    }
                }
                .onChange(of: startSeconds) { _, value in
                    if value >= endSeconds { endSeconds = min(duration, value + 0.25) }
                }
                .onChange(of: endSeconds) { _, value in
                    if value <= startSeconds { startSeconds = max(0, value - 0.25) }
                }
            }

            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button(AppText.value("cancel", language: language), role: .cancel, action: onClose)
                Spacer()
                if !isGIF {
                    Button(
                        isExporting
                            ? AppText.value("scMediaExporting", language: language)
                            : AppText.value("scMediaExportTrim", language: language)
                    ) {
                        exportTrim()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isExporting || endSeconds <= startSeconds)
                }
            }
        }
        .padding(24)
        .frame(minWidth: 700, minHeight: 500)
        .onDisappear { player.pause() }
        .task {
            guard !isGIF else { return }
            let loadedDuration = await SmartMediaEditing.duration(of: url)
            mediaDuration = loadedDuration
            if endSeconds <= 0 {
                endSeconds = loadedDuration
            }
        }
    }

    private func exportTrim() {
        isExporting = true
        message = nil
        Task { @MainActor in
            do {
                let output = try await SmartMediaEditing.trim(
                    url: url,
                    start: startSeconds,
                    end: endSeconds
                )
                isExporting = false
                message = AppText.value("scMediaExported", language: language, arguments: [output.lastPathComponent])
                onExport(output)
                NSWorkspace.shared.open(output)
            } catch {
                isExporting = false
                let key = (error as? SmartMediaEditingError)?.messageKey ?? "scMediaExportFailed"
                message = AppText.value(key, language: language)
            }
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        String(format: "%02d:%05.2f", Int(seconds) / 60, seconds.truncatingRemainder(dividingBy: 60))
    }
}

/// Shared OCR entry point for the capture HUD and the unified pin window.
enum SmartOCRService {
    static func recognize(image: CGImage) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                try handler.perform([request])
                return (request.results ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n")
            }
        }.value
    }
}

enum SmartAnnotationTool: String, CaseIterable, Identifiable {
    case rectangle
    case filledRectangle
    case ellipse
    case arrow
    case line
    case blur
    case spotlight
    case counter
    case highlighter
    case pencil
    case text
    case watermark
    case eraser
    case crop

    var id: String { rawValue }

    /// SF Symbols used by the annotation tool picker. Keeping the symbol next
    /// to the tool definition makes it impossible for the picker and the
    /// renderer to drift apart when another tool is added.
    var systemImage: String {
        switch self {
        case .rectangle: return "rectangle"
        case .filledRectangle: return "rectangle.fill"
        case .ellipse: return "oval"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .blur: return "eye.slash"
        case .spotlight: return "viewfinder"
        case .counter: return "list.number"
        case .highlighter: return "highlighter"
        case .pencil: return "pencil"
        case .text: return "character.textbox"
        case .watermark: return "seal"
        case .eraser: return "eraser"
        case .crop: return "crop"
        }
    }

    var titleKey: String {
        switch self {
        case .rectangle: return "scAnnotationRectangle"
        case .filledRectangle: return "scAnnotationFilledRectangle"
        case .ellipse: return "scAnnotationEllipse"
        case .arrow: return "scAnnotationArrow"
        case .line: return "scAnnotationLine"
        case .blur: return "scAnnotationBlur"
        case .spotlight: return "scAnnotationSpotlight"
        case .counter: return "scAnnotationCounter"
        case .highlighter: return "scAnnotationHighlighter"
        case .pencil: return "scAnnotationPencil"
        case .text: return "scAnnotationText"
        case .watermark: return "scAnnotationWatermark"
        case .eraser: return "scAnnotationEraser"
        case .crop: return "scAnnotationCrop"
        }
    }

    func title(language: AppLanguage) -> String {
        AppText.value(titleKey, language: language)
    }
}

/// One source of truth for the annotation tool letter shortcuts.
///
/// The inline HUD receives raw key codes from its non-activating panel, while
/// the editor's tool buttons expose the same names. Keeping key codes and
/// characters in one table means a tool cannot gain a button without gaining
/// the matching shortcut. Plain letters are deliberately local to the capture
/// surfaces: the global capture shortcuts remain Carbon-registered and
/// modifier-based.
@MainActor
enum SmartAnnotationToolShortcuts {
    static let defaults: [SmartAnnotationTool: Character] = [
        .rectangle: "r",
        .filledRectangle: "f",
        .ellipse: "o",
        .arrow: "a",
        .line: "l",
        .pencil: "p",
        .highlighter: "h",
        .text: "t",
        .watermark: "w",
        .counter: "n",
        .blur: "b",
        .spotlight: "s",
        .eraser: "e",
    ]

    /// Persisted disable list. This is the configuration source for turning a
    /// conflicting local key off without deleting the tool button.
    private static let disabledToolsKey = "MacPilot.annotationToolShortcuts.disabled"

    static var disabledTools: Set<SmartAnnotationTool> {
        get {
            let raw = UserDefaults.standard.stringArray(forKey: disabledToolsKey) ?? []
            return Set(raw.compactMap { SmartAnnotationTool(rawValue: $0) })
        }
        set {
            UserDefaults.standard.set(
                newValue.map(\.rawValue).sorted(),
                forKey: disabledToolsKey
            )
        }
    }

    static func tool(for character: Character) -> SmartAnnotationTool? {
        guard let lowered = character.lowercased().first else { return nil }
        return defaults.first { $0.value == lowered && !disabledTools.contains($0.key) }?.key
    }

    static func tool(forKeyCode keyCode: UInt16) -> SmartAnnotationTool? {
        guard let character = keyCodeCharacters[keyCode] else { return nil }
        return tool(for: character)
    }

    /// ANSI key codes for the letters above. `NSEvent.charactersIgnoringModifiers`
    /// would be the alternative, but the selection panel hands the router a
    /// keyCode and tests exercise the same table.
    private static let keyCodeCharacters: [UInt16: Character] = [
        15: "r", // R
        3: "f",  // F
        31: "o", // O
        0: "a",  // A
        37: "l", // L
        35: "p", // P
        4: "h",  // H
        17: "t", // T
        13: "w", // W
        45: "n", // N
        11: "b", // B
        1: "s",  // S
        14: "e", // E
    ]
}

extension AreaSelectionAnnotationTool {
    var smartAnnotationTool: SmartAnnotationTool {
        switch self {
        case .rectangle: return .rectangle
        case .filledRectangle: return .filledRectangle
        case .ellipse: return .ellipse
        case .arrow: return .arrow
        case .line: return .line
        case .pencil: return .pencil
        case .highlighter: return .highlighter
        case .text: return .text
        case .watermark: return .watermark
        case .counter: return .counter
        case .blur: return .blur
        case .spotlight: return .spotlight
        case .eraser: return .eraser
        case .crop: return .crop
        }
    }
}

struct SmartAnnotationColor: Equatable, Hashable, Sendable {
    var red: Double
    var green: Double
    var blue: Double

    init(red: Double, green: Double, blue: Double) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
    }

    init(_ color: NSColor) {
        let rgb = color.usingColorSpace(.deviceRGB) ?? NSColor.systemRed
        self.init(
            red: Double(rgb.redComponent),
            green: Double(rgb.greenComponent),
            blue: Double(rgb.blueComponent)
        )
    }

    var nsColor: NSColor {
        NSColor(
            calibratedRed: CGFloat(red),
            green: CGFloat(green),
            blue: CGFloat(blue),
            alpha: 1
        )
    }

    var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue)
    }

    static let red = Self(red: 0.95, green: 0.16, blue: 0.18)
    static let orange = Self(red: 0.96, green: 0.49, blue: 0.08)
    static let yellow = Self(red: 0.98, green: 0.79, blue: 0.08)
    static let green = Self(red: 0.18, green: 0.72, blue: 0.38)
    static let blue = Self(red: 0.16, green: 0.42, blue: 0.95)
    static let purple = Self(red: 0.58, green: 0.32, blue: 0.91)
    static let white = Self(red: 1, green: 1, blue: 1)
    static let black = Self(red: 0, green: 0, blue: 0)

    static let presets: [Self] = [
        .red, .orange, .yellow, .green, .blue, .purple, .white, .black
    ]
}

enum SmartAnnotationLineStyle: String, CaseIterable, Identifiable, Hashable, Sendable {
    case solid
    case dashed
    case dotted

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .solid: return "scAnnotationLineSolid"
        case .dashed: return "scAnnotationLineDashed"
        case .dotted: return "scAnnotationLineDotted"
        }
    }

    func title(language: AppLanguage) -> String {
        AppText.value(titleKey, language: language)
    }
}

struct SmartAnnotationStyle: Equatable, Sendable {
    var lineWidth: CGFloat
    var opacity: CGFloat
    var color: SmartAnnotationColor
    var fillEnabled: Bool
    var lineStyle: SmartAnnotationLineStyle
    /// Text-only scale. The inline text editor can be resized after the click;
    /// that resize must survive into the rendered pixels and Undo snapshots.
    var textScale: CGFloat

    init(
        lineWidth: CGFloat = 3,
        opacity: CGFloat = 1,
        color: SmartAnnotationColor = .red,
        fillEnabled: Bool = false,
        lineStyle: SmartAnnotationLineStyle = .solid,
        textScale: CGFloat = 1
    ) {
        self.lineWidth = min(48, max(1, lineWidth))
        self.opacity = min(1, max(0.05, opacity))
        self.color = color
        self.fillEnabled = fillEnabled
        self.lineStyle = lineStyle
        self.textScale = min(4, max(0.25, textScale))
    }

    static func `default`(for tool: SmartAnnotationTool) -> Self {
        switch tool {
        case .highlighter:
            return Self(lineWidth: 14, opacity: 0.45, color: .red)
        case .watermark:
            // A watermark is deliberately a faint, large diagonal mark, not
            // another opaque text label. This matches Snapzy's watermark
            // defaults (white, 0.22 opacity) and keeps it visually distinct
            // from the text tool even on light screenshots.
            return Self(lineWidth: 3, opacity: 0.22, color: .white)
        case .filledRectangle:
            return Self(fillEnabled: true)
        default:
            return Self()
        }
    }
}

enum SmartAnnotation: Equatable {
    case rectangle(CGRect)
    case filledRectangle(CGRect)
    case ellipse(CGRect)
    case arrow(CGPoint, CGPoint)
    case line(CGPoint, CGPoint)
    case blur(CGRect)
    case spotlight(CGRect)
    case counter(Int, CGPoint)
    case highlighter(CGPoint, CGPoint)
    case pencil([CGPoint])
    case text(String, CGPoint)
    /// Watermark glyphs live inside a normalized region, not at a text
    /// insertion point: the mark is centered, faint and tilted inside that
    /// band, so it cannot be mistaken for the plain text tool.
    case watermark(String, CGRect)
    case crop(CGRect)
}

struct SmartAnnotationRenderItem: Equatable {
    let annotation: SmartAnnotation
    let style: SmartAnnotationStyle
}

enum SmartAnnotationResizeHandle: String, CaseIterable, Equatable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left

    var changesLeftEdge: Bool {
        switch self {
        case .topLeft, .left, .bottomLeft: return true
        default: return false
        }
    }

    var changesRightEdge: Bool {
        switch self {
        case .topRight, .right, .bottomRight: return true
        default: return false
        }
    }

    var changesTopEdge: Bool {
        switch self {
        case .topLeft, .top, .topRight: return true
        default: return false
        }
    }

    var changesBottomEdge: Bool {
        switch self {
        case .bottomLeft, .bottom, .bottomRight: return true
        default: return false
        }
    }
}

extension SmartAnnotation {
    var tool: SmartAnnotationTool {
        switch self {
        case .rectangle: return .rectangle
        case .filledRectangle: return .filledRectangle
        case .ellipse: return .ellipse
        case .arrow: return .arrow
        case .line: return .line
        case .blur: return .blur
        case .spotlight: return .spotlight
        case .counter: return .counter
        case .highlighter: return .highlighter
        case .pencil: return .pencil
        case .text: return .text
        case .watermark: return .watermark
        case .crop: return .crop
        }
    }

    /// Returns the normalized bounds used by the in-place editor.  Keeping
    /// every object in one coordinate space makes selection, movement, resize
    /// handles, preview rendering, and final export agree on the same pixels.
    var normalizedBounds: CGRect {
        switch self {
        case .rectangle(let value), .filledRectangle(let value), .ellipse(let value),
             .blur(let value), .spotlight(let value), .crop(let value):
            return value.standardized
        case .arrow(let start, let end), .line(let start, let end), .highlighter(let start, let end):
            return CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            ).standardized
        case .counter(_, let point):
            let radius: CGFloat = 0.035
            return CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        case .text(_, let point):
            return CGRect(x: point.x, y: point.y, width: 0.24, height: 0.1)
        case .watermark(_, let bounds):
            return bounds.standardized
        case .pencil(let points):
            guard let first = points.first else { return .zero }
            let result = points.dropFirst().reduce(
                CGRect(origin: first, size: .zero)
            ) { current, point in
                current.union(CGRect(origin: point, size: .zero))
            }
            return result.insetBy(dx: -0.012, dy: -0.012).standardized
        }
    }

    func hitTest(_ point: CGPoint, tolerance: CGFloat = 0.018) -> Bool {
        switch self {
        case .arrow(let start, let end), .line(let start, let end):
            return Self.distance(from: point, to: start, end: end) <= tolerance
        case .pencil(let points):
            return zip(points, points.dropFirst()).contains {
                Self.distance(from: point, to: $0, end: $1) <= tolerance
            }
        case .counter(_, let center):
            return hypot(point.x - center.x, point.y - center.y) <= 0.05 + tolerance
        default:
            return normalizedBounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
    }

    func translated(by delta: CGPoint) -> Self {
        func move(_ point: CGPoint) -> CGPoint {
            CGPoint(x: point.x + delta.x, y: point.y + delta.y)
        }
        switch self {
        case .rectangle(let value): return .rectangle(value.offsetBy(dx: delta.x, dy: delta.y))
        case .filledRectangle(let value): return .filledRectangle(value.offsetBy(dx: delta.x, dy: delta.y))
        case .ellipse(let value): return .ellipse(value.offsetBy(dx: delta.x, dy: delta.y))
        case .arrow(let start, let end): return .arrow(move(start), move(end))
        case .line(let start, let end): return .line(move(start), move(end))
        case .blur(let value): return .blur(value.offsetBy(dx: delta.x, dy: delta.y))
        case .spotlight(let value): return .spotlight(value.offsetBy(dx: delta.x, dy: delta.y))
        case .counter(let value, let point): return .counter(value, move(point))
        case .highlighter(let start, let end): return .highlighter(move(start), move(end))
        case .pencil(let points): return .pencil(points.map(move))
        case .text(let text, let point): return .text(text, move(point))
        case .watermark(let text, let bounds):
            return .watermark(text, bounds.offsetBy(dx: delta.x, dy: delta.y))
        case .crop(let value): return .crop(value.offsetBy(dx: delta.x, dy: delta.y))
        }
    }

    func resized(from sourceBounds: CGRect, to targetBounds: CGRect) -> Self {
        let source = sourceBounds.standardized
        let target = targetBounds.standardized
        func map(_ point: CGPoint) -> CGPoint {
            let x = source.width > 0
                ? (point.x - source.minX) / source.width
                : 0.5
            let y = source.height > 0
                ? (point.y - source.minY) / source.height
                : 0.5
            return CGPoint(
                x: target.minX + x * target.width,
                y: target.minY + y * target.height
            )
        }
        switch self {
        case .rectangle: return .rectangle(target)
        case .filledRectangle: return .filledRectangle(target)
        case .ellipse: return .ellipse(target)
        case .blur: return .blur(target)
        case .spotlight: return .spotlight(target)
        case .crop: return .crop(target)
        case .arrow(let start, let end): return .arrow(map(start), map(end))
        case .line(let start, let end): return .line(map(start), map(end))
        case .counter(let value, let point): return .counter(value, map(point))
        case .highlighter(let start, let end): return .highlighter(map(start), map(end))
        case .pencil(let points): return .pencil(points.map(map))
        case .text(let text, let point): return .text(text, map(point))
        case .watermark(let text, _): return .watermark(text, target)
        }
    }

    private static func distance(from point: CGPoint, to start: CGPoint, end: CGPoint) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else {
            return hypot(point.x - start.x, point.y - start.y)
        }
        let projection = max(0, min(1, ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared))
        let closest = CGPoint(x: start.x + projection * dx, y: start.y + projection * dy)
        return hypot(point.x - closest.x, point.y - closest.y)
    }
}

@MainActor
final class SmartAnnotationModel: ObservableObject {
    @Published var tool: SmartAnnotationTool = .rectangle
    @Published private(set) var annotations: [SmartAnnotation] = []
    /// Undo/Redo availability is owned by the history stacks, never by
    /// `annotations.count`: erasing the last object still leaves a snapshot to
    /// restore, and that state must keep Undo enabled.
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    @Published private(set) var currentStyle = SmartAnnotationStyle.default(for: .rectangle)
    @Published private(set) var selectedIndex: Int?
    private var annotationStyles: [SmartAnnotationStyle] = []
    private var stylesByTool: [SmartAnnotationTool: SmartAnnotationStyle] = [:]
    private struct Document: Equatable {
        let annotations: [SmartAnnotation]
        let styles: [SmartAnnotationStyle]
        /// Per-tool defaults are user-visible state too: they decide the
        /// property row (and the style of the next shape) after an undo. A
        /// snapshot without them restored the annotation but left the colour
        /// well and future strokes on the discarded value.
        let stylesByTool: [SmartAnnotationTool: SmartAnnotationStyle]
        let nextCounter: Int
    }
    private var undoDocuments: [Document] = []
    private var redoDocuments: [Document] = []
    private var activeMutationDocument: Document?
    /// A continuous style edit (slider drag, colour well scrub) collapses into
    /// one history step: the first change of a streak records the snapshot and
    /// every follow-up with the same key is merged into it. `endStyleEditing()`
    /// closes the streak when the control is released.
    private struct StyleStreak: Equatable {
        let tool: SmartAnnotationTool
        let selectedIndex: Int?
        let field: StyleField
    }
    private enum StyleField: String {
        case lineWidth, opacity, color, fill, lineStyle
    }
    private var activeStyleStreak: StyleStreak?
    private(set) var nextCounter = 1
    /// 各工具最近一次使用的线宽；跨标注会话记忆，下次标注沿用调整后的粗细。
    private static var rememberedLineWidths: [SmartAnnotationTool: CGFloat] = [:]

    init(initialTool: SmartAnnotationTool = .rectangle) {
        tool = initialTool
        stylesByTool = Dictionary(uniqueKeysWithValues: SmartAnnotationTool.allCases.map { tool in
            var style = SmartAnnotationStyle.default(for: tool)
            if let remembered = Self.rememberedLineWidths[tool] {
                style.lineWidth = remembered
            }
            return (tool, style)
        })
        currentStyle = stylesByTool[initialTool] ?? .default(for: initialTool)
    }

    var styledAnnotations: [SmartAnnotationRenderItem] {
        annotations.enumerated().map { index, annotation in
            SmartAnnotationRenderItem(
                annotation: annotation,
                style: annotationStyles.indices.contains(index)
                    ? annotationStyles[index]
                    : SmartAnnotationStyle.default(for: annotation.tool)
            )
        }
    }

    func style(at index: Int) -> SmartAnnotationStyle {
        guard annotations.indices.contains(index) else { return .default(for: tool) }
        guard annotationStyles.indices.contains(index) else {
            return .default(for: annotations[index].tool)
        }
        return annotationStyles[index]
    }

    func selectTool(_ tool: SmartAnnotationTool) {
        self.tool = tool
        selectedIndex = nil
        currentStyle = stylesByTool[tool] ?? .default(for: tool)
    }

    func selectAnnotation(_ index: Int?) {
        guard let index, annotations.indices.contains(index) else {
            selectedIndex = nil
            currentStyle = stylesByTool[tool] ?? .default(for: tool)
            return
        }
        selectedIndex = index
        tool = annotations[index].tool
        currentStyle = style(at: index)
    }

    @discardableResult
    func selectAnnotation(at point: CGPoint, tolerance: CGFloat = 0.018) -> Int? {
        let index = annotations.indices.reversed().first {
            annotations[$0].hitTest(point, tolerance: tolerance)
        }
        selectAnnotation(index)
        return index
    }

    func beginEditing(at index: Int) {
        guard annotations.indices.contains(index) else { return }
        selectAnnotation(index)
        if activeMutationDocument == nil {
            activeMutationDocument = document
        }
    }

    func updateAnnotation(at index: Int, to annotation: SmartAnnotation) {
        guard annotations.indices.contains(index) else { return }
        if activeMutationDocument == nil {
            activeMutationDocument = document
        }
        annotations[index] = annotation
    }

    func endEditing() {
        commitActiveMutation()
    }

    func cancelEditing() {
        guard let activeMutationDocument else { return }
        apply(activeMutationDocument)
        self.activeMutationDocument = nil
    }

    func adjustLineWidth(by delta: CGFloat) {
        updateCurrentStyle(.lineWidth) { style in
            style.lineWidth = min(48, max(1, style.lineWidth + delta))
        }
        rememberLineWidth()
    }

    func setLineWidth(_ value: CGFloat) {
        updateCurrentStyle(.lineWidth) { style in
            style.lineWidth = min(48, max(1, value))
        }
        rememberLineWidth()
    }

    private func rememberLineWidth() {
        Self.rememberedLineWidths[tool] = currentStyle.lineWidth
    }

    func adjustOpacity(by delta: CGFloat) {
        updateCurrentStyle(.opacity) { style in
            style.opacity = min(1, max(0.05, style.opacity + delta))
        }
    }

    func setOpacity(_ value: CGFloat) {
        updateCurrentStyle(.opacity) { style in
            style.opacity = min(1, max(0.05, value))
        }
    }

    func setColor(_ color: SmartAnnotationColor) {
        updateCurrentStyle(.color) { style in
            style.color = color
        }
    }

    func setFillEnabled(_ enabled: Bool) {
        updateCurrentStyle(.fill) { style in
            style.fillEnabled = enabled
        }
    }

    func setLineStyle(_ lineStyle: SmartAnnotationLineStyle) {
        updateCurrentStyle(.lineStyle) { style in
            style.lineStyle = lineStyle
        }
    }

    func append(
        _ annotation: SmartAnnotation,
        style: SmartAnnotationStyle? = nil
    ) {
        commitActiveMutation()
        recordUndoPoint()
        annotations.append(annotation)
        annotationStyles.append(style ?? currentStyle)
        if case .counter = annotation { nextCounter += 1 }
        selectedIndex = annotations.indices.last
        currentStyle = annotationStyles.last ?? currentStyle
        updateHistoryAvailability()
    }

    func undo() {
        commitActiveMutation()
        endStyleEditing()
        guard let previous = undoDocuments.popLast() else { return }
        redoDocuments.append(document)
        apply(previous)
        updateHistoryAvailability()
    }

    func redo() {
        commitActiveMutation()
        endStyleEditing()
        guard let next = redoDocuments.popLast() else { return }
        undoDocuments.append(document)
        apply(next)
        updateHistoryAvailability()
    }

    func removeAll() {
        commitActiveMutation()
        guard !annotations.isEmpty else { return }
        recordUndoPoint()
        annotations.removeAll(keepingCapacity: true)
        annotationStyles.removeAll(keepingCapacity: true)
        selectedIndex = nil
        nextCounter = 1
        updateHistoryAvailability()
    }

    /// Eraser support: deletes the annotation at `index` as a single undoable
    /// step. Removing a counter renumbers the remaining steps in draw order
    /// (iShot's 序号重排) so the labels never show gaps, and the next drawn
    /// counter continues after the last remaining one.
    func removeAnnotation(at index: Int) {
        guard annotations.indices.contains(index) else { return }
        commitActiveMutation()
        recordUndoPoint()
        let wasCounter: Bool
        if case .counter = annotations[index] { wasCounter = true } else { wasCounter = false }
        annotations.remove(at: index)
        if annotationStyles.indices.contains(index) {
            annotationStyles.remove(at: index)
        }
        if wasCounter {
            var counterValue = 1
            for annotationIndex in annotations.indices {
                if case .counter(_, let point) = annotations[annotationIndex] {
                    annotations[annotationIndex] = .counter(counterValue, point)
                    counterValue += 1
                }
            }
            nextCounter = counterValue
        }
        if selectedIndex == index {
            selectedIndex = nil
        }
        updateHistoryAvailability()
    }

    /// Every user-visible style change is an undo transaction. Consecutive
    /// changes with the same (tool, target, field) key — a slider drag or a
    /// colour-well scrub — merge into the first snapshot so dragging is one
    /// step, not one step per frame.
    private func updateCurrentStyle(_ field: StyleField, _ update: (inout SmartAnnotationStyle) -> Void) {
        var updated = currentStyle
        update(&updated)
        // Clicking the already-selected colour (or a slider settling on its
        // current value) is not an edit; recording it would add an Undo step
        // that visibly does nothing.
        guard updated != currentStyle else { return }

        let key = StyleStreak(tool: tool, selectedIndex: selectedIndex, field: field)
        if activeStyleStreak != key {
            commitActiveMutation()
            activeStyleStreak = key
            undoDocuments.append(document)
            redoDocuments.removeAll(keepingCapacity: true)
            updateHistoryAvailability()
        }
        currentStyle = updated
        stylesByTool[tool] = updated
        if let selectedIndex, annotationStyles.indices.contains(selectedIndex) {
            annotationStyles[selectedIndex] = updated
        }
    }

    /// Closes the current style streak. The next change of the same field
    /// starts a new undo step; sliders call this on mouse-up / editing end.
    func endStyleEditing() {
        activeStyleStreak = nil
    }

    private var document: Document {
        Document(
            annotations: annotations,
            styles: annotationStyles,
            stylesByTool: stylesByTool,
            nextCounter: nextCounter
        )
    }

    private func recordUndoPoint() {
        activeStyleStreak = nil
        undoDocuments.append(document)
        redoDocuments.removeAll(keepingCapacity: true)
        updateHistoryAvailability()
    }

    private func commitActiveMutation() {
        activeStyleStreak = nil
        guard let activeMutationDocument else { return }
        self.activeMutationDocument = nil
        guard activeMutationDocument != document else { return }
        undoDocuments.append(activeMutationDocument)
        redoDocuments.removeAll(keepingCapacity: true)
        updateHistoryAvailability()
    }

    private func apply(_ document: Document) {
        annotations = document.annotations
        annotationStyles = document.styles
        stylesByTool = document.stylesByTool
        nextCounter = document.nextCounter
        selectedIndex = nil
        currentStyle = stylesByTool[tool] ?? .default(for: tool)
    }

    private func updateHistoryAvailability() {
        canUndo = !undoDocuments.isEmpty
        canRedo = !redoDocuments.isEmpty
    }
}

/// Which actions the full editor's bottom rail can offer for a given host.
/// Share and Save are intrinsic; Pin and Delete depend on the surface owning a
/// pin target or a deletable source artifact.
nonisolated struct SmartAnnotationActionAvailability: Equatable {
    let share: Bool
    let pin: Bool
    let copyAndClose: Bool
    let delete: Bool
    let save: Bool

    static func resolve(
        hasPin: Bool,
        hasCopyAndClose: Bool,
        hasDelete: Bool
    ) -> Self {
        Self(
            share: true,
            pin: hasPin,
            copyAndClose: hasCopyAndClose,
            delete: hasDelete,
            save: true
        )
    }
}

/// The standalone annotation editor owns its key equivalents so Cmd+Z,
/// Cmd+Shift+Z, Cmd+Shift+C and tool letters are routed through the same model
/// as the toolbar, and so a focused text field always keeps native undo.
@MainActor
final class SmartAnnotationWindow: NSWindow {
    var keyEventHandler: ((NSEvent) -> Bool)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if keyEventHandler?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if keyEventHandler?(event) == true { return }
        super.keyDown(with: event)
    }
}

@MainActor
final class SmartAnnotationWindowController: NSObject, NSWindowDelegate {
    nonisolated private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "SmartCapture")
    private let image: CGImage
    private let language: AppLanguage
    private let onComplete: (CGImage) -> Void
    private let onClose: () -> Void
    /// 双击画布的快捷路径：渲染结果直接交给宿主复制（不走完整产出管线）。
    private let onQuickCopy: ((CGImage) -> Void)?
    /// Visible Copy & Close: returns whether the clipboard write succeeded.
    /// The window closes only on success; a failure keeps the edit on screen.
    private let onCopyAndClose: ((CGImage) -> Bool)?
    /// Bottom action rail callbacks. Share is self-contained; Pin/Delete are
    /// only offered by hosts that own a pin target or a source artifact.
    private let onPin: ((CGImage) -> Void)?
    private let onDelete: (() -> Void)?
    private let model: SmartAnnotationModel
    private var window: SmartAnnotationWindow?
    private var didNotifyClose = false

    init(
        image: CGImage,
        language: AppLanguage,
        initialTool: SmartAnnotationTool = .rectangle,
        onComplete: @escaping (CGImage) -> Void,
        onClose: @escaping () -> Void,
        onQuickCopy: ((CGImage) -> Void)? = nil,
        onCopyAndClose: ((CGImage) -> Bool)? = nil,
        onPin: ((CGImage) -> Void)? = nil,
        onDelete: (() -> Void)? = nil
    ) {
        self.image = image
        self.language = language
        self.model = SmartAnnotationModel(initialTool: initialTool)
        self.onComplete = onComplete
        self.onClose = onClose
        self.onQuickCopy = onQuickCopy
        self.onCopyAndClose = onCopyAndClose
        self.onPin = onPin
        self.onDelete = onDelete
    }

    var actionAvailability: SmartAnnotationActionAvailability {
        .resolve(
            hasPin: onPin != nil,
            hasCopyAndClose: onCopyAndClose != nil,
            hasDelete: onDelete != nil
        )
    }

    func show(at screenRect: CGRect? = nil) {
        let targetRect = screenRect?.standardized
        let editorSize = CGSize(
            width: max(420, targetRect?.width ?? 900),
            height: max(300, targetRect?.height ?? 680)
        )
        let window = SmartAnnotationWindow(
            contentRect: CGRect(origin: .zero, size: editorSize),
            styleMask: targetRect == nil ? [.titled, .closable, .resizable] : [.borderless],
            backing: .buffered,
            defer: false
        )
        window.title = AppText.value("scAnnotateTitle", language: language)
        window.level = targetRect == nil ? .floating : .screenSaver
        window.isOpaque = targetRect == nil
        window.backgroundColor = targetRect == nil ? .windowBackgroundColor : .clear
        window.hasShadow = targetRect != nil
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.keyEventHandler = { [weak self] event in
            self?.handleKeyEvent(event) ?? false
        }
        let editor = SmartAnnotationEditor(
            image: image,
            language: language,
            model: model,
            embedded: targetRect != nil,
            onCancel: { [weak self] in self?.close() },
            onComplete: { [weak self] in self?.complete() },
            onDoubleClickCanvas: onQuickCopy.map { handler in
                { [weak self] in self?.copyToClipboardAndClose(with: handler) }
            },
            onCopyAndClose: onCopyAndClose.map { _ in
                { [weak self] in self?.copyAndCloseTapped() }
            },
            onPin: onPin.map { handler in
                { [weak self] rendered in
                    handler(rendered)
                    self?.close()
                }
            },
            onDelete: onDelete.map { handler in
                { [weak self] in
                    handler()
                    self?.close()
                }
            }
        )
        // A standalone full editor has a floor that keeps the fixed bottom
        // action rail reachable; the tool palette scrolls inside it. The
        // in-place editor must keep the selected frame's size instead.
        window.contentView = NSHostingView(
            rootView: targetRect == nil
                ? AnyView(editor.frame(minWidth: 720, minHeight: 420))
                : AnyView(editor)
        )
        if let targetRect {
            let origin = CGPoint(
                x: targetRect.midX - editorSize.width / 2,
                y: targetRect.midY - editorSize.height / 2
            )
            window.setFrameOrigin(origin)
        } else {
            window.center()
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        window.makeKeyAndOrderFront(nil)
        self.window = window
        if targetRect == nil {
            // SwiftUI installs its own content minimum during the first layout.
            // Apply the editor's floor after that pass so the fixed bottom
            // action rail never gets clipped when the user resizes the window.
            DispatchQueue.main.async { [weak window] in
                window?.minSize = NSSize(width: 720, height: 452)
            }
        }
    }

    func close() {
        window?.close()
        window = nil
    }

    /// Real window key routing. Text editing always wins; otherwise the same
    /// history and Copy & Close methods as the toolbar run, so a shortcut can
    /// never diverge from a button.
    private func handleKeyEvent(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard !(window?.firstResponder is NSTextView) else { return false }

        if event.keyCode == 6,
           modifiers == [.command] || modifiers == [.command, .shift] { // Z
            if modifiers.contains(.shift) {
                model.redo()
            } else {
                model.undo()
            }
            return true
        }
        if event.keyCode == 8, modifiers == [.command, .shift] { // Cmd+Shift+C
            copyAndCloseTapped()
            return true
        }
        if modifiers.isEmpty,
           let characters = event.charactersIgnoringModifiers?.lowercased(),
           characters.count == 1,
           let character = characters.first,
           let tool = SmartAnnotationToolShortcuts.tool(for: character) {
            model.selectTool(tool)
            return true
        }
        return false
    }

    private func complete() {
        Self.logger.info("Rendering annotations")
        guard let rendered = SmartAnnotationRenderer.render(
            image: image,
            annotations: model.annotations,
            styles: model.styledAnnotations.map(\.style)
        ) else { return }
        onComplete(rendered)
        close()
    }

    /// 双击画布确认：渲染标注结果交给宿主复制到剪贴板，然后关闭编辑器。
    private func copyToClipboardAndClose(with handler: (CGImage) -> Void) {
        Self.logger.info("Annotation quick copy requested via double click")
        guard let rendered = SmartAnnotationRenderer.render(
            image: image,
            annotations: model.annotations,
            styles: model.styledAnnotations.map(\.style)
        ) else { return }
        handler(rendered)
        close()
    }

    /// Toolbar Copy & Close: render, copy, and close only when the host reports
    /// a successful clipboard write. On failure the editor stays open with all
    /// annotations intact and the user sees an explicit message.
    private func copyAndCloseTapped() {
        guard let rendered = SmartAnnotationRenderer.render(
            image: image,
            annotations: model.annotations,
            styles: model.styledAnnotations.map(\.style)
        ) else {
            presentClipboardFailure()
            return
        }
        guard let onCopyAndClose else {
            if let onQuickCopy {
                onQuickCopy(rendered)
                close()
            }
            return
        }
        guard onCopyAndClose(rendered) else {
            presentClipboardFailure()
            return
        }
        close()
    }

    private func presentClipboardFailure() {
        let alert = NSAlert()
        alert.messageText = AppText.value("qaClipboardFailed", language: language)
        alert.alertStyle = .warning
        alert.addButton(withTitle: AppText.value("scOK", language: language))
        if let window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    #if DEBUG
    /// Test seam: performs the toolbar Copy & Close and reports whether the
    /// window actually closed (i.e. the clipboard write succeeded).
    func testCopyAndClose() -> Bool {
        copyAndCloseTapped()
        return window == nil
    }

    func testAppendRectangle(
        _ rect: CGRect = CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)
    ) {
        model.append(.rectangle(rect))
    }

    var testAnnotationCount: Int { model.annotations.count }
    var testCurrentTool: SmartAnnotationTool { model.tool }
    var testAnnotationBounds: [CGRect] { model.annotations.map(\.normalizedBounds) }
    var testCurrentStyle: SmartAnnotationStyle { model.currentStyle }
    var testWindow: SmartAnnotationWindow? { window }

    /// Installs a real field editor as first responder so the tests can prove
    /// Cmd+Z is left to native text undo while typing.
    func testInstallTextEditorFirstResponder() -> NSTextView? {
        guard let window, let content = window.contentView else { return nil }
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 120, height: 30))
        content.addSubview(textView)
        window.makeFirstResponder(textView)
        return textView
    }
    #endif

    func windowWillClose(_ notification: Notification) {
        Self.logger.info("Annotation window will close")
        window?.contentView = nil
        window = nil
        guard !didNotifyClose else { return }
        didNotifyClose = true
        onClose()
    }
}

enum SmartAnnotationToolbarPlacement: Equatable {
    case above
    case below
}

@MainActor
private final class SmartAnnotationPendingClickEffect {
    private var action: (() -> Void)?
    private var rollback: (() -> Void)?
    private var task: Task<Void, Never>?

    init(delay: TimeInterval, action: @escaping () -> Void) {
        self.action = action
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.commitNow()
        }
    }

    init(immediateAction: () -> Void, rollback: @escaping () -> Void) {
        action = nil
        self.rollback = rollback
        immediateAction()
    }

    func commitNow() {
        task?.cancel()
        task = nil
        if let action {
            self.action = nil
            action()
        }
        rollback = nil
    }

    func cancel() {
        task?.cancel()
        task = nil
        action = nil
        let rollback = self.rollback
        self.rollback = nil
        rollback?()
    }
}

struct SmartAnnotationEditor: View {
    static let embeddedToolbarHeight: CGFloat = 48
    static let embeddedToolbarGap: CGFloat = 8
    static let embeddedToolbarExtent: CGFloat = embeddedToolbarHeight + embeddedToolbarGap
    static let embeddedToolbarMinimumWidth: CGFloat = 760

    let image: CGImage
    let language: AppLanguage
    @ObservedObject var model: SmartAnnotationModel
    let embedded: Bool
    /// iShot-style in-place editing: the capture HUD's own toolbar owns the
    /// tool/style controls, so the editor renders the bare canvas only.
    /// `true` keeps the classic editor chrome (standalone windows).
    var showsToolbar: Bool
    let embeddedToolbarPlacement: SmartAnnotationToolbarPlacement
    let embeddedCanvasSize: CGSize?
    var embeddedCanvasHorizontalOffset: CGFloat
    let onCancel: () -> Void
    let onComplete: () -> Void
    /// 双击画布的确认动作（如"复制并关闭"）；`nil` 时画布保持原有单击语义。
    var onDoubleClickCanvas: (() -> Void)?
    /// Visible Copy & Close action. It renders the final annotated image,
    /// copies it, and only then closes; the host decides whether the copy
    /// succeeded so a failed clipboard write never loses the edit.
    var onCopyAndClose: (() -> Void)?
    /// Bottom action rail callbacks. Share is self-contained; Pin/Delete are
    /// only shown by hosts that own a pin target or source artifact.
    var onPin: ((CGImage) -> Void)?
    var onDelete: (() -> Void)?
    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    @State private var dragPoints: [CGPoint] = []
    @State private var showingTextEntry = false
    @State private var pendingText = ""
    @State private var textPoint = CGPoint.zero
    @State private var pendingTextTool: SmartAnnotationTool = .text
    @State private var pendingWatermarkBounds: CGRect?
    /// Multiplier relative to the style's current text size. The bottom-right
    /// handle changes this while typing; commit stores the resulting style with
    /// the annotation so preview, export and Undo agree.
    @State private var textEntryScale: CGFloat = 1
    @State private var textEntryDragStartScale: CGFloat?
    @State private var textEntryDragStartSize: CGSize?
    @State private var editingIndex: Int?
    @State private var editingStart: CGPoint?
    @State private var editingOriginal: SmartAnnotation?
    @State private var editingOriginalBounds: CGRect?
    @State private var editingHandle: SmartAnnotationResizeHandle?
    /// 上一次"点击式"手势（无拖动）；用于把两次点击判成双击确认。
    @State private var lastClick: AnnotationClickRecord?
    @FocusState private var inlineTextFocused: Bool

    /// 一次点击式手势的记录；`effect` 是被推迟提交的单击副作用，双击确认时取消。
    private struct AnnotationClickRecord {
        let time: Date
        let location: CGPoint
        let effect: SmartAnnotationPendingClickEffect?
    }

    init(
        image: CGImage,
        language: AppLanguage,
        model: SmartAnnotationModel,
        embedded: Bool = false,
        showsToolbar: Bool = true,
        embeddedToolbarPlacement: SmartAnnotationToolbarPlacement = .above,
        embeddedCanvasSize: CGSize? = nil,
        embeddedCanvasHorizontalOffset: CGFloat = 0,
        onCancel: @escaping () -> Void,
        onComplete: @escaping () -> Void,
        onDoubleClickCanvas: (() -> Void)? = nil,
        onCopyAndClose: (() -> Void)? = nil,
        onPin: ((CGImage) -> Void)? = nil,
        onDelete: (() -> Void)? = nil
    ) {
        self.image = image
        self.language = language
        self.model = model
        self.embedded = embedded
        self.showsToolbar = showsToolbar
        self.embeddedToolbarPlacement = embeddedToolbarPlacement
        self.embeddedCanvasSize = embeddedCanvasSize
        self.embeddedCanvasHorizontalOffset = embeddedCanvasHorizontalOffset
        self.onCancel = onCancel
        self.onComplete = onComplete
        self.onDoubleClickCanvas = onDoubleClickCanvas
        self.onCopyAndClose = onCopyAndClose
        self.onPin = onPin
        self.onDelete = onDelete
    }

    /// Vertical space the embedded chrome adds above/below the canvas.
    static func embeddedChromeExtent(showsToolbar: Bool) -> CGFloat {
        showsToolbar ? embeddedToolbarExtent : 0
    }

    static func toolbarPlacement(
        for selectionRect: CGRect,
        in screenRect: CGRect
    ) -> SmartAnnotationToolbarPlacement {
        let spaceAbove = max(0, screenRect.maxY - selectionRect.maxY)
        let spaceBelow = max(0, selectionRect.minY - screenRect.minY)
        if spaceAbove >= embeddedToolbarExtent {
            return .above
        }
        if spaceBelow >= embeddedToolbarExtent {
            return .below
        }
        return spaceAbove >= spaceBelow ? .above : .below
    }

    var body: some View {
        Group {
            if embedded {
                embeddedEditorBody
            } else {
                standaloneEditorBody
            }
        }
    }

    private var standaloneEditorBody: some View {
        VStack(spacing: 0) {
            annotationToolbar(showsActions: false, showsStyle: false)
                .padding(.horizontal, 12)
                .padding(.top, 10)
            Divider()
                .opacity(0.55)
                .padding(.horizontal, 12)
                .padding(.top, 8)
            annotationStyleBar
            GeometryReader { geometry in
                annotationCanvas(in: geometry.size)
            }
            annotationActionBar
        }
    }

    /// The standalone properties row is separate from the tool deck, matching
    /// Snapzy's InlineAreaPropertiesBar. Keeping it on its own line leaves the
    /// full tool palette visible instead of squeezing it into one chip.
    private var annotationStyleBar: some View {
        HStack(spacing: 8) {
            annotationStyleControls
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
    }

    private var embeddedEditorBody: some View {
        let canvasSize = embeddedCanvasSize ?? CGSize(
            width: max(1, CGFloat(image.width)),
            height: max(1, CGFloat(image.height))
        )
        let canvas = annotationCanvas(in: canvasSize)
            .frame(width: canvasSize.width, height: canvasSize.height)
        let positionedCanvas = canvas.offset(x: embeddedCanvasHorizontalOffset)
        guard showsToolbar else {
            // Chrome-less in-place mode: the canvas sits exactly over the
            // selected frame and the capture HUD's toolbar owns the controls.
            return AnyView(positionedCanvas)
        }
        let toolbarMinimumWidth = embeddedCanvasSize.map {
            max($0.width, Self.embeddedToolbarMinimumWidth)
        } ?? Self.embeddedToolbarMinimumWidth
        let toolbar = annotationToolbar(showsActions: true)
            .padding(4)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(6)
            .frame(minWidth: toolbarMinimumWidth)

        return AnyView(Group {
            if embeddedCanvasSize != nil {
                if embeddedToolbarPlacement == .above {
                    VStack(spacing: Self.embeddedToolbarGap) {
                        toolbar
                        positionedCanvas
                    }
                } else {
                    VStack(spacing: Self.embeddedToolbarGap) {
                        positionedCanvas
                        toolbar
                    }
                }
            } else {
                GeometryReader { geometry in
                    annotationCanvas(in: geometry.size)
                        .overlay(alignment: .top) {
                            toolbar
                        }
                }
            }
        })
    }

    @ViewBuilder
    private func annotationToolbar(showsActions: Bool, showsStyle: Bool = true) -> some View {
        HStack(spacing: 6) {
            annotationToolPalette
            Button(AppText.value("scUndo", language: language), action: model.undo)
                .disabled(!model.canUndo)
                // While the inline text field owns the keyboard, Cmd+Z must
                // stay with the field editor. The shortcut is withheld instead
                // of letting the toolbar undo the whole picture.
                .keyboardShortcut(Self.undoShortcut(isEditingText: inlineTextFocused))
            Button(AppText.value("scRedo", language: language), action: model.redo)
                .disabled(!model.canRedo)
                .keyboardShortcut(Self.redoShortcut(isEditingText: inlineTextFocused))
            if !model.annotations.isEmpty {
                Button(AppText.value("scClearAnnotations", language: language)) {
                    model.removeAll()
                }
            }
            if showsStyle {
                annotationStyleControls
            }
            Spacer(minLength: 0)
            if showsActions {
                annotationActionButtons
            }
        }
    }

    /// Standalone full editor: actions live on their own bottom rail, matching
    /// Snapzy's AnnotateBottomBarView. Share is always available; Pin/Delete are
    /// host capabilities, so they appear only when the surface owns a target.
    private var annotationActionBar: some View {
        HStack(spacing: 10) {
            Button {
                commitPendingClick()
                guard let rendered = renderedImage() else { return }
                SmartCaptureSharing.share(image: rendered, language: language)
            } label: {
                Label(
                    AppText.value("scShare", language: language),
                    systemImage: "square.and.arrow.up"
                )
            }
            .help(AppText.value("scShare", language: language))

            if let onPin {
                Button {
                    commitPendingClick()
                    guard let rendered = renderedImage() else { return }
                    onPin(rendered)
                } label: {
                    Label(
                        AppText.value("scPin", language: language),
                        systemImage: "pin"
                    )
                }
                .help(AppText.value("scPin", language: language))
            }

            if let onDelete {
                Button(role: .destructive) {
                    commitPendingClick()
                    onDelete()
                } label: {
                    Label(
                        AppText.value("scDelete", language: language),
                        systemImage: "trash"
                    )
                }
                .help(AppText.value("scDelete", language: language))
            }

            Spacer(minLength: 0)

            Button(AppText.value("scCancel", language: language)) {
                cancelPendingClick()
                onCancel()
            }
            .keyboardShortcut(.cancelAction)

            if let onCopyAndClose {
                Button(AppText.value("scCopyAndClose", language: language)) {
                    commitPendingClick()
                    onCopyAndClose()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            }

            Button(AppText.value("scDone", language: language)) {
                commitPendingClick()
                onComplete()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder
    private var annotationActionButtons: some View {
        Button(AppText.value("scCancel", language: language)) {
            cancelPendingClick()
            onCancel()
        }
        .keyboardShortcut(.cancelAction)
        if let onCopyAndClose {
            Button(AppText.value("scCopyAndClose", language: language)) {
                commitPendingClick()
                onCopyAndClose()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])
        }
        Button(AppText.value("scDone", language: language)) {
            commitPendingClick()
            onComplete()
        }
        .keyboardShortcut(.defaultAction)
        .buttonStyle(.borderedProminent)
    }

    private func renderedImage() -> CGImage? {
        SmartAnnotationRenderer.render(
            image: image,
            annotations: model.annotations,
            styles: model.styledAnnotations.map(\.style)
        )
    }

    private var annotationStyleControls: some View {
        HStack(spacing: 8) {
            annotationColorControls

            Divider()
                .frame(height: 22)

            if model.tool != .highlighter {
                HStack(spacing: 4) {
                    Text(AppText.value("scAnnotationLineWidth", language: language))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "line.3.horizontal")
                        .foregroundStyle(.secondary)
                    Slider(
                        value: lineWidthBinding,
                        in: 1...48,
                        step: 1,
                        onEditingChanged: { editing in
                            if !editing { model.endStyleEditing() }
                        }
                    )
                        .frame(width: 78)
                    Text(Self.lineWidthDisplayText(for: model.currentStyle.lineWidth))
                        .font(.caption.monospacedDigit())
                        .frame(width: 24, alignment: .trailing)
                }
                .help(AppText.value("scAnnotationLineWidth", language: language))
                .accessibilityElement(children: .combine)
                .accessibilityLabel(AppText.value("scAnnotationLineWidth", language: language))
                .accessibilityIdentifier("annotation-line-width-row")
                .accessibilityValue(Text(Self.lineWidthDisplayText(for: model.currentStyle.lineWidth)))
            }

            HStack(spacing: 4) {
                Text(AppText.value("scAnnotationOpacity", language: language))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Image(systemName: "circle.lefthalf.filled")
                    .foregroundStyle(.secondary)
                Slider(
                    value: opacityBinding,
                    in: 0.05...1,
                    step: 0.05,
                    onEditingChanged: { editing in
                        if !editing { model.endStyleEditing() }
                    }
                )
                    .frame(width: 78)
                Text(Self.opacityDisplayText(for: model.currentStyle.opacity))
                    .font(.caption.monospacedDigit())
                    .frame(width: 38, alignment: .trailing)
            }
            .help(AppText.value("scAnnotationOpacity", language: language))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(AppText.value("scAnnotationOpacity", language: language))
            .accessibilityValue(Text(Self.opacityDisplayText(for: model.currentStyle.opacity)))

            if model.tool != .highlighter {
                if model.tool != .filledRectangle {
                    Toggle(
                        AppText.value("scAnnotationFill", language: language),
                        isOn: fillBinding
                    )
                    .toggleStyle(.checkbox)
                    .font(.caption)
                }

                Menu {
                    ForEach(SmartAnnotationLineStyle.allCases) { lineStyle in
                        Button {
                            model.setLineStyle(lineStyle)
                            model.endStyleEditing()
                        } label: {
                            HStack {
                                Text(lineStyle.title(language: language))
                                if model.currentStyle.lineStyle == lineStyle {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label(
                        model.currentStyle.lineStyle.title(language: language),
                        systemImage: "line.3.horizontal"
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(AppText.value("scAnnotationLineStyle", language: language))
            }
        }
        .help(AppText.value(model.tool == .highlighter ? "scAnnotationOpacity" : "scAnnotationWheelHint", language: language))
    }

    private var annotationColorControls: some View {
        HStack(spacing: 3) {
            ForEach(Array(SmartAnnotationColor.presets.enumerated()), id: \.offset) { index, color in
                Button {
                    model.setColor(color)
                    // A discrete pick is its own history step; only a
                    // continuous colour-well scrub may merge.
                    model.endStyleEditing()
                } label: {
                    Circle()
                        .fill(color.swiftUIColor)
                        .frame(width: 15, height: 15)
                        .overlay {
                            Circle()
                                .stroke(
                                    model.currentStyle.color == color ? Color.accentColor : Color.white.opacity(0.55),
                                    lineWidth: model.currentStyle.color == color ? 2 : 1
                                )
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(AppText.value("scAnnotationColor", language: language))
                .accessibilityIdentifier("annotation-color-preset-\(index)")
            }

            ColorPicker(
                AppText.value("scAnnotationColor", language: language),
                selection: colorBinding,
                supportsOpacity: false
            )
            .labelsHidden()
            .frame(width: 22)
            .help(AppText.value("scAnnotationColor", language: language))
        }
    }

    private var lineWidthBinding: Binding<Double> {
        Binding(
            get: { Double(model.currentStyle.lineWidth) },
            set: { model.setLineWidth(CGFloat($0)) }
        )
    }

    private var opacityBinding: Binding<Double> {
        Binding(
            get: { Double(model.currentStyle.opacity) },
            set: { model.setOpacity(CGFloat($0)) }
        )
    }

    private var colorBinding: Binding<Color> {
        Binding(
            get: { model.currentStyle.color.swiftUIColor },
            set: { model.setColor(SmartAnnotationColor(NSColor($0))) }
        )
    }

    private var fillBinding: Binding<Bool> {
        Binding(
            get: { model.currentStyle.fillEnabled },
            set: {
                model.setFillEnabled($0)
                model.endStyleEditing()
            }
        )
    }

    /// The undo/redo shortcuts are withheld while the inline text field is the
    /// first responder. Without this gate SwiftUI's window-level shortcut wins
    /// over the field editor and Cmd+Z removes the last annotation instead of
    /// the last typed character.
    /// The watermark tool shares the text-entry path but not its look: its
    /// committed annotation is white, semi-transparent text with no white
    /// bubble, so its editor uses a dark capsule with white ink.
    nonisolated static func textEntryUsesDarkCapsule(for tool: SmartAnnotationTool) -> Bool {
        tool == .watermark
    }

    nonisolated static func undoShortcut(isEditingText: Bool) -> KeyboardShortcut? {
        isEditingText ? nil : KeyboardShortcut("z", modifiers: .command)
    }

    nonisolated static func redoShortcut(isEditingText: Bool) -> KeyboardShortcut? {
        isEditingText ? nil : KeyboardShortcut("z", modifiers: [.command, .shift])
    }

    nonisolated static func lineWidthDisplayText(for width: CGFloat) -> String {
        "\(Int(width.rounded()))"
    }

    nonisolated static func opacityDisplayText(for opacity: CGFloat) -> String {
        "\(Int((opacity * 100).rounded()))%"
    }

    nonisolated static func inlineTextFieldSize(
        for text: String,
        style: SmartAnnotationStyle,
        tool: SmartAnnotationTool = .text,
        imageWidth: CGFloat? = nil,
        displayWidth: CGFloat? = nil
    ) -> CGSize {
        let fontSize = inlineTextFontSize(
            for: style,
            tool: tool,
            imageWidth: imageWidth,
            displayWidth: displayWidth
        )
        let font = NSFont.systemFont(
            ofSize: fontSize,
            weight: tool == .watermark ? .medium : .bold
        )
        let measured = (text as NSString).size(withAttributes: [.font: font])
        let height = max(measured.height, font.ascender - font.descender + font.leading)
        guard !text.isEmpty else {
            return CGSize(
                // An empty field still needs a reliable first-click target.
                width: max(40, ceil(measured.width) + 12),
                height: max(28, ceil(height) + 6)
            )
        }
        return CGSize(
            // Once text exists the editor is exactly the glyph bounds. The
            // old fixed 28 pt floor made the input capsule visibly larger
            // than the text that replaced it.
            width: max(2, ceil(measured.width) + 2),
            height: max(10, ceil(height))
        )
    }

    /// The field and the canvas must use the same point size the renderer will
    /// use for the final image. The renderer scales its base font with the
    /// screenshot width (`max(18, width/35)`); the inline editor lives in the
    /// fitted display, so that size has to be scaled back down by the same
    /// factor.
    nonisolated static func inlineTextFontSize(
        for style: SmartAnnotationStyle,
        tool: SmartAnnotationTool = .text,
        imageWidth: CGFloat? = nil,
        displayWidth: CGFloat? = nil
    ) -> CGFloat {
        let sizeScale = max(0.75, min(1.5, style.lineWidth / 3))
        let base: CGFloat = tool == .watermark ? 24 : 18
        let widthDivisor: CGFloat = tool == .watermark ? 32 : 35
        let renderFontSize = max(base, (imageWidth ?? 0) / widthDivisor)
            * sizeScale
            * style.textScale
        guard let imageWidth, imageWidth > 0, let displayWidth else {
            return renderFontSize
        }
        return renderFontSize * displayWidth / imageWidth
    }

    /// Top-leading in both spaces: the click point is where the first glyph
    /// starts while typing and where the committed glyphs are painted.
    nonisolated static func inlineTextFieldFrame(
        anchor: CGPoint,
        size: CGSize
    ) -> CGRect {
        CGRect(origin: anchor, size: size)
    }

    /// A bottom-right handle scales the text instead of merely stretching the
    /// white input capsule: the committed glyph box must stay identical.
    nonisolated static func inlineTextScale(
        startingScale: CGFloat,
        fieldSize: CGSize,
        translation: CGSize
    ) -> CGFloat {
        let initialDistance = hypot(
            max(1, fieldSize.width),
            max(1, fieldSize.height)
        )
        let nextDistance = hypot(
            max(1, fieldSize.width + translation.width),
            max(1, fieldSize.height + translation.height)
        )
        return min(4, max(0.25, startingScale * nextDistance / initialDistance))
    }

    nonisolated static func inlineTextEntryStyle(
        from style: SmartAnnotationStyle,
        scale: CGFloat
    ) -> SmartAnnotationStyle {
        var result = style
        result.textScale = min(4, max(0.25, style.textScale * scale))
        return result
    }

    /// The watermark is a region annotation (42% × 18% of the canvas,
    /// centered at the click), matching Snapzy's click-to-place default. The
    /// mark itself is centered and tilted inside this region.
    nonisolated static func defaultWatermarkBounds(
        centeredAt point: CGPoint
    ) -> CGRect {
        let width: CGFloat = 0.42
        let height: CGFloat = 0.18
        let x = min(max(0, point.x - width / 2), 1 - width)
        let y = min(max(0, point.y - height / 2), 1 - height)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private func annotationCanvas(in availableSize: CGSize) -> some View {
        let fitted = fittedRect(
            imageSize: CGSize(width: image.width, height: image.height),
            in: availableSize
        )
        return ZStack(alignment: .topLeading) {
            Color.black.opacity(0.08)
            Canvas { context, _ in
                context.draw(Image(decorative: image, scale: 1), in: fitted)
                drawAnnotations(context: &context, in: fitted)
                drawDraft(context: &context, in: fitted)
            }
            .overlay {
                AnnotationScrollWheelMonitor { delta, modifiers in
                    if modifiers.contains(.option) {
                        model.adjustOpacity(by: delta > 0 ? 0.05 : -0.05)
                    } else if model.tool != .highlighter {
                        model.adjustLineWidth(by: delta > 0 ? 1 : -1)
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay(alignment: .topLeading) {
                inlineTextEditorCapsule(in: fitted)
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !showingTextEntry else { return }
                    guard fitted.contains(value.location) || editingIndex != nil else { return }
                    let location = clamped(value.location, to: fitted)
                    if dragStart == nil {
                        dragStart = location
                        dragPoints = [location]
                        if isConfirmingDoubleClick(at: location) {
                            dragCurrent = location
                            return
                        }
                        let normalizedPoint = normalized(location, in: fitted)
                        if let index = model.selectAnnotation(at: normalizedPoint, tolerance: 0.022),
                           model.annotations.indices.contains(index) {
                            let original = model.annotations[index]
                            editingIndex = index
                            editingStart = normalizedPoint
                            editingOriginal = original
                            editingOriginalBounds = original.normalizedBounds
                            editingHandle = resizeHandle(
                                at: location,
                                bounds: original.normalizedBounds,
                                in: fitted
                            )
                            model.beginEditing(at: index)
                            dragCurrent = location
                            return
                        }
                        model.selectAnnotation(nil)
                    }
                    dragCurrent = location
                    if editingIndex != nil {
                        updateAnnotationEdit(at: normalized(location, in: fitted))
                    } else {
                        dragPoints.append(location)
                    }
                }
                .onEnded { value in
                    if showingTextEntry {
                        // Clicking elsewhere while the inline text field is up
                        // commits the text, matching iShot's text tool.
                        commitInlineText()
                        return
                    }
                    let location = clamped(value.location, to: fitted)
                    // 双击确认只认落在空白处的第二击；点到已有标注按普通
                    // 选中/编辑处理，避免"选中后再点一下"误触关闭。
                    if editingIndex == nil, isConfirmingDoubleClick(at: location) {
                        confirmDoubleClick()
                        return
                    }
                    let wasClick = isClickGesture(start: dragStart, end: location)
                    if editingIndex != nil {
                        finishAnnotationEdit(at: normalized(location, in: fitted))
                        lastClick = wasClick
                            ? AnnotationClickRecord(time: .now, location: location, effect: nil)
                            : nil
                    } else {
                        let effect = finishDrag(location, fitted: fitted, isClick: wasClick)
                        lastClick = wasClick
                            ? AnnotationClickRecord(time: .now, location: location, effect: effect)
                            : nil
                    }
                })
        }
    }

    private var annotationToolPalette: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(SmartAnnotationTool.allCases) { tool in
                    let isSelected = model.tool == tool
                    Button {
                        model.selectTool(tool)
                    } label: {
                        Image(systemName: tool.systemImage)
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 30, height: 28)
                            .foregroundStyle(isSelected ? Color.white : Color.primary)
                            .background {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? Color.accentColor : Color.clear)
                            }
                    }
                    .buttonStyle(.plain)
                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .help(tool.title(language: language))
                    .accessibilityLabel(tool.title(language: language))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
        .help(AppText.value("scAnnotationTool", language: language))
    }

    private func fittedRect(imageSize: CGSize, in available: CGSize) -> CGRect {
        let scale = min(available.width / imageSize.width, available.height / imageSize.height)
        let size = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(x: (available.width - size.width) / 2, y: (available.height - size.height) / 2, width: size.width, height: size.height)
    }

    private func clamped(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(rect.maxX, max(rect.minX, point.x)),
            y: min(rect.maxY, max(rect.minY, point.y))
        )
    }

    private func resizeHandle(
        at point: CGPoint,
        bounds: CGRect,
        in fitted: CGRect
    ) -> SmartAnnotationResizeHandle? {
        let displayBounds = denormalized(bounds, in: fitted)
        let candidates = SmartAnnotationResizeHandle.allCases
        let threshold = max(12, min(18, min(displayBounds.width, displayBounds.height) * 0.18))
        return candidates.first {
            let center = handlePoint($0, in: displayBounds)
            return hypot(point.x - center.x, point.y - center.y) <= threshold
        }
    }

    private func handlePoint(_ handle: SmartAnnotationResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func updateAnnotationEdit(at point: CGPoint) {
        guard let editingIndex,
              let editingStart,
              let editingOriginal,
              let editingOriginalBounds else { return }

        let targetBounds: CGRect
        if let editingHandle {
            targetBounds = resizedBounds(
                editingOriginalBounds,
                handle: editingHandle,
                delta: CGPoint(
                    x: point.x - editingStart.x,
                    y: point.y - editingStart.y
                )
            )
        } else {
            let delta = CGPoint(
                x: point.x - editingStart.x,
                y: point.y - editingStart.y
            )
            let proposed = editingOriginalBounds.offsetBy(dx: delta.x, dy: delta.y)
            targetBounds = constrainedBounds(proposed)
        }
        model.updateAnnotation(
            at: editingIndex,
            to: editingOriginal.resized(from: editingOriginalBounds, to: targetBounds)
        )
    }

    private func finishAnnotationEdit(at point: CGPoint) {
        updateAnnotationEdit(at: point)
        model.endEditing()
        editingIndex = nil
        editingStart = nil
        editingOriginal = nil
        editingOriginalBounds = nil
        editingHandle = nil
        resetDrag()
    }

    private func constrainedBounds(_ value: CGRect, minimum: CGFloat = 0.01) -> CGRect {
        var rect = value.standardized
        rect.size.width = max(minimum, min(1, rect.width))
        rect.size.height = max(minimum, min(1, rect.height))
        rect.origin.x = min(1 - rect.width, max(0, rect.minX))
        rect.origin.y = min(1 - rect.height, max(0, rect.minY))
        return rect
    }

    private func resizedBounds(
        _ source: CGRect,
        handle: SmartAnnotationResizeHandle,
        delta: CGPoint
    ) -> CGRect {
        let minimum: CGFloat = 0.01
        var minX = source.minX
        var maxX = source.maxX
        var minY = source.minY
        var maxY = source.maxY

        if handle.changesLeftEdge { minX += delta.x }
        if handle.changesRightEdge { maxX += delta.x }
        if handle.changesTopEdge { minY += delta.y }
        if handle.changesBottomEdge { maxY += delta.y }

        if handle.changesLeftEdge { minX = min(minX, maxX - minimum) }
        if handle.changesRightEdge { maxX = max(maxX, minX + minimum) }
        if handle.changesTopEdge { minY = min(minY, maxY - minimum) }
        if handle.changesBottomEdge { maxY = max(maxY, minY + minimum) }

        return constrainedBounds(
            CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY),
            minimum: minimum
        )
    }

    @discardableResult
    private func finishDrag(
        _ end: CGPoint,
        fitted: CGRect,
        isClick: Bool
    ) -> SmartAnnotationPendingClickEffect? {
        guard let start = dragStart, fitted.contains(start), fitted.contains(end) else {
            resetDrag(); return nil
        }
        defer { resetDrag() }
        let rect = CGRect(
            x: min(start.x, end.x),
            y: min(start.y, end.y),
            width: abs(end.x - start.x),
            height: abs(end.y - start.y)
        )
        // 点击式落点动作（序号/文字/橡皮擦等）在双击确认开启时延迟到双击
        // 窗口之后提交，让"双击画布确认复制"能取消第一次点击的副作用。
        func commit(_ action: @escaping () -> Void) -> SmartAnnotationPendingClickEffect? {
            guard isClick, onDoubleClickCanvas != nil else {
                action()
                return nil
            }
            return SmartAnnotationPendingClickEffect(
                delay: NSEvent.doubleClickInterval,
                action: action
            )
        }
        func commitImmediately(
            _ action: () -> Void,
            rollback: @escaping () -> Void
        ) -> SmartAnnotationPendingClickEffect {
            SmartAnnotationPendingClickEffect(
                immediateAction: action,
                rollback: rollback
            )
        }
        switch model.tool {
        case .rectangle:
            if rect.width > 3, rect.height > 3 {
                return commit { model.append(.rectangle(normalized(rect, in: fitted))) }
            }
        case .filledRectangle:
            if rect.width > 3, rect.height > 3 {
                return commit { model.append(.filledRectangle(normalized(rect, in: fitted))) }
            }
        case .ellipse:
            if rect.width > 3, rect.height > 3 {
                return commit { model.append(.ellipse(normalized(rect, in: fitted))) }
            }
        case .blur:
            if rect.width > 3, rect.height > 3 {
                return commit { model.append(.blur(normalized(rect, in: fitted))) }
            }
        case .spotlight:
            if rect.width > 3, rect.height > 3 {
                return commit { model.append(.spotlight(normalized(rect, in: fitted))) }
            }
        case .crop:
            if rect.width > 3, rect.height > 3 {
                return commit { model.append(.crop(normalized(rect, in: fitted))) }
            }
        case .highlighter:
            if rect.width > 3, rect.height > 3 {
                return commit { model.append(.highlighter(normalized(start, in: fitted), normalized(end, in: fitted))) }
            }
        case .arrow, .line:
            if hypot(end.x - start.x, end.y - start.y) > 4 {
                let startPoint = normalized(start, in: fitted)
                let endPoint = normalized(end, in: fitted)
                switch model.tool {
                case .arrow: return commit { model.append(.arrow(startPoint, endPoint)) }
                case .line: return commit { model.append(.line(startPoint, endPoint)) }
                default: break
                }
            }
        case .pencil:
            let points = (dragPoints + [end]).map { normalized($0, in: fitted) }
            if points.count > 1 {
                return commit { model.append(.pencil(points)) }
            }
        case .counter:
            return commitImmediately(
                { model.append(.counter(model.nextCounter, normalized(end, in: fitted))) },
                rollback: model.undo
            )
        case .eraser:
            // iShot-style eraser: a click deletes the annotation under the
            // pointer as one undoable step.
            let point = normalized(end, in: fitted)
            guard let index = model.selectAnnotation(at: point, tolerance: 0.03) else {
                return nil
            }
            return commitImmediately(
                { model.removeAnnotation(at: index) },
                rollback: model.undo
            )
        case .text:
            // Text needs to become editable immediately. Delaying this click
            // for the canvas double-click-to-copy gesture leaves the user
            // typing before a field exists, so every character is lost.
            textPoint = normalized(end, in: fitted)
            pendingTextTool = .text
            pendingWatermarkBounds = nil
            showingTextEntry = true
        case .watermark:
            let clickPoint = normalized(end, in: fitted)
            textPoint = clickPoint
            pendingTextTool = .watermark
            pendingWatermarkBounds = Self.defaultWatermarkBounds(
                centeredAt: clickPoint
            )
            showingTextEntry = true
        }
        return nil
    }

    // MARK: 双击画布确认（复制并关闭）

    /// 起止点几乎重合的手势视为"点击"而非拖动。
    private func isClickGesture(start: CGPoint?, end: CGPoint) -> Bool {
        guard let start else { return false }
        return hypot(end.x - start.x, end.y - start.y) < 6
    }

    /// 两次点击间隔与距离都在系统双击范围内，且上一次也是点击式手势。
    private func isConfirmingDoubleClick(at location: CGPoint) -> Bool {
        guard onDoubleClickCanvas != nil, let last = lastClick else { return false }
        return Date().timeIntervalSince(last.time) <= NSEvent.doubleClickInterval
            && hypot(location.x - last.location.x, location.y - last.location.y) <= 12
    }

    /// 双击确认：撤销第一次点击的待提交副作用，丢弃进行中的编辑，
    /// 然后交给宿主执行"复制并关闭"。
    private func confirmDoubleClick() {
        cancelPendingClick()
        cancelActiveEdit()
        resetDrag()
        onDoubleClickCanvas?()
    }

    private func commitPendingClick() {
        lastClick?.effect?.commitNow()
        lastClick = nil
    }

    private func cancelPendingClick() {
        lastClick?.effect?.cancel()
        lastClick = nil
    }

    private func cancelActiveEdit() {
        model.cancelEditing()
        editingIndex = nil
        editingStart = nil
        editingOriginal = nil
        editingOriginalBounds = nil
        editingHandle = nil
    }

    private func resetDrag() {
        dragStart = nil
        dragCurrent = nil
        dragPoints.removeAll(keepingCapacity: true)
    }

    /// In-place text entry. The text tool gets a white capsule with black ink
    /// while typing; once committed, the annotation is bare text with no
    /// background plate. The watermark tool gets a dark capsule with white ink
    /// (its committed annotation is white, semi-transparent text). Forcing the
    /// matching colour scheme keeps the field legible in either appearance.
    @ViewBuilder
    private func inlineTextEditorCapsule(in fitted: CGRect) -> some View {
        if showingTextEntry {
            let isWatermark = Self.textEntryUsesDarkCapsule(for: pendingTextTool)
            let watermarkBounds = pendingTextTool == .watermark
                ? pendingWatermarkBounds
                : nil
            let anchor = watermarkBounds.map {
                denormalized(CGPoint(x: $0.midX, y: $0.midY), in: fitted)
            } ?? denormalized(textPoint, in: fitted)
            let entryStyle = Self.inlineTextEntryStyle(
                from: model.currentStyle,
                scale: textEntryScale
            )
            let fieldSize = Self.inlineTextFieldSize(
                for: pendingText,
                style: entryStyle,
                tool: pendingTextTool,
                imageWidth: CGFloat(image.width),
                displayWidth: fitted.width
            )
            let fieldFrame = watermarkBounds == nil
                ? Self.inlineTextFieldFrame(anchor: anchor, size: fieldSize)
                : CGRect(
                    x: anchor.x - fieldSize.width / 2,
                    y: anchor.y - fieldSize.height / 2,
                    width: fieldSize.width,
                    height: fieldSize.height
                )
            let fontSize = Self.inlineTextFontSize(
                for: entryStyle,
                tool: pendingTextTool,
                imageWidth: CGFloat(image.width),
                displayWidth: fitted.width
            )
            let placeholder = AppText.value(
                isWatermark ? "scAnnotationWatermarkTitle" : "scText",
                language: language
            )
            let fieldFill = isWatermark ? Color.black.opacity(0.72) : Color.white
            let fieldInk = isWatermark ? Color.white : Color.black
            ZStack(alignment: .topLeading) {
                if let watermarkBounds {
                    watermarkEntryGuide(
                        in: denormalized(watermarkBounds, in: fitted)
                    )
                }
                TextField(
                    "",
                    text: $pendingText,
                    prompt: Text(placeholder).foregroundColor(fieldInk.opacity(0.55))
                )
                    .textFieldStyle(.plain)
                    .font(
                        .system(
                            size: fontSize,
                            weight: isWatermark ? .medium : .bold
                        )
                    )
                    .foregroundStyle(fieldInk)
                    .tint(fieldInk)
                    .environment(\.colorScheme, isWatermark ? .dark : .light)
                    .frame(
                        width: fieldSize.width,
                        height: fieldSize.height,
                        alignment: .topLeading
                    )
                    .background(
                        fieldFill,
                        in: RoundedRectangle(
                            cornerRadius: max(3, min(8, fieldSize.height * 0.28)),
                            style: .continuous
                        )
                    )
                    .overlay {
                        RoundedRectangle(
                            cornerRadius: max(3, min(8, fieldSize.height * 0.28)),
                            style: .continuous
                        )
                        .stroke(
                            isWatermark ? Color.white.opacity(0.35) : Color.black.opacity(0.10),
                            lineWidth: 1
                        )
                    }
                    .shadow(color: Color.black.opacity(0.28), radius: 3, y: 1)
                    .offset(x: fieldFrame.minX, y: fieldFrame.minY)
                    .focused($inlineTextFocused)
                    .accessibilityLabel(
                        AppText.value(isWatermark ? "scAnnotationWatermark" : "scAnnotationText", language: language)
                    )
                    .onSubmit(commitInlineText)
                    .onExitCommand { cancelInlineText() }
                    .onAppear {
                        pendingText = ""
                        textEntryScale = 1
                        textEntryDragStartScale = nil
                        textEntryDragStartSize = nil
                        DispatchQueue.main.async {
                            guard showingTextEntry else { return }
                            inlineTextFocused = true
                        }
                    }

                if !pendingText.isEmpty {
                    inlineTextResizeHandle(fieldFrame: fieldFrame, fieldSize: fieldSize)
                }
            }
        }
    }

    private func watermarkEntryGuide(in rect: CGRect) -> some View {
        RoundedRectangle(cornerRadius: 6, style: .continuous)
            .fill(Color.white.opacity(0.035))
            .frame(width: rect.width, height: rect.height)
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        Color.white.opacity(0.62),
                        style: StrokeStyle(lineWidth: 1, dash: [6, 4])
                    )
            }
            .offset(x: rect.minX, y: rect.minY)
            .allowsHitTesting(false)
    }

    private func inlineTextResizeHandle(
        fieldFrame: CGRect,
        fieldSize: CGSize
    ) -> some View {
        let side: CGFloat = 11
        return RoundedRectangle(cornerRadius: 3, style: .continuous)
            .fill(Color.white.opacity(0.96))
            .frame(width: side, height: side)
            .overlay {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .stroke(Color.black.opacity(0.45), lineWidth: 1)
            }
            .overlay {
                Image(systemName: "arrow.down.right")
                    .font(.system(size: 7, weight: .bold))
                    .foregroundStyle(Color.black.opacity(0.72))
            }
            .shadow(color: Color.black.opacity(0.25), radius: 2, y: 1)
            .offset(
                x: max(0, fieldFrame.maxX - side + 1),
                y: max(0, fieldFrame.maxY - side + 1)
            )
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if textEntryDragStartScale == nil {
                            textEntryDragStartScale = textEntryScale
                            textEntryDragStartSize = fieldSize
                        }
                        guard let startScale = textEntryDragStartScale,
                              let startSize = textEntryDragStartSize else { return }
                        textEntryScale = Self.inlineTextScale(
                            startingScale: startScale,
                            fieldSize: startSize,
                            translation: value.translation
                        )
                    }
                    .onEnded { _ in
                        textEntryDragStartScale = nil
                        textEntryDragStartSize = nil
                    }
            )
            .help(AppText.value("scToolSize", language: language))
            .accessibilityLabel(AppText.value("scToolSize", language: language))
            .onHover { hovering in
                if hovering {
                    NSCursor.crosshair.set()
                } else {
                    NSCursor.arrow.set()
                }
            }
    }

    private func commitInlineText() {
        guard showingTextEntry else { return }
        if !pendingText.isEmpty {
            let style = Self.inlineTextEntryStyle(
                from: model.currentStyle,
                scale: textEntryScale
            )
            let annotation: SmartAnnotation = pendingTextTool == .watermark
                ? .watermark(
                    pendingText,
                    pendingWatermarkBounds
                        ?? Self.defaultWatermarkBounds(centeredAt: textPoint)
                )
                : .text(pendingText, textPoint)
            model.append(annotation, style: style)
        }
        pendingText = ""
        pendingWatermarkBounds = nil
        inlineTextFocused = false
        showingTextEntry = false
        textEntryScale = 1
        textEntryDragStartScale = nil
        textEntryDragStartSize = nil
    }

    private func cancelInlineText() {
        pendingText = ""
        pendingWatermarkBounds = nil
        inlineTextFocused = false
        showingTextEntry = false
        textEntryScale = 1
        textEntryDragStartScale = nil
        textEntryDragStartSize = nil
    }

    private func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
    }

    private func normalized(_ value: CGRect, in rect: CGRect) -> CGRect {
        CGRect(x: (value.minX - rect.minX) / rect.width, y: (value.minY - rect.minY) / rect.height, width: value.width / rect.width, height: value.height / rect.height)
    }

    private func drawAnnotations(context: inout GraphicsContext, in rect: CGRect) {
        for item in model.styledAnnotations {
            draw(
                item.annotation,
                style: item.style,
                lineWidth: previewLineWidth(for: item.style, in: rect),
                context: &context,
                in: rect
            )
        }
        if let selectedIndex = model.selectedIndex,
           model.annotations.indices.contains(selectedIndex) {
            drawSelectionOverlay(
                for: model.annotations[selectedIndex].normalizedBounds,
                in: rect,
                context: &context
            )
        }
    }

    private func drawSelectionOverlay(
        for normalizedBounds: CGRect,
        in rect: CGRect,
        context: inout GraphicsContext
    ) {
        let selectionRect = denormalized(normalizedBounds, in: rect)
            .insetBy(dx: -3, dy: -3)
        context.stroke(
            Path(selectionRect),
            with: .color(.accentColor),
            style: StrokeStyle(lineWidth: 1, dash: [4, 3])
        )
        for handle in SmartAnnotationResizeHandle.allCases {
            let center = handlePoint(handle, in: denormalized(normalizedBounds, in: rect))
            let handleRect = CGRect(x: center.x - 5, y: center.y - 5, width: 10, height: 10)
            context.fill(Path(ellipseIn: handleRect), with: .color(.white))
            context.stroke(
                Path(ellipseIn: handleRect),
                with: .color(.accentColor),
                lineWidth: 1.5
            )
        }
    }

    private func drawDraft(context: inout GraphicsContext, in rect: CGRect) {
        guard editingIndex == nil,
              let start = dragStart,
              let end = dragCurrent else { return }
        let style = model.currentStyle
        let lineWidth = previewLineWidth(for: style, in: rect)
        let annotationColor = style.color.swiftUIColor
        switch model.tool {
        case .rectangle, .filledRectangle, .ellipse, .blur, .crop:
            let value = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            if model.tool == .ellipse {
                if style.fillEnabled {
                    context.fill(
                        Path(ellipseIn: value),
                        with: .color(annotationColor.opacity(0.35 * style.opacity))
                    )
                }
                context.stroke(
                    Path(ellipseIn: value),
                    with: .color(annotationColor.opacity(style.opacity)),
                    style: strokeStyle(for: style, lineWidth: lineWidth)
                )
            } else {
                if style.fillEnabled {
                    context.fill(
                        Path(value),
                        with: .color(annotationColor.opacity(0.35 * style.opacity))
                    )
                }
                context.stroke(
                    Path(value),
                    with: .color(annotationColor.opacity(style.opacity)),
                    style: strokeStyle(for: style, lineWidth: lineWidth)
                )
            }
        case .spotlight:
            let value = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            var mask = Path()
            mask.addRect(rect)
            mask.addRect(value)
            context.fill(mask, with: .color(.black.opacity(0.35 * style.opacity)), style: FillStyle(eoFill: true))
            context.stroke(
                Path(value),
                with: .color(annotationColor.opacity(style.opacity)),
                style: strokeStyle(for: style, lineWidth: lineWidth)
            )
        case .arrow:
            drawArrow(
                from: start,
                to: end,
                style: model.currentStyle,
                lineWidth: lineWidth,
                context: &context
            )
        case .highlighter:
            let value = CGRect(x: min(start.x, end.x), y: min(start.y, end.y), width: abs(end.x - start.x), height: abs(end.y - start.y))
            var highlightContext = context
            highlightContext.blendMode = .multiply
            highlightContext.fill(Path(value), with: .color(style.color.swiftUIColor.opacity(style.opacity)))
        case .line:
            drawLineLike(
                model.tool,
                from: start,
                to: end,
                style: model.currentStyle,
                lineWidth: lineWidth,
                context: &context
            )
        case .pencil:
            drawPencil(
                dragPoints + [end],
                style: model.currentStyle,
                lineWidth: lineWidth,
                context: &context
            )
        case .counter:
            drawCounter(model.nextCounter, at: end, style: model.currentStyle, context: &context)
        case .text, .watermark:
            break
        case .eraser:
            break
        }
    }

    private func draw(
        _ annotation: SmartAnnotation,
        style: SmartAnnotationStyle,
        lineWidth: CGFloat,
        context: inout GraphicsContext,
        in rect: CGRect
    ) {
        switch annotation {
        case .rectangle(let value):
            let denormalized = denormalized(value, in: rect)
            if style.fillEnabled {
                context.fill(
                    Path(denormalized),
                    with: .color(style.color.swiftUIColor.opacity(0.35 * style.opacity))
                )
            }
            context.stroke(
                Path(denormalized),
                with: .color(style.color.swiftUIColor.opacity(style.opacity)),
                style: strokeStyle(for: style, lineWidth: lineWidth)
            )
        case .filledRectangle(let value):
            let denormalized = denormalized(value, in: rect)
            if style.fillEnabled {
                context.fill(
                    Path(denormalized),
                    with: .color(style.color.swiftUIColor.opacity(0.35 * style.opacity))
                )
            }
            context.stroke(
                Path(denormalized),
                with: .color(style.color.swiftUIColor.opacity(style.opacity)),
                style: strokeStyle(for: style, lineWidth: lineWidth)
            )
        case .ellipse(let value):
            let ellipse = denormalized(value, in: rect)
            if style.fillEnabled {
                context.fill(
                    Path(ellipseIn: ellipse),
                    with: .color(style.color.swiftUIColor.opacity(0.35 * style.opacity))
                )
            }
            context.stroke(
                Path(ellipseIn: ellipse),
                with: .color(style.color.swiftUIColor.opacity(style.opacity)),
                style: strokeStyle(for: style, lineWidth: lineWidth)
            )
        case .arrow(let start, let end):
            drawArrow(
                from: denormalized(start, in: rect),
                to: denormalized(end, in: rect),
                style: style,
                lineWidth: lineWidth,
                context: &context
            )
        case .line(let start, let end):
            drawLineLike(
                .line,
                from: denormalized(start, in: rect),
                to: denormalized(end, in: rect),
                style: style,
                lineWidth: lineWidth,
                context: &context
            )
        case .blur(let value):
            let denormalized = denormalized(value, in: rect)
            context.fill(Path(denormalized), with: .color(.gray.opacity(0.35 * style.opacity)))
        case .spotlight(let value):
            var mask = Path()
            mask.addRect(rect)
            mask.addRect(denormalized(value, in: rect))
            context.fill(mask, with: .color(.black.opacity(0.35 * style.opacity)), style: FillStyle(eoFill: true))
            context.stroke(
                Path(denormalized(value, in: rect)),
                with: .color(style.color.swiftUIColor.opacity(style.opacity)),
                style: strokeStyle(for: style, lineWidth: lineWidth)
            )
        case .counter(let value, let point):
            drawCounter(value, at: denormalized(point, in: rect), style: style, context: &context)
        case .highlighter:
            var highlightContext = context
            highlightContext.blendMode = .multiply
            highlightContext.fill(
                Path(denormalized(annotation.normalizedBounds, in: rect)),
                with: .color(style.color.swiftUIColor.opacity(style.opacity))
            )
        case .pencil(let points):
            drawPencil(
                points.map { denormalized($0, in: rect) },
                style: style,
                lineWidth: lineWidth,
                context: &context
            )
        case .text(let text, let point):
            drawTextAnnotation(
                text,
                at: denormalized(point, in: rect),
                style: style,
                in: rect,
                context: &context
            )
        case .watermark(let text, let bounds):
            drawWatermarkAnnotation(
                text,
                in: denormalized(bounds, in: rect),
                style: style,
                canvasWidth: rect.width,
                context: &context
            )
        case .crop:
            break
        }
    }

    private func denormalized(_ value: CGRect, in rect: CGRect) -> CGRect {
        CGRect(x: rect.minX + value.minX * rect.width, y: rect.minY + value.minY * rect.height, width: value.width * rect.width, height: value.height * rect.height)
    }

    /// Text is drawn directly on the screenshot: no background plate, no
    /// capsule. The canvas preview and the committed renderer share this
    /// appearance, so the text does not gain a bubble when it is exported.
    private func drawTextAnnotation(
        _ text: String,
        at point: CGPoint,
        style: SmartAnnotationStyle,
        in rect: CGRect,
        context: inout GraphicsContext
    ) {
        let fontSize = Self.inlineTextFontSize(
            for: style,
            tool: .text,
            imageWidth: CGFloat(image.width),
            displayWidth: rect.width
        )
        context.draw(
            Text(text).font(.system(size: fontSize, weight: .bold))
                .foregroundColor(style.color.swiftUIColor.opacity(style.opacity)),
            at: point,
            anchor: .topLeading
        )
    }

    private func drawWatermarkAnnotation(
        _ text: String,
        in bounds: CGRect,
        style: SmartAnnotationStyle,
        canvasWidth: CGFloat,
        context: inout GraphicsContext
    ) {
        guard !text.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        let fontSize = Self.inlineTextFontSize(
            for: style,
            tool: .watermark,
            imageWidth: CGFloat(image.width),
            displayWidth: canvasWidth
        )
        var local = context
        local.clip(to: Path(bounds))
        local.translateBy(x: bounds.midX, y: bounds.midY)
        local.rotate(by: .degrees(-24))
        local.draw(
            Text(text).font(.system(size: fontSize, weight: .medium))
                .foregroundColor(style.color.swiftUIColor.opacity(style.opacity)),
            at: .zero,
            anchor: .center
        )
    }

    private func denormalized(_ point: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
    }

    private func drawLineLike(
        _ tool: SmartAnnotationTool,
        from start: CGPoint,
        to end: CGPoint,
        style: SmartAnnotationStyle,
        lineWidth: CGFloat,
        context: inout GraphicsContext
    ) {
        var path = Path()
        path.move(to: start)
        path.addLine(to: end)
        let color = style.color.swiftUIColor.opacity(style.opacity)
        context.stroke(path, with: .color(color), style: strokeStyle(for: style, lineWidth: lineWidth))
    }

    private func drawPencil(
        _ points: [CGPoint],
        style: SmartAnnotationStyle,
        lineWidth: CGFloat,
        context: inout GraphicsContext
    ) {
        guard let first = points.first, points.count > 1 else { return }
        var path = Path()
        path.move(to: first)
        for point in points.dropFirst() { path.addLine(to: point) }
        context.stroke(
            path,
            with: .color(style.color.swiftUIColor.opacity(style.opacity)),
            style: strokeStyle(for: style, lineWidth: lineWidth)
        )
    }

    private func drawCounter(_ value: Int, at point: CGPoint, style: SmartAnnotationStyle, context: inout GraphicsContext) {
        let radius: CGFloat = 14 * max(0.75, style.lineWidth / 3)
        let circle = CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2)
        context.fill(Path(ellipseIn: circle), with: .color(style.color.swiftUIColor.opacity(style.opacity)))
        context.draw(Text(String(value)).font(.system(size: 13 * max(0.75, style.lineWidth / 3), weight: .bold)).foregroundColor(.white.opacity(style.opacity)), at: point, anchor: .center)
    }

    private func drawArrow(
        from start: CGPoint,
        to end: CGPoint,
        style: SmartAnnotationStyle,
        lineWidth: CGFloat,
        context: inout GraphicsContext
    ) {
        var path = Path(); path.move(to: start); path.addLine(to: end)
        let angle = atan2(end.y - start.y, end.x - start.x)
        let head: CGFloat = 14
        path.move(to: end); path.addLine(to: CGPoint(x: end.x - head * cos(angle - .pi / 6), y: end.y - head * sin(angle - .pi / 6)))
        path.move(to: end); path.addLine(to: CGPoint(x: end.x - head * cos(angle + .pi / 6), y: end.y - head * sin(angle + .pi / 6)))
        context.stroke(
            path,
            with: .color(style.color.swiftUIColor.opacity(style.opacity)),
            style: strokeStyle(for: style, lineWidth: lineWidth)
        )
    }

    private func strokeStyle(for style: SmartAnnotationStyle, lineWidth: CGFloat) -> StrokeStyle {
        let dash: [CGFloat]
        switch style.lineStyle {
        case .solid: dash = []
        case .dashed: dash = [lineWidth * 4, lineWidth * 3]
        case .dotted: dash = [lineWidth, lineWidth * 2.5]
        }
        return StrokeStyle(
            lineWidth: lineWidth,
            lineCap: .round,
            lineJoin: .round,
            dash: dash
        )
    }

    private func previewLineWidth(for style: SmartAnnotationStyle, in rect: CGRect) -> CGFloat {
        SmartAnnotationRenderer.previewLineWidth(
            style,
            imageWidth: CGFloat(image.width),
            displayWidth: rect.width
        )
    }
}

/// Captures AppKit scroll-wheel events while the pointer is over the
/// annotation canvas.  A transparent SwiftUI gesture does not receive a
/// plain mouse wheel reliably on macOS, so this tiny local monitor keeps the
/// canvas drag gesture intact and gives the editor a deterministic wheel
/// control surface.
@MainActor
private struct AnnotationScrollWheelMonitor: NSViewRepresentable {
    let onScroll: (CGFloat, NSEvent.ModifierFlags) -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onScroll = onScroll
        return view
    }

    func updateNSView(_ nsView: MonitorView, context: Context) {
        nsView.onScroll = onScroll
    }

    @MainActor
    final class MonitorView: NSView {
        var onScroll: ((CGFloat, NSEvent.ModifierFlags) -> Void)?
        private var localMonitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                removeMonitor()
            } else {
                installMonitorIfNeeded()
            }
        }

        override func layout() {
            super.layout()
            installMonitorIfNeeded()
        }

        private func installMonitorIfNeeded() {
            guard localMonitor == nil, let window else { return }
            localMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self,
                      let eventWindow = event.window,
                      eventWindow === window else { return event }
                let point = self.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
                guard self.bounds.contains(point) else { return event }
                let delta = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.deltaY
                guard delta != 0 else { return event }
                self.onScroll?(delta, event.modifierFlags)
                return nil
            }
        }

        private func removeMonitor() {
            if let localMonitor {
                NSEvent.removeMonitor(localMonitor)
                self.localMonitor = nil
            }
        }

    }
}

enum SmartAnnotationRenderer {
    static func render(
        image: CGImage,
        annotations: [SmartAnnotation],
        styles: [SmartAnnotationStyle] = []
    ) -> CGImage? {
        let items = annotations.enumerated().map { index, annotation in
            SmartAnnotationRenderItem(
                annotation: annotation,
                style: styles.indices.contains(index)
                    ? styles[index]
                    : defaultStyle(for: annotation)
            )
        }
        return render(image: image, items: items)
    }

    private static func render(image: CGImage, items: [SmartAnnotationRenderItem]) -> CGImage? {
        let width = image.width
        let height = image.height
        let unitRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        let crop = items.reversed().compactMap { item -> CGRect? in
            guard case .crop(let rect) = item.annotation else { return nil }
            return rect.standardized.intersection(unitRect)
        }.first

        let source: CGImage
        let normalizedCanvas: CGRect
        if let crop, crop.width > 0, crop.height > 0,
           let cropped = image.cropping(to: pixelRect(for: crop, width: width, height: height)) {
            source = cropped
            normalizedCanvas = crop
        } else {
            source = image
            normalizedCanvas = unitRect
        }

        let outputWidth = source.width
        let outputHeight = source.height
        let bounds = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
        guard let context = CGContext(
            data: nil,
            width: outputWidth,
            height: outputHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        context.draw(source, in: bounds)
        context.setLineCap(.round)
        context.setLineJoin(.round)

        for item in items {
            guard case .crop = item.annotation else {
                draw(item.annotation, style: item.style, in: context, bounds: bounds, canvas: normalizedCanvas)
                continue
            }
        }
        return context.makeImage()
    }

    private static func defaultStyle(for annotation: SmartAnnotation) -> SmartAnnotationStyle {
        switch annotation {
        case .rectangle: return .default(for: .rectangle)
        case .filledRectangle: return .default(for: .filledRectangle)
        case .ellipse: return .default(for: .ellipse)
        case .arrow: return .default(for: .arrow)
        case .line: return .default(for: .line)
        case .blur: return .default(for: .blur)
        case .spotlight: return .default(for: .spotlight)
        case .counter: return .default(for: .counter)
        case .highlighter: return .default(for: .highlighter)
        case .pencil: return .default(for: .pencil)
        case .text: return .default(for: .text)
        case .watermark: return .default(for: .watermark)
        case .crop: return .default(for: .crop)
        }
    }

    private static func pixelRect(for normalized: CGRect, width: Int, height: Int) -> CGRect {
        let minX = (normalized.minX * CGFloat(width)).rounded()
        let minY = ((1 - normalized.maxY) * CGFloat(height)).rounded()
        let maxX = (normalized.maxX * CGFloat(width)).rounded()
        let maxY = ((1 - normalized.minY) * CGFloat(height)).rounded()
        return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
    }

    private static func rect(_ normalized: CGRect, in bounds: CGRect, canvas: CGRect) -> CGRect {
        let value = normalized.standardized
        let x = (value.minX - canvas.minX) / canvas.width
        let y = (value.minY - canvas.minY) / canvas.height
        return CGRect(
            x: x * bounds.width,
            y: (1 - y - value.height / canvas.height) * bounds.height,
            width: value.width / canvas.width * bounds.width,
            height: value.height / canvas.height * bounds.height
        )
    }

    private static func point(_ normalized: CGPoint, in bounds: CGRect, canvas: CGRect) -> CGPoint {
        let x = (normalized.x - canvas.minX) / canvas.width
        let y = (normalized.y - canvas.minY) / canvas.height
        return CGPoint(x: x * bounds.width, y: (1 - y) * bounds.height)
    }

    private static func points(_ values: [CGPoint], in bounds: CGRect, canvas: CGRect) -> [CGPoint] {
        values.map { point($0, in: bounds, canvas: canvas) }
    }

    static func renderedLineWidth(_ style: SmartAnnotationStyle, outputWidth: CGFloat) -> CGFloat {
        max(1, style.lineWidth * max(1, outputWidth / 350))
    }

    static func previewLineWidth(
        _ style: SmartAnnotationStyle,
        imageWidth: CGFloat,
        displayWidth: CGFloat
    ) -> CGFloat {
        guard imageWidth > 0, displayWidth > 0 else { return style.lineWidth }
        let renderedWidth = renderedLineWidth(style, outputWidth: imageWidth)
        return renderedWidth * displayWidth / imageWidth
    }

    private static func scaledLineWidth(_ style: SmartAnnotationStyle, in bounds: CGRect) -> CGFloat {
        renderedLineWidth(style, outputWidth: bounds.width)
    }

    private static func color(_ color: NSColor, opacity: CGFloat) -> CGColor {
        color.withAlphaComponent(color.alphaComponent * opacity).cgColor
    }

    private static func color(_ color: SmartAnnotationColor, opacity: CGFloat) -> CGColor {
        color.nsColor.withAlphaComponent(opacity).cgColor
    }

    private static func applyStrokeStyle(
        _ context: CGContext,
        style: SmartAnnotationStyle,
        lineWidth: CGFloat
    ) {
        context.setLineWidth(lineWidth)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        switch style.lineStyle {
        case .solid:
            context.setLineDash(phase: 0, lengths: [])
        case .dashed:
            context.setLineDash(phase: 0, lengths: [lineWidth * 4, lineWidth * 3])
        case .dotted:
            context.setLineDash(phase: 0, lengths: [lineWidth, lineWidth * 2.5])
        }
    }

    private static func draw(
        _ annotation: SmartAnnotation,
        style: SmartAnnotationStyle,
        in context: CGContext,
        bounds: CGRect,
        canvas: CGRect
    ) {
        let lineWidth = scaledLineWidth(style, in: bounds)
        switch annotation {
        case .rectangle(let value):
            let target = rect(value, in: bounds, canvas: canvas)
            context.saveGState()
            if style.fillEnabled {
                context.setFillColor(color(style.color, opacity: style.opacity * 0.35))
                context.fill(target)
            }
            context.setStrokeColor(color(style.color, opacity: style.opacity))
            applyStrokeStyle(context, style: style, lineWidth: lineWidth)
            context.stroke(target)
            context.restoreGState()
        case .filledRectangle(let value):
            let target = rect(value, in: bounds, canvas: canvas)
            context.saveGState()
            if style.fillEnabled {
                context.setFillColor(color(style.color, opacity: style.opacity * 0.35))
                context.fill(target)
            }
            context.setStrokeColor(color(style.color, opacity: style.opacity))
            applyStrokeStyle(context, style: style, lineWidth: lineWidth)
            context.stroke(target)
            context.restoreGState()
        case .ellipse(let value):
            let target = rect(value, in: bounds, canvas: canvas)
            context.saveGState()
            if style.fillEnabled {
                context.setFillColor(color(style.color, opacity: style.opacity * 0.35))
                context.fillEllipse(in: target)
            }
            context.setStrokeColor(color(style.color, opacity: style.opacity))
            applyStrokeStyle(context, style: style, lineWidth: lineWidth)
            context.strokeEllipse(in: target)
            context.restoreGState()
        case .arrow(let start, let end):
            drawArrow(
                from: point(start, in: bounds, canvas: canvas),
                to: point(end, in: bounds, canvas: canvas),
                in: context,
                width: bounds.width,
                style: style,
                lineWidth: lineWidth
            )
        case .line(let start, let end):
            drawLine(
                from: point(start, in: bounds, canvas: canvas),
                to: point(end, in: bounds, canvas: canvas),
                in: context,
                style: style,
                lineWidth: lineWidth
            )
        case .blur(let value):
            applyBlur(to: context, rect: rect(value, in: bounds, canvas: canvas), bounds: bounds, style: style)
        case .spotlight(let value):
            let target = rect(value, in: bounds, canvas: canvas)
            context.saveGState()
            context.setFillColor(color(NSColor.black, opacity: style.opacity * 0.46))
            context.addRect(bounds)
            context.addRect(target)
            context.drawPath(using: .eoFill)
            context.setStrokeColor(color(style.color, opacity: style.opacity))
            applyStrokeStyle(context, style: style, lineWidth: lineWidth)
            context.stroke(target)
            context.restoreGState()
        case .counter(let value, let location):
            drawCounter(
                value,
                at: point(location, in: bounds, canvas: canvas),
                in: context,
                width: bounds.width,
                style: style
            )
        case .highlighter:
            context.saveGState()
            context.setBlendMode(.multiply)
            context.setFillColor(color(style.color, opacity: style.opacity))
            context.fill(rect(annotation.normalizedBounds, in: bounds, canvas: canvas))
            context.restoreGState()
        case .pencil(let values):
            let values = points(values, in: bounds, canvas: canvas)
            guard let first = values.first, values.count > 1 else { return }
            context.saveGState()
            context.setStrokeColor(color(style.color, opacity: style.opacity))
            applyStrokeStyle(context, style: style, lineWidth: lineWidth)
            context.move(to: first)
            for value in values.dropFirst() { context.addLine(to: value) }
            context.strokePath()
            context.restoreGState()
        case .text(let text, let location):
            drawText(
                text,
                at: point(location, in: bounds, canvas: canvas),
                in: context,
                color: style.color.nsColor,
                width: bounds.width,
                style: style
            )
        case .watermark(let text, let value):
            drawWatermark(
                text,
                in: rect(value, in: bounds, canvas: canvas),
                in: context,
                width: bounds.width,
                style: style
            )
        case .crop:
            break
        }
    }

    private static func drawLine(
        from start: CGPoint,
        to end: CGPoint,
        in context: CGContext,
        style: SmartAnnotationStyle,
        lineWidth: CGFloat
    ) {
        context.saveGState()
        context.setStrokeColor(color(style.color, opacity: style.opacity))
        applyStrokeStyle(context, style: style, lineWidth: lineWidth)
        context.move(to: start)
        context.addLine(to: end)
        context.strokePath()
        context.restoreGState()
    }

    private static func drawArrow(
        from start: CGPoint,
        to end: CGPoint,
        in context: CGContext,
        width: CGFloat,
        style: SmartAnnotationStyle,
        lineWidth: CGFloat
    ) {
        let angle = atan2(end.y - start.y, end.x - start.x)
        let head = max(14, width / 45)
        context.saveGState()
        context.setStrokeColor(color(style.color, opacity: style.opacity))
        applyStrokeStyle(context, style: style, lineWidth: lineWidth)
        context.move(to: start)
        context.addLine(to: end)
        context.move(to: end)
        context.addLine(to: CGPoint(x: end.x - head * cos(angle - .pi / 6), y: end.y - head * sin(angle - .pi / 6)))
        context.move(to: end)
        context.addLine(to: CGPoint(x: end.x - head * cos(angle + .pi / 6), y: end.y - head * sin(angle + .pi / 6)))
        context.strokePath()
        context.restoreGState()
    }

    private static func drawCounter(
        _ value: Int,
        at point: CGPoint,
        in context: CGContext,
        width: CGFloat,
        style: SmartAnnotationStyle
    ) {
        let radius = max(14, width / 55) * max(0.75, style.lineWidth / 3)
        context.saveGState()
        context.setFillColor(color(style.color, opacity: style.opacity))
        context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
        drawText(String(value), at: point, in: context, color: .white, width: width, style: style, counter: true)
        context.restoreGState()
    }

    private static func drawText(
        _ text: String,
        at point: CGPoint,
        in context: CGContext,
        color: NSColor,
        width: CGFloat,
        style: SmartAnnotationStyle,
        counter: Bool = false
    ) {
        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let sizeScale = max(0.75, min(1.5, style.lineWidth / 3))
        let baseFontSize = counter ? max(12, width / 70) : max(18, width / 35)
        let fontSize = baseFontSize * sizeScale * style.textScale
        let attributes: [NSAttributedString.Key: Any] = [
            .font: counter
                ? NSFont.boldSystemFont(ofSize: fontSize)
                : NSFont.boldSystemFont(ofSize: fontSize),
            .foregroundColor: color.withAlphaComponent(color.alphaComponent * style.opacity)
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let originY = counter ? point.y - size.height / 2 : point.y - size.height
        // Text is drawn directly on the pixels. There is deliberately no white
        // capsule behind it: the annotation is just the glyphs the user typed.
        (text as NSString).draw(at: CGPoint(x: point.x, y: originY), withAttributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func drawWatermark(
        _ text: String,
        in bounds: CGRect,
        in context: CGContext,
        width: CGFloat,
        style: SmartAnnotationStyle
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, bounds.width > 0, bounds.height > 0 else { return }

        let graphics = NSGraphicsContext(cgContext: context, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let sizeScale = max(0.75, min(1.5, style.lineWidth / 3))
        let fontSize = max(24, width / 32) * sizeScale * style.textScale
        let textColor = style.color.nsColor.withAlphaComponent(
            style.color.nsColor.alphaComponent * style.opacity
        )
        let shadow = NSShadow()
        shadow.shadowBlurRadius = max(1, fontSize * 0.04)
        shadow.shadowOffset = .zero
        shadow.shadowColor = NSColor.black.withAlphaComponent(
            min(style.opacity * 0.35, 0.12)
        )
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .medium),
            .foregroundColor: textColor,
            .kern: fontSize * 0.04,
            .shadow: shadow,
        ]
        let size = (trimmed as NSString).size(withAttributes: attributes)

        context.saveGState()
        context.clip(to: bounds)
        context.translateBy(x: bounds.midX, y: bounds.midY)
        context.rotate(by: -24 * CGFloat.pi / 180)
        (trimmed as NSString).draw(
            at: CGPoint(x: -size.width / 2, y: -size.height / 2),
            withAttributes: attributes
        )
        context.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func applyBlur(
        to context: CGContext,
        rect: CGRect,
        bounds: CGRect,
        style: SmartAnnotationStyle
    ) {
        guard rect.width > 0, rect.height > 0, let current = context.makeImage() else { return }
        let input = CIImage(cgImage: current)
        guard let filter = CIFilter(name: "CIGaussianBlur") else { return }
        filter.setValue(input, forKey: kCIInputImageKey)
        let blurRadius = max(2, bounds.width / 240 * style.lineWidth)
        filter.setValue(blurRadius, forKey: kCIInputRadiusKey)
        let ciContext = CIContext(options: [.cacheIntermediates: false])
        let extent = CGRect(x: 0, y: 0, width: current.width, height: current.height)
        guard let output = filter.outputImage?.cropped(to: extent),
              let blurred = ciContext.createCGImage(output, from: extent) else { return }
        context.saveGState()
        context.addRect(rect)
        context.clip()
        context.setAlpha(style.opacity)
        context.draw(blurred, in: bounds)
        context.restoreGState()
    }
}
