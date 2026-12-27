import Foundation
import Testing
@testable import MacPilotDisplayControlCore

struct DisplayTopologyLifecycleTests {
    @Test func onlineInactivePanelStillOffersItsOwnRestoreAction() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.driver.afterDisable = {
            for (name, id) in [("two", UInt32(2)), ("other", UInt32(3))] {
                f.driver.current.append(.init(uuid: name, displayID: id, name: name, isBuiltIn: false,
                    isVirtual: false, isOnline: true, isActive: false, isMain: false, width: 1920, height: 1080))
            }
        }
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        let rows = f.controller.response().displays
        let row = try #require(rows.first { $0.uuid == "two" })
        #expect(row.isOnline && !row.isActive && row.isOwned)
        #expect(rows.filter(\.isOwned).map(\.uuid) == ["two"])
        #expect(try f.store.load()?.disabledDisplayUUIDs == ["two"])
    }

    @Test(arguments: [DisplayControlCommand.disable, .keepOnly])
    func aPanelThatComesBackBeforeConfirmationCannotBeReportedAsDisabled(_ command: DisplayControlCommand) throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let second = f.driver.current[1]
        f.controller.handle(.init(command: command, targetUUID: command == .disable ? "two" : "one", generation: f.generation))
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        f.driver.current.append(second)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true))
        #expect(f.controller.response().state != .active)
        #expect(f.controller.response().confirmationDeadline == nil)
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.controller.response().isRestorationComplete)
        #expect(f.driver.enabledUUIDs == ["two"])
        #expect(try f.store.load() == nil)
    }

    @Test func keepOnlyCannotRenewAfterTheChosenPanelLosesMainStatus() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.controller.handle(.init(command: .keepOnly, targetUUID: "two", generation: f.generation))
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true))
        #expect(f.driver.mainUUIDs == ["two"])
        #expect(f.controller.response().state == .active)
        f.driver.current.append(.init(uuid: "new", displayID: 3, name: "new", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1280, height: 720))
        #expect(f.driver.setMain(f.driver.current[1]))
        f.controller.handle(.init(command: .heartbeat, generation: f.generation))
        #expect(f.controller.response().state != .active)
        #expect(f.driver.current.contains { $0.uuid == "one" && $0.isUsable })
        #expect(!f.driver.enabledUUIDs.contains("new"))
    }

    @Test func partialRestoreLeavesOnlyTheOtherPanelsUnderControl() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.driver.current.append(.init(uuid: "three", displayID: 3, name: "three", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1280, height: 720))
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation))
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true))
        f.controller.handle(.init(command: .restore, targetUUID: "three", generation: f.generation))
        f.controller.handle(.init(command: .heartbeat, generation: f.generation))
        #expect(f.controller.response().state == .active)
        #expect(try f.store.load()?.disabledDisplayUUIDs == ["two"])
        f.controller.releaseControl()
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.controller.response().isRestorationComplete)
        #expect(Set(f.driver.current.filter(\.isUsable).map(\.uuid)) == ["one", "two", "three"])
    }

    @Test func aNewOutputEndsKeepOnlyWithoutDisablingTheNewArrival() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation))
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true))
        f.driver.current.append(.init(uuid: "new", displayID: 3, name: "new", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1280, height: 720))
        f.controller.expireLeases()
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.controller.response().isRestorationComplete)
        #expect(!f.driver.enabledUUIDs.contains("new"))
        #expect(f.driver.current.filter(\.isUsable).count == 3)
    }

    @Test func addingAVirtualDisplayCannotRemainActiveAfterItDisappears() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.controller.handle(.init(command: .prepareVirtual, virtualSpec: .init(width: 1920, height: 1080),
            generation: f.generation, remoteSessionID: "tablet", policy: .remoteVirtualWithPhysical))
        f.controller.handle(.init(command: .confirmVirtual, generation: f.generation,
            remoteSessionID: "tablet", confirmed: true))
        #expect(f.controller.response().state == .active)
        f.driver.current.removeAll { $0.isVirtual }
        f.controller.handle(.init(command: .heartbeat, generation: f.generation, remoteSessionID: "tablet"))
        #expect(f.controller.response().state != .active)
        #expect(f.driver.enabledUUIDs.isEmpty)
    }

    @Test func failedFirstJournalWriteCannotPermanentlyBlockTheNextAttempt() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        try Data().write(to: f.root)
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        #expect(!f.controller.response().helperReady)
        #expect(f.driver.enabledUUIDs.isEmpty)
        try FileManager.default.removeItem(at: f.root)
        f.controller.expireLeases()
        #expect(f.controller.response().helperReady)
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        #expect(try f.store.load()?.disabledDisplayUUIDs == ["two"])
    }

    @Test func delayedDisableReadbackDoesNotUndoAValidChange() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.driver.lagNextDisable = true
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        #expect(try f.store.load()?.disabledDisplayUUIDs == ["two"])
        #expect(f.driver.enabledUUIDs == ["two"])
        f.controller.releaseControl()
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
        #expect(try f.store.load() == nil)
    }

    @Test func keepingAPhysicalScreenDoesNotDisableAnUnownedVirtualDesktop() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.driver.current.append(.init(uuid: "other", displayID: 3, name: "other", isBuiltIn: false,
            isVirtual: true, isOnline: true, isActive: true, isMain: false, width: 1280, height: 720))
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation))
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        #expect(f.driver.current.contains { $0.uuid == "other" && $0.isUsable })
        #expect(f.driver.enabledUUIDs == ["two"])
        #expect(try f.store.load()?.disabledDisplayUUIDs == ["two"])
        // Quitting the owner of that desktop must not strand the helper
        // waiting for an output MacPilot neither owned nor disabled.
        f.driver.current.removeAll { $0.uuid == "other" }
        f.controller.releaseControl()
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.controller.response().isRestorationComplete)
        #expect(!f.driver.enabledUUIDs.contains("other"))
        #expect(try f.store.load() == nil)
    }

    @Test func rowReleaseAfterLeaseExpiryRestoresAllScreensBeforeTheNextTick() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.driver.current.append(.init(uuid: "three", displayID: 3, name: "three", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1280, height: 720))
        let now = Date()
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation), now: now)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true), now: now)
        #expect(f.controller.response().state == .active)
        f.controller.handle(.init(command: .restore, targetUUID: "two", generation: f.generation),
            now: now.addingTimeInterval(DisplayRemoteLease.lifetime + 1))
        #expect(Set(f.driver.current.filter(\.isUsable).map(\.uuid)) == ["one", "two", "three"])
        #expect(try f.store.load()?.phase == .complete)
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.controller.response().isRestorationComplete)
    }

    @Test func anUnrelatedOutputCannotSubstituteForTheChosenScreenMidChange() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.driver.afterDisable = {
            f.driver.current.removeAll { $0.uuid == "one" }
            f.driver.current.append(.init(uuid: "new", displayID: 3, name: "new", isBuiltIn: false,
                isVirtual: false, isOnline: true, isActive: true, isMain: true, width: 1280, height: 720))
        }
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation))
        #expect(f.controller.response().confirmationDeadline == nil)
        #expect(f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
        #expect(!f.driver.enabledUUIDs.contains("new"))
        #expect(try f.store.load()?.isComplete == true)
    }

    @Test func aStaleRowRestoreCannotReleaseANewerControlSession() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let old = f.generation
        f.controller.releaseControl()
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        f.controller.handle(.init(command: .restore, targetUUID: "two", generation: old))
        #expect(f.controller.response().message == DisplayControlMessageCode.staleGeneration.rawValue)
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        #expect(try f.store.load()?.disabledDisplayUUIDs == ["two"])
        #expect(f.driver.enabledUUIDs == ["two"])
    }

    @Test func replacingTheRetainedPanelCannotRenewTheLeaseOnAnUnrelatedOutput() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation))
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true))
        #expect(f.controller.response().state == .active)
        f.driver.current = [.init(uuid: "replacement", displayID: 1, name: "replacement", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: true, width: 1280, height: 720)]
        f.controller.handle(.init(command: .heartbeat, generation: f.generation))
        #expect(f.controller.response().state == .recoveryRequired)
        #expect(f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
        #expect(!f.driver.enabledUUIDs.contains("one"))
        #expect(!f.driver.enabledUUIDs.contains("replacement"))
        #expect(try f.store.load()?.pendingRestoreUUIDs == ["one"])
    }

    @Test func aRowRetryNeverReactivatesAReleasedTransaction() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.driver.current.append(.init(uuid: "three", displayID: 3, name: "three", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1280, height: 720))
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation))
        f.driver.failEnables = true
        f.controller.releaseControl()
        #expect(f.controller.response().state == .idle)
        f.driver.failEnables = false
        f.driver.failEnableUUID = "three"
        f.controller.handle(.init(command: .restore, targetUUID: "two", generation: f.generation))
        #expect(f.controller.response().state == .idle)
        #expect(f.controller.response().message == DisplayControlMessageCode.recoveryIncomplete.rawValue)
        #expect(try f.store.load()?.phase == .restoringDisplays)
        #expect(try f.store.load()?.pendingRestoreUUIDs == ["three"])
        f.driver.failEnableUUID = nil
        f.controller.expireLeases()
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(try f.store.load() == nil)
    }

    @Test func releaseWithNoUsablePhysicalOutputStaysInRecovery() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        f.driver.current.removeAll()
        f.driver.failEnables = true
        f.controller.releaseControl()
        #expect(f.controller.response().state == .recoveryRequired)
        #expect(try f.store.load()?.manualOverride == true)
        let journal = try #require(try f.store.load())
        #expect(Set(journal.pendingRestoreUUIDs) == ["one", "two"])
    }

    @Test func aDisplayConfigurationIsNeverCancelledAfterCommit() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let bridge = try String(contentsOf: root.appendingPathComponent(
            "Sources/MacPilotDisplayBridge/MacPilotDisplayBridge.m"), encoding: .utf8)
        let commit = try #require(bridge.range(of: "CGCompleteDisplayConfiguration(config,"))
        #expect(bridge[..<commit.lowerBound].contains("CGCancelDisplayConfiguration(config)"))
        #expect(!bridge[commit.upperBound...].contains("CGCancelDisplayConfiguration(config)"))
    }

    @Test func restartRetainsCreationIntentWhenUUIDCommitFailedAndAnUnclaimedVirtualRemains() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .remoteVirtualOnly,
            originalDisplays: f.driver.current)
        journal.remoteSessionID = "tablet"
        journal.virtualSpec = .init(width: 1920, height: 1080)
        journal.phase = .creatingVirtual
        try f.store.save(journal)
        f.driver.current.append(.init(uuid: "unclaimed", displayID: 3, name: "unclaimed", isBuiltIn: false,
            isVirtual: true, isOnline: true, isActive: true, isMain: false, width: 1920, height: 1080))
        f.controller.recoverAtStartup()
        #expect(f.controller.response().state == .recoveryRequired)
        #expect(f.controller.response().message == DisplayControlMessageCode.orphanVirtualDisplay.rawValue)
        #expect(try f.store.load()?.isComplete == false)
        #expect(f.driver.destroyCount == 0)
        f.controller.restoreAll()
        #expect(try f.store.load()?.isComplete == false)
        f.driver.current.removeAll { $0.uuid == "unclaimed" }
        f.controller.restoreAll()
        #expect(try f.store.load()?.isComplete == true)
    }

    @Test func readinessTimeoutKeepsTheCreatedUUIDAndPhysicalDisplays() throws {
        let f = LifecycleFixture(readinessTimeout: 0)
        defer { f.removeFiles() }
        f.driver.hiddenVirtual = true
        f.controller.handle(.init(command: .prepareVirtual, virtualSpec: .init(width: 1920, height: 1080),
            generation: f.generation, remoteSessionID: "tablet", policy: .remoteVirtualOnly))
        #expect(try f.store.load()?.virtualDisplayUUID == "virtual")
        #expect(try f.store.load()?.phase == .creatingVirtual)
        #expect(f.controller.response().state == .recoveryRequired)
        #expect(f.driver.current.filter { !$0.isVirtual && $0.isUsable }.count == 2)
    }

    @Test func failedUUIDCommitBlocksFurtherChangesAndRetainsTheKnownTarget() throws {
        let f = LifecycleFixture(beforeSave: { journal in
            if journal.virtualDisplayUUID != nil { throw DisplayRecoveryJournalStore.StoreError.writeVerificationFailed }
        })
        defer { f.removeFiles() }
        f.driver.allowVirtualDestruction = false
        f.controller.handle(.init(command: .prepareVirtual, virtualSpec: .init(width: 1920, height: 1080),
            generation: f.generation, remoteSessionID: "tablet", policy: .remoteVirtualOnly))
        #expect(f.controller.response().virtualDisplayUUID == "virtual")
        #expect(f.controller.response().state == .recoveryRequired)
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        #expect(f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
        #expect(f.controller.response().state == .recoveryRequired)
        #expect(try f.store.load()?.phase == .creatingVirtual)
    }

    @Test func aMissingDisplayDoesNotStopRestoringOtherPendingDisplays() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let originals = f.driver.current
        f.driver.current.removeAll()
        f.driver.failEnableUUID = "one"
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .localPhysical, originalDisplays: originals)
        journal.disabledDisplayUUIDs = ["one", "two"]
        journal.pendingRestoreUUIDs = ["one", "two"]
        try f.store.save(journal)
        f.controller.recoverAtStartup()
        #expect(f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
        #expect(try f.store.load()?.pendingRestoreUUIDs == ["one"])
        #expect(f.controller.response().state == .recoveryRequired)
    }

    @Test func disconnectedScreenDoesNotBlockRestoringTheOnlineLayoutOrCauseRepeatedWrites() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let right = DisplayControlDisplay(uuid: "two", displayID: 2, name: "two", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1920, height: 1080, originX: 1920)
        let missing = DisplayControlDisplay(uuid: "three", displayID: 3, name: "three", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1920, height: 1080, originX: -1920)
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .localPhysical,
            originalDisplays: [f.driver.current[0], right, missing])
        journal.disabledDisplayUUIDs = ["three"]
        try f.store.save(journal)
        f.driver.failEnableUUID = "three"
        f.controller.releaseControl()
        #expect(Set(f.driver.layoutUUIDs) == ["one", "two"])
        #expect(try f.store.load()?.pendingRestoreUUIDs == ["three"])
        f.driver.current[1] = right
        f.controller.expireLeases()
        #expect(f.driver.layoutUUIDs.count == 2)
        #expect(!f.controller.response().isRestorationComplete)
    }

    @Test func releasePersistsTheRevokedSessionAfterTransientStorageFailureWithoutAJournal() throws {
        let f = LifecycleFixture(beforeSave: { _ in throw DisplayRecoveryJournalStore.StoreError.writeVerificationFailed })
        defer { f.removeFiles() }
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation,
            remoteSessionID: "tablet", policy: .remotePhysical))
        #expect(try f.store.load() == nil)
        let override = DisplaySessionOverrideStore(fileURL: f.root.appendingPathComponent("override.json"))
        try FileManager.default.createDirectory(at: override.fileURL, withIntermediateDirectories: true)
        f.controller.releaseControl()
        #expect(f.controller.response().state == .recoveryRequired)
        try FileManager.default.removeItem(at: override.fileURL)
        f.controller.expireLeases()
        #expect(try override.load() == "tablet")
        #expect(f.controller.response().isRestorationComplete)
        #expect(f.driver.enabledUUIDs.isEmpty)
    }

    @Test func explicitReleaseKeepsDisconnectedDisplayRecoveryPendingUntilReconnect() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let originals = f.driver.current
        f.driver.current.removeAll { $0.uuid == "two" }
        f.driver.failEnableUUID = "two"
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .localPhysical,
            originalDisplays: originals)
        journal.disabledDisplayUUIDs = ["two"]
        journal.pendingRestoreUUIDs = ["two"]
        journal.phase = .restoringDisplays
        try f.store.save(journal)

        f.controller.recoverAtStartup()
        #expect(f.controller.response().state == .recoveryRequired)

        f.controller.handle(.init(command: .restore))
        #expect(f.controller.response().state == .idle)
        #expect(f.controller.response().message == DisplayControlMessageCode.recoveryIncomplete.rawValue)
        #expect(try f.store.load()?.pendingRestoreUUIDs == ["two"])
        #expect(try f.store.load()?.manualOverride == true)

        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.controller.response().state == .idle)
        #expect(try f.store.load()?.pendingRestoreUUIDs == ["two"])

        f.driver.failEnableUUID = nil
        f.controller.expireLeases(now: Date())
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
        #expect(f.controller.response().state == .idle)
        #expect(try f.store.load() == nil)
    }

    @Test func rejectedEnableOfAnOnlinePanelRemainsAVisibleRecoveryFailure() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let originals = f.driver.current
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation))
        f.driver.current.append(.init(uuid: "two", displayID: 2, name: "two", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: false, isMain: false, width: 1920, height: 1080))
        f.driver.failEnableUUID = "two"
        f.controller.releaseControl()
        #expect(f.controller.response().state == .recoveryRequired)
        #expect(try f.store.load()?.pendingRestoreUUIDs == ["two"])
        f.driver.current = originals
        f.controller.expireLeases()
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.controller.response().isRestorationComplete)
        #expect(try f.store.load() == nil)
    }

    @Test func aMirrorOfTheVirtualScreenCannotBeItsOnlyRecoveryOutput() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let original = f.driver.current[1]
        let desktop = DisplayControlDisplay(uuid: "desktop", displayID: 4, name: "desktop", isBuiltIn: false,
            isVirtual: true, isOnline: true, isActive: true, isMain: true, width: 1920, height: 1080)
        let virtual = DisplayControlDisplay(uuid: "virtual", displayID: 3, name: "virtual", isBuiltIn: false,
            isVirtual: true, isOnline: true, isActive: true, isMain: false, width: 1920, height: 1080, isOwned: true)
        f.driver.current = [.init(uuid: "two", displayID: 2, name: "two", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1920, height: 1080,
            mirrorMasterUUID: "virtual"), virtual, desktop]
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .remoteVirtualOnly,
            originalDisplays: [original, desktop])
        journal.remoteSessionID = "session"
        journal.virtualDisplayUUID = virtual.uuid
        journal.phase = .active
        try f.store.save(journal)
        f.controller.releaseControl()
        #expect(f.driver.destroyCount == 0)
        #expect(f.controller.response().state == .recoveryRequired)
        f.driver.current[0] = original
        f.controller.expireLeases()
        f.controller.expireLeases(now: Date().addingTimeInterval(2))
        #expect(f.driver.destroyCount == 1)
        #expect(f.controller.response().isRestorationComplete)
    }

    @Test func virtualConfirmationCapturesDisplaysAttachedAfterPreparation() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .prepareVirtual, virtualSpec: .init(width: 1920, height: 1080),
            generation: f.generation, remoteSessionID: "tablet", policy: .remoteVirtualOnly), now: now)
        f.driver.current.append(.init(uuid: "three", displayID: 4, name: "three", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1920, height: 1080))
        f.controller.handle(.init(command: .confirmVirtual, generation: f.generation,
            remoteSessionID: "tablet", confirmed: true), now: Date())
        #expect(try f.store.load()?.originalDisplays.contains { $0.uuid == "three" } == true)
        #expect(!f.driver.current.contains { $0.uuid == "three" })
        f.controller.restoreAll()
        #expect(f.driver.current.contains { $0.uuid == "three" && $0.isUsable })
    }

    @Test func virtualIdentityIsDurableBeforeReadinessIsChecked() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        var observed = false
        f.driver.afterCreationEnumeration = {
            observed = (try? f.store.load()?.virtualDisplayUUID) == "virtual"
        }
        f.controller.handle(.init(command: .prepareVirtual, virtualSpec: .init(width: 1920, height: 1080),
            generation: f.generation, remoteSessionID: "tablet", policy: .remoteVirtualWithPhysical))
        #expect(observed)
    }

    @Test func anotherSessionCannotConfirmPhysicalControl() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation,
            remoteSessionID: "tablet", policy: .remotePhysical), now: now)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation,
            remoteSessionID: "other-tablet", confirmed: true), now: now.addingTimeInterval(1))
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        #expect(try f.store.load()?.confirmationDeadline != nil)
    }

    @Test func newlyAttachedTargetIsJournaledBeforeItIsDisabled() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation), now: now)
        f.driver.current.append(.init(uuid: "three", displayID: 3, name: "three", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false, width: 1920, height: 1080))
        f.controller.handle(.init(command: .disable, targetUUID: "three", generation: f.generation), now: now)
        #expect(!f.driver.current.contains { $0.uuid == "three" })
        #expect(try f.store.load()?.originalDisplays.contains { $0.uuid == "three" } == true)
    }

    @Test func oldSystemSessionReconcilesUsableDisplaysWithoutReusingOldNumericIDs() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .localPhysical,
            originalDisplays: f.driver.current)
        journal.systemSessionID = "previous-login"
        journal.disabledDisplayUUIDs = ["two"]
        try f.store.save(journal)
        f.controller.recoverAtStartup()
        #expect(try f.store.load()?.isComplete == true)
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.controller.response().state == .idle)
    }

    @Test func sessionLocalFallbackIdentityCannotAuthorizeCrossSessionRecoveryEffects() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let ambiguous = "cg-00000001-1234-5678-00000000"
        let original = DisplayControlDisplay(uuid: ambiguous, displayID: 1, name: "original panel",
            isBuiltIn: false, isVirtual: false, isOnline: true, isActive: true, isMain: true,
            width: 1920, height: 1080)
        let other = f.driver.current[1]
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .localPhysical,
            originalDisplays: [original, other])
        journal.systemSessionID = "previous-login"
        journal.disabledDisplayUUIDs = [ambiguous]
        journal.pendingRestoreUUIDs = [ambiguous]
        try f.store.save(journal)
        // A same-model panel can reuse the fallback identity and numeric ID.
        f.driver.current = [DisplayControlDisplay(uuid: ambiguous, displayID: 1, name: "different panel",
            isBuiltIn: false, isVirtual: false, isOnline: true, isActive: false, isMain: false,
            width: 1920, height: 1080), other]
        f.controller.recoverAtStartup()
        #expect(!f.driver.enabledUUIDs.contains(ambiguous))
        #expect(!f.driver.mainUUIDs.contains(ambiguous))
        #expect(!f.driver.layoutUUIDs.contains(ambiguous))
        #expect(try f.store.load()?.pendingRestoreUUIDs.contains(ambiguous) == true)
        #expect(f.controller.response().state == .recoveryRequired)
    }

    @Test func usableSessionLocalIdentityCannotBeReboundByOtherwiseSuccessfulRecovery() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let ambiguous = "cg-00000002-1234-5678-00000000"
        let stableMain = f.driver.current[0]
        let reusedPanel = DisplayControlDisplay(uuid: ambiguous, displayID: 2, name: "reused panel",
            isBuiltIn: false, isVirtual: false, isOnline: true, isActive: true, isMain: false,
            width: 1920, height: 1080)
        f.driver.current = [stableMain, reusedPanel]
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .localPhysical,
            originalDisplays: f.driver.current)
        journal.systemSessionID = "previous-login"
        // Nothing needs enabling: the unsafe path used to mark this journal
        // complete and replace its session binding after restoring the stable main.
        try f.store.save(journal)
        f.controller.recoverAtStartup()
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        let retained = try #require(try f.store.load())
        #expect(retained.systemSessionID == "previous-login")
        #expect(!retained.isComplete)
        #expect(f.driver.enabledUUIDs.isEmpty)
        #expect(!f.driver.mainUUIDs.contains(ambiguous))
        #expect(!f.driver.layoutUUIDs.contains(ambiguous))
        #expect(f.controller.response().state == .recoveryRequired)
    }

    @Test func unconfirmedLocalChangeRollsBackAtItsDeadline() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation), now: now)
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        #expect(!f.driver.current.contains { $0.uuid == "two" })
        f.controller.expireLeases(now: now.addingTimeInterval(16))
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.controller.response().state == .idle)
        #expect(f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
        #expect(try f.store.load() == nil)
    }

    @Test func confirmedLocalControlStillRestoresWhenTheGUILeaseExpires() {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation), now: now)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true), now: now)
        #expect(f.controller.response().state == .active)
        f.controller.expireLeases(now: now.addingTimeInterval(DisplayRemoteLease.lifetime + 1))
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.controller.response().state == .idle)
        #expect(f.driver.current.count == 2)
    }

    @Test func virtualOnlyRequiresTwoStagesAndRestoresPhysicalBeforeVirtualRemoval() {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .prepareVirtual, virtualSpec: .init(width: 1920, height: 1080),
            generation: f.generation, remoteSessionID: "tablet", policy: .remoteVirtualOnly), now: now)
        let prepared = f.controller.response()
        #expect(prepared.state == .awaitingVirtualConfirmation)
        #expect(f.driver.current.filter { !$0.isVirtual && $0.isUsable }.count == 2)
        f.controller.handle(.init(command: .confirmVirtual, generation: prepared.generation,
            remoteSessionID: "tablet", confirmed: true), now: now)
        let changed = f.controller.response()
        #expect(changed.state == .awaitingKeepConfirmation)
        #expect(f.driver.current.filter(\.isUsable).count == 1)
        #expect(f.driver.current.first?.isVirtual == true)
        f.controller.handle(.init(command: .restore), now: now)
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.controller.response().state == .idle)
        #expect(f.driver.current.filter { !$0.isVirtual && $0.isUsable }.count == 2)
        #expect(f.driver.physicalWasUsableAtVirtualDestruction)
    }

    @Test func remotePhysicalControlEstablishesAndRenewsItsOwnSessionLease() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation,
            remoteSessionID: "tablet", policy: .remotePhysical), now: now)
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        let journal = try #require(try f.store.load())
        #expect(journal.remoteSessionID == "tablet")
        f.controller.handle(.init(command: .heartbeat, generation: f.generation,
            remoteSessionID: "tablet"), now: now.addingTimeInterval(1))
        f.controller.expireLeases(now: now.addingTimeInterval(2))
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        f.controller.handle(.init(command: .heartbeat, generation: f.generation), now: now.addingTimeInterval(3))
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.controller.response().state == .idle)
    }

    @Test func lateHeartbeatAfterLeaseExpiryCannotReviveControlBeforeTimerTick() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation,
            remoteSessionID: "tablet", policy: .remotePhysical), now: now)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, remoteSessionID: "tablet", confirmed: true),
            now: now.addingTimeInterval(1))
        f.controller.handle(.init(command: .heartbeat, generation: f.generation, remoteSessionID: "tablet"),
            now: now.addingTimeInterval(DisplayRemoteLease.lifetime + 1))

        #expect(f.controller.response().state == .recovering)
        #expect(try f.store.load()?.phase == .complete)
        #expect(try DisplaySessionOverrideStore(fileURL: f.root.appendingPathComponent("override.json")).load() == "tablet")
    }

    @Test func expiredLeaseRejectsOldKeepOnlyBeforeItCanChangeTopology() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.driver.current.append(.init(uuid: "three", displayID: 3, name: "three", isBuiltIn: false,
            isVirtual: false, isOnline: true, isActive: true, isMain: false,
            width: 1920, height: 1080, isOwned: false))
        f.controller.handle(.init(command: .keepOnly, targetUUID: "one", generation: f.generation,
            remoteSessionID: "tablet", policy: .remotePhysical), now: now)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, remoteSessionID: "tablet", confirmed: true), now: now)
        f.controller.handle(.init(command: .heartbeat, generation: f.generation, remoteSessionID: "tablet"),
            now: now.addingTimeInterval(1))

        f.controller.handle(.init(command: .keepOnly, targetUUID: "two", generation: f.generation,
            remoteSessionID: "tablet", policy: .remotePhysical), now: now.addingTimeInterval(DisplayRemoteLease.lifetime + 2))

        #expect(f.controller.response().state == .recovering)
        #expect(try f.store.load()?.isComplete == true)
        #expect(f.driver.current.filter { !$0.isVirtual && $0.isUsable }.count == 3)
    }

    @Test func noJournalHeartbeatCannotAcquireControl() {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        f.controller.handle(.init(command: .heartbeat, generation: f.generation, remoteSessionID: "tablet"))
        #expect(f.controller.response().state == .idle)
        #expect(f.controller.response().message == DisplayControlMessageCode.userOverride.rawValue)
        #expect((try? f.store.load()) == nil)
    }

    @Test func recoveryRequiredHeartbeatCannotExtendTheLeaseOrReuseOldGeneration() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        let originals = f.driver.current
        f.driver.current.removeAll { $0.uuid == "two" }
        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .remotePhysical, originalDisplays: originals)
        journal.remoteSessionID = "tablet"
        journal.remoteLeaseExpiresAt = now.addingTimeInterval(30)
        journal.disabledDisplayUUIDs = ["two"]
        journal.pendingRestoreUUIDs = ["two"]
        journal.phase = .restoringDisplays
        try f.store.save(journal)
        f.driver.failEnables = true
        f.controller.recoverAtStartup()
        #expect(f.controller.response().state == .recoveryRequired)

        f.controller.handle(.init(command: .heartbeat, generation: journal.generation,
            remoteSessionID: "tablet"), now: now.addingTimeInterval(3))

        f.controller.handle(.init(command: .disable, targetUUID: "one", generation: journal.generation),
            now: now.addingTimeInterval(4))

        #expect(f.controller.response().state == .recoveryRequired)
        #expect(try f.store.load()?.remoteLeaseExpiresAt == journal.remoteLeaseExpiresAt)
        #expect(try f.store.load()?.phase == .restoringDisplays)
        #expect(!f.driver.current.contains { $0.uuid == "one" && !$0.isUsable })
        #expect(try DisplaySessionOverrideStore(fileURL: f.root.appendingPathComponent("override.json")).load() == "tablet")
    }

    @Test func completedJournalWaitsForRestoredTopologyToStayValid() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation), now: now)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true), now: now)
        f.controller.handle(.init(command: .restore), now: now.addingTimeInterval(1))
        #expect(try f.store.load()?.isComplete == true)

        f.driver.current.removeAll { $0.uuid == "two" }
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))

        #expect(f.controller.response().state == .recoveryRequired)
        #expect(try f.store.load()?.phase == .restoringDisplays)
    }

    @Test func stableRestoreAcceptsTheSameDisplayUUIDAfterItsNumericIDChanges() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: f.generation), now: now)
        f.controller.handle(.init(command: .confirmChange, generation: f.generation, confirmed: true), now: now)
        f.controller.handle(.init(command: .restore), now: now.addingTimeInterval(1))
        let originalMain = try #require(f.driver.current.first(where: { $0.uuid == "one" }))
        f.driver.current[0] = .init(uuid: originalMain.uuid, displayID: 9, name: originalMain.name,
            isBuiltIn: originalMain.isBuiltIn, isVirtual: originalMain.isVirtual,
            isOnline: originalMain.isOnline, isActive: originalMain.isActive, isMain: originalMain.isMain,
            width: originalMain.width, height: originalMain.height, isOwned: originalMain.isOwned,
            originX: originalMain.originX, originY: originalMain.originY)

        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))

        #expect(f.controller.response().state == .idle)
        #expect(try f.store.load() == nil)
    }

    @Test func failedPhysicalRestoreNeverDestroysTheSoleVirtualOutput() {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let now = Date()
        f.controller.handle(.init(command: .prepareVirtual, virtualSpec: .init(width: 1920, height: 1080),
            generation: f.generation, remoteSessionID: "tablet", policy: .remoteVirtualOnly), now: now)
        f.controller.handle(.init(command: .confirmVirtual, generation: f.generation,
            remoteSessionID: "tablet", confirmed: true), now: now)
        f.driver.failEnables = true
        f.controller.handle(.init(command: .restore), now: now)
        #expect(f.controller.response().state == .recoveryRequired)
        #expect(f.driver.current.contains { $0.isVirtual && $0.isUsable })
        #expect(f.driver.destroyCount == 0)
    }

    @Test func restoreRetriesAnOriginalActiveDisplayEvenAfterItsPendingEntryWasCleared() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let originalMain = f.driver.current[0]
        let external = f.driver.current[1]
        f.driver.current = [external]

        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .localPhysical,
            originalDisplays: [originalMain, external])
        journal.phase = .restoringDisplays
        try f.store.save(journal)

        f.controller.handle(.init(command: .restore))
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))

        #expect(f.controller.response().state == .idle)
        #expect(f.driver.current.contains { $0.uuid == originalMain.uuid && $0.isUsable && $0.isMain })
        #expect(try f.store.load() == nil)
    }

    @Test func failedRetryKeepsMissingOriginalDisplayJournaledForAnotherAttempt() throws {
        let f = LifecycleFixture()
        defer { f.removeFiles() }
        let originalMain = f.driver.current[0]
        let external = f.driver.current[1]
        f.driver.current = [external]
        f.driver.failEnables = true

        var journal = DisplayRecoveryJournal(generation: UUID(), policy: .remoteVirtualOnly,
            originalDisplays: [originalMain, external])
        journal.phase = .restoringDisplays
        journal.remoteSessionID = "tablet"
        journal.virtualDisplayUUID = "virtual"
        f.driver.current.append(.init(uuid: "virtual", displayID: 3, name: "virtual", isBuiltIn: false,
            isVirtual: true, isOnline: true, isActive: true, isMain: false,
            width: 1920, height: 1080, isOwned: true))
        try f.store.save(journal)

        f.controller.handle(.init(command: .restore))

        #expect(f.controller.response().state == .recoveryRequired)
        #expect(f.driver.current.contains { $0.uuid == "virtual" && $0.isUsable })
        #expect(f.driver.destroyCount == 0)
        let saved = try #require(try f.store.load())
        #expect(saved.disabledDisplayUUIDs.contains(originalMain.uuid))
        #expect(saved.pendingRestoreUUIDs.contains(originalMain.uuid))
        #expect(saved.pendingRestoreUUIDs.allSatisfy(saved.disabledDisplayUUIDs.contains))

        f.driver.failEnables = false
        f.controller.handle(.init(command: .restore))
        f.controller.expireLeases(now: Date().addingTimeInterval(1.1))
        #expect(f.controller.response().state == .idle)
        #expect(f.controller.response().message == DisplayControlMessageCode.userOverride.rawValue)
        #expect(try f.store.load() == nil)

        let idleGeneration = f.controller.response().generation
        f.controller.handle(.init(command: .disable, targetUUID: "two", generation: idleGeneration))
        #expect(f.controller.response().state == .awaitingKeepConfirmation)
        #expect(!f.driver.current.contains { $0.uuid == "two" && $0.isUsable })
    }
}

