import CoreGraphics
import Foundation
import MacPilotDisplayBridge

public struct DisplayVirtualCreation: Equatable, Sendable {
    public let uuid: String
    public let settingsApplied: Bool
}

public protocol DisplayTopologyDriving: Sendable {
    var displayEnableAPIAvailable: Bool { get }
    var virtualDisplayAPIAvailable: Bool { get }
    func displays() -> [DisplayControlDisplay]
    func setEnabled(_ display: DisplayControlDisplay, enabled: Bool) -> Bool
    func setMain(_ display: DisplayControlDisplay) -> Bool
    func restoreLayout(_ originals: [DisplayControlDisplay]) -> Bool
    func createVirtual(_ spec: DisplayVirtualSpec, name: String) -> DisplayVirtualCreation?
    func destroyVirtual(uuid: String, now: Date) -> Bool
}

public final class DisplayTopologyController: @unchecked Sendable {
    private enum DisplayRestorationOutcome {
        case complete
        case pendingPhysicalDisplays
        case pendingPhysicalDisplaysWithVirtualRetained
        case failed
    }

    private enum DisplayEnableOutcome {
        case restored
        case pending
        case failed
    }

    private let store: DisplayRecoveryJournalStore
    private let overrideStore: DisplaySessionOverrideStore
    private let driver: any DisplayTopologyDriving
    private var lease = DisplayRemoteLease()
    private(set) var state: DisplayControlState = .idle
    private(set) var messageCode: DisplayControlMessageCode?
    private(set) var generation = UUID()
    private var controlHeartbeatAt: Date?
    // A keep-only lease belongs to the chosen panel. Startup always restores
    // the journal instead of reviving a lease, so this is session-local.
    private var retainedPhysicalUUID: String?
    private var pendingOverrideSessionID: String?
    private var emergencyHotKeyReady = false
    private var authenticationReady = false
    // A failed UUID commit must not let subsequent commands replace its intent.
    private var uncommittedRecovery: DisplayRecoveryJournal?
    private var journalReadFailed = false
    private let virtualReadinessTimeout: TimeInterval

    public init(
        store: DisplayRecoveryJournalStore = .standard,
        overrideStore: DisplaySessionOverrideStore = .standard,
        driver: any DisplayTopologyDriving = MacDisplayTopologyDriver(),
        emergencyHotKeyReady: Bool = false,
        authenticationReady: Bool = false,
        virtualReadinessTimeout: TimeInterval = 10
    ) {
        self.store = store
        self.overrideStore = overrideStore
        self.driver = driver
        self.emergencyHotKeyReady = emergencyHotKeyReady
        self.authenticationReady = authenticationReady
        self.virtualReadinessTimeout = max(0, virtualReadinessTimeout)
        do { lease.restoreOverride(try overrideStore.load()) }
        catch { messageCode = .recoveryIncomplete }
    }

    var helperReady: Bool {
        emergencyHotKeyReady
            && authenticationReady
            && driver.displayEnableAPIAvailable
            && messageCode != .recoveryIncomplete
            && state != .recoveryRequired && state != .recovering
            && DisplayRecoverySession.identifier != "display-session-unknown"
    }

    public func setEmergencyHotKeyReady(_ ready: Bool) { emergencyHotKeyReady = ready }
    public func setAuthenticationReady(_ ready: Bool) { authenticationReady = ready }

    public func response(now: Date = Date()) -> DisplayControlResponse {
        let journal = loadJournal()
        let displays = snapshot(journal: journal)
        return DisplayControlResponse(
            displays: displays,
            state: state,
            message: messageCode?.rawValue,
            generation: journal?.generation ?? generation,
            confirmationDeadline: journal?.confirmationDeadline,
            helperReady: helperReady,
            virtualDisplayUUID: journal?.virtualDisplayUUID,
            policy: journal?.policy,
            remoteSessionID: journal?.remoteSessionID
        )
    }

    public func recoverAtStartup() {
        do {
            guard let journal = try store.load() else { return }
            generation = journal.generation
            _ = revokeControl(for: journal.remoteSessionID)
            if journal.isComplete && journal.systemSessionID == DisplayRecoverySession.identifier {
                state = .recovering
                _ = finalizeRestorationIfStable(journal, now: Date())
                return
            }
            state = .recovering
            switch restore(journal: journal) {
            case .complete:
                break
            case .pendingPhysicalDisplays where journal.manualOverride && hasUsablePhysicalDisplay():
                state = .idle
                messageCode = .recoveryIncomplete
                return
            case .pendingPhysicalDisplays, .pendingPhysicalDisplaysWithVirtualRetained, .failed:
                state = .recoveryRequired
                if messageCode != .orphanVirtualDisplay { messageCode = .recoveryIncomplete }
                return
            }
            guard let completed = try store.load(), completed.isComplete else {
                state = .recoveryRequired
                messageCode = .recoveryIncomplete
                return
            }
            _ = finalizeRestorationIfStable(completed, now: Date())
        } catch {
            lease.clearLease()
            controlHeartbeatAt = nil
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
        }
    }

    public func handle(_ request: DisplayControlRequest, now: Date = Date()) {
        if request.command != .status, request.command != .restore,
           loadJournal() != nil {
            expireLeases(now: now)
        }
        if request.command != .status, request.command != .restore,
           let journal = loadJournal(),
           (journal.phase == .restoringDisplays || journal.isComplete || state == .recoveryRequired || state == .recovering) {
            messageCode = .recoveryIncomplete
            return
        }
        if request.command != .status && request.command != .restore {
            guard !journalReadFailed, uncommittedRecovery == nil else {
                state = .recoveryRequired
                messageCode = .recoveryIncomplete
                return
            }
            if [.disable, .keepOnly, .prepareVirtual, .confirmVirtual, .confirmChange].contains(request.command),
               let journal = loadJournal(), !validateTransaction(request, journal: journal, now: now) { return }
        }
        // A local emergency restore remains available even after lease expiry.
        if request.command == .restore, request.remoteSessionID != nil,
           let journal = loadJournal(), !validateTransaction(request, journal: journal, now: now) { return }
        switch request.command {
        case .status:
            clearStaleOverrideMessage(for: request.remoteSessionID)
            return
        case .heartbeat:
            handleHeartbeat(request, now: now)
        case .restore:
            if let requested = request.generation, let current = activeJournalGeneration(), current != requested {
                messageCode = .staleGeneration
                return
            }
            if let targetUUID = request.targetUUID {
                restoreOne(targetUUID: targetUUID, now: now)
            } else {
                releaseControl()
            }
        case .disable:
            disableOne(request, now: now)
        case .keepOnly:
            keepOnly(request, now: now)
        case .prepareVirtual:
            prepareVirtual(request, now: now)
        case .confirmVirtual:
            confirmVirtual(request, now: now)
        case .confirmChange:
            confirmChange(request, now: now)
        }
    }

