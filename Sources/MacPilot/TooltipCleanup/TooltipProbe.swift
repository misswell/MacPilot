import AppKit
import ApplicationServices

struct TooltipWindow: Equatable, Sendable {
    let pid: pid_t
    let id: CGWindowID
    let frame: CGRect

    // WindowServer and AX use global, top-left coordinates, including negative
    // origins. The observed native help bubble level is popup menu + 2.
    static let level = Int(CGWindowLevelForKey(.popUpMenuWindow)) + 2

    static func parse(_ info: [String: Any], displays: [CGRect]) -> Self? {
        guard info[kCGWindowLayer as String] as? Int == level,
              let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid > 0,
              let id = info[kCGWindowNumber as String] as? CGWindowID, id != 0,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds),
              (12...720).contains(frame.width), (14...160).contains(frame.height),
              displays.contains(where: { $0.contains(frame) && frame.minY - $0.minY > 96 })
        else { return nil }
        return Self(pid: pid, id: id, frame: frame)
    }

    var safeToMove: Bool {
        guard !Task.isCancelled, NSEvent.pressedMouseButtons == 0,
              let point = CGEvent(source: nil)?.location, away(from: point) else { return false }
        return [CGEventType.mouseMoved, .scrollWheel, .leftMouseUp, .rightMouseUp, .otherMouseUp]
            .allSatisfy { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) > 1 }
    }

    func allowsRefresh(cursor: CGPoint, displays: [CGRect], frontPID: pid_t?, buttons: Int) -> Bool {
        guard let frontPID, frontPID > 0, frontPID != pid, buttons == 0 else { return false }
        return displays.contains { $0.contains(cursor) && cursor.y - $0.minY > 48 }
    }

    // A blank part of the desktop has no normal window underneath. Only an
    // already verified recurring tag may cross that gap without a new lock.
    func allowsRefresh(cursor: CGPoint, displays: [CGRect], frontPID: pid_t?, buttons: Int,
                       pointerOwner: pid_t?, tracking: Bool) -> Bool {
        guard pointerOwner != pid, tracking || pointerOwner != nil else { return false }
        return allowsRefresh(cursor: cursor, displays: displays, frontPID: frontPID, buttons: buttons)
    }

    func away(from cursor: CGPoint) -> Bool {
        !frame.insetBy(dx: -100, dy: -100).contains(cursor)
    }
}

struct TooltipTracker {
    private struct Observation {
        var window: TooltipWindow
        var since: TimeInterval
        var attempts = 0
        var lastAttempt: TimeInterval?
        var refreshStart: TimeInterval
        var anchors = 0
        var resizes = 0
        var relocations = 0
        var refreshing = false

        mutating func update(_ current: TooltipWindow, cursor: CGPoint, now: TimeInterval, foreground: Bool) {
            // A live status item can repaint the same help tag at a new location
            // every second. Require pointer alignment and changing text width.
            if foreground || now - refreshStart > 14 || abs(window.frame.height - current.frame.height) > 3 {
                refreshStart = now
                anchors = 0
                resizes = 0
                relocations = 0
            }
            let rect = current.frame
            if abs(rect.minX - cursor.x) <= 12 && (10...32).contains(rect.minY - cursor.y) {
                anchors += 1
            }
            if rect.width != window.frame.width { resizes += 1 }
            if hypot(rect.minX - window.frame.minX, rect.minY - window.frame.minY) >= 80 {
                relocations += 1
            }
            // During continuous pointer motion a once-per-second update can lag
            // behind the current pointer. Require several large moves in that case.
            refreshing = now - refreshStart >= 8 && resizes >= 3
                && (anchors >= 3 || (anchors >= 1 && relocations >= 3))
            if current != window || !current.away(from: cursor) { since = now }
            window = current
        }
    }

    private var observations: [CGWindowID: Observation] = [:]
    private var lastSample: TimeInterval?

    mutating func sample(_ windows: [TooltipWindow], cursor: CGPoint, now: TimeInterval, frontPID: pid_t? = nil) -> [TooltipWindow] {
        if let lastSample, !(0...6).contains(now - lastSample) { observations.removeAll() }
        lastSample = now
        var next: [CGWindowID: Observation] = [:]
        var ready: [TooltipWindow] = []
        for window in windows {
            var entry = observations[window.id].flatMap { $0.window.pid == window.pid ? $0 : nil }
                ?? Observation(window: window, since: now, refreshStart: now)
            entry.update(window, cursor: cursor, now: now, foreground: frontPID == window.pid)
            next[window.id] = entry
            if entry.attempts < 2, entry.refreshing || now - entry.since >= 10,
               now - (entry.lastAttempt ?? -.infinity) >= 20 {
                ready.append(window)
            }
        }
        observations = next
        return ready
    }

    func isRefreshing(_ window: TooltipWindow) -> Bool {
        observations[window.id]?.refreshing == true && observations[window.id]?.window == window
    }

    mutating func attempted(_ window: TooltipWindow) {
        observations[window.id]?.attempts += 1
        observations[window.id]?.lastAttempt = lastSample
    }
}

enum TooltipRefreshState: Equatable {
    case ended, outside, protected, visible(TooltipWindow)
}

