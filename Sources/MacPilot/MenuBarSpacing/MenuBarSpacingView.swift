import SwiftUI

struct MenuBarSpacingView: View {
    @EnvironmentObject private var model: MacPilotModel
    @StateObject private var store = MenuBarSpacingStore()
    @State private var items: [MenuBarSpacingItem] = []
    @State private var values: [String: Int] = [:]
    @State private var icons: [pid_t: NSImage] = [:]
    @State private var snapshots: [String: NSImage] = [:]
    @State private var baseline: [pid_t: Int] = [:]
    @State private var refreshID = 0
    @State private var scanning = true
    @State private var permissionNeeded = false
    @State private var notice: String?
    @State private var selected: Set<String> = []
    @State private var batchSpacing = 0

    private var offline: [String] {
        let visible = Set(items.map(\.bundleID))
        return store.records.keys.filter { !visible.contains($0) }.sorted()
    }

    var body: some View {
        MenuBarSpacingScroll {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.t("menuBarSpacing")).font(.system(size: 30, weight: .bold))
                    Text(model.t("spacingInstructions")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                SettingsCard {
                    HStack(spacing: 12) {
                        Text(model.t("spacingOrder")).font(.headline)
                        if scanning { ProgressView().controlSize(.small) }
                        Spacer()
                        Button(model.t("refresh"), systemImage: "arrow.clockwise") { refreshID += 1 }
                            .disabled(scanning)
                        Button(model.t("spacingRestoreAll")) {
                            let failures = store.restoreAll()
                            notice = failures.isEmpty ? nil : model.t("spacingIncomplete", failures.joined(separator: ", "))
                            readValues()
                        }
                        .disabled(store.records.isEmpty)
                    }
                    if permissionNeeded {
                        InlineWarningBox {
                            HStack {
                                Text(model.t("spacingPermission"))
                                Spacer()
                                Button(model.t("openAccessibilitySettings")) { model.openAccessibilitySettings() }
                            }
                        }
                    } else if items.isEmpty && !scanning {
                        Text(model.t("spacingEmpty")).foregroundStyle(.secondary)
                    }
                    let visible = items.filter { !$0.collapsed }
                    if !visible.isEmpty {
                        MenuBarSpacingPreview(items: visible, icons: icons, snapshots: snapshots,
                                              values: store.canEdit ? values : [:], baseline: baseline,
                                              selected: selected) { item, value in
                            if selected.contains(item.bundleID), let start = values[item.bundleID] {
                                applyBatch(.offset(value - start))
                            } else {
                                setSpacing(item.bundleID, name: item.name, value: value)
                            }
                        }
                        if snapshots.isEmpty && !scanning {
                            HStack {
                                Text(model.t("spacingFallback")).font(.caption).foregroundStyle(.secondary)
                                if !CGPreflightScreenCaptureAccess() {
                                    Button(model.t("scOpenPermissionSettings")) { model.screenCapture.openScreenCaptureSettings() }
                                }
                            }
                        }
                    }
                    if !store.canEdit {
                        InlineWarningBox { Text(model.t("spacingRecovery")) }
                    } else if let notice {
                        InlineWarningBox { Text(notice) }
                    }
                }
                if !items.isEmpty || !offline.isEmpty {
                    SettingsCard {
                        if store.canEdit && !values.isEmpty {
                            batchControls
                            Divider()
                        }
                        ForEach(items.filter { !$0.collapsed }) { item in
                            itemRow(item)
                        }
                        if items.contains(where: \.collapsed) {
                            Text(model.t("spacingCollapsed")).font(.headline).foregroundStyle(.secondary)
                            ForEach(items.filter(\.collapsed)) { item in
                                itemRow(item)
                            }
                        }
                        if !offline.isEmpty {
                            Text(model.t("spacingOffline")).font(.headline).foregroundStyle(.secondary)
                            ForEach(offline, id: \.self) { id in
                                if let record = store.records[id] {
                                    row(id: id, name: record.name, icon: nil, linked: 0, currentWidth: nil)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 30)
        }
        .task(id: refreshID) {
            scanning = true
            // Coalesce launch/activation bursts and let the new item settle.
            if refreshID > 0 { try? await Task.sleep(for: .milliseconds(350)) }
            guard !Task.isCancelled else { return }
            let result = await MenuBarSpacingScanner.scan()
            guard !Task.isCancelled else { return }
            permissionNeeded = result == nil
            items = result ?? []
            icons = [:]
            for pid in Set(items.map(\.pid)) {
                icons[pid] = NSRunningApplication(processIdentifier: pid)?.icon
            }
            readValues()
            // A preference write takes effect only after the target relaunches.
            // Refreshing this page must not count it as a change in the live slot.
            var next: [pid_t: Int] = [:]
            for item in items {
                next[item.pid] = baseline[item.pid] ?? values[item.bundleID]
            }
            baseline = next
            snapshots = [:]
            let captured = await MenuBarPreviewLayout.capture(items)
            guard !Task.isCancelled else { return }
            snapshots = captured
            scanning = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshID += 1
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification))) { _ in
            refreshID += 1
        }
    }

    private var batchControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.t("spacingBatch", selected.count)).font(.headline)
                Spacer()
                Button(model.t("spacingSelectAll")) {
                    if selected.isEmpty, let first = items.compactMap({ values[$0.bundleID] }).first {
                        batchSpacing = MenuBarPreviewLayout.spacing(from: first, translation: 0)
                    }
                    selected = Set(values.keys)
                }
                .disabled(selected.count == values.count)
                Button(model.t("spacingClear")) { selected.removeAll() }.disabled(selected.isEmpty)
            }
            Group {
                HStack {
                    Button("−1 pt") { applyBatch(.offset(-1)) }
                    Button("+1 pt") { applyBatch(.offset(1)) }
                    Spacer()
                    Button(model.t("spacingRestoreSelected")) { applyBatch(.restore) }
                        .disabled(selected.isDisjoint(with: store.records.keys))
                }
                HStack {
                    Stepper(value: $batchSpacing, in: MenuBarSpacingStore.range) {
                        Text(model.t("spacingSetTo", batchSpacing)).monospacedDigit()
                    }
                    Button(model.t("spacingApply")) { applyBatch(.set(batchSpacing)) }
                        .macPilotProminentButtonStyle()
                }
            }
            .disabled(selected.isEmpty)
        }
    }

    private func applyBatch(_ action: MenuBarSpacingStore.BatchAction) {
        let failures = store.apply(action, to: items, selected: selected, displayed: values)
        notice = failures.isEmpty ? nil : model.t("spacingBatchFailed", failures.joined(separator: ", "))
        readValues()
    }

    private func itemRow(_ item: MenuBarSpacingItem) -> some View {
        let linked = items.filter { $0.bundleID == item.bundleID }.count
        return row(id: item.bundleID, name: item.name, icon: icons[item.pid], linked: linked,
                   currentWidth: item.hosted ? item.frame.width : nil)
    }

    private func row(id: String, name: String, icon: NSImage?, linked: Int, currentWidth: CGFloat?) -> some View {
        let visible = linked > 0
        return HStack(spacing: 10) {
            if visible && store.canEdit {
                if let spacing = values[id] {
                    Toggle(name, isOn: Binding(
                        get: { selected.contains(id) },
                        set: { checked in
                            if checked {
                                if selected.isEmpty {
                                    batchSpacing = MenuBarPreviewLayout.spacing(from: spacing, translation: 0)
                                }
                                selected.insert(id)
                            } else {
                                selected.remove(id)
                            }
                        }
                    ))
                    .toggleStyle(.checkbox).labelsHidden()
                } else {
                    Color.clear.frame(width: 16, height: 1)
                }
            }
            Group {
                if let icon {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "menubar.rectangle").font(.title2).foregroundStyle(.secondary)
                }
            }.frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(name.isEmpty ? model.t("spacingUnknown") : name).lineLimit(1).help(id)
                if visible && linked > 1 && values[id] != nil {
                    Text(model.t("spacingLinked", linked)).font(.caption).foregroundStyle(.secondary)
                } else if !visible {
                    Text(id).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let currentWidth {
                Text(model.t("spacingCurrent", Double(currentWidth)))
                    .monospacedDigit().foregroundStyle(.secondary).fixedSize()
            }
            if visible, let spacing = values[id] {
                Text(model.t("spacingPadding")).foregroundStyle(.secondary)
                Text("\(spacing) pt").monospacedDigit().frame(minWidth: 44, alignment: .trailing)
                Stepper(model.t("spacingPadding"), value: Binding(
                    get: { values[id] ?? spacing },
                    set: { value in
                        setSpacing(id, name: name, value: value)
                    }
                ), in: MenuBarSpacingStore.range, step: 1)
                .labelsHidden()
                .accessibilityLabel("\(name) \(model.t("spacingPadding"))")
                .accessibilityValue("\(spacing) pt")
                .disabled(!store.canEdit)
            } else if visible {
                Text(model.t("spacingReadOnly")).foregroundStyle(.secondary)
            }
            Button(model.t("spacingRestore")) { update(id) { try store.restore(id) } }
                .fixedSize()
                .disabled(store.records[id] == nil)
                .help(model.t("spacingRestoreHelp"))
        }
    }

    private func setSpacing(_ id: String, name: String, value: Int) {
        update(id) { try store.change(id, name: name, to: value) }
    }

    private func update(_ id: String, action: () throws -> Void) {
        do {
            try action()
            notice = nil
        } catch MenuBarSpacingError.externalChange {
            notice = model.t("spacingConflict")
        } catch {
            notice = model.t("spacingWriteFailed")
        }
        values[id] = try? store.value(for: id)
        if values[id] == nil { selected.remove(id) }
    }

    private func readValues() {
        values = [:]
        for id in Set(items.filter(\.editable).map(\.bundleID)) {
            values[id] = try? store.value(for: id)
        }
        selected.formIntersection(values.keys)
    }
}

