import Foundation
import Testing
@testable import MacPilot

/// 方案第三十~三十四、三十五、五十一节：断电/崩溃后的启动恢复。
/// 覆盖 pending restore 的应用、success token 的回滚清理、active.json 的
/// 完成归档与半途失败归档。
@MainActor
struct VersionSwitchRecoveryTests {
    @Test func interruptedRestoreUsesItsProtectionSnapshotOnlyOnce() throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let manager = makeManager(base)
        let url = base.config.appendingPathComponent("config.json")
        func snapshot(_ version: Int) throws -> UUID {
            write("{\"v\":\(version)}", to: url)
            return try manager.create(context: .init(
                sourceAppVersion: "1.2.0", sourceChannel: .stable, targetVersion: "1.2.0",
                targetChannel: .stable, intent: .configurationRestore, remoteClientIDs: [], mergedConfiguration: nil
            )).manifest.id
        }
        let target = try snapshot(1)
        let protection = try snapshot(2)
        let pending = PendingConfigurationRestoreStore(rootDirectory: base.vm)
        try pending.save(.init(snapshotID: target, transactionID: UUID(), requestedAt: Date(),
                               restoreKeychain: false, protectionID: protection, applying: true))
        write(#"{"partial":true}"#, to: url)
        VersionSwitchStartup.run(rootDirectory: base.vm, configDirectory: base.config, applyPreferences: false)
        #expect(try Data(contentsOf: url) == Data(#"{"v":2}"#.utf8))
        #expect(pending.load() == nil)
        write("{}", to: url)
        VersionSwitchStartup.run(rootDirectory: base.vm, configDirectory: base.config, applyPreferences: false)
        #expect(try Data(contentsOf: url) == Data("{}".utf8))
    }

    @Test func failedStartupRestoreIsNeverReplayedOverLaterEdits() throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let manager = makeManager(base)
        let config = base.config.appendingPathComponent("config.json")
        write("{}", to: config)
        let snapshot = try manager.create(context: .init(
            sourceAppVersion: "1.2.0", sourceChannel: .stable, targetVersion: "1.2.0",
            targetChannel: .stable, intent: .configurationRestore, remoteClientIDs: [], mergedConfiguration: nil
        ))
        let copy = snapshot.directory.appendingPathComponent("configuration/config.json")
        write("damaged", to: copy)
        let pending = PendingConfigurationRestoreStore(rootDirectory: base.vm)
        try pending.save(.init(snapshotID: snapshot.manifest.id, transactionID: UUID(), requestedAt: Date(), restoreKeychain: false))
        VersionSwitchStartup.run(rootDirectory: base.vm, configDirectory: base.config, applyPreferences: false)
        #expect(pending.load() == nil)
        write("{}", to: copy)
        write(#"{"new":true}"#, to: config)
        VersionSwitchStartup.run(rootDirectory: base.vm, configDirectory: base.config, applyPreferences: false)
        #expect(try Data(contentsOf: config) == Data(#"{"new":true}"#.utf8))
    }

    private let fileManager = FileManager.default

    private func write(_ string: String, to url: URL) {
        try! fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(string.utf8).write(to: url)
    }

    private func makeBase() -> (base: URL, config: URL, vm: URL) {
        let base = fileManager.temporaryDirectory
            .appendingPathComponent("RecoveryTests-\(UUID().uuidString)", isDirectory: true)
        let config = base.appendingPathComponent("MacPilot", isDirectory: true)
        let vm = config.appendingPathComponent("VersionManager", isDirectory: true)
        try! fileManager.createDirectory(at: config, withIntermediateDirectories: true)
        return (base, config, vm)
    }

    private func makeManager(_ base: (base: URL, config: URL, vm: URL)) -> ConfigurationSnapshotManager {
        ConfigurationSnapshotManager(
            rootDirectory: base.vm,
            configDirectory: base.config,
            keychainManager: KeychainSnapshotManager(
                secretStore: InMemorySecretStore(),
                remoteService: "test.remote",
                screenService: "test.app",
                screenAccount: "tester"
            )
        )
    }

    @Test func completedSwitchIsArchivedWhenTargetIsRunning() throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let store = VersionSwitchTransactionStore(rootDirectory: base.vm)
        let transaction = VersionSwitchTransaction(
            id: UUID(),
            sourceVersion: "1.2.0-beta.4",
            sourceChannel: .beta,
            targetVersion: "1.1.479",
            targetChannel: .stable,
            intent: .manualDowngrade,
            startedAt: Date(),
            snapshotID: nil,
            restoreSnapshotID: nil,
            phase: .awaitingRelaunch,
            updatedAt: Date()
        )
        try! store.save(transaction)

        let confirmation = VersionSwitchStartup.run(
            rootDirectory: base.vm,
            configDirectory: base.config,
            runningVersion: "1.1.479", applyPreferences: false
        )

