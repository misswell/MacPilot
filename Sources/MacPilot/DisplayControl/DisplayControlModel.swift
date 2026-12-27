import AppKit
import Combine
import Foundation
import MacPilotDisplayControlCore
import ServiceManagement
import SwiftUI

@MainActor
final class DisplayControlModel: ObservableObject, ManagedFeature {
    let identifier = "displayControl"
    @Published private(set) var isRunning = false
    @Published private(set) var settings = DisplayControlSettings()
    @Published private(set) var snapshot: DisplayControlResponse?
    @Published private(set) var errorKey: String?
    @Published private(set) var isBusy = false
    @Published private(set) var uuObservation = UUSessionObservation(status: .disconnected)
    @Published private(set) var now = Date()
    var language: AppLanguage = .system
    var persist: (() -> Void)?
    var recoveryShortcutConflict: (() -> Bool)?
    private let client: any DisplayRecoverySending
    private let monitor: UUSessionMonitor
    private let recoveryService: any DisplayRecoveryRegistering
    @Published private(set) var isPreparingHelper = false
    private var pollTask: Task<Void, Never>?
    private var operationTask: Task<Void, Never>?
    private var serviceLifecycleTask: Task<Void, Never>?
    private var deferredRemovalTask: Task<Void, Never>?
    private let cleanupProbeDelay: Duration
    private var prepareTask: Task<Void, Never>?
    private var prepareTaskID: UInt64?
    private var activePreparation: UInt64?
    private var preparationSequence: UInt64 = 0
    private var unregisterTask: Task<Void, Error>?
    private var serviceLifecycleGeneration = UUID()
    private var resumeServiceRegistration = false
    private let managesServiceLifecycle: Bool
    private let hasInjectedClient: Bool
    private var sessionID: String?
    private var appliedSessionID: String?
    private var inhibitedSessionID: String?
    private var automaticApplyRetryDate: Date?
    private var automaticApplyFailureCount = 0
    private var automaticApplyRetrySessionID: String?
    private var operationEpoch = UUID()
    private struct PendingRelease {
        var request: DisplayControlRequest
        let originalGeneration: UUID?
        var retryDate: Date
        var failures = 0
    }
    private var pendingRelease: PendingRelease?
    private var releaseErrorKey: String?
    private var recoveryReleaseRequested = false
    private var consecutiveIdleFailures = 0
    private let showsConfirmation: Bool
    private let prepareVisibleOutputs: () -> Bool
    private let controlStateChanged: (Bool) -> Void
    private let clockNow: () -> Date
    private let registerTerminationOwner: @MainActor (DisplayControlModel) -> Void
    private var confirmationPanel: NSPanel?
    private var guidancePanel: NSPanel?

    init(client: (any DisplayRecoverySending)? = nil, monitor: UUSessionMonitor? = nil,
         showsConfirmation: Bool = true, prepareVisibleOutputs: (() -> Bool)? = nil,
         controlStateChanged: ((Bool) -> Void)? = nil,
         recoveryService: (any DisplayRecoveryRegistering)? = nil,
         cleanupProbeDelay: Duration = .seconds(15),
         clockNow: @escaping () -> Date = Date.init,
         terminationOwnerRegistration: (@MainActor (DisplayControlModel) -> Void)? = nil) {
        self.client = client ?? DisplayRecoveryClient()
        self.hasInjectedClient = client != nil
        // Injected clients never acquire or remove the user's real service.
        self.managesServiceLifecycle = recoveryService != nil || (
            client == nil && !SmartCaptureToast.isTestHost && Bundle.main.bundleURL.pathExtension != "xctest"
        )
        self.recoveryService = recoveryService ?? DisplayRecoveryRegistration()
        self.cleanupProbeDelay = cleanupProbeDelay
        self.monitor = monitor ?? UUSessionMonitor()
        self.showsConfirmation = showsConfirmation
        self.prepareVisibleOutputs = prepareVisibleOutputs ?? {
            if DisplayPower.isBlanked { DisplayPower.unblankDisplay() }
            return !DisplayPower.isBlanked
        }
        self.controlStateChanged = controlStateChanged ?? { DisplayPower.topologyControlIsActive = $0 }
        self.clockNow = clockNow
        self.registerTerminationOwner = terminationOwnerRegistration ?? { DisplayControlTermination.owner = $0 }
        self.monitor.onChange = { [weak self] observation, id in
            guard let self else { return }
            let changed = self.uuObservation != observation || self.sessionID != id
            if self.sessionID != id {
                self.automaticApplyRetryDate = nil
                self.automaticApplyFailureCount = 0
                self.automaticApplyRetrySessionID = nil
            }
            if self.uuObservation != observation { self.uuObservation = observation }
            self.sessionID = id
            if id == nil, observation.status == .disconnected {
                self.inhibitedSessionID = nil
            }
            if changed, self.isRunning { self.restartPolling() }
        }
    }

