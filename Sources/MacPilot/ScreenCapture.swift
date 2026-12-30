// ScreenCapture.swift
// Periodic screenshot capture with busy/idle scheduling and high-efficiency HEIC encoding.

import AppKit
import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import OSLog
@preconcurrency import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers
import Vision

// MARK: - Image Format

enum ScreenCaptureImageFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case heic
    case jpeg
    case png

    var id: String { rawValue }

    var utType: UTType {
        switch self {
        case .heic: return .heic
        case .jpeg: return .jpeg
        case .png: return .png
        }
    }

    var fileExtension: String {
        switch self {
        case .heic: return "heic"
        case .jpeg: return "jpg"
        case .png: return "png"
        }
    }

    var supportsQuality: Bool { self != .png }
}

// MARK: - Pin Corner Style

/// Corner geometry of a pinned screenshot ("贴图") window. `rounded` keeps the
/// native window radius; `square` removes the rounding from the image clip and
/// from the window's own shadow.
enum ScreenCapturePinCornerStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case rounded
    case square

    var id: String { rawValue }

    var cornerRadius: CGFloat {
        switch self {
        case .rounded: return NSWindow.defaultCornerRadius
        case .square: return 0
        }
    }
}

// MARK: - Settings

struct ScreenCaptureSettings: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var screenshotEnabled: Bool
    var outputFolder: String
    var busyStartHour: Int
    var busyEndHour: Int
    var busyIntervalMinutes: Int
    var idleIntervalMinutes: Int
    var imageFormat: ScreenCaptureImageFormat
    var quality: Double
    var maxRetentionDays: Int
    var captureAllDisplays: Bool
    var showsCursor: Bool
    var smartCaptureEnabled: Bool
    var smartCaptureShortcut: SmartCaptureShortcutBinding
    var areaCaptureShortcut: SmartCaptureShortcutBinding
    var repeatAreaCaptureShortcut: SmartCaptureShortcutBinding
    var delayedAreaCaptureShortcut: SmartCaptureShortcutBinding
    var delayedCaptureSeconds: Int
    var applicationWindowCaptureShortcut: SmartCaptureShortcutBinding
    var fullscreenCaptureShortcut: SmartCaptureShortcutBinding
    var activeWindowCaptureShortcut: SmartCaptureShortcutBinding
    var areaAnnotateShortcut: SmartCaptureShortcutBinding
    var ocrShortcut: SmartCaptureShortcutBinding
    var scrollingCaptureShortcut: SmartCaptureShortcutBinding
    var objectCutoutShortcut: SmartCaptureShortcutBinding
    var pinCaptureShortcut: SmartCaptureShortcutBinding
    var postSelectionPinShortcut: SmartCaptureShortcutBinding
    /// 截图后是否自动写入保存文件夹。关闭后截图只保留剪贴板、快捷操作与贴图。
    var saveAfterCapture: Bool
    var copyAfterCapture: Bool
    var showQuickAccess: Bool
    var pinAfterCapture: Bool
    /// 贴图窗口的边角形状：圆角（系统窗口半径）或直角。
    var pinCornerStyle: ScreenCapturePinCornerStyle
    var imageHosting: ImageHostingSettings
    /// Per-capture-mode overrides for the four post-capture switches. Empty by
    /// default, which keeps the legacy global behaviour byte-for-byte.
    var postCaptureConfiguration: PostCaptureConfiguration

    init(
        isEnabled: Bool = false,
        screenshotEnabled: Bool = true,
        outputFolder: String = "",
        busyStartHour: Int = 9,
        busyEndHour: Int = 18,
        busyIntervalMinutes: Int = 10,
        idleIntervalMinutes: Int = 30,
        imageFormat: ScreenCaptureImageFormat = .heic,
        quality: Double = 0.7,
        maxRetentionDays: Int = 30,
        captureAllDisplays: Bool = false,
        showsCursor: Bool = true,
        smartCaptureEnabled: Bool = true,
        smartCaptureShortcut: SmartCaptureShortcutBinding = .default,
        areaCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.area.defaultBinding,
        repeatAreaCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.repeatArea.defaultBinding,
        delayedAreaCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.delayedArea.defaultBinding,
        delayedCaptureSeconds: Int = 5,
        applicationWindowCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.applicationWindow.defaultBinding,
        fullscreenCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.fullscreen.defaultBinding,
        activeWindowCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.activeWindow.defaultBinding,
        areaAnnotateShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.areaAnnotate.defaultBinding,
        ocrShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.ocr.defaultBinding,
        scrollingCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.scrolling.defaultBinding,
        objectCutoutShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.objectCutout.defaultBinding,
        pinCaptureShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.pin.defaultBinding,
        postSelectionPinShortcut: SmartCaptureShortcutBinding = ScreenCaptureShortcutKind.postSelectionPin.defaultBinding,
        saveAfterCapture: Bool = true,
        copyAfterCapture: Bool = true,
        showQuickAccess: Bool = true,
        pinAfterCapture: Bool = false,
        pinCornerStyle: ScreenCapturePinCornerStyle = .rounded,
        imageHosting: ImageHostingSettings = ImageHostingSettings(),
        postCaptureConfiguration: PostCaptureConfiguration = PostCaptureConfiguration(),
        migrateLegacyScreenshotShortcuts: Bool = false
    ) {
        self.isEnabled = isEnabled
        self.screenshotEnabled = screenshotEnabled
        self.outputFolder = outputFolder
        self.busyStartHour = max(0, min(23, busyStartHour))
        self.busyEndHour = max(0, min(23, busyEndHour))
        self.busyIntervalMinutes = max(1, busyIntervalMinutes)
        self.idleIntervalMinutes = max(1, idleIntervalMinutes)
        self.imageFormat = imageFormat
        self.quality = max(0.05, min(1.0, quality))
        self.maxRetentionDays = max(0, maxRetentionDays)
        self.captureAllDisplays = captureAllDisplays
        self.showsCursor = showsCursor
        self.smartCaptureEnabled = smartCaptureEnabled
        self.smartCaptureShortcut = smartCaptureShortcut.isValid ? smartCaptureShortcut : .default
        let safeAreaShortcut = areaCaptureShortcut.isValid ? areaCaptureShortcut : ScreenCaptureShortcutKind.area.defaultBinding
        let safeRepeatAreaShortcut = repeatAreaCaptureShortcut.isValid ? repeatAreaCaptureShortcut : ScreenCaptureShortcutKind.repeatArea.defaultBinding
        let safeFullscreenShortcut = fullscreenCaptureShortcut.isValid ? fullscreenCaptureShortcut : ScreenCaptureShortcutKind.fullscreen.defaultBinding
        self.areaCaptureShortcut = migrateLegacyScreenshotShortcuts
            ? ScreenCaptureShortcutKind.area.migratedBinding(safeAreaShortcut)
            : safeAreaShortcut
        self.repeatAreaCaptureShortcut = migrateLegacyScreenshotShortcuts
            ? ScreenCaptureShortcutKind.repeatArea.migratedBinding(safeRepeatAreaShortcut)
            : safeRepeatAreaShortcut
        self.delayedAreaCaptureShortcut = delayedAreaCaptureShortcut.isValid ? delayedAreaCaptureShortcut : ScreenCaptureShortcutKind.delayedArea.defaultBinding
        self.delayedCaptureSeconds = max(1, min(60, delayedCaptureSeconds))
        self.applicationWindowCaptureShortcut = applicationWindowCaptureShortcut.isValid ? applicationWindowCaptureShortcut : ScreenCaptureShortcutKind.applicationWindow.defaultBinding
        self.fullscreenCaptureShortcut = migrateLegacyScreenshotShortcuts
            ? ScreenCaptureShortcutKind.fullscreen.migratedBinding(safeFullscreenShortcut)
            : safeFullscreenShortcut
        self.activeWindowCaptureShortcut = activeWindowCaptureShortcut.isValid ? activeWindowCaptureShortcut : ScreenCaptureShortcutKind.activeWindow.defaultBinding
        self.areaAnnotateShortcut = areaAnnotateShortcut.isValid ? areaAnnotateShortcut : ScreenCaptureShortcutKind.areaAnnotate.defaultBinding
        self.ocrShortcut = ocrShortcut.isValid ? ocrShortcut : ScreenCaptureShortcutKind.ocr.defaultBinding
        self.scrollingCaptureShortcut = scrollingCaptureShortcut.isValid ? scrollingCaptureShortcut : ScreenCaptureShortcutKind.scrolling.defaultBinding
        self.objectCutoutShortcut = objectCutoutShortcut.isValid ? objectCutoutShortcut : ScreenCaptureShortcutKind.objectCutout.defaultBinding
        self.pinCaptureShortcut = pinCaptureShortcut.isValid ? pinCaptureShortcut : ScreenCaptureShortcutKind.pin.defaultBinding
        self.postSelectionPinShortcut = postSelectionPinShortcut.isValid && !postSelectionPinShortcut.conflictsWithSelectionAction
            ? postSelectionPinShortcut : ScreenCaptureShortcutKind.postSelectionPin.defaultBinding
        self.saveAfterCapture = saveAfterCapture
        self.copyAfterCapture = copyAfterCapture
        self.showQuickAccess = showQuickAccess
        self.pinAfterCapture = pinAfterCapture
        self.pinCornerStyle = pinCornerStyle
        self.imageHosting = imageHosting
        self.postCaptureConfiguration = postCaptureConfiguration.sanitized()
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled, outputFolder, busyStartHour, busyEndHour
        case busyIntervalMinutes, idleIntervalMinutes, imageFormat, quality
        case maxRetentionDays, captureAllDisplays, showsCursor, smartCaptureEnabled
        case smartCaptureShortcut, areaCaptureShortcut, repeatAreaCaptureShortcut, delayedAreaCaptureShortcut, delayedCaptureSeconds, applicationWindowCaptureShortcut, fullscreenCaptureShortcut, activeWindowCaptureShortcut, areaAnnotateShortcut, ocrShortcut, scrollingCaptureShortcut, objectCutoutShortcut, pinCaptureShortcut, postSelectionPinShortcut
        case screenshotEnabled
        case saveAfterCapture, copyAfterCapture, showQuickAccess, pinAfterCapture, pinCornerStyle, imageHosting
        case postCaptureConfiguration
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            isEnabled: try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false,
            screenshotEnabled: try c.decodeIfPresent(Bool.self, forKey: .screenshotEnabled) ?? true,
            outputFolder: try c.decodeIfPresent(String.self, forKey: .outputFolder) ?? "",
            busyStartHour: try c.decodeIfPresent(Int.self, forKey: .busyStartHour) ?? 9,
            busyEndHour: try c.decodeIfPresent(Int.self, forKey: .busyEndHour) ?? 18,
            busyIntervalMinutes: try c.decodeIfPresent(Int.self, forKey: .busyIntervalMinutes) ?? 10,
            idleIntervalMinutes: try c.decodeIfPresent(Int.self, forKey: .idleIntervalMinutes) ?? 30,
            imageFormat: try c.decodeIfPresent(ScreenCaptureImageFormat.self, forKey: .imageFormat) ?? .heic,
            quality: try c.decodeIfPresent(Double.self, forKey: .quality) ?? 0.7,
            maxRetentionDays: try c.decodeIfPresent(Int.self, forKey: .maxRetentionDays) ?? 30,
            captureAllDisplays: try c.decodeIfPresent(Bool.self, forKey: .captureAllDisplays) ?? false,
            showsCursor: try c.decodeIfPresent(Bool.self, forKey: .showsCursor) ?? true,
            smartCaptureEnabled: try c.decodeIfPresent(Bool.self, forKey: .smartCaptureEnabled) ?? true,
            smartCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .smartCaptureShortcut) ?? .default,
            areaCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .areaCaptureShortcut) ?? ScreenCaptureShortcutKind.area.defaultBinding,
            repeatAreaCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .repeatAreaCaptureShortcut) ?? ScreenCaptureShortcutKind.repeatArea.defaultBinding,
            delayedAreaCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .delayedAreaCaptureShortcut) ?? ScreenCaptureShortcutKind.delayedArea.defaultBinding,
            delayedCaptureSeconds: try c.decodeIfPresent(Int.self, forKey: .delayedCaptureSeconds) ?? 5,
            applicationWindowCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .applicationWindowCaptureShortcut) ?? ScreenCaptureShortcutKind.applicationWindow.defaultBinding,
            fullscreenCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .fullscreenCaptureShortcut) ?? ScreenCaptureShortcutKind.fullscreen.defaultBinding,
            activeWindowCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .activeWindowCaptureShortcut) ?? ScreenCaptureShortcutKind.activeWindow.defaultBinding,
            areaAnnotateShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .areaAnnotateShortcut) ?? ScreenCaptureShortcutKind.areaAnnotate.defaultBinding,
            ocrShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .ocrShortcut) ?? ScreenCaptureShortcutKind.ocr.defaultBinding,
            scrollingCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .scrollingCaptureShortcut) ?? ScreenCaptureShortcutKind.scrolling.defaultBinding,
            objectCutoutShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .objectCutoutShortcut) ?? ScreenCaptureShortcutKind.objectCutout.defaultBinding,
            pinCaptureShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .pinCaptureShortcut) ?? ScreenCaptureShortcutKind.pin.defaultBinding,
            postSelectionPinShortcut: try c.decodeIfPresent(SmartCaptureShortcutBinding.self, forKey: .postSelectionPinShortcut) ?? ScreenCaptureShortcutKind.postSelectionPin.defaultBinding,
            saveAfterCapture: try c.decodeIfPresent(Bool.self, forKey: .saveAfterCapture) ?? true,
            copyAfterCapture: try c.decodeIfPresent(Bool.self, forKey: .copyAfterCapture) ?? true,
            showQuickAccess: try c.decodeIfPresent(Bool.self, forKey: .showQuickAccess) ?? true,
            pinAfterCapture: try c.decodeIfPresent(Bool.self, forKey: .pinAfterCapture) ?? false,
            pinCornerStyle: try c.decodeIfPresent(ScreenCapturePinCornerStyle.self, forKey: .pinCornerStyle) ?? .rounded,
            imageHosting: try c.decodeIfPresent(ImageHostingSettings.self, forKey: .imageHosting) ?? ImageHostingSettings(),
            postCaptureConfiguration: try c.decodeIfPresent(PostCaptureConfiguration.self, forKey: .postCaptureConfiguration) ?? PostCaptureConfiguration(),
            migrateLegacyScreenshotShortcuts: true
        )
    }

    /// Whether the given hour (0–23) falls within the busy period.
    func isBusyHour(_ hour: Int) -> Bool {
        if busyStartHour == busyEndHour { return false }
        if busyStartHour < busyEndHour {
            return hour >= busyStartHour && hour < busyEndHour
        }
        // Wraps past midnight, e.g. 22 -> 6.
        return hour >= busyStartHour || hour < busyEndHour
    }

    /// Interval in minutes for the current time.
    func currentIntervalMinutes(at date: Date = Date()) -> Int {
        let hour = Calendar.current.component(.hour, from: date)
        return isBusyHour(hour) ? busyIntervalMinutes : idleIntervalMinutes
    }

    var isOutputFolderValid: Bool {
        let trimmed = outputFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}

// MARK: - Errors

enum ScreenCaptureError: LocalizedError {
    case noOutputFolder
    case outputFolderUnavailable
    case noDisplayFound
    case permissionRequired
    case captureFailed(String)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .noOutputFolder: return "No output folder selected."
        case .outputFolderUnavailable: return "The output folder is unavailable."
        case .noDisplayFound: return "No display was found to capture."
        case .permissionRequired: return "Screen Recording permission is required to capture the screen."
        // Every throw site already passes a localized detail (AppText); wrapping
        // it again showed "Screen capture failed: <Chinese>" in the Chinese UI.
        case .captureFailed(let detail): return detail
        case .encodingFailed: return "Failed to encode the screenshot image."
        }
    }
}

struct SendableScreenCaptureImage: @unchecked Sendable {
    let value: CGImage
}

struct ScreenCaptureSaveConfiguration: Sendable {
    let outputFolder: String
    let imageFormat: ScreenCaptureImageFormat
    let quality: Double
}

struct ScreenCaptureSavedImage: Sendable {
    let url: URL
    let size: Int64
}

private struct ScreenCaptureScheduledBatch: Sendable {
    let savedImages: [ScreenCaptureSavedImage]
    let missingDisplayIDs: [CGDirectDisplayID]
}

struct CapturedArtifactOutcome: Sendable {
    let url: URL
    let byteCount: Int64
    let isTemporary: Bool
    /// Non-nil when the permanent write failed and a temporary file was kept.
    let warning: String?

    func satisfiesDestination(for intent: CaptureDeliveryIntent) -> Bool {
        switch intent {
        case .explicitSave, .annotatedSave: return !isTemporary
        case .automatic, .explicitCopy, .explicitPin: return true
        }
    }
}

struct ScreenCaptureStorageStatistics: Sendable {
    var bytes: Int64 = 0
    var count = 0
    var deletedURLs: [URL] = []
}

private struct ScreenCaptureMediaMetadata: Sendable {
    let width: Int
    let height: Int
    let duration: TimeInterval?
    let byteCount: Int64
    let kind: SmartCaptureHistoryKind
}

/// Coordinates the capture and persistence of display images.
///
/// This is deliberately kept separate from ScreenCaptureKit so the image
/// lifetime policy can be tested without requiring screen-recording access.
struct ScreenCaptureImageCapturePipeline {
    struct Batch<Saved: Sendable>: Sendable {
        let savedImages: [Saved]
        let missingDisplayIndices: [Int]
    }

    @MainActor
    static func captureAndSave<Image: Sendable, Saved: Sendable>(
        displayIndices: Range<Int>,
        multiDisplay: Bool,
        capture: (Int) async throws -> Image?,
        save: @escaping @Sendable (Image, Int?) throws -> Saved
    ) async throws -> Batch<Saved> {
        var savedImages: [Saved] = []
        var missingDisplayIndices: [Int] = []
        for index in displayIndices {
            guard let image = try await capture(index) else {
                missingDisplayIndices.append(index)
                continue
            }
            let displayIndex = multiDisplay ? index : nil
            let savedImage = try await Task.detached(priority: .utility) {
                try autoreleasepool {
                    try save(image, displayIndex)
                }
            }.value
            savedImages.append(savedImage)
        }
        return Batch(savedImages: savedImages, missingDisplayIndices: missingDisplayIndices)
    }
}

