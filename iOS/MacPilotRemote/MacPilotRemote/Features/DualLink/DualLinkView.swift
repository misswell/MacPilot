import SwiftUI
import MacPilotDualLink

struct DualLinkView: View {
    @EnvironmentObject private var appModel: RemoteAppModel
    @ObservedObject var controller: DualLinkController

    var body: some View {
        if let tunnel = controller.tunnel as? PhoneTunnel {
            DualLinkSessionView(controller: controller, tunnel: tunnel)
        }
    }
}

private struct DualLinkSessionView: View {
    @EnvironmentObject private var appModel: RemoteAppModel
    @ObservedObject var controller: DualLinkController
    @ObservedObject var tunnel: PhoneTunnel

    private var statusText: String {
        switch tunnel.status {
        case .stopped: return appModel.text("dualLinkStopped")
        case .running:
            return tunnel.connections > 0
                ? appModel.text("dualLinkActiveConnections", tunnel.connections)
                : appModel.text("dualLinkRunning")
        case .failed: return appModel.text("dualLinkFailed")
        case .locked: return appModel.text("dualLinkLocked")
        @unknown default: return appModel.text("dualLinkFailed")
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent(appModel.text("dualLinkStatus"), value: statusText)
                if let code = tunnel.sessionCode {
                    LabeledContent(appModel.text("dualLinkCode"), value: code)
                        .monospacedDigit().textSelection(.enabled)
                }
                Button(appModel.text(tunnel.running ? "dualLinkStop" : "dualLinkStart")) {
                    if tunnel.running { controller.stop() } else { controller.start() }
                }
                .disabled(!controller.isActive)
            } footer: {
                Text(appModel.text("dualLinkForeground"))
            }
            if tunnel.running {
                Section(appModel.text("dualLinkStats")) {
                    LabeledContent(appModel.text("dualLinkUploadRate"), value: String(format: "%.2f MB/s", tunnel.uploadMBps))
                    LabeledContent(appModel.text("dualLinkDownloadRate"), value: String(format: "%.2f MB/s", tunnel.downloadMBps))
                    LabeledContent(appModel.text("dualLinkUpload"), value: ByteCountFormatter.string(fromByteCount: Int64(tunnel.uploadedBytes), countStyle: .file))
                    LabeledContent(appModel.text("dualLinkDownload"), value: ByteCountFormatter.string(fromByteCount: Int64(tunnel.downloadedBytes), countStyle: .file))
                }
            }
            Section(appModel.text("dualLinkGuide")) {
                Text(appModel.text("dualLinkGuideConnect"))
                Text(appModel.text("dualLinkGuideSharing"))
                Text(appModel.text("dualLinkGuideCheck"))
                Text(appModel.text("dualLinkGuideStart"))
            }
        }
        .navigationTitle(appModel.text("dualLinkTitle"))
    }
}
