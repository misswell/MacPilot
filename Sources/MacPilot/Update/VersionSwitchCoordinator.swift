import Foundation

/// Canonical locations for everything the Version Manager owns on disk.
enum VersionManagerPaths {
    static var configurationDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(AppIdentity.configurationDirectoryName, isDirectory: true)
    }

    static var rootDirectory: URL {
        configurationDirectory.appendingPathComponent("VersionManager", isDirectory: true)
    }

    /// Where the standalone recovery helper lives inside a version switch.
    static func recoveryHelperDirectory(in rootDirectory: URL) -> URL {
        rootDirectory.appendingPathComponent("Recovery", isDirectory: true)
    }

    static func successTokenURL(id: UUID) -> URL {
        UpdateSuccessTokenStore.directory(rootDirectory: rootDirectory)
            .appendingPathComponent("\(id.uuidString).json")
    }
}

enum VersionSwitchError: Error, Equatable {
    case alreadyRunning
    case sameVersion
    case configurationFlushFailed
    case restoreTargetMissingRelease
    case restoreTargetUnsupported
    case updaterLaunchFailed(String)
}

/// Orchestrates one complete version switch.
///
/// The order is deliberate and must not be reordered: the target package is
/// fully downloaded and verified *before* any configuration work starts, the
/// configuration is frozen and flushed *before* the snapshot, the snapshot is
/// verified *before* the update channel is touched, and only then is the
/// validated package handed to MacPilotUpdater. Every step is journaled into
/// `VersionManager/transactions/active.json` so a crash leaves an accurate
/// record for the next launch.
@MainActor
final class VersionSwitchCoordinator: ObservableObject {
    @Published private(set) var phase: VersionSwitchPhase?
    @Published private(set) var activeTransaction: VersionSwitchTransaction?

    let updater: SoftwareUpdater
    let snapshotManager: ConfigurationSnapshotManager
    let transactionStore: VersionSwitchTransactionStore
    let pendingRestoreStore: PendingConfigurationRestoreStore
    let recovery: AppRecoveryManager
    let fileManager: FileManager

    private let currentVersion: () -> String
    private let currentChannel: () -> AppChannel
    private let remoteClientIDs: () -> [String]
    private let mergedConfiguration: () -> Data?
    private let flushConfiguration: () throws -> Void
    private let applyChannelChange: (AppChannel) -> Void
    private let beginSwitching: () -> Void
    private let endSwitching: () -> Void
    private let applicationURL: () -> URL

    /// Injectable seams. Production values funnel into the one shared
    /// download/validate/install chain; tests replace them so a coordinator
    /// transaction can run without network or a real app replacement.
    var packageAcquirer: (SoftwareRelease) async throws -> VerifiedUpdatePackage
    var installer: (VerifiedUpdatePackage, UUID?) throws -> Void
    var terminateAfterInstall: () -> Void
    var scheduleRelaunch: () -> Void

    init(
        updater: SoftwareUpdater,
        snapshotManager: ConfigurationSnapshotManager,
        transactionStore: VersionSwitchTransactionStore,
        pendingRestoreStore: PendingConfigurationRestoreStore,
        recovery: AppRecoveryManager,
        fileManager: FileManager = .default,
        currentVersion: @escaping () -> String,
        currentChannel: @escaping () -> AppChannel,
        remoteClientIDs: @escaping () -> [String],
        mergedConfiguration: @escaping () -> Data?,
        flushConfiguration: @escaping () throws -> Void,
        applyChannelChange: @escaping (AppChannel) -> Void,
        beginSwitching: @escaping () -> Void,
        endSwitching: @escaping () -> Void,
        applicationURL: @escaping () -> URL = { Bundle.main.bundleURL }
    ) {
        self.updater = updater
        self.snapshotManager = snapshotManager
        self.transactionStore = transactionStore
        self.pendingRestoreStore = pendingRestoreStore
        self.recovery = recovery
        self.fileManager = fileManager
        self.currentVersion = currentVersion
        self.currentChannel = currentChannel
        self.remoteClientIDs = remoteClientIDs
        self.mergedConfiguration = mergedConfiguration
        self.flushConfiguration = flushConfiguration
        self.applyChannelChange = applyChannelChange
        self.beginSwitching = beginSwitching
        self.endSwitching = endSwitching
        self.applicationURL = applicationURL
        self.packageAcquirer = { release in
            try await updater.downloadAndValidate(release)
        }
        self.installer = { package, successTokenID in
            try updater.launchInstaller(for: package, successTokenID: successTokenID)
        }
        self.terminateAfterInstall = { updater.requestTerminateAfterInstall(source: .versionSwitch) }
        self.scheduleRelaunch = { AppSelfRelauncher.scheduleRelaunch() }
    }

