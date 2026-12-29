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

    func away(from cursor: CGPoint) -> Bool {
        !frame.insetBy(dx: -100, dy: -100).contains(cursor)
    }
}

struct TooltipTracker {
    private struct Observation {
        let window: TooltipWindow
        var since: TimeInterval
        var attempts = 0
        var lastAttempt: TimeInterval?
    }

    private var observations: [CGWindowID: Observation] = [:]
    private var lastSample: TimeInterval?

    mutating func sample(_ windows: [TooltipWindow], cursor: CGPoint, now: TimeInterval) -> [TooltipWindow] {
        if let lastSample, !(0...6).contains(now - lastSample) { observations.removeAll() }
        lastSample = now
        var next: [CGWindowID: Observation] = [:]
        var ready: [TooltipWindow] = []
        for window in windows {
            var entry = observations[window.id] ?? Observation(window: window, since: now)
            if entry.window != window { entry = Observation(window: window, since: now) }
            if !window.away(from: cursor) {
                entry.since = now
                next[window.id] = entry
                continue
            }
            next[window.id] = entry
            if entry.attempts < 2, now - entry.since >= 10, now - (entry.lastAttempt ?? -.infinity) >= 20 {
                ready.append(window)
            }
        }
        observations = next
        return ready
    }

    mutating func attempted(_ window: TooltipWindow) {
        observations[window.id]?.attempts += 1
        observations[window.id]?.lastAttempt = lastSample
    }
}

enum TooltipProbe {
    struct Snapshot: Sendable {
        let candidates: [TooltipWindow]
        let visibleIDs: Set<CGWindowID>
        let displays: [CGRect]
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
        return Snapshot(candidates: candidates, visibleIDs: visible, displays: displays)
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        guard !Task.isCancelled else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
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
    static func clear(_ window: TooltipWindow, displays: [CGRect]) async -> Bool {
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
                  window.safeToMove else { return false }
            return AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, value) == .success
        }
        return false
    }
}
