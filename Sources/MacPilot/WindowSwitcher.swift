// WindowSwitcher.swift
//
// An independent window switcher for MacPilot. The interaction model is
// inspired by the user-facing behavior of alt-tab-macos, but this module does
// not copy or link GPL-3.0 source code. Window discovery uses public macOS
// Accessibility and WindowServer APIs.

import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import OSLog
@preconcurrency import ScreenCaptureKit
import SwiftUI

// MARK: - Configuration and pure selection rules

struct WindowSwitcherSettings: Codable, Equatable, Sendable {
    var isEnabled = true
    var includeMinimizedWindows = true
    var includeHiddenApplications = false
    var showThumbnails = true
    var showWindowTitles = true
    var previewSize = WindowSwitcherPreviewSize.medium
    var showIconsOnly = false
    /// Bundle identifiers of apps whose windows should appear as one switcher item.
    var mergeApplicationBundleIdentifiers: [String] = []
    /// Legacy configuration field retained so older config files decode safely.
    /// Listed apps are now always collapsed in the switcher without changing
    /// their actual windows.
    var autoMergeApplicationWindows = true

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        includeMinimizedWindows = try container.decodeIfPresent(Bool.self, forKey: .includeMinimizedWindows) ?? true
        includeHiddenApplications = try container.decodeIfPresent(Bool.self, forKey: .includeHiddenApplications) ?? false
        showThumbnails = try container.decodeIfPresent(Bool.self, forKey: .showThumbnails) ?? true
        showWindowTitles = try container.decodeIfPresent(Bool.self, forKey: .showWindowTitles) ?? true
        previewSize = try container.decodeIfPresent(WindowSwitcherPreviewSize.self, forKey: .previewSize) ?? .medium
        showIconsOnly = try container.decodeIfPresent(Bool.self, forKey: .showIconsOnly) ?? false
        mergeApplicationBundleIdentifiers = try container.decodeIfPresent([String].self, forKey: .mergeApplicationBundleIdentifiers) ?? []
        autoMergeApplicationWindows = try container.decodeIfPresent(Bool.self, forKey: .autoMergeApplicationWindows) ?? true
    }
}

/// Presentation-only grouping for configured applications. It never changes
/// the owning application's windows; it only chooses which item the switcher
/// should display.
enum WindowSwitcherApplicationGrouping {
    static func displayedIndices(
        isMinimized: [Bool],
        applicationBundleIdentifier: String?,
        settings: WindowSwitcherSettings
    ) -> [Int] {
        let allIndices = isMinimized.indices.filter {
            settings.includeMinimizedWindows || !isMinimized[$0]
        }
        guard let applicationBundleIdentifier,
              settings.mergeApplicationBundleIdentifiers.contains(applicationBundleIdentifier),
              !allIndices.isEmpty else {
            return allIndices
        }
        return [allIndices.first(where: { !isMinimized[$0] }) ?? allIndices[0]]
    }
}

enum WindowSwitcherPreviewSize: String, Codable, CaseIterable, Sendable {
    case small, medium, large
}

enum WindowSwitcherThumbnailCommitPolicy {
    static func shouldStoreThumbnail(
        taskIsCancelled: Bool,
        revisionMatches: Bool,
        showThumbnails: Bool,
        showIconsOnly: Bool = false
    ) -> Bool {
        !taskIsCancelled && revisionMatches && showThumbnails && !showIconsOnly
    }
}

enum WindowSwitcherThumbnailCachePolicy {
    static let maximumCount = 50

    static func retainedIDs(
        currentIDs: [String],
        cachedIDs: Set<String>,
        maximumCount: Int = maximumCount
    ) -> Set<String> {
        guard maximumCount > 0 else { return [] }
        return Set(currentIDs.filter(cachedIDs.contains).prefix(maximumCount))
    }
}

/// How long the overlay and its previews stay built after the switcher closes.
///
/// The shortcut is used in bursts — press, release, press again — and rebuilding
/// between two presses in a burst is a latency the user would feel. A switcher
/// nobody has pressed for a minute should not keep holding its panel and
/// thumbnails for the rest of the session, so the two go at different times:
/// previews first (the larger holding, and re-capturing one tile on the highlighted
/// item was already the normal path), the panel last.
enum WindowSwitcherPanelLifetimePolicy {
    static let thumbnailReleaseInterval: TimeInterval = 15
    static let panelReleaseInterval: TimeInterval = 60

    static func canRelease(isShowing: Bool, hasPendingSession: Bool) -> Bool {
        !isShowing && !hasPendingSession
    }
}

enum WindowSwitcherThumbnailTaskPolicy {
    static func canReuseTask(
        hasTask: Bool,
        activeWindowIDs: Set<String>,
        requestedWindowIDs: Set<String>
    ) -> Bool {
        hasTask && activeWindowIDs == requestedWindowIDs
    }

    static func shouldInvalidateTask(
        previousWindowIDs: Set<String>,
        currentWindowIDs: Set<String>
    ) -> Bool {
        previousWindowIDs != currentWindowIDs
    }
}

/// A quick Option-Tab belongs to the keyboard even if the pointer is
/// travelling across the grid when it appears. Clicks bypass this gate.
struct WindowSwitcherHoverGate {
    private static let movementThreshold: CGFloat = 24
    private let hoverStart: ContinuousClock.Instant
    private var anchor: CGPoint
    private var tracking = false

    init(at location: CGPoint, manual: Bool, now: ContinuousClock.Instant = .now) {
        anchor = location
        hoverStart = manual ? now : now + .milliseconds(250)
    }

    mutating func allowsSelection(at location: CGPoint, now: ContinuousClock.Instant = .now) -> Bool {
        guard now >= hoverStart else {
            // Movement during the shortcut must not unlock a later layout
            // callback under a stationary pointer.
            anchor = location
            return false
        }
        guard location != anchor else { return false }
        let dx = location.x - anchor.x
        let dy = location.y - anchor.y
        let threshold = Self.movementThreshold
        guard tracking || dx * dx + dy * dy >= threshold * threshold else { return false }
        tracking = true
        anchor = location
        return true
    }
}

enum WindowSwitcherSelection {
    static func initialIndex(count: Int, currentIndex: Int?, reverse: Bool) -> Int? {
        guard count > 0 else { return nil }
        guard count > 1 else { return 0 }
        guard let currentIndex else { return nil }
        let offset = reverse ? -1 : 1
        return wrappedIndex(currentIndex + offset, count: count)
    }

    static func cycledIndex(current: Int, count: Int, offset: Int) -> Int? {
        guard count > 0 else { return nil }
        return wrappedIndex(current + offset, count: count)
    }

    static func sessionIndex(
        count: Int,
        currentIndex: Int?,
        reverse: Bool,
        additionalOffset: Int,
        commitWithoutBrowsing: Bool
    ) -> Int? {
        guard count > 0 else { return nil }
        if let initialIndex = initialIndex(count: count, currentIndex: currentIndex, reverse: reverse) {
            return cycledIndex(current: initialIndex, count: count, offset: additionalOffset)
        }
        let start = reverse ? count - 1 : 0
        if additionalOffset != 0 {
            return cycledIndex(current: start, count: count, offset: max(0, additionalOffset - 1))
        }
        return commitWithoutBrowsing ? start : nil
    }

    private static func wrappedIndex(_ index: Int, count: Int) -> Int {
        let remainder = index % count
        return remainder >= 0 ? remainder : remainder + count
    }
}

enum WindowSwitcherOrdering {
    static func orderedIndices(
        ids: [String],
        recentIDs: [String]
    ) -> [Int] {
        let recentOrder = Dictionary(uniqueKeysWithValues: recentIDs.enumerated().map { ($1, $0) })
        return ids.indices.sorted { lhs, rhs in
            let lhsOrder = recentOrder[ids[lhs]] ?? Int.max
            let rhsOrder = recentOrder[ids[rhs]] ?? Int.max
            return lhsOrder == rhsOrder ? lhs < rhs : lhsOrder < rhsOrder
        }
    }
}

enum WindowSwitcherActivationRouting {
    static func promotedWindowID(
        applicationProcessID: pid_t,
        candidateWindowIDs: [String],
        focusedWindowID: String?
    ) -> String? {
        // MacPilot's own windows are part of the inventory, so the app itself
        // must follow the same activation path as every other application.
        guard applicationProcessID > 0,
              let firstCandidateID = candidateWindowIDs.first else { return nil }
        // A single window is unambiguous. For multiple windows, a transient
        // WindowServer order is not evidence that a particular window was
        // activated; only an authoritative focused-window ID may promote it.
        guard candidateWindowIDs.count > 1 else { return firstCandidateID }
        guard let focusedWindowID,
              candidateWindowIDs.contains(focusedWindowID) else { return nil }
        return focusedWindowID
    }

    static func newlyObservedWindowID(
        applicationProcessID: pid_t,
        candidateWindowIDs: [String],
        newlyObservedWindowIDs: Set<String>
    ) -> String? {
        guard applicationProcessID > 0 else { return nil }
        return candidateWindowIDs.first(where: newlyObservedWindowIDs.contains)
    }
}

enum WindowSwitcherFocusedWindowChangePolicy {
    static func requiresInventoryRefresh(cachedCandidateCount _: Int) -> Bool {
        // The AX notification may refer to a window that was created after the
        // latest inventory snapshot. Cached candidates therefore cannot prove
        // that the inventory is complete.
        true
    }
}

struct WindowSwitcherWindowIdentity: Equatable {
    let id: String
    let processID: pid_t
    let windowNumber: CGWindowID?
    let title: String
    let frame: CGRect?
}

private enum WindowSwitcherWindowIdentityMatching {
    private static let maximumFrameDistance: CGFloat = 96

    private struct Candidate {
        let previousIndex: Int
        let currentIndex: Int
        let score: Int
        let frameDistance: CGFloat
    }

    static func matches(
        previous: [WindowSwitcherWindowIdentity],
        current: [WindowSwitcherWindowIdentity]
    ) -> [(previous: Int, current: Int)] {
        var previousCountByProcess: [pid_t: Int] = [:]
        var currentCountByProcess: [pid_t: Int] = [:]
        for item in previous { previousCountByProcess[item.processID, default: 0] += 1 }
        for item in current { currentCountByProcess[item.processID, default: 0] += 1 }

        var candidates: [Candidate] = []
        for previousIndex in previous.indices {
            let previousItem = previous[previousIndex]
            for currentIndex in current.indices {
                let currentItem = current[currentIndex]
                guard previousItem.processID == currentItem.processID else { continue }
                let distance = frameDistance(previousItem.frame, currentItem.frame)
                let score: Int?
                if let previousNumber = previousItem.windowNumber,
                   let currentNumber = currentItem.windowNumber,
                   previousNumber == currentNumber {
                    score = 0
                } else if !previousItem.title.isEmpty,
                          previousItem.title == currentItem.title,
                          distance <= maximumFrameDistance {
                    score = 1
                } else if distance <= maximumFrameDistance {
                    score = 2
                } else if previousCountByProcess[previousItem.processID] == 1,
                          currentCountByProcess[currentItem.processID] == 1 {
                    score = 3
                } else {
                    score = nil
                }
                if let score {
                    candidates.append(Candidate(
                        previousIndex: previousIndex,
                        currentIndex: currentIndex,
                        score: score,
                        frameDistance: distance
                    ))
                }
            }
        }

        candidates.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            if lhs.frameDistance != rhs.frameDistance { return lhs.frameDistance < rhs.frameDistance }
            if lhs.previousIndex != rhs.previousIndex { return lhs.previousIndex < rhs.previousIndex }
            return lhs.currentIndex < rhs.currentIndex
        }

        var usedPrevious = Set<Int>()
        var usedCurrent = Set<Int>()
        var result: [(previous: Int, current: Int)] = []
        for candidate in candidates {
            guard usedPrevious.insert(candidate.previousIndex).inserted,
                  usedCurrent.insert(candidate.currentIndex).inserted else { continue }
            result.append((previous: candidate.previousIndex, current: candidate.currentIndex))
        }
        return result
    }

    static func recreatedCurrentIDs(
        previous: [WindowSwitcherWindowIdentity],
        current: [WindowSwitcherWindowIdentity]
    ) -> Set<String> {
        Set(matches(previous: previous, current: current).compactMap { match in
            let previousWindow = previous[match.previous]
            let currentWindow = current[match.current]
            return previousWindow.id == currentWindow.id ? nil : currentWindow.id
        })
    }

    private static func frameDistance(_ lhs: CGRect?, _ rhs: CGRect?) -> CGFloat {
        guard let lhs, let rhs else { return .greatestFiniteMagnitude }
        return abs(lhs.minX - rhs.minX) + abs(lhs.minY - rhs.minY)
            + abs(lhs.width - rhs.width) + abs(lhs.height - rhs.height)
    }
}

enum WindowSwitcherRecentWindowIDs {
    /// Cycling only previews a candidate; recency changes when selection commits.
    static func afterPreviewSelection(
        recentIDs: [String],
        windowID _: String
    ) -> [String] {
        recentIDs
    }

    /// A committed focus change moves exactly one window to the front.
    static func afterCommittedSelection(
        recentIDs: [String],
        windowID: String,
        limit: Int = 128
    ) -> [String] {
        moveToFront(windowID, in: recentIDs, limit: limit)
    }

    static func afterInventorySnapshot(
        recentIDs: [String],
        previousIDs: Set<String>,
        snapshotIDs: [String],
        activatedWindowID: String? = nil,
        limit: Int = 128
    ) -> [String] {
        var updated = recentIDs
        var knownIDs = Set(updated)
        for id in snapshotIDs where !previousIDs.contains(id) && knownIDs.insert(id).inserted {
            updated.append(id)
        }
        if let activatedWindowID, updated.contains(activatedWindowID) {
            updated = moveToFront(activatedWindowID, in: updated, limit: limit)
        }
        if updated.count > limit { updated.removeLast(updated.count - limit) }
        return updated
    }

