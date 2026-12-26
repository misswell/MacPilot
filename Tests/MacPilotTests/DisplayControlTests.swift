import Combine
import Foundation
import ServiceManagement
import MacPilotDisplayControlCore
import Testing
@testable import MacPilot

struct DisplayControlSettingsTests {
    @Test func newInstallsAndUnknownPoliciesNeverOptIntoControl() throws {
        let empty = try JSONDecoder().decode(DisplayControlSettings.self, from: Data("{}".utf8))
        #expect(!empty.isEnabled)
        #expect(empty.uuPolicy == .none)
        let future = try JSONDecoder().decode(DisplayControlSettings.self,
            from: Data(#"{"uuPolicy":"futureMode","targetUUID":"keep-me","virtualWidth":2400}"#.utf8))
        #expect(future.uuPolicy == .none)
        #expect(future.targetUUID == "keep-me")
        #expect(future.virtualWidth == 2400)
    }

    @Test func invalidVirtualDimensionsCannotBeApplied() {
        var settings = DisplayControlSettings()
        #expect(settings.hasValidVirtualSize)
        settings.virtualWidth = 1921
        #expect(!settings.hasValidVirtualSize)
        settings.virtualWidth = 8194
        #expect(!settings.hasValidVirtualSize)
        settings.virtualWidth = 1920
        settings.virtualHeight = 0
        #expect(!settings.hasValidVirtualSize)
    }

    @Test func uncertainEvidenceDoesNotInventANewConnectionAndBypassOverride() {
        var gate = UUSessionGate()
        let now = Date(timeIntervalSince1970: 1_000)
        gate.update(.init(status: .connected, controllers: ["tablet"]), now: now)
        let first = gate.sessionID
        gate.update(.init(status: .unknown), now: now.addingTimeInterval(1))
        gate.update(.init(status: .connected, controllers: ["tablet"]), now: now.addingTimeInterval(2))
        #expect(gate.sessionID == first)
        gate.update(.init(status: .disconnected), now: now.addingTimeInterval(3))
        #expect(gate.sessionID == first)
        gate.update(.init(status: .disconnected), now: now.addingTimeInterval(5))
        #expect(gate.sessionID == nil)
        gate.update(.init(status: .connected, controllers: ["tablet"]), now: now.addingTimeInterval(6))
        #expect(gate.sessionID != first)
    }

    @Test func anotherControllerChangesSessionIdentity() {
        var gate = UUSessionGate()
        gate.update(.init(status: .connected, controllers: ["tablet"]), now: Date())
        let first = gate.sessionID
        gate.update(.init(status: .connected, controllers: ["phone"]), now: Date())
        #expect(gate.sessionID != first)
        gate.update(.init(status: .ambiguous, controllers: ["phone", "tablet"]), now: Date())
        #expect(gate.observation.status == .ambiguous)
    }
}

@MainActor
struct DisplayControlIntegrationTests {
    @Test func legacyConfigurationCannotEnableNewScreenControl() throws {
        let legacy = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: Data("{}".utf8))
        #expect(!legacy.enabledFeatures.contains(MainSection.displayControl.rawValue))
        #expect(!legacy.displayControl.isEnabled)
    }

    @Test func homeSwitchAlignsScreenControlWithoutStartingHardware() throws {
        let config = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self,
            from: Data(#"{"enabledFeatures":["displayControl"],"displayControl":{"isEnabled":false}}"#.utf8))
        #expect(config.aligningHomeControlledSwitches().displayControl.isEnabled)
        let disabled = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self,
            from: Data(#"{"enabledFeatures":[],"displayControl":{"isEnabled":true}}"#.utf8))
        #expect(!disabled.aligningHomeControlledSwitches().displayControl.isEnabled)
    }

    @Test func displayControlTranslationsHaveMatchingKeys() {
        #expect(Set(AppText.displayControlChinese.keys) == Set(AppText.displayControlEnglish.keys))
        for key in AppText.displayControlChinese.keys {
            #expect(AppText.value(key, language: .simplifiedChinese) != key)
            #expect(AppText.value(key, language: .english) != key)
        }
    }

    @Test func emergencyRecoveryCombinationCannotBeAssignedToAnotherFeature() {
        let reserved = SmartCaptureShortcutBinding(keyCode: 25, modifiers: [.control, .option, .command])
        #expect(reserved.validationError == .reservedKey)
    }

    @Test func missingRecoveryHelperPreventsCommands() async {
        let client = MockDisplayClient(ready: false)
        let model = makeModel(client)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        defer { model.stop() }
        await model.refresh()
        model.disable(client.display)
        model.keepOnly(client.display)
        #expect(client.requests.allSatisfy { $0.command == .status })
        #expect(!model.canChange)
    }

    @Test func restoreRemainsReachableWhenFeatureIsOff() async {
        let client = MockDisplayClient(ready: true)
        let model = makeModel(client)
        #expect(!model.isRunning)
        model.restore()
        for _ in 0..<30 where model.isBusy { await Task.yield() }
        #expect(client.requests.contains { $0.command == .restore })
    }

    @Test func pendingRecoveryRetriesRestoreWithoutRenewingControl() async {
        let client = MockDisplayClient(ready: true)
        client.state = .recoveryRequired
        let model = makeModel(client)
        await model.refresh()
        #expect(model.hasRecoveryObligation)
        #expect(!model.holdsControl)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        defer { model.stop() }
        for _ in 0..<100 where !client.requests.contains(where: { $0.command == .restore }) {
            await Task.yield()
        }
        #expect(client.requests.contains { $0.command == .restore })
        #expect(!client.requests.contains { $0.command == .heartbeat })
    }

    @Test func activeControlAndRecoveryHaveSeparateOwnershipStates() async {
        let client = MockDisplayClient(ready: true)
        let model = makeModel(client)
        for state in [DisplayControlState.active, .awaitingVirtualConfirmation, .awaitingKeepConfirmation] {
            client.state = state
            await model.refresh()
            #expect(model.holdsControl)
            #expect(!model.hasRecoveryObligation)
        }
        for state in [DisplayControlState.recovering, .recoveryRequired, .failed] {
            client.state = state
            await model.refresh()
            #expect(!model.holdsControl)
            #expect(model.hasRecoveryObligation)
        }
        client.state = .idle
        await model.refresh()
        #expect(!model.holdsControl)
        #expect(!model.hasRecoveryObligation)
    }

    @Test func idleStatusChecksBackOffButActiveAndRecoveryLeasesStayFast() async {
        let client = MockDisplayClient(ready: true)
        let model = makeModel(client)
        #expect(model.pollInterval == .seconds(1))
        await model.refresh()
        #expect(model.pollInterval == .seconds(15))
        for state in [DisplayControlState.active, .awaitingVirtualConfirmation,
                      .awaitingKeepConfirmation, .recovering, .recoveryRequired, .failed] {
            client.state = state
            await model.refresh()
            #expect(model.pollInterval == .seconds(1))
        }
        client.state = .idle
        await model.refresh()
        #expect(model.pollInterval == .seconds(15))
    }

    @Test func unavailableIdleServiceBacksOffAndDoesNotRepublishTheSameError() async {
        let client = MockDisplayClient(ready: true)
        client.fails = true
        let model = makeModel(client)
        await model.refresh()
        #expect(model.pollInterval == .seconds(2))
        var publications = 0
        let subscription = model.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<10 { await model.refresh() }
        #expect(publications == 0)
        #expect(model.pollInterval == .seconds(60))
        client.fails = false
        await model.refresh()
        #expect(model.pollInterval == .seconds(15))
    }

    @Test func unavailableActiveServiceKeepsLeasePollingFast() async {
        let client = MockDisplayClient(ready: true)
        client.state = .active
        let model = makeModel(client)
        await model.refresh()
        client.fails = true
        await model.refresh()
        #expect(model.pollInterval == .seconds(1))
    }

    @Test func manualFailedRefreshDoesNotImmediatelyPollAgain() async throws {
        let client = MockDisplayClient(ready: true)
        let model = makeModel(client)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        defer { model.stop() }
        for _ in 0..<200 where client.requests.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.requests.count == 1)
        client.fails = true
        await model.refresh()
        #expect(client.requests.count == 2)
        #expect(model.pollInterval == .seconds(2))
        try await Task.sleep(for: .milliseconds(150))
        #expect(client.requests.count == 2)
        #expect(model.pollInterval == .seconds(2))
    }

    @Test func idleLoopSleepsThroughTheOldOneSecondPollingInterval() async throws {
        let client = MockDisplayClient(ready: true)
        let model = makeModel(client)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        defer { model.stop() }
        for _ in 0..<200 where client.requests.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.requests.count == 1)
        try await Task.sleep(for: .milliseconds(1_100))
        #expect(client.requests.count == 1)
    }

    @Test func acquiringControlWakesTheIdleLoopToRenewItsLease() async throws {
        let client = MockDisplayClient(ready: true)
        let model = makeModel(client)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        defer { model.stop() }
        for _ in 0..<200 where !model.canChange {
            try await Task.sleep(for: .milliseconds(5))
        }
        client.state = .active
        model.keepOnly(client.display)
        for _ in 0..<200 where !client.requests.contains(where: { $0.command == .heartbeat }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.requests.contains { $0.command == .keepOnly })
        #expect(client.requests.contains { $0.command == .heartbeat })
    }

    @Test func rejectedCommandClearsOptimisticControlEvenWhenTheReplyIsUnchanged() async throws {
        let client = MockDisplayClient(ready: true)
        var controlMarks: [Bool] = []
        let model = DisplayControlModel(client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false, prepareVisibleOutputs: { true },
            controlStateChanged: { controlMarks.append($0) })
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        defer { model.stop() }
        for _ in 0..<200 where !model.canChange {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.keepOnly(client.display)
        for _ in 0..<200 where model.isBusy {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controlMarks.contains(true))
        #expect(controlMarks.last == false)
    }

    @Test func unchangedStatusDoesNotInvalidateMenusAndSettings() async {
        let client = MockDisplayClient(ready: true)
        let model = makeModel(client)
        await model.refresh()
        var publications = 0
        let subscription = model.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<100 { await model.refresh() }
        #expect(publications == 0)
        client.state = .active
        await model.refresh()
        #expect(publications > 0)
    }

    @Test func disablingFeatureRestoresBeforeUnregisteringItsHelper() async throws {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        let model = DisplayControlModel(client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service)
        service.onUnregister = { #expect(client.requests.contains { $0.command == .restore }) }
        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
        #expect(service.unregisterCount == 1)
        #expect(service.status == .notRegistered)
        #expect(model.snapshot == nil)
    }

    @Test func disabledUnregisteredServiceDoesNotStartAHelperDuringCleanupOrTermination() async {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        service.status = .notRegistered
        let model = DisplayControlModel(client: client, showsConfirmation: false,
            prepareVisibleOutputs: { true }, controlStateChanged: { _ in }, recoveryService: service)
        model.removeUnusedServiceRegistration()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
        #expect(client.requests.isEmpty)
        #expect(service.unregisterCount == 0)
        #expect(await model.restoreBeforeTermination())
        #expect(client.requests.isEmpty)
    }

    @Test func applicationTerminationWaitsForFeatureCleanupWithoutRestartingTheHelper() async {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        service.holdUnregister = true
        let model = DisplayControlModel(client: client, showsConfirmation: false,
            prepareVisibleOutputs: { true }, controlStateChanged: { _ in }, recoveryService: service)
        model.stop()
        for _ in 0..<200 where service.pendingUnregister == nil { await Task.yield() }
        let termination = Task { await model.restoreBeforeTermination() }
        for _ in 0..<20 { await Task.yield() }
        #expect(service.unregisterCount == 1)
        #expect(service.registerCount == 0)
        service.finishUnregister()
        #expect(await termination.value)
        #expect(client.requests.count == 1)
        #expect(service.status == .notRegistered)
    }

    @Test func rapidReenableWaitsUntilOldRegistrationIsRemoved() async throws {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        service.holdUnregister = true
        let model = DisplayControlModel(client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.stop()
        for _ in 0..<200 where service.pendingUnregister == nil { await Task.yield() }
        model.start()
        #expect(service.registerCount == 0)
        service.finishUnregister()
        for _ in 0..<200 where service.registerCount == 0 { await Task.yield() }
        #expect(service.unregisterCount == 1)
        #expect(service.registerCount == 1)
        #expect(service.status == .enabled)
        service.holdUnregister = false
        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
    }

    @Test func enablingInANewModelRestoresTheRegistrationRemovedByThePreviousModel() async {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        let previous = DisplayControlModel(client: client, showsConfirmation: false,
            prepareVisibleOutputs: { true }, controlStateChanged: { _ in }, recoveryService: service)
        previous.stop()
        for _ in 0..<200 where previous.isServiceCleanupPending { await Task.yield() }
        #expect(service.status == .notRegistered)
        let restarted = DisplayControlModel(client: client, showsConfirmation: false,
            prepareVisibleOutputs: { true }, controlStateChanged: { _ in }, recoveryService: service)
        restarted.removeUnusedServiceRegistration()
        for _ in 0..<200 where restarted.isServiceCleanupPending { await Task.yield() }
        #expect(service.registerCount == 0)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        restarted.applyLoadedSettings(settings)
        restarted.start()
        #expect(service.registerCount == 1)
        #expect(service.status == .enabled)
        restarted.stop()
        for _ in 0..<200 where restarted.isServiceCleanupPending { await Task.yield() }
    }

    @Test func enablingAServiceAwaitingApprovalDoesNotPollOrReregisterIt() async {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        service.status = .requiresApproval
        let model = DisplayControlModel(client: client, showsConfirmation: false,
            prepareVisibleOutputs: { true }, controlStateChanged: { _ in }, recoveryService: service)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        for _ in 0..<20 { await Task.yield() }
        #expect(service.registerCount == 0)
        #expect(client.requests.isEmpty)
        #expect(model.errorKey == "displayHelperApproval")
        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
    }

    @Test func approvedHelperResumesMonitorAndTerminationOwnerRegistrationWithoutRestartingFeature() async {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        service.status = .requiresApproval
        let monitor = UUSessionMonitor(read: { .init(status: .connected, controllers: ["UU tablet"]) })
        var registeredOwner: ObjectIdentifier?
        let model = DisplayControlModel(client: client, monitor: monitor,
            prepareVisibleOutputs: { true }, controlStateChanged: { _ in }, recoveryService: service,
            terminationOwnerRegistration: { registeredOwner = ObjectIdentifier($0) })
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        settings.uuPolicy = .virtualOnly
        model.applyLoadedSettings(settings)
        model.start()
        #expect(model.isRunning)
        #expect(client.requests.isEmpty)

        // Simulate the user approving the already-registered helper in System Settings.
        service.status = .enabled
        await model.prepareHelperAndRefresh()
        await waitForInitialUUObservation(model)

        #expect(model.uuObservation.status == .connected)
        #expect(client.requests.contains { $0.command == .status })
        #expect(registeredOwner == ObjectIdentifier(model))
        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
    }

    @Test func failedAutomaticUUApplyIsRetriedAfterBackoffAndOnlyThenMarkedApplied() async {
        let client = MockDisplayClient(ready: true)
        client.rejectRemotePolicy = true
        let service = MockRecoveryService()
        var now = Date(timeIntervalSince1970: 10_000)
        let monitor = UUSessionMonitor(read: { .init(status: .connected, controllers: ["UU tablet"]) })
        let model = DisplayControlModel(client: client, monitor: monitor,
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service, clockNow: { now })
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        settings.uuPolicy = .virtualOnly
        model.applyLoadedSettings(settings)
        model.start()
        await waitForInitialUUObservation(model)
        #expect(model.uuObservation.status == .connected)

        await model.poll()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 1)

        // Status polls may continue during the backoff, but must not reissue the failed mutation.
        await model.poll()
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 1)

        client.rejectRemotePolicy = false
        now = now.addingTimeInterval(3)
        await model.poll()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 2)
        #expect(model.holdsControl)
        await model.poll()
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 2)
        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
        #expect(client.state == .idle)
    }

