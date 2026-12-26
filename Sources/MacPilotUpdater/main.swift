import AppKit
import Darwin
import Foundation
import MacPilotUpdaterSupport

private enum UpdaterError: LocalizedError {
    case invalidArguments
    case parentDidNotExit
    case destinationChanged
    case executableMissing(URL)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments: "Invalid updater arguments."
        case .parentDidNotExit: "MacPilot did not exit before the update timeout."
        case .destinationChanged: "MacPilot was replaced or reopened while waiting for the previous process to exit."
        case .executableMissing(let url): "MacPilot executable is missing or not executable at \(url.path)."
        case .launchFailed(let detail): "Could not relaunch MacPilot (\(detail))."
        }
    }
}

private struct UpdaterArguments {
    let parentPID: pid_t
    let sourceApplication: URL
    let destinationApplication: URL
    let stagingDirectory: URL
    let helperDirectory: URL
    let logURL: URL
    /// Optional path where this updater records the kept rollback bundle. When
    /// present, the previous app is preserved until the relaunched version
    /// proves it runs (it deletes the backup via the token on next launch).
    let successTokenURL: URL?

    init() throws {
        let values = CommandLine.arguments
        guard values.count == 7 || values.count == 8, let parentPID = pid_t(values[1]), parentPID > 0 else {
            throw UpdaterError.invalidArguments
        }
        self.parentPID = parentPID
        sourceApplication = URL(fileURLWithPath: values[2])
        destinationApplication = URL(fileURLWithPath: values[3])
        stagingDirectory = URL(fileURLWithPath: values[4])
        helperDirectory = URL(fileURLWithPath: values[5])
        logURL = URL(fileURLWithPath: values[6])
        successTokenURL = values.count == 8 ? URL(fileURLWithPath: values[7]) : nil
    }
}

private func appendLog(_ message: String, to url: URL) {
    let line = "[\(ISO8601DateFormatter().string(from: Date()))] \(message)\n"
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: url.path) {
        try? Data(line.utf8).write(to: url, options: .atomic)
        return
    }
    guard let handle = try? FileHandle(forWritingTo: url) else { return }
    defer { try? handle.close() }
    _ = try? handle.seekToEnd()
    try? handle.write(contentsOf: Data(line.utf8))
}

private func checkDestination(_ installation: UpdaterLaunchPlan.Installation, parentPID: pid_t) throws {
    let running = ["com.misswell.macpilot", "com.misswell.octopilot"]
        .flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        .compactMap { app -> URL? in
            guard !app.isTerminated, app.processIdentifier != parentPID else { return nil }
            return app.bundleURL
        }
    guard try installation.canReplace(runningApplications: running) else { throw UpdaterError.destinationChanged }
}

private func waitForParent(_ arguments: UpdaterArguments) throws {
    let pid = arguments.parentPID
    let exited = UpdaterLaunchPlan.waitForParentExit(
        hasExited: { kill(pid, 0) == -1 && errno == ESRCH },
        onSlowExit: {
            appendLog("Still waiting for parent pid=\(pid) after 60s; keeping the staged update", to: arguments.logURL)
        }
    )
    guard exited else { throw UpdaterError.parentDidNotExit }
    appendLog("Confirmed parent exit pid=\(pid)", to: arguments.logURL)
}

private func launch(_ application: URL, logURL: URL) throws {
    guard let bundle = Bundle(url: application),
          let identifier = bundle.bundleIdentifier,
          let executableName = bundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String,
          !executableName.isEmpty else {
        let executableURL = UpdaterLaunchPlan.directExecutableURL(for: application)
        throw UpdaterError.executableMissing(executableURL)
    }

    let executableURL = UpdaterLaunchPlan.directExecutableURL(
        for: application,
        executableName: executableName
    )
    guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
        throw UpdaterError.executableMissing(executableURL)
    }

    let target = executableURL.resolvingSymlinksInPath().path
    func runningAtDestination() -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains {
            !$0.isTerminated && $0.executableURL?.resolvingSymlinksInPath().path == target
        }
    }

    appendLog("Requesting relaunch at \(application.path) through LaunchServices", to: logURL)
    try UpdaterLaunchPlan.relaunch(
        isRunning: runningAtDestination,
        openBundle: {
            let request = Process()
            request.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            request.arguments = [application.path]
            request.standardInput = FileHandle.nullDevice
            request.standardOutput = FileHandle.nullDevice
            request.standardError = FileHandle.nullDevice
            do {
                try request.run()
                let deadline = ContinuousClock.now + .seconds(15)
                while request.isRunning && ContinuousClock.now < deadline {
                    if runningAtDestination() { return }
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                }
                if request.isRunning {
                    request.terminate()
                    throw UpdaterError.launchFailed("open timed out")
                }
                guard request.terminationStatus == 0 else {
                    throw UpdaterError.launchFailed("open exited with status \(request.terminationStatus)")
                }
            } catch {
                appendLog("LaunchServices request failed: \(error.localizedDescription)", to: logURL)
                throw error
            }
        },
        startExecutable: {
            appendLog("Target not running after open; trying \(executableURL.path) directly", to: logURL)
            let process = Process()
            process.executableURL = executableURL
            process.currentDirectoryURL = application.deletingLastPathComponent()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                throw UpdaterError.launchFailed(error.localizedDescription)
            }
            // A successful spawn can still be killed during signature validation.
            Thread.sleep(forTimeInterval: 0.5)
            guard process.isRunning || runningAtDestination() else {
                throw UpdaterError.launchFailed("early exit, status \(process.terminationStatus)")
            }
        },
        pause: { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1)) }
    )
    appendLog("Relaunch observed at \(executableURL.path)", to: logURL)
}