    /// Rebinds a recreated WindowServer surface to the existing recency slot.
    /// DBeaver and some Java applications can replace their main window while
    /// starting, changing both the CGWindowID and title without changing the
    /// visible logical window the user is switching to.
    static func afterInventorySnapshot(
        recentIDs: [String],
        previousIDs: Set<String>,
        previousWindows: [WindowSwitcherWindowIdentity],
        snapshotWindows: [WindowSwitcherWindowIdentity],
        activatedWindowID: String? = nil,
        limit: Int = 128
    ) -> [String] {
        var updated = recentIDs
        let matches = WindowSwitcherWindowIdentityMatching.matches(
            previous: previousWindows,
            current: snapshotWindows
        )
        let previousProcessIDs = Set(previousWindows.map(\.processID))
        let canDetectNewApplications = !previousWindows.isEmpty
        var matchedCurrentIDs = Set<String>()

        for match in matches {
            let previous = previousWindows[match.previous]
            let current = snapshotWindows[match.current]
            matchedCurrentIDs.insert(current.id)
            guard previous.id != current.id else { continue }

            if let currentIndex = updated.firstIndex(of: current.id) {
                updated.remove(at: currentIndex)
            }
            if let previousIndex = updated.firstIndex(of: previous.id) {
                updated[previousIndex] = current.id
            }
        }

        var seenIDs = Set<String>()
        var newApplicationWindowIDs: [String] = []
        updated = updated.filter { seenIDs.insert($0).inserted }
        for window in snapshotWindows {
            guard !matchedCurrentIDs.contains(window.id),
                  !previousIDs.contains(window.id),
                  seenIDs.insert(window.id).inserted else { continue }
            if canDetectNewApplications,
               window.processID > 0,
               !previousProcessIDs.contains(window.processID) {
                newApplicationWindowIDs.append(window.id)
            } else {
                updated.append(window.id)
            }
        }
        if !newApplicationWindowIDs.isEmpty {
            let newApplicationWindowIDSet = Set(newApplicationWindowIDs)
            updated.removeAll(where: newApplicationWindowIDSet.contains)
            updated.insert(contentsOf: newApplicationWindowIDs, at: 0)
        }
        if let activatedWindowID, updated.contains(activatedWindowID) {
            updated = moveToFront(activatedWindowID, in: updated, limit: limit)
        }
        if updated.count > limit { updated.removeLast(updated.count - limit) }
        return updated
    }

    private static func moveToFront(_ windowID: String, in recentIDs: [String], limit: Int) -> [String] {
        var updated = recentIDs.filter { $0 != windowID }
        updated.insert(windowID, at: 0)
        if updated.count > limit { updated.removeLast(updated.count - limit) }
        return updated
    }
}

enum WindowSwitcherThumbnailPriority {
    // A preview is downscaled to at most 256x160 before it reaches NSImage.
    // Keep the capture batch bounded so switching remains responsive even
    // when the inventory contains many windows.
    static let maximumPrefetchCount = 8

    static func orderedIndices(count: Int, selectedIndex: Int) -> [Int] {
        guard count > 0 else { return [] }
        let selected = min(max(selectedIndex, 0), count - 1)
        var result = [selected]
        for distance in 1..<count {
            let forward = (selected + distance) % count
            if !result.contains(forward) { result.append(forward) }
            let backward = (selected - distance + count) % count
            if !result.contains(backward) { result.append(backward) }
        }
        return result
    }

    static func prefetchedIndices(count: Int, selectedIndex: Int) -> [Int] {
        Array(orderedIndices(count: count, selectedIndex: selectedIndex).prefix(maximumPrefetchCount))
    }
}

enum WindowSwitcherSelectedThumbnailPolicy {
    /// The highlighted tile is the one the user is about to activate, so its
    /// preview must reflect the window's current content rather than an image
    /// cached during an earlier session.
    static func shouldRefreshSelectedThumbnail(
        isShowing: Bool,
        showThumbnails: Bool,
        showIconsOnly: Bool,
        hasCapturableWindow: Bool
    ) -> Bool {
        isShowing && showThumbnails && !showIconsOnly && hasCapturableWindow
    }
}

enum WindowSwitcherThumbnailCapturePolicy {
    static func outputPixelSize(
        windowSize: CGSize,
        maximumPixelSize: CGSize
    ) -> CGSize {
        let sourceWidth = max(1, windowSize.width)
        let sourceHeight = max(1, windowSize.height)
        let maximumWidth = max(1, maximumPixelSize.width)
        let maximumHeight = max(1, maximumPixelSize.height)
        let scale = min(
            1,
            maximumWidth / sourceWidth,
            maximumHeight / sourceHeight
        )
        return CGSize(
            width: max(1, (sourceWidth * scale).rounded()),
            height: max(1, (sourceHeight * scale).rounded())
        )
    }
}

final class WindowSwitcherItem: ObservableObject, Identifiable, @unchecked Sendable {
    let id: String
    let windowID: CGWindowID?
    let processID: pid_t
    let appName: String
    let bundleIdentifier: String?
    let title: String
    let icon: NSImage
    @Published private(set) var preview: NSImage?
    let axWindow: AXUIElement?
    let windowNumber: CGWindowID?
    let frame: CGRect?
    let isMinimized: Bool
    let isHidden: Bool
    let canCapturePreview: Bool

    init(
        id: String,
        windowID: CGWindowID?,
        processID: pid_t,
        appName: String,
        bundleIdentifier: String?,
        title: String,
        icon: NSImage,
        preview: NSImage?,
        axWindow: AXUIElement?,
        windowNumber: CGWindowID?,
        frame: CGRect?,
        isMinimized: Bool,
        isHidden: Bool,
        canCapturePreview: Bool
    ) {
        self.id = id
        self.windowID = windowID
        self.processID = processID
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.title = title
        self.icon = icon
        self.preview = preview
        self.axWindow = axWindow
        self.windowNumber = windowNumber
        self.frame = frame
        self.isMinimized = isMinimized
        self.isHidden = isHidden
        self.canCapturePreview = canCapturePreview
    }

    var displayTitle: String {
        title.isEmpty ? appName : title
    }

    var windowIdentity: WindowSwitcherWindowIdentity {
        WindowSwitcherWindowIdentity(
            id: id,
            processID: processID,
            windowNumber: windowNumber,
            title: title,
            frame: frame
        )
    }

    func updatePreview(_ preview: NSImage?) {
        self.preview = preview
    }
}

enum WindowSwitcherWindowMatching {
    private static let maximumFrameDistance: CGFloat = 64

    static func shouldIncludeAXWindow(
        hasMatchingServerRecord: Bool,
        isOnScreen: Bool,
        allowsOffscreenWindow: Bool
    ) -> Bool {
        guard hasMatchingServerRecord else { return false }
        return isOnScreen || allowsOffscreenWindow
    }

    static func allowsOffscreenWindow(
        isMinimized: Bool,
        applicationIsHidden: Bool,
        settings: WindowSwitcherSettings
    ) -> Bool {
        (isMinimized && settings.includeMinimizedWindows)
            || (applicationIsHidden && settings.includeHiddenApplications)
    }

    static func matchingFrameIndex(
        windowFrame: CGRect,
        candidateFrames: [CGRect]
    ) -> Int? {
        guard !candidateFrames.isEmpty else { return nil }
        guard let index = candidateFrames.indices.min(by: { lhs, rhs in
            frameDistance(windowFrame, candidateFrames[lhs])
                < frameDistance(windowFrame, candidateFrames[rhs])
        }), frameDistance(windowFrame, candidateFrames[index]) <= maximumFrameDistance else {
            return nil
        }
        return index
    }

    private static func frameDistance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        abs(lhs.minX - rhs.minX) + abs(lhs.minY - rhs.minY)
            + abs(lhs.width - rhs.width) + abs(lhs.height - rhs.height)
    }
}

// MARK: - Cold-start fallback

/// Application facts the cold-start fallback needs. The accessibility
/// inventory derives the same data from `NSRunningApplication`; this value type
/// keeps the fallback builder free of AX and free of live windows, so it can be
/// exercised in tests without touching the user's window list.
struct WindowSwitcherFallbackApplication {
    let processID: pid_t
    let name: String
    let bundleIdentifier: String?
    let isHidden: Bool
    let icon: NSImage?
}

/// The window-server-only inventory presented on a cold start.
///
/// Building the accessibility inventory walks every running application's
/// window list and can take seconds on a busy machine. The shortcut must still
/// put something on screen on the very first press, so a cold start presents
/// this snapshot from `CGWindowListCopyWindowInfo` instead: stable
/// `window-<CGWindowID>` identities (the same identities the AX pass assigns to
/// a matched server record), real frames, and WindowServer titles. No AX call,
/// no grouping query, no preview capture happens here. The AX refresh then
/// replaces these items with AX titles, grouping and previews once it lands.
enum WindowSwitcherWindowServerInventory {
    static func snapshot(
        settings: WindowSwitcherSettings,
        serverRecords: [WindowSwitcherServerRecord],
        applications: [WindowSwitcherFallbackApplication],
        excludedWindowIDs: Set<CGWindowID> = []
    ) -> [WindowSwitcherItem] {
        let recordsByProcess = Dictionary(grouping: serverRecords, by: \.processID)
        let orderedApplications = applications.sorted { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let fallbackIcon = defaultIcon()
        var result: [WindowSwitcherItem] = []
        for application in orderedApplications {
            guard !application.isHidden || settings.includeHiddenApplications else { continue }
            // WindowServer order is the stacking order; scanWindowServer()
            // already yields it, so no per-record sort is needed here.
            var items: [WindowSwitcherItem] = []
            for record in recordsByProcess[application.processID] ?? [] {
                guard record.isOnScreen,
                      !excludedWindowIDs.contains(record.windowID),
                      record.frame.width >= 2,
                      record.frame.height >= 2 else { continue }
                items.append(WindowSwitcherItem(
                    id: "window-\(record.windowID)",
                    windowID: record.windowID,
                    processID: application.processID,
                    appName: application.name,
                    bundleIdentifier: application.bundleIdentifier,
                    title: record.title,
                    icon: application.icon ?? fallbackIcon,
                    preview: nil,
                    // No AX element: this item can be activated but not focused
                    // through AX until the accessibility refresh replaces it.
                    axWindow: nil,
                    windowNumber: record.windowID,
                    frame: record.frame,
                    isMinimized: false,
                    isHidden: application.isHidden,
                    canCapturePreview: true
                ))
            }
            guard !items.isEmpty else { continue }
            let displayedIndices = WindowSwitcherApplicationGrouping.displayedIndices(
                isMinimized: items.map(\.isMinimized),
                applicationBundleIdentifier: application.bundleIdentifier,
                settings: settings
            )
            result.append(contentsOf: displayedIndices.compactMap { items.indices.contains($0) ? items[$0] : nil })
        }
        return result
    }

    /// Reads only already-loaded application facts. `application.icon` is
    /// AppKit's cached icon reference, never a fresh icon-service request.
    static func applications(from runningApplications: [NSRunningApplication]) -> [WindowSwitcherFallbackApplication] {
        runningApplications.compactMap { application in
            guard !application.isTerminated else { return nil }
            guard application.activationPolicy == .regular || application.activationPolicy == .accessory else { return nil }
            return WindowSwitcherFallbackApplication(
                processID: application.processIdentifier,
                name: application.localizedName ?? application.bundleIdentifier ?? "Application",
                bundleIdentifier: application.bundleIdentifier,
                isHidden: application.isHidden,
                icon: application.icon
            )
        }
    }

    private static func defaultIcon() -> NSImage {
        NSImage(systemSymbolName: "app", accessibilityDescription: nil) ?? NSImage()
    }
}

/// Decides what a key press can show right now, and what a session that was
/// left waiting finally resolves to. Pure rules: the model feeds counts, tests
/// feed the boundary values, no panel and no tap is involved.
enum WindowSwitcherSessionBootstrap {
    /// `pendingSession` is a promise that a session will appear because the
    /// press has already been consumed. If the accessibility inventory has not
    /// landed by this bound, the promise is kept with the window-server
    /// snapshot instead of swallowing the shortcut.
    static let pendingSessionFallbackMilliseconds = 1_500
    static let pendingSessionFallbackInterval = Duration.milliseconds(pendingSessionFallbackMilliseconds)

    enum Decision: Equatable {
        case showCachedInventory(count: Int)
        case showWindowServerFallback(count: Int)
        case waitForInventory
    }

    static func decision(cachedCount: Int, fallbackCount: Int) -> Decision {
        if cachedCount > 0 { return .showCachedInventory(count: cachedCount) }
        if fallbackCount > 0 { return .showWindowServerFallback(count: fallbackCount) }
        return .waitForInventory
    }

    enum PendingResolution: Equatable {
        case inventoryResolved(count: Int)
        case windowServerFallback(count: Int)
        case unresolved
    }

    static func pendingResolution(inventoryCount: Int, windowServerCount: Int) -> PendingResolution {
        if inventoryCount > 0 { return .inventoryResolved(count: inventoryCount) }
        if windowServerCount > 0 { return .windowServerFallback(count: windowServerCount) }
        return .unresolved
    }

}

/// Owns the consumed first-press promise and its timeout as one lifecycle.
/// Production inventory and timeout callbacks both pass through this object,
/// so an empty AX result cannot clear the pending press while leaving no task
/// capable of presenting the WindowServer fallback.
@MainActor
final class WindowSwitcherPendingSessionLifecycle {
    struct Resolution {
        let pending: WindowSwitcherPendingSession
        let snapshot: [WindowSwitcherItem]
        let source: WindowSwitcherPendingSessionSource
    }

    enum FallbackResult {
        case resolved(Resolution)
        case dropped
    }

    private(set) var pending: WindowSwitcherPendingSession?
    private(set) var fallbackTask: Task<Void, Never>?
    private var fallbackToken: UUID?
    var isFallbackArmed: Bool { fallbackTask != nil }

    func begin(_ pending: WindowSwitcherPendingSession) {
        cancel()
        self.pending = pending
    }

    func adjustPendingSelection(reverse: Bool) {
        pending?.additionalSelectionOffset += reverse ? -1 : 1
    }

    func requestPendingCommitWhenReady() {
        guard pending?.manual == false else { return }
        pending?.commitWhenReady = true
    }

    func reserveFallbackToken() -> UUID? {
        guard pending != nil else { return nil }
        let token = UUID()
        fallbackToken = token
        return token
    }

    func armFallback(_ task: Task<Void, Never>, token: UUID) {
        guard fallbackToken == token, pending != nil else {
            task.cancel()
            return
        }
        fallbackTask?.cancel()
        fallbackTask = task
    }

    func isCurrentFallback(_ token: UUID) -> Bool {
        fallbackToken == token && pending != nil
    }

    /// Resolves from the completed result, or from cache when the refresh
    /// reports `nil` (unchanged signature). Empty results keep both the
    /// consumed press and its currently armed timeout alive.
    func completeInventory(
        snapshot: [WindowSwitcherItem]?,
        cached: [WindowSwitcherItem]
    ) -> Resolution? {
        guard let pending else { return nil }
        let candidate = snapshot ?? cached
        guard !candidate.isEmpty else { return nil }
        self.pending = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        fallbackToken = nil
        return Resolution(pending: pending, snapshot: candidate, source: .accessibilityInventory)
    }

    func completeFallback(
        token: UUID,
        cached: [WindowSwitcherItem],
        windowServer: [WindowSwitcherItem]
    ) -> FallbackResult? {
        guard fallbackToken == token, let pending else { return nil }
        fallbackTask?.cancel()
        fallbackTask = nil
        fallbackToken = nil
        switch WindowSwitcherSessionBootstrap.pendingResolution(
            inventoryCount: cached.count,
            windowServerCount: windowServer.count
        ) {
        case .inventoryResolved:
            self.pending = nil
            return .resolved(Resolution(pending: pending, snapshot: cached, source: .accessibilityInventory))
        case .windowServerFallback:
            self.pending = nil
            return .resolved(Resolution(pending: pending, snapshot: windowServer, source: .windowServerFallback))
        case .unresolved:
            self.pending = nil
            return .dropped
        }
    }

