import Foundation
import Testing
import Network
import MacPilotRemoteProtocol
@testable import PilotNest

@MainActor
@Suite("Remote connection retry")
struct RemoteConnectionRetryTests {
    @Test func interleavedSliderChangesKeepBothFinalValuesAndMuteIntent() {
        var levels = RemoteAppModel.PendingLevels()
        levels.set(.brightness, value: 0.2)
        let inFlight = levels.next()
        #expect(inFlight?.value == 0.2)
        levels.set(.brightness, value: 0.5)
        levels.set(.volume, value: 0.4, muted: false)
        levels.set(.brightness, value: 0.9)
        levels.set(.volume, value: 0.4, muted: true)
        levels.set(.volume, value: 0)
        let brightness = levels.next()
        let volume = levels.next()
        #expect(brightness?.kind == .brightness && brightness?.value == 0.9)
        #expect(volume?.kind == .volume && volume?.value == 0 && volume?.muted == true)
        let last = levels.next()
        #expect(last == nil)
        levels.set(.volume, value: 1)
        levels = RemoteAppModel.PendingLevels()
        let afterDisconnect = levels.next()
        #expect(afterDisconnect == nil)
    }

    @Test func rememberedBonjourNameCanResolveAfterAWDLAddressChanges() {
        let mac = PairedMac(id: UUID().uuidString, name: "Mac", lastServiceName: "MacPilot-Mac",
                            lastHost: "fe80::dead%awdl0", lastPort: 43847)
        #expect(mac.rememberedServiceEndpoint == .service(
            name: "MacPilot-Mac", type: RemoteProtocolVersion.bonjourServiceType,
            domain: "local.", interface: nil
        ))
        #expect(PairedMac(id: UUID().uuidString, name: "Mac").rememberedServiceEndpoint == nil)
    }
    @Test func readyButUnfinishedHandshakeIsRetriedAfterItsBoundedLifetime() {
        let started = Date(timeIntervalSinceReferenceDate: 100)
        let now = Date(timeIntervalSinceReferenceDate: 116)

        #expect(RemoteAppModel.shouldRetryHandshake(isTransportReady: true, startedAt: started, now: now))
        #expect(!RemoteAppModel.shouldRetryHandshake(isTransportReady: true, startedAt: started, now: Date(timeIntervalSinceReferenceDate: 114.9)))
    }

    @Test func transportThatNeverBecameReadyStillUsesTheShortDialTimeout() {
        let started = Date(timeIntervalSinceReferenceDate: 100)
        let now = Date(timeIntervalSinceReferenceDate: 104.1)

        #expect(RemoteAppModel.shouldRetryDial(isTransportReady: false, startedAt: started, now: now))
        #expect(!RemoteAppModel.shouldRetryDial(isTransportReady: false, startedAt: started, now: Date(timeIntervalSinceReferenceDate: 103.9)))
    }

    @Test func foregroundDisconnectRestartsEvenWhenAnOldSupervisorIsStillFinishing() {
        #expect(RemoteAppModel.shouldRestartSupervisorAfterDisconnect(
            isForeground: true,
            hasPairingTarget: false
        ))
        #expect(!RemoteAppModel.shouldRestartSupervisorAfterDisconnect(
            isForeground: false,
            hasPairingTarget: false
        ))
        #expect(!RemoteAppModel.shouldRestartSupervisorAfterDisconnect(
            isForeground: true,
            hasPairingTarget: true
        ))
    }
}