    public func expireLeases(now: Date = Date()) {
        guard let journal = loadJournal() else {
            // A failed first write or a transient read error can leave no
            // journal at all. Reconcile the stores before accepting new work.
            if !journalReadFailed, pendingOverrideSessionID != nil || messageCode == .recoveryIncomplete {
                restoreAll()
            }
            return
        }
        if journal.isComplete && journal.systemSessionID == DisplayRecoverySession.identifier {
            _ = revokeControl(for: journal.remoteSessionID)
            _ = finalizeRestorationIfStable(journal, now: now)
            return
        }
        if state == .recoveryRequired || journal.phase == .restoringDisplays {
            _ = revokeControl(for: journal.remoteSessionID ?? lease.sessionID)
            restoreAll()
            return
        }
        guard topologyIsContinuous(journal) else {
            let topologyMessage: DisplayControlMessageCode = journal.policy == .remoteVirtualOnly
                ? .virtualNotReady
                : .lastPhysicalDisplay
            state = .recovering
            restoreAll()
            if state == .idle { messageCode = topologyMessage }
            return
        }
        if let deadline = journal.confirmationDeadline, now >= deadline {
            messageCode = .confirmationExpired
            state = .recovering
            restoreAll()
            return
        }
        let remotePolicy = journal.policy == .remotePhysical || journal.policy == .remoteVirtualOnly || journal.policy == .remoteVirtualWithPhysical
        let controlLeaseIsFresh = controlHeartbeatAt.map {
            now >= $0 && now.timeIntervalSince($0) <= DisplayRemoteLease.lifetime
        } ?? false
        if remotePolicy ? !lease.isFresh(now: now) : !controlLeaseIsFresh {
            messageCode = .uuSessionRequired
            state = .recovering
            restoreAll()
        }
    }

    public func restoreAll() {
        restoreAll(releasingControl: false)
    }

    public func releaseControl() {
        restoreAll(releasingControl: true)
    }

    private func restoreAll(releasingControl: Bool) {
        do {
            guard var journal = try uncommittedRecovery ?? store.load() else {
                // A transient store error must not strand a healthy helper
                // after the journal is readable again. Reverify both stores.
                guard revokeControl(for: lease.sessionID) else {
                    state = .recoveryRequired
                    messageCode = .recoveryIncomplete
                    return
                }
                lease.restoreOverride(try overrideStore.load())
                journalReadFailed = false
                state = .idle
                generation = UUID()
                messageCode = .userOverride
                return
            }
            if releasingControl && !journal.isComplete && !journal.manualOverride {
                journal.manualOverride = true
                journal.updatedAt = Date()
                try store.save(journal)
            }
            _ = revokeControl(for: journal.remoteSessionID ?? lease.sessionID)
            state = .recovering
            if journal.isComplete && journal.systemSessionID == DisplayRecoverySession.identifier {
                _ = finalizeRestorationIfStable(journal, now: Date())
                return
            }
            switch restore(journal: journal) {
            case .complete:
                break
            case .pendingPhysicalDisplays:
                state = journal.manualOverride && hasUsablePhysicalDisplay() ? .idle : .recoveryRequired
                messageCode = .recoveryIncomplete
                return
            case .pendingPhysicalDisplaysWithVirtualRetained, .failed:
                state = .recoveryRequired
                if messageCode != .orphanVirtualDisplay { messageCode = .recoveryIncomplete }
                return
            }
            guard let completed = try store.load(), completed.isComplete else {
                state = .recoveryRequired
                messageCode = .recoveryIncomplete
                return
            }
            _ = finalizeRestorationIfStable(completed, now: Date())
            if state == .idle, messageCode != .confirmationExpired && messageCode != .uuSessionRequired {
                messageCode = .userOverride
            }
        } catch {
            lease.clearLease()
            controlHeartbeatAt = nil
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
        }
    }

    private func handleHeartbeat(_ request: DisplayControlRequest, now: Date) {
        let journal = loadJournal()
        guard request.generation == (journal?.generation ?? generation) else { messageCode = .staleGeneration; return }
        guard let journal, !journal.isComplete,
              journal.phase != .restoringDisplays,
              (state == .active || state == .awaitingKeepConfirmation || state == .awaitingVirtualConfirmation) else {
            _ = revokeControl(for: journal?.remoteSessionID)
            state = .recovering
            messageCode = .uuSessionRequired
            restoreAll()
            return
        }
        if let deadline = journal.confirmationDeadline, now >= deadline {
            messageCode = .confirmationExpired
            _ = revokeControl(for: journal.remoteSessionID)
            state = .recovering
            restoreAll()
            return
        }
        let remotePolicy = journal.policy == .remotePhysical || journal.policy == .remoteVirtualOnly || journal.policy == .remoteVirtualWithPhysical
        if remotePolicy {
            guard let session = request.remoteSessionID else {
                messageCode = .uuSessionRequired
                _ = revokeControl(for: journal.remoteSessionID)
                state = .recovering
                restoreAll()
                return
            }
            guard journal.remoteSessionID == session else {
                messageCode = .staleGeneration
                return
            }
            guard
                  lease.sessionID == session,
                  lease.isFresh(now: now),
                  journal.remoteLeaseExpiresAt.map({ now <= $0 }) == true,
                  lease.renew(sessionID: session, generation: journal.generation, now: now) else {
                messageCode = .uuSessionRequired
                _ = revokeControl(for: journal.remoteSessionID ?? request.remoteSessionID)
                state = .recovering
                restoreAll()
                return
            }
            var updated = journal
            updated.updatedAt = now
            updated.remoteLeaseExpiresAt = now.addingTimeInterval(DisplayRemoteLease.lifetime)
            do { try store.save(updated) }
            catch { messageCode = .recoveryIncomplete; _ = revokeControl(for: session); state = .recovering; restoreAll() }
            return
        }
        guard journal.remoteSessionID == nil, request.remoteSessionID == nil else {
            messageCode = .staleGeneration
            return
        }
        guard controlHeartbeatAt.map({ now >= $0 && now.timeIntervalSince($0) <= DisplayRemoteLease.lifetime }) == true else {
            messageCode = .uuSessionRequired
            _ = revokeControl(for: nil)
            state = .recovering
            restoreAll()
            return
        }
        controlHeartbeatAt = now
    }

    private func disableOne(_ request: DisplayControlRequest, now: Date) {
        guard helperReady else { messageCode = .helperUnavailable; return }
        guard let targetUUID = request.targetUUID,
              let target = snapshot().first(where: { $0.uuid == targetUUID }),
              !target.isVirtual,
              target.isUsable else { messageCode = .invalidTarget; return }
        let policy = request.policy ?? .localPhysical
        guard validateGeneration(request.generation, allowNew: true) else { return }
        guard policy != .remoteVirtualOnly,
              DisplayControlSafety.canDisable(
                targetUUID: targetUUID,
                displays: snapshot(),
                policy: policy,
                remoteSessionIsFresh: lease.isFresh(now: now),
                virtualSelectionConfirmed: false
              ) else {
            messageCode = .lastPhysicalDisplay
            return
        }
        guard var journal = prepareJournal(request: request, policy: policy, now: now) else { return }
        guard disable(target, journal: &journal, now: now) else { restoreAfterFailure(); return }
        retainedPhysicalUUID = nil
        state = .awaitingKeepConfirmation
        journal.confirmationDeadline = now.addingTimeInterval(15)
        journal.phase = .active
        journal.updatedAt = now
        do { try store.save(journal); messageCode = nil }
        catch { state = .recoveryRequired; messageCode = .recoveryIncomplete }
    }