    func cancel() {
        pending = nil
        fallbackTask?.cancel()
        fallbackTask = nil
        fallbackToken = nil
    }
}

// MARK: - Global shortcut event tap

final class WindowSwitcherEventTapContext: @unchecked Sendable {
    let owner: UnsafeMutableRawPointer
    private let lock = NSLock()
    private var eventTap: CFMachPort?

    init(owner: UnsafeMutableRawPointer) {
        self.owner = owner
    }

    func setEventTap(_ eventTap: CFMachPort?) {
        lock.lock()
        self.eventTap = eventTap
        lock.unlock()
    }

    /// One CGEvent.tapEnable call and one health read. Bounded on purpose: it
    /// runs inside the event-tap callback.
    @discardableResult
    func reenableEventTap() -> Bool {
        lock.lock()
        let eventTap = self.eventTap
        lock.unlock()
        guard let eventTap else { return false }
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return CGEvent.tapIsEnabled(tap: eventTap)
    }
}

private func windowSwitcherEventTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent?,
    _ refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let refcon else { return event.map(Unmanaged.passUnretained) }
    let context = Unmanaged<WindowSwitcherEventTapContext>.fromOpaque(refcon).takeUnretainedValue()

    // Bounded by construction: a disabled tap costs one tapEnable call, and
    // every other event is filtered by type and key code before any model work
    // (AX enumeration, thumbnails, panel construction) is reached.
    let keyCode = event?.getIntegerValueField(.keyboardEventKeycode) ?? 0
    switch WindowSwitcherEventTapRouting.route(type: type, keyCode: keyCode) {
    case .tapDisabled:
        let reason = type == .tapDisabledByTimeout ? "timeout" : "user input"
        let reenabled = context.reenableEventTap()
        DiagnosticLog.write(
            "WindowSwitcher",
            "Tap disabled by system (\(reason)); re-enable \(reenabled ? "ok" : "failed")"
        )
        return event.map(Unmanaged.passUnretained)
    case .ignore:
        return event.map(Unmanaged.passUnretained)
    case .inspect:
        break
    }
    guard let event else { return nil }

    let typeRawValue = type.rawValue
    let flagsRawValue = event.flags.rawValue
    let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
    let owner = Unmanaged<WindowSwitcherModel>.fromOpaque(context.owner).takeUnretainedValue()
    guard Thread.isMainThread else {
        Task { @MainActor in
            _ = owner.handleEventTapEvent(
                typeRawValue: typeRawValue,
                keyCode: keyCode,
                flagsRawValue: flagsRawValue,
                isAutorepeat: isAutorepeat
            )
        }
        return Unmanaged.passUnretained(event)
    }
    let handled = MainActor.assumeIsolated {
        owner.handleEventTapEvent(
            typeRawValue: typeRawValue,
            keyCode: keyCode,
            flagsRawValue: flagsRawValue,
            isAutorepeat: isAutorepeat
        )
    }
    return handled ? nil : Unmanaged.passUnretained(event)
}

private func windowSwitcherFocusedWindowCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    var processID: pid_t = 0
    AXUIElementGetPid(element, &processID)
    let owner = Unmanaged<WindowSwitcherModel>.fromOpaque(refcon).takeUnretainedValue()
    Task { @MainActor in
        owner.handleFocusedWindowChanged(processID)
    }
}

// MARK: - Runtime model

struct WindowSwitcherPendingSession {
    var reverse: Bool
    var manual: Bool
    var additionalSelectionOffset = 0
    var commitWhenReady = false
    var startedAt = CFAbsoluteTimeGetCurrent()
}

/// Where the snapshot that finally resolved a pending session came from. It is
/// written to the diagnostic log so a swallowed press is attributable.
enum WindowSwitcherPendingSessionSource: String, Equatable {
    case accessibilityInventory = "AX inventory"
    case windowServerFallback = "window-server fallback"
}

enum WindowSwitcherEventTapRouting {
    static func shortcutDirection(flags: CGEventFlags) -> WindowSwitcherShortcutDirection? {
        guard flags.contains(.maskAlternate),
              flags.intersection([.maskCommand, .maskControl]).isEmpty else { return nil }
        return flags.contains(.maskShift) ? .reverse : .forward
    }

    /// What the callback should do with one event. `.tapDisabled` is decided
    /// before any key code is looked at: the system's disable event arrives as
    /// an event-tap type, not as a keystroke, and it must be repaired even when
    /// the payload is empty.
    enum Route: Equatable {
        case tapDisabled
        case inspect
        case ignore
    }

    static func route(type: CGEventType, keyCode: Int64) -> Route {
        if isTapDisabled(type: type) { return .tapDisabled }
        return shouldInspect(type: type, keyCode: keyCode) ? .inspect : .ignore
    }

    static func isTapDisabled(type: CGEventType) -> Bool {
        type == .tapDisabledByTimeout || type == .tapDisabledByUserInput
    }

    static func shouldInspect(type: CGEventType, keyCode: Int64) -> Bool {
        switch type {
        case .keyDown, .keyUp:
            return keyCode == 48 || keyCode == 53 // Tab or Escape
        case .flagsChanged:
            return true
        default:
            return false
        }
    }
}

enum WindowSwitcherRegisteredShortcut {
    static func canBrowse(
        secureInputActive: Bool,
        tapEnabled: Bool,
        optionHeld: @autoclosure () -> Bool
    ) -> Bool {
        !secureInputActive && tapEnabled && optionHeld()
    }
}

enum WindowSwitcherShortcutReclaimStatus: String {
    case registered = "windowSwitcherReclaimRegistered"
    case awaitingPress = "windowSwitcherReclaimAwaitingPress"
    case verified = "windowSwitcherReclaimVerified"
    case occupied = "windowSwitcherReclaimOccupied"
    case unavailable = "windowSwitcherReclaimUnavailable"
}

// MARK: - Event tap health watchdog

/// A session event tap can be disabled by the system without any visible
/// error: `tapDisabledByTimeout` after a slow callback, `tapDisabledByUserInput`
/// after secure input (a password field, a login window). Re-enabling only from
/// inside the callback leaves a tap whose callback never runs again dead for the
/// rest of the session — the shortcut then silently does nothing, and no log
/// line explains it.
///
/// The watchdog owns that health check: an explicit pass on application
/// activation and on wake, plus one low-frequency periodic pass while the
/// feature is armed. It never touches AX, never polls faster than `interval`,
/// and its periodic task is cancelled as soon as the feature stops, so a
/// switched-off feature keeps no timer alive.
@MainActor
protocol WindowSwitcherTapHealthHost: AnyObject {
    /// The feature wants a tap (runtime active and enabled).
    var tapHealthIsArmed: Bool { get }
    var tapHealthHasEventTap: Bool { get }
    /// Monotonic count of installed taps; proves a repair never duplicates one.
    var tapHealthInstallCount: Int { get }
    func refreshSecureInputState()
    func tapHealthIsTapEnabled() -> Bool
    /// Returns whether the tap reports enabled after the in-place re-enable.
    func tapHealthReenableTap() -> Bool
    /// Reinstalls the tap and returns whether an enabled tap exists afterwards.
    func tapHealthRebuildTap() -> Bool
}

enum WindowSwitcherTapHealthOutcome: Equatable {
    /// The feature is not armed; nothing was checked or repaired.
    case notArmed
    case healthy
    case reenabled
    case rebuilt
    case repairFailed
}

@MainActor
final class WindowSwitcherTapHealthWatchdog {
    /// Low frequency on purpose: a dead tap is repaired by the activation and
    /// wake passes, the periodic pass only catches a tap that died while the
    /// user stayed in one app.
    static let defaultInterval = Duration.seconds(30)

    private weak var host: (any WindowSwitcherTapHealthHost)?
    private let interval: Duration
    private let log: @MainActor (String) -> Void
    private var periodicTask: Task<Void, Never>?
    private(set) var checkCount = 0
    private var reportedMissingTapFailure = false

    init(
        host: any WindowSwitcherTapHealthHost,
        interval: Duration = defaultInterval,
        log: @escaping @MainActor (String) -> Void = { DiagnosticLog.write("WindowSwitcher", $0) }
    ) {
        self.host = host
        self.interval = interval
        self.log = log
    }

    var isArmed: Bool { periodicTask != nil }

    /// Idempotent: arming twice keeps exactly one periodic pass.
    func arm() {
        guard periodicTask == nil else { return }
        periodicTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    try await Task.sleep(for: self.interval)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                _ = self.check(reason: "periodic")
            }
        }
    }

    func stop() {
        periodicTask?.cancel()
        periodicTask = nil
    }

    @discardableResult
    func check(reason: String) -> WindowSwitcherTapHealthOutcome {
        checkCount += 1
        guard let host, host.tapHealthIsArmed else {
            reportedMissingTapFailure = false
            return .notArmed
        }
        // WindowServer can stop delivering keys while the tap stays enabled.
        host.refreshSecureInputState()
        guard host.tapHealthHasEventTap else {
            let rebuilt = host.tapHealthRebuildTap()
            if rebuilt || !reportedMissingTapFailure {
                log("Tap health (\(reason)): no tap installed; rebuild \(rebuilt ? "ok" : "failed") (installs=\(host.tapHealthInstallCount))")
            }
            reportedMissingTapFailure = !rebuilt
            return rebuilt ? .rebuilt : .repairFailed
        }
        reportedMissingTapFailure = false
        if host.tapHealthIsTapEnabled() { return .healthy }
        if host.tapHealthReenableTap() && host.tapHealthIsTapEnabled() {
            log("Tap health (\(reason)): tap was disabled; re-enabled in place (installs=\(host.tapHealthInstallCount))")
            return .reenabled
        }
        let rebuilt = host.tapHealthRebuildTap()
        log("Tap health (\(reason)): re-enable failed; rebuilt tap (installs=\(host.tapHealthInstallCount))")
        return rebuilt ? .rebuilt : .repairFailed
    }
}

private struct WindowSwitcherInventoryRefresh: Sendable {
    let snapshot: [WindowSwitcherItem]?
    let signature: Int
}

private enum WindowSwitcherFocusedWindowResolver {
    static func resolve(
        processID: pid_t,
        candidates: [WindowSwitcherItem],
        fallbackWindowID: String?
    ) -> String? {
        let appElement = AXUIElementCreateApplication(processID)
        AXUIElementSetMessagingTimeout(appElement, 0.1)
        var focusedWindowValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindowValue
        ) == .success else { return fallbackWindowID }
        guard let focusedWindowValue,
              CFGetTypeID(focusedWindowValue) == AXUIElementGetTypeID() else {
            return fallbackWindowID
        }
        let focusedWindow = focusedWindowValue as! AXUIElement
        AXUIElementSetMessagingTimeout(focusedWindow, 0.1)

        if let identityMatch = candidates.first(where: { item in
            guard let itemWindow = item.axWindow else { return false }
            return CFEqual(focusedWindow, itemWindow)
        }) {
            return identityMatch.id
        }

        var titleValue: CFTypeRef?
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        AXUIElementCopyAttributeValue(focusedWindow, kAXTitleAttribute as CFString, &titleValue)
        AXUIElementCopyAttributeValue(focusedWindow, kAXPositionAttribute as CFString, &positionValue)
        AXUIElementCopyAttributeValue(focusedWindow, kAXSizeAttribute as CFString, &sizeValue)
        let title = titleValue as? String ?? ""
        if !title.isEmpty, let exact = candidates.first(where: { $0.title == title }) {
            return exact.id
        }

        var position = CGPoint.zero
        var size = CGSize.zero
        let hasPosition = positionValue.map {
            CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetValue($0 as! AXValue, .cgPoint, &position)
        } ?? false
        let hasSize = sizeValue.map {
            CFGetTypeID($0) == AXValueGetTypeID() && AXValueGetValue($0 as! AXValue, .cgSize, &size)
        } ?? false
        guard hasPosition, hasSize else { return fallbackWindowID }
        let frame = CGRect(origin: position, size: size)
        return candidates
            .compactMap { item -> (WindowSwitcherItem, CGFloat)? in
                guard let itemFrame = item.frame, !itemFrame.isNull else { return nil }
                return (item, frameDistance(frame, itemFrame))
            }
            .min { $0.1 < $1.1 }?
            .0.id ?? fallbackWindowID
    }

    private static func frameDistance(_ lhs: CGRect, _ rhs: CGRect) -> CGFloat {
        abs(lhs.midX - rhs.midX) + abs(lhs.midY - rhs.midY)
            + abs(lhs.width - rhs.width) + abs(lhs.height - rhs.height)
    }
}

@MainActor
final class WindowSwitcherModel: ObservableObject, ManagedFeature, FeatureResourceReporting {
    let identifier = "windowSwitcher"
    var activeEventTapCount: Int { eventTap == nil ? 0 : 1 }
    var cachedThumbnailCount: Int { thumbnailCache.count }
    var cachedThumbnailBytes: Int { thumbnailCache.totalCost }
    var isRunning: Bool { isRuntimeActive }
    var diagnosticTaskCount: Int {
        [inventoryTask != nil, inventoryRefreshDebounceTask != nil, thumbnailTask != nil,
         selectedThumbnailTask != nil, manualDismissTask != nil, panelIdleTask != nil,
         activationConfirmTask != nil, focusTask != nil,
         focusedWindowResolutionTask != nil, pendingSessionLifecycle.fallbackTask != nil].filter { $0 }.count
    }
    var diagnosticObserverCount: Int { workspaceObservers.count + focusObservers.count }
    func start() { activateFromConfiguration() }
    func stop() { shutdown() }
    private static let inventoryRefreshDebounce = Duration.milliseconds(200)
    // Previews are session-scoped. Capture at most thirty items in the visible
    // snapshot; never prewarm a hidden process-wide image cache.
    private static let thumbnailMaximumPixelSize = CGSize(width: 256, height: 160)
    // Rapid Tab cycling re-enters this path on every key repeat; the debounce
    // collapses the burst into one capture once the selection stops moving.
    private static let selectedThumbnailRefreshDebounce = Duration.milliseconds(100)
    private static let thumbnailCaptureQueue = WindowSwitcherPreviewCaptureQueue()
    private static let selectedThumbnailCaptureQueue = WindowSwitcherPreviewCaptureQueue()
    private static let performanceLogger = Logger(
        subsystem: "com.misswell.macpilot",
        category: "WindowSwitcherPerformance"
    )
    private static let windowSwitcherLogger = Logger(
        subsystem: "com.misswell.macpilot",
        category: "WindowSwitcher"
    )
    private static let activationLogger = Logger(
        subsystem: "com.misswell.macpilot",
        category: "WindowSwitcherActivation"
    )