    @Test func closingDuringHelperPreparationNeverReRegistersTheService() async throws {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        let model = DisplayControlModel(client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        for _ in 0..<200 where !model.helperReady {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.helperReady)

        client.holdStatus = true
        let preparation = Task { await model.prepareHelperAndRefresh() }
        for _ in 0..<200 where client.pendingStatus == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.isPreparingHelper)

        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
        #expect(service.status == .notRegistered)
        #expect(model.snapshot == nil)
        let registrationsAfterClose = service.registerCount

        client.fails = true
        client.holdStatus = false
        client.releaseStatus()
        await preparation.value

        #expect(service.registerCount == registrationsAfterClose)
        #expect(service.status == .notRegistered)
        #expect(model.snapshot == nil)
        #expect(!model.isPreparingHelper)
        #expect(model.errorKey == nil)
    }

    @Test func lateHelperPreparationReplyAfterCloseLeavesTheClosedModelEmpty() async throws {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        let model = DisplayControlModel(client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        for _ in 0..<200 where !model.helperReady {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.helperReady)

        client.holdStatus = true
        let preparation = Task { await model.prepareHelperAndRefresh() }
        for _ in 0..<200 where client.pendingStatus == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
        #expect(model.snapshot == nil)
        #expect(service.status == .notRegistered)

        client.holdStatus = false
        client.releaseStatus()
        await preparation.value
        #expect(model.snapshot == nil)
        #expect(service.status == .notRegistered)
        #expect(service.registerCount == 0)

        // A new session still prepares normally after the stale one is ignored.
        model.start()
        for _ in 0..<200 where service.registerCount == 0 || !model.helperReady {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(service.registerCount == 1)
        #expect(service.status == .enabled)
        #expect(model.helperReady)
        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
    }

    @Test func closingAndReenablingWaitForAnInFlightUnregisterWithoutWaitingForItsStatusProbe() async throws {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        let model = DisplayControlModel(client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service)
        defer { service.holdUnregister = false; service.finishUnregister() }
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        model.applyLoadedSettings(settings)
        model.start()
        for _ in 0..<200 where !model.helperReady {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.helperReady)

        client.fails = true
        service.holdUnregister = true
        let preparation = Task { await model.prepareHelperAndRefresh() }
        for _ in 0..<200 where service.pendingUnregister == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(service.unregisterCount == 1)
        #expect(model.isPreparingHelper)

        model.stop()
        for _ in 0..<50 { await Task.yield() }
        #expect(model.isServiceCleanupPending)
        #expect(service.unregisterCount == 1)
        #expect(service.registerCount == 0)
        #expect(service.status == .enabled)

        // Re-enabling immediately waits for the same removal, then registers once.
        client.fails = false
        model.start()
        for _ in 0..<50 { await Task.yield() }
        #expect(service.unregisterCount == 1)
        #expect(service.registerCount == 0)
        #expect(model.isBusy)

        service.holdUnregister = false
        service.finishUnregister()
        await preparation.value
        for _ in 0..<200 where service.registerCount == 0 || model.isBusy || !model.helperReady {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(service.unregisterCount == 1)
        #expect(service.registerCount == 1)
        #expect(service.status == .enabled)
        #expect(!model.isPreparingHelper)
        #expect(model.helperReady)
        #expect(model.snapshot != nil)

        model.stop()
        for _ in 0..<200 where model.isServiceCleanupPending { await Task.yield() }
        #expect(service.status == .notRegistered)
        #expect(service.unregisterCount == 2)
    }

    @Test func unreadyVisibleOutputsRetryInsteadOfMarkingTheSessionApplied() async {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        var now = Date(timeIntervalSince1970: 20_000)
        var outputsReady = false
        let monitor = UUSessionMonitor(read: { .init(status: .connected, controllers: ["UU tablet"]) })
        let model = DisplayControlModel(client: client, monitor: monitor,
            showsConfirmation: false, prepareVisibleOutputs: { outputsReady }, controlStateChanged: { _ in },
            recoveryService: service, clockNow: { now })
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        settings.uuPolicy = .virtualOnly
        model.applyLoadedSettings(settings)
        model.start()
        await waitForInitialUUObservation(model)
        #expect(model.uuObservation.status == .connected)

        await model.poll()
        #expect(client.requests.filter { $0.command == .prepareVirtual }.isEmpty)
        outputsReady = true
        now = now.addingTimeInterval(3)
        await model.poll()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 1)
        #expect(model.holdsControl)
        model.stop()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
    }

    @Test func idleHelperRejectionRetriesAfterBackoff() async {
        let client = MockDisplayClient(ready: true)
        client.rejectRemotePolicyWithIdle = true
        let service = MockRecoveryService()
        var now = Date(timeIntervalSince1970: 30_000)
        let monitor = UUSessionMonitor(read: { .init(status: .connected, controllers: ["UU tablet"]) })
        let model = DisplayControlModel(client: client, monitor: monitor,
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service, clockNow: { now })
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        settings.uuPolicy = .virtualOnly
        model.applyLoadedSettings(settings)
        model.start()
        await waitForInitialUUObservation(model)

        await model.poll()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 1)
        #expect(!model.holdsControl)
        await model.poll()
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 1)

        client.rejectRemotePolicyWithIdle = false
        now = now.addingTimeInterval(3)
        await model.poll()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 2)
        #expect(model.holdsControl)
        model.stop()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
    }

    @Test func automaticPollingDoesNotReapplyAfterManualRestore() async {
        let client = MockDisplayClient(ready: true)
        let service = MockRecoveryService()
        let monitor = UUSessionMonitor(read: { .init(status: .connected, controllers: ["UU tablet"]) })
        let model = DisplayControlModel(client: client, monitor: monitor,
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in },
            recoveryService: service)
        var settings = DisplayControlSettings()
        settings.isEnabled = true
        settings.uuPolicy = .virtualOnly
        model.applyLoadedSettings(settings)
        model.start()
        await waitForInitialUUObservation(model)
        await model.poll()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
        #expect(model.holdsControl)
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 1)

        model.restore()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
        #expect(client.state == .idle)
        await model.poll()
        #expect(client.requests.filter { $0.command == .prepareVirtual }.count == 1)
        #expect(!model.holdsControl)
        model.stop()
        for _ in 0..<200 where model.isBusy { await Task.yield() }
    }

    /// Only the settings-page button may ask the helper to clear the override
    /// a confirmation timeout left for this UU session; the automatic rule is
    /// indistinguishable from it except for this one field.
    @Test func onlyTheUserInitiatedUUApplyAsksTheHelperToClearTheSessionOverride() {
        var settings = DisplayControlSettings()
        settings.uuPolicy = .virtualOnly
        let automatic = DisplayControlModel.remotePolicyRequest(
            settings: settings, sessionID: "uu-session", generation: nil, userInitiated: false)
        let manual = DisplayControlModel.remotePolicyRequest(
            settings: settings, sessionID: "uu-session", generation: nil, userInitiated: true)
        #expect(automatic?.command == .prepareVirtual)
        #expect(automatic?.confirmed == false)
        #expect(manual?.command == .prepareVirtual)
        #expect(manual?.confirmed == true)
        #expect(automatic?.remoteSessionID == manual?.remoteSessionID)

        settings.uuPolicy = .keepPhysical
        settings.targetUUID = "display"
        #expect(DisplayControlModel.remotePolicyRequest(
            settings: settings, sessionID: "uu-session", generation: nil, userInitiated: false)?.confirmed == false)
        #expect(DisplayControlModel.remotePolicyRequest(
            settings: settings, sessionID: "uu-session", generation: nil, userInitiated: true)?.confirmed == true)

        settings.uuPolicy = .none
        #expect(DisplayControlModel.remotePolicyRequest(
            settings: settings, sessionID: "uu-session", generation: nil, userInitiated: true) == nil)
    }

    private final class MockRecoveryService: DisplayRecoveryRegistering {
        var status: SMAppService.Status = .enabled
        var registerCount = 0
        var unregisterCount = 0
        var holdUnregister = false
        var pendingUnregister: CheckedContinuation<Void, Never>?
        var onUnregister: (() -> Void)?
        func register() throws { registerCount += 1; status = .enabled }
        func unregister() async throws {
            unregisterCount += 1
            onUnregister?()
            if holdUnregister {
                await withCheckedContinuation { pendingUnregister = $0 }
            }
            status = .notRegistered
        }
        func finishUnregister() {
            let pending = pendingUnregister
            pendingUnregister = nil
            pending?.resume()
        }
    }

    // The initial read runs on a utility queue. Yielding the main actor a
    // fixed number of times does not guarantee that queue has been scheduled.
    private func waitForInitialUUObservation(_ model: DisplayControlModel) async {
        let deadline = ContinuousClock.now + .milliseconds(900)
        while model.uuObservation.status != .connected && ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { return }
        }
    }

    private func makeModel(_ client: MockDisplayClient) -> DisplayControlModel {
        DisplayControlModel(client: client,
            monitor: UUSessionMonitor(read: { .init(status: .disconnected) }),
            showsConfirmation: false, prepareVisibleOutputs: { true }, controlStateChanged: { _ in })
    }

    private final class MockDisplayClient: DisplayRecoverySending {
        var requests: [DisplayControlRequest] = []
        var state: DisplayControlState = .idle
        let ready: Bool
        var fails = false
        var holdStatus = false
        var pendingStatus: CheckedContinuation<Void, Never>?
        var rejectRemotePolicy = false
        var rejectRemotePolicyWithIdle = false
        var activeRemoteSessionID: String?
        let display = DisplayControlDisplay(uuid: "test-physical", displayID: 1, name: "Test display",
            isBuiltIn: true, isVirtual: false, isOnline: true, isActive: true,
            isMain: true, width: 1920, height: 1080)

        init(ready: Bool) { self.ready = ready }

        func releaseStatus() {
            let pending = pendingStatus
            pendingStatus = nil
            pending?.resume()
        }

        func send(_ request: DisplayControlRequest) async throws -> DisplayControlResponse {
            requests.append(request)
            if holdStatus, request.command == .status {
                await withCheckedContinuation { pendingStatus = $0 }
            }
            if fails { throw NSError(domain: "test", code: 1) }
            if rejectRemotePolicy, request.remoteSessionID != nil,
               (request.command == .prepareVirtual || request.command == .keepOnly) {
                throw NSError(domain: "test.remote-policy", code: 1)
            }
            if request.remoteSessionID != nil
                && (request.command == .prepareVirtual || request.command == .keepOnly) {
                if rejectRemotePolicyWithIdle {
                    return .init(displays: [display], state: .idle, message: "transactionFailed", helperReady: ready)
                }
                state = .active
                activeRemoteSessionID = request.remoteSessionID
            } else if request.command == .restore {
                state = .idle
                activeRemoteSessionID = nil
            }
            let responseState = state
            return .init(displays: [display], state: responseState, helperReady: ready,
                         policy: request.policy, remoteSessionID: responseState == .active ? activeRemoteSessionID : nil)
        }
    }
}