enum ScreenCaptureDisplayPixelSizer {
    static func pixelSize(
        forDisplayID displayID: CGDirectDisplayID,
        screens: [CaptureScreenInfo],
        pointPixelScale: CGFloat? = nil
    ) -> CGSize? {
        guard let screen = screens.first(where: { $0.displayID == displayID }) else { return nil }
        return CaptureDisplayResolver.pixelSize(for: screen, pointPixelScale: pointPixelScale)
    }
}

enum ScreenCaptureChromeExclusion {
    static func excludedWindowIDs(
        available: [CGWindowID],
        registered: Set<CGWindowID>
    ) -> [CGWindowID] {
        available.filter { registered.contains($0) }
    }
}

enum ScreenCaptureRetentionPolicy: Sendable, Equatable {
    case scheduled
    case preserve
}

// Only scheduled captures created here are eligible for retention. A copy,
// replacement, edit, or volume without xattr support defaults to preservation.
enum ScheduledCaptureOwnership {
    // Versioned ownership marker. The legacy key was written by every save
    // (including manual ones), so it is never trusted for deletion; clearing
    // removes both so an edited or re-saved file loses scheduled ownership.
    private static let key = "com.misswell.macpilot.scheduled-capture.v2"
    private static let legacyKey = "com.misswell.macpilot.scheduled-capture"

    private static func identity(_ url: URL) -> Data? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        return Data("\(inode):\(modified.timeIntervalSince1970):\(url.lastPathComponent)".utf8)
    }

    static func mark(_ url: URL) {
        guard let data = identity(url) else { return }
        _ = data.withUnsafeBytes {
            setxattr(url.path, key, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
    }

    static func clear(at url: URL) {
        _ = removexattr(url.path, key, XATTR_NOFOLLOW)
        _ = removexattr(url.path, legacyKey, XATTR_NOFOLLOW)
    }

    static func matches(_ url: URL) -> Bool {
        guard let expected = identity(url) else { return false }
        var actual = Data(count: expected.count)
        let length = actual.withUnsafeMutableBytes {
            getxattr(url.path, key, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        return length == expected.count && actual == expected
    }
}

enum ScreenCaptureStorage {
    private static let imageExtensions: Set<String> = ["heic", "jpg", "jpeg", "png"]

    static func save(
        image: SendableScreenCaptureImage,
        displayIndex: Int?,
        date: Date,
        configuration: ScreenCaptureSaveConfiguration,
        retention: ScreenCaptureRetentionPolicy
    ) throws -> ScreenCaptureSavedImage {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: configuration.outputFolder,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw ScreenCaptureError.outputFolderUnavailable
        }

        let dayFormatter = DateFormatter()
        dayFormatter.dateFormat = "yyyy-MM-dd"
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.timeZone = .current
        let dayURL = URL(fileURLWithPath: configuration.outputFolder)
            .appendingPathComponent(dayFormatter.string(from: date), isDirectory: true)
        try FileManager.default.createDirectory(at: dayURL, withIntermediateDirectories: true)

        let fileFormatter = DateFormatter()
        fileFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        fileFormatter.locale = Locale(identifier: "en_US_POSIX")
        fileFormatter.timeZone = .current
        var baseName = "MacPilot_\(fileFormatter.string(from: date))"
        if let displayIndex { baseName += "_display\(displayIndex + 1)" }
        // Route every persist through the one artifact store: it encodes into a
        // staging file, validates the decoded size, then commits atomically. A
        // failure therefore leaves neither a partial file nor a stray staging
        // file, which direct CGImageDestination writes could not guarantee.
        let artifact: CaptureArtifact
        do {
            artifact = try CaptureArtifactStore.shared.write(.init(
                captureID: UUID(),
                image: image,
                directory: dayURL,
                baseName: baseName,
                format: configuration.imageFormat,
                quality: configuration.quality,
                isTemporary: false
            ))
        } catch {
            throw ScreenCaptureError.encodingFailed
        }
        if retention == .scheduled {
            ScheduledCaptureOwnership.mark(artifact.url)
        }
        return ScreenCaptureSavedImage(url: artifact.url, size: artifact.byteCount)
    }

    static func replace(
        image: SendableScreenCaptureImage,
        at url: URL,
        configuration: ScreenCaptureSaveConfiguration
    ) throws -> Int64 {
        try autoreleasepool {
            let artifact = try CaptureArtifactStore.shared.write(
                to: url,
                image: image,
                format: configuration.imageFormat,
                quality: configuration.quality
            )
            ScheduledCaptureOwnership.clear(at: url)
            return artifact.byteCount
        }
    }

    static func statistics(at folderURL: URL) -> ScreenCaptureStorageStatistics {
        var statistics = ScreenCaptureStorageStatistics()
        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [],
            errorHandler: nil
        ) else {
            return statistics
        }

        for case let fileURL as URL in enumerator {
            autoreleasepool {
                guard let values = try? fileURL.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                ), values.isRegularFile == true, values.isSymbolicLink != true else { return }
                statistics.bytes += Int64(values.fileSize ?? 0)
                if isGeneratedScreenshot(fileURL) {
                    statistics.count += 1
                }
            }
        }
        return statistics
    }

    private static func isGeneratedScreenshot(_ url: URL) -> Bool {
        guard imageExtensions.contains(url.pathExtension.lowercased()) else { return false }
        let name = url.lastPathComponent
        return name.hasPrefix("MacPilot_") || name.hasPrefix("MacPilotCapture")
    }

    /// `/var` and `/private/var` (and user symlinks) must identify the same
    /// file when cleanup syncs history and Quick Access cards. Resolve the
    /// parent directory so the identity remains stable after the file is gone.
    static func canonicalFileURL(_ url: URL) -> URL {
        let standardized = url.standardizedFileURL
        let parent = standardized.deletingLastPathComponent()
        guard parent.path != standardized.path else {
            return standardized.resolvingSymlinksInPath().standardizedFileURL
        }
        let resolvedParent = parent.resolvingSymlinksInPath().standardizedFileURL
        return resolvedParent.appendingPathComponent(standardized.lastPathComponent)
    }

    static func cleanup(
        folder: String,
        maximumAgeInDays: Int,
        now: Date = Date()
    ) async -> ScreenCaptureStorageStatistics {
        var deleted = ScreenCaptureStorageStatistics()
        guard maximumAgeInDays > 0 else { return deleted }
        let folderURL = URL(fileURLWithPath: folder)
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        guard let dayURLs = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return deleted }

        for dayURL in dayURLs {
            let values = try? dayURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values?.isDirectory == true, values?.isSymbolicLink == false,
                  let dayDate = formatter.date(from: dayURL.lastPathComponent) else { continue }
            let daysOld = calendar.dateComponents([.day], from: dayDate, to: now).day ?? 0
            guard daysOld > maximumAgeInDays else { continue }
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dayURL, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.lastPathComponent.hasPrefix("MacPilot_") {
                guard imageExtensions.contains(file.pathExtension.lowercased()),
                      ScheduledCaptureOwnership.matches(file),
                      await ClipboardArtifactLeaseManager.shared.canReclaim(url: file),
                      !Task.isCancelled, ScheduledCaptureOwnership.matches(file) else { continue }
                let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                let canonicalURL = canonicalFileURL(file)
                // unlink never recursively removes a directory, even if the path changed.
                if unlink(file.path) == 0 {
                    deleted.count += 1
                    deleted.bytes += Int64(size)
                    deleted.deletedURLs.append(canonicalURL)
                }
            }
        }
        return deleted
    }
}

struct ScreenCaptureResetCommand: Sendable {
    let bundleIdentifier: String

    var executableURL: URL { URL(fileURLWithPath: "/usr/bin/tccutil") }
    var arguments: [String] { ["reset", "ScreenCapture", bundleIdentifier] }

    @discardableResult
    func run() throws -> Int32 {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

enum ScreenCaptureResetExecution: Sendable {
    case success(Int32)
    case failure(String)
}

// MARK: - Model

@MainActor
final class ScreenCaptureModel: ObservableObject, ManagedFeature {
    let identifier = "capture"
    private(set) var isRunning = false
    var activeEventTapCount: Int { smartCapture?.activeEventTapCount ?? 0 }
    func start() { activateFromConfiguration() }
    func stop() { shutdown() }
    private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "SmartCapture")
    @Published private(set) var settings = ScreenCaptureSettings()
    @Published private(set) var isCapturing = false
    @Published private(set) var lastCaptureDate: Date?
    @Published private(set) var lastCaptureSize: Int64 = 0
    @Published private(set) var captureCount: Int = 0
    @Published private(set) var totalDiskUsage: Int64 = 0
    @Published private(set) var screenshotCount: Int = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var isPermissionError = false
    @Published private(set) var hasScreenPermission = false
    @Published private(set) var nextCaptureDate: Date?
    @Published private(set) var isLoopRunning = false
    @Published private(set) var captureHistory: [SmartCaptureHistoryItem] = []
    @Published private(set) var historyFileOperations: Set<UUID> = []
    @Published var historyFileError: String?
    var language: AppLanguage = .system {
        didSet {
            QuickAccessManager.shared.language = language
        }
    }
    /// Pasteboard used by the capture delivery pipeline. Production keeps the
    /// system pasteboard; tests inject an isolated one and never clear the
    /// user's clipboard while proving the close-after-copy rule.
    var clipboardPasteboard: NSPasteboard = .general
    private var latestClipboardRequest: UUID?
    #if DEBUG
    /// Test seam: force the delivery clipboard result so the failure branch can
    /// be exercised without a rejecting pasteboard.
    var testFailClipboardWrite = false
    var testScheduledCapture: (() -> Void)?
    var testCleanupOrphanedTempCaptures: (() -> Void)?
    var testScreenPermission: (() -> Bool)?
    var testNow: (() -> Date)?
    var testDefaultOutputFolderURL: (() -> URL)?
    var testAnnotationPresenter: ((CGImage, URL) -> Bool)?
    var testPinScreenshot: ((URL) async -> Bool)?
    var testOpenMediaEditor: ((URL) -> Void)?
    #endif

    var persist: (() -> Void)?
    /// Receives the global AppKit rectangle selected by the shared overlay
    /// when a recording starts in area/application mode.
    /// The engine converts to Quartz once, at the ScreenCaptureKit boundary.
    var onRecordingSelection: ((CGRect, ScreenRecordingCaptureMode) -> Void)?
    var onRecordingTarget: ((AreaSelectionResult) -> Void)?
    var onRecordingSelectionEnded: ((String?) -> Void)?
    /// Receives non-terminal recording-bar changes and the final start/settings
    /// action with the same global AppKit rectangle.
    var onRecordingSelectionAction: ((CGRect, ScreenRecordingCaptureMode, AreaSelectionAction) -> Void)?
    /// Supplies the current recording preferences to the in-selection bar.
    /// Kept as a closure so the screenshot model does not own the recorder.
    var recordingSelectionConfiguration: (() -> RecordingSelectionBarConfiguration?)?
    private var isLoading = false
    private var isDelayedCaptureCounting = false
    private var captureTask: Task<Void, Never>?
    private var permissionPollTask: Task<Void, Never>?
    /// Only touched from the main actor and from deinit, which runs after the
    /// last strong reference is gone — no concurrent access is possible.
    nonisolated(unsafe) private var permissionRecoveryObserver: NSObjectProtocol?
    nonisolated(unsafe) private var historyChangeObserver: NSObjectProtocol?
    private var diskUsageRevision = 0
    private let lastAreaDefaultsKey = "MacPilot.smartCapture.lastArea"
    private var smartCapture: SmartScreenshotController?
    private var didPerformStartupTempCleanup = false
    private var annotationControllers: [UUID: SmartAnnotationWindowController] = [:]

    var shouldShowRecordingPreview: () -> Bool = { true }
    var shouldKeepRecordingHistory: () -> Bool = { true }
    var mediaHistoryDefaults: UserDefaults = .standard

    private func makeSmartCaptureController() -> SmartScreenshotController {
        let controller = SmartScreenshotController(
        language: { [weak self] in self?.language ?? .system },
        onCapture: { [weak self] image, intent, mode in
            self?.handleSmartCapture(image, intent: intent, mode: mode)
        },
        onCaptureReporting: { [weak self] image, intent, mode, completion in
            self?.handleSmartCapture(image, intent: intent, mode: mode, completion: completion)
        },
        onError: { [weak self] error in
            Self.logger.error("Region capture failed: \(error.localizedDescription, privacy: .private)")
            guard let self else { return }
            if let captureError = error as? ScreenCaptureError,
               case .permissionRequired = captureError {
                self.hasScreenPermission = false
                self.isPermissionError = true
                self.errorMessage = AppText.value("scPermissionRequired", language: self.language)
                return
            }
            if let shortcutError = error as? SmartCaptureShortcutError {
                self.errorMessage = AppText.value(shortcutError.messageKey, language: self.language)
            } else {
                self.errorMessage = error.localizedDescription
                // The capture was started from elsewhere on the desktop; a
                // failure that only lands in this page's banner reads as
                // "nothing happened".
                SmartCaptureToast.shared.showCaptureFailure(error: error, language: self.language)
            }
        },
        onSelectionRect: { [weak self] rect in self?.storeLastSmartCaptureArea(rect) },
        onRecordingSelection: { [weak self] rect, mode in
            guard let self else { return }
            let recordingMode: ScreenRecordingCaptureMode =
                mode == .recordingApplication ? .application : .area
            self.onRecordingSelection?(rect, recordingMode)
        },
        onRecordingSelectionAction: { [weak self] rect, mode, action in
            guard let self else { return }
            let recordingMode: ScreenRecordingCaptureMode =
                mode == .recordingApplication ? .application : .area
            self.onRecordingSelectionAction?(rect, recordingMode, action)
        },
        onRepeatLastArea: { [weak self] in self?.repeatSmartCapture() },
        shortcutBinding: settings.smartCaptureShortcut,
        additionalShortcutBindings: [
            .area: settings.areaCaptureShortcut,
            .repeatArea: settings.repeatAreaCaptureShortcut,
            .delayedArea: settings.delayedAreaCaptureShortcut,
            .applicationWindow: settings.applicationWindowCaptureShortcut,
            .fullscreen: settings.fullscreenCaptureShortcut,
            .activeWindow: settings.activeWindowCaptureShortcut,
            .areaAnnotate: settings.areaAnnotateShortcut,
            .ocr: settings.ocrShortcut,
            .scrolling: settings.scrollingCaptureShortcut,
            .objectCutout: settings.objectCutoutShortcut,
            .pin: settings.pinCaptureShortcut
        ],
        postSelectionPinShortcut: settings.postSelectionPinShortcut,
        onFullscreenCapture: { [weak self] in self?.captureFullscreen() },
        onActiveWindowCapture: { [weak self] in self?.captureActiveWindow() },
        onAreaAnnotateCapture: { [weak self] image, screenRect, tool in
            self?.presentAreaAnnotation(image, at: screenRect, initialTool: tool)
        },
        onOCRCapture: { [weak self] image in self?.handleOCRCapture(image) },
        onScrollingCapture: { [weak self] image in
            self?.handleCapturedImage(
                image,
                imageFormat: .png,
                request: CaptureRequest(mode: .scrolling, trigger: .shortcut, intent: .automatic)
            )
        },
        onObjectCutoutCapture: { [weak self] image in self?.handleObjectCutout(image) },
        onDelayedAreaCapture: { [weak self] in self?.startDelayedAreaCapture() },
        onQuickCopySave: { [weak self] image in self?.saveSmartCaptureQuickCopy(image) }
        )
        controller.onMediaExport = { [weak self] url in
            guard let self else { return }
            self.showRecordingQuickAccess(url: url, showPreview: self.shouldShowRecordingPreview())
        }
        return controller
    }

    private func configureQuickAccessBridge() {
        QuickAccessManager.shared.language = language
        QuickAccessManager.shared.saveConfigurationProvider = { [weak self] in
            guard let self else { return .default }
            return QuickAccessSaveConfiguration(
                outputDirectory: URL(
                    fileURLWithPath: self.smartCaptureOutputFolder(),
                    isDirectory: true
                ),
                format: self.settings.imageFormat,
                quality: self.settings.quality,
                requiresExistingDirectory: !self.settings.outputFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }
    }

    #if DEBUG
    func testMakeSmartCaptureController() -> SmartScreenshotController {
        makeSmartCaptureController()
    }

    var testSmartCaptureController: SmartScreenshotController? { smartCapture }

    func testInstallSmartCaptureController(_ controller: SmartScreenshotController) {
        smartCapture = controller
    }
    #endif

    private func ensureSmartCapture() -> SmartScreenshotController {
        if let smartCapture {
            return smartCapture
        }
        let controller = makeSmartCaptureController()
        smartCapture = controller
        return controller
    }

    private func releaseSmartCaptureIfIdle() {
        guard let controller = smartCapture, !settings.screenshotEnabled else {
            return
        }
        controller.stop()
        smartCapture = nil
    }

    init() {
        configureQuickAccessBridge()
    }

    deinit {
        captureTask?.cancel()
        permissionPollTask?.cancel()
        if let permissionRecoveryObserver {
            NotificationCenter.default.removeObserver(permissionRecoveryObserver)
        }
        if let historyChangeObserver {
            NotificationCenter.default.removeObserver(historyChangeObserver)
        }
    }

    func shutdown() {
        isRunning = false
        stopCaptureLoop()
        if let permissionRecoveryObserver {
            NotificationCenter.default.removeObserver(permissionRecoveryObserver)
            self.permissionRecoveryObserver = nil
        }
        if let historyChangeObserver {
            NotificationCenter.default.removeObserver(historyChangeObserver)
            self.historyChangeObserver = nil
        }
        permissionPollTask?.cancel()
        permissionPollTask = nil
        DelayedCaptureCountdownController.shared.close()
        isDelayedCaptureCounting = false
        smartCapture?.stop()
        smartCapture = nil
        for controller in annotationControllers.values { controller.close() }
        annotationControllers.removeAll()
    }

    // MARK: - Configuration lifecycle

    func applyLoadedSettings(_ newSettings: ScreenCaptureSettings) {
        isLoading = true
        settings = newSettings
        CloudManager.shared.apply(settings: newSettings.imageHosting)
        QuickAccessPinWindowManager.shared.cornerStyle = newSettings.pinCornerStyle
        if let smartCapture {
            smartCapture.updateShortcutBinding(newSettings.smartCaptureShortcut)
            smartCapture.updateAdditionalShortcutBindings([
                .area: newSettings.areaCaptureShortcut,
                .repeatArea: newSettings.repeatAreaCaptureShortcut,
                .delayedArea: newSettings.delayedAreaCaptureShortcut,
                .applicationWindow: newSettings.applicationWindowCaptureShortcut,
                .fullscreen: newSettings.fullscreenCaptureShortcut,
                .activeWindow: newSettings.activeWindowCaptureShortcut,
                .areaAnnotate: newSettings.areaAnnotateShortcut,
                .ocr: newSettings.ocrShortcut,
                .scrolling: newSettings.scrollingCaptureShortcut,
                .objectCutout: newSettings.objectCutoutShortcut,
                .pin: newSettings.pinCaptureShortcut
            ])
            smartCapture.updatePostSelectionPinShortcut(newSettings.postSelectionPinShortcut)
        } else if !newSettings.screenshotEnabled {
            smartCapture = nil
        }
        diskUsageRevision += 1
        hasScreenPermission = preflightScreenPermission()
        isPermissionError = false
        isLoading = false
        configureQuickAccessBridge()
    }

    func activateFromConfiguration() {
        isRunning = true
        configureQuickAccessBridge()
        installPermissionRecovery()
        installHistoryChangeObserver()
        CloudManager.shared.apply(settings: settings.imageHosting)
        captureHistory = SmartCaptureHistoryStore.entries()
        updateSmartCaptureRuntime()
        // The disk-usage walk and the temp-capture sweep are pure filesystem
        // cost, so a switched-off capture feature skips them at launch and runs
        // them when the user switches it on.
        if settings.screenshotEnabled || settings.isEnabled {
            refreshCaptureHousekeeping()
        }
        if settings.screenshotEnabled && settings.isEnabled {
            checkAndStartCapture()
        }
    }

    /// Recursive output-folder statistics plus the orphaned-temp-file sweep,
    /// together with the QuickAccess annotation wiring they back.
    private func refreshCaptureHousekeeping() {
        Task { await refreshDiskUsage() }
        // Snapzy QuickAccess preview: clean orphaned temp captures from earlier
        // sessions, once per app session. Re-enabling a feature must never
        // sweep captures that an active card, editor, drag or pasteboard lease
        // still uses.
        if !didPerformStartupTempCleanup {
            didPerformStartupTempCleanup = true
            #if DEBUG
            if let testCleanupOrphanedTempCaptures {
                testCleanupOrphanedTempCaptures()
            } else {
                TempCaptureManager.shared.cleanupOrphanedFiles()
            }
            #else
            TempCaptureManager.shared.cleanupOrphanedFiles()
            #endif
        }
        // Route the card's "标注" action to the annotation editor.
        AnnotateManager.shared.onOpenAnnotation = { [weak self] item in
            guard let self else { return }
            _ = QuickAccessManager.shared.presentAnnotationEditor(
                for: item,
                language: self.language
            )
        }
    }

    /// Quick Access writes history from a different module; reloading keeps the
    /// displayed list identical to the persisted one instead of letting the two
    /// copies overwrite each other.
    private func installHistoryChangeObserver() {
        guard historyChangeObserver == nil else { return }
        historyChangeObserver = NotificationCenter.default.addObserver(
            forName: SmartCaptureHistoryStore.externalChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.captureHistory = SmartCaptureHistoryStore.entries()
            }
        }
    }

    // MARK: - Settings mutations

    func setEnabled(_ enabled: Bool) {
        guard settings.isEnabled != enabled else { return }
        updateSettings { $0.isEnabled = enabled }
        if enabled {
            refreshCaptureHousekeeping()
            checkAndStartCapture()
        } else {
            stopCaptureLoop()
        }
    }

    func setOutputFolder(_ url: URL) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        updateSettings { $0.outputFolder = path }
        diskUsageRevision += 1
        totalDiskUsage = 0
        screenshotCount = 0
        Task { await refreshDiskUsage() }
        if isRunning, settings.isEnabled, settings.screenshotEnabled {
            checkAndStartCapture()
        }
    }

