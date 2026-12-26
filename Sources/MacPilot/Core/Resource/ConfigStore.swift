import Foundation
import os

/// Persists independent configuration domains. Existing single-file installs
/// are read unchanged and migrate only after all three sidecars are written.
@MainActor
final class ConfigStore {
    nonisolated private static let splitVersionKey = "splitConfigurationVersion"
    private static let featureKeys: Set<String> = [
        "enabledFeatures", "bleUnlock", "fileCompression", "screenCapture",
        "screenRecording", "pictureInPicture", "inputSources", "smoothScrolling",
        "awake", "awakeTriggers", "remoteControl", "dockGroups", "quickSearch", "displayControl",
        "imageViewer"
    ]
    private static let shortcutKeys: [String: Set<String>] = [
        "screenCapture": [
            "smartCaptureShortcut", "areaCaptureShortcut", "repeatAreaCaptureShortcut",
            "delayedAreaCaptureShortcut", "applicationWindowCaptureShortcut",
            "fullscreenCaptureShortcut", "activeWindowCaptureShortcut",
            "areaAnnotateShortcut", "ocrShortcut", "scrollingCaptureShortcut",
            "objectCutoutShortcut", "pinCaptureShortcut", "postSelectionPinShortcut"
        ],
        "clipboard": ["hotkey"],
        "quickSearch": ["hotkey"],
        "inputSources": ["shortcuts", "globalShortcutEnabled"]
    ]

    private let url: URL
    private let writeQueue = DispatchQueue(label: "com.misswell.macpilot.configuration-write", qos: .utility)
    // The serial writer publishes its result even while finish() blocks the main actor.
    private let writeError = OSAllocatedUnfairLock<Error?>(initialState: nil)
    private var queuedWriteID: UUID?
    private var lastQueuedData: Data?
    private var requiresMigration: Bool
    private var pendingData: Data?
    private var pendingTask: Task<Void, Never>?
    private var writesBlocked = false
    private(set) var quarantineDirectory: URL?
    var onError: ((Error) -> Void)?
    /// True while a version switch transaction owns the configuration surface.
    /// New writes are refused so a protection snapshot can never capture files
    /// belonging to two different moments; anything already pending is flushed
    /// by `finish()` before the snapshot starts.
    var isVersionSwitching = false {
        didSet {
            if isVersionSwitching {
                pendingTask?.cancel()
                pendingTask = nil
            }
        }
    }

    init(url: URL) {
        self.url = url
        let core = Self.readObject(at: url)
        requiresMigration = (core?[Self.splitVersionKey] as? Int) != 2 || !Self.sidecarsAreReadable(at: url)
        lastQueuedData = Self.loadMergedData(at: url)
    }

    var isDirty: Bool { pendingData != nil || queuedWriteID != nil }
    var canProtectConfiguration: Bool { !writesBlocked && !isDirty }

    /// The configuration files a protection snapshot must capture, exactly as
    /// they live on disk (never a merged re-encoding).
    nonisolated static var snapshotFileNames: [String] {
        ["config.json", "features.json", "clipboard.json", "shortcuts.json", "window.json", "config-legacy.json"]
    }

    var snapshotFileURLs: [URL] {
        Self.snapshotFileNames.map { url.deletingLastPathComponent().appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    func load() -> Data? { Self.loadMergedData(at: url) }

    /// Decode at startup before the model can enqueue its normalized settings.
    /// A readable legacy fallback does not prove that the current files are healthy.
    func loadConfiguration() -> MacPilotModel.StoredConfiguration? {
        let core = Self.readObject(at: url)
        let files = snapshotFileURLs
        let damagedFiles = core == nil ? !files.isEmpty
            : core?[Self.splitVersionKey] != nil && !Self.sidecarsAreReadable(at: url)
        let data = Self.loadMergedData(at: url, recoverDamagedFiles: damagedFiles)
        let configuration = data.flatMap { try? JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: $0) }
        let damagedSections = configuration.map { !$0.unreadableSections.isEmpty } ?? (data != nil)
        guard damagedFiles || damagedSections else { return configuration }

        let backup = url.deletingLastPathComponent()
            .appendingPathComponent("Quarantine", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: backup, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            for file in files {
                let original = try Data(contentsOf: file)
                try original.write(to: backup.appendingPathComponent(file.lastPathComponent), options: .atomic)
            }
            quarantineDirectory = backup
        } catch {
            // Do not let a later preferences edit or termination flush destroy
            // the only surviving copy during this run.
            writesBlocked = true
            pendingTask?.cancel()
            pendingTask = nil
            pendingData = nil
            onError?(error)
        }
        return configuration
    }

    func markDirty(_ data: Data) {
        guard !isVersionSwitching, !writesBlocked else { return }
        if pendingData == data || (pendingData == nil && lastQueuedData == data && !requiresMigration) { return }
        pendingData = data
        pendingTask?.cancel()
        pendingTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
            self?.flush()
        }
    }

