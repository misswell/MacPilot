import Foundation

/// The launch policy used after an update replaces the running app bundle.
/// LaunchServices owns the initial launch independently of the exiting app.
/// Its registration can be stale, so only the installed path counts.
public enum UpdaterLaunchPlan {
    /// The target's helper also updates older apps whose shutdown can block
    /// on power-service XPC. The first minute is diagnostic, not permission
    /// to replace a live bundle or discard a verified update.
    public static func waitForParentExit(
        hasExited: () -> Bool,
        onSlowExit: () -> Void,
        uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    ) -> Bool {
        let start = uptime()
        var reportedSlowExit = false
        while true {
            let elapsed = uptime() - start
            if elapsed >= 15 * 60 { return false }
            if hasExited() { return true }
            if elapsed >= 60, !reportedSlowExit {
                reportedSlowExit = true
                onSlowExit()
            }
            pause(min(reportedSlowExit ? 1 : 0.1, 15 * 60 - elapsed))
        }
    }

    /// A second update or manual relaunch can happen while the old app exits.
    public struct Installation {
        private let application: URL
        private let identity: NSObjectProtocol

        public init(at application: URL) throws {
            self.application = application
            guard let id = try application.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else {
                throw CocoaError(.fileReadUnknown)
            }
            identity = id
        }

        public func canReplace(runningApplications: [URL]) throws -> Bool {
            let current = try Installation(at: URL(fileURLWithPath: application.path))
            let path = application.resolvingSymlinksInPath().path
            return identity.isEqual(current.identity) && !runningApplications.contains {
                $0.resolvingSymlinksInPath().path == path
            }
        }
    }

    public static func relaunch(
        isRunning: () -> Bool,
        openBundle: () throws -> Void,
        startExecutable: () throws -> Void,
        pause: () -> Void
    ) throws {
        func survivesStartup() -> Bool {
            for _ in 0..<5 {
                pause()
                if !isRunning() { return false }
            }
            return true
        }
        if isRunning() { return }
        do {
            try openBundle()
            for _ in 0..<30 {
                pause()
                if isRunning(), survivesStartup() { return }
            }
        } catch {
            // A failed request can race with a separate launch of the same app.
            pause()
        }
        if isRunning(), survivesStartup() { return }
        try startExecutable()
    }

    public static func shouldRelaunchAfterFailedUpdate(
        destinationExists: Bool,
        applicationRollbackFailed: Bool
    ) -> Bool {
        destinationExists && !applicationRollbackFailed
    }

    public static func directExecutableURL(
        for application: URL,
        executableName: String = "MacPilot"
    ) -> URL {
        application
            .appendingPathComponent("Contents/MacOS", isDirectory: true)
            .appendingPathComponent(executableName, isDirectory: false)
    }
}