    @Published private(set) var settings = WindowSwitcherSettings()
    private(set) var windows: [WindowSwitcherItem] = []
    private(set) var selectedIndex: Int?
    private(set) var selectedItemID: String?
    private(set) var isShowing = false
    @Published private(set) var hasAccessibilityPermission = false
    /// Why the raw keyboard path cannot track the hold-to-browse gesture.
    @Published private(set) var eventTapDenial: EventTapDenial?
    @Published private(set) var isSecureInputActive = false
    @Published private(set) var shortcutRegistration = WindowSwitcherShortcutRegistration()
    // Nil until the user asks to reclaim the shortcut.
    @Published private var didVerifyReclaim: Bool?

    var hasRegisteredShortcut: Bool { shortcutRegistration.registered.contains(.forward) }
    var isShortcutBlockedBySecureInput: Bool { isSecureInputActive && !hasRegisteredShortcut }

    var shortcutReclaimStatus: WindowSwitcherShortcutReclaimStatus? {
        guard let didVerifyReclaim else { return nil }
        if hasRegisteredShortcut { return .registered }
        if !isSecureInputActive, tapHealthIsTapEnabled() { return didVerifyReclaim ? .verified : .awaitingPress }
        return shortcutRegistration.conflicts.contains(.forward) ? .occupied : .unavailable
    }

    var language: AppLanguage = .system
    var persist: (() -> Void)?

    private var isActive = false
    private var isRuntimeActive = false
    private var isManualSession = false
    private var tabIsDown = false
    private var consumeTabKeyUp = false
    private var consumeEscapeKeyUp = false
    private var recentWindowIDs: [String] = []
    private var cachedWindows: [WindowSwitcherItem] = []
    private var inventoryTask: Task<Void, Never>?
    private var inventoryRefreshDebounceTask: Task<Void, Never>?
    private(set) var inventoryRevision = 0
    private var inventorySignature: Int?
    private let pendingSessionLifecycle: WindowSwitcherPendingSessionLifecycle
    private var thumbnailTask: Task<Void, Never>?
    private var thumbnailRevision = 0
    private var thumbnailTaskWindowIDs: Set<String> = []
    private var selectedThumbnailTask: Task<Void, Never>?
    private var selectedThumbnailRevision = 0
    /// Reuse previews for the current window inventory across repeated
    /// switcher sessions. Re-capturing every tile on every shortcut creates a
    /// new WindowServer/Mach image transfer even when the window set has not
    /// changed; this cache is pruned whenever the inventory changes. The
    /// highlighted tile is the exception: selection changes always re-capture
    /// it so the tile the user is about to activate shows current content.
    private let thumbnailCache = ThumbnailCache()
    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var eventTapContext: WindowSwitcherEventTapContext?
    private let hotKeys: (any WindowSwitcherHotKeyRegistering)?
    /// Monotonic install count. The watchdog logs it so a repair can be told
    /// apart from a duplicate tap.
    private var eventTapInstallCount = 0
    private var tapHealthWatchdog: WindowSwitcherTapHealthWatchdog?
    /// The current session was presented from the window-server fallback while
    /// the accessibility inventory was still running.
    private var isShowingWindowServerFallback = false
    private let workspaceObservers = ObserverBag()
    private var focusObservers: [pid_t: AXObserver] = [:]
    private var manualDismissTask: Task<Void, Never>?
    private var shortcutCommitTask: Task<Void, Never>?
    private var panelIdleTask: Task<Void, Never>?
    private var memoryPressureToken: UUID?
    private var panelController: WindowSwitcherPanelController?
    private var hoverGate: WindowSwitcherHoverGate?
    private var previousSnapshotWindowIDs: Set<String> = []
    private var activationCandidate: NSRunningApplication?
    private var activationConfirmTask: Task<Void, Never>?
    private var focusTask: Task<Void, Never>?
    private var focusedWindowResolutionTask: Task<Void, Never>?

    var gridColumnCount: Int {
        let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let preferredWidth = min(1080, max(680, visibleFrame.width - 80))
        let tileWidth = settings.showIconsOnly ? 180 : settings.previewSize.tileWidth
        let usableWidth = preferredWidth - 32 - 4
        return max(1, Int((usableWidth + 10) / (tileWidth + 10)))
    }

    /// Whether the overlay currently holds a built panel. Activation must leave
    /// this false; only showing the switcher builds one.
    var panelIsBuilt: Bool { panelController?.panelIsBuilt ?? false }

    private let isTrusted: () -> Bool
    private let isSecureInputEnabled: () -> Bool
    private let makeEventTap: (CGEventMask, UnsafeMutableRawPointer) -> CFMachPort?
    private let fallbackInventory: (() -> [WindowSwitcherItem])?