    private func keepOnly(_ request: DisplayControlRequest, now: Date) {
        guard helperReady else { messageCode = .helperUnavailable; return }
        guard let targetUUID = request.targetUUID,
              let target = snapshot().first(where: { $0.uuid == targetUUID }) else {
            messageCode = .invalidTarget
            return
        }
        guard target.isUsable else { messageCode = target.isVirtual ? .virtualNotReady : .invalidTarget; return }
        guard validateGeneration(request.generation, allowNew: true) else { return }
        let policy = request.policy ?? .localPhysical
        let displays = snapshot()
        let remoteReady = lease.isFresh(now: now)
        guard DisplayControlSafety.canKeepOnly(
            targetUUID: targetUUID,
            displays: displays,
            policy: policy,
            remoteSessionIsFresh: remoteReady,
            virtualSelectionConfirmed: loadJournal()?.virtualSelectionConfirmed ?? false
        ) else {
            messageCode = target.isVirtual ? .virtualNotReady : .invalidTarget
            return
        }
        guard var journal = prepareJournal(request: request, policy: policy, now: now) else { return }
        if target.isVirtual {
            guard policy == .remoteVirtualOnly,
                  journal.virtualSelectionConfirmed,
                  remoteReady else { messageCode = .virtualNotReady; return }
        }

        state = .managing
        guard makeMainIfNeeded(target) else {
            messageCode = .transactionFailed
            restoreAfterFailure()
            return
        }

        // Only physical outputs belong to this operation. An unrelated
        // Sidecar or virtual desktop has its own owner and recovery path.
        let targets = displays.filter { $0.uuid != targetUUID && !$0.isVirtual && $0.isUsable }
        for display in targets {
            let remaining = snapshot()
            guard DisplayControlSafety.usableTarget(targetUUID, in: remaining)?.isMain == true,
                  DisplayControlSafety.canDisable(
                targetUUID: display.uuid,
                displays: remaining,
                policy: policy,
                remoteSessionIsFresh: lease.isFresh(now: Date()),
                virtualSelectionConfirmed: journal.virtualSelectionConfirmed,
                confirmedVirtualUUID: journal.virtualDisplayUUID
            ) else {
                messageCode = .lastPhysicalDisplay
                restoreAfterFailure()
                return
            }
            guard disable(display, journal: &journal, now: Date(), keeping: targetUUID) else {
                restoreAfterFailure()
                return
            }
        }

        let final = driver.displays()
        guard DisplayControlSafety.usableTarget(targetUUID, in: final)?.isMain == true,
              !final.contains(where: { !$0.isVirtual && $0.uuid != targetUUID && $0.isUsable }) else {
            messageCode = .transactionFailed
            restoreAfterFailure()
            return
        }
        retainedPhysicalUUID = target.isVirtual ? nil : target.uuid
        state = .awaitingKeepConfirmation
        journal.phase = .active
        journal.confirmationDeadline = now.addingTimeInterval(15)
        journal.updatedAt = now
        do { try store.save(journal); messageCode = nil }
        catch { state = .recoveryRequired; messageCode = .recoveryIncomplete }
    }

    private func prepareVirtual(_ request: DisplayControlRequest, now: Date) {
        guard helperReady, driver.virtualDisplayAPIAvailable else { messageCode = .displayAPIUnavailable; return }
        guard let spec = request.virtualSpec else { messageCode = .invalidSize; return }
        guard spec.validationError == nil else { messageCode = .invalidSize; return }
        guard request.policy == .remoteVirtualOnly || request.policy == .remoteVirtualWithPhysical,
              let session = request.remoteSessionID, !session.isEmpty,
              validateGeneration(request.generation, allowNew: true) else {
            messageCode = .uuSessionRequired
            return
        }
        // A confirmation timeout or an emergency release remembers the session
        // so the automatic rule cannot immediately undo the restored desktop.
        // `confirmed` on this command means the user explicitly re-applied.
        guard clearOverrideForExplicitRetry(request, session: session) else { return }
        guard let requestedGeneration = request.generation,
              let activeGeneration = prepareActiveGeneration(requested: requestedGeneration),
              lease.beginControl(
                sessionID: session,
                expectedGeneration: requestedGeneration,
                activeGeneration: activeGeneration,
                now: now
              ) else {
            messageCode = .uuSessionRequired
            return
        }
        guard loadJournal() == nil || loadJournal()?.phase == .complete else {
            messageCode = .recoveryIncomplete
            return
        }
        var journal = DisplayRecoveryJournal(
            generation: activeGeneration,
            policy: request.policy ?? .remoteVirtualOnly,
            originalDisplays: snapshot(),
            now: now
        )
        journal.remoteSessionID = session
        journal.remoteLeaseExpiresAt = now.addingTimeInterval(DisplayRemoteLease.lifetime)
        journal.virtualSpec = spec
        journal.phase = .creatingVirtual
        do { try store.save(journal) }
        catch { state = .recoveryRequired; messageCode = .recoveryIncomplete; return }

        state = .managing
        guard let creation = driver.createVirtual(spec, name: "MacPilot Remote Display") else {
            messageCode = .transactionFailed
            restoreAll()
            return
        }
        journal.virtualDisplayUUID = creation.uuid
        journal.updatedAt = Date()
        do { try store.save(journal) }
        catch {
            // Keep the known target in memory even if the durable store failed.
            // Never proceed to confirmation or disable any physical display.
            uncommittedRecovery = journal
            if hasUsablePhysicalDisplay() { _ = driver.destroyVirtual(uuid: creation.uuid, now: Date()) }
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
            return
        }
        guard creation.settingsApplied else {
            messageCode = .transactionFailed
            journal.phase = .creatingVirtual
            journal.updatedAt = Date()
            do { try store.save(journal) }
            catch { messageCode = .recoveryIncomplete }
            state = .recoveryRequired
            return
        }

        guard waitForUsableDisplay(uuid: creation.uuid, timeout: virtualReadinessTimeout) else {
            messageCode = .virtualNotReady
            // Keep the object alive and retain physical screens. Do not
            // rapidly destroy a display that failed to settle.
            state = .recoveryRequired
            return
        }
        guard let virtual = snapshot().first(where: { $0.uuid == creation.uuid && $0.isVirtual && $0.isUsable }) else {
            messageCode = .virtualNotReady
            state = .recoveryRequired
            return
        }
        journal.virtualDisplayUUID = virtual.uuid
        let readyAt = Date()
        // Long creation may use up the initial lease while the serial helper
        // cannot service heartbeats. Give the authenticated caller a fresh
        // response window only when that lease actually elapsed.
        if readyAt >= now, !lease.isFresh(now: readyAt) {
            guard lease.renew(sessionID: session, generation: journal.generation, now: readyAt) else {
                state = .recoveryRequired
                messageCode = .uuSessionRequired
                return
            }
            journal.remoteLeaseExpiresAt = readyAt.addingTimeInterval(DisplayRemoteLease.lifetime)
        }
        journal.phase = .awaitingVirtualConfirmation
        journal.confirmationDeadline = readyAt.addingTimeInterval(30)
        journal.updatedAt = readyAt
        do { try store.save(journal) }
        catch { state = .recoveryRequired; messageCode = .recoveryIncomplete; return }
        state = .awaitingVirtualConfirmation
        messageCode = nil
    }