private final class LifecycleFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let driver = LifecycleDisplayDriver()
    let store: DisplayRecoveryJournalStore
    let controller: DisplayTopologyController
    var generation: UUID? { controller.response().generation }

    init(readinessTimeout: TimeInterval = 10, beforeSave: (@Sendable (DisplayRecoveryJournal) throws -> Void)? = nil) {
        store = DisplayRecoveryJournalStore(fileURL: root.appendingPathComponent("recovery.json"), beforeSave: beforeSave)
        controller = DisplayTopologyController(store: store,
            overrideStore: .init(fileURL: root.appendingPathComponent("override.json")),
            driver: driver, emergencyHotKeyReady: true, authenticationReady: true, virtualReadinessTimeout: readinessTimeout)
    }

    func removeFiles() { try? FileManager.default.removeItem(at: root) }
}

private final class LifecycleDisplayDriver: DisplayTopologyDriving, @unchecked Sendable {
    let displayEnableAPIAvailable = true
    let virtualDisplayAPIAvailable = true
    var current = [LifecycleDisplayDriver.record("one", id: 1, main: true), LifecycleDisplayDriver.record("two", id: 2)]
    var failEnables = false
    var hiddenVirtual = false
    var failEnableUUID: String?
    var allowVirtualDestruction = true
    var physicalWasUsableAtVirtualDestruction = false
    var destroyCount = 0
    var enabledUUIDs: [String] = []
    var mainUUIDs: [String] = []
    var layoutUUIDs: [String] = []

