// MacPilot Recovery — minimal standalone helper for downgrade test sessions.
//
// It exists for exactly one situation: a version switch landed on a MacPilot
// release that predates the Version Manager, so the running app cannot restore
// anything by itself. The helper is copied next to the snapshots before a
// switch and offers the way back:
//   * restore the pre-downgrade MacPilot.app (from the verified local ZIP),
//   * also restore the pre-downgrade configuration snapshot,
//   * reveal the snapshot directory in Finder.
//
// App replacement itself is delegated to MacPilotUpdater (there is exactly one
// replacement implementation); this helper only verifies the recovery archive
// and restores configuration files while every MacPilot process is quit.

import AppKit
import CryptoKit
import Foundation
import MacPilotUpdaterSupport
import MacPilotRightClickKit

private let knownBundleIdentifiers = ["com.misswell.macpilot", "com.misswell.octopilot"]
private let developerTeamIdentifier = "U8U443D7ZL"
private let configurationDirectoryName = "MacPilot"
// Key for the button→handler association. Static raw bytes, never mutated.
private nonisolated(unsafe) var associatedActionKey: UInt8 = 0

private enum RecoveryError: LocalizedError {
    case snapshotMissing
    case recoveryArchiveMissing
    case recoveryArchiveInvalid
    case applicationInvalid
    case restoreFailed(String)

    var errorDescription: String? {
        switch self {
        case .snapshotMissing: "No downgrade snapshot was found."
        case .recoveryArchiveMissing: "The local recovery archive is missing."
        case .recoveryArchiveInvalid: "The local recovery archive failed verification."
        case .applicationInvalid: "The recovered application failed verification."
        case .restoreFailed(let detail): detail
        }
    }
}

private struct SnapshotManifest: Decodable, Sendable {
    struct Entry: Decodable, Sendable {
        let relativePath: String
        let sha256: String
    }

    let schemaVersion: Int
    let sourceAppVersion: String
    let targetAppVersion: String
    let status: String
    let files: [Entry]
    let includesPreferences: Bool
    let appRecovery: RecoveryHandoff.Archive
    let createdAt: Date
    var directory = URL(fileURLWithPath: "/")

    enum CodingKeys: CodingKey {
        case schemaVersion, sourceAppVersion, targetAppVersion, status, files, includesPreferences, appRecovery, createdAt
    }
}

private func configurationDirectory() -> URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent(configurationDirectoryName, isDirectory: true)
}

private func versionManagerDirectory() -> URL {
    configurationDirectory().appendingPathComponent("VersionManager", isDirectory: true)
}

private func sha256(of url: URL) -> String? {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
    defer { try? handle.close() }
    var hasher = SHA256()
    do {
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
    } catch { return nil }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

private func run(_ executable: String, arguments: [String]) throws -> String {
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = pipe
    process.standardError = pipe
    try process.run()
    let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw RecoveryError.restoreFailed("\(URL(fileURLWithPath: executable).lastPathComponent) exited \(process.terminationStatus)")
    }
    return output
}

private func loadLatestSnapshot() -> SnapshotManifest? {
    let snapshots = versionManagerDirectory().appendingPathComponent("snapshots", isDirectory: true)
    let contents = (try? FileManager.default.contentsOfDirectory(
        at: snapshots, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey]
    )) ?? []
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    let manifests: [SnapshotManifest] = contents.compactMap { directory in
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("manifest.json")),
              var manifest = try? decoder.decode(SnapshotManifest.self, from: data),
              manifest.schemaVersion == 1,
              manifest.status == "downgradeActive" || manifest.status == "ready" else { return nil }
        manifest.directory = directory
        return manifest
    }
    let active = manifests.filter { $0.status == "downgradeActive" }
    return (active.isEmpty ? manifests : active).max { $0.createdAt < $1.createdAt }
}

private func installedApplicationURL() -> URL {
    let applications = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)[0]
    let names = ["MacPilot.app", "OctoPilot.app"]
    return names.map { applications.appendingPathComponent($0) }
        .first { FileManager.default.fileExists(atPath: $0.path) }
        ?? applications.appendingPathComponent("MacPilot.app")
}