    private func confirmVirtual(_ request: DisplayControlRequest, now: Date) {
        guard request.confirmed,
              var journal = loadJournal(),
              journal.phase == .awaitingVirtualConfirmation,
              journal.generation == request.generation,
              journal.remoteSessionID == request.remoteSessionID,
              lease.isFresh(now: now),
              let deadline = journal.confirmationDeadline,
              now < deadline,
              let virtualUUID = journal.virtualDisplayUUID,
              let virtual = snapshot().first(where: { $0.uuid == virtualUUID && $0.isVirtual && $0.isUsable }) else {
            messageCode = .virtualNotReady
            return
        }
        guard let expanded = expandingSnapshot(journal, now: now) else { return }
        journal = expanded
        journal.virtualSelectionConfirmed = true
        journal.updatedAt = now
        do { try store.save(journal) }
        catch { messageCode = .recoveryIncomplete; return }
        state = .managing

        if journal.policy == .remoteVirtualWithPhysical {
            state = .active
            journal.phase = .active
            journal.confirmationDeadline = nil
            journal.updatedAt = Date()
            do { try store.save(journal); messageCode = nil }
            catch { state = .recoveryRequired; messageCode = .recoveryIncomplete }
            return
        }

        guard journal.policy == .remoteVirtualOnly else { messageCode = .virtualNotReady; return }
        guard virtual.isOwned, makeMainIfNeeded(virtual) else {
            messageCode = .transactionFailed
            restoreAfterFailure()
            return
        }
        for physical in snapshot().filter({ !$0.isVirtual && $0.isUsable }) {
            guard DisplayControlSafety.canDisable(
                targetUUID: physical.uuid,
                displays: snapshot(),
                policy: .remoteVirtualOnly,
                remoteSessionIsFresh: lease.isFresh(now: Date()),
                virtualSelectionConfirmed: true,
                confirmedVirtualUUID: journal.virtualDisplayUUID
            ), disable(physical, journal: &journal, now: Date(), keeping: virtual.uuid) else {
                messageCode = .lastPhysicalDisplay
                restoreAfterFailure()
                return
            }
        }
        state = .awaitingKeepConfirmation
        journal.phase = .active
        journal.confirmationDeadline = now.addingTimeInterval(15)
        journal.updatedAt = Date()
        do { try store.save(journal); messageCode = nil }
        catch { state = .recoveryRequired; messageCode = .recoveryIncomplete }
    }

    private func confirmChange(_ request: DisplayControlRequest, now: Date) {
        guard request.confirmed,
              state == .awaitingKeepConfirmation,
              var journal = loadJournal(),
              journal.phase == .active,
              journal.generation == request.generation,
              let deadline = journal.confirmationDeadline,
              now < deadline else {
            messageCode = .confirmationExpired
            return
        }
        if journal.policy == .remoteVirtualOnly {
            guard lease.isFresh(now: now), journal.virtualSelectionConfirmed,
                  let uuid = journal.virtualDisplayUUID,
                  snapshot().contains(where: { $0.uuid == uuid && $0.isVirtual && $0.isUsable }) else {
                messageCode = .virtualNotReady
                restoreAll()
                return
            }
        }
        journal.confirmationDeadline = nil
        journal.phase = .active
        journal.updatedAt = now
        do {
            try store.save(journal)
            state = .active
            messageCode = nil
        } catch {
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
        }
    }

    /// WindowServer may still return the old layout immediately after a
    /// successful commit. Read back briefly on the helper's serial queue,
    /// without replaying the mutation or waiting out the control lease.
    private func readUntil(_ matches: ([DisplayControlDisplay]) -> Bool) -> [DisplayControlDisplay] {
        var displays = driver.displays()
        for _ in 0..<10 {
            if matches(displays) { break }
            Thread.sleep(forTimeInterval: 0.05)
            displays = driver.displays()
        }
        return displays
    }

    private func makeMainIfNeeded(_ target: DisplayControlDisplay) -> Bool {
        guard let current = DisplayControlSafety.usableTarget(target.uuid, in: driver.displays()),
              current.mirrorMasterUUID == nil else { return false }
        if current.isMain { return true }
        guard driver.setMain(current) else { return false }
        let after = readUntil { DisplayControlSafety.usableTarget(target.uuid, in: $0)?.isMain == true }
        return DisplayControlSafety.usableTarget(target.uuid, in: after)?.isMain == true
    }

    private func disable(_ requested: DisplayControlDisplay, journal: inout DisplayRecoveryJournal,
                         now: Date, keeping chosenUUID: String? = nil) -> Bool {
        let current = driver.displays()
        guard let target = DisplayControlSafety.usableTarget(requested.uuid, in: current),
              !target.isVirtual, journal.originalDisplays.contains(where: { $0.uuid == target.uuid && $0.isActive }) else {
            messageCode = .invalidTarget
            return false
        }
        if target.isMain {
            let replacement = current.first { candidate in
                candidate.uuid != target.uuid && candidate.isUsable && !candidate.isVirtual
                    && candidate.mirrorMasterUUID == nil
            }
            guard chosenUUID == nil, let replacement else { messageCode = .lastPhysicalDisplay; return false }
            guard makeMainIfNeeded(replacement) else {
                messageCode = .transactionFailed
                return false
            }
        }
        if !journal.disabledDisplayUUIDs.contains(target.uuid) { journal.disabledDisplayUUIDs.append(target.uuid) }
        if !journal.pendingRestoreUUIDs.contains(target.uuid) { journal.pendingRestoreUUIDs.append(target.uuid) }
        journal.phase = .disablingDisplays
        journal.updatedAt = now
        do { try store.save(journal) }
        catch { messageCode = .recoveryIncomplete; return false }

        // Saving the journal and switching the main screen can both cross
        // a hot-plug. Resolve the handle and re-check survivors at the write.
        let live = driver.displays()
        guard let bound = DisplayControlSafety.usableTarget(target.uuid, in: live), !bound.isMain,
              chosenUUID.map({ DisplayControlSafety.usableTarget($0, in: live)?.isMain == true }) ?? true,
              DisplayControlSafety.canDisable(targetUUID: target.uuid, displays: live, policy: journal.policy,
                remoteSessionIsFresh: lease.isFresh(now: Date()),
                virtualSelectionConfirmed: journal.virtualSelectionConfirmed,
                confirmedVirtualUUID: journal.virtualDisplayUUID) else {
            messageCode = .lastPhysicalDisplay
            return false
        }
        let configured = driver.setEnabled(bound, enabled: false)
        let after = readUntil { displays in
            !configured || !displays.contains { $0.uuid == target.uuid && $0.isActive }
        }
        let stillActive = after.contains { $0.uuid == target.uuid && $0.isActive }
        let usableSurvivors = after.filter { $0.uuid != target.uuid && $0.isUsable && $0.mirrorMasterUUID == nil }
        let survivingPhysical = usableSurvivors.contains { !$0.isVirtual }
        let selectedVirtualSurvives = journal.policy == .remoteVirtualOnly
            && journal.virtualSelectionConfirmed
            && lease.isFresh(now: Date())
            && journal.virtualDisplayUUID.map { uuid in
                usableSurvivors.contains { $0.uuid == uuid && $0.isVirtual && $0.isOwned }
            } == true
        guard configured, !stillActive else {
            messageCode = .transactionFailed
            return false
        }
        guard survivingPhysical || selectedVirtualSurvives,
              chosenUUID.map({ chosen in usableSurvivors.contains { $0.uuid == chosen && $0.isMain } }) ?? true else {
            messageCode = .lastPhysicalDisplay
            return false
        }

        journal.pendingRestoreUUIDs.removeAll { $0 == target.uuid }
        journal.updatedAt = Date()
        do { try store.save(journal) }
        catch { messageCode = .recoveryIncomplete; return false }
        return true
    }