    func setBusyStartHour(_ hour: Int) {
        updateSettings { $0.busyStartHour = max(0, min(23, hour)) }
        restartLoopIfRunning()
    }

    func setBusyEndHour(_ hour: Int) {
        updateSettings { $0.busyEndHour = max(0, min(23, hour)) }
        restartLoopIfRunning()
    }

    func setBusyIntervalMinutes(_ minutes: Int) {
        updateSettings { $0.busyIntervalMinutes = max(1, minutes) }
        restartLoopIfRunning()
    }

    func setIdleIntervalMinutes(_ minutes: Int) {
        updateSettings { $0.idleIntervalMinutes = max(1, minutes) }
        restartLoopIfRunning()
    }

    func setImageFormat(_ format: ScreenCaptureImageFormat) {
        updateSettings { $0.imageFormat = format }
    }

    func setQuality(_ quality: Double) {
        updateSettings { $0.quality = max(0.05, min(1.0, quality)) }
    }

    func setMaxRetentionDays(_ days: Int) {
        updateSettings { $0.maxRetentionDays = max(0, days) }
    }

    func setCaptureAllDisplays(_ value: Bool) {
        updateSettings { $0.captureAllDisplays = value }
    }

    func setShowsCursor(_ value: Bool) {
        updateSettings { $0.showsCursor = value }
    }

    func setCopyAfterCapture(_ value: Bool) {
        updateSettings { $0.copyAfterCapture = value }
    }

    func setSaveAfterCapture(_ value: Bool) {
        updateSettings { $0.saveAfterCapture = value }
    }

    func setShowQuickAccess(_ value: Bool) {
        updateSettings { $0.showQuickAccess = value }
    }

    func setPinAfterCapture(_ value: Bool) {
        updateSettings { $0.pinAfterCapture = value }
    }

    /// `nil` removes the mode entry so that mode follows the global switches
    /// again — exactly the pre-upgrade behaviour.
    func setPerModePostCaptureActions(_ actions: PostCaptureActionSet?, for mode: CaptureMode) {
        updateSettings { settings in
            if let actions {
                settings.postCaptureConfiguration.perModeActions[mode.rawValue] = actions
            } else {
                settings.postCaptureConfiguration.perModeActions.removeValue(forKey: mode.rawValue)
            }
        }
    }

    func setPinCornerStyle(_ style: ScreenCapturePinCornerStyle) {
        updateSettings { $0.pinCornerStyle = style }
        QuickAccessPinWindowManager.shared.cornerStyle = style
    }

    func setDelayedCaptureSeconds(_ seconds: Int) {
        updateSettings { $0.delayedCaptureSeconds = max(1, min(60, seconds)) }
    }

    func setImageHostingEnabled(_ value: Bool) {
        updateSettings { $0.imageHosting.isEnabled = value }
    }

    func setImageHostingProvider(_ value: ImageHostingProvider) {
        updateSettings { $0.imageHosting.provider = value }
    }

    func setImageHostingRepositoryOwner(_ value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSettings { $0.imageHosting.repositoryOwner = normalized }
    }

    func setImageHostingRepositoryName(_ value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSettings { $0.imageHosting.repositoryName = normalized }
    }

    func setImageHostingBranch(_ value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSettings { $0.imageHosting.branch = normalized }
    }

    func setImageHostingDirectory(_ value: String) {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSettings { $0.imageHosting.directory = normalized }
    }

    func setSmartCaptureEnabled(_ value: Bool) {
        updateSettings { $0.smartCaptureEnabled = value }
        updateSmartCaptureRuntime()
    }

    func setScreenshotEnabled(_ value: Bool) {
        guard settings.screenshotEnabled != value else { return }
        updateSettings { $0.screenshotEnabled = value }
        if value {
            refreshCaptureHousekeeping()
            updateSmartCaptureRuntime()
            if settings.isEnabled {
                checkAndStartCapture()
            }
        } else {
            stopCaptureLoop()
            smartCapture?.stop()
            smartCapture = nil
            for controller in annotationControllers.values { controller.close() }
            annotationControllers.removeAll()
        }
    }

    @discardableResult
    func setShortcut(_ kind: ScreenCaptureShortcutKind, binding: SmartCaptureShortcutBinding) -> Bool {
        var updated = settings
        switch kind {
        case .smartElement: updated.smartCaptureShortcut = binding
        case .area: updated.areaCaptureShortcut = binding
        case .repeatArea: updated.repeatAreaCaptureShortcut = binding
        case .delayedArea: updated.delayedAreaCaptureShortcut = binding
        case .applicationWindow: updated.applicationWindowCaptureShortcut = binding
        case .fullscreen: updated.fullscreenCaptureShortcut = binding
        case .activeWindow: updated.activeWindowCaptureShortcut = binding
        case .areaAnnotate: updated.areaAnnotateShortcut = binding
        case .ocr: updated.ocrShortcut = binding
        case .scrolling: updated.scrollingCaptureShortcut = binding
        case .objectCutout: updated.objectCutoutShortcut = binding
        case .pin: updated.pinCaptureShortcut = binding
        case .postSelectionPin: updated.postSelectionPinShortcut = binding
        }
        guard binding.isValid else {
            errorMessage = AppText.value(binding.validationError?.messageKey ?? "scShortcutRegistrationFailed", language: language)
            return false
        }
        if kind == .postSelectionPin {
            guard !binding.conflictsWithSelectionAction else {
                errorMessage = AppText.value("scSelectionShortcutReserved", language: language)
                return false
            }
            if binding == updated.smartCaptureShortcut
                || [
                    updated.areaCaptureShortcut,
                    updated.repeatAreaCaptureShortcut,
                    updated.delayedAreaCaptureShortcut,
                    updated.applicationWindowCaptureShortcut,
                    updated.fullscreenCaptureShortcut,
                    updated.activeWindowCaptureShortcut,
                    updated.areaAnnotateShortcut,
                    updated.ocrShortcut,
                    updated.scrollingCaptureShortcut,
                    updated.objectCutoutShortcut,
                    updated.pinCaptureShortcut
                ].contains(binding) {
                errorMessage = AppText.value("scShortcutRegistrationFailed", language: language)
                return false
            }
            guard SmartCaptureSystemShortcutDetector.conflicts(for: binding).isEmpty else {
                errorMessage = AppText.value("scShortcutSystemConflict", language: language)
                return false
            }
            updateSettings { $0.postSelectionPinShortcut = binding }
            smartCapture?.updatePostSelectionPinShortcut(binding)
            errorMessage = nil
            return true
        }
        if let action = QuickAccessActionShortcutStore.shared.action(matching: binding.cardShortcut),
           QuickAccessActionConfigurationStore.shared.isEnabled(action) {
            errorMessage = AppText.value("scQAKeyConflict", language: language)
            return false
        }
        if kind != .smartElement, binding == updated.smartCaptureShortcut {
            errorMessage = AppText.value("scShortcutRegistrationFailed", language: language)
            return false
        }
        if kind != .smartElement {
            let others = [updated.areaCaptureShortcut, updated.repeatAreaCaptureShortcut, updated.delayedAreaCaptureShortcut, updated.applicationWindowCaptureShortcut, updated.fullscreenCaptureShortcut, updated.activeWindowCaptureShortcut, updated.areaAnnotateShortcut, updated.ocrShortcut, updated.scrollingCaptureShortcut, updated.objectCutoutShortcut, updated.pinCaptureShortcut, updated.postSelectionPinShortcut]
            if others.filter({ $0 == binding }).count > 1 {
                errorMessage = AppText.value("scShortcutRegistrationFailed", language: language)
                return false
            }
        }
        let bindings: [ScreenCaptureShortcutKind: SmartCaptureShortcutBinding] = [
            .area: updated.areaCaptureShortcut,
            .repeatArea: updated.repeatAreaCaptureShortcut,
            .delayedArea: updated.delayedAreaCaptureShortcut,
            .applicationWindow: updated.applicationWindowCaptureShortcut,
            .fullscreen: updated.fullscreenCaptureShortcut,
            .activeWindow: updated.activeWindowCaptureShortcut,
            .areaAnnotate: updated.areaAnnotateShortcut,
            .ocr: updated.ocrShortcut,
            .scrolling: updated.scrollingCaptureShortcut,
            .objectCutout: updated.objectCutoutShortcut,
            .pin: updated.pinCaptureShortcut
        ]
        if kind == .smartElement {
            guard setSmartCaptureShortcut(binding) else { return false }
        } else {
            if let smartCapture {
                if let error = smartCapture.updateAdditionalShortcutBindingsReturningError(bindings, requiredKind: kind) {
                    errorMessage = AppText.value(error.messageKey, language: language)
                    return false
                }
            }
            updateSettings {
                $0.areaCaptureShortcut = updated.areaCaptureShortcut
                $0.repeatAreaCaptureShortcut = updated.repeatAreaCaptureShortcut
                $0.delayedAreaCaptureShortcut = updated.delayedAreaCaptureShortcut
                $0.applicationWindowCaptureShortcut = updated.applicationWindowCaptureShortcut
                $0.fullscreenCaptureShortcut = updated.fullscreenCaptureShortcut
                $0.activeWindowCaptureShortcut = updated.activeWindowCaptureShortcut
                $0.areaAnnotateShortcut = updated.areaAnnotateShortcut
                $0.ocrShortcut = updated.ocrShortcut
                $0.scrollingCaptureShortcut = updated.scrollingCaptureShortcut
                $0.objectCutoutShortcut = updated.objectCutoutShortcut
                $0.pinCaptureShortcut = updated.pinCaptureShortcut
            }
            errorMessage = nil
        }
        return true
    }

    func shortcutBinding(for kind: ScreenCaptureShortcutKind) -> SmartCaptureShortcutBinding {
        switch kind {
        case .smartElement: return settings.smartCaptureShortcut
        case .area: return settings.areaCaptureShortcut
        case .repeatArea: return settings.repeatAreaCaptureShortcut
        case .delayedArea: return settings.delayedAreaCaptureShortcut
        case .applicationWindow: return settings.applicationWindowCaptureShortcut
        case .fullscreen: return settings.fullscreenCaptureShortcut
        case .activeWindow: return settings.activeWindowCaptureShortcut
        case .areaAnnotate: return settings.areaAnnotateShortcut
        case .ocr: return settings.ocrShortcut
        case .scrolling: return settings.scrollingCaptureShortcut
        case .objectCutout: return settings.objectCutoutShortcut
        case .pin: return settings.pinCaptureShortcut
        case .postSelectionPin: return settings.postSelectionPinShortcut
        }
    }

    @discardableResult
    func setSmartCaptureShortcut(_ binding: SmartCaptureShortcutBinding) -> Bool {
        if [settings.areaCaptureShortcut, settings.repeatAreaCaptureShortcut, settings.delayedAreaCaptureShortcut, settings.applicationWindowCaptureShortcut, settings.fullscreenCaptureShortcut, settings.activeWindowCaptureShortcut, settings.areaAnnotateShortcut, settings.ocrShortcut, settings.scrollingCaptureShortcut, settings.objectCutoutShortcut, settings.pinCaptureShortcut, settings.postSelectionPinShortcut].contains(binding) {
            errorMessage = AppText.value("scShortcutRegistrationFailed", language: language)
            return false
        }
        if let smartCapture {
            guard let error = smartCapture.updateShortcutBindingReturningError(binding) else {
                updateSettings { $0.smartCaptureShortcut = binding }
                errorMessage = nil
                return true
            }
            errorMessage = AppText.value(error.messageKey, language: language)
            return false
        }
        if !settings.screenshotEnabled || !settings.smartCaptureEnabled {
            updateSettings { $0.smartCaptureShortcut = binding }
            errorMessage = nil
            return true
        }
        let capture = ensureSmartCapture()
        guard let error = capture.updateShortcutBindingReturningError(binding) else {
            updateSettings { $0.smartCaptureShortcut = binding }
            errorMessage = nil
            return true
        }
        errorMessage = AppText.value(error.messageKey, language: language)
        return false
    }

    func suspendSmartCaptureShortcut() {
        smartCapture?.suspendShortcut()
    }

    func resumeSmartCaptureShortcut() {
        smartCapture?.resumeShortcut(register: settings.smartCaptureEnabled)
    }

    func startSmartCapture() {
        startSelection(mode: .smartElement)
    }

    func startAreaCapture() {
        startSelection(mode: .manualArea)
    }

    /// 延迟截图：先倒计时（可取消），结束后再打开常规区域选区。
    func startDelayedAreaCapture() {
        guard settings.screenshotEnabled else {
            errorMessage = AppText.value("scScreenshotDisabled", language: language)
            return
        }
        guard !isDelayedCaptureCounting else { return }
        guard ensureCapturePermissions() else {
            openScreenCaptureSettings()
            return
        }
        isDelayedCaptureCounting = true
        DelayedCaptureCountdownController.shared.show(
            seconds: settings.delayedCaptureSeconds,
            language: language,
            onCancel: { [weak self] in
                // Cancelling must release the counting state, otherwise every
                // later delayed-capture request is silently ignored.
                self?.isDelayedCaptureCounting = false
            },
            onFinish: { [weak self] in
                guard let self else { return }
                self.isDelayedCaptureCounting = false
                guard self.settings.screenshotEnabled else { return }
                self.ensureSmartCapture().startSelection(mode: .manualArea)
            }
        )
    }

    func startPinCapture() {
        guard settings.screenshotEnabled else {
            errorMessage = AppText.value("scScreenshotDisabled", language: language)
            return
        }
        ensureSmartCapture().pinClipboardImage()
    }

    func startRecordingSelection(mode: ScreenRecordingCaptureMode) {
        guard mode == .area || mode == .application else { return }
        guard ensureCapturePermissions() else {
            onRecordingSelectionEnded?(AppText.value("scRecordingPermissionRequired", language: language))
            return
        }
        let controller = ensureSmartCapture()
        controller.recordingTargetSelected = { [weak self] in self?.onRecordingTarget?($0) }
        controller.recordingSelectionAborted = { [weak self] in self?.onRecordingSelectionEnded?($0) }
        var bar = recordingSelectionConfiguration?()
        bar?.windowOnly = mode == .application
        let session = controller.startSnapzySelection(mode: mode == .application ? .recordingApplication : .recordingArea,
                                                     recordingConfiguration: bar)
        if session == nil { onRecordingSelectionEnded?(AppText.value("recSelectionBusy", language: language)) }
    }