private func runPlugInKit(arguments: [String]) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    process.waitUntilExit()

    let output = String(
        decoding: pipe.fileHandleForReading.readDataToEndOfFile(),
        as: UTF8.self
    )
    guard process.terminationStatus == 0 else {
        throw NSError(
            domain: "MacPilotUpdater.PlugInKit",
            code: Int(process.terminationStatus),
            userInfo: [NSLocalizedDescriptionKey: output.trimmingCharacters(in: .whitespacesAndNewlines)]
        )
    }
    return output
}

private func refreshFinderSyncRegistration(
    at applicationURL: URL,
    logURL: URL
) throws {
    let inventory = try runPlugInKit(
        arguments: FinderSyncRegistration.queryArguments(includeAllVersions: true)
    )
    try FinderSyncRegistration.refreshRegistrations(
        at: applicationURL,
        registeredExtensionPaths: FinderSyncRegistration.registeredExtensionPaths(in: inventory),
        execute: { _ = try runPlugInKit(arguments: $0) },
        query: { try runPlugInKit(arguments: $0) }
    )
    appendLog("FinderSync registration refreshed", to: logURL)
}

private func install(_ arguments: UpdaterArguments) throws {
    appendLog(
        "Update requested: source=\(arguments.sourceApplication.path) destination=\(arguments.destinationApplication.path)",
        to: arguments.logURL
    )
    let installation = try UpdaterLaunchPlan.Installation(at: arguments.destinationApplication)
    try waitForParent(arguments)
    try checkDestination(installation, parentPID: arguments.parentPID)

    let fileManager = FileManager.default
    let parent = arguments.destinationApplication.deletingLastPathComponent()
    let token = UUID().uuidString
    let incoming = parent.appendingPathComponent(".MacPilot-update-\(token).app")
    let backupName = ".MacPilot-backup-\(token).app"
    let backup = parent.appendingPathComponent(backupName)
    let journal = try FinderSyncRecoveryJournal.standard.scoped(to: arguments.destinationApplication)
    var applicationRollbackFailed = false

    do {
        try FinderSyncRegistration.withSuspendedElection(
            applicationURL: arguments.destinationApplication,
            journal: journal,
            execute: { command in
                _ = try runPlugInKit(arguments: command)
                appendLog("FinderSync election command succeeded: \(command.joined(separator: " "))", to: arguments.logURL)
            },
            query: { try runPlugInKit(arguments: $0) },
            restorationFailed: { error in
                appendLog("FinderSync election restoration failed: \(error.localizedDescription)", to: arguments.logURL)
            },
            operation: {
                do {
                    try fileManager.copyItem(at: arguments.sourceApplication, to: incoming)
                    try checkDestination(installation, parentPID: arguments.parentPID)
                    _ = try fileManager.replaceItemAt(
                        arguments.destinationApplication,
                        withItemAt: incoming,
                        backupItemName: backupName,
                        options: .withoutDeletingBackupItem
                    )
                    appendLog("Application bundle replaced; refreshing FinderSync registration", to: arguments.logURL)
                    try refreshFinderSyncRegistration(
                        at: arguments.destinationApplication,
                        logURL: arguments.logURL
                    )
                } catch {
                    let installationError = error
                    try? fileManager.removeItem(at: incoming)
                    if fileManager.fileExists(atPath: backup.path) {
                        do {
                            if fileManager.fileExists(atPath: arguments.destinationApplication.path) {
                                _ = try fileManager.replaceItemAt(
                                    arguments.destinationApplication,
                                    withItemAt: backup
                                )
                            } else {
                                try fileManager.moveItem(at: backup, to: arguments.destinationApplication)
                            }
                        } catch {
                            applicationRollbackFailed = true
                            appendLog("Application update rollback failed: \(error.localizedDescription)", to: arguments.logURL)
                            throw error
                        }
                        do {
                            try refreshFinderSyncRegistration(
                                at: arguments.destinationApplication,
                                logURL: arguments.logURL
                            )
                        } catch {
                            appendLog("FinderSync rollback registration failed: \(error.localizedDescription)", to: arguments.logURL)
                        }
                    }
                    throw installationError
                }
            }
        )
    } catch {
        appendLog("Update failed: \(error.localizedDescription)", to: arguments.logURL)
        if case UpdaterError.destinationChanged = error { throw error }
        let recoveryPending = fileManager.fileExists(atPath: journal.fileURL.path)
        if UpdaterLaunchPlan.shouldRelaunchAfterFailedUpdate(
            destinationExists: fileManager.fileExists(atPath: arguments.destinationApplication.path),
            applicationRollbackFailed: applicationRollbackFailed
        ) {
            if recoveryPending {
                appendLog(
                    "Launching MacPilot with pending FinderSync recovery; extension restoration remains unconfirmed.",
                    to: arguments.logURL
                )
            }
            do {
                try launch(arguments.destinationApplication, logURL: arguments.logURL)
            } catch {
                appendLog("Could not relaunch after update failure: \(error.localizedDescription)", to: arguments.logURL)
            }
        }
        throw error
    }

    // The app can finish initialization while we are observing its launch.
    // Publish the backup record before it scans for successful updates.
    if let successTokenURL = arguments.successTokenURL,
       let source = Bundle(url: arguments.sourceApplication),
       let version = (source.object(forInfoDictionaryKey: "MacPilotVersion") as? String)
            ?? (source.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) {
        UpdateSuccessToken.write(
            to: UpdateSuccessToken.launching(successTokenURL),
            backupPath: backup.path,
            targetVersion: version
        )
    }

    do {
        try launch(arguments.destinationApplication, logURL: arguments.logURL)
    } catch {
        let launchError = error
        appendLog("Relaunch failed: \(error.localizedDescription)", to: arguments.logURL)
        if let file = arguments.successTokenURL {
            for token in [UpdateSuccessToken.launching(file), UpdateSuccessToken.initialized(file)]
                where UpdateSuccessToken.read(from: token)?.backupPath == backup.path {
                try? fileManager.removeItem(at: token)
            }
        }
        guard fileManager.fileExists(atPath: backup.path) else { throw launchError }

        try FinderSyncRegistration.withSuspendedElection(
            applicationURL: arguments.destinationApplication,
            journal: journal,
            execute: { _ = try runPlugInKit(arguments: $0) },
            query: { try runPlugInKit(arguments: $0) },
            restorationFailed: { error in
                appendLog("FinderSync rollback restoration failed: \(error.localizedDescription)", to: arguments.logURL)
            },
            operation: {
                if fileManager.fileExists(atPath: arguments.destinationApplication.path) {
                    _ = try fileManager.replaceItemAt(
                        arguments.destinationApplication,
                        withItemAt: backup
                    )
                } else {
                    try fileManager.moveItem(at: backup, to: arguments.destinationApplication)
                }
                try refreshFinderSyncRegistration(
                    at: arguments.destinationApplication,
                    logURL: arguments.logURL
                )
            }
        )
        try launch(arguments.destinationApplication, logURL: arguments.logURL)
        throw launchError
    }

    if let file = arguments.successTokenURL {
        do { try UpdateSuccessToken.confirmLaunch(file, backup: backup) }
        catch { appendLog("Rollback record retained: \(error.localizedDescription)", to: arguments.logURL) }
    } else {
        try? fileManager.removeItem(at: backup)
    }
    appendLog("Update installed at \(arguments.destinationApplication.path)", to: arguments.logURL)
}

do {
    // Metadata repair only: no application replacement, relaunch, PlugInKit
    // election or permission changes. Useful for older installed helpers that
    // still read the shared legacy marker before the fixed version is installed.
    if CommandLine.arguments.count == 3,
       CommandLine.arguments[1] == "--migrate-findersync-journal" {
        let application = URL(fileURLWithPath: CommandLine.arguments[2])
        guard let identifier = Bundle(url: application)?.bundleIdentifier,
              ["com.misswell.macpilot", "com.misswell.octopilot"].contains(identifier) else {
            throw UpdaterError.invalidArguments
        }
        let journal = try FinderSyncRecoveryJournal.standard.scoped(to: application)
        try journal.withExclusiveLock { _ = try $0.readIntent() }
        print("FinderSync recovery records migrated without changing application or extension state.")
        exit(0)
    }
    let arguments = try UpdaterArguments()
    defer {
        try? FileManager.default.removeItem(at: arguments.stagingDirectory)
        try? FileManager.default.removeItem(at: arguments.helperDirectory)
    }
    try install(arguments)
} catch {
    let fallbackLog = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/MacPilot/update.log")
    appendLog("Updater terminated: \(error.localizedDescription)", to: fallbackLog)
    exit(1)
}
