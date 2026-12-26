import Foundation

/// The updater waits for its parent to exit before it reads the staged app.
/// Ownership of both temporary directories transfers only after a successful spawn.
public enum RecoveryHandoff {
    public static let excludedPreferences: Set<String> = [
        "updateDownloadMirrorHost",
        "rightClickStoreMigrationPendingV2"
    ]

    public static func stage(
        in root: URL = FileManager.default.temporaryDirectory,
        launch: (URL, URL) throws -> Void
    ) throws {
        let extraction = root.appendingPathComponent("MacPilotRecovery-\(UUID().uuidString)")
        let helper = root.appendingPathComponent("MacPilotRecoveryUpdater-\(UUID().uuidString)")
        let manager = FileManager.default
        try manager.createDirectory(at: extraction, withIntermediateDirectories: true)
        do {
            try manager.createDirectory(at: helper, withIntermediateDirectories: true)
            try launch(extraction, helper)
        } catch {
            try? manager.removeItem(at: helper)
            try? manager.removeItem(at: extraction)
            throw error
        }
    }

    public static func destination(for path: String) -> String? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count >= 2, !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return nil
        }
        switch components[0] {
        case "configuration" where components.count == 2 && components[1].hasSuffix(".json"):
            return String(components[1])
        case "dock-groups":
            return "DockGroups/" + components.dropFirst().joined(separator: "/")
        case "right-click" where path == "right-click/RClickDatabase.snapshot.sqlite":
            return "RightClick/RClickDatabase-v2.sqlite"
        default:
            return nil
        }
    }

    public struct Archive: Decodable, Sendable {
        public let fileName: String
        public let sha256: String
        public let sourceAppVersion: String

        public func verifiedURL(in directory: URL, version: String, digest: (URL) -> String?) -> URL? {
            guard sourceAppVersion == version, !version.isEmpty, !version.contains("/"),
                  fileName == "MacPilot-\(version)-recovery.zip" else { return nil }
            let url = directory.appendingPathComponent(fileName)
            return digest(url) == sha256 ? url : nil
        }
    }
}