    private func prepareJournal(
        request: DisplayControlRequest,
        policy: DisplayControlPolicy,
        now: Date
    ) -> DisplayRecoveryJournal? {
        if let existing = loadJournal() {
            guard existing.generation == request.generation,
                  existing.policy == policy,
                  !existing.isComplete,
                  existing.systemSessionID == DisplayRecoverySession.identifier,
                  validateTransaction(request, journal: existing, now: now) else {
                messageCode = .staleGeneration
                return nil
            }
            return expandingSnapshot(existing, now: now)
        }
        guard let generation = request.generation else { messageCode = .staleGeneration; return nil }
        var journal = DisplayRecoveryJournal(generation: generation, policy: policy, originalDisplays: snapshot(), now: now)
        guard policy != .localPhysical || request.remoteSessionID == nil else {
            messageCode = .uuSessionRequired
            return nil
        }
        controlHeartbeatAt = now
        if policy == .remoteVirtualOnly || policy == .remotePhysical || policy == .remoteVirtualWithPhysical {
            guard let session = request.remoteSessionID,
                  let requestedGeneration = request.generation else { messageCode = .uuSessionRequired; return nil }
            guard clearOverrideForExplicitRetry(request, session: session) else { return nil }
            if lease.sessionID == nil {
                guard lease.beginControl(
                    sessionID: session,
                    expectedGeneration: requestedGeneration,
                    activeGeneration: requestedGeneration,
                    now: now
                ) else { messageCode = .uuSessionRequired; return nil }
            }
            guard lease.sessionID == session, lease.isFresh(now: now) else {
                messageCode = .uuSessionRequired
                return nil
            }
            journal.remoteSessionID = session
            journal.remoteLeaseExpiresAt = now.addingTimeInterval(DisplayRemoteLease.lifetime)
        }
        do { try store.save(journal); self.generation = generation; return journal }
        catch { messageCode = .recoveryIncomplete; return nil }
    }

    private func expandingSnapshot(_ journal: DisplayRecoveryJournal, now: Date) -> DisplayRecoveryJournal? {
        // Snapshot every newly observed target before setMain/disable can
        // touch it. Never replace the original state of an existing UUID.
        var expanded = journal
        let recorded = Set(journal.originalDisplays.map(\.uuid))
        let additions = driver.displays().filter {
            !recorded.contains($0.uuid) && $0.uuid != journal.virtualDisplayUUID
        }
        guard additions.allSatisfy({ $0.isUsable }),
              expanded.originalDisplays.count + additions.count <= 32 else {
            messageCode = .invalidTarget
            return nil
        }
        if !additions.isEmpty {
            expanded.originalDisplays += additions
            expanded.updatedAt = now
            do { try store.save(expanded) }
            catch { state = .recoveryRequired; messageCode = .recoveryIncomplete; return nil }
        }
        return expanded
    }

    private func validateGeneration(_ proposed: UUID?, allowNew: Bool) -> Bool {
        guard let proposed else { messageCode = .staleGeneration; return false }
        guard let current = activeJournalGeneration() else {
            guard allowNew, proposed == generation else { messageCode = .staleGeneration; return false }
            return true
        }
        guard current == proposed else { messageCode = .staleGeneration; return false }
        return true
    }

    private func prepareActiveGeneration(requested: UUID) -> UUID? {
        guard loadJournal() == nil, generation == requested else {
            messageCode = .staleGeneration
            return nil
        }
        let active = UUID()
        generation = active
        return active
    }

    /// A message describes the last transaction, not the helper's permanent
    /// state. `userOverride` left by a previous session (or by the app that
    /// already quit) must not greet the next session as if the user had just
    /// released control.
    private func clearStaleOverrideMessage(for remoteSessionID: String?) {
        guard messageCode == .userOverride, state == .idle else { return }
        guard let overrideSession = lease.manualOverrideSessionID else {
            messageCode = nil
            return
        }
        if remoteSessionID != overrideSession { messageCode = nil }
    }

    private func activeJournalGeneration() -> UUID? { loadJournal()?.generation }
    private func loadJournal() -> DisplayRecoveryJournal? {
        if let uncommittedRecovery { return uncommittedRecovery }
        do {
            let journal = try store.load()
            journalReadFailed = false
            return journal
        } catch {
            journalReadFailed = true
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
            return nil
        }
    }

    private func validateTransaction(_ request: DisplayControlRequest, journal: DisplayRecoveryJournal, now: Date) -> Bool {
        guard request.generation == journal.generation,
              request.remoteSessionID == journal.remoteSessionID else {
            messageCode = .staleGeneration
            return false
        }
        if let session = journal.remoteSessionID {
            guard lease.sessionID == session, lease.isFresh(now: now),
                  journal.remoteLeaseExpiresAt.map({ now <= $0 }) == true else {
                messageCode = .uuSessionRequired
                return false
            }
        }
        if request.command == .confirmVirtual, let target = request.targetUUID,
           target != journal.virtualDisplayUUID {
            messageCode = .invalidTarget
            return false
        }
        return true
    }

    /// Only an explicit user re-apply may forget the per-session override left
    /// by a confirmation timeout or an emergency release. The automatic UU rule
    /// must keep respecting it, otherwise it would immediately undo the desktop
    /// the user just got back.
    private func clearOverrideForExplicitRetry(_ request: DisplayControlRequest, session: String) -> Bool {
        guard lease.manualOverrideSessionID == session else { return true }
        // "This session already released control" is the truthful answer here;
        // `.uuSessionRequired` would claim the UU session itself is unusable.
        guard request.confirmed else { messageCode = .userOverride; return false }
        do { try overrideStore.clear() }
        catch { messageCode = .recoveryIncomplete; return false }
        lease.clearOverride()
        return true
    }

    private func persistOverride(for sessionID: String) throws {
        lease.beginNewSession(sessionID)
        lease.overrideCurrentSession()
        try overrideStore.save(sessionID)
    }

    @discardableResult
    private func revokeControl(for sessionID: String?) -> Bool {
        retainedPhysicalUUID = nil
        controlHeartbeatAt = nil
        let sessionToOverride = sessionID ?? lease.sessionID ?? pendingOverrideSessionID
        guard let sessionToOverride else {
            lease.clearLease()
            return true
        }
        do {
            try persistOverride(for: sessionToOverride)
            pendingOverrideSessionID = nil
            return true
        }
        catch {
            lease.clearLease()
            pendingOverrideSessionID = sessionToOverride
            messageCode = .recoveryIncomplete
            return false
        }
    }

