import SwiftUI
import AppKit
import MacPilotDualLink

@MainActor
final class DualLinkSession {
    let download = DownloadControl()
    let bridge = BridgeControl()
    init() {}
    func shutdown() { download.shutdown(); bridge.shutdown() }
}

struct DualLinkSettingsView: View {
    @ObservedObject var model: MacPilotModel
    let session: DualLinkSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.t("dualLink")).font(.system(size: 30, weight: .bold))
                    Text(model.t("dualLinkSubtitle")).foregroundStyle(.secondary)
                }
                DualLinkDownloadCard(state: session.download, language: model.language)
                DualLinkBridgeCard(state: session.bridge, language: model.language)
                DualLinkConnectionGuide(language: model.language)
            }
            .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 30)
        }
    }
}

private struct DualLinkDownloadCard: View {
    @ObservedObject var state: DownloadControl
    let language: AppLanguage
    @State private var fileError: String?
    private func t(_ key: String) -> String { AppText.value(key, language: language) }
    private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    var body: some View {
        SettingsCard {
            Text(t("dlDownload")).font(.headline)
            TextField(t("dlURL"), text: $state.source).textFieldStyle(.roundedBorder).disabled(state.running)
            HStack {
                Button(t("dlNew")) { choose(resume: false) }
                Button(t("dlResumeFile")) { choose(resume: true) }
            }.disabled(state.running)
            Text(fileError.map(t) ?? state.destination?.path ?? t("dlNoFile"))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Picker(t("dlPath"), selection: $state.mode) {
                Text(t("dlMac")).tag(DownloadPath.mac)
                Text(t("dlBoth")).tag(DownloadPath.both)
            }.pickerStyle(.segmented).disabled(state.running)
            Stepper("\(t("dlConnections")): \(state.connections)", value: $state.connections, in: 2...16).disabled(state.running)
            if state.mode == .both {
                SecureField(t("dlCode"), text: $state.code).textFieldStyle(.roundedBorder).disabled(state.running)
            }
            Text(t("dlProgress")).font(.headline)
            if let p = state.progress {
                ProgressView(value: p.total > 0 ? min(max(Double(p.received) / Double(p.total), 0), 1) : 0)
                Text("\(bytes(p.received)) / \(bytes(p.total))").monospacedDigit()
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow { Text(""); Text(t("dlSpeed")); Text(t("dlLiveConnections")); Text(t("dlDownloaded")) }.foregroundStyle(.secondary)
                    GridRow { Text("Mac"); Text(String(format: "%.2f MB/s", p.macSpeed)); Text("\(p.macConnections)"); Text(bytes(p.macBytes)) }
                    GridRow { Text("iPhone"); Text(String(format: "%.2f MB/s", p.phoneSpeed)); Text("\(p.phoneConnections)"); Text(bytes(p.phoneBytes)) }
                }.monospacedDigit()
                Text("\(t("dlResumed")): \(bytes(p.resumed)) · \(t("dlRetries")): \(p.retries) · \(t("dlDuration")): \(String(format: "%.1f", p.seconds))")
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            } else { ProgressView(value: 0.0) }
            HStack {
                Text(t(stateKey)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if state.running {
                    Button(t(state.pausing ? "dlPausing" : "dlPause")) { state.pause() }.disabled(state.pausing)
                } else {
                    Button(t(state.progress?.complete == false ? "dlResume" : "dlStart")) { state.start() }.macPilotProminentButtonStyle()
                }
            }
            Text(t("dlResumeHint")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var stateKey: String {
        switch state.state {
        case .idle: "dlIdle"
        case .invalidURL: "dlInvalidURL"
        case .missingDestination: "dlMissingDestination"
        case .invalidConnections: "dlInvalidConnections"
        case .invalidCode: "dlInvalidCode"
        case .starting: "dlStarting"
        case .downloading: "dlDownloading"
        case .pausing: "dlPausing"
        case .paused: "dlPaused"
        case .completed: "dlCompleted"
        case .failed: "dlDownloadFailed"
        case .busy: "dlBusy"
        @unknown default: "dlFailed"
        }
    }

    private func choose(resume: Bool) {
        let panel: NSSavePanel = resume ? NSOpenPanel() : NSSavePanel()
        if let open = panel as? NSOpenPanel { open.canChooseDirectories = false; open.allowsMultipleSelection = false }
        if !resume {
            let name = URL(string: state.source)?.lastPathComponent ?? ""
            if !name.isEmpty && name != "." && name != ".." && name != "/" { panel.nameFieldStringValue = name }
        }
        guard panel.runModal() == .OK, let selected = panel.url else { return }
        let destination = resume ? selected.deletingPathExtension() : selected
        let fm = FileManager.default
        if resume {
            guard selected.lastPathComponent.hasSuffix(".part"), selected.lastPathComponent.count > 5,
                  !fm.fileExists(atPath: destination.path) else { fileError = "dlErrorPart"; return }
        } else {
            guard !fm.fileExists(atPath: destination.path), !fm.fileExists(atPath: destination.path + ".part"),
                  !fm.fileExists(atPath: destination.path + ".part.json") else { fileError = "dlErrorFile"; return }
        }
        state.destination = destination
        fileError = nil
    }
}

private struct DualLinkBridgeCard: View {
    @ObservedObject var state: BridgeControl
    let language: AppLanguage
    @State private var confirm = false
    private func t(_ key: String) -> String { AppText.value(key, language: language) }
    private func bytes(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

    var body: some View {
        SettingsCard {
            Text(t("dlBridge")).font(.headline)
            Text(t("dlBridgeHint")).font(.caption).foregroundStyle(.secondary)
            if !state.running {
                SecureField(t("dlCode"), text: $state.code).textFieldStyle(.roundedBorder).disabled(state.busy)
            }
            HStack {
                if state.running {
                    Button(t("dlBridgeStop")) { state.stop() }
                } else {
                    Button(t("dlBridgeStart")) { state.start() }.macPilotProminentButtonStyle().disabled(state.recovery)
                }
                if state.system || state.recovery {
                    Button(t("dlRestore")) { state.changeSystem(false) }
                } else {
                    Button(t("dlTakeover")) { confirm = true }.disabled(!state.running)
                }
            }.disabled(state.busy)
            if state.busy { ProgressView().controlSize(.small) }
            Text(t(statusKey)).font(.caption).foregroundStyle(.secondary)
            if state.system && state.ownership != .unknown {
                Text(t(state.ownership == .confirmed ? "dlProxyConfirmed" : "dlProxyUnknown"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if state.running {
                Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow { Text(""); Text(t("dlSpeed")); Text(t("dlActive")); Text(t("dlLiveConnections")); Text(t("dlDownloaded")); Text(t("dlUploaded")) }.foregroundStyle(.secondary)
                    row("Mac", state.stats.mac)
                    row("iPhone", state.stats.phone)
                }.monospacedDigit()
            }
            Text(t("dlBridgeFoot")).font(.caption).foregroundStyle(.secondary)
        }
        .alert(t("dlConfirm"), isPresented: $confirm) {
            Button(t("dlCancel"), role: .cancel) {}
            Button(t("dlConfirmAction")) { state.changeSystem(true) }
        } message: { Text(t("dlConfirmDetail")) }
    }

    private func row(_ title: String, _ stats: PathStats) -> some View {
        GridRow { Text(title); Text(String(format: "%.2f MB/s", stats.speed)); Text("\(stats.busy)"); Text("\(stats.active)"); Text(bytes(stats.down)); Text(bytes(stats.up)) }
    }

    private var statusKey: String {
        switch state.status {
        case .idle: "dlIdle"
        case .starting: "dlStarting"
        case .running: "dlRunning"
        case .changingProxy: "dlChanging"
        case .stopped: "dlStopped"
        case .failed: "dlBridgeFailed"
        case .recoveryRequired: "dlRecovery"
        case .busy: "dlBusy"
        @unknown default: "dlFailed"
        }
    }
}