    func cancelRecordingSelection() { smartCapture?.cancelRecordingSelection() }

    func startApplicationWindowCapture() {
        startSelection(mode: .applicationWindow)
    }

    func captureFullscreen() {
        guard settings.screenshotEnabled else {
            errorMessage = AppText.value("scScreenshotDisabled", language: language)
            return
        }
        guard ensureCapturePermissions() else { return }
        Task { await captureFullscreenAndHandleResult() }
    }

    func captureActiveWindow() {
        guard settings.screenshotEnabled else {
            errorMessage = AppText.value("scScreenshotDisabled", language: language)
            return
        }
        guard ensureCapturePermissions() else { return }
        Task { await captureActiveWindowAndHandleResult() }
    }

    func startOCRCapture() {
        startSelection(mode: .ocr)
    }

    func startAreaAnnotateCapture() {
        startSelection(mode: .areaAnnotate)
    }

    func startScrollingCapture() {
        startSelection(mode: .scrolling)
    }

    func startObjectCutoutCapture() {
        startSelection(mode: .objectCutout)
    }

    private func handleObjectCutout(_ image: CGImage) {
        Task { [weak self] in
            do {
                let cutout = try await ScreenCaptureObjectCutout.removeBackground(from: image)
                await MainActor.run {
                    self?.handleCapturedImage(
                        cutout,
                        imageFormat: .png,
                        request: CaptureRequest(
                            mode: .smartElement,
                            trigger: .shortcut,
                            intent: .automatic
                        )
                    )
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    let detail: String
                    if let cutoutError = error as? ScreenCaptureObjectCutout.Error {
                        switch cutoutError {
                        case .noForegroundObject:
                            detail = AppText.value("scObjectCutoutNoForeground", language: self.language)
                        case .maskRenderFailed:
                            detail = AppText.value("scObjectCutoutMaskFailed", language: self.language)
                        }
                    } else {
                        detail = error.localizedDescription
                    }
                    self.errorMessage = AppText.value(
                        "scObjectCutoutFailed",
                        language: self.language,
                        arguments: [detail]
                    )
                }
            }
        }
    }

    /// Starts an interactive capture after the user explicitly requested it.
    /// When Screen Recording is not yet granted, report the state and leave
    /// the explicit permission request to the settings-page grant button.
    /// Global shortcuts must never trigger a fresh TCC prompt implicitly.
    private func startSelection(mode: SmartCaptureSelectionMode) {
        guard settings.screenshotEnabled else {
            errorMessage = AppText.value("scScreenshotDisabled", language: language)
            return
        }
        guard ensureCapturePermissions() else {
            // This path is used by explicit menu/deep-link actions. Opening
            // the exact System Settings pane makes the missing permission
            // actionable without prompting from a background hotkey.
            openScreenCaptureSettings()
            return
        }
        let recordingConfiguration: RecordingSelectionBarConfiguration? = switch mode {
        case .recordingArea, .recordingApplication:
            recordingSelectionConfiguration?()
        default:
            nil
        }
        ensureSmartCapture().startSelection(
            mode: mode,
            recordingConfiguration: recordingConfiguration
        )
    }

    private func presentAreaAnnotation(
        _ image: CGImage,
        at screenRect: CGRect?,
        initialTool: AreaSelectionAnnotationTool
    ) {
        guard let smartCapture else { return }
        smartCapture.presentInlineAnnotation(
            for: image,
            at: screenRect,
            initialTool: initialTool
        )
    }

    func repeatSmartCapture() {
        guard settings.screenshotEnabled else {
            errorMessage = AppText.value("scScreenshotDisabled", language: language)
            return
        }
        guard ensureCapturePermissions() else { return }
        guard let stored = loadLastSmartCaptureArea(), stored.isValid else {
            errorMessage = AppText.value("scNoLastArea", language: language)
            return
        }
        ensureSmartCapture().captureStoredRect(stored.rect)
    }

    private func storeLastSmartCaptureArea(_ rect: CGRect) {
        guard let data = try? JSONEncoder().encode(SmartCaptureStoredRect(rect)) else { return }
        UserDefaults.standard.set(data, forKey: lastAreaDefaultsKey)
    }

    private func loadLastSmartCaptureArea() -> SmartCaptureStoredRect? {
        guard let data = UserDefaults.standard.data(forKey: lastAreaDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(SmartCaptureStoredRect.self, from: data)
    }

    private func updateSmartCaptureRuntime() {
        guard settings.screenshotEnabled else {
            smartCapture?.stop()
            smartCapture = nil
            return
        }
        if settings.smartCaptureEnabled {
            ensureSmartCapture().resumeShortcut(register: true)
        } else {
            // Turning shortcuts off only unregisters hot keys. Pins, editors,
            // scrolling sessions and other live windows stay with the controller.
            smartCapture?.suspendShortcut()
        }
    }

    private func ensureCapturePermissions() -> Bool {
        hasScreenPermission = preflightScreenPermission()
        guard hasScreenPermission else {
            isPermissionError = true
            errorMessage = ScreenCaptureError.permissionRequired.errorDescription
            return false
        }
        isPermissionError = false
        return true
    }

    private var currentDate: Date {
        #if DEBUG
        if let testNow { return testNow() }
        #endif
        return Date()
    }

    private func preflightScreenPermission() -> Bool {
        #if DEBUG
        if let testScreenPermission { return testScreenPermission() }
        #endif
        return CGPreflightScreenCaptureAccess()
    }

    private func defaultCaptureOutputFolderURL() -> URL {
        #if DEBUG
        if let testDefaultOutputFolderURL { return testDefaultOutputFolderURL() }
        #endif
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures")
        return pictures.appendingPathComponent("MacPilot Screenshots", isDirectory: true)
    }

    /// The folder whose statistics/retention the model should operate on.
    /// An unset output folder falls back to the default capture folder; a
    /// non-empty folder that is temporarily unavailable (e.g. offline volume)
    /// returns nil so cleanup never touches the wrong directory.
    private func effectiveCaptureFolderURL() -> URL? {
        let trimmed = settings.outputFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return defaultCaptureOutputFolderURL()
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    private func handleSmartCapture(
        _ image: CGImage,
        intent: CaptureDeliveryIntent,
        mode: CaptureMode,
        completion: ((Bool) -> Void)? = nil
    ) {
        handleCapturedImage(
            image,
            request: CaptureRequest(mode: mode, trigger: .shortcut, intent: intent),
            completion: completion
        )
    }

    func showRecordingQuickAccess(url: URL, showPreview: Bool = true) {
        let persist = shouldKeepRecordingHistory()
        guard let item = recordMediaHistory(url, persist: persist), showPreview else { return }
        ensureSmartCapture().showQuickAccess(mediaURL: url) { [weak self] in
            guard let self else { return false }
            return await self.deleteRecordedMedia(item, persisted: persist)
        }
    }

    func deleteRecordedMedia(_ original: SmartCaptureHistoryItem, persisted: Bool) async -> Bool {
        let current = persisted ? captureHistory.first { $0.id == original.id } : original
        guard let item = current, item.kind.isMedia, item.fileIdentity == original.fileIdentity,
              CaptureHistoryFileStatus.check(item) == .available else {
            historyFileError = AppText.value("scHistoryFileChanged", language: language)
            return false
        }
        return await withCheckedContinuation { completion in
            trashHistoryItem(item, persisted: persisted) { completion.resume(returning: $0) }
        }
    }

    /// Register identity before showing actions or quitting. Only enrich that
    /// same entry later. A late metadata callback must never resurrect a deletion.
    @discardableResult
    func recordMediaHistory(_ url: URL, persist: Bool = true) -> SmartCaptureHistoryItem? {
        guard let identity = CaptureHistoryFileIdentity(url) else { return nil }
        let item = SmartCaptureHistoryItem(url: url, width: 0, height: 0, byteCount: identity.size,
                                           kind: url.pathExtension.lowercased() == "gif" ? .gif : .video,
                                           fileIdentity: identity)
        guard persist else { return item }
        captureHistory = SmartCaptureHistoryStore.entries(defaults: mediaHistoryDefaults)
        captureHistory.removeAll { $0.url == url }
        captureHistory.insert(item, at: 0)
        captureHistory = Array(captureHistory.prefix(60))
        SmartCaptureHistoryStore.save(captureHistory, defaults: mediaHistoryDefaults)
        Task { [weak self] in
            let metadata = await Task.detached(priority: .utility) { await Self.mediaMetadata(for: url) }.value
            guard let self, let index = self.captureHistory.firstIndex(of: item),
                  !self.historyFileOperations.contains(item.id), CaptureHistoryFileIdentity(url) == identity else { return }
            self.captureHistory[index] = SmartCaptureHistoryItem(
                id: item.id, url: url, date: item.date, width: metadata.width, height: metadata.height,
                byteCount: metadata.byteCount, kind: metadata.kind, duration: metadata.duration, fileIdentity: identity
            )
            SmartCaptureHistoryStore.save(self.captureHistory, defaults: self.mediaHistoryDefaults)
        }
        return item
    }

    func editHistoryItem(_ item: SmartCaptureHistoryItem) {
        guard item.kind.isMedia else {
            revealHistoryItem(item)
            return
        }
        #if DEBUG
        if let testOpenMediaEditor {
            testOpenMediaEditor(item.url)
            return
        }
        #endif
        guard item.kind != .gif, CaptureHistoryFileStatus.check(item) == .available else {
            if item.kind == .gif { revealHistoryItem(item) }
            else { historyFileError = AppText.value("scHistoryFileChanged", language: language) }
            return
        }
        ensureSmartCapture().openMediaEditor(url: item.url)
    }

    private nonisolated static func mediaMetadata(for url: URL) async -> ScreenCaptureMediaMetadata {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let byteCount = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let kind: SmartCaptureHistoryKind = url.pathExtension.lowercased() == "gif" ? .gif : .video
        guard kind == .video else {
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)
            let properties = source.flatMap {
                CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any]
            }
            let width = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            return ScreenCaptureMediaMetadata(width: width, height: height, duration: nil, byteCount: byteCount, kind: kind)
        }
        let asset = AVURLAsset(url: url)
        let track = (try? await asset.loadTracks(withMediaType: .video))?.first
        let naturalSize = (try? await track?.load(.naturalSize)) ?? .zero
        let preferredTransform = (try? await track?.load(.preferredTransform)) ?? .identity
        let transformedSize = naturalSize.applying(preferredTransform)
        let width = Int(abs(transformedSize.width).rounded())
        let height = Int(abs(transformedSize.height).rounded())
        let seconds = (try? await asset.load(.duration))?.seconds ?? 0
        let duration = seconds.isFinite && seconds > 0 ? seconds : nil
        return ScreenCaptureMediaMetadata(width: width, height: height, duration: duration, byteCount: byteCount, kind: kind)
    }

    /// 截图后的统一产出入口：由 CaptureRequest 决定保存、剪贴板、快捷操作与
    /// 贴图，所有使用者引用同一个文件，只编码一次。`internal` 以便测试。
    func handleCapturedImage(
        _ image: CGImage,
        displayIndex: Int? = nil,
        imageFormat: ScreenCaptureImageFormat? = nil,
        request: CaptureRequest = CaptureRequest(mode: .other, trigger: .other, intent: .automatic),
        completion: ((Bool) -> Void)? = nil
    ) {
        let actions = PostCaptureRouter.plan(
            request: request,
            global: PostCaptureActionSet(legacy: settings),
            perMode: settings.postCaptureConfiguration.perModeActions
        ).actions
        guard actions.needsFileArtifact else {
            completion?(false)
            return
        }

        // 关闭“截图后自动保存到本地”时连保存配置都不准备，避免创建空目录。
        let configuration = actions.saveToDisk
            ? ScreenCaptureSaveConfiguration(
                outputFolder: smartCaptureOutputFolder(),
                imageFormat: imageFormat ?? settings.imageFormat,
                quality: settings.quality
            )
            : nil

        let sendableImage = SendableScreenCaptureImage(value: image)
        let imageWidth = image.width
        let imageHeight = image.height
        let artifactID = UUID()
        let previewURL = TempCaptureManager.shared.makeScreenshotURL()
        var quickAccessItemID: UUID?
        if actions.showQuickAccess {
            quickAccessItemID = QuickAccessManager.shared.addCaptureArtifactPlaceholder(
                artifactID: artifactID,
                captureID: request.captureID,
                url: previewURL,
                thumbnail: QuickAccessManager.cgImageThumbnail(image),
                pixelWidth: imageWidth,
                pixelHeight: imageHeight
            )?.id
        }

        let retention: ScreenCaptureRetentionPolicy =
            request.trigger == .scheduled ? .scheduled : .preserve
        let fallbackURL = previewURL

        if let quickAccessItemID {
            QuickAccessManager.shared.setArtifactRetryHandler(for: quickAccessItemID) { [weak self] in
                guard let self else { return }
                self.startCapturePersistence(
                    image: sendableImage,
                    imageWidth: imageWidth,
                    imageHeight: imageHeight,
                    configuration: configuration,
                    temporaryURL: previewURL,
                    fallbackURL: fallbackURL,
                    displayIndex: displayIndex,
                    retention: retention,
                    actions: actions,
                    request: request,
                    artifactID: artifactID,
                    quickAccessItemID: quickAccessItemID,
                    completion: completion
                )
            }
            QuickAccessManager.shared.markArtifactWriting(id: quickAccessItemID)
        }

        startCapturePersistence(
            image: sendableImage,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            configuration: configuration,
            temporaryURL: previewURL,
            fallbackURL: fallbackURL,
            displayIndex: displayIndex,
            retention: retention,
            actions: actions,
            request: request,
            artifactID: artifactID,
            quickAccessItemID: quickAccessItemID,
            completion: completion
        )
    }