    var displays: [DisplayControlDisplay] { snapshot?.displays ?? [] }
    var helperReady: Bool { consecutiveIdleFailures == 0 && snapshot?.helperReady == true }
    var hasControl: Bool {
        // An unacknowledged release is an exit barrier even if the last
        // snapshot happened to be idle.
        if pendingRelease != nil { return true }
        if snapshot?.state == .idle, snapshot?.message == "recoveryIncomplete",
           managesServiceLifecycle, recoveryService.status != .enabled { return true }
        guard let state = snapshot?.state else { return false }
        return ![.idle, .unavailable].contains(state)
    }
    // Owning an active configuration and owing recovery are different: a
    // recovery reply must never cause the GUI to renew a control lease.
    var holdsControl: Bool {
        guard pendingRelease == nil else { return false }
        guard let state = snapshot?.state else { return false }
        return [.active, .awaitingVirtualConfirmation, .awaitingKeepConfirmation].contains(state)
    }
    var hasRecoveryObligation: Bool {
        if pendingRelease != nil { return true }
        if snapshot?.state == .idle, snapshot?.message == "recoveryIncomplete" { return true }
        guard let state = snapshot?.state else { return false }
        return [.recovering, .recoveryRequired, .failed].contains(state)
    }
    private var recoveryWasHandedOff: Bool {
        guard pendingRelease == nil, let snapshot else { return false }
        return (snapshot.state == .idle && snapshot.message == "recoveryIncomplete")
            || (recoveryReleaseRequested && [.recovering, .recoveryRequired].contains(snapshot.state))
    }
    /// Lease renewal and recovery stay responsive; an idle helper needs only
    /// occasional status checks. Commands and remote-session changes wake it.
    var pollInterval: Duration {
        if holdsControl || hasRecoveryObligation || isBusy
            || isPreparingHelper || uuObservation.status != .disconnected {
            return .seconds(1)
        }
        if consecutiveIdleFailures > 0 {
            return .seconds(min(60, 1 << min(consecutiveIdleFailures, 6)))
        }
        return snapshot == nil ? .seconds(1) : .seconds(15)
    }

    var remainingSeconds: Int {
        max(0, Int(ceil((snapshot?.confirmationDeadline ?? now).timeIntervalSince(now))))
    }
    var canChange: Bool {
        guard let snapshot else { return false }
        return isRunning && helperReady && !isBusy && !isPreparingHelper && !hasRecoveryObligation && snapshot.confirmationDeadline == nil
            && (snapshot.state == .idle || (snapshot.state == .active && snapshot.remoteSessionID == nil
                && (snapshot.policy == nil || snapshot.policy == .localPhysical)))
    }
    var canRestoreSingleDisplay: Bool { !isBusy && pendingRelease == nil }
    var isConfirmingVirtual: Bool { snapshot?.state == .awaitingVirtualConfirmation }

    func t(_ key: String) -> String { AppText.value(key, language: language) }

    func applyLoadedSettings(_ value: DisplayControlSettings) { settings = value }
    func setEnabled(_ value: Bool) { settings.isEnabled = value; persist?() }

    func updateSettings(_ edit: (inout DisplayControlSettings) -> Void) {
        edit(&settings)
        persist?()
        // Changing a rule must not mutate the only output in the middle of a
        // connection. User can explicitly apply it after reviewing the new rule.
        if hasControl { restore() }
        syncMonitor()
    }

    func start() {
        guard !isRunning, settings.isEnabled else { return }
        cancelDeferredRemoval()
        if pendingRelease != nil {
            operationEpoch = UUID()
            operationTask?.cancel()
            operationTask = nil
            isBusy = false
        }
        isRunning = true
        serviceLifecycleGeneration = UUID()
        let generation = serviceLifecycleGeneration
        if serviceLifecycleTask != nil || resumeServiceRegistration || unregisterTask != nil {
            isBusy = true
            let pending = serviceLifecycleTask
            serviceLifecycleTask = Task { [weak self] in
                await pending?.value
                guard let self, self.isRunning,
                      generation == self.serviceLifecycleGeneration else { return }
                await self.awaitInFlightUnregister()
                guard self.isRunning,
                      generation == self.serviceLifecycleGeneration else { return }
                self.serviceLifecycleTask = nil
                self.isBusy = false
                guard self.activateServiceIfNeeded() else { return }
                self.beginRunning()
            }
            return
        }
        guard activateServiceIfNeeded() else { return }
        beginRunning()
    }

    /// Registration is persisted by launchd, while the in-memory resume flag
    /// is not. Re-enabling after a full app restart must restore it as well.
    private func activateServiceIfNeeded() -> Bool {
        guard managesServiceLifecycle else { return true }
        do {
            if recoveryService.status != .enabled, recoveryService.status != .requiresApproval {
                try recoveryService.register()
            }
            guard recoveryService.status == .enabled else {
                errorKey = "displayHelperApproval"
                return false
            }
            resumeServiceRegistration = false
            return true
        } catch {
            errorKey = "displayHelperInstallFailed"
            return false
        }
    }

    private func beginRunning() {
        isBusy = false
        startRunningResources()
        restartPolling()
    }

    /// Completes the in-memory half of startup after the helper becomes usable.
    /// Approval can happen while this model is already marked running, so that
    /// transition must also install the UU monitor and termination owner.
    private func startRunningResources() {
        guard isRunning else { return }
        if showsConfirmation { registerTerminationOwner(self) }
        syncMonitor()
    }