    var afterCreationEnumeration: (() -> Void)?
    var lagNextDisable = false
    var afterDisable: (() -> Void)?
    private var previousSnapshot: [DisplayControlDisplay]?
    private var didCreate = false
    func displays() -> [DisplayControlDisplay] {
        if let previousSnapshot {
            self.previousSnapshot = nil
            return previousSnapshot
        }
        if didCreate { afterCreationEnumeration?() }
        return hiddenVirtual ? current.filter { !$0.isVirtual } : current
    }
    func setEnabled(_ display: DisplayControlDisplay, enabled: Bool) -> Bool {
        enabledUUIDs.append(display.uuid)
        if enabled {
            guard !failEnables, display.uuid != failEnableUUID else { return false }
            if !current.contains(where: { $0.uuid == display.uuid }) { current.append(display) }
        } else {
            if lagNextDisable { previousSnapshot = current; lagNextDisable = false }
            current.removeAll { $0.uuid == display.uuid }
            let callback = afterDisable
            afterDisable = nil
            callback?()
        }
        return true
    }
    func setMain(_ display: DisplayControlDisplay) -> Bool {
        mainUUIDs.append(display.uuid)
        current = current.map { d in
            Self.record(d.uuid, id: d.displayID, main: d.uuid == display.uuid, virtual: d.isVirtual)
        }
        return true
    }
    func restoreLayout(_ originals: [DisplayControlDisplay]) -> Bool {
        layoutUUIDs += originals.map(\.uuid)
        return true
    }
    func createVirtual(_ spec: DisplayVirtualSpec, name: String) -> DisplayVirtualCreation? {
        didCreate = true
        current.append(Self.record("virtual", id: 3, virtual: true))
        return .init(uuid: "virtual", settingsApplied: true)
    }
    func destroyVirtual(uuid: String, now: Date) -> Bool {
        physicalWasUsableAtVirtualDestruction = current.contains { !$0.isVirtual && $0.isUsable }
        guard physicalWasUsableAtVirtualDestruction, allowVirtualDestruction else { return false }
        current.removeAll { $0.uuid == uuid }
        destroyCount += 1
        return true
    }
    private static func record(_ uuid: String, id: UInt32, main: Bool = false, virtual: Bool = false) -> DisplayControlDisplay {
        .init(uuid: uuid, displayID: id, name: uuid, isBuiltIn: false, isVirtual: virtual,
            isOnline: true, isActive: true, isMain: main, width: 1920, height: 1080, isOwned: virtual)
    }
}
