//
//  SnapzyScreenCaptureManager.swift
//  MacPilot integration of Snapzy's capture core.
//
//  The display snapshot, ScreenCaptureKit compatibility, and crop flow below
//  are intentionally based on Snapzy's
//  Services/Capture/ScreenCaptureManager.swift.  MacPilot only needs the
//  image-producing vertical slice, so app-specific persistence, recording,
//  and output naming stay in ScreenCaptureModel.
//
//  Upstream: https://github.com/duongductrong/Snapzy
//  Copyright (c) Trong Duong Duc. BSD 3-Clause License.
//

import AppKit
import CoreGraphics
import CoreMedia
import Darwin
import Foundation
@preconcurrency import ScreenCaptureKit

/// Configuration policy for one-shot screen captures.
///
/// ScreenCaptureKit's default queue keeps several full-size surfaces alive even
/// though a screenshot needs only one frame.  Keep this policy in a small seam
/// so the memory bound is explicit and testable.
@MainActor
enum SnapzyCaptureConfiguration {
    static let singleFrameQueueDepth = 1

    static func display(
        width: Int,
        height: Int,
        showsCursor: Bool,
        colorSpaceName: CFString?
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, width)
        configuration.height = max(1, height)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.queueDepth = singleFrameQueueDepth
        configuration.showsCursor = showsCursor
        if #available(macOS 14.2, *) { configuration.captureResolution = .best }
        if let colorSpaceName {
            configuration.colorSpaceName = colorSpaceName
        }
        return configuration
    }
}

/// Snapzy's source-level capture manager reduced to the screenshot vertical
/// slice used by MacPilot.  It owns only a short-lived shareable-content cache;
/// image history and persistence remain outside the capture engine.
@MainActor
final class SnapzyScreenCaptureManager {
    static let shared = SnapzyScreenCaptureManager()

    private init() {}

    func prefetchShareableContent() -> ShareableContentPrefetchTask {
        // Keep the task owned by the selection session only.  Retaining a
        // completed SCShareableContent object in a process-wide cache keeps
        // every visible window/application alive and raises steady-state
        // memory after a capture.
        return ShareableContentPrefetchTask(Task(priority: .userInitiated) {
            ShareableContentBox(value: try await SCShareableContent.current)
        })
    }

    /// Captures frozen display snapshots using Snapzy's serialized display path.
    /// The resulting value is consumed by `FrozenAreaCaptureSession`, whose
    /// crop/composite implementation is copied from Snapzy verbatim apart from
    /// MacPilot's error/localization seam.
    func captureDisplaySnapshots(
        displayIDs: Set<CGDirectDisplayID>? = nil,
        showCursor: Bool = false,
        excludeDesktopIcons: Bool = false,
        excludeDesktopWidgets: Bool = false,
        excludeOwnApplication: Bool = false,
        prefetchedContentTask: ShareableContentPrefetchTask? = nil,
        language: AppLanguage = .system
    ) async throws -> [CGDirectDisplayID: FrozenDisplaySnapshot] {
        guard CGPreflightScreenCaptureAccess() else {
            throw ScreenCaptureError.captureFailed(
                L10n.localized(
                    "scCapturePermissionRequired",
                    language: language,
                    chinese: "需要屏幕录制权限才能截图。",
                    english: "Screen Recording permission is required to take a screenshot."
                )
            )
        }

        let content = try await loadShareableContent(
            prefetchedContentTask: prefetchedContentTask,
            language: language
        )
        let allScreens = NSScreen.screens
        let availableDisplayIDs = Set(allScreens.compactMap(\.snapzyDisplayID))
        let requestedDisplayIDs = displayIDs ?? availableDisplayIDs
        let disconnected = requestedDisplayIDs.subtracting(availableDisplayIDs)
        guard disconnected.isEmpty else {
            throw SnapzyDisplaySnapshotError.displayDisconnected(disconnected.sorted(), language: language)
        }
        let screens = allScreens.filter { screen in
            guard let displayID = screen.snapzyDisplayID else { return false }
            return requestedDisplayIDs.contains(displayID)
        }
        guard !screens.isEmpty else { throw ScreenCaptureError.noDisplayFound }

        // One-shot ScreenCaptureKit calls allocate WindowServer/XPC surfaces.
        // Capturing displays concurrently multiplies those surfaces and leaves
        // a large Mach-message footprint on macOS 26+.  Serialize the displays
        // so only one full-size capture is in flight at a time.
        var result: [CGDirectDisplayID: FrozenDisplaySnapshot] = [:]
        var temporarilyUnavailable = Set<CGDirectDisplayID>()
        for screen in screens {
            guard let displayID = screen.snapzyDisplayID else { continue }
            guard let display = content.displays.first(where: { $0.displayID == Int(displayID) }) else {
                temporarilyUnavailable.insert(displayID)
                continue
            }

            let filter = makeFilter(
                display: display,
                content: content,
                excludeOwnApplication: excludeOwnApplication
            )
            let scaleFactor = displayScaleFactor(for: screen, display: display, filter: filter)
            let configuration = makeDisplayConfiguration(
                for: screen,
                scaleFactor: scaleFactor,
                showsCursor: showCursor
            )
            let screenFrame = screen.frame
            let colorSpaceName = configuration.colorSpaceName
            let image = try await Self.captureImageCompat(
                contentFilter: filter,
                configuration: configuration
            )
            let imageScale = Self.imageScaleFactor(
                for: image,
                screenFrame: screenFrame,
                fallback: scaleFactor
            )
            result[displayID] = FrozenDisplaySnapshot(
                displayID: displayID,
                screenFrame: screenFrame,
                scaleFactor: imageScale,
                colorSpaceName: colorSpaceName,
                image: image
            )
        }
        guard temporarilyUnavailable.isEmpty else {
            throw SnapzyDisplaySnapshotError.displaysTemporarilyUnavailable(
                temporarilyUnavailable.sorted(),
                language: language
            )
        }
        try SnapzyDisplaySnapshotCoverage.validate(
            requested: requestedDisplayIDs,
            captured: Set(result.keys),
            availableDisplayIDs: availableDisplayIDs,
            language: language
        )
        guard !result.isEmpty else { throw ScreenCaptureError.noDisplayFound }
        return result
    }