    private func restartPolling(immediately: Bool = true) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            if !immediately {
                guard let self else { return }
                do { try await Task.sleep(for: self.pollInterval) } catch { return }
            }
            while !Task.isCancelled {
                guard let self else { return }
                await self.poll()
                do { try await Task.sleep(for: self.pollInterval) } catch { return }
            }
        }
    }

    func stop() {
        cancelDeferredRemoval()
        isRunning = false
        serviceLifecycleGeneration = UUID()
        cancelPreparation()
        monitor.stop()
        pollTask?.cancel()
        pollTask = nil
        guard managesServiceLifecycle else {
            if hasInjectedClient {
                if pendingRelease == nil {
                    if !recoveryWasHandedOff { restore() }
                } else {
                    operationEpoch = UUID()
                    operationTask?.cancel()
                    operationTask = nil
                    isBusy = false
                }
            }
            return
        }
        inhibitedSessionID = sessionID
        operationEpoch = UUID()
        operationTask?.cancel()
        operationTask = nil
        isBusy = false
        confirmationPanel?.close()
        confirmationPanel = nil
        guidancePanel?.close()
        guidancePanel = nil
        isBusy = true
        let pending = serviceLifecycleTask
        let generation = serviceLifecycleGeneration
        serviceLifecycleTask = Task { [weak self] in
            await pending?.value
            guard let self else { return }
            await self.releaseRecoveryService(generation: generation)
            if generation == self.serviceLifecycleGeneration, !self.isRunning {
                self.serviceLifecycleTask = nil
                self.isBusy = false
                if self.hasRecoveryObligation, self.recoveryService.status == .enabled {
                    self.scheduleDeferredRemoval(generation: generation)
                }
            }
        }
    }

    func removeUnusedServiceRegistration() {
        guard managesServiceLifecycle, !isRunning else { return }
        stop()
    }

    var isServiceCleanupPending: Bool { serviceLifecycleTask != nil }

    private func cancelDeferredRemoval() {
        deferredRemovalTask?.cancel()
        deferredRemovalTask = nil
    }

    /// The feature is off but the helper may still be waiting for a display
    /// to reconnect. Only probe status, never renew or replay the old lease.
    private func scheduleDeferredRemoval(generation: UUID) {
        deferredRemovalTask = Task { [weak self, cleanupProbeDelay] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: cleanupProbeDelay) } catch { return }
                guard let self, !self.isRunning, self.serviceLifecycleGeneration == generation,
                      self.recoveryService.status == .enabled else { return }
                do {
                    let response = try await self.client.send(.init(command: .status))
                    guard !Task.isCancelled, !self.isRunning, self.serviceLifecycleGeneration == generation else { return }
                    self.settlePendingRelease(from: response)
                    self.apply(response)
                    if response.isRestorationComplete {
                        try await self.unregisterRecoveryService()
                        guard !Task.isCancelled, self.serviceLifecycleGeneration == generation else { return }
                        self.snapshot = nil
                        self.deferredRemovalTask = nil
                        return
                    }
                    if !self.hasRecoveryObligation { return }
                } catch {
                    guard !Task.isCancelled, self.serviceLifecycleGeneration == generation else { return }
                    self.recordUnavailable()
                }
            }
        }
    }

    private func cancelPreparation() {
        prepareTask?.cancel()
        prepareTask = nil
        prepareTaskID = nil
        activePreparation = nil
        isPreparingHelper = false
    }

    /// Waits for a removal that a preparation already started. Its status
    /// probe is not awaited: closing or re-enabling only needs the service
    /// to be gone before inspecting or registering it again.
    private func awaitInFlightUnregister() async {
        if let task = unregisterTask { _ = try? await task.value }
    }

    /// Runs the removal as its own task so closing or re-enabling can wait for
    /// the removal itself without waiting for the preparation's status probe.
    private func unregisterRecoveryService() async throws {
        let task = Task { try await recoveryService.unregister() }
        unregisterTask = task
        defer { unregisterTask = nil }
        try await task.value
    }

    /// Finish recovery before removing launchd's registration. An unsuccessful
    /// recovery deliberately keeps the helper alive as a safety obligation.
    private func releaseRecoveryService(generation: UUID) async {
        await awaitInFlightUnregister()
        guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return }
        guard recoveryService.status == .enabled || recoveryService.status == .requiresApproval else {
            if !hasRecoveryObligation && !hasControl { snapshot = nil }
            return
        }
        resumeServiceRegistration = true
        if recoveryService.status == .enabled {
            var restored = false
            if let pending = pendingRelease {
                do {
                    let response = try await client.send(.init(command: .status))
                    guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return }
                    let settled = settlePendingRelease(from: response)
                    apply(response)
                    if settled {
                        guard response.isRestorationComplete else { return }
                        restored = true
                    } else if response.state != .idle {
                        guard let original = pending.originalGeneration,
                              response.generation == original, response.state != .unavailable else { return }
                    }
                } catch {
                    guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return }
                    deferReleaseRetry(errorKey: "displayHelperUnavailable")
                    recordUnavailable()
                    return
                }
            }
            let alreadyReleased = recoveryWasHandedOff
            for attempt in 0..<5 where !restored {
                do {
                    guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return }
                    let command: DisplayControlCommand = attempt == 0 && !alreadyReleased ? .restore : .status
                    let request: DisplayControlRequest
                    if command == .restore {
                        if let pending = pendingRelease, pending.request.targetUUID == nil {
                            request = pending.request
                        } else {
                            request = beginRelease(targetUUID: nil)
                        }
                    } else {
                        request = .init(command: .status)
                    }
                    let response = try await client.send(request)
                    guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return }
                    if command == .restore {
                        acknowledgeRelease(response, targetUUID: nil)
                    } else if pendingRelease != nil, settlePendingRelease(from: response),
                              response.state != .idle && response.state != .recovering && response.state != .recoveryRequired {
                        apply(response)
                        return
                    }
                    apply(response)
                    if response.isRestorationComplete { restored = true; break }
                    // An idle response can still carry a disconnected display's
                    // journal. Keep the service and let it retry independently.
                    if response.state == .idle { return }
                } catch {
                    guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return }
                    if pendingRelease != nil { deferReleaseRetry(errorKey: "displayHelperUnavailable") }
                    recordUnavailable()
                }
                if attempt < 4 { try? await Task.sleep(for: .seconds(1)) }
            }
            guard restored else { return }
        } else if hasControl || hasRecoveryObligation {
            return
        }
        guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return }
        do {
            try await recoveryService.unregister()
            if generation == serviceLifecycleGeneration, !isRunning { snapshot = nil }
        } catch {
            if errorKey != "displayHelperUnavailable" { errorKey = "displayHelperUnavailable" }
        }
    }

    func restoreBeforeTermination() async -> Bool {
        cancelDeferredRemoval()
        let wasRunning = isRunning
        isRunning = false
        serviceLifecycleGeneration = UUID()
        let generation = serviceLifecycleGeneration
        cancelPreparation()
        monitor.stop()
        pollTask?.cancel()
        pollTask = nil
        inhibitedSessionID = sessionID
        operationEpoch = UUID()
        operationTask?.cancel()
        operationTask = nil
        isBusy = false
        confirmationPanel?.close()
        confirmationPanel = nil
        guidancePanel?.close()
        guidancePanel = nil
        if managesServiceLifecycle {
            await serviceLifecycleTask?.value
            guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return false }
            serviceLifecycleTask = nil
            await awaitInFlightUnregister()
            guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return false }
            if recoveryService.status != .enabled, !hasControl, !hasRecoveryObligation { return true }
        }
        if pendingRelease == nil, snapshot?.state == .idle, snapshot?.message == "recoveryIncomplete" {
            if !managesServiceLifecycle || recoveryService.status == .enabled { return true }
            if wasRunning { start() }
            return false
        }
        var shouldSendRestore = !recoveryWasHandedOff
        if let pending = pendingRelease {
            do {
                let response = try await client.send(.init(command: .status))
                guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return false }
                let settled = settlePendingRelease(from: response)
                apply(response)
                if settled {
                    if response.isRestorationComplete
                        || (response.state == .idle && response.message == "recoveryIncomplete"
                            && (!managesServiceLifecycle || recoveryService.status == .enabled)) { return true }
                    if [.recovering, .recoveryRequired].contains(response.state) {
                        shouldSendRestore = false
                    } else {
                        if wasRunning { start() }
                        return false
                    }
                } else if response.state != .idle {
                    guard let original = pending.originalGeneration,
                          response.generation == original, response.state != .unavailable else {
                        if wasRunning { start() }
                        return false
                    }
                }
            } catch {
                guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return false }
                deferReleaseRetry(errorKey: "displayHelperUnavailable")
                recordUnavailable()
                if wasRunning { start() }
                return false
            }
        }
        for attempt in 0..<5 {
            do {
                guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return false }
                let request: DisplayControlRequest
                if attempt == 0 && shouldSendRestore {
                    if let pending = pendingRelease, pending.request.targetUUID == nil {
                        request = pending.request
                    } else {
                        request = beginRelease(targetUUID: nil)
                    }
                } else {
                    request = .init(command: .status)
                }
                let response = try await client.send(request)
                guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return false }
                if request.command == .restore {
                    acknowledgeRelease(response, targetUUID: nil)
                } else if pendingRelease != nil, settlePendingRelease(from: response),
                          response.state != .idle && response.state != .recovering && response.state != .recoveryRequired {
                    apply(response)
                    if wasRunning { start() }
                    return false
                }
                apply(response)
                if response.isRestorationComplete { return true }
                if pendingRelease == nil, response.state == .idle, response.message == "recoveryIncomplete",
                   !managesServiceLifecycle || recoveryService.status == .enabled {
                    return true
                }
            } catch {
                guard generation == serviceLifecycleGeneration, !isRunning, !Task.isCancelled else { return false }
                if pendingRelease != nil { deferReleaseRetry(errorKey: "displayHelperUnavailable") }
                recordUnavailable()
            }
            do { try await Task.sleep(for: .seconds(1)) } catch { break }
        }
        if wasRunning { start() }
        return false
    }

    func prepareHelper() {
        guard prepareTask == nil else { return }
        preparationSequence &+= 1
        let taskID = preparationSequence
        prepareTaskID = taskID
        prepareTask = Task { [weak self] in
            guard let self else { return }
            await self.prepareHelperAndRefresh()
            if self.prepareTaskID == taskID {
                self.prepareTask = nil
                self.prepareTaskID = nil
            }
        }
    }

    func prepareHelperAndRefresh() async {
        // A task cancelled before its body started (feature closed first) must
        // not capture the new session's generation and prepare for it.
        guard !Task.isCancelled else { return }
        guard !isPreparingHelper, !isBusy, !hasControl, serviceLifecycleTask == nil else { return }
        guard recoveryShortcutConflict?() != true else { errorKey = "displayRecoveryShortcutConflict"; return }
        // Closing the feature (or a new session) moves this generation. Every
        // await below must re-check it before touching the service or snapshot:
        // a late reply from a closed session must never re-register the helper
        // or write its state back into the new session.
        let generation = serviceLifecycleGeneration
        preparationSequence &+= 1
        let preparation = preparationSequence
        activePreparation = preparation
        isPreparingHelper = true
        pollTask?.cancel()
        pollTask = nil
        defer {
            if activePreparation == preparation {
                activePreparation = nil
                isPreparingHelper = false
                if isRunning, !isBusy { restartPolling(immediately: false) }
            }
        }
        do {
            if recoveryService.status == .enabled {
                do {
                    // An enabled registration can still point at an executable
                    // removed by an update. Only a live reply proves it works.
                    let response = try await client.send(.init(command: .status))
                    guard generation == serviceLifecycleGeneration, !Task.isCancelled else { return }
                    apply(response)
                    startRunningResources()
                    return
                } catch {
                    guard generation == serviceLifecycleGeneration, !Task.isCancelled else { return }
                    // An in-flight poll can reveal that this helper owns pending
                    // recovery. Do not cycle it once control has become active.
                    guard !hasControl, !hasRecoveryObligation else {
                        recordUnavailable()
                        return
                    }
                    try await unregisterRecoveryService()
                    guard generation == serviceLifecycleGeneration, !Task.isCancelled else { return }
                }
            }
            guard generation == serviceLifecycleGeneration, !Task.isCancelled else { return }
            if recoveryService.status != .requiresApproval {
                try recoveryService.register()
            }
            guard generation == serviceLifecycleGeneration, !Task.isCancelled else { return }
            guard recoveryService.status == .enabled else {
                errorKey = "displayHelperApproval"
                return
            }
            startRunningResources()
            await refresh()
        } catch {
            guard generation == serviceLifecycleGeneration, !Task.isCancelled else { return }
            errorKey = "displayHelperInstallFailed"
        }
    }

    func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    func refresh() async {
        guard !isBusy, !Task.isCancelled else { return }
        if isRunning {
            pollTask?.cancel()
            pollTask = nil
        }
        let epoch = operationEpoch
        do {
            let response = try await client.send(.init(command: .status))
            guard epoch == operationEpoch, !Task.isCancelled else { return }
            if managesServiceLifecycle, recoveryService.status == .enabled {
                startRunningResources()
            }
            settlePendingRelease(from: response)
            apply(response)
        }
        catch {
            guard epoch == operationEpoch, !Task.isCancelled else { return }
            recordUnavailable()
        }
        guard epoch == operationEpoch, !Task.isCancelled else { return }
        if isRunning, !isPreparingHelper, !isBusy { restartPolling(immediately: false) }
    }

    func disable(_ display: DisplayControlDisplay) {
        guard canChange else { return }
        perform(.init(command: .disable, targetUUID: display.uuid, generation: snapshot?.generation, policy: .localPhysical))
    }

    func keepOnly(_ display: DisplayControlDisplay) {
        guard canChange, !display.isVirtual else { return }
        perform(.init(command: .keepOnly, targetUUID: display.uuid, generation: snapshot?.generation, policy: .localPhysical))
    }

    private func beginRelease(targetUUID: String?) -> DisplayControlRequest {
        let generation = snapshot?.generation
        let request = DisplayControlRequest(command: .restore, operationID: UUID(), targetUUID: targetUUID,
            generation: targetUUID == nil ? nil : generation)
        pendingRelease = PendingRelease(request: request, originalGeneration: generation, retryDate: clockNow())
        releaseErrorKey = nil
        return request
    }

    private func deferReleaseRetry(errorKey: String?) {
        guard var pending = pendingRelease else { return }
        pending.failures = min(pending.failures + 1, 5)
        pending.retryDate = clockNow().addingTimeInterval(TimeInterval(min(30, 1 << pending.failures)))
        pendingRelease = pending
        if let errorKey { releaseErrorKey = errorKey }
    }

    private func acknowledgeRelease(_ response: DisplayControlResponse, targetUUID: String?) {
        guard response.operationStatus != .accepted, response.operationStatus != .interrupted else {
            if response.operationStatus == .interrupted, var pending = pendingRelease {
                pending.request = pending.request.identifyingOperation(UUID())
                pendingRelease = pending
            }
            deferReleaseRetry(errorKey: response.message.map { "displayError_" + $0 })
            return
        }
        let backgroundRecovery = [.recovering, .recoveryRequired].contains(response.state)
            || (response.state == .idle && response.message == "recoveryIncomplete")
        let restoredTarget = targetUUID.map { target in
            DisplayControlSafety.usableTarget(target, in: response.displays) != nil && response.message == nil
        } ?? false
        guard response.isRestorationComplete || backgroundRecovery || restoredTarget else {
            deferReleaseRetry(errorKey: response.message.map { "displayError_" + $0 })
            return
        }
        pendingRelease = nil
        releaseErrorKey = nil
        recoveryReleaseRequested = true
    }

    @discardableResult
    private func settlePendingRelease(from response: DisplayControlResponse) -> Bool {
        guard let pending = pendingRelease else { return true }
        // A row restore can succeed without ending the other panels' lease.
        // Only a live view of this generation can substitute for its lost reply.
        let rowRestored = pending.request.targetUUID.map { target in
            pending.originalGeneration != nil && response.generation == pending.originalGeneration
                && [.active, .awaitingKeepConfirmation].contains(response.state)
                && DisplayControlSafety.usableTarget(target, in: response.displays) != nil
        } ?? false
        if rowRestored || response.isRestorationComplete || [.recovering, .recoveryRequired].contains(response.state)
            || (response.state == .idle && response.message == "recoveryIncomplete") {
            acknowledgeRelease(response, targetUUID: pending.request.targetUUID)
            return pendingRelease == nil
        }
        if let original = pending.originalGeneration, let current = response.generation, current != original {
            pendingRelease = nil
            releaseErrorKey = nil
            recoveryReleaseRequested = false
            return true
        }
        return false
    }

    func restore(targetUUID: String? = nil) {
        // A full release may supersede a row restore, never the reverse.
        guard targetUUID == nil || pendingRelease == nil else { return }
        inhibitedSessionID = sessionID
        appliedSessionID = nil
        // Supersede UI callbacks; helper also fences stale commands itself.
        operationEpoch = UUID()
        operationTask?.cancel()
        operationTask = nil
        confirmationPanel?.close()
        confirmationPanel = nil
        guidancePanel?.close()
        guidancePanel = nil
        // Emergency release cannot be rejected merely because a topology reply
        // or a confirmation changed the generation since the last poll.
        let request = beginRelease(targetUUID: targetUUID)
        perform(request, restoring: true)
    }

    /// Applies the UU rule for the current connection.
    ///
    /// `userInitiated` is true only for the button in the settings page. That
    /// explicit request is the one thing allowed to clear the per-session
    /// override left by a confirmation timeout or an emergency release; the
    /// automatic rule must never clear it and undo the user's restored desktop.
    func applyRemotePolicy(userInitiated: Bool = false) {
        guard canChange, !hasControl else { return }
        guard uuObservation.status == .connected, let sessionID else {
            errorKey = "displayUURequired"
            DiagnosticLog.write("DisplayControl",
                "remote policy ignored reason=noUUState state=\(snapshot?.state.rawValue ?? "none") uu=\(uuObservation.status.rawValue)")
            return
        }
        if settings.uuPolicy == .keepPhysical {
            let target = DisplayControlMenuPolicy.target(uuid: settings.targetUUID, displays: displays)
            guard DisplayControlMenuPolicy.canKeepOnly(target, displays: displays) else {
                errorKey = "displaySelectTarget"
                return
            }
        }
        guard let request = Self.remotePolicyRequest(
            settings: settings,
            sessionID: sessionID,
            generation: snapshot?.generation,
            userInitiated: userInitiated
        ) else {
            errorKey = settings.uuPolicy == .keepPhysical ? "displaySelectTarget" : "displayInvalidSize"
            return
        }
        if userInitiated {
            inhibitedSessionID = nil
            automaticApplyRetryDate = nil
            automaticApplyFailureCount = 0
            automaticApplyRetrySessionID = nil
        } else if automaticApplyRetrySessionID == sessionID,
                  let automaticApplyRetryDate, clockNow() < automaticApplyRetryDate {
            return
        }
        DiagnosticLog.write("DisplayControl",
            "remote policy apply policy=\(settings.uuPolicy.rawValue) userInitiated=\(userInitiated) session=\(sessionID.prefix(8))")
        _ = perform(request, automaticRemoteSessionID: userInitiated ? nil : sessionID)
    }

    /// Builds the helper request for the UU rule.
    ///
    /// A pure seam so the automatic and the explicit paths can be proven to
    /// differ in exactly one field: `confirmed`, which the helper treats as
    /// permission to clear the per-session override.
    static func remotePolicyRequest(
        settings: DisplayControlSettings,
        sessionID: String,
        generation: UUID?,
        userInitiated: Bool
    ) -> DisplayControlRequest? {
        switch settings.uuPolicy {
        case .none:
            return nil
        case .keepPhysical:
            guard !settings.targetUUID.isEmpty else { return nil }
            return .init(command: .keepOnly, targetUUID: settings.targetUUID, generation: generation,
                         remoteSessionID: sessionID, confirmed: userInitiated, policy: .remotePhysical)
        case .virtualOnly, .addVirtual:
            guard settings.hasValidVirtualSize else { return nil }
            return .init(command: .prepareVirtual,
                         virtualSpec: .init(width: settings.virtualWidth, height: settings.virtualHeight, hiDPI: settings.hiDPI),
                         generation: generation, remoteSessionID: sessionID, confirmed: userInitiated,
                         policy: settings.uuPolicy == .virtualOnly ? .remoteVirtualOnly : .remoteVirtualWithPhysical)
        }
    }

    func confirm() {
        guard pendingRelease == nil, !hasRecoveryObligation, !isBusy, snapshot?.confirmationDeadline != nil else { return }
        if isConfirmingVirtual {
            guard uuObservation.status == .connected, sessionID != nil else { restore(); return }
        }
        perform(.init(command: isConfirmingVirtual ? .confirmVirtual : .confirmChange,
                      generation: snapshot?.generation, remoteSessionID: snapshot?.policy == .localPhysical ? nil : sessionID, confirmed: true))
    }

    private func syncMonitor() {
        if isRunning && settings.uuPolicy != .none { monitor.start() }
        else {
            monitor.stop(); uuObservation = .init(status: .disconnected); sessionID = nil
        }
    }

    func poll() async {
        if snapshot?.confirmationDeadline != nil { now = Date() }
        guard isRunning, !Task.isCancelled, !isBusy, !isPreparingHelper else { return }
        let epoch = operationEpoch
        do {
            if pendingRelease != nil {
                // Probe first: a failed send may have reached the helper. Never
                // replay an old global release against a different live session.
                let response = try await client.send(.init(command: .status))
                guard isRunning, !Task.isCancelled, epoch == operationEpoch else { return }
                if settlePendingRelease(from: response) {
                    apply(response)
                    return
                }
                apply(response)
                guard let pending = pendingRelease, clockNow() >= pending.retryDate else { return }
                if response.state != .idle {
                    guard let generation = pending.originalGeneration,
                          response.generation == generation, response.state != .unavailable else { return }
                }
                _ = perform(pending.request, restoring: true)
                return
            }
            let command: DisplayControlCommand
            if holdsControl {
                command = .heartbeat
            } else if hasRecoveryObligation, snapshot?.state != .idle, !recoveryReleaseRequested {
                // Ask once; the helper owns subsequent recovery retries.
                inhibitedSessionID = sessionID
                appliedSessionID = nil
                recoveryReleaseRequested = true
                restore()
                return
            } else {
                command = .status
            }
            let response = try await client.send(.init(command: command, generation: snapshot?.generation,
                remoteSessionID: command == .restore || snapshot?.policy == .localPhysical ? nil : (uuObservation.status == .connected ? sessionID : nil)))
            guard isRunning, !Task.isCancelled, epoch == operationEpoch else { return }
            let hadControl = hasControl
            apply(response)
            if hadControl && response.state == .idle { inhibitedSessionID = sessionID }
            if !hasControl, !hasRecoveryObligation, uuObservation.status == .connected, let sessionID,
               sessionID != inhibitedSessionID, sessionID != appliedSessionID, settings.uuPolicy != .none {
                applyRemotePolicy()
            }
        } catch {
            guard isRunning, !Task.isCancelled, epoch == operationEpoch else { return }
            recordUnavailable()
        }
    }

    private func recordUnavailable() {
        consecutiveIdleFailures = min(consecutiveIdleFailures + 1, 6)
        if pendingRelease != nil { releaseErrorKey = "displayHelperUnavailable" }
        if errorKey != "displayHelperUnavailable" { errorKey = "displayHelperUnavailable" }
    }

    @discardableResult
    private func perform(_ request: DisplayControlRequest, restoring: Bool = false,
                         automaticRemoteSessionID: String? = nil) -> Bool {
        guard restoring || !isBusy else { return false }
        guard restoring || prepareVisibleOutputs() else {
            errorKey = "displayError_recoveryIncomplete"
            if let automaticRemoteSessionID { deferAutomaticRetry(for: automaticRemoteSessionID) }
            return false
        }
        isBusy = true
        if !restoring || releaseErrorKey == nil { errorKey = nil }
        operationEpoch = UUID()
        let token = operationEpoch
        if !restoring { controlStateChanged(true) }
        operationTask = Task { [weak self] in
            guard let self else { return }
            guard token == self.operationEpoch, !Task.isCancelled else { return }
            var response: DisplayControlResponse?
            do {
                let received = try await self.client.send(request)
                response = received
                guard token == self.operationEpoch, !Task.isCancelled else { return }
                if restoring { self.acknowledgeRelease(received, targetUUID: request.targetUUID) }
                self.apply(received)
            } catch {
                guard token == self.operationEpoch, !Task.isCancelled else { return }
                if restoring {
                    self.deferReleaseRetry(errorKey: "displayHelperUnavailable")
                    self.recordUnavailable()
                } else if (error as? DisplayRecoveryClientError) == .timeout {
                    // A timed-out caller does not own cancellation of a helper
                    // transaction. Preserve our obligation until status resolves it.
                    do {
                        let status = try await self.client.send(.init(command: .status))
                        guard token == self.operationEpoch, !Task.isCancelled else { return }
                        response = status
                        self.apply(status)
                    } catch {
                        guard token == self.operationEpoch, !Task.isCancelled else { return }
                        self.recordUnavailable()
                    }
                } else { self.recordUnavailable() }
            }
            // A newer operation may have superseded this request while the
            // timeout status check was in flight. The stale callback must not
            // release its busy flag or alter the new session's retry state.
            guard token == self.operationEpoch, !Task.isCancelled else { return }
            if let automaticRemoteSessionID {
                if let response, self.responseConfirmsAutomaticPolicy(response, sessionID: automaticRemoteSessionID) {
                    self.appliedSessionID = automaticRemoteSessionID
                    self.automaticApplyFailureCount = 0
                    self.automaticApplyRetryDate = nil
                    self.automaticApplyRetrySessionID = nil
                } else {
                    self.deferAutomaticRetry(for: automaticRemoteSessionID)
                }
            }
            self.isBusy = false
            // A command may acquire a lease while the idle loop is asleep.
            if self.isRunning { self.restartPolling() }
        }
        return true
    }

    private func responseConfirmsAutomaticPolicy(_ response: DisplayControlResponse, sessionID: String) -> Bool {
        guard self.sessionID == sessionID, response.remoteSessionID == sessionID else { return false }
        return [.active, .awaitingVirtualConfirmation, .awaitingKeepConfirmation].contains(response.state)
    }

    private func deferAutomaticRetry(for sessionID: String) {
        guard self.sessionID == sessionID else { return }
        if automaticApplyRetrySessionID != sessionID {
            automaticApplyRetrySessionID = sessionID
            automaticApplyFailureCount = 0
        }
        automaticApplyFailureCount = min(automaticApplyFailureCount + 1, 5)
        let delay = min(30, 1 << automaticApplyFailureCount)
        automaticApplyRetryDate = clockNow().addingTimeInterval(TimeInterval(delay))
    }

    private func apply(_ response: DisplayControlResponse) {
        consecutiveIdleFailures = 0
        if pendingRelease == nil, [.active, .awaitingVirtualConfirmation, .awaitingKeepConfirmation].contains(response.state) {
            recoveryReleaseRequested = false
        }
        let nextError = response.message.map { "displayError_" + $0 } ?? (pendingRelease == nil ? nil : releaseErrorKey)
        if errorKey != nextError { errorKey = nextError }
        // The helper is the only place the transaction state exists, so the
        // diagnostics file is the only way to explain a later "nothing happened"
        // report. Log transitions only, never every poll.
        if snapshot?.state != response.state || snapshot?.message != response.message {
            DiagnosticLog.write("DisplayControl",
                "state=\(response.state.rawValue) message=\(response.message ?? "none") uu=\(uuObservation.status.rawValue)"
                    + " session=\(sessionID.map { String($0.prefix(8)) } ?? "none")"
                    + " physical=\(response.displays.filter { !$0.isVirtual && $0.isUsable }.count)"
                    + " virtual=\(response.displays.filter { $0.isVirtual && $0.isUsable }.count)")
        }
        // Also clear an optimistic control mark when a rejected command returns
        // the same idle snapshot as before it was sent.
        controlStateChanged(![.idle, .unavailable].contains(response.state))
        guard snapshot != response else {
            updateTransientPanels()
            return
        }
        snapshot = response
        if response.confirmationDeadline != nil { now = Date() }
        updateTransientPanels()
    }

    private func updateTransientPanels() {
        guard showsConfirmation else { return }
        updateConfirmationPanel()
        updateGuidancePanel()
    }

    private func updateConfirmationPanel() {
        guard pendingRelease == nil, !hasRecoveryObligation, snapshot?.confirmationDeadline != nil else {
            confirmationPanel?.close(); confirmationPanel = nil
            return
        }
        let target = isConfirmingVirtual ? snapshot?.virtualDisplayUUID : displays.first(where: \.isMain)?.uuid
        guard let display = displays.first(where: { $0.uuid == target }),
              let screen = screen(for: display) else { return } // Never put remote confirmation on an arbitrary physical screen.
        if confirmationPanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 470, height: 220),
                                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = t("displayRestoreTitle")
            panel.isReleasedWhenClosed = false
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.contentView = NSHostingView(rootView: DisplayControlConfirmationView(control: self))
            confirmationPanel = panel
        }
        let frame = screen.visibleFrame
        confirmationPanel?.setFrameOrigin(NSPoint(x: frame.midX - 235, y: frame.midY - 110))
        confirmationPanel?.orderFrontRegardless()
    }

    /// The confirmation itself has to live on the virtual display, but until UU
    /// is switched to that display the user cannot see it — so the current
    /// physical screen gets a non-interactive note with the exact steps. This is
    /// guidance only: it can never confirm on the user's behalf.
    private func updateGuidancePanel() {
        guard pendingRelease == nil, !hasRecoveryObligation, snapshot?.state == .awaitingVirtualConfirmation else {
            guidancePanel?.close(); guidancePanel = nil
            return
        }
        if guidancePanel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 470, height: 168),
                                styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = t("displayGuidanceTitle")
            panel.isReleasedWhenClosed = false
            panel.level = .floating
            panel.hidesOnDeactivate = false
            panel.contentView = NSHostingView(rootView: DisplayControlGuidanceView(control: self))
            guidancePanel = panel
        }
        if let screen = currentPhysicalScreen {
            let frame = screen.visibleFrame
            guidancePanel?.setFrameOrigin(NSPoint(x: frame.midX - 235, y: frame.midY + 150))
        }
        guidancePanel?.orderFrontRegardless()
    }

    private func screen(for display: DisplayControlDisplay) -> NSScreen? {
        NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
        }
    }

    /// The screen the user is actually looking at: the virtual display only
    /// becomes main after the confirmation.
    private var currentPhysicalScreen: NSScreen? {
        let physical = displays.first(where: { $0.isMain && !$0.isVirtual })
            ?? displays.first(where: { !$0.isVirtual && $0.isUsable })
        return physical.flatMap(screen(for:)) ?? NSScreen.main
    }
}

@MainActor
enum DisplayControlTermination {
    static weak var owner: DisplayControlModel?
    static var isWaiting = false
    static var mayForceExit: Bool {
        !isWaiting && owner?.hasControl != true && owner?.isBusy != true
    }
}