    private func startCapturePersistence(
        image: SendableScreenCaptureImage,
        imageWidth: Int,
        imageHeight: Int,
        configuration: ScreenCaptureSaveConfiguration?,
        temporaryURL: URL,
        fallbackURL: URL?,
        displayIndex: Int?,
        retention: ScreenCaptureRetentionPolicy,
        actions: PostCaptureActionSet,
        request: CaptureRequest,
        artifactID: UUID,
        quickAccessItemID: UUID?,
        completion: ((Bool) -> Void)? = nil
    ) {
        let clipboardGeneration = actions.copyToClipboard ? clipboardPasteboard.changeCount : nil
        if actions.copyToClipboard { latestClipboardRequest = artifactID }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = await Task.detached(priority: .utility) {
                await CaptureImageWorkGate.shared.withPermit {
                    Self.persistCapture(
                        image: image,
                        configuration: configuration,
                        temporaryURL: temporaryURL,
                        fallbackURL: fallbackURL,
                        displayIndex: displayIndex,
                        retention: retention
                    )
                }
            }.value
            await self.finishCaptureDelivery(
                result,
                clipboardGeneration: clipboardGeneration,
                image: image,
                actions: actions,
                request: request,
                artifactID: artifactID,
                quickAccessItemID: quickAccessItemID,
                imageWidth: imageWidth,
                imageHeight: imageHeight,
                completion: completion
            )
        }
    }

    nonisolated static func persistCapture(
        image: SendableScreenCaptureImage,
        configuration: ScreenCaptureSaveConfiguration?,
        temporaryURL: URL,
        fallbackURL: URL?,
        displayIndex: Int?,
        retention: ScreenCaptureRetentionPolicy
    ) -> Result<CapturedArtifactOutcome, Error> {
        do {
            if let configuration {
                let saved = try autoreleasepool {
                    try ScreenCaptureStorage.save(
                        image: image,
                        displayIndex: displayIndex,
                        date: Date(),
                        configuration: configuration,
                        retention: retention
                    )
                }
                return .success(
                    CapturedArtifactOutcome(
                        url: saved.url,
                        byteCount: saved.size,
                        isTemporary: false,
                        warning: nil
                    )
                )
            }

            guard TempCaptureManager.writeScreenshot(image, to: temporaryURL) else {
                return .failure(CaptureArtifactError.encodeFailed)
            }
            return .success(
                CapturedArtifactOutcome(
                    url: temporaryURL,
                    byteCount: Self.fileByteCount(at: temporaryURL),
                    isTemporary: true,
                    warning: nil
                )
            )
        } catch {
            // Auto-save failed, but clipboard/pin/Quick Access can still use a
            // temporary file. The card stays visible with a warning instead of
            // silently losing the capture.
            guard let fallbackURL,
                  TempCaptureManager.writeScreenshot(image, to: fallbackURL) else {
                return .failure(error)
            }
            return .success(
                CapturedArtifactOutcome(
                    url: fallbackURL,
                    byteCount: Self.fileByteCount(at: fallbackURL),
                    isTemporary: true,
                    warning: error.localizedDescription
                )
            )
        }
    }

    nonisolated private static func fileByteCount(at url: URL) -> Int64 {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?
            .int64Value ?? 0
    }

    private func finishCaptureDelivery(
        _ result: Result<CapturedArtifactOutcome, Error>,
        clipboardGeneration: Int?,
        image: SendableScreenCaptureImage,
        actions: PostCaptureActionSet,
        request: CaptureRequest,
        artifactID: UUID,
        quickAccessItemID: UUID?,
        imageWidth: Int,
        imageHeight: Int,
        completion: ((Bool) -> Void)? = nil
    ) async {
        switch result {
        case .success(let artifact):
            let warning = artifact.warning == nil
                ? nil
                : AppText.value("qaArtifactFallback", language: language)
            var deliveredQuickAccessItemID = quickAccessItemID
            if let quickAccessItemID {
                QuickAccessManager.shared.artifactDidBecomeReady(
                    id: quickAccessItemID,
                    url: artifact.url,
                    isTemporary: artifact.isTemporary,
                    warning: warning
                )
            } else if artifact.isTemporary, artifact.warning != nil,
                      let recoveryItem = QuickAccessManager.shared.addCaptureArtifactPlaceholder(
                        artifactID: artifactID,
                        captureID: request.captureID,
                        url: artifact.url,
                        thumbnail: QuickAccessManager.cgImageThumbnail(image.value),
                        pixelWidth: imageWidth,
                        pixelHeight: imageHeight
                      ) {
                deliveredQuickAccessItemID = recoveryItem.id
                QuickAccessManager.shared.artifactDidBecomeReady(
                    id: recoveryItem.id,
                    url: artifact.url,
                    isTemporary: true,
                    warning: warning
                )
            }
            // A recovery card is a second chance to export. It cannot satisfy
            // an explicit save or consume the editor's only copy of its layers.
            guard artifact.satisfiesDestination(for: request.intent) else {
                errorMessage = warning ?? AppText.value("qaArtifactFailed", language: language)
                completion?(false)
                return
            }
            if !artifact.isTemporary {
                recordPermanentCapture(
                    url: artifact.url,
                    byteCount: artifact.byteCount,
                    imageWidth: imageWidth,
                    imageHeight: imageHeight
                )
            }
            var deliveryError: String?
            var copySucceeded = true
            if actions.copyToClipboard {
                // A later screenshot or an unrelated Copy takes precedence
                // while the file is still being encoded.
                var canWrite = latestClipboardRequest == artifactID
                    && clipboardGeneration == clipboardPasteboard.changeCount
                #if DEBUG
                if testFailClipboardWrite { canWrite = false }
                #endif
                let copied = canWrite && SmartCaptureClipboard.copy(
                    imageURL: artifact.url,
                    artifactID: artifactID,
                    captureID: request.captureID,
                    to: clipboardPasteboard
                )
                if !copied {
                    copySucceeded = false
                    deliveryError = AppText.value("qaClipboardFailed", language: language)
                }
            }
            var annotationPresented = true
            if actions.openAnnotation {
                annotationPresented = false
                if let deliveredQuickAccessItemID,
                   let item = QuickAccessManager.shared.items.first(where: { $0.id == deliveredQuickAccessItemID }) {
                    annotationPresented = QuickAccessManager.shared.presentAnnotationEditor(
                        for: item,
                        language: language
                    )
                }
                if !annotationPresented {
                    annotationPresented = presentIndependentAnnotation(
                        image: image.value,
                        artifact: artifact,
                        mode: request.mode
                    )
                }
                if !annotationPresented {
                    deliveryError = AppText.value("scAnnotationOpenFailed", language: language)
                }
            }
            var pinSucceeded = true
            if actions.pinToScreen {
                let pinned: Bool
                #if DEBUG
                if let testPinScreenshot {
                    pinned = await testPinScreenshot(artifact.url)
                } else {
                    pinned = await QuickAccessManager.shared.pinScreenshot(url: artifact.url) != nil
                }
                #else
                pinned = await QuickAccessManager.shared.pinScreenshot(url: artifact.url) != nil
                #endif
                if !pinned {
                    pinSucceeded = false
                    if deliveryError == nil {
                        deliveryError = AppText.value("scPinFailed", language: language)
                    }
                }
            }
            if let deliveryError, artifact.isTemporary, deliveredQuickAccessItemID == nil,
               !(actions.openAnnotation && annotationPresented),
               !(actions.pinToScreen && pinSucceeded),
               !(actions.copyToClipboard && copySucceeded),
               let recovery = QuickAccessManager.shared.addCaptureArtifactPlaceholder(
                    artifactID: artifactID,
                    captureID: request.captureID,
                    url: artifact.url,
                    thumbnail: QuickAccessManager.cgImageThumbnail(image.value),
                    pixelWidth: imageWidth,
                    pixelHeight: imageHeight
               ) {
                QuickAccessManager.shared.artifactDidBecomeReady(
                    id: recovery.id, url: artifact.url, isTemporary: true, warning: deliveryError
                )
            }
            errorMessage = deliveryError ?? warning
            completion?(copySucceeded && annotationPresented && pinSucceeded)

        case .failure(let error):
            let message = AppText.value("qaArtifactFailed", language: language)
            if let quickAccessItemID {
                QuickAccessManager.shared.artifactDidFail(id: quickAccessItemID, error: message)
            }
            errorMessage = message
            completion?(false)
            Self.logger.error(
                "Smart capture artifact failed: \(error.localizedDescription, privacy: .private)"
            )
        }
    }

    @discardableResult
    private func presentIndependentAnnotation(
        image: CGImage,
        artifact: CapturedArtifactOutcome,
        mode: CaptureMode
    ) -> Bool {
        #if DEBUG
        if let testAnnotationPresenter {
            return testAnnotationPresenter(image, artifact.url)
        }
        #endif
        let id = UUID()
        let language = self.language
        let clipboard = clipboardPasteboard
        let controller = SmartAnnotationWindowController(
            image: image,
            language: language,
            onComplete: { _ in },
            onClose: { [weak self] in
                self?.annotationControllers.removeValue(forKey: id)
            },
            onCopyAndClose: { annotated in
                SmartCaptureClipboard.copy(image: annotated, to: clipboard)
            }
        )
        controller.onSaveRequest = { [weak self] annotated, completion in
            guard let self else {
                completion(false)
                return
            }
            self.completeIndependentAnnotation(
                annotated,
                mode: mode,
                completion: completion
            )
        }
        annotationControllers[id] = controller
        controller.show()
        return true
    }

    /// A standalone editor is opened from a capture that may already be a
    /// permanent file. Completing it therefore writes a new canonical copy
    /// through the explicit-save path, never overwriting the source artifact.
    func completeIndependentAnnotation(
        _ image: CGImage,
        mode: CaptureMode,
        completion: ((Bool) -> Void)? = nil
    ) {
        let request = CaptureRequest(
            mode: mode,
            trigger: .menu,
            intent: .annotatedSave
        )
        handleCapturedImage(image, request: request) { success in
            completion?(success)
        }
    }

    private func recordPermanentCapture(
        url: URL,
        byteCount: Int64,
        imageWidth: Int,
        imageHeight: Int
    ) {
        lastCaptureDate = Date()
        lastCaptureSize = byteCount
        captureCount += 1
        screenshotCount += 1
        totalDiskUsage += byteCount
        diskUsageRevision += 1
        captureHistory.removeAll { $0.url == url }
        captureHistory.insert(
            SmartCaptureHistoryItem(
                url: url,
                width: imageWidth,
                height: imageHeight,
                byteCount: byteCount
            ),
            at: 0
        )
        captureHistory = Array(captureHistory.prefix(60))
        SmartCaptureHistoryStore.save(captureHistory)
    }

    /// 双击快速复制后的自动落盘：沿用常规截图的输出目录、格式与命名，
    /// 并把结果计入截图历史与磁盘占用统计。关闭“截图后自动保存到本地”
    /// 时只保留剪贴板复制，不再产生本地文件。
    func saveSmartCaptureQuickCopy(_ image: CGImage) {
        guard settings.saveAfterCapture else { return }
        let configuration = ScreenCaptureSaveConfiguration(
            outputFolder: smartCaptureOutputFolder(),
            imageFormat: settings.imageFormat,
            quality: settings.quality
        )
        let sendableImage = SendableScreenCaptureImage(value: image)
        let imageWidth = image.width
        let imageHeight = image.height
        let language = language
        Task.detached(priority: .utility) { [weak self] in
            do {
                let savedImage = try autoreleasepool {
                    try ScreenCaptureStorage.save(
                        image: sendableImage,
                        displayIndex: nil,
                        date: Date(),
                        configuration: configuration,
                        retention: .preserve
                    )
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.recordQuickCopySave(
                        savedImage,
                        imageWidth: imageWidth,
                        imageHeight: imageHeight
                    )
                    SmartCaptureToast.shared.showSaved(url: savedImage.url, language: language)
                }
            } catch {
                await MainActor.run { [weak self] in
                    Self.logger.error(
                        "Quick copy auto save failed: \(error.localizedDescription, privacy: .private)"
                    )
                    SmartCaptureToast.shared.showFailure(error: error, language: language)
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func recordQuickCopySave(
        _ saved: ScreenCaptureSavedImage,
        imageWidth: Int,
        imageHeight: Int
    ) {
        lastCaptureDate = Date()
        lastCaptureSize = saved.size
        captureCount += 1
        screenshotCount += 1
        totalDiskUsage += saved.size
        diskUsageRevision += 1
        captureHistory.removeAll { $0.url == saved.url }
        captureHistory.insert(
            SmartCaptureHistoryItem(
                url: saved.url,
                width: imageWidth,
                height: imageHeight,
                byteCount: saved.size
            ),
            at: 0
        )
        captureHistory = Array(captureHistory.prefix(60))
        SmartCaptureHistoryStore.save(captureHistory)
        errorMessage = nil
    }

    private func handleOCRCapture(_ image: CGImage) {
        let sendableImage = SendableScreenCaptureImage(value: image)
        let language = self.language
        let generation = NSPasteboard.general.changeCount
        Task.detached(priority: .userInitiated) { [self] in
            do {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                let handler = VNImageRequestHandler(cgImage: sendableImage.value, options: [:])
                try handler.perform([request])
                let text = (request.results ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n")
                let qrCodes = (try? ScreenCaptureQRCode.detect(in: sendableImage.value)) ?? []
                let combined = (qrCodes + (text.isEmpty ? [] : [text])).joined(separator: "\n")
                await MainActor.run {
                    // 识别为空时不要用空字符串覆盖剪贴板，只提示没识别到。
                    let copied = combined.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !copied.isEmpty else {
                        SmartCaptureToast.shared.showOCRNoText(language: language)
                        return
                    }
                    guard Self.deliverOCRText(
                        combined,
                        expectedChangeCount: generation,
                        to: .general
                    ) else {
                        SmartCaptureClipboard.showCopyFallback(combined, language: language)
                        return
                    }
                    SmartCaptureToast.shared.showOCRCopied(text: copied, language: language)
                }
            } catch {
                Task { @MainActor [weak self] in
                    Self.logger.error(
                        "OCR recognition failed: \(error.localizedDescription, privacy: .private)"
                    )
                    SmartCaptureToast.shared.showOCRFailed(error: error, language: language)
                    self?.errorMessage = error.localizedDescription
                }
            }
        }
    }

    @MainActor
    @discardableResult
    static func deliverOCRText(
        _ text: String,
        expectedChangeCount: Int,
        to pasteboard: NSPasteboard = .general
    ) -> Bool {
        SmartCaptureClipboard.copyText(
            text,
            expectedChangeCount: expectedChangeCount,
            to: pasteboard
        )
    }

    private func captureFullscreenAndHandleResult() async {
        do {
            let image: CGImage
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = targetDisplay(from: content.displays) else {
                    throw ScreenCaptureError.noDisplayFound
                }
                image = try await captureDisplay(
                    display,
                    showsCursor: settings.showsCursor,
                    content: content
                )
            } catch {
                guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main,
                      let displayID = screen.displayID,
                      let snapshot = SmartDisplaySnapshotCapture.capture(
                          displayID: displayID,
                          on: screen,
                          showsCursor: settings.showsCursor
                      ) else {
                    throw error
                }
                image = snapshot
            }
            handleCapturedImage(
                image,
                request: CaptureRequest(
                    mode: .fullscreen,
                    trigger: .other,
                    intent: .automatic,
                    includesCursor: settings.showsCursor
                )
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func captureActiveWindowAndHandleResult() async {
        do {
            guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else {
                throw ScreenCaptureError.captureFailed(AppText.value("scActiveWindowUnavailable", language: language))
            }
            let image: CGImage
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let window = focusedCaptureWindow(from: content.windows, processID: pid) else {
                    throw ScreenCaptureError.captureFailed(AppText.value("scActiveWindowUnavailable", language: language))
                }
                let filter = SCContentFilter(desktopIndependentWindow: window)
                let configuration = SCStreamConfiguration()
                configuration.queueDepth = SnapzyCaptureConfiguration.singleFrameQueueDepth
                configuration.scalesToFit = true
                configuration.showsCursor = false
                let scale = windowOutputScale(for: window, filter: filter)
                configuration.width = max(1, Int((window.frame.width * scale).rounded()))
                configuration.height = max(1, Int((window.frame.height * scale).rounded()))
                image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            } catch {
                guard let windowID = SmartWindowSnapshotCapture.frontmostWindowID(processID: pid),
                      let fallback = SmartWindowSnapshotCapture.capture(windowID: windowID) else {
                    throw error
                }
                image = fallback
            }
            handleCapturedImage(
                image,
                request: CaptureRequest(mode: .activeWindow, trigger: .other, intent: .automatic)
            )
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func captureScreenInfos() -> [CaptureScreenInfo] {
        NSScreen.screens.compactMap { screen in
            guard let displayID = screen.displayID else { return nil }
            return CaptureScreenInfo(
                displayID: displayID,
                frame: screen.frame,
                backingScaleFactor: screen.backingScaleFactor,
                pixelWidth: Int((screen.frame.width * screen.backingScaleFactor).rounded()),
                pixelHeight: Int((screen.frame.height * screen.backingScaleFactor).rounded())
            )
        }
    }

    /// Resolves the target display by `CGDirectDisplayID`. Matching display
    /// sizes was ambiguous on mixed-DPI setups, where two screens can report
    /// the same diagonal at different scales.
    private func targetDisplay(from displays: [SCDisplay]) -> SCDisplay? {
        let resolution = CaptureDisplayResolver.resolve(
            mouseLocation: NSEvent.mouseLocation,
            screens: captureScreenInfos(),
            mainDisplayID: NSScreen.main?.displayID
        )
        guard let displayID = resolution.displayID else { return nil }
        return displays.first { $0.displayID == displayID }
    }

    private func focusedCaptureWindow(
        from windows: [SCWindow],
        processID: pid_t
    ) -> SCWindow? {
        let probe = CaptureWindowFocusResolver.probe(
            processID: processID,
            mainScreenHeight: NSScreen.screens.first?.frame.height ?? 0
        )
        let candidates = windows.enumerated().compactMap { index, window -> CaptureWindowCandidate? in
            guard window.owningApplication?.processID == processID, window.windowID != 0 else {
                return nil
            }
            return CaptureWindowCandidate(
                windowID: window.windowID,
                processID: processID,
                title: window.title,
                frame: window.frame,
                layer: window.windowLayer,
                isOnScreen: window.isOnScreen,
                zIndex: index
            )
        }
        let selection = CaptureWindowFocusResolver.select(
            probe: probe,
            candidates: candidates,
            allowLargestFallback: false
        )
        guard let windowID = selection.windowID else { return nil }
        return windows.first { $0.windowID == windowID }
    }

    private func windowOutputScale(for window: SCWindow, filter: SCContentFilter) -> CGFloat {
        let midpoint = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(midpoint) } ?? NSScreen.main
        var pointPixelScale: CGFloat?
        if #available(macOS 14.0, *) {
            pointPixelScale = CGFloat(filter.pointPixelScale)
        }
        return CaptureDisplayResolver.outputScale(
            screenBackingScale: screen?.backingScaleFactor ?? 1,
            pointPixelScale: pointPixelScale
        )
    }

    private func saveEditedSmartCapture(
        image: CGImage,
        at url: URL?,
        configuration: ScreenCaptureSaveConfiguration
    ) {
        guard let url else { return }
        let sendableImage = SendableScreenCaptureImage(value: image)
        Task { [weak self] in
            do {
                let size = try await Task.detached(priority: .utility) {
                    try ScreenCaptureStorage.replace(
                        image: sendableImage,
                        at: url,
                        configuration: configuration
                    )
                }.value
                guard let self else { return }
                self.lastCaptureSize = size
                if self.settings.copyAfterCapture {
                    SmartCaptureClipboard.copy(
                        imageURL: url,
                        to: self.clipboardPasteboard
                    )
                }
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func deleteHistoryItem(_ item: SmartCaptureHistoryItem) {
        guard captureHistory.contains(item), !historyFileOperations.contains(item.id) else { return }
        captureHistory = SmartCaptureHistoryStore.remove(item.id, from: captureHistory)
        SmartCaptureHistoryStore.save(captureHistory)
    }

    func trashHistoryItem(_ item: SmartCaptureHistoryItem) {
        trashHistoryItem(item, persisted: true, completion: nil)
    }

    private func trashHistoryItem(_ item: SmartCaptureHistoryItem, persisted: Bool, completion: ((Bool) -> Void)?) {
        guard (!persisted || captureHistory.contains(item)), !historyFileOperations.contains(item.id) else {
            completion?(false)
            return
        }
        let leaseManager = ClipboardArtifactLeaseManager.shared
        leaseManager.synchronizeWithGeneralPasteboard()
        guard !leaseManager.isReferencedByPasteboard(url: item.url),
              QuickAccessManager.shared.canTrashFromHistory(item.url),
              QuickAccessManager.shared.items.allSatisfy({
                  $0.url.standardizedFileURL != item.url.standardizedFileURL ||
                  ($0.fileOperationsAllowed && !$0.processingState.isProcessing && !$0.isWindowOpen)
              }) else {
            historyFileError = AppText.value("scHistoryFileBusy", language: language)
            completion?(false)
            return
        }
        historyFileOperations.insert(item.id)
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try CaptureHistoryFile.trash(item) }
            }.value
            guard let self else { completion?(false); return }
            self.historyFileOperations.remove(item.id)
            switch result {
            case .success:
                if self.captureHistory.contains(item) { self.deleteHistoryItem(item) }
                completion?(true)
                let cards = QuickAccessManager.shared
                for card in cards.items where card.url.standardizedFileURL == item.url.standardizedFileURL {
                    cards.dismissCard(id: card.id)
                }
                await self.refreshDiskUsage()
            case .failure(let error):
                self.historyFileError = error is CaptureHistoryFile.Failure
                    ? AppText.value("scHistoryFileChanged", language: self.language)
                    : AppText.value("scHistoryTrashFailed", language: self.language, error.localizedDescription)
                completion?(false)
            }
        }
    }

    func locateHistoryItem(_ item: SmartCaptureHistoryItem, at url: URL) {
        guard captureHistory.contains(item), !historyFileOperations.contains(item.id) else { return }
        historyFileOperations.insert(item.id)
        Task { [weak self] in
            let relocated = await Task.detached(priority: .userInitiated) {
                try? CaptureHistoryFile.relocated(item, to: url)
            }.value
            guard let self else { return }
            self.historyFileOperations.remove(item.id)
            guard let index = self.captureHistory.firstIndex(of: item) else { return }
            guard let relocated, !self.captureHistory.contains(where: {
                $0.id != item.id && $0.url.standardizedFileURL == url.standardizedFileURL
            }) else {
                self.historyFileError = AppText.value("scHistoryRelocationFailed", language: self.language)
                return
            }
            self.captureHistory[index] = relocated
            SmartCaptureHistoryStore.save(self.captureHistory)
        }
    }

    func revealHistoryItem(_ item: SmartCaptureHistoryItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func smartCaptureOutputFolder() -> String {
        // A missing user-selected volume is a failed save. Only a first-time
        // user with no destination may implicitly use Pictures.
        let selected = settings.outputFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !selected.isEmpty { return selected }
        let folder = defaultCaptureOutputFolderURL()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.path
    }

    #if DEBUG
    /// Test seam: lets a test pin post-capture actions without touching the
    /// user's persisted configuration.
    func testUpdateSettings(_ mutate: (inout ScreenCaptureSettings) -> Void) {
        updateSettings(mutate)
    }
    #endif

    private func updateSettings(_ mutate: (inout ScreenCaptureSettings) -> Void) {
        guard !isLoading else { return }
        mutate(&settings)
        CloudManager.shared.apply(settings: settings.imageHosting)
        persist?()
    }

    // MARK: - Permission

    func requestScreenPermission() {
        if CGPreflightScreenCaptureAccess() {
            hasScreenPermission = true
            return
        }
        // Permission is requested only by this explicit settings action. All
        // capture shortcuts and menu entries remain side-effect free.
        _ = CGRequestScreenCaptureAccess()
        startPermissionPoll()
    }

    func openScreenCaptureSettings() {
        let urls = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.ScreenCapture-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.security"
        ]
        for value in urls {
            guard let url = URL(string: value), NSWorkspace.shared.open(url) else { continue }
            return
        }
    }

    private func startPermissionPoll() {
        permissionPollTask?.cancel()
        permissionPollTask = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                let granted = CGPreflightScreenCaptureAccess()
                await MainActor.run {
                    self.hasScreenPermission = granted
                    if granted {
                        self.isPermissionError = false
                        self.errorMessage = nil
                    }
                }
                if granted { break }
            }
        }
    }

    /// Screen-recording consent returned while running (the watcher posts this
    /// after the user re-confirms in System Settings, typically following an
    /// app update). Clear every latched denied state and bring the auto loop
    /// back, so re-confirming consent never requires an app restart.
    func handleScreenRecordingPermissionGranted() {
        guard isRunning else { return }
        hasScreenPermission = true
        // The permission failure paths report through different strings
        // (localized hint vs. enum description); the flag, not the text,
        // marks a message as permission-related.
        if isPermissionError {
            errorMessage = nil
        }
        isPermissionError = false
        permissionPollTask?.cancel()
        permissionPollTask = nil
        checkAndStartCapture()
    }

    private func installPermissionRecovery() {
        guard permissionRecoveryObserver == nil else { return }
        permissionRecoveryObserver = NotificationCenter.default.addObserver(
            forName: .screenRecordingPermissionGranted,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenRecordingPermissionGranted()
            }
        }
    }

    // MARK: - Capture loop

    func checkAndStartCapture() {
        guard isRunning, settings.isEnabled else { stopCaptureLoop(); return }
        guard settings.screenshotEnabled else { stopCaptureLoop(); return }
        guard settings.isOutputFolderValid else {
            errorMessage = ScreenCaptureError.noOutputFolder.errorDescription
            return
        }
        if !hasScreenPermission {
            hasScreenPermission = preflightScreenPermission()
        }
        if !hasScreenPermission {
            isPermissionError = true
            errorMessage = ScreenCaptureError.permissionRequired.errorDescription
            return
        }
        isPermissionError = false
        guard !isLoopRunning else { return }
        startCaptureLoop()
    }

    private func startCaptureLoop(immediateCapture: Bool = true) {
        captureTask?.cancel()
        isLoopRunning = true
        captureTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.isRunning else { return }
            if immediateCapture {
                // Immediate first capture only when the loop first starts.
                await self.performCapture()
            }
            while !Task.isCancelled {
                let interval = self.settings.currentIntervalMinutes(at: self.currentDate)
                let next = self.currentDate.addingTimeInterval(TimeInterval(interval * 60))
                self.nextCaptureDate = next
                do {
                    try await Task.sleep(for: .seconds(interval * 60))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await self.performCapture()
            }
        }
    }

    private func stopCaptureLoop() {
        captureTask?.cancel()
        captureTask = nil
        isLoopRunning = false
        nextCaptureDate = nil
    }

    private func restartLoopIfRunning() {
        guard isLoopRunning else { return }
        startCaptureLoop(immediateCapture: false)
    }

    // MARK: - Manual capture

    func captureNow() {
        guard !isCapturing else { return }
        if !hasScreenPermission {
            hasScreenPermission = preflightScreenPermission()
            if !hasScreenPermission {
                isPermissionError = true
                errorMessage = ScreenCaptureError.permissionRequired.errorDescription
                return
            }
            isPermissionError = false
        }
        Task { await performCapture() }
    }

    // MARK: - Capture execution

    private func performCapture() async {
        guard !Task.isCancelled else { return }
        #if DEBUG
        if let testScheduledCapture { testScheduledCapture(); return }
        #endif
        guard !isCapturing else { return }
        guard settings.isOutputFolderValid else {
            errorMessage = ScreenCaptureError.noOutputFolder.errorDescription
            return
        }
        // Skip when the display is asleep to avoid blank screenshots.
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return }

        isCapturing = true
        defer { isCapturing = false }

        do {
            let batch = try await captureAndSaveAllDisplays()
            let saved = batch.savedImages
            guard !Task.isCancelled else { return }
            if !saved.isEmpty {
                lastCaptureDate = currentDate
                let savedBytes = saved.reduce(Int64(0)) { $0 + $1.size }
                lastCaptureSize = savedBytes
                captureCount += 1
                screenshotCount += saved.count
                totalDiskUsage += savedBytes
                diskUsageRevision += 1
                errorMessage = batch.missingDisplayIDs.isEmpty
                    ? nil
                    : AppText.value("scCompositeMissingDisplays", language: language)
                        .replacingOccurrences(
                            of: "{displays}",
                            with: batch.missingDisplayIDs.map(String.init).joined(separator: ", ")
                        )
                isPermissionError = false
            }
            await cleanupOldScreenshots()
        } catch {
            isPermissionError = false
            errorMessage = error.localizedDescription
        }
    }

    private func captureAndSaveAllDisplays() async throws -> ScreenCaptureScheduledBatch {
        let saveConfiguration = ScreenCaptureSaveConfiguration(
            outputFolder: settings.outputFolder,
            imageFormat: settings.imageFormat,
            quality: settings.quality
        )
        // Scheduled screenshots are full-display captures, so ScreenCaptureKit
        // adds no filtering value here. Its repeated XPC/Mach-message path can
        // retain hundreds of megabytes over a long-running periodic loop on
        // macOS 26. CoreGraphics returns one image that we encode immediately,
        // keeping the screenshot payload out of that queue and out of memory
        // after each display is written.
        let showsCursor = settings.showsCursor
        let screens = settings.captureAllDisplays ? NSScreen.screens : [NSScreen.main].compactMap { $0 }
        let captureDate = currentDate
        let batch = try await ScreenCaptureImageCapturePipeline.captureAndSave(
            displayIndices: screens.indices,
            multiDisplay: screens.count > 1,
            capture: { index in
                guard let displayID = screens[index].displayID else { return nil }
                return SmartDisplaySnapshotCapture.capture(
                    displayID: displayID,
                    on: screens[index],
                    showsCursor: showsCursor
                )
            },
            save: { image, displayIndex in
                try ScreenCaptureStorage.save(
                    image: SendableScreenCaptureImage(value: image),
                    displayIndex: displayIndex,
                    date: captureDate,
                    configuration: saveConfiguration,
                    retention: .scheduled
                )
            }
        )
        let missingDisplayIDs = batch.missingDisplayIndices.compactMap { index in
            screens.indices.contains(index) ? screens[index].displayID : nil
        }
        guard !batch.savedImages.isEmpty else {
            if screens.count > 1, !missingDisplayIDs.isEmpty {
                throw CaptureCompositeError.missingSnapshots(missingDisplayIDs.sorted())
            }
            throw ScreenCaptureError.noDisplayFound
        }
        return ScreenCaptureScheduledBatch(
            savedImages: batch.savedImages,
            missingDisplayIDs: missingDisplayIDs
        )
    }

    private func captureDisplay(
        _ display: SCDisplay,
        showsCursor: Bool,
        content: SCShareableContent
    ) async throws -> CGImage {
        let chromeIDs = CaptureChromeWindowRegistry.shared.excludedWindowIDs()
        let excludedWindows = content.windows.filter { chromeIDs.contains($0.windowID) }
        let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
        let configuration = SCStreamConfiguration()
        configuration.queueDepth = SnapzyCaptureConfiguration.singleFrameQueueDepth
        configuration.showsCursor = showsCursor
        configuration.scalesToFit = true
        var pointPixelScale: CGFloat?
        if #available(macOS 14.0, *) {
            pointPixelScale = CGFloat(filter.pointPixelScale)
        }
        let (width, height) = pixelSize(for: display, pointPixelScale: pointPixelScale)
        configuration.width = width
        configuration.height = height
        if #available(macOS 14.2, *) {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        } else {
            return try await captureDisplayWithStream(filter: filter, configuration: configuration)
        }
    }

    private func captureDisplayWithStream(filter: SCContentFilter, configuration: SCStreamConfiguration) async throws -> CGImage {
        try await SnapzySingleFrameCaptureSession.capture(
            contentFilter: filter,
            configuration: configuration
        )
    }

    /// Returns pixel dimensions for the given display, matching by display ID
    /// and preferring ScreenCaptureKit's point-to-pixel scale.
    private func pixelSize(
        for display: SCDisplay,
        pointPixelScale: CGFloat? = nil
    ) -> (width: Int, height: Int) {
        guard let screen = NSScreen.screens.first(where: { $0.displayID == display.displayID }) else {
            // SCDisplay dimensions are already in pixels; never assume Retina.
            return (max(1, display.width), max(1, display.height))
        }
        let info = CaptureScreenInfo(
            displayID: display.displayID,
            frame: screen.frame,
            backingScaleFactor: screen.backingScaleFactor,
            pixelWidth: display.width,
            pixelHeight: display.height
        )
        let size = CaptureDisplayResolver.pixelSize(for: info, pointPixelScale: pointPixelScale)
        return (max(1, Int(size.width)), max(1, Int(size.height)))
    }

    // MARK: - Disk usage & cleanup

    func refreshDiskUsage() async {
        while !Task.isCancelled {
            let originalFolder = settings.outputFolder
            guard let folder = effectiveCaptureFolderURL() else {
                totalDiskUsage = 0
                screenshotCount = 0
                return
            }
            let revision = diskUsageRevision
            let statistics = await Task.detached(priority: .utility) {
                ScreenCaptureStorage.statistics(at: folder)
            }.value
            guard settings.outputFolder == originalFolder else { continue }
            guard diskUsageRevision == revision else { continue }
            totalDiskUsage = statistics.bytes
            screenshotCount = statistics.count
            diskUsageRevision += 1
            return
        }
    }

    func cleanupOldScreenshots() async {
        guard settings.maxRetentionDays > 0,
              let folder = effectiveCaptureFolderURL() else { return }
        let originalFolder = settings.outputFolder
        let cutoff = settings.maxRetentionDays
        let revision = diskUsageRevision
        let deleted = await Task.detached(priority: .utility) {
            await ScreenCaptureStorage.cleanup(folder: folder.path, maximumAgeInDays: cutoff)
        }.value
        guard settings.outputFolder == originalFolder, deleted.count > 0 else { return }
        let deletedURLs = Set(deleted.deletedURLs.map(ScreenCaptureStorage.canonicalFileURL))
        let deletedHistoryPaths = captureHistory
            .filter { deletedURLs.contains(ScreenCaptureStorage.canonicalFileURL($0.url)) }
            .map(\.path)
        for path in deletedHistoryPaths {
            SmartCaptureHistoryStore.remove(path: path)
        }
        captureHistory = SmartCaptureHistoryStore.entries()
        for item in QuickAccessManager.shared.items
        where deletedURLs.contains(ScreenCaptureStorage.canonicalFileURL(item.url)) {
            QuickAccessManager.shared.removeItem(id: item.id)
        }
        guard diskUsageRevision == revision else {
            await refreshDiskUsage()
            return
        }
        totalDiskUsage = max(0, totalDiskUsage - deleted.bytes)
        screenshotCount = max(0, screenshotCount - deleted.count)
        diskUsageRevision += 1
    }

    // MARK: - Helpers

    func formattedDiskUsage() -> String {
        ByteCountFormatter.string(fromByteCount: totalDiskUsage, countStyle: .file)
    }

    func formattedLastCaptureSize() -> String {
        ByteCountFormatter.string(fromByteCount: lastCaptureSize, countStyle: .file)
    }
}