        #expect(store.loadActive()?.phase == .runningTarget)
        try #require(confirmation).finish()
        #expect(store.loadActive() == nil)
        let archived = (try? fileManager.contentsOfDirectory(
            at: store.directory, includingPropertiesForKeys: nil
        ))?.filter { $0.lastPathComponent != "active.json" } ?? []
        #expect(archived.count == 1)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: try #require(archived.first))
        let record = try decoder.decode(VersionSwitchTransaction.self, from: data)
        #expect(record.phase == .completed)
    }

    @Test func awaitingRelaunchWithoutTheTargetVersionRunningIsArchivedAsFailed() throws {
        // updater 等待进程退出超时后放弃,bundle 从未被替换,事务却停在
        // awaitingRelaunch:重启后必须如实记为失败,而不是标成完成。
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let store = VersionSwitchTransactionStore(rootDirectory: base.vm)
        try! store.save(VersionSwitchTransaction(
            id: UUID(),
            sourceVersion: "1.1.482-beta.2",
            sourceChannel: .beta,
            targetVersion: "1.1.479",
            targetChannel: .stable,
            intent: .manualDowngrade,
            startedAt: Date(),
            snapshotID: nil,
            restoreSnapshotID: nil,
            phase: .awaitingRelaunch,
            updatedAt: Date()
        ))

        VersionSwitchStartup.run(
            rootDirectory: base.vm,
            configDirectory: base.config,
            runningVersion: "1.1.482-beta.2"
        )

        #expect(store.loadActive() == nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? fileManager.contentsOfDirectory(
            at: store.directory, includingPropertiesForKeys: nil
        ))?.filter { $0.lastPathComponent != "active.json" } ?? []
        let data = try Data(contentsOf: try #require(files.first))
        let record = try decoder.decode(VersionSwitchTransaction.self, from: data)
        #expect(record.phase == .failed, "版本没变说明替换从未发生")
    }

    @Test func switchInterruptedBeforeInstallIsArchivedAsFailed() throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let store = VersionSwitchTransactionStore(rootDirectory: base.vm)
        try! store.save(VersionSwitchTransaction(
            id: UUID(),
            sourceVersion: "1.1.479",
            sourceChannel: .stable,
            targetVersion: "1.1.478",
            targetChannel: .stable,
            intent: .manualDowngrade,
            startedAt: Date(),
            snapshotID: nil,
            restoreSnapshotID: nil,
            phase: .snapshotting,
            updatedAt: Date()
        ))

        VersionSwitchStartup.run(
            rootDirectory: base.vm,
            configDirectory: base.config,
            runningVersion: "1.1.479", applyPreferences: false
        )
        #expect(store.loadActive() == nil)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let files = (try? fileManager.contentsOfDirectory(
            at: store.directory, includingPropertiesForKeys: nil
        ))?.filter { $0.lastPathComponent != "active.json" } ?? []
        let data = try Data(contentsOf: try #require(files.first))
        let record = try decoder.decode(VersionSwitchTransaction.self, from: data)
        #expect(record.phase == .failed, "半途失败在崩溃时未替换 App，重启后按 failed 归档")
    }

    @Test func unrelatedRollbackSurvivesStartup() {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let backup = base.base.appendingPathComponent(".MacPilot-backup-\(UUID()).app")
        try! fileManager.createDirectory(at: backup, withIntermediateDirectories: true)
        UpdateSuccessTokenStore.write(rootDirectory: base.vm, id: UUID(), backupPath: backup.path, targetVersion: "2.0")
        VersionSwitchStartup.run(rootDirectory: base.vm, configDirectory: base.config, runningVersion: "1.0")
        #expect(fileManager.fileExists(atPath: backup.path))
    }

    private func saveTarget(_ base: (base: URL, config: URL, vm: URL), restoreID: UUID? = nil) throws -> UUID {
        let transaction = VersionSwitchTransaction(
            id: UUID(), sourceVersion: "1.1.479", sourceChannel: .stable, targetVersion: "1.1.480",
            targetChannel: .stable, intent: .manualUpgrade, startedAt: Date(), snapshotID: nil,
            restoreSnapshotID: restoreID, phase: .awaitingRelaunch, updatedAt: Date(),
            installationPath: base.base.appendingPathComponent("MacPilot.app").resolvingSymlinksInPath().path
        )
        try VersionSwitchTransactionStore(rootDirectory: base.vm).save(transaction)
        return transaction.id
    }

    @Test func successTokenDeletesTheRollbackBundleOnNextLaunch() throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let id = try saveTarget(base)
        let backup = base.base.appendingPathComponent(".MacPilot-backup-\(UUID()).app")
        try fileManager.createDirectory(at: backup, withIntermediateDirectories: true)
        UpdateSuccessTokenStore.write(rootDirectory: base.vm, id: id, backupPath: backup.path, targetVersion: "1.1.480")
        let other = VersionSwitchStartup.run(
            rootDirectory: base.vm, configDirectory: base.config, runningVersion: "1.1.480",
            applicationURL: base.base.appendingPathComponent("Other.app")
        )
        #expect(other == nil)
        let confirmation = VersionSwitchStartup.run(
            rootDirectory: base.vm, configDirectory: base.config, runningVersion: "1.1.480",
            applicationURL: base.base.appendingPathComponent("MacPilot.app")
        )
        #expect(fileManager.fileExists(atPath: backup.path))
        try #require(confirmation).finish()
        #expect(!fileManager.fileExists(atPath: backup.path))
        let tokens = UpdateSuccessTokenStore.directory(rootDirectory: base.vm)
        #expect(try fileManager.contentsOfDirectory(at: tokens, includingPropertiesForKeys: nil).isEmpty)
    }

    @Test(arguments: ["wrongVersion", "wrongID", "missingTransaction"])
    func rollbackNeverConsumesATargetRestore(_ scenario: String) throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let config = base.config.appendingPathComponent("config.json")
        write(#"{"version":26}"#, to: config)
        let snapshot = try makeManager(base).create(context: .init(
            sourceAppVersion: "1.1.480", sourceChannel: .stable, targetVersion: "1.1.479",
            targetChannel: .stable, intent: .manualDowngrade, remoteClientIDs: [], mergedConfiguration: nil
        ))
        let id = scenario == "missingTransaction" ? UUID() : try saveTarget(base, restoreID: snapshot.manifest.id)
        let pending = PendingConfigurationRestoreStore(rootDirectory: base.vm)
        try pending.save(.init(
            snapshotID: snapshot.manifest.id, transactionID: scenario == "wrongID" ? UUID() : id,
            requestedAt: Date(), restoreKeychain: false, targetVersion: "1.1.480", requiresTransaction: true
        ))
        write(#"{"version":22}"#, to: config)
        let confirmation = VersionSwitchStartup.run(
            rootDirectory: base.vm, configDirectory: base.config,
            runningVersion: scenario == "wrongVersion" ? "1.1.479" : "1.1.480",
            applicationURL: base.base.appendingPathComponent("MacPilot.app"), applyPreferences: false
        )
        #expect(confirmation == nil)
        #expect(try Data(contentsOf: config) == Data(#"{"version":22}"#.utf8))
        #expect(pending.load() == nil)
    }

    @Test func pendingRestoreAppliesSnapshotFilesAndClearsTheRequest() throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let manager = makeManager(base)

        write(#"{"quitAfter":30,"version":26}"#, to: base.config.appendingPathComponent("config.json"))
        let context = ConfigurationSnapshotManager.SnapshotContext(
            sourceAppVersion: "1.2.0-beta.4",
            sourceChannel: .beta,
            targetVersion: "1.1.479",
            targetChannel: .stable,
            intent: .manualDowngrade,
            remoteClientIDs: [],
            mergedConfiguration: nil
        )
        let snapshot = try manager.create(context: context)

        // 降级期间旧版本破坏了配置。
        write(#"{"quitAfter":0,"version":22}"#, to: base.config.appendingPathComponent("config.json"))

        let pendingStore = PendingConfigurationRestoreStore(rootDirectory: base.vm)
        try pendingStore.save(PendingConfigurationRestore(
            snapshotID: snapshot.manifest.id,
            transactionID: UUID(),
            requestedAt: Date(),
            restoreKeychain: false
        ))

        VersionSwitchStartup.run(
            rootDirectory: base.vm,
            configDirectory: base.config,
            runningVersion: "1.1.479", applyPreferences: false
        )

        let restored = String(decoding: try Data(contentsOf: base.config.appendingPathComponent("config.json")), as: UTF8.self)
        #expect(restored == #"{"quitAfter":30,"version":26}"#)
        #expect(pendingStore.load() == nil, "恢复成功后请求被清除")
    }

    @Test func pendingRestoreWithoutASnapshotIsDroppedSoFutureRestoresWork() throws {
        let base = makeBase()
        defer { try? fileManager.removeItem(at: base.base) }
        let pendingStore = PendingConfigurationRestoreStore(rootDirectory: base.vm)
        try pendingStore.save(PendingConfigurationRestore(
            snapshotID: UUID(),
            transactionID: UUID(),
            requestedAt: Date(),
            restoreKeychain: true
        ))

        VersionSwitchStartup.run(
            rootDirectory: base.vm,
            configDirectory: base.config,
            runningVersion: "1.1.479", applyPreferences: false
        )
        #expect(pendingStore.load() == nil, "引用了不存在快照的请求必须清除，否则永远阻塞后续恢复")
    }
}