    /// Captures an AppKit-space region through Snapzy's frozen snapshot and
    /// crop/composite pipeline.  This is the single entry point used by the
    /// interactive screenshot controller, replacing the former hand-written
    /// region crop path.
    func captureAreaAsImage(
        rect: CGRect,
        showCursor: Bool = false,
        excludeOwnApplication: Bool = false,
        prefetchedContentTask: ShareableContentPrefetchTask? = nil,
        language: AppLanguage = .system
    ) async throws -> CGImage? {
        let intersectingIDs = Set(
            NSScreen.screens.compactMap { screen -> CGDirectDisplayID? in
                guard let displayID = screen.snapzyDisplayID,
                      screen.frame.intersects(rect)
                else { return nil }
                return displayID
            }
        )
        guard !intersectingIDs.isEmpty else { throw ScreenCaptureError.noDisplayFound }

        let snapshots = try await captureDisplaySnapshots(
            displayIDs: intersectingIDs,
            showCursor: showCursor,
            excludeDesktopIcons: false,
            excludeDesktopWidgets: false,
            excludeOwnApplication: excludeOwnApplication,
            prefetchedContentTask: prefetchedContentTask,
            language: language
        )
        let primaryDisplayID = snapshots.keys.first {
            snapshots[$0]?.screenFrame.intersects(rect) == true
        } ?? intersectingIDs.first!
        let selection = AreaSelectionResult(
            target: .rect(rect),
            displayID: primaryDisplayID,
            mode: .screenshot,
            displayIDs: intersectingIDs
        )
        let session = FrozenAreaCaptureSession.fromSnapshots(Array(snapshots.values))
        defer { session.invalidate() }
        let crop: FrozenAreaCropResult
        if intersectingIDs.count > 1 {
            crop = try session.cropCompositeImage(for: selection, language: language)
        } else {
            crop = try session.cropImage(for: selection, language: language)
        }
        return crop.image
    }

