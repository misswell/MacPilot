//
//  RecordingCapturePlanning.swift
//  MacPilot
//
//  Resolves what a recording will capture: which on-screen window a
//  selection or the frontmost application points at, how the mode maps
//  onto a ScreenCaptureKit filter and output geometry, which windows and
//  applications the filter excludes, and the fill color used where the
//  captured content is transparent.
//

import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// A plain-data description of a capturable window, kept separate from
/// ScreenCaptureKit types so the selection rules can be unit-tested.
struct ScreenRecordingWindowProbe: Equatable, Sendable {
    var frame: CGRect
    var windowLayer: Int
    var isOnScreen: Bool
    var bundleID: String?
}

/// Resolves which on-screen window a recording should target.
enum ScreenRecordingWindowPicker {
    /// Picks the recorded window for application-window mode: the on-screen
    /// layer-0 window with the largest overlap on the selection. Probes come
    /// from ScreenCaptureKit, which never lists the recorder's non-shareable
    /// capture chrome, so MacPilot's own windows are recordable targets too.
    /// Windows covering less than half of the selection are ignored so a
    /// sloppy drag cannot select an unrelated window.
    static func largestOverlap(
        in probes: [ScreenRecordingWindowProbe],
        selection: CGRect
    ) -> ScreenRecordingWindowProbe? {
        guard selection.width > 0.5, selection.height > 0.5 else { return nil }
        let selectionArea = selection.width * selection.height
        var winner: ScreenRecordingWindowProbe?
        var winnerOverlap: CGFloat = 0
        for probe in probes
        where probe.windowLayer == 0 && probe.isOnScreen {
            let overlap = probe.frame.intersection(selection)
            guard !overlap.isNull else { continue }
            let overlapArea = overlap.width * overlap.height
            guard overlapArea / selectionArea >= 0.5 else { continue }
            if winner == nil || overlapArea > winnerOverlap {
                winner = probe
                winnerOverlap = overlapArea
            }
        }
        return winner
    }

}

/// Frozen before the countdown. IDs are authoritative, never a fallback
/// from a missing window to screen pixels at the same coordinates.
struct RecordingTarget: Sendable {
    let displayID: CGDirectDisplayID
    let displayBounds: CGRect
    let scale: Double
    let region: CGRect?
    let windowID: CGWindowID?
    let processID: pid_t?

    static func localCrop(_ rect: CGRect, in display: CGRect) throws -> CGRect {
        guard !rect.isNull, !rect.isInfinite, rect.width >= 2, rect.height >= 2,
              display.contains(rect) else { throw ScreenRecordingError.invalidRegion }
        return rect.offsetBy(dx: -display.minX, dy: -display.minY)
    }

    @MainActor
    static func resolve(mode: ScreenRecordingCaptureMode, rect: CGRect?, frontmost: Bool,
                        selectedWindow: WindowCaptureTarget? = nil, selectedDisplay: CGDirectDisplayID? = nil) throws -> Self {
        var windowID: CGWindowID?
        var processID: pid_t?
        var region: CGRect?
        var displayID = selectedDisplay
        if mode == .application {
            if frontmost {
                guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                      let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                        as? [[String: Any]] else { throw ScreenRecordingError.targetUnavailable }
                let candidates = entries.enumerated().compactMap { index, info -> CaptureWindowCandidate? in
                    guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                          let number = info[kCGWindowNumber as String] as? NSNumber,
                          let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                          let frame = CGRect(dictionaryRepresentation: bounds), frame.width > 1, frame.height > 1,
                          let layer = info[kCGWindowLayer as String] as? Int else { return nil }
                    return CaptureWindowCandidate(windowID: number.uint32Value, processID: pid,
                        title: info[kCGWindowName as String] as? String, frame: frame, layer: layer, isOnScreen: true, zIndex: index)
                }
                let probe = CaptureWindowFocusResolver.probe(processID: pid, mainScreenHeight: NSScreen.screens.first?.frame.height ?? 0)
                windowID = CaptureWindowFocusResolver.select(probe: probe, candidates: candidates, allowLargestFallback: false).windowID
                processID = pid
            } else {
                guard let selectedWindow, selectedWindow.kind == .normal else { throw ScreenRecordingError.targetUnavailable }
                windowID = selectedWindow.windowID
                processID = selectedWindow.ownerPID
                displayID = selectedWindow.displayID
            }
            guard let windowID, windowID != 0, processID != nil else { throw ScreenRecordingError.targetUnavailable }
        } else if mode == .area {
            guard let rect, let quartz = SmartCaptureCoordinateConversion.quartzRect(fromAppKitRect: rect) else {
                throw ScreenRecordingError.invalidRegion
            }
            region = quartz
            if displayID == nil {
                displayID = NSScreen.screens.first(where: { $0.frame.contains(rect) })?.displayID
            }
            guard displayID != nil else { throw ScreenRecordingError.invalidRegion }
        }
        if displayID == nil {
            displayID = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.displayID
        }
        guard let id = displayID, let screen = NSScreen.screens.first(where: { $0.displayID == id }) else {
            throw ScreenRecordingError.noDisplayFound
        }
        let bounds = CGDisplayBounds(id)
        if let region { _ = try localCrop(region, in: bounds) }
        return Self(displayID: id, displayBounds: bounds, scale: screen.backingScaleFactor,
                    region: region, windowID: windowID, processID: processID)
    }

    static func allowsWindow(bundle: String?, pid: pid_t, settings: ScreenRecordingSettings) -> Bool {
        if settings.excludeSelf && pid == ProcessInfo.processInfo.processIdentifier { return false }
        if settings.hideControlCenter && bundle == "com.apple.controlcenter" { return false }
        guard let bundle else { return settings.blocklist.isEmpty }
        return !settings.blocklist.contains(bundle)
    }
}