enum TooltipProbe {
    struct Snapshot: Sendable {
        let candidates: [TooltipWindow]
        let visibleIDs: Set<CGWindowID>
        let displays: [CGRect]
        let pointerOwner: pid_t?
    }

    // While tracking a verified repaint, query only that window number.
    static func refreshState(_ original: TooltipWindow, displays: [CGRect]) async -> TooltipRefreshState {
        guard !Task.isCancelled,
              let row = (CGWindowListCopyWindowInfo(.optionIncludingWindow, original.id) as? [[String: Any]])?.first,
              row[kCGWindowNumber as String] as? CGWindowID == original.id,
              row[kCGWindowOwnerPID as String] as? pid_t == original.pid,
              row[kCGWindowLayer as String] as? Int == TooltipWindow.level,
              row[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { return .ended }
        guard displays.contains(where: { $0.intersects(frame) }) else { return .outside }
        guard abs(frame.height - original.frame.height) <= 3 else { return .ended }
        guard let live = TooltipWindow.parse(row, displays: displays) else { return .protected }
        return .visible(live)
    }

    static func snapshot() async -> Snapshot? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(32, &ids, &count) == .success, count > 0, count < 32,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]], !rows.isEmpty
        else { return nil }
        let displays = ids.prefix(Int(count)).map(CGDisplayBounds)
        // WindowServer may continue reporting an off-display help tag as
        // on-screen. Check its actual intersection with the current displays.
        var visible: Set<CGWindowID> = []
        var candidates: [TooltipWindow] = []
        for row in rows where row[kCGWindowLayer as String] as? Int == TooltipWindow.level {
            guard let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds),
                  displays.contains(where: { $0.intersects(frame) }) else { continue }
            visible.insert(id)
            if let window = TooltipWindow.parse(row, displays: displays) { candidates.append(window) }
        }
        // Use the existing front-to-back geometry, never ask the application
        // under the pointer for its accessibility tree or text.
        var pointerOwner: pid_t?
        if !candidates.isEmpty, let point = CGEvent(source: nil)?.location {
            for row in rows {
                guard let layer = row[kCGWindowLayer as String] as? Int,
                      layer >= 0, layer < Int(CGWindowLevelForKey(.dockWindow)),
                      let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                      CGRect(dictionaryRepresentation: bounds)?.contains(point) == true else { continue }
                pointerOwner = row[kCGWindowOwnerPID as String] as? pid_t
                break
            }
        }
        return Snapshot(candidates: candidates, visibleIDs: visible, displays: displays, pointerOwner: pointerOwner)
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        guard !Task.isCancelled else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var rect = CGRect.zero
        if let value = attribute(element, "AXFrame"), CFGetTypeID(value) == AXValueGetTypeID(),
           AXValueGetValue(value as! AXValue, .cgRect, &rect) { return rect }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard let p = attribute(element, kAXPositionAttribute), let s = attribute(element, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    static func destination(for frame: CGRect, displays: [CGRect]) -> CGPoint? {
        guard let left = displays.map(\.minX).min() else { return nil }
        return CGPoint(x: left - frame.width - 32, y: frame.minY)
    }

    static func matches(role: String?, frame: CGRect?, window: TooltipWindow) -> Bool {
        role == kAXHelpTagRole && frame == window.frame
    }

    // Stuck tags are mouse-transparent: AX hit testing can return a menu
    // bar or the underlying document. Only act on the owner's exact help tag.
    private static func safeForRefresh(_ window: TooltipWindow, live: Snapshot, tracking: Bool) -> Bool {
        guard !Task.isCancelled, let point = CGEvent(source: nil)?.location else { return false }
        return window.allowsRefresh(cursor: point, displays: live.displays,
                                    frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                    buttons: NSEvent.pressedMouseButtons,
                                    pointerOwner: live.pointerOwner, tracking: tracking)
    }

    enum Mode { case stationary, refreshing, tracking }

    static func clear(_ window: TooltipWindow, displays: [CGRect], mode: Mode) async -> Bool {
        let root = AXUIElementCreateApplication(window.pid)
        guard let elements = attribute(root, kAXWindowsAttribute) as? [AXUIElement],
              var target = destination(for: window.frame, displays: displays),
              let value = AXValueCreate(.cgPoint, &target) else { return false }
        for element in elements {
            var owner: pid_t = 0
            guard !Task.isCancelled else { return false }
            guard AXUIElementGetPid(element, &owner) == .success, owner == window.pid,
                  attribute(element, kAXRoleAttribute) as? String == kAXHelpTagRole,
                  frame(element) == window.frame else { continue }
            var writable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(element, kAXPositionAttribute as CFString, &writable) == .success,
                  writable.boolValue, let live = await snapshot(), live.displays == displays,
                  live.candidates.contains(window),
                  matches(role: attribute(element, kAXRoleAttribute) as? String,
                          frame: frame(element), window: window),
                  mode == .stationary ? window.safeToMove :
                    safeForRefresh(window, live: live, tracking: mode == .tracking),
                  !Task.isCancelled else { return false }
            return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
        }
        return false
    }
}
