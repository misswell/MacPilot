import SwiftUI

/// Presets use the existing per-mode flags. They do not introduce another
/// persisted source of truth for the action that will actually run.
enum ScreenCaptureActionPreset: CaseIterable {
    case copy, saveAndCopy, review, annotate

    var titleKey: String {
        switch self {
        case .copy: "scPresetCopy"
        case .saveAndCopy: "scPresetSaveCopy"
        case .review: "scPresetReview"
        case .annotate: "scPresetAnnotate"
        }
    }

    func actions(for mode: CaptureMode) -> PostCaptureActionSet? {
        guard mode != .pin, mode != .other, !(self == .annotate && mode == .scrolling) else { return nil }
        return PostCaptureActionSet(
            saveToDisk: self == .saveAndCopy,
            copyToClipboard: self == .copy || self == .saveAndCopy,
            showQuickAccess: self == .review,
            pinToScreen: false,
            openAnnotation: self == .annotate
        )
    }
}

extension PostCaptureActionSet {
    func summaryKeys(for mode: CaptureMode) -> [String] {
        var keys: [String] = []
        if saveToDisk { keys.append("scResultSave") }
        if copyToClipboard { keys.append("scResultCopy") }
        if showQuickAccess { keys.append("scResultCard") }
        if pinToScreen { keys.append("scResultPin") }
        if openAnnotation && mode != .scrolling { keys.append("scResultAnnotate") }
        return keys
    }
}

extension QuickAccessActionConfigurationStore {
    /// Moving a button onto an occupied position swaps the two buttons.
    func moveButton(_ action: QuickAccessActionKind, to destination: QuickAccessActionSlot?) {
        let oldSlot = assignedSlot(for: action)
        guard oldSlot != destination else { return }
        var slots = slotAssignments
        if let oldSlot { slots[oldSlot] = destination.flatMap { slots[$0] } }
        if let destination { slots[destination] = action }
        applyConfiguration(order: nil, enabledActions: nil, slotAssignments: slots)
    }
}

