import SwiftUI

struct TooltipCleanupView: View {
    @EnvironmentObject private var model: MacPilotModel
    @ObservedObject var cleanup: TooltipCleanup

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.t("tooltipCleanup")).font(.system(size: 30, weight: .bold))
                    Text(model.t("tooltipCleanupSubtitle")).foregroundStyle(.secondary)
                }
                SettingsCard {
                    Text(model.t("tooltipSession")).font(.headline)
                    if cleanup.needsPermission {
                        InlineWarningBox {
                            Text(model.t("tooltipPermission"))
                            Button(model.t("tooltipSettings")) {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    } else {
                        LabeledContent(model.t("tooltipGone"), value: String(cleanup.disappeared))
                        LabeledContent(model.t("tooltipRemaining"), value: String(cleanup.remaining))
                    }
                }
                SettingsCard {
                    Text(model.t("tooltipRules")).font(.headline)
                    Text(model.t("tooltipDetection")).font(.subheadline).foregroundStyle(.secondary)
                    Text(model.t("tooltipSafety")).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 30)
        }
    }
}

extension AppText {
    static let tooltipChinese = [
        "tooltipCleanup": "异常提示窗清理",
        "tooltipCleanupSubtitle": "自动尝试清理各应用滞留在屏幕上的提示窗，不移动鼠标或切换焦点。",
        "tooltipSession": "本次开启以来",
        "tooltipGone": "尝试后已消失",
        "tooltipRemaining": "尝试后仍可见",
        "tooltipPermission": "清理已暂停。请在「隐私与安全」中检查 MacPilot 的控制权限。macOS 27 请查看「系统与 App 保护覆盖」。",
        "tooltipSettings": "打开隐私与安全",
        "tooltipRules": "如何识别",
        "tooltipDetection": "只处理远离菜单栏和指针、位置保持不变至少 10 秒的系统提示窗。移动、滚动或按住鼠标时暂停清理。",
        "tooltipSafety": "只把系统确认的提示窗移出所有屏幕，最多尝试两次。不修改应用偏好。无法移动的提示窗和应用自绘气泡会保留。"
    ]
    static let tooltipEnglish = [
        "tooltipCleanup": "Stuck Tooltip Cleanup",
        "tooltipCleanupSubtitle": "Try to dismiss lingering tooltips across apps without moving the pointer or switching focus.",
        "tooltipSession": "Since enabled",
        "tooltipGone": "Gone after an attempt",
        "tooltipRemaining": "Still visible after an attempt",
        "tooltipPermission": "Cleanup paused. Check MacPilot’s control permissions in Privacy & Security. On macOS 27, check System & App Protection Overrides.",
        "tooltipSettings": "Open Privacy & Security",
        "tooltipRules": "How detection works",
        "tooltipDetection": "Only system tooltips that stay still for at least 10 seconds away from the menu bar and pointer qualify. Cleanup pauses during mouse movement, scrolling and button presses.",
        "tooltipSafety": "Move only confirmed help tags beyond all displays, with up to two attempts. App preferences stay unchanged. Custom or immovable tooltips may remain."
    ]
}