extension AppText {
    static let menuBarSpacingChinese = [
        "menuBarSpacing": "菜单栏间距",
        "menuBarSpacingSubtitle": "按应用调整菜单栏图标占用的宽度。",
        "spacingInstructions": "左右留白总量每调 1 pt，图标占宽随之变化 1 pt。重开对应应用后生效，部分应用可能不支持。关闭此功能会保留调整。",
        "spacingDrag": "向左拖动图标缩小留白，向右拖动增大。松手保存，重开对应应用后生效。",
        "spacingPreviewValue": "预计占宽 %g pt · 留白 %d pt",
        "spacingFallback": "当前显示应用图标。实景预览需要屏幕录制权限，授权后请刷新。",
        "spacingBatch": "批量调整 · 已选 %d 个应用",
        "spacingSelectAll": "全选可调整应用",
        "spacingClear": "取消选择",
        "spacingRestoreSelected": "恢复所选默认值",
        "spacingSetTo": "统一留白 %d pt",
        "spacingApply": "应用到所选",
        "spacingBatchFailed": "以下应用未能完成调整，请刷新后检查。%@",
        "spacingBatchDrag": "拖动已选图标可一起增减留白，松手保存。",
        "spacingOrder": "主屏幕 · 从左到右",
        "spacingRestoreAll": "全部恢复默认",
        "spacingRestore": "恢复默认",
        "spacingRestoreHelp": "恢复首次调整前的设置。原来没有单独设置时，跟随系统。",
        "spacingPermission": "需要辅助功能权限来读取图标顺序。仍可恢复已保存的调整。",
        "spacingReadOnly": "只读",
        "spacingEmpty": "未读到可见图标。请展开菜单栏并刷新。",
        "spacingUnknown": "未知项目",
        "spacingCollapsed": "折叠项目 · 展开后刷新可查看顺序",
        "spacingOffline": "已调整 · 当前未显示",
        "spacingLinked": "%d 个图标联动",
        "spacingPadding": "留白",
        "spacingCurrent": "当前占宽 %g pt",
        "spacingConflict": "此应用的设置已在别处修改，已保留外部设置。",
        "spacingRecovery": "无法读取原始设置记录。为保护已有调整，暂时停用修改。",
        "spacingWriteFailed": "未能确认设置已保存。请刷新后重试。",
        "spacingIncomplete": "以下应用的设置已被其他工具修改或暂时无法恢复，已保留现值。%@"
    ]