struct QuickAccessSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var capture: ScreenCaptureModel
    let language: AppLanguage
    @ObservedObject private var actions = QuickAccessActionConfigurationStore.shared
    @ObservedObject private var shortcuts = QuickAccessActionShortcutStore.shared
    @ObservedObject private var swipes = QuickAccessSwipeActionStore.shared
    @ObservedObject private var swipeMode = QuickAccessTrackpadSwipeModeStore.shared
    @ObservedObject private var manager = QuickAccessManager.shared
    @State private var recording: QuickAccessActionKind?
    @State private var confirmReset = false
    @State private var keyConflict = false

    private func t(_ key: String) -> String { AppText.value(key, language: language) }
    private func title(_ action: QuickAccessActionKind) -> String { t("scQAAction_" + action.rawValue) }

    private func conflictsWithCapture(_ key: ShortcutConfig) -> Bool {
        ScreenCaptureShortcutKind.allCases.contains {
            $0 != .postSelectionPin && capture.shortcutBinding(for: $0).cardShortcut == key
        } || (manager.openEditorShortcutEnabled && manager.openEditorShortcut == key)
    }

    private func disableConflictingKeys() {
        for binding in shortcuts.activeBindings where conflictsWithCapture(binding.shortcut) {
            shortcuts.setEnabled(false, for: binding.action)
            keyConflict = true
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(t("scConfigureQuickAccess")).font(.title2.bold())
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(spacing: 20) {
                        preview
                        VStack(alignment: .leading, spacing: 8) {
                            Text(t("scQAPreview")).font(.headline)
                            Text(t("scQASwapHint")).font(.caption).foregroundStyle(.secondary)
                            Toggle(t("scQAHoverKeys"), isOn: Binding(
                                get: { shortcuts.isEnabled },
                                set: { enabled in
                                    shortcuts.isEnabled = enabled
                                    if enabled { disableConflictingKeys() }
                                }
                            ))
                            Toggle(t("scQAPauseHover"), isOn: $manager.pauseCountdownOnHover)
                            Toggle(t("scQALossless"), isOn: $manager.keepsLosslessCopy)
                                .help(t("scQALosslessHint"))
                        }
                    }
                    Divider()
                    ForEach(actions.actionOrder) { action in buttonRow(action) }
                    Divider()
                    swipeControls
                }
                .padding(.trailing, 6)
            }
            HStack {
                Button(t("scQAReset")) { confirmReset = true }
                    .confirmationDialog(t("scQAResetQuestion"), isPresented: $confirmReset, titleVisibility: .visible) {
                        Button(t("scQAReset"), role: .destructive) {
                            actions.resetToDefaults()
                            shortcuts.resetToDefaults()
                            disableConflictingKeys()
                            swipes.resetToDefaults()
                            swipeMode.resetToDefault()
                            manager.twoFingerSwipeToDismissEnabled = true
                            manager.pauseCountdownOnHover = true
                            manager.keepsLosslessCopy = false
                        }
                        Button(t("cancel"), role: .cancel) {}
                    }
                Spacer()
                Button(t("scShortcutDone")) { dismiss() }
                    .keyboardShortcut(.defaultAction)
                    .macPilotProminentButtonStyle()
            }
        }
        .padding(24)
        .frame(width: 630, height: 612)
        .alert(t("scQAKeyConflict"), isPresented: $keyConflict) {
            Button(t("scShortcutDone"), role: .cancel) {}
        } message: {
            Text(t("scQAConflictDisabled"))
        }
        .sheet(item: $recording) { action in
            QuickAccessShortcutSheet(capture: capture, action: action, language: language)
        }
    }

    private var preview: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(.quaternary)
            VStack {
                HStack { icon(.topLeading); Spacer(); icon(.topTrailing) }
                Spacer()
                HStack { icon(.bottomLeading); Spacer(); icon(.bottomTrailing) }
            }
            .padding(8)
            VStack(spacing: 8) { icon(.centerTop); icon(.centerBottom) }
        }
        .frame(width: 190, height: 116)
    }

    @ViewBuilder private func icon(_ slot: QuickAccessActionSlot) -> some View {
        if let action = actions.action(in: slot), actions.isEnabled(action) {
            Image(systemName: action.systemImage)
                .frame(width: 26, height: 26)
                .background(.regularMaterial, in: Circle())
                .accessibilityLabel(title(action))
                .help(title(action))
        }
    }

    private func buttonRow(_ action: QuickAccessActionKind) -> some View {
        HStack {
            Toggle(isOn: Binding(
                get: { actions.isEnabled(action) },
                set: { enabled in
                    actions.setEnabled(action, enabled: enabled)
                    if enabled { disableConflictingKeys() }
                }
            )) { Label(title(action), systemImage: action.systemImage) }
            .frame(maxWidth: .infinity, alignment: .leading)
            Picker(title(action), selection: Binding(
                get: { actions.assignedSlot(for: action) },
                set: { actions.moveButton(action, to: $0) }
            )) {
                Text(t("scQAOnlyMenu")).tag(nil as QuickAccessActionSlot?)
                ForEach(QuickAccessActionSlot.allCases) { slot in
                    Text(t("scQASlot_" + slot.rawValue)).tag(Optional(slot))
                }
            }
            .labelsHidden()
            .frame(width: 146)
            .disabled(!actions.isEnabled(action))
            Toggle(t("scQAHoverKeys") + " " + title(action), isOn: Binding(
                get: { shortcuts.isEnabled(for: action) && shortcuts.shortcut(for: action) != nil },
                set: { enabled in
                    guard enabled else { shortcuts.setEnabled(false, for: action); return }
                    guard let key = shortcuts.shortcut(for: action), !conflictsWithCapture(key),
                          !shortcuts.activeBindings.contains(where: { $0.shortcut == key && $0.action != action })
                    else { recording = action; return }
                    shortcuts.setEnabled(true, for: action)
                }
            ))
            .labelsHidden()
            .disabled(!shortcuts.isEnabled || !actions.isEnabled(action))
            Button {
                recording = action
            } label: {
                Text(shortcuts.shortcut(for: action)?.displayString ?? t("scChangeShortcut"))
                    .frame(width: 112)
            }
            .help(t("scChangeShortcut") + " " + title(action))
            .disabled(!actions.isEnabled(action) || !shortcuts.isEnabled)
        }
    }

    private var swipeControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(t("scQASwipes"), isOn: $manager.twoFingerSwipeToDismissEnabled)
            if manager.twoFingerSwipeToDismissEnabled {
                Picker(t("scQASwipeMode"), selection: Binding(
                    get: { swipeMode.mode }, set: { swipeMode.setMode($0) }
                )) {
                    Text(t("scQASame")).tag(QuickAccessTrackpadSwipeMode.natural)
                    Text(t("scQAReverse")).tag(QuickAccessTrackpadSwipeMode.inverted)
                }.pickerStyle(.segmented)
                HStack(spacing: 18) {
                    ForEach(QuickAccessSwipeDirection.allCases) { direction in
                        Picker(t(direction == .left ? "scQALeft" : "scQARight"), selection: Binding(
                            get: { swipes.action(for: direction) },
                            set: { swipes.setAction(direction, action: $0) }
                        )) {
                            Text(t("scQANone")).tag(nil as QuickAccessActionKind?)
                            ForEach(actions.actionOrder) { action in
                                Text(title(action)).tag(Optional(action)).disabled(!actions.isEnabled(action))
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct QuickAccessShortcutSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var capture: ScreenCaptureModel
    let action: QuickAccessActionKind
    let language: AppLanguage
    @State private var code: UInt16?
    @State private var modifiers: InputSourceShortcutModifiers = []
    @State private var errorKey: String?

    private func t(_ key: String) -> String { AppText.value(key, language: language) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(t("scQAAction_" + action.rawValue)).font(.headline)
            Text(t("scQAKeyHint")).font(.callout).foregroundStyle(.secondary)
            SmartCaptureShortcutRecorder(
                keyCode: $code, modifiers: $modifiers,
                placeholder: t("scRecordShortcut"), onRejected: { errorKey = $0.messageKey }
            ).frame(height: 52)
            if let errorKey { Text(t(errorKey)).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(t("cancel"), role: .cancel) { dismiss() }
                Button(t("scConfirm")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .macPilotProminentButtonStyle()
                    .disabled(code == nil)
            }
        }
        .frame(width: 390)
        .padding(24)
        .onAppear { capture.suspendSmartCaptureShortcut() }
        .onDisappear { capture.resumeSmartCaptureShortcut() }
        .onChange(of: code) { _, _ in errorKey = nil }
        .onChange(of: modifiers) { _, _ in errorKey = nil }
    }

    private func save() {
        guard let code else { return }
        let binding = SmartCaptureShortcutBinding(keyCode: code, modifiers: modifiers)
        let key = binding.cardShortcut
        let shortcuts = QuickAccessActionShortcutStore.shared
        guard binding.isValid, QuickAccessActionShortcutStore.hasRequiredModifier(key),
              !QuickAccessActionShortcutStore.containsFunctionModifier(key) else {
            errorKey = "scQAKeyHint"
            return
        }
        guard SmartCaptureSystemShortcutDetector.conflicts(for: binding).isEmpty,
              !ScreenCaptureShortcutKind.allCases.contains(where: {
                  $0 != .postSelectionPin && capture.shortcutBinding(for: $0) == binding
              }),
              !shortcuts.shortcuts.contains(where: { $0.key != action && $0.value == key }),
              !(QuickAccessManager.shared.openEditorShortcutEnabled && QuickAccessManager.shared.openEditorShortcut == key) else {
            errorKey = "scQAKeyConflict"
            return
        }
        shortcuts.setShortcut(key, for: action)
        shortcuts.setEnabled(true, for: action)
        dismiss()
    }
}