    private func restoreOne(targetUUID: String, now: Date) {
        do {
            guard var journal = try uncommittedRecovery ?? store.load(),
                  journal.disabledDisplayUUIDs.contains(targetUUID),
                  let original = journal.originalDisplays.first(where: { $0.uuid == targetUUID }) else {
                messageCode = .invalidTarget
                return
            }
            // A retry from a stale row must never re-arm an expired lease,
            // resume a released transaction, or discard the remaining debt.
            guard !journal.manualOverride, journal.phase == .active,
                  state == .active || state == .awaitingKeepConfirmation,
                  journal.disabledDisplayUUIDs.count > 1 || journal.virtualDisplayUUID != nil else {
                releaseControl()
                return
            }
            // The row may arrive just ahead of the lease timer. Expiry owns
            // the entire rollback, never write the old active journal over it.
            expireLeases(now: now)
            guard state == .active || state == .awaitingKeepConfirmation else { return }
            journal.pendingRestoreUUIDs = Array(Set(journal.pendingRestoreUUIDs + [targetUUID])).sorted()
            journal.phase = .restoringDisplays
            journal.updatedAt = Date()
            try store.save(journal)
            guard case .restored = restoreDisplay(original, journal: journal) else {
                state = .recoveryRequired
                messageCode = .recoveryIncomplete
                return
            }
            journal.pendingRestoreUUIDs.removeAll { $0 == targetUUID }
            journal.disabledDisplayUUIDs.removeAll { $0 == targetUUID }
            journal.updatedAt = Date()
            journal.phase = .active
            try store.save(journal)
            // A row restore intentionally ends the "only" constraint. Keep
            // protecting the other disabled panels under the existing lease.
            retainedPhysicalUUID = nil
            state = journal.confirmationDeadline == nil ? .active : .awaitingKeepConfirmation
            messageCode = nil
        } catch {
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
        }
    }

    private func restore(journal originalJournal: DisplayRecoveryJournal) -> DisplayRestorationOutcome {
        var journal = originalJournal
        if journal.phase != .restoringDisplays || journal.confirmationDeadline != nil || uncommittedRecovery != nil {
            journal.phase = .restoringDisplays
            journal.confirmationDeadline = nil
            journal.updatedAt = Date()
            do {
                try store.save(journal)
                uncommittedRecovery = nil
                journalReadFailed = false
            }
            catch { messageCode = .recoveryIncomplete; return .failed }
        }

        // A prior attempt may have successfully re-enabled a display, removed
        // it from the journal, and then failed while restoring the main screen
        // or layout. If that display disappeared again, the next retry must
        // still rediscover it from the original topology.
        let online = driver.displays()
        let missingOriginals = journal.originalDisplays.filter { original in
            original.isActive && !original.isVirtual
                && !online.contains(where: { $0.uuid == original.uuid && $0.isUsable })
        }
        let toRestore = Set(journal.disabledDisplayUUIDs + journal.pendingRestoreUUIDs + missingOriginals.map(\.uuid))
        var pendingPhysicalDisplays = false
        var failed = false
        for uuid in toRestore.sorted() {
            guard let original = journal.originalDisplays.first(where: { $0.uuid == uuid }) else {
                messageCode = .recoveryIncomplete
                return .failed
            }
            if !journal.pendingRestoreUUIDs.contains(uuid) {
                journal.pendingRestoreUUIDs.append(uuid)
                if !journal.disabledDisplayUUIDs.contains(uuid) { journal.disabledDisplayUUIDs.append(uuid) }
                journal.updatedAt = Date()
                do { try store.save(journal) }
                catch { messageCode = .recoveryIncomplete; return .failed }
            }
            switch restoreDisplay(original, journal: journal) {
            case .restored:
                journal.pendingRestoreUUIDs.removeAll { $0 == uuid }
                journal.disabledDisplayUUIDs.removeAll { $0 == uuid }
                journal.updatedAt = Date()
                do { try store.save(journal) }
                catch { messageCode = .recoveryIncomplete; return .failed }
            case .pending:
                pendingPhysicalDisplays = true
            case .failed:
                failed = true
            }
        }

        let deferredUUIDs = Set(journal.pendingRestoreUUIDs)
        let layoutRestored = restoreOriginalMainAndLayout(journal: journal, deferring: deferredUUIDs)
        guard !failed, layoutRestored,
              journal.originalDisplays.allSatisfy({ identityCanCrossSession($0.uuid, journal: journal) }) else {
            messageCode = .recoveryIncomplete
            return .failed
        }
        if originalJournal.virtualSpec != nil, originalJournal.virtualDisplayUUID == nil {
            let originalUUIDs = Set(journal.originalDisplays.map(\.uuid))
            if driver.displays().contains(where: { $0.isVirtual && !originalUUIDs.contains($0.uuid) }) {
                // The UUID commit may have failed before this helper restarted.
                // An unrecorded virtual output cannot be claimed or released by
                // guessing ownership, nor may its durable creation intent vanish.
                messageCode = .orphanVirtualDisplay
                return .failed
            }
        }
        if pendingPhysicalDisplays {
            messageCode = .recoveryIncomplete
            return journal.virtualDisplayUUID == nil
                ? .pendingPhysicalDisplays
                : .pendingPhysicalDisplaysWithVirtualRetained
        }
        if let virtualUUID = journal.virtualDisplayUUID {
            guard hasUsablePhysicalDisplay(), driver.destroyVirtual(uuid: virtualUUID, now: Date()) else {
                let orphan = driver.displays().contains { $0.uuid == virtualUUID && !$0.isOwned }
                messageCode = orphan ? .orphanVirtualDisplay : .recoveryIncomplete
                return .failed
            }
        }
        if let virtualUUID = journal.virtualDisplayUUID,
           snapshot().contains(where: { $0.uuid == virtualUUID }) {
            messageCode = .recoveryIncomplete
            return .failed
        }

        journal.systemSessionID = DisplayRecoverySession.identifier
        journal.phase = .complete
        journal.virtualDisplayUUID = nil
        journal.updatedAt = Date()
        do {
            try store.save(journal)
        } catch {
            messageCode = .recoveryIncomplete
            return .failed
        }
        return .complete
    }

    /// A completed journal is retained until a later helper tick verifies that
    /// the restored display identities, main screen, and layout stayed valid.
    private func finalizeRestorationIfStable(_ journal: DisplayRecoveryJournal, now: Date) -> Bool {
        guard journal.isComplete,
              journal.systemSessionID == DisplayRecoverySession.identifier else {
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
            return false
        }
        guard now >= journal.updatedAt,
              now.timeIntervalSince(journal.updatedAt) >= 1 else {
            state = .recovering
            return false
        }
        guard pendingOverrideSessionID == nil else {
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
            return false
        }
        let current = driver.displays()
        // A third-party virtual desktop may have been closed by its owner.
        // It was never a target. Still require the original main display,
        // every physical display, and all outputs we actually owned.
        let expected = journal.originalDisplays.filter { original in
            original.isActive && (!original.isVirtual || original.isOwned || original.isMain
                || current.contains { $0.uuid == original.uuid })
        }
        let identitiesMatch = expected.allSatisfy { original in
            DisplayControlSafety.usableTarget(original.uuid, in: current) != nil
        }
        let mainMatches = journal.originalMainDisplayUUID.map { mainUUID in
            current.contains(where: { $0.uuid == mainUUID && $0.isMain && $0.isUsable })
        } ?? true
        let layoutMatches = expected.allSatisfy { original in
            guard let actual = current.first(where: { $0.uuid == original.uuid && $0.isUsable }) else { return false }
            return abs(actual.originX - original.originX) <= 1 && abs(actual.originY - original.originY) <= 1
        }
        guard identitiesMatch, mainMatches, layoutMatches else {
            var retry = journal
            retry.phase = .restoringDisplays
            retry.updatedAt = now
            do { try store.save(retry) }
            catch { messageCode = .recoveryIncomplete }
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
            return false
        }
        do {
            try store.removeIfComplete()
            generation = UUID()
            state = .idle
            if messageCode != .confirmationExpired && messageCode != .uuSessionRequired {
                messageCode = .userOverride
            }
            return true
        } catch {
            state = .recoveryRequired
            messageCode = .recoveryIncomplete
            return false
        }
    }