    func flush() {
        pendingTask?.cancel()
        pendingTask = nil
        guard let data = pendingData else { return }
        let parts: [String: Data]
        let migratingFromVersionOne = (Self.readObject(at: url)?[Self.splitVersionKey] as? Int) == 1
        do { parts = try Self.partition(data, preserveLegacyClipboard: migratingFromVersionOne) }
        catch {
            onError?(error)
            return
        }
        pendingData = nil
        lastQueuedData = data
        requiresMigration = false
        let directory = url.deletingLastPathComponent()
        let originalData = data
        let writeID = UUID()
        queuedWriteID = writeID
        writeQueue.async { [weak self, writeError] in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let coreURL = directory.appendingPathComponent("config.json")
                if Self.readObject(at: coreURL)?[Self.splitVersionKey] == nil {
                    try originalData.write(
                        to: directory.appendingPathComponent("config-legacy.json"), options: .atomic
                    )
                }
                // The core manifest is last. A crash during migration leaves
                // the old single-file config valid and ignores any sidecars.
                for name in ["features.json", "clipboard.json", "shortcuts.json", "window.json", "config.json"] {
                    guard let contents = parts[name] else { continue }
                    let destination = directory.appendingPathComponent(name)
                    if (try? Data(contentsOf: destination)) != contents {
                        try contents.write(to: destination, options: .atomic)
                    }
                }
                writeError.withLock { $0 = nil }
            } catch {
                writeError.withLock { $0 = error }
            }
            DispatchQueue.main.async { [weak self] in
                self?.resolveWrite(writeID)
            }
        }
    }

    private func resolveWrite(_ id: UUID) {
        guard id == queuedWriteID else { return }
        queuedWriteID = nil
        guard let error = writeError.withLock({ $0 }) else { return }
        if pendingData == nil { pendingData = lastQueuedData }
        lastQueuedData = nil
        requiresMigration = true
        onError?(error)
    }

    func finish() {
        flush()
        writeQueue.sync {}
        if let id = queuedWriteID { resolveWrite(id) }
    }

    private static func partition(_ data: Data, preserveLegacyClipboard: Bool) throws -> [String: Data] {
        guard var core = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var features: [String: Any] = [:]
        var clipboard = core.removeValue(forKey: "clipboard") as? [String: Any] ?? [:]
        var shortcuts: [String: Any] = [:]
        var window: [String: Any] = [:]

        for key in featureKeys {
            if let value = core.removeValue(forKey: key) { features[key] = value }
        }
        if let value = core.removeValue(forKey: "windowSwitcher") { window["windowSwitcher"] = value }
        for (featureKey, keys) in shortcutKeys {
            if featureKey == "clipboard" {
                var extracted: [String: Any] = [:]
                for key in keys {
                    if let value = clipboard.removeValue(forKey: key) { extracted[key] = value }
                }
                if !extracted.isEmpty { shortcuts[featureKey] = extracted }
                continue
            }
            guard var feature = features[featureKey] as? [String: Any] else { continue }
            var extracted: [String: Any] = [:]
            for key in keys {
                if let value = feature.removeValue(forKey: key) { extracted[key] = value }
            }
            features[featureKey] = feature
            if !extracted.isEmpty { shortcuts[featureKey] = extracted }
        }
        if preserveLegacyClipboard {
            var legacyClipboard = clipboard
            if let shortcut = shortcuts["clipboard"] as? [String: Any] {
                legacyClipboard.merge(shortcut) { _, value in value }
            }
            features["clipboard"] = legacyClipboard
        }
        core[splitVersionKey] = 2
        return try [
            "config.json": core,
            "features.json": features,
            "clipboard.json": clipboard,
            "shortcuts.json": shortcuts,
            "window.json": window
        ].mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.prettyPrinted, .sortedKeys]) }
    }

    private static func loadMergedData(at url: URL, recoverDamagedFiles: Bool = false) -> Data? {
        let directory = url.deletingLastPathComponent()
        let legacyURL = directory.appendingPathComponent("config-legacy.json")
        // The legacy copy can be years behind the active files. At startup,
        // use only the corresponding domain for each missing or broken file.
        var fallback: [String: Data] = [:]
        if recoverDamagedFiles, let legacy = try? Data(contentsOf: legacyURL) {
            fallback = (try? partition(legacy, preserveLegacyClipboard: true)) ?? [:]
        }
        func domain(_ name: String) -> [String: Any]? {
            if let object = readObject(at: directory.appendingPathComponent(name)) { return object }
            guard let data = fallback[name] else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        var core: [String: Any]
        if let manifest = domain("config.json") {
            core = manifest
        } else if recoverDamagedFiles, domain("features.json") != nil {
            core = [splitVersionKey: 2]
        } else {
            return nil
        }
        guard core[splitVersionKey] != nil else { return try? Data(contentsOf: url) }
        for name in ["features.json", "window.json"] {
            guard let fields = domain(name) else {
                if recoverDamagedFiles {
                    if name == "features.json" { core["enabledFeatures"] = [String]() }
                    continue
                }
                return try? Data(contentsOf: legacyURL)
            }
            core.merge(fields) { _, sidecar in sidecar }
        }
        if (core[splitVersionKey] as? Int) ?? 0 >= 2 {
            if let clipboard = domain("clipboard.json") {
                core["clipboard"] = clipboard
            } else if core["clipboard"] == nil && !recoverDamagedFiles {
                return try? Data(contentsOf: legacyURL)
            }
        }
        let shortcuts = domain("shortcuts.json")
        if shortcuts == nil && !recoverDamagedFiles { return try? Data(contentsOf: legacyURL) }
        for (featureKey, value) in shortcuts ?? [:] {
            guard let overrides = value as? [String: Any] else { continue }
            var feature = core[featureKey] as? [String: Any] ?? [:]
            feature.merge(overrides) { _, sidecar in sidecar }
            core[featureKey] = feature
        }
        core.removeValue(forKey: splitVersionKey)
        return try? JSONSerialization.data(withJSONObject: core, options: [.prettyPrinted, .sortedKeys])
    }

    nonisolated private static func readObject(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func sidecarsAreReadable(at url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        let version = readObject(at: url)?[splitVersionKey] as? Int ?? 0
        let names = ["features.json", "shortcuts.json", "window.json"]
            + (version >= 2 ? ["clipboard.json"] : [])
        return names.allSatisfy {
            readObject(at: directory.appendingPathComponent($0)) != nil
        }
    }
}