    static let menuBarSpacingEnglish = [
        "menuBarSpacing": "Menu Bar Spacing",
        "menuBarSpacingSubtitle": "Adjust the width of menu bar icons by app.",
        "spacingInstructions": "Each 1 pt of total horizontal padding changes the icon’s width by 1 pt. Reopen the app to apply. Some apps may ignore this setting. Changes stay in place when this feature is off.",
        "spacingDrag": "Drag an icon left to tighten or right to widen. Release to save, then reopen the app.",
        "spacingPreviewValue": "Estimated width %g pt · Padding %d pt",
        "spacingFallback": "Showing app icons. For a snapshot, allow Screen Recording and refresh.",
        "spacingBatch": "Batch edit · %d selected",
        "spacingSelectAll": "Select all editable",
        "spacingClear": "Clear selection",
        "spacingRestoreSelected": "Reset selected",
        "spacingSetTo": "Set padding to %d pt",
        "spacingApply": "Apply to selected",
        "spacingBatchFailed": "Check these apps after refreshing. %@",
        "spacingBatchDrag": "Drag a selected icon to adjust the group. Release to save.",
        "spacingOrder": "Main display · Left to right",
        "spacingRestoreAll": "Restore All Defaults",
        "spacingRestore": "Reset",
        "spacingRestoreHelp": "Restore the original app setting, or follow the system if there was none.",
        "spacingPermission": "Allow Accessibility access to read icon order. You can still restore saved changes.",
        "spacingReadOnly": "Read-only",
        "spacingEmpty": "No icons detected. Reveal the menu bar and refresh.",
        "spacingUnknown": "Unknown item",
        "spacingCollapsed": "Collapsed items · Expand and refresh to see their order",
        "spacingOffline": "Adjusted but currently hidden",
        "spacingLinked": "%d linked icons",
        "spacingPadding": "Padding",
        "spacingCurrent": "Width %g pt",
        "spacingConflict": "This app’s setting changed elsewhere. The external value was preserved.",
        "spacingRecovery": "The original settings could not be read. Editing is disabled to protect your changes.",
        "spacingWriteFailed": "Could not verify the saved setting. Refresh and try again.",
        "spacingIncomplete": "These apps were changed elsewhere or could not be restored. Their current settings were kept. %@"
    ]
}
