import Foundation

/// Record written by MacPilotUpdater when it deliberately kept the previous
/// app bundle as a rollback copy (two-phase update success).
///
/// The updater cannot judge whether the relaunched version actually runs; it
/// only knows that `launch()` was accepted. So when a success token path was
/// supplied, the old bundle stays on disk and this record names it. The
/// relaunched app deletes the backup the next time it starts up and initializes
/// cleanly. A token that is never consumed means the new version never came up,
/// and the rollback bundle is still in place.
public struct UpdateSuccessToken: Codable, Equatable {
    public let backupPath: String
    public let targetVersion: String
    public let createdAt: Date

    public init(backupPath: String, targetVersion: String, createdAt: Date) {
        self.backupPath = backupPath
        self.targetVersion = targetVersion
        self.createdAt = createdAt
    }

    public static func write(to url: URL, backupPath: String, targetVersion: String) {
        let token = UpdateSuccessToken(
            backupPath: backupPath,
            targetVersion: targetVersion,
            createdAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard let data = try? encoder.encode(token) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public static func read(from url: URL) -> UpdateSuccessToken? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(UpdateSuccessToken.self, from: data)
    }

    // Race the two confirmations via atomic sibling renames. A legacy app
    // only reads .json, so it cannot delete a backup during launch observation.
    public static func launching(_ file: URL) -> URL { file.appendingPathExtension("launching") }
    public static func initialized(_ file: URL) -> URL { file.appendingPathExtension("initialized") }

    public static func confirmLaunch(_ file: URL, backup: URL) throws {
        let manager = FileManager.default
        do {
            try manager.moveItem(at: launching(file), to: file)
        } catch {
            let ready = initialized(file)
            guard read(from: ready)?.backupPath == backup.path else { throw error }
            try manager.removeItem(at: backup)
            try manager.removeItem(at: ready)
        }
    }

    public static func confirmStartup(_ file: URL, targetVersion: String, applicationURL: URL) throws {
        let manager = FileManager.default
        if let token = read(from: launching(file)), token.targetVersion == targetVersion,
           token.matches(applicationURL) {
            do {
                try manager.moveItem(at: launching(file), to: initialized(file))
                return
            } catch {
                // The updater may have won the rename while we read the token.
                guard manager.fileExists(atPath: file.path) else { throw error }
            }
        }
        guard let token = read(from: file), token.targetVersion == targetVersion, token.matches(applicationURL) else { return }
        let backup = URL(fileURLWithPath: token.backupPath)
        if manager.fileExists(atPath: backup.path) { try manager.removeItem(at: backup) }
        try manager.removeItem(at: file)
    }

    private func matches(_ applicationURL: URL) -> Bool {
        let backup = URL(fileURLWithPath: backupPath)
        let name = backup.deletingPathExtension().lastPathComponent
        let prefix = ".MacPilot-backup-"
        guard backup.pathExtension == "app", name.hasPrefix(prefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
              backup.deletingLastPathComponent().resolvingSymlinksInPath().path ==
                applicationURL.deletingLastPathComponent().resolvingSymlinksInPath().path,
              backup.resolvingSymlinksInPath().path != applicationURL.resolvingSymlinksInPath().path
        else { return false }
        return true
    }
}
