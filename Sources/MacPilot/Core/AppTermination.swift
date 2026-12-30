import AppKit
import ApplicationServices

/// Keep the request distinct from AppKit's decision. A sheet can swallow
/// terminate(_:) entirely, and saving a recording can veto it later.
@MainActor
enum AppTermination {
    enum Source: String {
        case statusMenu, softwareUpdate, versionSwitch, configurationRestore
        case accessibilityReset, screenCaptureReset, localNetworkRelaunch
    }

    private static var source: Source?

    static func request(_ reason: Source, terminate: () -> Void = { NSApp.terminate(nil) }) {
        let previous = source
        source = reason
        defer { source = previous }
        log("request source=\(reason.rawValue)")
        terminate()
    }

    static func log(_ message: String) {
        DiagnosticLog.write("AppTermination", "pid=\(getpid()) \(message)")
    }

    static func context(event: NSEvent?, appleEvent: NSAppleEventDescriptor?) -> String {
        if let source { return "source=\(source.rawValue)" }
        if let appleEvent, appleEvent.eventClass == kCoreEventClass, appleEvent.eventID == kAEQuitApplication {
            let reason: String
            switch appleEvent.paramDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue {
            case OSType(kAEShutDown): reason = "shutdown"
            case OSType(kAERestart): reason = "restart"
            case OSType(kAEReallyLogOut): reason = "logout"
            case OSType(kAEQuitAll): reason = "quitAll"
            default: reason = "unspecified"
            }
            let pid = appleEvent.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value
            return "source=appleEvent reason=\(reason) senderPID=\(pid.map(String.init) ?? "unknown")"
        }
        if let event, event.type == .keyDown, event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "q" {
            return "source=commandQ"
        }
        return "source=unknown"
    }

    static func menuAction(_ command: String) {
        // Only fixed command IDs. Menu titles can include private document names.
        let selected = MenuBarMenuSession.dispatchedCommand ?? "unavailable"
        let input: String
        switch NSApp.currentEvent?.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp: input = "mouse"
        case .keyDown, .keyUp: input = "keyboard"
        default: input = "unknown"
        }
        log("menu selected=\(selected) action=\(command) event=\(input)")
    }
}