    /// Captures one selected application window by its window number so an
    /// occluding window can never leak into the delivered pixels. If neither
    /// ScreenCaptureKit nor the window-number Core Graphics path can produce
    /// the window image, this throws instead of falling back to the frozen
    /// desktop rectangle.
    func captureWindowImage(
        for target: WindowCaptureTarget,
        retainedPopover: ImmediateMenuBarPopoverCapture? = nil,
        prefetchedContentTask: ShareableContentPrefetchTask? = nil,
        language: AppLanguage = .system
    ) async throws -> FrozenAreaCropResult {
        if let retainedPopover, retainedPopover.target.windowID == target.windowID {
            return FrozenAreaCropResult(
                image: retainedPopover.image,
                scaleFactor: retainedPopover.scaleFactor,
                screenRect: target.frame
            )
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw SnapzyWindowCaptureError.permissionRequired(language: language)
        }

        let content: SCShareableContent
        do {
            content = try await ShareableContentLoader.load(
                prefetchedContentTask: prefetchedContentTask
            ).value
        } catch let error as ShareableContentLoadError {
            switch error {
            case .permissionRequired:
                throw SnapzyWindowCaptureError.permissionRequired(language: language)
            case .unavailable:
                throw SnapzyWindowCaptureError.unavailable(language: language)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SnapzyWindowCaptureError.unavailable(language: language)
        }

        if let window = content.windows.first(where: { $0.windowID == target.windowID }),
           WindowCaptureSelectionPolicy.matchesTargetWindow(
               ownerPID: window.owningApplication?.processID,
               isOnScreen: window.isOnScreen,
               expectedOwnerPID: target.ownerPID
           ) {
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let scaleFactor = windowOutputScale(for: window, filter: filter)
            let screen = NSScreen.screens.first(where: { $0.frame.intersects(target.frame) })
                ?? NSScreen.screens.first(where: { $0.displayID == target.displayID })
            let configuration = SnapzyCaptureConfiguration.display(
                width: max(1, Int((window.frame.width * scaleFactor).rounded())),
                height: max(1, Int((window.frame.height * scaleFactor).rounded())),
                showsCursor: false,
                colorSpaceName: screen.flatMap { preferredCaptureColorSpaceName(for: $0) }
            )
            configuration.scalesToFit = true
            do {
                let image = try await Self.captureImageCompat(
                    contentFilter: filter,
                    configuration: configuration
                )
                guard image.width > 0, image.height > 0 else {
                    throw SnapzyWindowCaptureError.unavailable(language: language)
                }
                guard Self.isWindowStillPresent(
                    windowID: target.windowID,
                    expectedOwnerPID: target.ownerPID
                ) else {
                    throw SnapzyWindowCaptureError.changed(language: language)
                }
                let imageScale = Self.imageScaleFactor(
                    for: image,
                    screenFrame: target.frame,
                    fallback: scaleFactor
                )
                return FrozenAreaCropResult(
                    image: image,
                    scaleFactor: imageScale,
                    screenRect: target.frame
                )
            } catch let error as SnapzyWindowCaptureError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Try the window-number Core Graphics path below; never crop
                // the frozen desktop rectangle as a fallback.
            }
        }

        guard let image = Self.captureWindowViaCoreGraphics(windowID: target.windowID),
              Self.isWindowStillPresent(windowID: target.windowID, expectedOwnerPID: target.ownerPID)
        else {
            throw SnapzyWindowCaptureError.unavailable(language: language)
        }
        let fallbackScale = NSScreen.screens.first(where: { $0.displayID == target.displayID })?.backingScaleFactor ?? 1
        let imageScale = Self.imageScaleFactor(
            for: image,
            screenFrame: target.frame,
            fallback: fallbackScale
        )
        return FrozenAreaCropResult(
            image: image,
            scaleFactor: imageScale,
            screenRect: target.frame
        )
    }

    // MARK: - Snapzy capture-core helpers