// MARK: - View

struct ScreenCaptureView: View {
    @EnvironmentObject private var appModel: MacPilotModel
    @ObservedObject var capture: ScreenCaptureModel
    @ObservedObject private var cloudManager = CloudManager.shared
    @Binding var openShortcutEditor: Bool
    @State private var showingFolderPicker = false
    @State private var showingSmartShortcutEditor = false
    @State private var showingShortcutListEditor = false
    @State private var editingShortcutKind: ScreenCaptureShortcutKind = .smartElement
    @State private var resetFailureMessage: String?
    @State private var imageHostingCredential: ImageHostingCredentialDraft?
    @State private var imageHostingCredentialMessage: String?
    @State private var pendingCredentialRemoval: ImageHostingProvider?
    @State private var showingQuickAccessSettings = false
    @State private var storageRefreshID = UUID()
    @State private var refreshingStorage = false
    @State private var postCaptureMode: CaptureMode = .area

    init(
        capture: ScreenCaptureModel,
        openShortcutEditor: Binding<Bool> = .constant(false)
    ) {
        self.capture = capture
        self._openShortcutEditor = openShortcutEditor
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(t("screenCapture"))
                    .font(.system(size: 30, weight: .bold))
                Text(t("screenCaptureSubtitle"))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 36)
            .padding(.top, 34)
            .padding(.bottom, 24)