    /// Whether a version switch currently owns the app. Shared with the
    /// updater, the menu bar and the settings UI so nothing else can start a
    /// concurrent update, channel change, or second install.
    var isSwitching: Bool { phase != nil }

    func performSwitch(
        to release: SoftwareRelease,
        intent: InstallationIntent,
        targetSupportsRestore: Bool = false,
        restoreSnapshot: ConfigurationSnapshotManifest? = nil
    ) async throws {
        guard !isSwitching, !updater.state.isBusy else { throw VersionSwitchError.alreadyRunning }
        guard release.version != SoftwareVersion(currentVersion()) else {
            throw VersionSwitchError.sameVersion
        }
        if restoreSnapshot != nil {
            // A pending restore can only be consumed by a target that runs the
            // Version Manager itself; otherwise the restore request would sit
            // there unconsumed forever.
            guard intent.allowsConfigurationRestore, targetSupportsRestore else {
                throw VersionSwitchError.restoreTargetUnsupported
            }
        }

        beginSwitching()
        try await runSwitch(
            to: release,
            intent: intent,
            restoreSnapshot: restoreSnapshot,
            prevalidatedPackage: nil,
            initialPhase: .downloading
        )
    }

    /// Entry for a manual install that already downloaded and validated its
    /// package through `SoftwareUpdater.install(release:intent:)`.
    func runTransaction(
        for release: SoftwareRelease,
        intent: InstallationIntent,
        package: VerifiedUpdatePackage
    ) async throws {
        guard !isSwitching else { throw VersionSwitchError.alreadyRunning }
        beginSwitching()
        try await runSwitch(
            to: release,
            intent: intent,
            restoreSnapshot: nil,
            prevalidatedPackage: package,
            initialPhase: .verifyingPackage
        )
    }

    /// 手动恢复一个配置快照：不切换版本，只把该快照的配置回放到下次启动。
    ///
    /// 顺序与版本切换同源：冻结配置写入 → flush → 为当前状态创建保护快照
    /// （恢复动作本身可撤销）→ 登记待恢复请求 → 重启应用。`VersionSwitchStartup`
    /// 在下次启动、任何配置读取之前消费该请求。冻结保持到进程退出，避免
    /// 退出前的一次后台写入盖掉刚登记的恢复点。
    func performConfigurationRestore(of manifest: ConfigurationSnapshotManifest) throws {
        guard !isSwitching else { throw VersionSwitchError.alreadyRunning }
        beginSwitching()
        phase = .preparingConfiguration
        do {
            try flushConfiguration()
            let context = ConfigurationSnapshotManager.SnapshotContext(
                sourceAppVersion: currentVersion(),
                sourceChannel: currentChannel(),
                targetVersion: currentVersion(),
                targetChannel: currentChannel(),
                intent: .configurationRestore,
                remoteClientIDs: remoteClientIDs(),
                mergedConfiguration: mergedConfiguration(),
                appRecovery: nil
            )
            try snapshotManager.verify(manifest)
            let protection = try snapshotManager.create(context: context, preserving: manifest.id)
            try pendingRestoreStore.save(PendingConfigurationRestore(
                snapshotID: manifest.id,
                transactionID: UUID(),
                requestedAt: Date(),
                restoreKeychain: true,
                targetVersion: currentVersion(),
                requiresTransaction: false,
                protectionID: protection.manifest.id
            ))
            scheduleRelaunch()
        } catch {
            pendingRestoreStore.clear()
            phase = nil
            endSwitching()
            throw error
        }
    }