    init(
        isTrusted: @escaping () -> Bool = { AXIsProcessTrusted() },
        isSecureInputEnabled: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        pendingSessionLifecycle: WindowSwitcherPendingSessionLifecycle = WindowSwitcherPendingSessionLifecycle(),
        hotKeys: (any WindowSwitcherHotKeyRegistering)? = nil,
        makeEventTap: @escaping (CGEventMask, UnsafeMutableRawPointer) -> CFMachPort? = { mask, context in
            CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: windowSwitcherEventTapCallback,
                userInfo: context
            )
        },
        fallbackInventory: (() -> [WindowSwitcherItem])? = nil
    ) {
        self.isTrusted = isTrusted
        self.isSecureInputEnabled = isSecureInputEnabled
        self.pendingSessionLifecycle = pendingSessionLifecycle
        self.hotKeys = hotKeys
        self.makeEventTap = makeEventTap
        self.fallbackInventory = fallbackInventory
        hasAccessibilityPermission = isTrusted()
        noteApplicationActivation(NSWorkspace.shared.frontmostApplication)
    }

    func applyLoadedSettings(_ settings: WindowSwitcherSettings) {
        self.settings = settings
        cachedWindows = []
        previousSnapshotWindowIDs.removeAll(keepingCapacity: false)
        removeFocusObservers()
        if !settings.showThumbnails || settings.showIconsOnly {
            cancelThumbnailRefresh()
            clearThumbnailCache()
        }
        if isActive {
            if settings.isEnabled {
                if isRuntimeActive {
                    refreshEventTap()
                    requestInventoryRefresh(priority: .utility)
                } else {
                    startRuntime(inventoryPriority: .utility)
                }
            } else {
                stopRuntime()
            }
        }
    }

    func activateFromConfiguration() {
        guard !isActive else { return }
        isActive = true
        guard settings.isEnabled else { return }
        startRuntime(inventoryPriority: .utility)
    }

    func setEnabled(_ enabled: Bool) {
        guard settings.isEnabled != enabled else { return }
        settings.isEnabled = enabled
        if enabled {
            startRuntime(inventoryPriority: .userInitiated)
        } else {
            stopRuntime()
        }
        persist?()
    }

    /// Synchronous teardown for app termination. `stopRuntime()` already
    /// cancels tasks and removes the event tap, AX observers and panel.
    func shutdown() {
        stopRuntime()
        isActive = false
    }

    /// Adds or removes an app from the merge-windows list.
    func setMergeApplication(_ bundleIdentifier: String, enabled: Bool) {
        var identifiers = settings.mergeApplicationBundleIdentifiers
        if enabled {
            guard !identifiers.contains(bundleIdentifier) else { return }
            identifiers.append(bundleIdentifier)
        } else {
            identifiers.removeAll { $0 == bundleIdentifier }
        }
        guard identifiers != settings.mergeApplicationBundleIdentifiers else { return }
        settings.mergeApplicationBundleIdentifiers = identifiers
        inventorySettingsChanged()
    }

    private func startRuntime(inventoryPriority: TaskPriority) {
        guard isActive, settings.isEnabled, !isRuntimeActive else { return }
        isRuntimeActive = true
        // No panel here: the switcher is a hotkey surface, and an overlay that
        // is built while the feature loads keeps its view graph alive for the
        // rest of the session whether or not the shortcut is ever pressed.
        panelController = WindowSwitcherPanelController(model: self)
        memoryPressureToken = MemoryPressure.shared.observe { [weak self] in
            self?.releaseUnderMemoryPressure()
        }
        installWorkspaceObserver()
        refreshEventTap()
        let watchdog = WindowSwitcherTapHealthWatchdog(host: self)
        tapHealthWatchdog = watchdog
        watchdog.arm()
        requestInventoryRefresh(priority: inventoryPriority)
    }

    /// The system is short on memory: give back everything the next press can
    /// rebuild, and keep only what the running feature needs (tap, observers,
    /// inventory), because losing those would break the hotkey itself.
    private func releaseUnderMemoryPressure() {
        guard !isShowing else { return }
        cancelThumbnailRefresh()
        clearThumbnailCache()
        panelIdleTask?.cancel()
        panelIdleTask = nil
        panelController?.releasePanel()
    }

    /// Two-stage reclamation after the switcher closes. The handle stays in
    /// `panelIdleTask` for the whole sequence: a press must be able to cancel
    /// the second stage too, and the property is only ever cleared by
    /// rescheduling or by `stopRuntime()`.
    private func schedulePanelIdleRelease() {
        panelIdleTask?.cancel()
        panelIdleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(WindowSwitcherPanelLifetimePolicy.thumbnailReleaseInterval))
            guard let self, !Task.isCancelled else { return }
            guard WindowSwitcherPanelLifetimePolicy.canRelease(
                isShowing: self.isShowing,
                hasPendingSession: self.pendingSessionLifecycle.pending != nil
            ) else { return }
            self.cancelThumbnailRefresh()
            self.clearThumbnailCache()

            try? await Task.sleep(for: .seconds(
                WindowSwitcherPanelLifetimePolicy.panelReleaseInterval
                    - WindowSwitcherPanelLifetimePolicy.thumbnailReleaseInterval
            ))
            guard !Task.isCancelled else { return }
            guard WindowSwitcherPanelLifetimePolicy.canRelease(
                isShowing: self.isShowing,
                hasPendingSession: self.pendingSessionLifecycle.pending != nil
            ) else { return }
            self.panelController?.releasePanel()
        }
    }

    private func stopRuntime() {
        guard isRuntimeActive else { return }
        isRuntimeActive = false
        // The watchdog's periodic pass is the only timer this feature owns;
        // stopping the feature cancels it here so nothing stays resident.
        tapHealthWatchdog?.stop()
        tapHealthWatchdog = nil
        cancelSession()
        cancelPendingSession()
        manualDismissTask?.cancel()
        manualDismissTask = nil
        focusTask?.cancel()
        focusTask = nil
        focusedWindowResolutionTask?.cancel()
        focusedWindowResolutionTask = nil
        inventoryRevision += 1
        inventoryTask?.cancel()
        inventoryTask = nil
        inventoryRefreshDebounceTask?.cancel()
        inventoryRefreshDebounceTask = nil
        cancelThumbnailRefresh()
        removeEventTap()
        // The feature is off, so a leftover denial must not outlive it and
        // greet the next enable with a stale banner.
        recordDenial(nil, logInstall: false)
        if isSecureInputActive { isSecureInputActive = false }
        didVerifyReclaim = nil
        refreshRegisteredShortcuts()
        removeWorkspaceObservers()
        removeFocusObservers()
        clearThumbnailCache()
        cachedWindows.removeAll(keepingCapacity: false)
        previousSnapshotWindowIDs.removeAll(keepingCapacity: false)
        recentWindowIDs.removeAll(keepingCapacity: false)
        inventorySignature = nil
        _ = updatePanelContents([], selectedIndex: nil)
        panelIdleTask?.cancel()
        panelIdleTask = nil
        MemoryPressure.shared.cancel(memoryPressureToken)
        memoryPressureToken = nil
        panelController?.releasePanel()
        panelController = nil
    }

    func setIncludeMinimizedWindows(_ enabled: Bool) {
        settings.includeMinimizedWindows = enabled
        inventorySettingsChanged()
    }

    func setIncludeHiddenApplications(_ enabled: Bool) {
        settings.includeHiddenApplications = enabled
        inventorySettingsChanged()
    }

    private func inventorySettingsChanged() {
        // WindowServer cannot observe a change to our own grouping or filters.
        cachedWindows = []
        inventorySignature = nil
        requestInventoryRefresh(priority: .utility)
        persist?()
    }

    func setShowThumbnails(_ enabled: Bool) {
        settings.showThumbnails = enabled
        if enabled {
            restoreCachedPreviews(to: cachedWindows)
        } else {
            cancelThumbnailRefresh()
            clearThumbnailCache()
        }
        persist?()
    }

    func setShowWindowTitles(_ enabled: Bool) {
        settings.showWindowTitles = enabled
        persist?()
    }

    func setPreviewSize(_ size: WindowSwitcherPreviewSize) {
        settings.previewSize = size
        persist?()
    }

    func setShowIconsOnly(_ enabled: Bool) {
        settings.showIconsOnly = enabled
        if enabled {
            cancelThumbnailRefresh()
            clearThumbnailCache()
        } else {
            restoreCachedPreviews(to: cachedWindows)
        }
        persist?()
    }

    /// Re-evaluates the grant and rebuilds the tap so a re-grant or a system
    /// change is picked up without relaunching MacPilot. The prompt variant
    /// re-registers the app with tccd, which is the only programmatic nudge
    /// available when the entry is listed but the tap is still refused.
    func retryEventTap() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        refreshPermissionStatus()
    }

    /// Reapply this app's shortcut and put its session tap at the head again.
    /// The system decides whether a chord registered by another process is free.
    func reclaimShortcut() {
        guard tapHealthIsArmed else { return }
        cancelShortcutSession()
        didVerifyReclaim = false
        refreshEventTap()
    }

    func requestAccessibility() {
        hasAccessibilityPermission = AXIsProcessTrustedWithOptions(
            ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        )
        refreshEventTap()
        if hasAccessibilityPermission {
            requestInventoryRefresh(priority: .userInitiated)
        } else {
            removeFocusObservers()
        }
    }

    func refreshPermissionStatus() {
        hasAccessibilityPermission = isTrusted()
        refreshEventTap()
        if hasAccessibilityPermission {
            requestInventoryRefresh(priority: .utility)
        } else {
            removeFocusObservers()
        }
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    func showSwitcherNow() {
        guard tapHealthIsArmed else { return }
        refreshSecureInputState()
        cancelShortcutSession()
        _ = beginSession(reverse: false, manual: true)
    }

    func select(index: Int) {
        guard windows.indices.contains(index) else { return }
        select(itemID: windows[index].id)
    }

    func select(itemID: String) {
        guard let index = windows.firstIndex(where: { $0.id == itemID }) else { return }
        guard selectedItemID != itemID else { return }
        objectWillChange.send()
        selectedIndex = index
        selectedItemID = itemID
        scheduleSelectedThumbnailRefresh()
    }

    func handleHover(itemID: String) {
        guard hoverGate?.allowsSelection(at: NSEvent.mouseLocation) == true else { return }
        select(itemID: itemID)
    }

    func commitSelection(at index: Int? = nil) {
        guard isShowing else { return }
        if let index, windows.indices.contains(index) {
            select(itemID: windows[index].id)
        }
        finishSession(commit: true)
    }

    func commitSelection(itemID: String) {
        guard isShowing else { return }
        select(itemID: itemID)
        finishSession(commit: true)
    }

    func cancelSelection() {
        guard isShowing else { return }
        finishSession(commit: false)
    }

    func t(_ key: String, _ arguments: CVarArg...) -> String {
        AppText.value(key, language: language, arguments: arguments)
    }

    func handleEventTapEvent(
        typeRawValue: CGEventType.RawValue,
        keyCode: Int64,
        flagsRawValue: CGEventFlags.RawValue,
        isAutorepeat: Bool
    ) -> Bool {
        guard let type = CGEventType(rawValue: typeRawValue) else { return false }
        let flags = CGEventFlags(rawValue: flagsRawValue)
        switch type {
        case .keyDown:
            if keyCode == 53 { // Escape
                guard isShowing || pendingSessionLifecycle.pending != nil else { return false }
                consumeEscapeKeyUp = true
                if isShowing { cancelSelection() } else { cancelPendingSession() }
                return true
            }
            guard keyCode == 48 else { return false } // Tab
            let direction = WindowSwitcherEventTapRouting.shortcutDirection(flags: flags)
            // A registered chord belongs to the system shortcut handler. It
            // can arrive before or after translation to a Carbon event.
            if let direction, shortcutRegistration.registered.contains(direction) { return false }
            if isSecureInputActive, direction != nil, !isAutorepeat {
                // Recheck after the tap returns when the first shortcut arrives
                // between health passes.
                DispatchQueue.main.async { [weak self] in self?.refreshSecureInputState() }
            }
            guard isShowing || pendingSessionLifecycle.pending != nil || direction != nil else { return false }
            guard browseOnShortcutPress(reverse: flags.contains(.maskShift)) else { return false }
            tabIsDown = true
            if direction == .forward, didVerifyReclaim == false { didVerifyReclaim = true }
            return true

        case .keyUp:
            if keyCode == 48, tabIsDown || consumeTabKeyUp {
                tabIsDown = false
                consumeTabKeyUp = false
                return true
            }
            if keyCode == 53, consumeEscapeKeyUp {
                consumeEscapeKeyUp = false
                return true
            }
            return false

        case .flagsChanged:
            if pendingSessionLifecycle.pending != nil,
               pendingSessionLifecycle.pending?.manual == false,
               !flags.contains(.maskAlternate) {
                consumeTabKeyUp = tabIsDown
                tabIsDown = false
                pendingSessionLifecycle.requestPendingCommitWhenReady()
                return true
            }
            guard isShowing, !isManualSession, !flags.contains(.maskAlternate) else { return false }
            consumeTabKeyUp = tabIsDown
            tabIsDown = false
            finishSessionAfterEventTap()
            return true

        default:
            return false
        }
    }

    private func browseOnShortcutPress(reverse: Bool) -> Bool {
        guard tapHealthIsArmed else { return false }
        if isShowing {
            cycleSelection(reverse: reverse)
        } else if pendingSessionLifecycle.pending != nil {
            pendingSessionLifecycle.adjustPendingSelection(reverse: reverse)
        } else {
            return beginSession(reverse: reverse, manual: false)
        }
        return true
    }

    private func handleRegisteredShortcut(_ direction: WindowSwitcherShortcutDirection) {
        guard tapHealthIsArmed, hasAccessibilityPermission,
              shortcutRegistration.registered.contains(direction) else { return }
        refreshSecureInputState()
        let reverse = direction == .reverse
        if WindowSwitcherRegisteredShortcut.canBrowse(
            secureInputActive: isSecureInputActive,
            tapEnabled: tapHealthIsTapEnabled(),
            optionHeld: NSEvent.modifierFlags.contains(.option)
        ) {
            _ = browseOnShortcutPress(reverse: reverse)
            return
        }
        // The system delivered a shortcut command. Switch once even when
        // the raw key-up or modifier-change events are unavailable.
        cancelSession()
        cancelPendingSession()
        _ = beginSession(reverse: reverse, manual: false, commitWhenReady: true)
    }

    private func beginSession(reverse: Bool, manual: Bool, commitWhenReady: Bool = false) -> Bool {
        guard isRuntimeActive else { return false }
        guard !isShowing else { return true }
        let session = WindowSwitcherPendingSession(reverse: reverse, manual: manual, commitWhenReady: commitWhenReady)
        let cached = orderedForSession(cachedWindows)
        // A cold start must not swallow the press. The accessibility inventory
        // can take seconds on a machine with many applications, so when the
        // cache is empty the session is presented from the cheap window-server
        // snapshot inside this same key press.
        let fallback = cached.isEmpty ? orderedForSession(windowServerFallbackSnapshot()) : []
        switch WindowSwitcherSessionBootstrap.decision(
            cachedCount: cached.count,
            fallbackCount: fallback.count
        ) {
        case .showCachedInventory:
            DiagnosticLog.write(
                "WindowSwitcher",
                "Session began: \(inventoryDescription(cached))"
            )
            presentSession(cached, session: session, cacheHit: true)
            return true
        case .showWindowServerFallback:
            DiagnosticLog.write(
                "WindowSwitcher",
                "Session cold start: AX inventory empty; presenting window-server fallback "
                    + "(\(fallback.count) windows) \(inventoryDescription(fallback))"
            )
            presentSession(
                fallback,
                session: session,
                cacheHit: false,
                windowServerFallback: true
            )
            // The session is already visible; AX titles/grouping/previews are
            // refined asynchronously by the regular inventory refresh task.
            requestInventoryRefresh(priority: .userInitiated)
            return true
        case .waitForInventory:
            DiagnosticLog.write(
                "WindowSwitcher",
                "Session waiting for inventory: cached and window-server snapshots are both empty"
            )
            pendingSessionLifecycle.begin(session)
            requestInventoryRefresh(priority: .userInitiated)
            schedulePendingSessionFallback()
            return true
        }
    }

    /// Cheap, AX-free snapshot used only to keep the first press visible.
    private func windowServerFallbackSnapshot() -> [WindowSwitcherItem] {
        if let fallbackInventory { return fallbackInventory() }
        let excludedWindowIDs: Set<CGWindowID> = panelController?.panelWindowID.map { [$0] } ?? []
        let scan = WindowSwitcherInventory.scanWindowServer()
        return WindowSwitcherWindowServerInventory.snapshot(
            settings: settings,
            serverRecords: scan.records,
            applications: WindowSwitcherWindowServerInventory.applications(
                from: NSWorkspace.shared.runningApplications
            ),
            excludedWindowIDs: excludedWindowIDs
        )
    }

    private func inventoryDescription(_ items: [WindowSwitcherItem]) -> String {
        items.map { "\($0.appName):\($0.id)" }.joined(separator: ", ")
    }

    private func presentSession(
        _ snapshot: [WindowSwitcherItem],
        session: WindowSwitcherPendingSession,
        cacheHit: Bool,
        windowServerFallback: Bool = false
    ) {
        let resolvedIndex = WindowSwitcherSelection.sessionIndex(
            count: snapshot.count,
            currentIndex: currentWindowIndex(in: snapshot),
            reverse: session.reverse,
            additionalOffset: session.additionalSelectionOffset,
            commitWithoutBrowsing: session.commitWhenReady
        )
        if session.commitWhenReady {
            if let resolvedIndex { scheduleFocus(snapshot[resolvedIndex]) }
            return
        }
        updatePanelContents(snapshot, selectedIndex: resolvedIndex)
        isManualSession = session.manual
        isShowingWindowServerFallback = windowServerFallback
        isShowing = true
        hoverGate = WindowSwitcherHoverGate(at: NSEvent.mouseLocation, manual: session.manual)
        panelController = panelController ?? WindowSwitcherPanelController(model: self)
        panelIdleTask?.cancel()
        panelController?.show()
        reportPresentationLatency(startedAt: session.startedAt, cacheHit: cacheHit)
        refreshThumbnails(
            for: snapshot,
            selectedIndex: selectedIndex
        )
        // Cached previews are shown instantly above; the highlighted tile is
        // still re-captured so it never displays stale content.
        scheduleSelectedThumbnailRefresh()
        if session.manual {
            manualDismissTask?.cancel()
            manualDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard let self, self.isShowing, self.isManualSession else { return }
                self.finishSession(commit: false)
            }
        }
    }

    private func cycleSelection(reverse: Bool) {
        guard !windows.isEmpty, shortcutCommitTask == nil else { return }
        hoverGate = WindowSwitcherHoverGate(at: NSEvent.mouseLocation, manual: false)
        let next: Int
        if let current = selectedIndex {
            guard let cycled = WindowSwitcherSelection.cycledIndex(
                current: current,
                count: windows.count,
                offset: reverse ? -1 : 1
            ) else { return }
            next = cycled
        } else {
            next = reverse ? windows.count - 1 : 0
        }
        recentWindowIDs = WindowSwitcherRecentWindowIDs.afterPreviewSelection(
            recentIDs: recentWindowIDs,
            windowID: windows[next].id
        )
        objectWillChange.send()
        selectedIndex = next
        selectedItemID = windows[next].id
        scheduleSelectedThumbnailRefresh()
    }

    @discardableResult
    private func updatePanelContents(
        _ items: [WindowSwitcherItem],
        selectedIndex: Int?
    ) -> Bool {
        let itemsChanged = !windows.elementsEqual(items, by: { $0 === $1 })
        let newSelectedID = selectedIndex.flatMap { items.indices.contains($0) ? items[$0].id : nil }
        guard self.selectedIndex != selectedIndex || self.selectedItemID != newSelectedID || itemsChanged else { return false }
        objectWillChange.send()
        windows = items
        self.selectedIndex = selectedIndex
        self.selectedItemID = newSelectedID
        return true
    }

    private func finishSession(commit: Bool) {
        shortcutCommitTask?.cancel()
        shortcutCommitTask = nil
        manualDismissTask?.cancel()
        manualDismissTask = nil
        pendingSessionLifecycle.cancel()
        isShowingWindowServerFallback = false
        let selected = selectedIndex.flatMap { windows.indices.contains($0) ? windows[$0] : nil }
        isShowing = false
        isManualSession = false
        hoverGate = nil
        panelController?.hide()
        // A cancelled Task cannot interrupt a CoreGraphics capture already in
        // progress, but it prevents the remaining WindowServer captures from
        // running after the user has returned to the target application.
        cancelThumbnailRefresh()
        // Keep the current inventory's previews so the next shortcut can
        // reuse the same images instead of asking WindowServer for another
        // full capture of every unchanged window. Inventory refresh prunes
        // entries for windows that no longer exist.
        pruneThumbnailCache(to: cachedWindows)
        schedulePanelIdleRelease()
        if commit, let selected {
            scheduleFocus(selected)
        }
        requestInventoryRefresh(priority: .utility)
    }

    private func cancelSession() {
        guard isShowing else { return }
        finishSession(commit: false)
    }

    private func cancelShortcutSession() {
        // Secure input can swallow the release that would end the shortcut.
        if pendingSessionLifecycle.pending?.manual == false { cancelPendingSession() }
        if isShowing, !isManualSession { cancelSession() }
        tabIsDown = false
        consumeTabKeyUp = false
        consumeEscapeKeyUp = false
    }

    private func finishSessionAfterEventTap() {
        // Do not run activation, cache pruning, or panel teardown inside the
        // CGEvent tap callback. Returning promptly keeps other keyboard and
        // scroll taps from hitting macOS's timeout watchdog.
        guard shortcutCommitTask == nil else { return }
        // Freeze hover synchronously when Option is released, before the
        // main actor gets a chance to process queued pointer events.
        hoverGate = nil
        shortcutCommitTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.isShowing else { return }
            self.finishSession(commit: true)
        }
    }

    private func cancelPendingSession() {
        pendingSessionLifecycle.cancel()
        isShowingWindowServerFallback = false
        tabIsDown = false
    }

    private func scheduleFocus(_ item: WindowSwitcherItem) {
        focusTask?.cancel()
        focusedWindowResolutionTask?.cancel()
        focusedWindowResolutionTask = nil
        let targetProcessID = item.processID
        guard targetProcessID > 0 else { return }
        noteWindowActivation(item.id)
        // All foregrounding goes through WindowFocusService: activation,
        // AX raise/focus, foreground verification and retries are one pipeline
        // so a dropped activation never leaves the target half-focused.
        focusTask = Task { @MainActor in
            let verified = await WindowFocusService.focus(item)
            guard !verified else { return }
            DiagnosticLog.write(
                "WindowSwitcher",
                "Window focus did not verify: \(item.appName) (pid \(targetProcessID))",
                level: .warning
            )
        }
    }

    private func installWorkspaceObserver() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.screensDidWakeNotification
        ]
        for name in names {
            workspaceObservers.add(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                Task { @MainActor in
                    guard let self else { return }
                    if name == NSWorkspace.didActivateApplicationNotification {
                        DiagnosticLog.write("WindowSwitcher", "App activated: \(application?.localizedName ?? "?")")
                        Self.activationLogger.info(
                            "App activated: \(application?.localizedName ?? "?", privacy: .public)"
                        )
                        // Background apps frequently grab activation briefly (notifications,
                        // update checkers, menu-bar helpers). Only record an app as "recent"
                        // once it has actually stayed in the foreground, so they don't get
                        // inserted into the middle of an Alt+Tab cycle.
                        self.scheduleActivationConfirmation(application)
                        // A tap can die while another app owns the session. Every
                        // activation is a cheap health check; it logs nothing while
                        // the state is unchanged.
                        self.tapHealthWatchdog?.check(reason: "activation")
                    }
                    if name == NSWorkspace.didWakeNotification || name == NSWorkspace.screensDidWakeNotification {
                        // Wake is the other moment macOS is known to leave a
                        // session tap disabled.
                        DiagnosticLog.write("WindowSwitcher", "System woke; checking event tap health")
                        self.tapHealthWatchdog?.check(reason: "wake")
                    }
                    if name == NSWorkspace.didTerminateApplicationNotification {
                        self.refreshRegisteredShortcuts()
                        if self.isSecureInputActive {
                            self.tapHealthWatchdog?.check(reason: "application exit")
                        }
                    }
                    self.requestInventoryRefresh(priority: .utility)
                }
            }, center: center)
        }
    }

    /// Defer recording an activation until the app keeps foreground focus for a
    /// short while, filtering out transient background activations.
    private func scheduleActivationConfirmation(_ application: NSRunningApplication?) {
        activationConfirmTask?.cancel()
        activationCandidate = application
        activationConfirmTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let self else { return }
            guard let candidate = self.activationCandidate else { return }
            guard let frontmost = NSWorkspace.shared.frontmostApplication,
                  candidate.processIdentifier == frontmost.processIdentifier else {
                self.activationCandidate = nil
                return
            }
            DiagnosticLog.write("WindowSwitcher", "Confirmed foreground: \(candidate.localizedName ?? "?")")
            self.noteApplicationActivation(candidate)
            self.activationCandidate = nil
        }
    }

    private func removeWorkspaceObservers() {
        workspaceObservers.removeAll()
    }

    fileprivate func handleFocusedWindowChanged(_ processID: pid_t) {
        guard isRuntimeActive,
              !isShowing,
              processID > 0,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
              activationCandidate?.processIdentifier != processID else { return }
        let candidates = cachedWindows.filter { $0.processID == processID }
        if WindowSwitcherFocusedWindowChangePolicy.requiresInventoryRefresh(
            cachedCandidateCount: candidates.count
        ) {
            requestInventoryRefresh(priority: .utility)
        }
        guard !candidates.isEmpty else {
            return
        }
        guard candidates.count > 1 else {
            noteWindowActivation(candidates[0].id)
            return
        }
        scheduleFocusedWindowCorrection(
            processID: processID,
            candidates: candidates,
            fallbackWindowID: nil,
            applicationName: candidates[0].appName
        )
    }

    private func updateFocusObservers(for items: [WindowSwitcherItem]) {
        guard hasAccessibilityPermission else {
            removeFocusObservers()
            return
        }
        let processIDs = Set(items.map(\.processID).filter { $0 > 0 })
        for processID in Array(focusObservers.keys) where !processIDs.contains(processID) {
            removeFocusObserver(processID)
        }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for processID in processIDs where focusObservers[processID] == nil {
            var observer: AXObserver?
            guard AXObserverCreate(processID, windowSwitcherFocusedWindowCallback, &observer) == .success,
                  let observer else { continue }
            let application = AXUIElementCreateApplication(processID)
            let focusedResult = AXObserverAddNotification(
                observer,
                application,
                kAXFocusedWindowChangedNotification as CFString,
                refcon
            )
            let mainResult = AXObserverAddNotification(
                observer,
                application,
                kAXMainWindowChangedNotification as CFString,
                refcon
            )
            guard focusedResult == .success || mainResult == .success else { continue }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            focusObservers[processID] = observer
        }
    }

    private func removeFocusObserver(_ processID: pid_t) {
        guard let observer = focusObservers.removeValue(forKey: processID) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    private func removeFocusObservers() {
        for processID in Array(focusObservers.keys) {
            removeFocusObserver(processID)
        }
    }

    private func noteApplicationActivation(_ application: NSRunningApplication?) {
        guard let processID = application?.processIdentifier else { return }
        let candidates = cachedWindows.filter { $0.processID == processID }
        guard !candidates.isEmpty else { return }
        if candidates.count == 1 {
            noteWindowActivation(candidates[0].id)
            return
        }

        // Application activation identifies the process, not its window. Do
        // not use the transient WindowServer order as a guess: resolve the
        // focused AX window first, then record exactly that window.
        scheduleFocusedWindowCorrection(
            processID: processID,
            candidates: candidates,
            fallbackWindowID: nil,
            applicationName: application?.localizedName ?? "?"
        )
    }

    /// A newly created window in the already-frontmost application is an
    /// activation signal even when the workspace activation notification was
    /// emitted before that window entered the inventory. Existing windows are
    /// deliberately excluded so content/input refreshes cannot rewrite MRU.
    private func promoteNewFrontmostWindow(
        in items: [WindowSwitcherItem],
        newlyObservedWindowIDs: Set<String>
    ) {
        guard !isShowing,
              !newlyObservedWindowIDs.isEmpty,
              let application = NSWorkspace.shared.frontmostApplication else { return }
        let candidates = items.filter { $0.processID == application.processIdentifier }
        guard let promotedWindowID = WindowSwitcherActivationRouting.newlyObservedWindowID(
            applicationProcessID: application.processIdentifier,
            candidateWindowIDs: candidates.map(\.id),
            newlyObservedWindowIDs: newlyObservedWindowIDs
        ) else { return }
        noteWindowActivation(promotedWindowID)
        let newlyObservedCandidates = candidates.filter { newlyObservedWindowIDs.contains($0.id) }
        if newlyObservedCandidates.count > 1 {
            scheduleFocusedWindowCorrection(
                processID: application.processIdentifier,
                candidates: newlyObservedCandidates,
                fallbackWindowID: promotedWindowID,
                applicationName: application.localizedName ?? "?"
            )
        }
    }

    private func scheduleFocusedWindowCorrection(
        processID: pid_t,
        candidates: [WindowSwitcherItem],
        fallbackWindowID: String?,
        applicationName: String
    ) {
        focusedWindowResolutionTask?.cancel()
        focusedWindowResolutionTask = Task { @MainActor [weak self] in
            let focusedWindowID = await Task.detached(priority: .utility) {
                WindowSwitcherFocusedWindowResolver.resolve(
                    processID: processID,
                    candidates: candidates,
                    fallbackWindowID: fallbackWindowID
                )
            }.value
            guard !Task.isCancelled,
                  let self,
                  !self.isShowing,
                  NSWorkspace.shared.frontmostApplication?.processIdentifier == processID,
                  let focusedWindowID,
                  candidates.contains(where: { $0.id == focusedWindowID }) else { return }
            guard focusedWindowID != fallbackWindowID else { return }
            DiagnosticLog.write(
                "WindowSwitcher",
                "Correcting focused window \(applicationName): \(focusedWindowID)"
            )
            Self.activationLogger.info(
                "Correcting \(applicationName, privacy: .public) to \(focusedWindowID, privacy: .public)"
            )
            self.noteWindowActivation(focusedWindowID)
        }
    }

    private func noteWindowActivation(_ windowID: String) {
        recentWindowIDs = WindowSwitcherRecentWindowIDs.afterCommittedSelection(
            recentIDs: recentWindowIDs,
            windowID: windowID
        )
    }

    /// Newly appearing windows are merged into recency while preserving
    /// logical identities. Windows from a newly launched process lead the
    /// list; extra windows from an existing process remain behind committed
    /// recency unless a focus signal promotes them separately.
    @discardableResult
    private func recordNewWindows(
        _ snapshot: [WindowSwitcherItem],
        previousWindows: [WindowSwitcherItem]
    ) -> Set<String> {
        let currentIDs = Set(snapshot.map(\.id))
        let observedIDs = currentIDs.subtracting(previousSnapshotWindowIDs)
        let previousIdentities = previousWindows.map(\.windowIdentity)
        let snapshotIdentities = snapshot.map(\.windowIdentity)
        let recreatedIDs = WindowSwitcherWindowIdentityMatching.recreatedCurrentIDs(
            previous: previousIdentities,
            current: snapshotIdentities
        )
        let newIDs = observedIDs.subtracting(recreatedIDs)
        if !observedIDs.isEmpty {
            if !newIDs.isEmpty, newIDs.count <= 8 {
                let names = snapshot.filter { newIDs.contains($0.id) }.map(\.appName)
                DiagnosticLog.write("WindowSwitcher", "Recording newly observed windows after existing recency: \(names.joined(separator: ", "))", level: .info)
                Self.windowSwitcherLogger.info("Recording newly observed windows after existing recency: \(names.joined(separator: ", "))")
            } else if !newIDs.isEmpty {
                DiagnosticLog.write("WindowSwitcher", "Recording \(newIDs.count) newly observed windows after existing recency (\(recreatedIDs.count) recreated)", level: .info)
                Self.windowSwitcherLogger.info("Recording \(newIDs.count) newly observed windows after existing recency (\(recreatedIDs.count) recreated)")
            }
            if !recreatedIDs.isEmpty {
                Self.windowSwitcherLogger.info("Rebound \(recreatedIDs.count) recreated window surface(s) without changing MRU")
            }
            recentWindowIDs = WindowSwitcherRecentWindowIDs.afterInventorySnapshot(
                recentIDs: recentWindowIDs,
                previousIDs: previousSnapshotWindowIDs,
                previousWindows: previousIdentities,
                snapshotWindows: snapshotIdentities
            )
        }
        previousSnapshotWindowIDs = currentIDs
        return newIDs
    }

    private func orderedForSession(_ items: [WindowSwitcherItem]) -> [WindowSwitcherItem] {
        WindowSwitcherOrdering.orderedIndices(
            ids: items.map(\.id),
            recentIDs: recentWindowIDs
        ).map { items[$0] }
    }

    private func currentWindowIndex(in items: [WindowSwitcherItem]) -> Int? {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else { return nil }
        let candidates = items.filter { $0.processID == frontmost.processIdentifier }
        guard !candidates.isEmpty else { return nil }
        let candidateIDs = Set(candidates.map(\.id))
        let recentWindowID = recentWindowIDs.first(where: candidateIDs.contains)
        return items.firstIndex { $0.id == recentWindowID }
            ?? items.firstIndex { $0.processID == frontmost.processIdentifier }
    }

    private func requestInventoryRefresh(priority: TaskPriority) {
        inventoryRevision += 1
        guard isRuntimeActive, settings.isEnabled, hasAccessibilityPermission else { return }
        scheduleInventoryRefresh(priority: priority)
    }

    private func scheduleInventoryRefresh(priority: TaskPriority) {
        guard inventoryTask == nil else { return }
        inventoryRefreshDebounceTask?.cancel()
        inventoryRefreshDebounceTask = nil
        if priority == .userInitiated {
            startInventoryRefresh(priority: priority)
            return
        }
        inventoryRefreshDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.inventoryRefreshDebounce)
            guard !Task.isCancelled, let self else { return }
            self.inventoryRefreshDebounceTask = nil
            guard self.inventoryTask == nil else { return }
            self.startInventoryRefresh(priority: priority)
        }
    }

    private func startInventoryRefresh(priority: TaskPriority) {
        inventoryRefreshDebounceTask?.cancel()
        inventoryRefreshDebounceTask = nil
        let revision = inventoryRevision
        let settings = settings
        let previousSignature = inventorySignature
        let hasCachedWindows = !cachedWindows.isEmpty
        let startedAt = CFAbsoluteTimeGetCurrent()
        // 排除切换器自身面板的窗口号，避免把面板显示在清单里。
        let excludedWindowIDs: Set<CGWindowID> = {
            guard let panelID = panelController?.panelWindowID else { return [] }
            return [panelID]
        }()
        inventoryTask = Task { @MainActor [weak self] in
            let refresh = await Task.detached(priority: priority) {
                let serverScan = WindowSwitcherInventory.scanWindowServer()
                let signature = serverScan.signature
                if hasCachedWindows, signature == previousSignature {
                    return WindowSwitcherInventoryRefresh(snapshot: nil, signature: signature)
                }
                let snapshot = WindowSwitcherInventory.snapshot(
                    settings: settings,
                    serverRecords: serverScan.records,
                    excludedWindowIDs: excludedWindowIDs
                )
                return WindowSwitcherInventoryRefresh(snapshot: snapshot, signature: signature)
            }.value
            guard !Task.isCancelled, let self, self.isRuntimeActive else { return }
            self.reportInventoryLatency(
                startedAt: startedAt,
                windowCount: refresh.snapshot?.count ?? self.cachedWindows.count,
                performedAccessibilityEnumeration: refresh.snapshot != nil
            )
            self.inventoryTask = nil
            let settingsStillMatch = settings == self.settings
            if settingsStillMatch {
                self.inventorySignature = refresh.signature
                if let snapshot = refresh.snapshot {
                    let previousWindows = self.cachedWindows
                    let previousWindowIDs = Set(previousWindows.map(\.id))
                    let currentWindowIDs = Set(snapshot.map(\.id))
                    if WindowSwitcherThumbnailTaskPolicy.shouldInvalidateTask(
                        previousWindowIDs: previousWindowIDs,
                        currentWindowIDs: currentWindowIDs
                    ) {
                        self.cancelThumbnailRefresh()
                    }
                    self.cachedWindows = snapshot
                    self.restoreCachedPreviews(to: snapshot)
                    if self.isShowing {
                        // The selected tile may have been restored from a stale
                        // cache entry after the window set changed.
                        self.scheduleSelectedThumbnailRefresh()
                    }
                    self.updateFocusObservers(for: snapshot)
                    let newlyObservedWindowIDs = self.recordNewWindows(
                        snapshot,
                        previousWindows: previousWindows
                    )
                    self.promoteNewFrontmostWindow(
                        in: snapshot,
                        newlyObservedWindowIDs: newlyObservedWindowIDs
                    )
                }
                if let resolution = self.pendingSessionLifecycle.completeInventory(
                    snapshot: refresh.snapshot,
                    cached: self.cachedWindows
                ) {
                    self.completePendingSession(
                        resolution.pending,
                        snapshot: resolution.snapshot,
                        source: resolution.source
                    )
                }
                if self.isShowingWindowServerFallback, self.pendingSessionLifecycle.pending == nil {
                    self.reconcileWindowServerFallbackSession()
                }
            }
            if revision != self.inventoryRevision || !settingsStillMatch {
                self.scheduleInventoryRefresh(priority: self.pendingSessionLifecycle.pending == nil ? .utility : .userInitiated)
                return
            }
            self.prepareHiddenPanelContents()
        }
    }

    private func completePendingSession(
        _ pending: WindowSwitcherPendingSession,
        snapshot: [WindowSwitcherItem],
        source: WindowSwitcherPendingSessionSource
    ) {
        guard !snapshot.isEmpty else { return }
        let waitedMilliseconds = Int(((CFAbsoluteTimeGetCurrent() - pending.startedAt) * 1_000).rounded())
        DiagnosticLog.write(
            "WindowSwitcher",
            "Pending session resolved after \(waitedMilliseconds) ms via \(source.rawValue) "
                + "(\(snapshot.count) windows)"
        )
        presentSession(
            orderedForSession(snapshot),
            session: pending,
            cacheHit: false,
            windowServerFallback: source == .windowServerFallback
        )
    }

    /// `pendingSession` promised the user a session because the press was
    /// already consumed. If the accessibility inventory has not landed within
    /// the bounded interval, keep that promise with the window-server snapshot
    /// instead of swallowing the shortcut indefinitely.
    private func schedulePendingSessionFallback() {
        guard let token = pendingSessionLifecycle.reserveFallbackToken() else { return }
        pendingSessionLifecycle.fallbackTask?.cancel()
        let task = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: WindowSwitcherSessionBootstrap.pendingSessionFallbackInterval)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.isRuntimeActive,
                  self.pendingSessionLifecycle.isCurrentFallback(token) else { return }
            let timeout = WindowSwitcherSessionBootstrap.pendingSessionFallbackMilliseconds
            let fallback = self.orderedForSession(self.windowServerFallbackSnapshot())
            guard let result = self.pendingSessionLifecycle.completeFallback(
                token: token,
                cached: self.cachedWindows,
                windowServer: fallback
            ) else { return }
            switch result {
            case let .resolved(resolution) where resolution.source == .accessibilityInventory:
                DiagnosticLog.write(
                    "WindowSwitcher",
                    "Pending session resolved after \(timeout) ms timeout via AX inventory (\(resolution.snapshot.count) windows)"
                )
                self.completePendingSession(resolution.pending, snapshot: resolution.snapshot, source: resolution.source)
            case let .resolved(resolution):
                DiagnosticLog.write(
                    "WindowSwitcher",
                    "Pending session unresolved after \(timeout) ms; presenting window-server fallback (\(resolution.snapshot.count) windows)"
                )
                self.completePendingSession(resolution.pending, snapshot: resolution.snapshot, source: resolution.source)
            case .dropped:
                DiagnosticLog.write(
                    "WindowSwitcher",
                    "Pending session unresolved after \(timeout) ms and no windows exist; session dropped"
                )
                self.cancelPendingSession()
            }
        }
        pendingSessionLifecycle.armFallback(task, token: token)
    }

    /// The cold-start session was presented from the window-server snapshot.
    /// When the accessibility inventory lands, replace its items (AX titles,
    /// grouping, previews) without moving the selection to a different window.
    private func reconcileWindowServerFallbackSession() {
        guard isShowing,
              isShowingWindowServerFallback,
              pendingSessionLifecycle.pending == nil,
              !cachedWindows.isEmpty else { return }
        let ordered = orderedForSession(cachedWindows)
        guard !ordered.isEmpty else { return }
        let nextSelection: Int?
        if let selectedItemID, let index = ordered.firstIndex(where: { $0.id == selectedItemID }) {
            nextSelection = index
        } else if let selectedIndex {
            nextSelection = min(selectedIndex, ordered.count - 1)
        } else {
            nextSelection = nil
        }
        guard updatePanelContents(ordered, selectedIndex: nextSelection) else { return }
        isShowingWindowServerFallback = false
        refreshThumbnails(for: ordered, selectedIndex: nextSelection)
        scheduleSelectedThumbnailRefresh()
    }

    private func reportPresentationLatency(startedAt: CFAbsoluteTime, cacheHit: Bool) {
        let milliseconds = (CFAbsoluteTimeGetCurrent() - startedAt) * 1_000
        guard milliseconds >= 16 else { return }
        Self.performanceLogger.notice(
            "presentation latency: \(milliseconds, privacy: .public) ms; cache hit: \(cacheHit, privacy: .public)"
        )
    }

    private func reportInventoryLatency(
        startedAt: CFAbsoluteTime,
        windowCount: Int,
        performedAccessibilityEnumeration: Bool
    ) {
        let milliseconds = (CFAbsoluteTimeGetCurrent() - startedAt) * 1_000
        guard milliseconds >= 100 else { return }
        Self.performanceLogger.notice(
            "inventory latency: \(milliseconds, privacy: .public) ms; windows: \(windowCount, privacy: .public); AX: \(performedAccessibilityEnumeration, privacy: .public)"
        )
    }

    private func restoreCachedPreviews(to items: [WindowSwitcherItem]) {
        pruneThumbnailCache(to: items)
        for item in items {
            if let cached = thumbnailCache.image(for: item.id) {
                if item.preview == nil { item.updatePreview(cached) }
            } else if item.preview != nil {
                item.updatePreview(nil)
            }
        }
    }

    private func prepareHiddenPanelContents() {
        guard !isShowing, pendingSessionLifecycle.pending == nil, !cachedWindows.isEmpty else { return }
        let ordered = orderedForSession(cachedWindows)
        updatePanelContents(ordered, selectedIndex: nil)
    }

    private func refreshThumbnails(
        for items: [WindowSwitcherItem],
        selectedIndex: Int?
    ) {
        restoreCachedPreviews(to: items)
        guard settings.showThumbnails, !settings.showIconsOnly, let selectedIndex else { return }
        let requestedWindowIDs = Set(items.map(\.id))
        if WindowSwitcherThumbnailTaskPolicy.canReuseTask(
            hasTask: thumbnailTask != nil,
            activeWindowIDs: thumbnailTaskWindowIDs,
            requestedWindowIDs: requestedWindowIDs
        ) {
            return
        }
        if thumbnailTask != nil {
            cancelThumbnailRefresh()
        }
        let indices = WindowSwitcherThumbnailPriority.prefetchedIndices(
            count: items.count,
            selectedIndex: selectedIndex
        )
        let captureItems = indices.compactMap { index -> WindowSwitcherItem? in
            guard items.indices.contains(index) else { return nil }
            let item = items[index]
            guard item.windowID != nil,
                  item.canCapturePreview,
                  !thumbnailCache.contains(item.id) else { return nil }
            return item
        }
        guard !captureItems.isEmpty else { return }
        let revision = thumbnailRevision
        thumbnailTaskWindowIDs = requestedWindowIDs
        let maximumPixelSize = Self.thumbnailMaximumPixelSize
        thumbnailTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // Let a quick Option-Tab finish without opening a ScreenCaptureKit
            // session or transferring eight previews that will never be seen.
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return }
            guard !Task.isCancelled else { return }
            let cacheHits = indices.reduce(into: 0) { count, index in
                guard items.indices.contains(index), thumbnailCache.contains(items[index].id) else { return }
                count += 1
            }
            let captureWindowIDs = captureItems.compactMap(\.windowID)
            let itemsByWindowID = Dictionary(
                uniqueKeysWithValues: captureItems.compactMap { item in
                    item.windowID.map { ($0, item) }
                }
            )
            let captureRequests = captureWindowIDs.count
            var committedPreviews = 0
            defer {
                if self.thumbnailRevision == revision {
                    self.thumbnailTask = nil
                    self.thumbnailTaskWindowIDs.removeAll(keepingCapacity: false)
                }
                Self.performanceLogger.notice(
                    "thumbnail batch: windows: \(requestedWindowIDs.count, privacy: .public); cache hits: \(cacheHits, privacy: .public); captures: \(captureRequests, privacy: .public); committed: \(committedPreviews, privacy: .public)"
                )
            }
            let capturedPreviews = await Self.thumbnailCaptureQueue.capture(
                windowIDs: captureWindowIDs,
                maximumPixelSize: maximumPixelSize
            )
            guard WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
                taskIsCancelled: Task.isCancelled,
                revisionMatches: self.thumbnailRevision == revision,
                showThumbnails: self.settings.showThumbnails,
                showIconsOnly: self.settings.showIconsOnly
            ) else { return }
            for captured in capturedPreviews {
                guard let item = itemsByWindowID[captured.windowID] else { continue }
                let image = autoreleasepool {
                    NSImage(
                        cgImage: captured.image,
                        size: NSSize(width: captured.image.width, height: captured.image.height)
                    )
                }
                guard WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
                    taskIsCancelled: Task.isCancelled,
                    revisionMatches: self.thumbnailRevision == revision,
                    showThumbnails: self.settings.showThumbnails,
                    showIconsOnly: self.settings.showIconsOnly
                ) else { return }
                self.commitThumbnail(image, for: item.id)
                committedPreviews += 1
            }
        }
    }

    private func cancelThumbnailRefresh() {
        thumbnailRevision += 1
        thumbnailTask?.cancel()
        thumbnailTask = nil
        thumbnailTaskWindowIDs.removeAll(keepingCapacity: false)
        cancelSelectedThumbnailRefresh()
    }

    private func cancelSelectedThumbnailRefresh() {
        selectedThumbnailRevision += 1
        selectedThumbnailTask?.cancel()
        selectedThumbnailTask = nil
    }

    /// Re-captures the highlighted window every time the selection changes so
    /// the tile the user is about to activate always shows current content
    /// instead of an image cached during an earlier session. Rapid Tab cycling
    /// coalesces through cancellation plus a short debounce; only the final
    /// resting selection performs a WindowServer capture.
    private func scheduleSelectedThumbnailRefresh() {
        selectedThumbnailRevision += 1
        selectedThumbnailTask?.cancel()
        selectedThumbnailTask = nil
        let item = selectedIndex.flatMap { index in
            windows.indices.contains(index) ? windows[index] : nil
        }
        guard WindowSwitcherSelectedThumbnailPolicy.shouldRefreshSelectedThumbnail(
            isShowing: isShowing,
            showThumbnails: settings.showThumbnails,
            showIconsOnly: settings.showIconsOnly,
            hasCapturableWindow: item?.windowID != nil && item?.canCapturePreview == true
        ), let item, let windowID = item.windowID else { return }
        let revision = selectedThumbnailRevision
        let itemID = item.id
        selectedThumbnailTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.selectedThumbnailRefreshDebounce)
            guard !Task.isCancelled, let self else { return }
            await self.captureSelectedThumbnail(
                windowID: windowID,
                itemID: itemID,
                revision: revision
            )
        }
    }

    private func captureSelectedThumbnail(windowID: CGWindowID, itemID: String, revision: Int) async {
        defer {
            if selectedThumbnailRevision == revision {
                selectedThumbnailTask = nil
            }
        }
        let maximumPixelSize = Self.thumbnailMaximumPixelSize
        let captured = await Self.selectedThumbnailCaptureQueue.capture(
            windowIDs: [windowID],
            maximumPixelSize: maximumPixelSize
        ).first
        guard WindowSwitcherThumbnailCommitPolicy.shouldStoreThumbnail(
            taskIsCancelled: Task.isCancelled,
            revisionMatches: selectedThumbnailRevision == revision,
            showThumbnails: settings.showThumbnails,
            showIconsOnly: settings.showIconsOnly
        ), isShowing, selectedItemID == itemID, let captured, captured.windowID == windowID else { return }
        let image = autoreleasepool {
            NSImage(
                cgImage: captured.image,
                size: NSSize(width: captured.image.width, height: captured.image.height)
            )
        }
        commitThumbnail(image, for: itemID)
    }

    /// Single commit path for freshly captured previews: the bounded cache and
    /// every live copy of the item (session panel + hidden inventory) must
    /// agree, otherwise a later prune or restore can resurrect stale pixels.
    private func commitThumbnail(_ image: NSImage, for itemID: String) {
        let evictedIDs = thumbnailCache.insert(image, for: itemID)
        if !evictedIDs.isEmpty { clearPreview(for: evictedIDs) }
        guard thumbnailCache.contains(itemID) else { return }
        var visited = Set<ObjectIdentifier>()
        for item in windows + cachedWindows where item.id == itemID {
            guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
            item.updatePreview(image)
        }
    }

    private func clearThumbnailCache() {
        thumbnailCache.clear()
        clearPreview(for: nil)
    }

    private func pruneThumbnailCache(to items: [WindowSwitcherItem]) {
        let removedIDs = thumbnailCache.retain(Set(items.map(\.id)))
        guard !removedIDs.isEmpty else { return }
        clearPreview(for: removedIDs)
    }

    private func clearPreview(for itemIDs: Set<String>) {
        var visited = Set<ObjectIdentifier>()
        for item in cachedWindows + windows where itemIDs.contains(item.id) {
            guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
            item.updatePreview(nil)
        }
    }

    private func clearPreview(for windowID: CGWindowID?) {
        var visited = Set<ObjectIdentifier>()
        for item in cachedWindows + windows {
            guard windowID == nil || item.windowID == windowID else { continue }
            guard visited.insert(ObjectIdentifier(item)).inserted else { continue }
            item.updatePreview(nil)
        }
    }

    private func refreshEventTap() {
        hasAccessibilityPermission = isTrusted()
        refreshRegisteredShortcuts()
        refreshSecureInputState()
        guard isRuntimeActive, settings.isEnabled else {
            removeEventTap()
            recordDenial(nil, logInstall: false)
            return
        }
        guard hasAccessibilityPermission else {
            removeEventTap()
            recordDenial(.accessibilityMissing)
            return
        }

        let context = WindowSwitcherEventTapContext(owner: Unmanaged.passUnretained(self).toOpaque())
        let eventMask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
            | (CGEventMask(1) << CGEventType.flagsChanged.rawValue)
        guard let eventTap = makeEventTap(eventMask, Unmanaged.passUnretained(context).toOpaque()) else {
            recordFailedTapInstall()
            return
        }
        guard let source = CFMachPortCreateRunLoopSource(nil, eventTap, 0) else {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
            recordFailedTapInstall()
            return
        }

        removeEventTap()
        if didVerifyReclaim == true { didVerifyReclaim = false }
        eventTapInstallCount += 1
        eventTapContext = context
        self.eventTap = eventTap
        eventTapSource = source
        context.setEventTap(eventTap)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: eventTap, enable: true)
        recordDenial(nil)
    }

    private func recordFailedTapInstall() {
        // A failed attempt to move to the front leaves an existing working
        // listener in place.
        if !tapHealthIsTapEnabled() {
            // Accessibility is listed, yet WindowServer refuses the session
            // tap. Keep retrying the tap so the hold-to-browse gesture returns
            // as soon as WindowServer allows it again.
            removeEventTap()
            recordDenial(.systemDenied)
        }
    }

    private func refreshRegisteredShortcuts() {
        guard let hotKeys else { return }
        let registration: WindowSwitcherShortcutRegistration
        if tapHealthIsArmed, hasAccessibilityPermission {
            registration = hotKeys.register { [weak self] direction in
                self?.handleRegisteredShortcut(direction)
            }
        } else {
            hotKeys.unregister()
            registration = WindowSwitcherShortcutRegistration()
        }
        if shortcutRegistration != registration { shortcutRegistration = registration }
    }

    /// Secure Event Input is session-global and set by whichever app owns it;
    /// record transitions so a "shortcut does nothing" report has evidence.
    func refreshSecureInputState() {
        guard tapHealthIsArmed else { return }
        let active = isSecureInputEnabled()
        guard active != isSecureInputActive else { return }
        isSecureInputActive = active
        if active { cancelShortcutSession() }
        DiagnosticLog.write(
            "WindowSwitcher",
            active
                ? "Secure event input enabled: hold-to-browse paused; registered ⌥Tab available=\(hasRegisteredShortcut)"
                : "Secure event input disabled: macOS lifted the keyboard delivery restriction"
        )
    }

    /// Logs the tap state once per transition. The activation pass runs on
    /// every app switch, so repeating the same line buried the one fact that
    /// matters.
    private func recordDenial(_ denial: EventTapDenial?, logInstall: Bool = true) {
        guard denial != eventTapDenial else { return }
        let previous = eventTapDenial
        eventTapDenial = denial
        switch denial {
        case .none:
            // Log the first install of a launch and any recovery from a
            // refusal; the activation pass reinstalls constantly, so logging
            // every healthy rebuild is what buried the real failure.
            guard logInstall, previous != nil || eventTapInstallCount <= 1 else { return }
            DiagnosticLog.write(
                "WindowSwitcher",
                "Tap created (install #\(eventTapInstallCount), enabled=\(eventTap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false))"
            )
        case .accessibilityMissing:
            DiagnosticLog.write(
                "WindowSwitcher",
                "Tap not created: Accessibility permission is not granted",
                level: .warning
            )
        case .systemDenied:
            DiagnosticLog.write(
                "WindowSwitcher",
                "Tap refused by WindowServer although Accessibility is granted "
                    + "(Sender lacks privileges to install non-process event taps); "
                    + "registered ⌥Tab available=\(hasRegisteredShortcut)",
                level: .warning
            )
        }
    }

    private func removeEventTap() {
        if let eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), eventTapSource, .commonModes)
            CFRunLoopSourceInvalidate(eventTapSource)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        eventTapContext?.setEventTap(nil)
        eventTapSource = nil
        eventTap = nil
        eventTapContext = nil
    }
}