    private func restoreDisplay(_ original: DisplayControlDisplay, journal: DisplayRecoveryJournal) -> DisplayEnableOutcome {
        guard identityCanCrossSession(original.uuid, journal: journal) else { return .failed }
        guard original.isActive else { return .restored }
        let online = driver.displays()
        let matches = online.filter { $0.uuid == original.uuid }
        guard matches.count <= 1 else { return .failed }
        let target = matches.first ?? original
        guard !online.contains(where: { $0.displayID == target.displayID && $0.uuid != target.uuid }) else {
            return .pending
        }
        if let existing = matches.first {
            if existing.isUsable { return .restored }
            // System sleep is not a request to wake or reconfigure a display.
            if existing.isActive && existing.isAsleep { return .pending }
        } else if journal.systemSessionID != DisplayRecoverySession.identifier {
            // A stable UUID may come back with a different ID after login.
            // Never issue a command to the previous session's numeric ID.
            return .pending
        }
        // Read the driver, not snapshot(): that includes a synthetic offline
        // row from this very journal. Only a missing or sleeping panel should
        // be deferred as a disconnect after a manual release.
        let after = driver.setEnabled(target, enabled: true)
            ? readUntil { DisplayControlSafety.usableTarget(original.uuid, in: $0) != nil }
            : driver.displays()
        if DisplayControlSafety.usableTarget(original.uuid, in: after) != nil { return .restored }
        return after.contains { $0.uuid == original.uuid && $0.isOnline && !$0.isAsleep } ? .failed : .pending
    }

    private func restoreOriginalMainAndLayout(
        journal: DisplayRecoveryJournal,
        deferring deferredUUIDs: Set<String>
    ) -> Bool {
        let current = driver.displays()
        if let mainUUID = journal.originalMainDisplayUUID,
           !current.contains(where: { $0.uuid == mainUUID && $0.isUsable }) {
            // Layout cannot be verified without the original main display.
            // Defer it when that display is disconnected; a real restore
            // failure still keeps the transaction in recoveryRequired.
            return deferredUUIDs.contains(mainUUID)
        }
        let usableOriginals = journal.originalDisplays.filter { original in
            identityCanCrossSession(original.uuid, journal: journal) && current.contains { $0.uuid == original.uuid && $0.isUsable }
        }
        var mainRestored = journal.originalMainDisplayUUID == nil
        if let mainUUID = journal.originalMainDisplayUUID,
           identityCanCrossSession(mainUUID, journal: journal),
           let main = current.first(where: { $0.uuid == mainUUID && $0.isUsable }) {
            mainRestored = makeMainIfNeeded(main)
        } else if let mainUUID = journal.originalMainDisplayUUID {
            mainRestored = deferredUUIDs.contains(mainUUID)
        }
        guard mainRestored else { return false }
        // Restore the connected subset even while another screen is missing.
        // A main-screen switch can shift every origin, so read it back first.
        let live = driver.displays()
        var needsLayout = false
        for original in usableOriginals where original.isUsable {
            guard let actual = DisplayControlSafety.usableTarget(original.uuid, in: live) else { return false }
            if abs(actual.originX - original.originX) > 1 || abs(actual.originY - original.originY) > 1 {
                needsLayout = true
            }
        }
        return !needsLayout || driver.restoreLayout(usableOriginals)
    }

    private func identityCanCrossSession(_ uuid: String, journal: DisplayRecoveryJournal) -> Bool {
        // The bridge's numeric-ID fallback is explicitly session-local.
        journal.systemSessionID == DisplayRecoverySession.identifier || !uuid.hasPrefix("cg-")
    }

    private func restoreAfterFailure() {
        let previousMessage = messageCode
        state = .recovering
        restoreAll()
        if messageCode == .userOverride { messageCode = previousMessage ?? .transactionFailed }
    }

    private func waitForUsableDisplay(uuid: String, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if snapshot().contains(where: { $0.uuid == uuid && $0.isVirtual && $0.isUsable }) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return false
    }

    private func snapshot(journal: DisplayRecoveryJournal? = nil) -> [DisplayControlDisplay] {
        var onlineDisplays = driver.displays()
        let trackedJournal = journal ?? loadJournal()
        let disabled = Set(trackedJournal?.disabledDisplayUUIDs ?? [])
        // Some drivers keep a disabled panel online. Its live row needs the
        // same per-panel restore action as a synthetic offline row.
        for index in onlineDisplays.indices {
            let panel = onlineDisplays[index]
            guard !panel.isVirtual, !panel.isActive, disabled.contains(panel.uuid),
                  let trackedJournal, identityCanCrossSession(panel.uuid, journal: trackedJournal),
                  onlineDisplays.filter({ $0.uuid == panel.uuid }).count == 1 else { continue }
            onlineDisplays[index].isOwned = true
        }
        let onlineUUIDs = Set(onlineDisplays.map { $0.uuid })
        let disabledRows = (trackedJournal?.originalDisplays ?? []).filter { disabled.contains($0.uuid) && !onlineUUIDs.contains($0.uuid) }
            .map { original in
                DisplayControlDisplay(
                    uuid: original.uuid,
                    displayID: original.displayID,
                    name: original.name,
                    isBuiltIn: original.isBuiltIn,
                    isVirtual: original.isVirtual,
                    isOnline: false,
                    isActive: false,
                    isMain: false,
                    width: original.width,
                    height: original.height,
                    isOwned: true,
                    isAsleep: original.isAsleep,
                    vendorID: original.vendorID,
                    productID: original.productID,
                    serialNumber: original.serialNumber,
                    originX: original.originX,
                    originY: original.originY
                )
            }
        return onlineDisplays + disabledRows
    }

    private func hasUsablePhysicalDisplay() -> Bool {
        DisplayControlSafety.hasIndependentPhysicalOutput(in: driver.displays())
    }

    private func topologyIsContinuous(_ journal: DisplayRecoveryJournal) -> Bool {
        guard journal.phase != .prepared,
              journal.phase != .creatingVirtual,
              journal.phase != .complete else { return true }
        let displays = driver.displays()
        let onlineActive = displays.filter {
            $0.isOnline && $0.isActive && $0.width > 0 && $0.height > 0
        }
        // The OS can reactivate a panel after the initial readback. Don't
        // confirm or renew that stale configuration, or silently disable it
        // a second time. The normal rollback will verify the original layout.
        if journal.phase == .active,
           onlineActive.contains(where: { journal.disabledDisplayUUIDs.contains($0.uuid) }) {
            return false
        }
        if journal.policy == .remoteVirtualOnly || journal.policy == .remoteVirtualWithPhysical {
            guard let selectedUUID = journal.virtualDisplayUUID else { return true }
            guard let selected = onlineActive.first(where: { $0.uuid == selectedUUID && $0.isVirtual && $0.isOwned })
            else { return false }
            if journal.policy == .remoteVirtualOnly {
                return !journal.virtualSelectionConfirmed || (selected.isMain && selected.mirrorMasterUUID == nil)
            }
        }
        if let retainedPhysicalUUID {
            let physical = onlineActive.filter { !$0.isVirtual && ($0.uuid == retainedPhysicalUUID || !$0.isAsleep) }
            guard physical.count == 1, let retained = physical.first else { return false }
            return retained.uuid == retainedPhysicalUUID && retained.isMain && retained.mirrorMasterUUID == nil
        }
        return onlineActive.contains { !$0.isVirtual && $0.mirrorMasterUUID == nil }
    }
}