    /// 恢复已登记但应用没有如期退出时的兜底：解除配置冻结，让用户继续
    /// 使用当前配置（恢复请求保留，下次启动仍会尝试回放）。
    func unfreezeAfterRestore() {
        phase = nil
        endSwitching()
    }

    private func runSwitch(
        to release: SoftwareRelease,
        intent: InstallationIntent,
        restoreSnapshot: ConfigurationSnapshotManifest?,
        prevalidatedPackage: VerifiedUpdatePackage?,
        initialPhase: VersionSwitchPhase
    ) async throws {
        var transaction = VersionSwitchTransaction(
            id: UUID(),
            sourceVersion: currentVersion(),
            sourceChannel: currentChannel(),
            targetVersion: release.version.description,
            targetChannel: release.isPrerelease ? .beta : .stable,
            intent: intent,
            startedAt: Date(),
            snapshotID: nil,
            restoreSnapshotID: restoreSnapshot?.id,
            phase: initialPhase,
            updatedAt: Date(),
            installationPath: applicationURL().resolvingSymlinksInPath().path
        )
        phase = initialPhase
        activeTransaction = transaction
        try? transactionStore.save(transaction)

        var package: VerifiedUpdatePackage?
        var didChangeChannel = false
        do {
            if let prevalidatedPackage {
                package = prevalidatedPackage
            } else {
                package = try await packageAcquirer(release)
            }
            transaction.phase = .verifyingPackage
            transaction.updatedAt = Date()
            try transactionStore.save(transaction)

            transaction.phase = .preparingConfiguration
            transaction.updatedAt = Date()
            phase = .preparingConfiguration
            activeTransaction = transaction
            try transactionStore.save(transaction)
            try flushConfiguration()

            transaction.phase = .snapshotting
            transaction.updatedAt = Date()
            phase = .snapshotting
            activeTransaction = transaction
            try transactionStore.save(transaction)

            // First the recovery ZIP (still needs the current bundle on
            // disk), then the configuration snapshot. Both sizes were part of
            // the disk-space estimate inside the snapshot manager.
            let sourceURL = applicationURL()
            if release.relation(to: currentVersion()) == .older {
                try copyRecoveryHelper(from: sourceURL)
            }
            let context = ConfigurationSnapshotManager.SnapshotContext(
                sourceAppVersion: currentVersion(),
                sourceChannel: currentChannel(),
                targetVersion: release.version.description,
                targetChannel: release.isPrerelease ? .beta : .stable,
                intent: intent,
                remoteClientIDs: remoteClientIDs(),
                mergedConfiguration: mergedConfiguration()
            )
            // Only the captured values cross actors. Keep writes frozen through
            // both archive creation and verification, even on cancellation.
            let archiveRoot = recovery.rootDirectory
            let root = snapshotManager.rootDirectory
            let config = snapshotManager.configDirectory
            let keychain = snapshotManager.keychainManager
            let snapshot = try await Task.detached(priority: .userInitiated) {
                let recovery = AppRecoveryManager(rootDirectory: archiveRoot)
                let manager = ConfigurationSnapshotManager(
                    rootDirectory: root, configDirectory: config, keychainManager: keychain, recovery: recovery
                )
                var input = context
                let prior = manager.loadSnapshots().compactMap(\.manifest.appRecovery)
                    .first { $0.sourceAppVersion == input.sourceAppVersion }
                let info = try recovery.createRecoveryZIP(appURL: sourceURL, version: input.sourceAppVersion, prior: prior)
                input.appRecovery = info
                return try manager.create(context: input, additionalBytes: info.size, preserving: restoreSnapshot?.id)
            }.value
            try Task.checkCancellation()
            transaction.snapshotID = snapshot.manifest.id
            transaction.updatedAt = Date()

            transaction.phase = .readyToInstall
            phase = .readyToInstall
            activeTransaction = transaction
            try transactionStore.save(transaction)

            // The channel preference follows the explicitly chosen release.
            // This happens strictly after the snapshot captured the original
            // value; a restore additionally reuses the protected channel.
            let targetChannel = restoreSnapshot?.sourceChannel ?? (release.isPrerelease ? .beta : .stable)
            applyChannelChange(targetChannel)
            didChangeChannel = true
            try flushConfiguration()

            if let restoreSnapshot {
                try pendingRestoreStore.save(PendingConfigurationRestore(
                    snapshotID: restoreSnapshot.id,
                    transactionID: transaction.id,
                    requestedAt: Date(),
                    restoreKeychain: true,
                    targetVersion: transaction.targetVersion,
                    requiresTransaction: true,
                    protectionID: snapshot.manifest.id
                ))
            }

            if intent == .manualDowngrade || (restoreSnapshot == nil && release.relation(to: currentVersion()) == .older) {
                let records = snapshotManager.loadSnapshots()
                if let record = records.first(where: { $0.manifest.id == snapshot.manifest.id }) {
                    snapshotManager.activate(record)
                }
            }

            transaction.phase = .replacingApplication
            transaction.updatedAt = Date()
            phase = .replacingApplication
            activeTransaction = transaction
            try transactionStore.save(transaction)
            guard let package else { throw VersionSwitchError.updaterLaunchFailed("package missing") }
            try installer(package, transaction.id)

            transaction.phase = .awaitingRelaunch
            transaction.updatedAt = Date()
            phase = .awaitingRelaunch
            activeTransaction = transaction
            try? transactionStore.save(transaction)
            terminateAfterInstall()
        } catch {
            if prevalidatedPackage == nil { updater.finishFailedInstall(error) }
            var failed = transaction
            failed.phase = .failed
            failed.updatedAt = Date()
            transactionStore.archive(failed)
            pendingRestoreStore.clear()
            if didChangeChannel {
                // The snapshot protected the original channel preference; an
                // install that never happened must not leave the new one.
                applyChannelChange(transaction.sourceChannel)
            }
            if let package {
                try? FileManager.default.removeItem(at: package.workingDirectory)
            }
            phase = nil
            activeTransaction = nil
            endSwitching()
            throw error
        }
    }