extension WindowSwitcherModel: WindowSwitcherTapHealthHost {
    /// Intent arms recovery, never the previous permission result. Otherwise
    /// a false result during login prevents every later permission check.
    /// The watchdog reports a sustained missing tap once, not per activation.
    var tapHealthIsArmed: Bool { isRuntimeActive && settings.isEnabled }
    var tapHealthHasEventTap: Bool { eventTap != nil }
    var tapHealthInstallCount: Int { eventTapInstallCount }

    func tapHealthIsTapEnabled() -> Bool {
        guard let eventTap else { return false }
        return CGEvent.tapIsEnabled(tap: eventTap)
    }

    func tapHealthReenableTap() -> Bool {
        guard let eventTap else { return false }
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return CGEvent.tapIsEnabled(tap: eventTap)
    }

    func tapHealthRebuildTap() -> Bool {
        refreshEventTap()
        return eventTap != nil
    }
}

// MARK: - Overlay panel

@MainActor
private final class WindowSwitcherPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
private final class WindowSwitcherPanelController {
    private weak var model: WindowSwitcherModel?
    private var panel: WindowSwitcherPanel?

    /// 切换器面板自身的窗口号，用于从窗口清单里排除，避免显示自己。
    var panelWindowID: CGWindowID? {
        guard let panel else { return nil }
        return CGWindowID.identifiable(panel.windowNumber)
    }