            ScrollView {
                VStack(spacing: 24) {
                    smartCaptureCard
                    postCaptureModeCard
                    imageHostingCard
                    outputCard
                    scheduleCard
                    qualityCard
                    historyCard
                    statusCard
                        .onReceive(NotificationCenter.default.publisher(for: SmartCaptureHistoryStore.externalChangeNotification)) { _ in
                            storageRefreshID = UUID()
                        }
                        .task(id: storageRefreshID) {
                            // Coalesce a burst of card saves while Settings is
                            // visible. No background polling of the output folder.
                            let request = storageRefreshID
                            refreshingStorage = true
                            defer { if request == storageRefreshID { refreshingStorage = false } }
                            do { try await Task.sleep(for: .milliseconds(300)) }
                            catch { return }
                            await capture.refreshDiskUsage()
                        }
                }
                .padding(.horizontal, 36)
                .padding(.bottom, 30)
            }
        }
        .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result {
                capture.setOutputFolder(url)
            }
        }
        .sheet(isPresented: $showingSmartShortcutEditor) {
            SmartCaptureShortcutEditor(capture: capture, kind: editingShortcutKind)
        }
        .sheet(isPresented: $showingShortcutListEditor) {
            SmartCaptureShortcutListEditor(capture: capture)
        }
        .sheet(isPresented: $openShortcutEditor) {
            SmartCaptureShortcutListEditor(capture: capture)
        }
        .sheet(isPresented: $showingQuickAccessSettings) {
            QuickAccessSettingsView(capture: capture, language: appModel.language)
        }
    }

    private func t(_ key: String, _ args: CVarArg...) -> String {
        AppText.value(key, language: appModel.language, arguments: args)
    }

    // MARK: - Output folder card

    private var smartCaptureCard: some View {
        SettingsCard {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13).fill(Color.blue.opacity(0.13))
                    Image(systemName: "viewfinder")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.blue)
                }
                .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 3) {
                    Text(t("scSmartCapture")).font(.headline)
                    Text(t("scSmartCaptureHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                shortcutBadge(for: .smartElement)
                Button(t("scChangeShortcut")) { editShortcut(.smartElement) }
                    .buttonStyle(.bordered)
                Button(t("scRepeatArea")) { capture.repeatSmartCapture() }
                    .buttonStyle(.bordered)
                Button(t("scSmartCaptureNow")) { capture.startSmartCapture() }
                    .buttonStyle(.borderedProminent)
            }

            Divider()

            Toggle(t("scEnableSmartCapture"), isOn: Binding(
                get: { capture.settings.smartCaptureEnabled },
                set: { capture.setSmartCaptureEnabled($0) }
            ))
            Text(t("scQuickAccessHint"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle(isOn: Binding(
                get: { capture.settings.saveAfterCapture },
                set: { capture.setSaveAfterCapture($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("scSaveAfterCapture"))
                    Text(t("scSaveAfterCaptureHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            Toggle(t("scCopyAfterCapture"), isOn: Binding(
                get: { capture.settings.copyAfterCapture },
                set: { capture.setCopyAfterCapture($0) }
            ))
            .toggleStyle(.checkbox)
            HStack {
                Toggle(t("scShowQuickAccess"), isOn: Binding(
                    get: { capture.settings.showQuickAccess },
                    set: { capture.setShowQuickAccess($0) }
                ))
                .toggleStyle(.checkbox)
                Spacer()
                Button(t("scConfigureQuickAccess")) { showingQuickAccessSettings = true }
            }
            Toggle(t("scPinAfterSmartCapture"), isOn: Binding(
                get: { capture.settings.pinAfterCapture },
                set: { capture.setPinAfterCapture($0) }
            ))
            .toggleStyle(.checkbox)
            VStack(alignment: .leading, spacing: 8) {
                Text(t("scPinCornerStyle"))
                Picker(t("scPinCornerStyle"), selection: Binding(
                    get: { capture.settings.pinCornerStyle },
                    set: { capture.setPinCornerStyle($0) }
                )) {
                    ForEach(ScreenCapturePinCornerStyle.allCases) { style in
                        Text(pinCornerStyleLabel(style)).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(t("scPinCornerStyleHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(t("scSmartCaptureResources"))
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()
            HStack {
                Text(t("scShortcutModes"))
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button {
                    showingShortcutListEditor = true
                } label: {
                    Label(t("scEditShortcuts"), systemImage: "keyboard")
                }
                .buttonStyle(.bordered)
            }
            shortcutRow(.area, action: { capture.startAreaCapture() })
            shortcutRow(.repeatArea, action: { capture.repeatSmartCapture() })
            shortcutRow(.delayedArea, action: { capture.startDelayedAreaCapture() })
            HStack(spacing: 12) {
                Image(systemName: "hourglass")
                    .foregroundStyle(.secondary)
                    .frame(width: 22)
                Text(t("scDelayedCaptureSeconds"))
                Text(t("scDelayedCaptureSecondsHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: Binding(
                    get: { capture.settings.delayedCaptureSeconds },
                    set: { capture.setDelayedCaptureSeconds($0) }
                )) {
                    ForEach([3, 5, 10], id: \.self) { seconds in
                        Text(t("scSecondsValue", seconds)).tag(seconds)
                    }
                }
                .labelsHidden()
                .frame(width: 110)
            }
            shortcutRow(.applicationWindow, action: { capture.startApplicationWindowCapture() })
            shortcutRow(.fullscreen, action: { capture.captureFullscreen() })
            shortcutRow(.activeWindow, action: { capture.captureActiveWindow() })
            shortcutRow(.areaAnnotate, action: { capture.startAreaAnnotateCapture() })
            shortcutRow(.ocr, action: { capture.startOCRCapture() })
            shortcutRow(.scrolling, action: { capture.startScrollingCapture() })
            shortcutRow(.objectCutout, action: { capture.startObjectCutoutCapture() })
            shortcutRow(.pin, action: { capture.startPinCapture() })
        }
    }

    // MARK: - Per-mode post-capture card

    private static let configurablePostCaptureModes: [CaptureMode] = [
        .area, .applicationWindow, .activeWindow, .fullscreen, .smartElement, .scrolling
    ]

    private var globalPostCaptureActions: PostCaptureActionSet {
        PostCaptureActionSet(legacy: capture.settings)
    }

    private func selectedPostCaptureActions() -> PostCaptureActionSet {
        capture.settings.postCaptureConfiguration.perModeActions[postCaptureMode.rawValue]
            ?? globalPostCaptureActions
    }

    private func updateSelectedPostCaptureActions(_ mutate: (inout PostCaptureActionSet) -> Void) {
        var actions = selectedPostCaptureActions()
        mutate(&actions)
        capture.setPerModePostCaptureActions(actions, for: postCaptureMode)
    }

    private func postCaptureModeLabel(_ mode: CaptureMode) -> String {
        switch mode {
        case .area: return t("scPostCaptureModeArea")
        case .applicationWindow: return t("scPostCaptureModeApplicationWindow")
        case .activeWindow: return t("scPostCaptureModeActiveWindow")
        case .fullscreen: return t("scPostCaptureModeFullscreen")
        case .smartElement: return t("scPostCaptureModeSmartElement")
        case .scrolling: return t("scPostCaptureModeScrolling")
        case .pin, .other: return t("scPostCaptureModeOther")
        }
    }

    private var postCaptureModeCard: some View {
        SettingsCard {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13).fill(Color.purple.opacity(0.13))
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.purple)
                }
                .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 3) {
                    Text(t("scPostCapturePerMode")).font(.headline)
                    Text(t("scPostCapturePerModeHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack {
                Text(t("scPostCaptureModeLabel"))
                Spacer()
                Menu(t("scActionPresets")) {
                    ForEach(ScreenCaptureActionPreset.allCases, id: \.self) { preset in
                        if let actions = preset.actions(for: postCaptureMode) {
                            Button(t(preset.titleKey)) {
                                capture.setPerModePostCaptureActions(actions, for: postCaptureMode)
                            }
                        }
                    }
                }
                .fixedSize()
                Picker(t("scPostCaptureModeLabel"), selection: $postCaptureMode) {
                    ForEach(Self.configurablePostCaptureModes, id: \.self) { mode in
                        Text(postCaptureModeLabel(mode)).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 220)
            }

            let summary = selectedPostCaptureActions().summaryKeys(for: postCaptureMode)
            if summary.isEmpty {
                Label(t("scActionsEmpty"), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                Text(t("scActionSummary", summary.map { t($0) }.joined(separator: " · ")))
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Toggle(t("scPostCaptureFollowGlobal"), isOn: Binding(
                get: {
                    capture.settings.postCaptureConfiguration
                        .perModeActions[postCaptureMode.rawValue] == nil
                },
                set: { follow in
                    capture.setPerModePostCaptureActions(
                        follow ? nil : globalPostCaptureActions,
                        for: postCaptureMode
                    )
                }
            ))
            .toggleStyle(.checkbox)

            if capture.settings.postCaptureConfiguration
                .perModeActions[postCaptureMode.rawValue] == nil {
                Text(t("scPostCaptureFollowGlobalHint", postCaptureModeLabel(postCaptureMode)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Toggle(t("scSaveAfterCapture"), isOn: Binding(
                    get: { selectedPostCaptureActions().saveToDisk },
                    set: { value in updateSelectedPostCaptureActions { $0.saveToDisk = value } }
                ))
                .toggleStyle(.checkbox)
                Toggle(t("scCopyAfterCapture"), isOn: Binding(
                    get: { selectedPostCaptureActions().copyToClipboard },
                    set: { value in updateSelectedPostCaptureActions { $0.copyToClipboard = value } }
                ))
                .toggleStyle(.checkbox)
                Toggle(t("scShowQuickAccess"), isOn: Binding(
                    get: { selectedPostCaptureActions().showQuickAccess },
                    set: { value in updateSelectedPostCaptureActions { $0.showQuickAccess = value } }
                ))
                .toggleStyle(.checkbox)
                Toggle(t("scPinAfterSmartCapture"), isOn: Binding(
                    get: { selectedPostCaptureActions().pinToScreen },
                    set: { value in updateSelectedPostCaptureActions { $0.pinToScreen = value } }
                ))
                .toggleStyle(.checkbox)
                if postCaptureMode != .scrolling {
                    Toggle(t("scPostCaptureOpenAnnotation"), isOn: Binding(
                        get: { selectedPostCaptureActions().openAnnotation },
                        set: { value in updateSelectedPostCaptureActions { $0.openAnnotation = value } }
                    ))
                    .toggleStyle(.checkbox)
                }
            }
        }
    }

    private var imageHostingCard: some View {
        SettingsCard {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13)
                        .fill(Color.orange.opacity(0.13))
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.orange)
                }
                .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 4) {
                    Text(t("scImageHosting"))
                        .font(.headline)
                    Text(t("scImageHostingHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(t("scImageHostingEnable"), isOn: Binding(
                get: { capture.settings.imageHosting.isEnabled },
                set: { capture.setImageHostingEnabled($0) }
            ))
            .toggleStyle(.switch)

            if capture.settings.imageHosting.isEnabled {
                let provider = capture.settings.imageHosting.provider
                Divider()

                Picker(t("scImageHostingProvider"), selection: Binding(
                    get: { capture.settings.imageHosting.provider },
                    set: {
                        guard $0 != capture.settings.imageHosting.provider else { return }
                        imageHostingCredential = nil
                        imageHostingCredentialMessage = nil
                        capture.setImageHostingProvider($0)
                    }
                )) {
                    ForEach(ImageHostingProvider.allCases) { provider in
                        Text(t(provider.titleKey)).tag(provider)
                    }
                }
                .pickerStyle(.menu)

                VStack(alignment: .leading, spacing: 6) {
                    Text(t("scImageHostingRepository"))
                        .font(.headline)
                    HStack(spacing: 8) {
                        TextField(
                            t("scImageHostingRepositoryOwnerPlaceholder"),
                            text: Binding(
                                get: { capture.settings.imageHosting.repositoryOwner },
                                set: { capture.setImageHostingRepositoryOwner($0) }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                        Text("/")
                            .foregroundStyle(.secondary)
                        TextField(
                            t("scImageHostingRepositoryNamePlaceholder"),
                            text: Binding(
                                get: { capture.settings.imageHosting.repositoryName },
                                set: { capture.setImageHostingRepositoryName($0) }
                            )
                        )
                        .textFieldStyle(.roundedBorder)
                    }
                    Text(t("scImageHostingRepositoryHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Text(t("scImageHostingBranch"))
                        .font(.headline)
                    TextField(
                        t("scImageHostingBranchPlaceholder"),
                        text: Binding(
                            get: { capture.settings.imageHosting.branch },
                            set: { capture.setImageHostingBranch($0) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)

                    Text(t("scImageHostingDirectory"))
                        .font(.headline)
                    TextField(
                        t("scImageHostingDirectoryPlaceholder"),
                        text: Binding(
                            get: { capture.settings.imageHosting.directory },
                            set: { capture.setImageHostingDirectory($0) }
                        )
                    )
                    .textFieldStyle(.roundedBorder)

                    if !capture.settings.imageHosting.isRepositoryValid {
                        Label(t("scImageHostingInvalidRepository"), systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(.orange.opacity(0.35))
                            )
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(t("scImageHostingToken"))
                            .font(.headline)
                        Spacer(minLength: 8)
                        Button {
                            NSWorkspace.shared.open(capture.settings.imageHosting.provider.tokenCreationURL)
                        } label: {
                            Label(
                                t("scImageHostingTokenOpenSettings", t(capture.settings.imageHosting.provider.titleKey)),
                                systemImage: "arrow.up.right.square"
                            )
                                .font(.caption)
                        }
                        .buttonStyle(.link)
                    }
                    Text(t(capture.settings.imageHosting.provider.tokenGuideKey))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        SecureField(t("scImageHostingTokenPlaceholder"), text: Binding(
                            get: { imageHostingCredential?.provider == provider ? imageHostingCredential?.text ?? "" : "" },
                            set: {
                                guard capture.settings.imageHosting.provider == provider else { return }
                                imageHostingCredential = ImageHostingCredentialDraft(provider: provider, text: $0)
                            }
                        ))
                            .id(provider)
                            .textFieldStyle(.roundedBorder)
                        Button(t("scImageHostingTokenSave")) {
                            guard let draft = imageHostingCredential else { return }
                            if cloudManager.storeCredential(draft) {
                                imageHostingCredential = nil
                                imageHostingCredentialMessage = nil
                            } else {
                                imageHostingCredentialMessage = t("scImageHostingCredentialSaveFailed")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(imageHostingCredential?.credential(for: provider) == nil)
                    }
                    HStack(spacing: 8) {
                        Label(
                            cloudManager.hasCredential
                                ? t("scImageHostingTokenStored")
                                : t("scImageHostingTokenNotStored"),
                            systemImage: cloudManager.hasCredential ? "checkmark.seal.fill" : "key"
                        )
                        .font(.caption)
                        .foregroundStyle(cloudManager.hasCredential ? .green : .secondary)
                        if cloudManager.hasCredential {
                            Button(t("scImageHostingTokenClear")) {
                                pendingCredentialRemoval = provider
                            }
                            .buttonStyle(.link)
                            .confirmationDialog(
                                t("scImageHostingClearQuestion", t(provider.titleKey)),
                                isPresented: Binding(
                                    get: { pendingCredentialRemoval != nil },
                                    set: { if !$0 { pendingCredentialRemoval = nil } }
                                ),
                                titleVisibility: .visible,
                                presenting: pendingCredentialRemoval
                            ) { selectedProvider in
                                Button(t("scImageHostingTokenClear"), role: .destructive) {
                                    guard selectedProvider == cloudManager.settings.provider,
                                          selectedProvider == capture.settings.imageHosting.provider else { return }
                                    imageHostingCredentialMessage = cloudManager.clearCredential()
                                        ? nil : t("scImageHostingCredentialClearFailed")
                                }
                                Button(t("cancel"), role: .cancel) {}
                            }
                        }
                    }
                    if let imageHostingCredentialMessage {
                        Text(imageHostingCredentialMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(.orange.opacity(0.35))
                            )
                    }
                }

                if capture.settings.imageHosting.isConfigured {
                    let hosting = capture.settings.imageHosting
                    Label(t("scImageHostingDestination", t(provider.titleKey),
                            hosting.repositoryOwner, hosting.repositoryName, hosting.branch,
                            hosting.normalizedDirectory), systemImage: "arrow.up.circle")
                        .font(.caption)
                        .textSelection(.enabled)
                }
                Text(t("scImageHostingConfiguredHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let lastError = cloudManager.lastError {
                    Label(
                        t("scImageHostingLastError", lastError),
                        systemImage: "xmark.octagon.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.orange.opacity(0.35))
                    )
                }

            }
        }
        .onAppear {
            cloudManager.apply(settings: capture.settings.imageHosting)
        }
    }

    private func editShortcut(_ kind: ScreenCaptureShortcutKind) {
        editingShortcutKind = kind
        showingSmartShortcutEditor = true
    }

    private func shortcutBadge(for kind: ScreenCaptureShortcutKind) -> some View {
        Text(capture.shortcutBinding(for: kind).displayName)
            .font(.system(.body, design: .monospaced).weight(.semibold))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func shortcutRow(_ kind: ScreenCaptureShortcutKind, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: kind == .area ? "rectangle.dashed" : kind == .repeatArea ? "arrow.clockwise" : kind == .delayedArea ? "timer" : kind == .applicationWindow ? "macwindow.on.rectangle" : kind == .fullscreen ? "rectangle.inset.filled" : kind == .activeWindow ? "macwindow" : kind == .scrolling ? "arrow.down.to.line.compact" : kind == .objectCutout ? "person.crop.circle" : kind == .pin ? "pin" : "text.viewfinder")
                .foregroundStyle(.secondary)
                .frame(width: 22)
            Text(t(kind.titleKey))
            Spacer()
            if let conflict = SmartCaptureSystemShortcutDetector.conflicts(
                for: capture.shortcutBinding(for: kind)
            ).first {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help(AppText.value(conflict.titleKey, language: appModel.language))
                    .accessibilityLabel(AppText.value(conflict.titleKey, language: appModel.language))
            }
            shortcutBadge(for: kind)
            Button(t("scChangeShortcut")) { editShortcut(kind) }
                .buttonStyle(.bordered)
            Button(t("scStartMode")) { action() }
                .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - Output folder card

    private var outputCard: some View {
        SettingsCard {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 13)
                        .fill(Color.purple.opacity(0.13))
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.purple)
                }
                .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 4) {
                    Text(t("scOutputFolder"))
                        .font(.headline)
                    Text(capture.settings.outputFolder.isEmpty
                         ? t("scNoFolder")
                         : capture.settings.outputFolder)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(t("scChooseFolder"), action: { showingFolderPicker = true })
                    .buttonStyle(.bordered)
            }

            Divider()

            Toggle(isOn: Binding(
                get: { capture.settings.captureAllDisplays },
                set: { capture.setCaptureAllDisplays($0) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(t("scCaptureAllDisplays"))
                    Text(t("scCaptureAllDisplaysHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle(isOn: Binding(
                get: { capture.settings.showsCursor },
                set: { capture.setShowsCursor($0) }
            )) {
                Text(t("scShowCursor"))
            }
        }
    }

    // MARK: - Schedule card

    private var scheduleCard: some View {
        SettingsCard {
            Text(t("scSchedule"))
                .font(.headline)

            HStack {
                Toggle(isOn: Binding(
                    get: { capture.settings.isEnabled },
                    set: { capture.setEnabled($0) }
                )) {
                    Text(t("scEnableCapture"))
                        .font(.headline)
                }
                .toggleStyle(.switch)
                Spacer()
                Button(t("scCaptureNow")) { capture.captureNow() }
                    .buttonStyle(.borderedProminent)
                    .disabled(capture.isCapturing || !capture.settings.isOutputFolderValid)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text(t("scBusyHours"))
                    .font(.subheadline.weight(.medium))
                HStack(spacing: 16) {
                    hourPicker(label: t("scStart"), value: Binding(
                        get: { capture.settings.busyStartHour },
                        set: { capture.setBusyStartHour($0) }
                    ))
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                    hourPicker(label: t("scEnd"), value: Binding(
                        get: { capture.settings.busyEndHour },
                        set: { capture.setBusyEndHour($0) }
                    ))
                    Spacer()
                }
                Text(t("scBusyHoursHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            intervalRow(
                label: t("scBusyInterval"),
                value: capture.settings.busyIntervalMinutes,
                onSet: { capture.setBusyIntervalMinutes($0) }
            )

            intervalRow(
                label: t("scIdleInterval"),
                value: capture.settings.idleIntervalMinutes,
                onSet: { capture.setIdleIntervalMinutes($0) }
            )

            HStack {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                Text(t("scCurrentInterval", capture.settings.currentIntervalMinutes()))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private func intervalRow(label: String, value: Int, onSet: @escaping (Int) -> Void) -> some View {
        HStack {
            Text(label)
            Spacer()
            Stepper(value: Binding(get: { value }, set: { onSet($0) }), in: 1...480, step: 1) {
                Text(t("scMinutesValue", value))
            }
        }
    }

    private func hourPicker(label: String, value: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Picker(label, selection: value) {
                ForEach(0..<24, id: \.self) { hour in
                    Text(String(format: "%02d:00", hour)).tag(hour)
                }
            }
            .labelsHidden()
            .frame(width: 100)
        }
    }

    // MARK: - Quality card

    private var qualityCard: some View {
        SettingsCard {
            Text(t("scQuality"))
                .font(.headline)

            VStack(alignment: .leading, spacing: 8) {
                Text(t("scFormat"))
                Picker(t("scFormat"), selection: Binding(
                    get: { capture.settings.imageFormat },
                    set: { capture.setImageFormat($0) }
                )) {
                    ForEach(ScreenCaptureImageFormat.allCases) { format in
                        Text(formatLabel(format)).tag(format)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            if capture.settings.imageFormat.supportsQuality {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(t("scCompressionQuality"))
                        Spacer()
                        Text(String(format: "%d%%", Int(capture.settings.quality * 100)))
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    SettingsSlider(value: Binding(
                        get: { capture.settings.quality },
                        set: { capture.setQuality($0) }
                    ), in: 0.1...1.0, step: 0.05,
                       label: t("scCompressionQuality"),
                       format: { String(format: "%d%%", Int($0 * 100)) })
                    Text(t("scQualityHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text(t("scRetention"))
                HStack {
                    Stepper(value: Binding(
                        get: { capture.settings.maxRetentionDays },
                        set: { capture.setMaxRetentionDays($0) }
                    ), in: 0...365, step: 1) {
                        Text(capture.settings.maxRetentionDays == 0
                             ? t("scRetentionDisabled")
                             : t("scRetentionDays", capture.settings.maxRetentionDays))
                    }
                    Spacer()
                }
                Text(t("scRetentionHint"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func formatLabel(_ format: ScreenCaptureImageFormat) -> String {
        switch format {
        case .heic: return t("scFormatHEIC")
        case .jpeg: return t("scFormatJPEG")
        case .png: return t("scFormatPNG")
        }
    }

    private func pinCornerStyleLabel(_ style: ScreenCapturePinCornerStyle) -> String {
        switch style {
        case .rounded: return t("scPinCornerRounded")
        case .square: return t("scPinCornerSquare")
        }
    }

    // MARK: - Status card

    private var statusCard: some View {
        SettingsCard {
            HStack {
                Text(t("scStatus")).font(.headline)
                Spacer()
                if refreshingStorage { ProgressView().controlSize(.small) }
                Button {
                    storageRefreshID = UUID()
                } label: {
                    Label(t("scStorageRefresh"), systemImage: "arrow.clockwise")
                }
                .disabled(refreshingStorage)
                .help(t("scStorageScope"))
            }

            if !capture.hasScreenPermission {
                Label(t("scPermissionRequired"), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                HStack {
                    Button(t("scGrantPermission")) { capture.requestScreenPermission() }
                        .buttonStyle(.bordered)
                    Button(t("scOpenPermissionSettings")) { capture.openScreenCaptureSettings() }
                        .buttonStyle(.bordered)
                    Button(appModel.isResettingScreenCapture ? t("scResettingPermission") : t("scResetPermission"), role: .destructive) {
                        Task {
                            resetFailureMessage = await appModel.resetScreenCapturePermission(presentFailureAlert: false)
                            guard resetFailureMessage == nil else { return }
                            appModel.terminateAfterSheetsClose(.screenCaptureReset)
                        }
                    }
                    .disabled(appModel.isResettingScreenCapture)
                }
                Label(t("scPermissionRecoveryHint"), systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let resetFailureMessage {
                    Text(resetFailureMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            if capture.isPermissionError {
                Label(t("scPermissionRestartHint"), systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
            } else if let error = capture.errorMessage {
                Label(error, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
            }

            HStack(spacing: 24) {
                statusItem(t("scStatusRunning"), value: capture.isLoopRunning ? t("scYes") : t("scNo"))
                statusItem(t("scCaptureCount"), value: "\(capture.captureCount)")
                statusItem(t("scScreenshotCount"), value: "\(capture.screenshotCount)")
                    .help(t("scStorageScope"))
            }

            HStack(spacing: 24) {
                statusItem(t("scDiskUsage"), value: capture.formattedDiskUsage())
                if let lastDate = capture.lastCaptureDate {
                    statusItem(t("scLastCapture"), value: lastDate.formatted(.dateTime.hour().minute().month().day().locale(appModel.language.locale)))
                }
                if capture.lastCaptureSize > 0 {
                    statusItem(t("scLastSize"), value: capture.formattedLastCaptureSize())
                }
            }

            if let nextDate = capture.nextCaptureDate, capture.isLoopRunning {
                HStack {
                    Image(systemName: "clock")
                        .foregroundStyle(.secondary)
                    Text(t("scNextCapture", nextDate.formatted(.dateTime.hour().minute().locale(appModel.language.locale))))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var historyCard: some View {
        SettingsCard {
            HStack {
                Text(t("scHistory")).font(.headline)
                Spacer()
                Text("\(capture.captureHistory.count)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            if capture.captureHistory.isEmpty {
                Text(t("scHistoryEmpty"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(capture.captureHistory) { item in
                        ScreenCaptureHistoryRow(capture: capture, item: item, language: appModel.language)
                    }
                }
            }
        }
        .alert(t("scHistoryActionFailed"), isPresented: Binding(
            get: { capture.historyFileError != nil },
            set: { if !$0 { capture.historyFileError = nil } }
        )) {
            Button(t("scShortcutDone"), role: .cancel) { capture.historyFileError = nil }
        } message: {
            Text(capture.historyFileError ?? "")
        }
    }

    private func statusItem(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(.body, design: .monospaced))
        }
    }
}

private struct ScreenCaptureHistoryRow: View {
    @ObservedObject var capture: ScreenCaptureModel
    let item: SmartCaptureHistoryItem
    let language: AppLanguage
    @State private var status: CaptureHistoryFileStatus?
    @State private var locating = false
    @State private var confirmingTrash = false
    @State private var refreshID = UUID()

    private var canRead: Bool { status == .available || status == .unverified }
    private func t(_ key: String) -> String { AppText.value(key, language: language) }

    var body: some View {
        HStack(spacing: 10) {
            if canRead {
                SmartCaptureHistoryThumbnail(url: item.url, kind: item.kind)
                    .id(item.fileIdentity)
            } else {
                Image(systemName: "photo.badge.exclamationmark")
                    .frame(width: 100, height: 68)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url.lastPathComponent)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 5) {
                    Text(historyKindLabel(item.kind))
                    if let duration = item.duration, duration > 0 {
                        Text("· \(formatMediaDuration(duration))")
                    }
                    if item.width > 0 && item.height > 0 { Text("· \(item.width) × \(item.height)") }
                    Text("· \(ByteCountFormatter.string(fromByteCount: item.byteCount, countStyle: .file))")
                }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if status == .unavailable || status == .changed {
                    Text(t(status == .changed ? "scHistoryChanged" : "scHistoryUnavailable"))
                        .font(.caption).foregroundStyle(.orange)
                }
                Text(item.date.formatted(.dateTime.month().day().hour().minute().locale(language.locale)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if canRead {
                if item.kind == .video {
                    Button(t("scEditMedia")) { capture.editHistoryItem(item) }
                } else {
                    Button(t("scReveal")) { capture.revealHistoryItem(item) }
                }
            } else if status != nil {
                Button(t("scHistoryLocate")) { locating = true }
            }
            Menu {
                Button(t("scHistoryRemoveOnly")) { capture.deleteHistoryItem(item) }
                Button(t("scHistoryRefresh")) { refreshID = UUID() }
                if status == .unverified {
                    Button(t("scHistoryLocate")) { locating = true }
                }
                if status == .available {
                    Divider()
                    Button(t("scHistoryTrash"), role: .destructive) { confirmingTrash = true }
                }
            } label: {
                Label(t("scHistoryOptions"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(t("scHistoryRemoveHint"))
        }
        .padding(.vertical, 4)
        .disabled(capture.historyFileOperations.contains(item.id))
        .confirmationDialog(
            AppText.value("scHistoryTrashQuestion", language: language, item.url.lastPathComponent),
            isPresented: $confirmingTrash, titleVisibility: .visible
        ) {
            Button(t("scHistoryTrash"), role: .destructive) { capture.trashHistoryItem(item) }
            Button(t("cancel"), role: .cancel) {}
        } message: {
            Text(item.url.path)
        }
        .fileImporter(isPresented: $locating, allowedContentTypes: [item.isRecordingAudio ? .audio : (item.kind == .video ? .movie : .image)]) { result in
            if case .success(let url) = result { capture.locateHistoryItem(item, at: url) }
        }
        .onChange(of: item) { _, _ in refreshID = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in
            refreshID = UUID()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in
            refreshID = UUID()
        }
        .task(id: refreshID) {
            let snapshot = item
            let result = await Task.detached(priority: .utility) { CaptureHistoryFileStatus.check(snapshot) }.value
            guard !Task.isCancelled else { return }
            status = result
        }
    }

    private func historyKindLabel(_ kind: SmartCaptureHistoryKind) -> String {
        switch kind {
        case .screenshot: return t("scHistoryScreenshot")
        case .video: return t(item.isRecordingAudio ? "recAudio" : "scHistoryVideo")
        case .gif: return t("scHistoryGIF")
        }
    }

    private func formatMediaDuration(_ duration: TimeInterval) -> String {
        let totalSeconds = max(0, Int(exactly: duration.rounded()) ?? 0)
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }
}

private struct SmartCaptureHistoryThumbnail: View {
    let url: URL
    let kind: SmartCaptureHistoryKind
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.secondary.opacity(0.12)
                    Image(systemName: kind == .screenshot ? "photo" : (RecordingFile.isAudio(url) ? "waveform" : "play.rectangle"))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 100, height: 68)
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .task(id: url) {
            let thumbnail = await SmartCaptureThumbnail.load(url: url)
            guard !Task.isCancelled else { return }
            if let thumbnail {
                image = NSImage(
                    cgImage: thumbnail,
                    size: NSSize(width: thumbnail.width, height: thumbnail.height)
                )
            } else {
                image = nil
            }
        }
        .onDisappear { image = nil }
    }
}

private struct SmartCaptureShortcutListEditor: View {
    @EnvironmentObject private var appModel: MacPilotModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var capture: ScreenCaptureModel
    @State private var editingKind: ScreenCaptureShortcutKind?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(AppText.value("scEditShortcuts", language: appModel.language))
                .font(.title2.bold())
            Text(AppText.value("scShortcutHint", language: appModel.language))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            ScrollView {
                VStack(spacing: 8) {
                    ForEach(ScreenCaptureShortcutKind.allCases) { kind in
                        HStack(spacing: 12) {
                            Text(AppText.value(kind.titleKey, language: appModel.language))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            if let conflict = SmartCaptureSystemShortcutDetector.conflicts(
                                for: capture.shortcutBinding(for: kind)
                            ).first {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .help(AppText.value(conflict.titleKey, language: appModel.language))
                            }
                            Text(capture.shortcutBinding(for: kind).displayName)
                                .font(.system(.body, design: .monospaced).weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                            Button(AppText.value("scChangeShortcut", language: appModel.language)) {
                                editingKind = kind
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .frame(maxHeight: 360)

            HStack {
                Spacer()
                Button(AppText.value("scShortcutDone", language: appModel.language)) {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(width: 560)
        .sheet(item: $editingKind) { kind in
            SmartCaptureShortcutEditor(capture: capture, kind: kind)
        }
    }
}

private struct SmartCaptureShortcutEditor: View {
    @EnvironmentObject private var appModel: MacPilotModel
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var capture: ScreenCaptureModel
    let kind: ScreenCaptureShortcutKind
    @State private var recordedKeyCode: UInt16?
    @State private var recordedModifiers: InputSourceShortcutModifiers
    @State private var validationMessage: String?

    init(capture: ScreenCaptureModel, kind: ScreenCaptureShortcutKind) {
        self.capture = capture
        self.kind = kind
        let binding = capture.shortcutBinding(for: kind)
        _recordedKeyCode = State(initialValue: binding.keyCode)
        _recordedModifiers = State(initialValue: binding.modifiers)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(AppText.value(kind.titleKey, language: appModel.language))
                .font(.title2.bold())
            HStack(spacing: 8) {
                Image(systemName: "keyboard")
                    .foregroundStyle(.tint)
                Text(capture.shortcutBinding(for: kind).displayName)
                    .font(.system(.body, design: .monospaced).weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            Text(AppText.value("scShortcutHint", language: appModel.language))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if !candidateConflicts.isEmpty {
                Label(
                    AppText.value("scShortcutSystemConflict", language: appModel.language),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
            if let duplicateKind {
                Label(
                    AppText.value(
                        "scShortcutDuplicate",
                        language: appModel.language,
                        arguments: [AppText.value(duplicateKind.titleKey, language: appModel.language)]
                    ),
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.caption)
                .foregroundStyle(.orange)
            }
            SmartCaptureShortcutRecorder(
                keyCode: $recordedKeyCode,
                modifiers: $recordedModifiers,
                placeholder: AppText.value("scRecordShortcut", language: appModel.language),
                onRejected: { error in
                    validationMessage = AppText.value(error.messageKey, language: appModel.language)
                }
            )
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if reservedBySelection {
                Text(AppText.value("scSelectionShortcutReserved", language: appModel.language))
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if conflictsWithCard {
                Text(AppText.value("scQAKeyConflict", language: appModel.language))
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if let conflict = candidateConflicts.first {
                HStack(spacing: 8) {
                    Text(AppText.value(conflict.titleKey, language: appModel.language))
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Button(AppText.value("scOpenKeyboardSettings", language: appModel.language)) {
                        SmartCaptureSystemShortcutDetector.openSystemSettings()
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
            }
            HStack {
                Button(AppText.value(
                    "scResetShortcut",
                    language: appModel.language,
                    arguments: [kind.defaultBinding.displayName]
                )) {
                    let binding = kind.defaultBinding
                    recordedKeyCode = binding.keyCode
                    recordedModifiers = binding.modifiers
                }
                Spacer()
                Button(AppText.value("cancel", language: appModel.language), role: .cancel) { dismiss() }
                Button(AppText.value("scConfirm", language: appModel.language)) { save() }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(
                        recordedKeyCode == nil
                            || candidateBinding.validationError != nil
                            || reservedBySelection
                            || conflictsWithCard
                            || !candidateConflicts.isEmpty
                            || duplicateKind != nil
                    )
            }
        }
        .padding(24)
        .frame(width: 460)
        .onChange(of: recordedKeyCode) { _, _ in validationMessage = nil }
        .onChange(of: recordedModifiers) { _, _ in validationMessage = nil }
        .onAppear { capture.suspendSmartCaptureShortcut() }
        .onDisappear { capture.resumeSmartCaptureShortcut() }
    }

    private func save() {
        guard recordedKeyCode != nil else { return }
        let didSave = capture.setShortcut(kind, binding: candidateBinding)
        if didSave { dismiss() }
        else { validationMessage = capture.errorMessage }
    }

    private var candidateBinding: SmartCaptureShortcutBinding {
        SmartCaptureShortcutBinding(
            keyCode: recordedKeyCode ?? kind.defaultBinding.keyCode,
            modifiers: recordedModifiers
        )
    }

    private var candidateConflicts: [SmartCaptureSystemShortcutConflict] {
        SmartCaptureSystemShortcutDetector.conflicts(for: candidateBinding)
    }

    private var reservedBySelection: Bool {
        kind == .postSelectionPin && candidateBinding.conflictsWithSelectionAction
    }

    private var conflictsWithCard: Bool {
        guard kind != .postSelectionPin,
              let action = QuickAccessActionShortcutStore.shared.action(matching: candidateBinding.cardShortcut) else {
            return false
        }
        return QuickAccessActionConfigurationStore.shared.isEnabled(action)
    }

    private var duplicateKind: ScreenCaptureShortcutKind? {
        ScreenCaptureShortcutKind.allCases.first { otherKind in
            otherKind != kind && capture.shortcutBinding(for: otherKind) == candidateBinding
        }
    }
}

struct SmartCaptureShortcutRecorder: NSViewRepresentable {
    @Binding var keyCode: UInt16?
    @Binding var modifiers: InputSourceShortcutModifiers
    let placeholder: String
    let onRejected: (SmartCaptureShortcutError) -> Void

    func makeNSView(context: Context) -> SmartCaptureShortcutRecorderNSView {
        let view = SmartCaptureShortcutRecorderNSView()
        view.keyCode = keyCode
        view.modifiers = modifiers
        view.placeholder = placeholder
        view.onRejected = onRejected
        view.onCapture = { keyCode, modifiers in
            self.keyCode = keyCode
            self.modifiers = modifiers
        }
        return view
    }

    func updateNSView(_ nsView: SmartCaptureShortcutRecorderNSView, context: Context) {
        nsView.keyCode = keyCode
        nsView.modifiers = modifiers
        nsView.placeholder = placeholder
        nsView.onRejected = onRejected
        nsView.needsDisplay = true
    }
}

@MainActor
final class SmartCaptureShortcutRecorderNSView: NSView {
    var keyCode: UInt16?
    var modifiers: InputSourceShortcutModifiers = []
    var placeholder = ""
    var onCapture: ((UInt16, InputSourceShortcutModifiers) -> Void)?
    var onRejected: ((SmartCaptureShortcutError) -> Void)?
    private var isFocused = false {
        didSet { needsDisplay = true }
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // The sheet may not have become key at the point this view is
        // attached. Deferring one turn makes the recorder reliably focusable
        // when the editor opens, while mouseDown below still lets the user
        // explicitly re-focus it at any time.
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.makeFirstResponder(self)
        }
    }

    override func keyDown(with event: NSEvent) {
        if !record(event) {
            super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Command-modified combinations are offered to menu key equivalents
        // before keyDown. Capture them here so command-modified shortcuts can be
        // recorded instead of triggering the menu/system action.
        guard record(event) else { return super.performKeyEquivalent(with: event) }
        return true
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { isFocused = true }
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { isFocused = false }
        return result
    }

    @discardableResult
    private func record(_ event: NSEvent) -> Bool {
        let modifierKeys: Set<UInt16> = [
            UInt16(kVK_Shift), UInt16(kVK_RightShift), UInt16(kVK_Control), UInt16(kVK_RightControl),
            UInt16(kVK_Option), UInt16(kVK_RightOption), UInt16(kVK_Command), UInt16(kVK_RightCommand)
        ]
        guard !modifierKeys.contains(event.keyCode) else { return false }
        let modifiers = InputSourceShortcutModifiers(event.modifierFlags)
        let binding = SmartCaptureShortcutBinding(
            keyCode: event.keyCode,
            modifiers: modifiers
        )
        if let error = binding.validationError {
            onRejected?(error)
            needsDisplay = true
            // Escape is reserved for cancelling the editor/selection. Let it
            // continue through the responder chain after showing the inline
            // validation message instead of trapping the sheet in recording.
            return error != .reservedKey
        }
        onCapture?(event.keyCode, modifiers)
        needsDisplay = true
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
        dirtyRect.fill()
        if isFocused {
            NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
            dirtyRect.fill()
        }
        let title = keyCode.map { modifiers.symbolDescription + MacPilotKeyCode.displayName(for: $0) } ?? placeholder
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .medium),
            .foregroundColor: keyCode == nil ? NSColor.secondaryLabelColor : NSColor.labelColor
        ]
        let textSize = title.size(withAttributes: attributes)
        title.draw(
            at: NSPoint(x: bounds.midX - textSize.width / 2, y: bounds.midY - textSize.height / 2),
            withAttributes: attributes
        )
        (isFocused ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8).stroke()
    }
}
