import MacPilotDisplayControlCore
import SwiftUI

enum DisplayControlMenuPolicy {
    static func target(uuid: String?, displays: [DisplayControlDisplay]) -> DisplayControlDisplay? {
        guard let uuid else { return nil }
        return DisplayControlSafety.usableTarget(uuid, in: displays)
    }

    static func canDisable(_ target: DisplayControlDisplay?, displays: [DisplayControlDisplay]) -> Bool {
        guard let target else { return false }
        return DisplayControlSafety.canDisable(
            targetUUID: target.uuid, displays: displays, policy: .localPhysical,
            remoteSessionIsFresh: false, virtualSelectionConfirmed: false,
            confirmedVirtualUUID: nil
        )
    }

    static func canKeepOnly(_ target: DisplayControlDisplay?, displays: [DisplayControlDisplay]) -> Bool {
        guard let target else { return false }
        return DisplayControlSafety.canKeepOnly(
            targetUUID: target.uuid, displays: displays, policy: .localPhysical,
            remoteSessionIsFresh: false, virtualSelectionConfirmed: false
        )
    }
}

struct DisplayControlMenuSection: View {
    @ObservedObject var control: DisplayControlModel
    @ObservedObject var context: MenuBarDisplayController
    /// The section owns the divider as well as the rows: when the Home switch
    /// is off, no empty separator or top-level release row may remain.
    let isFeatureEnabled: Bool

    var body: some View {
        if isFeatureEnabled {
            let uuid = context.targetUUID
            let generation = control.snapshot?.generation
            let target = DisplayControlMenuPolicy.target(uuid: uuid, displays: control.displays)
            Divider()
            Menu(control.t("displayMenuCurrentScreen")) {
                if let target {
                    Text(target.isBuiltIn ? control.t("displayKindBuiltIn") : target.name)
                } else {
                    Text(control.t("displayMenuUnknownScreen"))
                }
                Button(control.t("displayMenuDisableCurrent")) {
                    // Defer until NSMenu has finished tracking. Revalidate the
                    // frozen UUID against fresh model state, never the cursor.
                    DispatchQueue.main.async {
                        guard context.targetUUID == uuid, control.snapshot?.generation == generation,
                              let target = DisplayControlMenuPolicy.target(uuid: uuid, displays: control.displays),
                              DisplayControlMenuPolicy.canDisable(target, displays: control.displays) else { return }
                        control.disable(target)
                    }
                }
                .disabled(!control.canChange || !DisplayControlMenuPolicy.canDisable(target, displays: control.displays))
                Button(control.t("displayMenuKeepCurrent")) {
                    DispatchQueue.main.async {
                        guard context.targetUUID == uuid, control.snapshot?.generation == generation,
                              let target = DisplayControlMenuPolicy.target(uuid: uuid, displays: control.displays),
                              DisplayControlMenuPolicy.canKeepOnly(target, displays: control.displays) else { return }
                        control.keepOnly(target)
                    }
                }
                .disabled(!control.canChange || !DisplayControlMenuPolicy.canKeepOnly(target, displays: control.displays))
                Divider()
                Button(control.t("displayRestoreAll")) { control.restore() }
            }
        }
    }
}
