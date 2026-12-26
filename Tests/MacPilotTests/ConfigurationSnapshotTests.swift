import Foundation
import Testing
@testable import MacPilot

/// 方案第九、十三、十七、十八、十九、四十八节：降级配置保护必须覆盖
/// ConfigStore 全部拆分文件、Dock Groups（含自定义图标）、RightClick SQLite、
/// UserDefaults 快照，快照后修改全部原始数据，恢复后逐项等于快照。
struct ConfigurationSnapshotTests {
    @Test func failedLiveCredentialWriteRollsBackFilesAndSecrets() throws {
        final class FailingStore: SecretStore {
            let storage = InMemorySecretStore()
            func read(service: String, account: String) -> Data? { storage.read(service: service, account: account) }
            func write(_ data: Data, service: String, account: String, label: String) -> Bool {
                if service == "live", data == Data([1]) {
                    storage.delete(service: service, account: account)
                    return false
                }
                return storage.write(data, service: service, account: account, label: label)
            }
            func delete(service: String, account: String) { storage.delete(service: service, account: account) }
        }
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }
        let store = FailingStore()
        let manager = ConfigurationSnapshotManager(rootDirectory: vm, configDirectory: config,
            keychainManager: KeychainSnapshotManager(secretStore: store, screenService: "live", screenAccount: "test"))
        let url = config.appendingPathComponent("config.json")
        store.storage.write(Data([1]), service: "live", account: "test", label: "test")
        write("{}", to: url)
        let snapshot = try manager.create(context: snapshotContext(target: "1.2.0", intent: .configurationRestore, merged: nil))
        store.storage.write(Data([2]), service: "live", account: "test", label: "test")
        write(#"{"v":2}"#, to: url)
        #expect(throws: SnapshotBackupError.self) {
            try manager.restore(snapshot.manifest, applyPreferences: false, restoreKeychain: true)
        }
        #expect(try read(url) == #"{"v":2}"#)
        #expect(store.read(service: "live", account: "test") == Data([2]))
    }

    @Test func missingCredentialLeavesLiveConfigurationIntact() throws {
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }
        let url = config.appendingPathComponent("config.json")
        let store = InMemorySecretStore()
        let keys = KeychainSnapshotManager(secretStore: store, screenService: "test", screenAccount: "test")
        _ = store.write(Data([1]), service: "test", account: "test", label: "test")
        let manager = ConfigurationSnapshotManager(rootDirectory: vm, configDirectory: config, keychainManager: keys)
        write(#"{"v":1}"#, to: url)
        let snapshot = try manager.create(context: snapshotContext(target: "1.2.0", intent: .configurationRestore, merged: nil))
        keys.remove(snapshotID: snapshot.manifest.id, info: snapshot.manifest.keychain)
        write(#"{"v":2}"#, to: url)
        #expect(throws: SnapshotBackupError.self) {
            try manager.restore(snapshot.manifest, applyPreferences: false, restoreKeychain: true)
        }
        #expect(try read(url) == #"{"v":2}"#)
    }

    @Test func futureSnapshotIsLeftUntouched() throws {
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }
        let manager = ConfigurationSnapshotManager(rootDirectory: vm, configDirectory: config,
            keychainManager: KeychainSnapshotManager(secretStore: InMemorySecretStore()))
        let snapshot = try manager.create(context: snapshotContext(target: "1.2.0", intent: .configurationRestore, merged: nil))
        let url = snapshot.directory.appendingPathComponent("manifest.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        json["schemaVersion"] = 99
        try JSONSerialization.data(withJSONObject: json).write(to: url)
        #expect(manager.hasUnsupportedSnapshots)
        manager.pruneSnapshots()
        #expect(manager.loadSnapshots().isEmpty)
        #expect(throws: SnapshotManifestError.self) {
            try manager.restore(snapshot.manifest, applyPreferences: false, restoreKeychain: false)
        }
        #expect(fileManager.fileExists(atPath: url.path))
    }

    @Test func corruptRecoveryArchiveIsRebuiltFromTheCurrentApp() throws {
        let (_, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }
        let app = root.appendingPathComponent("MacPilot.app")
        try fileManager.createDirectory(at: app, withIntermediateDirectories: true)
        write("source", to: app.appendingPathComponent("binary"))
        let recovery = AppRecoveryManager(rootDirectory: vm)
        let first = try recovery.createRecoveryZIP(appURL: app, version: "1.2.0")
        let url = recovery.recoveryURL(for: first)
        let info = app.appendingPathComponent("Contents/Info.plist")
        try fileManager.createDirectory(at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
        write("updated build", to: info)
        let current = try recovery.createRecoveryZIP(appURL: app, version: "1.2.0", prior: first)
        #expect(current.sha256 != first.sha256)
        #expect(try recovery.createRecoveryZIP(appURL: app, version: "1.2.0", prior: current) == current)
        write("not an archive", to: url)
        let damaged = AppRecoveryInfo(fileName: current.fileName, size: 14,
                                      sha256: try UpdatePackageValidator.sha256(of: url), sourceAppVersion: "1.2.0")
        let next = try recovery.createRecoveryZIP(appURL: app, version: "1.2.0", prior: damaged)
        #expect(try Data(contentsOf: recovery.validatedRecoveryURL(for: next)).starts(with: [0x50, 0x4b]))
    }

    private let fileManager = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacPilotSnapshotTests-\(UUID().uuidString)", isDirectory: true)

    private func makeFixture() -> (config: URL, vm: URL) {
        let config = root.appendingPathComponent("MacPilot", isDirectory: true)
        let vm = config.appendingPathComponent("VersionManager", isDirectory: true)
        try! fileManager.createDirectory(at: config, withIntermediateDirectories: true)
        return (config, vm)
    }

    private func write(_ string: String, to url: URL) {
        try! Data(string.utf8).write(to: url)
    }

    private func read(_ url: URL) throws -> String {
        String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    private func snapshotContext(
        target: String,
        intent: InstallationIntent,
        merged: Data?
    ) -> ConfigurationSnapshotManager.SnapshotContext {
        ConfigurationSnapshotManager.SnapshotContext(
            sourceAppVersion: "1.2.0-beta.4",
            sourceChannel: .beta,
            targetVersion: target,
            targetChannel: target.contains("beta") ? .beta : .stable,
            intent: intent,
            remoteClientIDs: [],
            mergedConfiguration: merged
        )
    }

    @Test func archivesSurviveLaterFailuresAndSharedSnapshotDeletion() throws {
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: config.deletingLastPathComponent()) }
        let app = config.deletingLastPathComponent().appendingPathComponent("MacPilot.app")
        try fileManager.createDirectory(at: app, withIntermediateDirectories: true)
        write("source", to: app.appendingPathComponent("binary"))
        let recovery = AppRecoveryManager(rootDirectory: vm)
        let first = try recovery.createRecoveryZIP(appURL: app, version: "1.2.0-beta.4")
        let manager = ConfigurationSnapshotManager(
            rootDirectory: vm, configDirectory: config,
            keychainManager: KeychainSnapshotManager(secretStore: InMemorySecretStore())
        )
        for _ in 0..<2 {
            var context = snapshotContext(target: "1.1.479", intent: .manualDowngrade, merged: nil)
            context.appRecovery = first
            _ = try manager.create(context: context)
        }
        _ = try recovery.createRecoveryZIP(appURL: app, version: "1.1.479")
        let records = manager.loadSnapshots()
        try #require(records.count == 2)
        try manager.delete(records[0])
        #expect(try recovery.validatedRecoveryURL(for: first).lastPathComponent == first.fileName)
        try manager.delete(records[1])
        #expect(!fileManager.fileExists(atPath: recovery.recoveryURL(for: first).path))
    }

    @Test func snapshotCaptureRestoreRoundTripRestoresEverySurface() throws {
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }

        write(#"{"quitAfter":30,"version":26}"#, to: config.appendingPathComponent("config.json"))
        write(#"{"enabledFeatures":["exit"]}"#, to: config.appendingPathComponent("features.json"))
        write(#"{"hotkey":"cmd+shift+c"}"#, to: config.appendingPathComponent("shortcuts.json"))
        write(#"{"windowSwitcher":{}}"#, to: config.appendingPathComponent("window.json"))
        let dockGroups = config.appendingPathComponent("DockGroups", isDirectory: true)
        try fileManager.createDirectory(at: dockGroups.appendingPathComponent("Icons"), withIntermediateDirectories: true)
        write(#"{"groups":[{"id":"g1"}]}"#, to: dockGroups.appendingPathComponent("groups.json"))
        write("PNGDATA", to: dockGroups.appendingPathComponent("Icons/g1.png"))

        let manager = ConfigurationSnapshotManager(
            rootDirectory: vm,
            configDirectory: config,
            keychainManager: KeychainSnapshotManager(
                secretStore: InMemorySecretStore(),
                remoteService: "test.remote",
                screenService: "test.app",
                screenAccount: "tester"
            )
        )

        let result = try manager.create(
            context: snapshotContext(target: "1.1.479", intent: .manualDowngrade, merged: nil)
        )
        #expect(result.manifest.status == .ready)
        #expect(result.manifest.sourceAppVersion == "1.2.0-beta.4")
        #expect(result.manifest.targetAppVersion == "1.1.479")
        #expect(result.manifest.intent == .manualDowngrade)
        #expect(result.manifest.includesDockGroups)
        #expect(!result.manifest.clipboardContentBackedUp)

        let configurationNames = ["config.json", "features.json", "shortcuts.json", "window.json"]
        #expect(
            Set(result.manifest.files.map(\.relativePath).filter { $0.hasPrefix("configuration/") }) ==
            Set(configurationNames.map { "configuration/\($0)" })
        )
        #expect(result.manifest.files.contains { $0.relativePath == "dock-groups/groups.json" })
        #expect(result.manifest.files.contains { $0.relativePath == "dock-groups/Icons/g1.png" })
        #expect(result.manifest.files.contains { $0.relativePath == "preferences.plist" })

        // 降级测试开始：快照被标记为当前保护。
        let record = try #require(manager.loadSnapshots().first)
        manager.activate(record)
        #expect(manager.loadSnapshots().first?.manifest.status == .downgradeActive)

        // 模拟旧版本期间的破坏：改写配置、删除 Dock Group 图标。
        write(#"{"quitAfter":0,"version":22}"#, to: config.appendingPathComponent("config.json"))
        try? fileManager.removeItem(at: dockGroups.appendingPathComponent("Icons/g1.png"))

        // 恢复后逐项等于快照。
        try manager.restore(result.manifest, applyPreferences: false, restoreKeychain: false)
        #expect(try read(config.appendingPathComponent("config.json")) == #"{"quitAfter":30,"version":26}"#)
        #expect(try read(config.appendingPathComponent("features.json")) == #"{"enabledFeatures":["exit"]}"#)
        #expect(try read(dockGroups.appendingPathComponent("groups.json")) == #"{"groups":[{"id":"g1"}]}"#)
        #expect(try read(dockGroups.appendingPathComponent("Icons/g1.png")) == "PNGDATA")
        #expect(manager.loadSnapshots().first?.manifest.status == .restored)
    }

    @Test func corruptedSnapshotFailsVerificationInsteadOfRestoring() throws {
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }

        write(#"{"a":1}"#, to: config.appendingPathComponent("config.json"))
        let manager = ConfigurationSnapshotManager(
            rootDirectory: vm,
            configDirectory: config,
            keychainManager: KeychainSnapshotManager(
                secretStore: InMemorySecretStore(),
                remoteService: "test.remote",
                screenService: "test.app",
                screenAccount: "tester"
            )
        )
        let result = try manager.create(
            context: snapshotContext(target: "1.1.479", intent: .manualDowngrade, merged: nil)
        )

        // 篡改快照内容：验证必须失败，绝不能把坏快照恢复进配置。
        let snapshotted = result.directory
            .appendingPathComponent("configuration/config.json")
        write(#"{"a":2}"#, to: snapshotted)
        #expect(throws: SnapshotManifestError.integrityVerificationFailed("configuration/config.json")) {
            try manager.verify(result.manifest)
        }
        // restore 内部先 verify，坏快照不会动到任何在线文件。
        #expect(throws: (any Error).self) {
            try manager.restore(result.manifest, applyPreferences: false, restoreKeychain: false)
        }
        #expect(try read(config.appendingPathComponent("config.json")) == #"{"a":1}"#)
    }

    @Test func activeDowngradeSnapshotRefusesDeletionAndAutoPruning() throws {
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }
        write(#"{"a":1}"#, to: config.appendingPathComponent("config.json"))

        let manager = ConfigurationSnapshotManager(
            rootDirectory: vm,
            configDirectory: config,
            keychainManager: KeychainSnapshotManager(
                secretStore: InMemorySecretStore(),
                remoteService: "test.remote",
                screenService: "test.app",
                screenAccount: "tester"
            )
        )
        let result = try manager.create(
            context: snapshotContext(target: "1.1.479", intent: .manualDowngrade, merged: nil)
        )
        let record = try #require(manager.loadSnapshots().first)
        manager.activate(record)
        #expect(throws: SnapshotManifestError.cannotDeleteActiveSnapshot) {
            try manager.delete(record)
        }
        manager.pruneSnapshots()
        #expect(fileManager.fileExists(atPath: result.directory.path))

        // 新快照会把旧的当前保护降级为历史，此后才允许删除。
        _ = try manager.create(
            context: snapshotContext(target: "1.1.480", intent: .manualUpgrade, merged: nil)
        )
        let statuses = Dictionary(uniqueKeysWithValues: manager.loadSnapshots().map { ($0.id, $0.manifest.status) })
        #expect(statuses[result.manifest.id] == .ready)
        try manager.delete(try #require(manager.loadSnapshots().first { $0.manifest.id == result.manifest.id }))
        #expect(manager.loadSnapshots().count == 1)
    }

    @Test func mergedConfigurationIsCapturedForDiagnostics() throws {
        let (config, vm) = makeFixture()
        defer { try? fileManager.removeItem(at: root) }
        write(#"{"quitAfter":30}"#, to: config.appendingPathComponent("config.json"))

        let manager = ConfigurationSnapshotManager(
            rootDirectory: vm,
            configDirectory: config,
            keychainManager: KeychainSnapshotManager(
                secretStore: InMemorySecretStore(),
                remoteService: "test.remote",
                screenService: "test.app",
                screenAccount: "tester"
            )
        )
        let merged = Data(#"{"merged":true,"quitAfter":30}"#.utf8)
        let result = try manager.create(
            context: snapshotContext(target: "1.1.479", intent: .channelSwitch, merged: merged)
        )
        #expect(try read(result.directory.appendingPathComponent("merged-config.json")) == #"{"merged":true,"quitAfter":30}"#)
    }
}
