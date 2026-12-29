import SwiftUI

@main
struct MacPilotRemoteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var appModel = RemoteAppModel()
    @StateObject private var dualLink = DualLinkController()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(appModel)
                .environmentObject(dualLink)
                .onAppear { dualLink.applicationStateChanged(isActive: scenePhase == .active) }
                .task { await appModel.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active || phase == .background {
                        dualLink.applicationStateChanged(isActive: phase == .active)
                        ProximityBLECentral.shared.applicationStateChanged(isActive: phase == .active)
                        ReversePresenceCentral.shared.applicationStateChanged(isActive: phase == .active)
                    }
                }
        }
    }
}