    /// Ships the standalone recovery helper next to the snapshots so a
    /// downgrade to a Version-Manager-less release keeps an external way back.
    private func copyRecoveryHelper(from app: URL) throws {
        let source = app.appendingPathComponent("Contents/MacOS/MacPilotRecovery")
        let directory = VersionManagerPaths.recoveryHelperDirectory(in: snapshotManager.rootDirectory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("MacPilotRecovery")
        let temporary = directory.appendingPathComponent(UUID().uuidString)
        defer { try? fileManager.removeItem(at: temporary) }
        guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
              fileManager.isExecutableFile(atPath: source.path) else { throw SoftwareUpdateError.updaterHelperMissing }
        try fileManager.copyItem(at: source, to: temporary)
        guard fileManager.isExecutableFile(atPath: temporary.path) else { throw SoftwareUpdateError.updaterHelperMissing }
        if fileManager.fileExists(atPath: destination.path) {
            guard try destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw SoftwareUpdateError.updaterHelperMissing
            }
            _ = try fileManager.replaceItemAt(destination, withItemAt: temporary, options: .usingNewMetadataOnly)
        } else {
            try fileManager.moveItem(at: temporary, to: destination)
        }
    }
}

/// Restarts the app after a standalone configuration restore. A detached
/// watcher waits for this instance to exit and reopens the bundle, so the
/// next launch consumes the pending restore before anything reads config.
enum AppSelfRelauncher {
    static func scheduleRelaunch(bundleURL: URL = Bundle.main.bundleURL) {
        let escapedPath = bundleURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let watcher = Process()
        watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        watcher.arguments = [
            "-c",
            "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open '\(escapedPath)'"
        ]
        watcher.standardOutput = FileHandle.nullDevice
        watcher.standardError = FileHandle.nullDevice
        try? watcher.run()
    }
}