private func terminateRunningMacPilot() throws {
    func runningApps() -> [NSRunningApplication] {
        knownBundleIdentifiers.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
            .filter { !$0.isTerminated }
    }
    for app in runningApps() { app.terminate() }
    for _ in 0..<100 {
        if runningApps().isEmpty { return }
        usleep(100_000)
    }
    guard runningApps().isEmpty else {
        throw RecoveryError.restoreFailed("Quit MacPilot before restoring.")
    }
}

/// Restores the snapshot's captured files. Runs only after MacPilot has quit.
private func restoreConfigurationFiles(_ manifest: SnapshotManifest) throws {
    let staging = versionManagerDirectory()
        .appendingPathComponent("restore-staging-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: staging) }

    for entry in manifest.files {
        let source = manifest.directory.resolvingSymlinksInPath().appendingPathComponent(entry.relativePath)
        guard RecoveryHandoff.destination(for: entry.relativePath) != nil ||
                ["preferences.plist", "merged-config.json"].contains(entry.relativePath),
              source.resolvingSymlinksInPath().path == source.standardizedFileURL.path else {
            throw RecoveryError.recoveryArchiveInvalid
        }
        let staged = staging.appendingPathComponent(entry.relativePath)
        try FileManager.default.createDirectory(
            at: staged.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try FileManager.default.copyItem(at: source, to: staged)
        guard sha256(of: staged) == entry.sha256 else { throw RecoveryError.recoveryArchiveInvalid }
    }

    var preferences: [String: Any]?
    if manifest.includesPreferences {
        let data = try Data(contentsOf: staging.appendingPathComponent("preferences.plist"))
        guard let domain = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { throw RecoveryError.recoveryArchiveInvalid }
        preferences = domain.filter { !RecoveryHandoff.excludedPreferences.contains($0.key) }
    }

    let target = configurationDirectory()
    for entry in manifest.files {
        guard let name = RecoveryHandoff.destination(for: entry.relativePath) else { continue }
        let staged = staging.appendingPathComponent(entry.relativePath)
        let destination = target.appendingPathComponent(name)
        if name == "RightClick/RClickDatabase-v2.sqlite" {
            try SQLiteSnapshot.restore(from: staged, to: destination)
            continue
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".recovery-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: staged, to: temporary)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try FileManager.default.moveItem(at: temporary, to: destination)
        }
    }
    if let preferences {
        UserDefaults.standard.setPersistentDomain(preferences, forName: knownBundleIdentifiers[0])
        guard UserDefaults.standard.synchronize() else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// Validates the recovery archive, restores configuration while everything is
/// quit, then hands app replacement to MacPilotUpdater.
private func performRestore(snapshot: SnapshotManifest, withConfiguration: Bool) throws {
    let recoveryDirectory = versionManagerDirectory().appendingPathComponent("recovery", isDirectory: true)
    guard let recoveryArchive = snapshot.appRecovery.verifiedURL(
        in: recoveryDirectory, version: snapshot.sourceAppVersion, digest: sha256
    ) else { throw RecoveryError.recoveryArchiveInvalid }

    try RecoveryHandoff.stage { extraction, helperDirectory in
        try install(snapshot: snapshot, withConfiguration: withConfiguration,
                    recoveryArchive: recoveryArchive, extraction: extraction, helperDirectory: helperDirectory)
    }
}

private func install(snapshot: SnapshotManifest, withConfiguration: Bool, recoveryArchive: URL,
                     extraction: URL, helperDirectory: URL) throws {
    _ = try run("/usr/bin/ditto", arguments: ["-x", "-k", recoveryArchive.path, extraction.path])

    let applicationURL = extraction.appendingPathComponent("MacPilot.app")
    guard let bundle = Bundle(url: applicationURL),
          knownBundleIdentifiers.contains(bundle.bundleIdentifier ?? ""),
          ((bundle.object(forInfoDictionaryKey: "MacPilotVersion") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)) == snapshot.sourceAppVersion,
          FileManager.default.isExecutableFile(atPath: applicationURL.appendingPathComponent("Contents/MacOS/MacPilot").path) else {
        throw RecoveryError.applicationInvalid
    }
    _ = try run("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", applicationURL.path])
    let details = try run("/usr/bin/codesign", arguments: ["--display", "--verbose=4", applicationURL.path])
    guard details.contains("TeamIdentifier=\(developerTeamIdentifier)") else {
        throw RecoveryError.applicationInvalid
    }
    // Gatekeeper assessment is advisory here: a locally archived app can be
    // validly signed yet lack a reachable notarization ticket offline. The
    // security boundary is the strict signature check plus the pinned team
    // identifier above.
    _ = try? run("/usr/sbin/spctl", arguments: ["--assess", "--type", "execute", applicationURL.path])
    _ = try? run("/usr/bin/xattr", arguments: ["-d", "com.apple.quarantine", applicationURL.path])

    let updaterURL = applicationURL.appendingPathComponent("Contents/MacOS/MacPilotUpdater")
    guard FileManager.default.isExecutableFile(atPath: updaterURL.path) else {
        throw RecoveryError.applicationInvalid
    }
    let updaterCopy = helperDirectory.appendingPathComponent("MacPilotUpdater")
    try FileManager.default.copyItem(at: updaterURL, to: updaterCopy)
    let process = Process()
    process.executableURL = updaterCopy
    process.arguments = [
        String(ProcessInfo.processInfo.processIdentifier),
        applicationURL.path,
        installedApplicationURL().path,
        extraction.path,
        helperDirectory.path,
        NSHomeDirectory() + "/Library/Logs/MacPilot/update.log"
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try terminateRunningMacPilot()
    if withConfiguration {
        try restoreConfigurationFiles(snapshot)
    }
    try process.run()
}

@main
struct RecoveryApplication {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 250),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "MacPilot Recovery"
        window.center()

        let snapshot = loadLatestSnapshot()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        let headline = NSTextField(labelWithString: "MacPilot Recovery")
        headline.font = NSFont.boldSystemFont(ofSize: 17)
        let detail = NSTextField(labelWithString: {
            guard let snapshot else { return "No downgrade snapshot was found on this Mac." }
            return "Downgrade test detected:\nOriginal version: \(snapshot.sourceAppVersion)\nCurrent target: \(snapshot.targetAppVersion)"
        }())
        detail.isSelectable = true
        stack.addArrangedSubview(headline)
        stack.addArrangedSubview(detail)

        let installButton = NSButton(title: "Restore pre-downgrade MacPilot", target: nil, action: nil)
        let fullButton = NSButton(title: "Restore MacPilot + pre-downgrade configuration", target: nil, action: nil)
        let revealButton = NSButton(title: "Open configuration backup", target: nil, action: nil)
        for button in [installButton, fullButton, revealButton] {
            button.bezelStyle = .rounded
            button.setButtonType(.momentaryPushIn)
            stack.addArrangedSubview(button)
        }
        installButton.isEnabled = snapshot != nil
        fullButton.isEnabled = snapshot != nil

        let status = NSTextField(labelWithString: "")
        status.textColor = NSColor.secondaryLabelColor
        stack.addArrangedSubview(status)

        func runRestore(withConfiguration: Bool) {
            guard let snapshot else { return }
            status.stringValue = "Restoring…"
            installButton.isEnabled = false
            fullButton.isEnabled = false
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try performRestore(snapshot: snapshot, withConfiguration: withConfiguration)
                    DispatchQueue.main.async { NSApp.terminate(nil) }
                } catch {
                    DispatchQueue.main.async {
                        status.stringValue = "Restore failed: \(error.localizedDescription)"
                        installButton.isEnabled = true
                        fullButton.isEnabled = true
                    }
                }
            }
        }
        installButton.onAction { runRestore(withConfiguration: false) }
        fullButton.onAction { runRestore(withConfiguration: true) }
        revealButton.onAction {
            NSWorkspace.shared.activateFileViewerSelecting([versionManagerDirectory()])
        }

        let content = NSView()
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24)
        ])
        window.contentView = content
        window.makeKeyAndOrderFront(nil)
        app.run()
    }
}

private extension NSButton {
    func onAction(_ handler: @escaping () -> Void) {
        objc_setAssociatedObject(self, &associatedActionKey, handler, .OBJC_ASSOCIATION_RETAIN)
        target = self
        action = #selector(fireAssociatedAction)
    }

    @objc private func fireAssociatedAction() {
        (objc_getAssociatedObject(self, &associatedActionKey) as? () -> Void)?()
    }
}