    /// Reuse one region-scoped stream for a scrolling session. Multi-display
    /// selections retain the existing still/composite fallback.
    func prepareScrollingCapture(rect: CGRect, pixelSize: CGSize) async throws -> (SCContentFilter, SCStreamConfiguration)? {
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.permissionRequired }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(rect) }),
              let displayID = screen.snapzyDisplayID else { return nil }
        let content = try await SCShareableContent.current
        guard let display = content.displays.first(where: { $0.displayID == Int(displayID) }) else { return nil }
        let filter = makeFilter(display: display, content: content, excludeOwnApplication: true)
        let configuration = SnapzyCaptureConfiguration.display(
            width: Int(pixelSize.width), height: Int(pixelSize.height),
            showsCursor: false, colorSpaceName: preferredCaptureColorSpaceName(for: screen)
        )
        configuration.sourceRect = CGRect(
            x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY,
            width: rect.width, height: rect.height
        )
        configuration.queueDepth = 3
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        return (filter, configuration)
    }

    private func loadShareableContent(
        prefetchedContentTask: ShareableContentPrefetchTask?,
        language: AppLanguage
    ) async throws -> SCShareableContent {
        do {
            return try await ShareableContentLoader.load(prefetchedContentTask: prefetchedContentTask).value
        } catch let error as ShareableContentLoadError {
            switch error {
            case .permissionRequired:
                throw ScreenCaptureError.captureFailed(
                    L10n.localized(
                        "scCapturePermissionRequired",
                        language: language,
                        chinese: "需要屏幕录制权限才能截图。",
                        english: "Screen Recording permission is required to take a screenshot."
                    )
                )
            case .unavailable:
                throw ScreenCaptureError.captureFailed(
                    L10n.localized(
                        "scCaptureContentUnavailable",
                        language: language,
                        chinese: "无法读取屏幕内容，请重试。",
                        english: "Couldn't read the screen content. Try again."
                    )
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw error
        }
    }

    private func makeFilter(
        display: SCDisplay,
        content: SCShareableContent,
        excludeOwnApplication: Bool
    ) -> SCContentFilter {
        if excludeOwnApplication,
           let bundleIdentifier = Bundle.main.bundleIdentifier,
           let app = content.applications.first(where: { $0.bundleIdentifier == bundleIdentifier }) {
            return SCContentFilter(display: display, excludingApplications: [app], exceptingWindows: [])
        }
        // Screenshot chrome is excluded by window ID, never by process: an
        // ordinary MacPilot window must stay capturable.
        let chromeIDs = CaptureChromeWindowRegistry.shared.excludedWindowIDs()
        let chromeWindows = content.windows.filter { chromeIDs.contains($0.windowID) }
        return SCContentFilter(display: display, excludingWindows: chromeWindows)
    }

    private func displayScaleFactor(
        for screen: NSScreen,
        display: SCDisplay,
        filter: SCContentFilter
    ) -> CGFloat {
        if #available(macOS 14.0, *) {
            let pointPixelScale = CGFloat(filter.pointPixelScale)
            if pointPixelScale.isFinite, pointPixelScale > 0 { return pointPixelScale }
        }
        let widthScale = CGFloat(display.width) / max(screen.frame.width, 1)
        let heightScale = CGFloat(display.height) / max(screen.frame.height, 1)
        return max(widthScale, heightScale, screen.backingScaleFactor, 1)
    }

    private func windowOutputScale(for window: SCWindow, filter: SCContentFilter) -> CGFloat {
        let midpoint = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(midpoint) } ?? NSScreen.main
        var pointPixelScale: CGFloat?
        if #available(macOS 14.0, *) {
            pointPixelScale = CGFloat(filter.pointPixelScale)
        }
        return CaptureDisplayResolver.outputScale(
            screenBackingScale: screen?.backingScaleFactor ?? 2,
            pointPixelScale: pointPixelScale
        )
    }

    private nonisolated static func isWindowStillPresent(
        windowID: CGWindowID,
        expectedOwnerPID: Int32?
    ) -> Bool {
        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]],
        let info = infoList.first(where: { entry in
            guard let number = entry[kCGWindowNumber as String] as? NSNumber else { return false }
            return CGWindowID(number.uint32Value) == windowID
        })
        else { return false }
        let ownerPID = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
        let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
        return alpha > 0 && WindowCaptureSelectionPolicy.matchesTargetWindow(
            ownerPID: ownerPID,
            isOnScreen: true,
            expectedOwnerPID: expectedOwnerPID
        )
    }

    private nonisolated static func captureWindowViaCoreGraphics(windowID: CGWindowID) -> CGImage? {
        typealias CaptureFunction = @convention(c) (
            CGRect, UInt32, UInt32, UInt32
        ) -> CGImage?
        guard let handle = dlopen(
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics",
            RTLD_LAZY
        ), let symbol = dlsym(handle, "CGWindowListCreateImage") else { return nil }
        let capture = unsafeBitCast(symbol, to: CaptureFunction.self)
        return capture(
            .null,
            CGWindowListOption.optionIncludingWindow.rawValue,
            windowID,
            CGWindowImageOption([.bestResolution, .boundsIgnoreFraming]).rawValue
        )
    }

    private func makeDisplayConfiguration(
        for screen: NSScreen,
        scaleFactor: CGFloat,
        showsCursor: Bool
    ) -> SCStreamConfiguration {
        SnapzyCaptureConfiguration.display(
            width: Int((screen.frame.width * scaleFactor).rounded()),
            height: Int((screen.frame.height * scaleFactor).rounded()),
            showsCursor: showsCursor,
            colorSpaceName: preferredCaptureColorSpaceName(for: screen)
        )
    }

    private func preferredCaptureColorSpaceName(for screen: NSScreen) -> CFString? {
        guard let name = screen.colorSpace?.cgColorSpace?.name else { return nil }
        if CFEqual(name, CGColorSpace.displayP3) { return CGColorSpace.displayP3 }
        if CFEqual(name, CGColorSpace.sRGB) { return CGColorSpace.sRGB }
        return nil
    }

    private nonisolated static func imageScaleFactor(
        for image: CGImage,
        screenFrame: CGRect,
        fallback: CGFloat
    ) -> CGFloat {
        let widthScale = screenFrame.width > 0 ? CGFloat(image.width) / screenFrame.width : 0
        let heightScale = screenFrame.height > 0 ? CGFloat(image.height) / screenFrame.height : 0
        return max(widthScale, heightScale, fallback, 1)
    }

    /// Compatibility wrapper copied from Snapzy's ScreenCaptureManager:
    /// SCScreenshotManager on macOS 14+, SingleFrameStreamCaptureSession on
    /// older systems.
    private nonisolated static func captureImageCompat(
        contentFilter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        if #available(macOS 14.0, *) {
            return try await SCScreenshotManager.captureImage(
                contentFilter: contentFilter,
                configuration: configuration
            )
        }
        return try await SingleFrameStreamCaptureSession.capture(
            contentFilter: contentFilter,
            configuration: configuration
        )
    }
}

extension NSScreen {
    var snapzyDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) }
    }
}