/// Turns the requested capture mode into a concrete stream filter and
/// output geometry.
enum ScreenRecordingCapturePlanner {
    /// The capture decision for one recording session.
    struct Blueprint {
        /// ScreenCaptureKit filter producing the frames.
        let filter: SCContentFilter
        /// Display-local point rectangle when the recording crops a region
        /// of the display; nil when the filter frames the content itself.
        let cropRect: CGRect?
        /// Point size that maps onto the output pixel dimensions.
        let renderSize: CGSize
    }

    static func blueprint(content: SCShareableContent, target: RecordingTarget,
                          settings: ScreenRecordingSettings) throws -> Blueprint {
        if settings.captureMode == .application {
            guard let id = target.windowID, let pid = target.processID,
                  let window = content.windows.first(where: { $0.windowID == id }),
                  let owner = window.owningApplication, owner.processID == pid,
                  window.windowLayer == 0, window.isOnScreen, !window.frame.isEmpty else {
                throw ScreenRecordingError.targetUnavailable
            }
            guard RecordingTarget.allowsWindow(bundle: owner.bundleIdentifier, pid: pid, settings: settings) else {
                throw ScreenRecordingError.targetExcluded
            }
            return Blueprint(filter: SCContentFilter(desktopIndependentWindow: window), cropRect: nil, renderSize: window.frame.size)
        }
        guard let display = content.displays.first(where: { $0.displayID == target.displayID }),
              display.frame == target.displayBounds else { throw ScreenRecordingError.noDisplayFound }
        let crop: CGRect?
        if settings.captureMode == .area {
            guard let selected = target.region else { throw ScreenRecordingError.invalidRegion }
            crop = try RecordingTarget.localCrop(selected, in: display.frame)
        } else {
            crop = nil
        }
        let hidden = content.windows.filter { window in
            guard window.owningApplication?.processID == ProcessInfo.processInfo.processIdentifier else { return false }
            if ScreenRecordingModel.capturableOverlayWindowTitles.contains(window.title ?? "") { return false }
            return settings.excludeSelf || window.windowLayer != 0
        }
        let filter = displayFilter(content: content, display: display, excludableOwnWindows: hidden, settings: settings)
        return Blueprint(filter: filter, cropRect: crop, renderSize: crop?.size ?? display.frame.size)
    }

    /// Fill color for transparent captured content. `wallpaper` returns nil
    /// so the real desktop wallpaper stays in the frame.
    static func backgroundFill(for settings: ScreenRecordingSettings) -> CGColor? {
        switch settings.background {
        case .wallpaper: return nil
        case .clear: return CGColor.clear
        case .black: return CGColor.black
        case .white: return CGColor.white
        case .gray: return NSColor.systemGray.cgColor
        case .yellow: return NSColor.systemYellow.cgColor
        case .orange: return NSColor.systemOrange.cgColor
        case .green: return NSColor.systemGreen.cgColor
        case .blue: return NSColor.systemBlue.cgColor
        case .red: return NSColor.systemRed.cgColor
        case .custom: return CGColor.parse(hexString: settings.customBackgroundHex) ?? CGColor.black
        }
    }

    /// Builds the display-wide filter: the application blocklist and
    /// Control Center are excluded at the application level; the recorder's
    /// own windows, wallpaper/desktop windows (when a fill color replaces
    /// the wallpaper), and Finder desktop-icon windows are excluded at the
    /// window level. The menu bar stays in frame when requested.
    private static func displayFilter(
        content: SCShareableContent,
        display: SCDisplay,
        excludableOwnWindows: [SCWindow],
        settings: ScreenRecordingSettings
    ) -> SCContentFilter {
        var excludedApplications = [SCRunningApplication]()
        var exceptingWindows = excludableOwnWindows

        if !settings.blocklist.isEmpty {
            excludedApplications += content.applications.filter {
                settings.blocklist.contains($0.bundleIdentifier)
            }
        }
        if settings.hideControlCenter {
            excludedApplications += content.applications.filter {
                $0.bundleIdentifier == "com.apple.controlcenter"
            }
        }
        if settings.background != .wallpaper {
            // Replacing the wallpaper with a fill color also removes the
            // Dock's wallpaper and desktop windows so no wallpaper bleeds
            // through around the fill.
            exceptingWindows += content.windows.filter { window in
                guard let title = window.title else { return false }
                return window.owningApplication?.bundleIdentifier == "com.apple.dock"
                    && title != "LPSpringboard" && title != "Dock"
            }
            exceptingWindows += content.windows.filter { window in
                guard let title = window.title else { return false }
                return (window.owningApplication?.bundleIdentifier ?? "").isEmpty && title == "Desktop"
            }
        }
        if settings.hideDesktopFiles {
            // Desktop icons are Finder windows sized to the display with no
            // title; excluding them hides the files from the recording.
            exceptingWindows += content.windows.filter { window in
                window.owningApplication?.bundleIdentifier == "com.apple.finder"
                    && (window.title ?? "").isEmpty
                    && window.frame == display.frame
            }
        }

        // "excepting" reverses the application rule. Never include a
        // desktop or recorder window from an explicitly excluded application.
        let excludedPIDs = Set(excludedApplications.map(\.processID))
        exceptingWindows.removeAll { window in
            guard let pid = window.owningApplication?.processID else { return false }
            return excludedPIDs.contains(pid)
        }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: excludedApplications,
            exceptingWindows: exceptingWindows
        )
        if #available(macOS 14.2, *) {
            filter.includeMenuBar = settings.includeMenuBar
        }
        return filter
    }
}