    var panelIsBuilt: Bool { panel != nil }

    init(model: WindowSwitcherModel) {
        self.model = model
    }

    func show() {
        guard let model else { return }
        let panel = self.panel ?? makePanel(model: model)
        self.panel = panel
        updateFrame(of: panel)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
    }

    /// Drops the overlay and its hosting view. The controller stays, so the
    /// next shortcut only has to rebuild what releasing this gave back.
    func releasePanel() {
        let currentPanel = panel
        panel = nil
        currentPanel?.orderOut(nil)
        currentPanel?.contentView = nil
        currentPanel?.close()
    }

    private func updateFrame(of panel: WindowSwitcherPanel) {
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLocation, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1_440, height: 900)
        let preferredWidth = min(1080, max(680, visibleFrame.width - 80))
        let columns = model?.gridColumnCount ?? 6
        let windowCount = model?.windows.count ?? 0
        let rows = max(1, (windowCount + columns - 1) / columns)
        let tileHeight = model?.settings.layoutTileHeight ?? 132
        // Include the grid padding, title row, stack spacing, and outer padding.
        // Keeping this in sync with WindowSwitcherOverlay prevents a one-row
        // grid from being a few points taller than the panel's content area.
        let contentHeight = CGFloat(rows) * tileHeight + CGFloat(rows - 1) * 12 + 72
        let size = NSSize(
            width: preferredWidth,
            height: min(visibleFrame.height - 80, max(188, contentHeight))
        )
        let targetFrame = NSRect(
            x: visibleFrame.midX - size.width / 2,
            y: visibleFrame.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: false)
        }
    }

    private func makePanel(model: WindowSwitcherModel) -> WindowSwitcherPanel {
        let panel = WindowSwitcherPanel(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 220),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: WindowSwitcherOverlay(model: model))
        return panel
    }
}

