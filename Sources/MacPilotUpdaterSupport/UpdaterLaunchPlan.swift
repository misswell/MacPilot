import Foundation

/// The launch policy used after an update replaces the running app bundle.
/// LaunchServices owns the initial launch independently of the exiting app.
/// Its registration can be stale, so only the installed path counts.
public enum UpdaterLaunchPlan {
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
