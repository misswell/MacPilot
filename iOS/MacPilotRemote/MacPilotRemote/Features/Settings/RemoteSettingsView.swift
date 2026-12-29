import SwiftUI

/// This iPhone's identity, permission status and pairing reset.
struct RemoteSettingsView: View {
    @EnvironmentObject private var appModel: RemoteAppModel
    @EnvironmentObject private var dualLink: DualLinkController
    @ObservedObject private var reversePresence = ReversePresenceCentral.shared
    @State private var showResetConfirmation = false
    @State private var showGroupOrder = false
    @State private var showReverseLog = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink {
                        controlSettings
                    } label: {
                        Label(appModel.text("controlsSettings"), systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("controlSettings")
                } footer: {
                    Text(appModel.text("controlsSettingsHint"))
                }
                Section {
                    Toggle(appModel.text("dualLinkTitle"), isOn: Binding(
                        get: { dualLink.enabled }, set: { dualLink.setEnabled($0) }
                    ))
                    if dualLink.enabled {
                        NavigationLink { DualLinkView(controller: dualLink) } label: {
                            Label(appModel.text("dualLinkOpen"), systemImage: "network")
                        }
                    }
                } footer: { Text(appModel.text("dualLinkHint")) }
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(appModel.text("requirementsIntro"))
                        // Numbered here rather than baked into the strings so the
                        // list cannot be reordered without the numbers following.
                        ForEach(Array(Self.setupStepKeys.enumerated()), id: \.offset) { index, key in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(index + 1).")
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(appModel.text(key))
                                    .font(.footnote)
                            }
                        }
                        Link(destination: Self.macPilotDownloadURL) {
                            Label(appModel.text("requirementsDownload"), systemImage: "arrow.down.circle")
                        }
                    }
                } header: {
                    Text(appModel.text("requirements"))
                } footer: {
                    Text(appModel.text("requirementsFooter"))
                }

                Section {
                    TextField(appModel.text("clientName"), text: Binding(
                        get: { appModel.store.clientName },
                        set: { appModel.store.clientName = $0 }
                    ))
                } header: {
                    Text(appModel.text("clientName"))
                } footer: {
                    Text(appModel.text("clientNameHint"))
                }

                Section {
                    ForEach(Array(appModel.connectionPriority.enumerated()), id: \.element) { index, method in
                        HStack {
                            Text("\(index + 1)").foregroundStyle(.secondary)
                            Text(appModel.text(method.textKey))
                                .accessibilityIdentifier("connectionPriority.\(method.rawValue)")
                        }
                    }
                    .onMove(perform: appModel.moveConnectionPriority)
                } header: {
                    Text(appModel.text("connectionPriority"))
                } footer: {
                    Text(appModel.text("connectionPriorityHint"))
                }
                .environment(\.editMode, .constant(.active))

                Section(appModel.text("permissions")) {
                    HStack {
                        Text(appModel.text("localNetwork"))
                        Spacer()
                        Text(appModel.discovery.isPermissionDenied
                             ? appModel.text("offline")
                             : appModel.text("granted"))
                            .foregroundStyle(appModel.discovery.isPermissionDenied ? .orange : .secondary)
                    }
                }

                Section(appModel.text("settingsTitle")) {
                    HStack {
                        Text(appModel.text("clientID"))
                        Spacer()
                        Text(shortClientID)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    Button(appModel.text("resetPairings"), role: .destructive) {
                        showResetConfirmation = true
                    }
                    .disabled(appModel.pairedMacs.isEmpty)
                }

                Section(appModel.text("transportSection")) {
                    HStack {
                        Text(appModel.text("transportCurrent"))
                        Spacer()
                        Text(appModel.transportDescription)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(appModel.text("transportRacing"))
                        Spacer()
                        Text(appModel.racingPaths.isEmpty
                             ? appModel.text("transportRacingIdle")
                             : appModel.racingPaths.map { appModel.text($0.textKey) }.joined(separator: " · "))
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(appModel.text("transportBLE"))
                        Spacer()
                        Text(bleStatus)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if !appModel.linkDiagnostics.isEmpty {
                        ShareLink(item: appModel.linkDiagnostics.joined(separator: "\n")) {
                            Label(appModel.text("linkShareDiagnostics"), systemImage: "square.and.arrow.up")
                        }
                        DisclosureGroup(appModel.text("linkDiagnostics")) {
                            Text(appModel.linkDiagnostics.joined(separator: "\n"))
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { reversePresence.isEnabled },
                        set: { reversePresence.setEnabled($0) }
                    )) {
                        Label(appModel.text("reversePresenceTitle"), systemImage: "dot.radiowaves.left.and.right")
                    }
                    .accessibilityIdentifier("reversePresenceToggle")
                    HStack {
                        Text(appModel.text("reversePresenceStatus"))
                        Spacer()
                        Text(reversePresenceStatusText)
                            .foregroundStyle(.secondary)
                    }
                    if reversePresence.acceptedSampleCount > 0 {
                        HStack {
                            Text(appModel.text("reversePresenceAcceptedSamples"))
                            Spacer()
                            Text("\(reversePresence.acceptedSampleCount)")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let lastSampleAt = reversePresence.lastSampleAt {
                        HStack {
                            Text(appModel.text("reversePresenceLastSample"))
                            Spacer()
                            Text(lastSampleAt.formatted(date: .omitted, time: .standard))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let lastRSSI = reversePresence.lastRSSI {
                        HStack {
                            Text(appModel.text("reversePresenceLastRSSI"))
                            Spacer()
                            Text("\(lastRSSI) dBm")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let lastError = reversePresence.lastError {
                        HStack(alignment: .firstTextBaseline) {
                            Text(appModel.text("reversePresenceLastError"))
                            Spacer()
                            Text(lastError)
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    if !reversePresence.logLines.isEmpty {
                        DisclosureGroup(isExpanded: $showReverseLog) {
                            Text(reversePresence.logLines.joined(separator: "\n"))
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Button(appModel.text("reversePresenceClearLog")) {
                                reversePresence.clearLog()
                            }
                        } label: {
                            Text(appModel.text("reversePresenceLog"))
                        }
                    }
                } footer: {
                    Text(appModel.text("reversePresenceFooter"))
                }

                Section {
                    NavigationLink {
                        ProximityGATTTestView()
                    } label: {
                        Label(appModel.text("proximityGATTTitle"), systemImage: "dot.radiowaves.left.and.right")
                    }
                    .accessibilityIdentifier("proximityGATT")
                } footer: {
                    Text(appModel.text("proximityGATTSettingsHint"))
                }

                if appModel.metrics != RemoteMetrics() {
                    Section(appModel.text("performance")) {
                        metricRow("metricDiscovery", appModel.metrics.discoveryLatencyMs)
                        metricRow("metricConnect", appModel.metrics.connectLatencyMs)
                        metricRow("metricHandshake", appModel.metrics.handshakeLatencyMs)
                        metricRow("metricRTT", appModel.metrics.commandRTTMs)
                        metricRow("metricExecution", appModel.metrics.executionLatencyMs)
                    }
                }

                Section(appModel.text("about")) {
                    Text(appModel.text("aboutBody"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(appModel.text("settingsTitle"))
            .navigationBarTitleDisplayMode(.large)
            .confirmationDialog(
                appModel.text("resetPairings"),
                isPresented: $showResetConfirmation,
                titleVisibility: .visible
            ) {
                Button(appModel.text("resetPairings"), role: .destructive) {
                    appModel.removeAllPairings()
                }
                Button(appModel.text("pairingCancel"), role: .cancel) {}
            } message: {
                Text(appModel.text("resetPairingsConfirm"))
            }
        }
    }

    private var controlSettings: some View {
        List {
            ForEach(appModel.controlPreferences.orderedGroups) { group in
                Section(appModel.text(group.titleKey)) {
                    ForEach(appModel.controlPreferences.features(in: group)) { feature in
                        Toggle(isOn: Binding(
                            get: { appModel.controlPreferences.isEnabled(feature) },
                            set: { appModel.controlPreferences.setEnabled($0, for: feature) }
                        )) {
                            Label(appModel.text(feature.titleKey), systemImage: feature.icon)
                        }
                        .toggleStyle(.switch)
                        .accessibilityIdentifier("controlToggle.\(feature.rawValue)")
                        .moveDisabled(feature == .mute)
                    }
                    .onMove { offsets, destination in
                        appModel.controlPreferences.moveFeatures(in: group, fromOffsets: offsets, toOffset: destination)
                    }
                }
            }
            Section {
                Text(appModel.text("controlsSortHint"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(appModel.text("controlsSettingsHint"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, .constant(.active))
        .navigationTitle(appModel.text("controlsSettings"))
        .navigationBarTitleDisplayMode(.inline)
        // Active List editing disables NavigationLink rows. Keep navigation
        // outside that interaction boundary while retaining reorder handles.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(appModel.text("controlsGroupOrder")) { showGroupOrder = true }
                    .accessibilityIdentifier("controlGroupOrder")
            }
        }
        .navigationDestination(isPresented: $showGroupOrder) {
            groupOrderSettings
        }
    }

    private var groupOrderSettings: some View {
        List {
            Section {
                ForEach(appModel.controlPreferences.orderedGroups) { group in
                    Text(appModel.text(group.titleKey))
                        .accessibilityIdentifier("controlGroup.\(group.rawValue)")
                }
                .onMove(perform: appModel.controlPreferences.moveGroups)
            } footer: {
                Text(appModel.text("controlsGroupOrderHint"))
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, .constant(.active))
        .navigationTitle(appModel.text("controlsGroupOrder"))
        .navigationBarTitleDisplayMode(.inline)
    }

    /// Setup steps, in the order the user has to do them.
    private static let setupStepKeys = [
        "requirementsStep1",
        "requirementsStep2",
        "requirementsStep3",
        "requirementsStep4",
    ]

    /// The Mac app is macOS only, so the phone cannot install it; this is the
    /// closest thing to a setup shortcut we can offer.
    private static let macPilotDownloadURL = URL(string: "https://github.com/misswell/MacPilot/releases/latest")!

    /// Bluetooth is only interesting when it is doing something; otherwise the
    /// row would read the same on every launch.
    ///
    /// The raw diagnostic deliberately wins over the generic label.
    /// Showing the label first hid the only evidence that explains a fallback
    /// which never connects: the instrument reported progress while the manager
    /// was still waiting for a usable Bluetooth state.
    private var bleStatus: String {
        if let message = appModel.lastBLEMessage { return message }
        if appModel.bleFallbackAdvertising { return appModel.text("transportBLEAdvertising") }
        return appModel.text("transportBLEOff")
    }

    @ViewBuilder
    private func metricRow(_ key: String, _ value: Int?) -> some View {
        if let value {
            HStack {
                Text(appModel.text(key))
                Spacer()
                Text("\(value) ms")
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var reversePresenceStatusText: String {
        switch reversePresence.status {
        case .off: return appModel.text("reversePresenceStatusOff")
        case .waitingForPairing: return appModel.text("reversePresenceStatusWaiting")
        case .starting: return appModel.text("reversePresenceStatusStarting")
        case .scanning: return appModel.text("reversePresenceStatusScanning")
        case .connected: return appModel.text("reversePresenceStatusConnected")
        case .bluetoothUnavailable: return appModel.text("reversePresenceStatusUnavailable")
        }
    }

    private var shortClientID: String {
        String(appModel.store.clientID.prefix(8))
    }
}