private struct WindowSwitcherOverlay: View {
    @ObservedObject var model: WindowSwitcherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "rectangle.on.rectangle")
                    .foregroundStyle(.secondary)
                Text(model.t("windowSwitcherTitle"))
                    .font(.headline)
                Spacer()
                Text(model.t("windowSwitcherShortcut"))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            if model.windows.isEmpty {
                Text(model.t("windowSwitcherNoWindows"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 118)
            } else {
                if model.windows.count > model.gridColumnCount {
                    ScrollViewReader { proxy in
                        ScrollView(.vertical, showsIndicators: false) {
                            windowGrid
                        }
                        .onChange(of: model.selectedItemID) { _, itemID in
                            guard let itemID else { return }
                            proxy.scrollTo(itemID, anchor: .center)
                        }
                        .onAppear {
                            guard let itemID = model.selectedItemID else { return }
                            proxy.scrollTo(itemID, anchor: .center)
                        }
                    }
                    .frame(maxHeight: .infinity)
                } else {
                    windowGrid
                }
            }
        }
        .padding(16)
        .frame(minWidth: 680, minHeight: 188)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).stroke(.white.opacity(0.18)))
    }

    private var windowGrid: some View {
        let columns = (0..<model.gridColumnCount).map { _ in
            GridItem(.flexible(minimum: model.settings.tileMinimumWidth), spacing: 10)
        }
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
            ForEach(model.windows) { item in
                WindowSwitcherTile(
                    item: item,
                    isSelected: model.selectedItemID == item.id,
                    showTitle: model.settings.showWindowTitles,
                    showIconsOnly: model.settings.showIconsOnly,
                    previewSize: model.settings.previewSize
                ) {
                    model.commitSelection(itemID: item.id)
                }
                .onContinuousHover { phase in
                    if case .active = phase {
                        model.handleHover(itemID: item.id)
                    }
                }
            }
        }
        .padding(2)
    }
}

private struct WindowSwitcherTile: View {
    @ObservedObject var item: WindowSwitcherItem
    let isSelected: Bool
    let showTitle: Bool
    let showIconsOnly: Bool
    let previewSize: WindowSwitcherPreviewSize
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                if showIconsOnly {
                    HStack(spacing: 10) {
                        Image(nsImage: item.icon)
                            .resizable()
                            .frame(width: 40, height: 40)
                        Text(item.appName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(width: previewSize.tileWidth - 16, alignment: .leading)
                } else {
                    ZStack(alignment: .bottomLeading) {
                        Group {
                            if let preview = item.preview {
                                Image(nsImage: preview)
                                    .resizable()
                                    .scaledToFit()
                            } else {
                                Image(nsImage: item.icon)
                                    .resizable()
                                    .scaledToFit()
                                    .padding(26)
                            }
                        }
                        .frame(width: previewSize.previewWidth, height: previewSize.previewHeight)
                        .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 9))
                        .clipShape(RoundedRectangle(cornerRadius: 9))
                        Image(nsImage: item.icon)
                            .resizable()
                            .frame(width: 24, height: 24)
                            .padding(5)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                            .offset(x: 6, y: 12)
                    }
                    Text(item.appName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    if showTitle {
                        Text(item.displayTitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(8)
            .frame(width: previewSize.tileWidth, alignment: .leading)
            .frame(minHeight: showIconsOnly ? 72 : previewSize.layoutTileHeight(showTitle: showTitle))
            .background(isSelected ? Color(nsColor: .systemBlue).opacity(0.24) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(.white.opacity(0.9), lineWidth: 5)
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color(nsColor: .systemBlue), lineWidth: 3)
                        .padding(1)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

private extension WindowSwitcherPreviewSize {
    var previewWidth: CGFloat {
        switch self {
        case .small: return 88
        case .medium: return 126
        case .large: return 164
        }
    }

    var previewHeight: CGFloat {
        switch self {
        case .small: return 56
        case .medium: return 78
        case .large: return 102
        }
    }

    var tileWidth: CGFloat {
        switch self {
        case .small: return 110
        case .medium: return 144
        case .large: return 182
        }
    }

    var tileHeight: CGFloat {
        switch self {
        case .small: return 96
        case .medium: return 122
        case .large: return 150
        }
    }

    func layoutTileHeight(showTitle: Bool) -> CGFloat {
        let contentHeight = previewHeight + 6 + 16 + (showTitle ? 6 + 13 : 0) + 16
        return max(tileHeight, contentHeight)
    }
}

private extension WindowSwitcherSettings {
    var tileMinimumWidth: CGFloat {
        if showIconsOnly { return 180 }
        return previewSize.tileWidth
    }

    var layoutTileHeight: CGFloat {
        if showIconsOnly { return 72 }
        return previewSize.layoutTileHeight(showTitle: showWindowTitles)
    }
}

struct WindowSwitcherSettingsView: View {
    @EnvironmentObject private var model: MacPilotModel
    @ObservedObject var windowSwitcher: WindowSwitcherModel

    private struct MergeAppRow: Identifiable {
        let id: String
        let name: String
        let icon: NSImage
        let isRunning: Bool
    }

    private var mergeApps: [MergeAppRow] {
        windowSwitcher.settings.mergeApplicationBundleIdentifiers.map { identifier in
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).first
            return MergeAppRow(
                id: identifier,
                name: app?.localizedName ?? identifier,
                icon: app?.icon ?? NSImage(),
                isRunning: app != nil
            )
        }
    }

    private var runningApps: [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.t("windowSwitcher")).font(.system(size: 30, weight: .bold))
                    Text(model.t("windowSwitcherSubtitle")).foregroundStyle(.secondary)
                }

                SettingsCard {
                    HStack {
                        Label(model.t("windowSwitcherShortcut"), systemImage: "keyboard")
                            .font(.headline)
                        Spacer()
                        Button(model.t("windowSwitcherReclaimShortcut")) {
                            windowSwitcher.reclaimShortcut()
                        }
                    }
                    let conflicts = windowSwitcher.shortcutRegistration.conflicts
                    if !conflicts.isEmpty {
                        let shortcut = model.t("windowSwitcherShortcut")
                        let names = WindowSwitcherShortcutDirection.allCases.filter(conflicts.contains)
                            .map { $0 == .forward ? shortcut : "⇧" + shortcut }
                        Text(model.t("windowSwitcherShortcutConflict", names.joined(separator: " / ")))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let status = windowSwitcher.shortcutReclaimStatus {
                        Text(model.t(status.rawValue))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    Toggle(
                        model.t("windowSwitcherIncludeMinimized"),
                        isOn: Binding(
                            get: { windowSwitcher.settings.includeMinimizedWindows },
                            set: { windowSwitcher.setIncludeMinimizedWindows($0) }
                        )
                    )
                    Toggle(
                        model.t("windowSwitcherIncludeHidden"),
                        isOn: Binding(
                            get: { windowSwitcher.settings.includeHiddenApplications },
                            set: { windowSwitcher.setIncludeHiddenApplications($0) }
                        )
                    )
                    Toggle(
                        model.t("windowSwitcherShowThumbnails"),
                        isOn: Binding(
                            get: { windowSwitcher.settings.showThumbnails },
                            set: { windowSwitcher.setShowThumbnails($0) }
                        )
                    )
                    Toggle(
                        model.t("windowSwitcherShowTitles"),
                        isOn: Binding(
                            get: { windowSwitcher.settings.showWindowTitles },
                            set: { windowSwitcher.setShowWindowTitles($0) }
                        )
                    )
                    Toggle(
                        model.t("windowSwitcherShowIconsOnly"),
                        isOn: Binding(
                            get: { windowSwitcher.settings.showIconsOnly },
                            set: { windowSwitcher.setShowIconsOnly($0) }
                        )
                    )
                    Divider()
                    Picker(model.t("windowSwitcherPreviewSize"), selection: Binding(
                        get: { windowSwitcher.settings.previewSize },
                        set: { windowSwitcher.setPreviewSize($0) }
                    )) {
                        Text(model.t("windowSwitcherPreviewSmall")).tag(WindowSwitcherPreviewSize.small)
                        Text(model.t("windowSwitcherPreviewMedium")).tag(WindowSwitcherPreviewSize.medium)
                        Text(model.t("windowSwitcherPreviewLarge")).tag(WindowSwitcherPreviewSize.large)
                    }
                }

                SettingsCard {
                    Text(model.t("windowSwitcherMerge")).font(.headline)
                    Text(model.t("windowSwitcherMergeHint")).font(.subheadline).foregroundStyle(.secondary)

                    Divider()

                    if mergeApps.isEmpty {
                        Text(model.t("windowSwitcherNoMergeApps"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(mergeApps) { app in
                            HStack(spacing: 10) {
                                Image(nsImage: app.icon)
                                    .resizable()
                                    .frame(width: 24, height: 24)
                                Text(app.name).lineLimit(1)
                                Spacer()
                                if !app.isRunning {
                                    Text(model.t("windowSwitcherNotRunning"))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Button {
                                    windowSwitcher.setMergeApplication(app.id, enabled: false)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .help(model.t("windowSwitcherRemove"))
                            }
                        }
                    }

                    Divider()

                    Menu {
                        ForEach(runningApps, id: \.processIdentifier) { app in
                            if let identifier = app.bundleIdentifier {
                                Button(app.localizedName ?? identifier) {
                                    windowSwitcher.setMergeApplication(identifier, enabled: true)
                                }
                            }
                        }
                    } label: {
                        Label(model.t("windowSwitcherAddMergeApp"), systemImage: "plus")
                    }
                    .disabled(runningApps.isEmpty)
                }

                SettingsCard {
                    if let denial = windowSwitcher.eventTapDenial {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(
                                denial == .systemDenied
                                    ? model.t("eventTapDeniedSystemTitle")
                                    : model.t("eventTapDeniedMissingTitle"),
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .foregroundStyle(.orange)
                            Text(
                                denial == .systemDenied
                                    ? model.t(windowSwitcher.hasRegisteredShortcut
                                        ? "windowSwitcherTapUnavailableHint"
                                        : "windowSwitcherEventTapDeniedSystemDetail")
                                    : model.t("eventTapDeniedMissingDetail")
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            HStack {
                                Button(model.t("eventTapRetry")) { windowSwitcher.retryEventTap() }
                                Button(model.t("openAccessibilitySettings")) {
                                    windowSwitcher.openAccessibilitySettings()
                                }
                                if !windowSwitcher.hasAccessibilityPermission {
                                    Button(model.t("windowSwitcherGrantAccessibility")) {
                                        windowSwitcher.requestAccessibility()
                                    }
                                }
                            }
                        }
                    } else {
                        Label(model.t("windowSwitcherAccessibilityReady"), systemImage: "checkmark.shield.fill")
                            .foregroundStyle(.green)
                    }

                    if windowSwitcher.isShortcutBlockedBySecureInput {
                        Divider()
                        InlineWarningBox {
                            VStack(alignment: .leading, spacing: 5) {
                                Label(model.t("windowSwitcherSecureInputTitle"), systemImage: "keyboard.badge.exclamationmark")
                                    .font(.headline)
                                Text(model.t("windowSwitcherSecureInputHint"))
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } else if windowSwitcher.isSecureInputActive, windowSwitcher.hasRegisteredShortcut {
                        Divider()
                        Text(model.t("windowSwitcherDirectShortcutHint"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Divider()

                    Button(model.t(windowSwitcher.isShortcutBlockedBySecureInput ? "windowSwitcherMouseSwitch" : "windowSwitcherTestNow")) {
                        windowSwitcher.showSwitcherNow()
                    }
                    .disabled(!windowSwitcher.settings.isEnabled || !windowSwitcher.hasAccessibilityPermission)
                }
            }
            .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 30)
        }
        .onAppear { windowSwitcher.refreshPermissionStatus() }
    }
}