/// Resolves whatever a previous version switch left behind. Runs at the very
/// start of app initialization, before the configuration store reads anything:
/// this is the only place a pending restore is allowed to touch files.
enum VersionSwitchStartup {
    struct Confirmation {
        let rootDirectory: URL
        let applicationURL: URL
        let transactionID: UUID

        func finish() {
            let store = VersionSwitchTransactionStore(rootDirectory: rootDirectory)
            guard var transaction = store.loadActive(), transaction.id == transactionID,
                  transaction.phase == .runningTarget else { return }
            UpdateSuccessTokenStore.complete(
                rootDirectory: rootDirectory, transaction: transaction, applicationURL: applicationURL
            )
            transaction.phase = .completed
            transaction.updatedAt = Date()
            store.archive(transaction)
        }
    }

    @MainActor @discardableResult
    static func run(
        rootDirectory: URL = VersionManagerPaths.rootDirectory,
        configDirectory: URL = VersionManagerPaths.configurationDirectory,
        runningVersion: String = AppVersionInfo.current().version,
        applicationURL: URL = Bundle.main.bundleURL,
        applyPreferences: Bool = true
    ) -> Confirmation? {
        let store = VersionSwitchTransactionStore(rootDirectory: rootDirectory)
        let pendingStore = PendingConfigurationRestoreStore(rootDirectory: rootDirectory)
        let active = store.loadActive()
        if var transaction = active {
            // Another installed copy shares our Application Support directory.
            if let path = transaction.installationPath,
               path != applicationURL.resolvingSymlinksInPath().path { return nil }
            guard [.replacingApplication, .awaitingRelaunch, .runningTarget].contains(transaction.phase),
                  transaction.targetVersion == runningVersion else {
                pendingStore.clear()
                transaction.phase = .failed
                transaction.updatedAt = Date()
                store.archive(transaction)
                DiagnosticLog.write("SoftwareUpdate", "Switch to \(transaction.targetVersion) did not complete")
                return nil
            }
        }

        func rejectRestore() {
            pendingStore.clear()
            if var transaction = active {
                transaction.phase = .failed
                transaction.updatedAt = Date()
                store.archive(transaction)
            }
        }

        if var pending = pendingStore.load() {
            // Legacy standalone requests have neither a target nor an active transaction.
            let matches = active.map {
                $0.id == pending.transactionID && $0.restoreSnapshotID == pending.snapshotID
            } ?? (pending.requiresTransaction != true && !FileManager.default.fileExists(atPath: store.activeURL.path))
            guard matches, pending.targetVersion == nil || pending.targetVersion == runningVersion else {
                rejectRestore()
                return nil
            }
            let manager = ConfigurationSnapshotManager(rootDirectory: rootDirectory, configDirectory: configDirectory)
            // If the process died between writes, undo the interrupted
            // operation before any model reads the half-restored configuration.
            let interrupted = pending.applying == true
            let sourceID = interrupted ? pending.protectionID : pending.snapshotID
            guard let sourceID, let record = manager.loadSnapshots().first(where: { $0.manifest.id == sourceID }) else {
                rejectRestore()
                return nil
            }
            do {
                if !interrupted {
                    pending.applying = true
                    try pendingStore.save(pending)
                }
                try manager.restore(
                    record.manifest, applyPreferences: applyPreferences, restoreKeychain: pending.restoreKeychain
                )
                if interrupted {
                    rejectRestore()
                    DiagnosticLog.write("SoftwareUpdate", "Reverted an interrupted configuration restore")
                    return nil
                }
                pendingStore.clear()
            } catch {
                rejectRestore()
                DiagnosticLog.write("SoftwareUpdate", "Version switch restore failed: \(error.localizedDescription)")
                return nil
            }
        } else if FileManager.default.fileExists(atPath: pendingStore.fileURL.path) ||
                    (active?.restoreSnapshotID != nil && active?.phase != .runningTarget) {
            rejectRestore()
            return nil
        }

        guard var transaction = active else { return nil }
        transaction.phase = .runningTarget
        transaction.updatedAt = Date()
        do { try store.save(transaction) } catch { return nil }
        return Confirmation(rootDirectory: rootDirectory, applicationURL: applicationURL, transactionID: transaction.id)
    }
}
