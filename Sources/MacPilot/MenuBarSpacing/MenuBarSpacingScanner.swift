import AppKit
import ApplicationServices

struct MenuBarSpacingItem: Sendable, Identifiable {
    let pid: pid_t
    let bundleID: String
    let name: String
    let frame: CGRect
    let hosted: Bool
    var collapsed = false
    var ordinal = 0

    var id: String { "\(pid):\(ordinal)" }
    var editable: Bool { SystemMenuBarSpacingPreferences.allows(bundleID) }
}

enum MenuBarSpacingScanner {
    // A hosted group describes an allocated slot. An app's AX button can be
    // narrower and offset by half a point, but has the same centre.
    static func ordered(_ input: [MenuBarSpacingItem], display: CGRect) -> [MenuBarSpacingItem] {
        let visible = input.filter {
            let f = $0.frame
            return f.width > 0 && f.height > 0 && f.height <= 80
                && display.contains(CGPoint(x: f.midX, y: f.midY))
                && f.minY < display.minY + 40
        }
        // Match each app button to at most one hosted slot. Multiple real
        // icons, even from the same app, can share a collapsed position.
        let slots = visible.filter(\.hosted)
        var unmatched = slots
        var items = slots
        for button in visible where !button.hosted {
            if let match = unmatched.firstIndex(where: {
                $0.pid == button.pid && abs($0.frame.midX - button.frame.midX) <= 1
            }) {
                unmatched.remove(at: match)
            } else {
                items.append(button)
            }
        }
        items.sort { $0.frame.midX < $1.frame.midX }
        let edges = Dictionary(grouping: items, by: { $0.frame.maxX.rounded() })
        var counts: [pid_t: Int] = [:]
        for index in items.indices {
            let item = items[index]
            items[index].ordinal = counts[item.pid, default: 0]
            counts[item.pid, default: 0] += 1
            items[index].collapsed = (edges[item.frame.maxX.rounded()]?.count ?? 0) > 1
        }
        return items
    }

    static func scan() async -> [MenuBarSpacingItem]? {
        let work = Task.detached(priority: .userInitiated) { readItems() }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    private static func readItems() -> [MenuBarSpacingItem]? {
        guard AXIsProcessTrusted() else { return nil }
        let display = CGDisplayBounds(CGMainDisplayID())
        let agentID = "com.apple.MenuBarAgent"
        var items: [MenuBarSpacingItem] = []

        // macOS 27 hosts menu extras in MenuBarAgent. Earlier versions expose
        // them on the owning application. Some builds expose both views.
        for agent in NSRunningApplication.runningApplications(withBundleIdentifier: agentID) {
            let root = AXUIElementCreateApplication(agent.processIdentifier)
            for window in elements(root, kAXWindowsAttribute) {
                for group in elements(window, kAXChildrenAttribute) {
                    guard !Task.isCancelled else { return [] }
                    guard let bounds = frame(group) else { continue }
                    var pid = owner(group)
                    if pid == agent.processIdentifier || pid <= 0 {
                        let owners = Set(elements(group, kAXChildrenAttribute).map(owner))
                            .filter { $0 != agent.processIdentifier && $0 > 0 }
                        if owners.count == 1, let child = owners.first { pid = child }
                    }
                    guard let app = NSRunningApplication(processIdentifier: pid) else { continue }
                    items.append(item(app, group, bounds, hosted: true))
                }
            }
        }

        for app in NSWorkspace.shared.runningApplications {
            guard !Task.isCancelled else { return [] }
            guard !app.isTerminated, app.bundleIdentifier != agentID,
                  app.activationPolicy != .prohibited || app.bundleIdentifier == "com.apple.controlcenter"
                    || app.bundleIdentifier == "com.apple.systemuiserver" else { continue }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            guard let extras = attribute(root, kAXExtrasMenuBarAttribute),
                  CFGetTypeID(extras) == AXUIElementGetTypeID() else { continue }
            for child in elements(extras as! AXUIElement, kAXChildrenAttribute) {
                guard !Task.isCancelled else { return [] }
                guard let bounds = frame(child) else { continue }
                items.append(item(app, child, bounds, hosted: false))
            }
        }
        return AXIsProcessTrusted() ? ordered(items, display: display) : nil
    }

    private static func item(_ app: NSRunningApplication, _ element: AXUIElement,
                             _ frame: CGRect, hosted: Bool) -> MenuBarSpacingItem {
        let id = app.bundleIdentifier ?? ""
        let system = id.hasPrefix("com.apple.")
        let label = system ? attribute(element, kAXDescriptionAttribute) as? String : nil
        let name = label.flatMap { $0.isEmpty ? nil : $0 } ?? app.localizedName ?? id
        return MenuBarSpacingItem(pid: app.processIdentifier, bundleID: id, name: name,
                                  frame: frame, hosted: hosted)
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        guard !Task.isCancelled else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.08)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
        return value
    }

    private static func elements(_ node: AXUIElement, _ key: String) -> [AXUIElement] {
        attribute(node, key) as? [AXUIElement] ?? []
    }

    private static func owner(_ element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : 0
    }

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard let position = attribute(element, kAXPositionAttribute),
              let dimensions = attribute(element, kAXSizeAttribute),
              CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(dimensions) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(dimensions as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