public final class MacDisplayTopologyDriver: DisplayTopologyDriving, @unchecked Sendable {
    private struct VirtualDisplayHandle {
        var token: MDVirtualDisplayToken
        var createdAt: Date
    }

    private let lock = NSRecursiveLock()
    private var virtualDisplays: [String: VirtualDisplayHandle] = [:]
    private var releasedVirtualDisplays: Set<String> = []

    public init() {}

    public var displayEnableAPIAvailable: Bool { MDDisplayEnabledAPIAvailable() }
    public var virtualDisplayAPIAvailable: Bool { MDVirtualDisplayAPIAvailable() }

    public func displays() -> [DisplayControlDisplay] {
        lock.lock()
        defer { lock.unlock() }
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count <= 32 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).compactMap { display(id: $0) }
    }

    public func setEnabled(_ display: DisplayControlDisplay, enabled: Bool) -> Bool {
        let current = displays()
        if let sameID = current.first(where: { $0.displayID == display.displayID }), sameID.uuid != display.uuid {
            return false
        }
        let matches = current.filter { $0.uuid == display.uuid }
        guard matches.count <= 1 else { return false }
        if let sameUUID = matches.first {
            if enabled && sameUUID.isUsable { return true }
            guard enabled || (sameUUID.isUsable && !sameUUID.isMain && !sameUUID.isVirtual) else { return false }
            guard enabled || current.contains(where: {
                $0.uuid != sameUUID.uuid && $0.isUsable && $0.mirrorMasterUUID == nil && (!$0.isVirtual || $0.isOwned)
            }) else { return false }
        } else if !enabled {
            return false
        }
        var errorCode: Int32 = 0
        return MDDisplaySetEnabled(matches.first?.displayID ?? display.displayID, enabled, &errorCode)
    }

    public func setMain(_ display: DisplayControlDisplay) -> Bool {
        guard let current = displays().first(where: { $0.uuid == display.uuid && $0.isUsable }) else { return false }
        var errorCode: Int32 = 0
        return MDDisplaySetMain(current.displayID, &errorCode)
    }

    public func restoreLayout(_ originals: [DisplayControlDisplay]) -> Bool {
        let current = displays()
        let candidates = originals.filter(\.isUsable)
        let matches = candidates.compactMap { original -> (DisplayControlDisplay, DisplayControlDisplay)? in
            guard let present = current.first(where: { $0.uuid == original.uuid && $0.isUsable }) else { return nil }
            return (original, present)
        }
        guard matches.count == candidates.count else { return false }
        guard !matches.isEmpty else { return true }
        let ids = matches.map { CGDirectDisplayID($0.1.displayID) }
        let origins = matches.map { CGPoint(x: $0.0.originX, y: $0.0.originY) }
        var errorCode: Int32 = 0
        let configured = ids.withUnsafeBufferPointer { idBuffer in
            origins.withUnsafeBufferPointer { originBuffer in
                guard let idBase = idBuffer.baseAddress, let originBase = originBuffer.baseAddress else { return false }
                return MDDisplayRestoreOrigins(idBase, originBase, ids.count, &errorCode)
            }
        }
        guard configured else { return false }
        let after = displays()
        return matches.allSatisfy { original, present in
            guard let actual = after.first(where: { $0.uuid == present.uuid && $0.isUsable }) else { return false }
            return abs(actual.originX - original.originX) <= 1 && abs(actual.originY - original.originY) <= 1
        }
    }

    public func createVirtual(_ spec: DisplayVirtualSpec, name: String) -> DisplayVirtualCreation? {
        guard virtualDisplayAPIAvailable, spec.validationError == nil else { return nil }
        lock.lock()
        defer { lock.unlock() }
        var displayID: CGDirectDisplayID = 0
        var settingsApplied = ObjCBool(false)
        guard let token = MDVirtualDisplayCreate(
            UInt32(spec.width),
            UInt32(spec.height),
            spec.hiDPI,
            spec.refreshRate,
            name,
            &displayID,
            &settingsApplied
        ) else { return nil }
        guard let uuid = uuid(for: displayID) else {
            // Keep the object alive. An unidentifiable virtual output must never
            // be released while the physical topology is uncertain.
            virtualDisplays["unidentified-\(displayID)"] = VirtualDisplayHandle(token: token, createdAt: Date())
            return nil
        }
        virtualDisplays[uuid] = VirtualDisplayHandle(token: token, createdAt: Date())
        releasedVirtualDisplays.remove(uuid)
        return DisplayVirtualCreation(uuid: uuid, settingsApplied: settingsApplied.boolValue)
    }

    public func destroyVirtual(uuid: String, now: Date) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let handle = virtualDisplays[uuid] else {
            // After a helper restart an absent UUID is already released. A
            // still-present orphan has no owned handle: retain recovery and
            // report failure rather than pretending it was destroyed.
            return !displays().contains(where: { $0.uuid == uuid })
        }
        guard now.timeIntervalSince(handle.createdAt) >= 2.5 else { return false }
        guard DisplayControlSafety.hasIndependentPhysicalOutput(in: displays()) else { return false }
        MDVirtualDisplayRelease(handle.token)
        virtualDisplays.removeValue(forKey: uuid)
        releasedVirtualDisplays.insert(uuid)
        return !displays().contains(where: { $0.uuid == uuid })
    }

    private func display(id: CGDirectDisplayID) -> DisplayControlDisplay? {
        guard let displayUUID = uuid(for: id), let mode = CGDisplayCopyDisplayMode(id) else { return nil }
        let vendor = CGDisplayVendorNumber(id)
        let virtual = vendor == 0x5555
        let builtIn = CGDisplayIsBuiltin(id) != 0
        let mirrorID = CGDisplayMirrorsDisplay(id)
        let mirrorUUID = mirrorID == 0 ? nil : uuid(for: mirrorID)
        let bounds = CGDisplayBounds(id)
        let owned = virtualDisplays[displayUUID] != nil
        return DisplayControlDisplay(
            uuid: displayUUID,
            displayID: id,
            name: "\(virtual ? "Virtual" : (builtIn ? "Built-in" : "External")) Display · \(displayUUID.prefix(8))",
            isBuiltIn: builtIn,
            isVirtual: virtual,
            isOnline: CGDisplayIsOnline(id) != 0,
            isActive: CGDisplayIsActive(id) != 0,
            isMain: CGDisplayIsMain(id) != 0,
            width: mode.pixelWidth,
            height: mode.pixelHeight,
            isOwned: owned,
            isAsleep: CGDisplayIsAsleep(id) != 0,
            mirrorMasterUUID: mirrorUUID,
            vendorID: vendor,
            productID: CGDisplayModelNumber(id),
            serialNumber: CGDisplaySerialNumber(id),
            originX: Double(bounds.origin.x),
            originY: Double(bounds.origin.y)
        )
    }

    private func uuid(for id: CGDirectDisplayID) -> String? {
        var buffer = [CChar](repeating: 0, count: 128)
        guard MDDisplayUUID(id, &buffer, buffer.count) else { return nil }
        let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
        return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
