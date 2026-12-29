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
                        if cleanup.following != nil {
                            Text(model.t("tooltipFollowing")).font(.subheadline).foregroundStyle(.secondary)
                        }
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
        "tooltipFollowing": "正在处理持续刷新的提示窗",
        "tooltipGone": "尝试后已消失",
        "tooltipRemaining": "尝试后仍可见",
        "tooltipPermission": "清理已暂停。请在「隐私与安全」中检查 MacPilot 的控制权限。macOS 27 请查看「系统与 App 保护覆盖」。",
        "tooltipSettings": "打开隐私与安全",
        "tooltipRules": "如何识别",
        "tooltipDetection": "远离指针、卡在原地至少 10 秒的提示窗会在鼠标空闲时清理。后台应用的提示窗若持续在指针旁刷新，确认后会跟踪同一个窗口，在它重新出现时再次移出屏幕。",
        "tooltipSafety": "只移动系统确认的提示窗。按住鼠标时暂停处理，不模拟鼠标操作，不修改应用偏好。应用自绘或无法移动的提示窗可能保留。"
    ]
    static let tooltipEnglish = [
        "tooltipCleanup": "Stuck Tooltip Cleanup",
        "tooltipCleanupSubtitle": "Try to dismiss lingering tooltips across apps without moving the pointer or switching focus.",
        "tooltipSession": "Since enabled",
        "tooltipFollowing": "Tracking a repeatedly refreshed tooltip",
        "tooltipGone": "Gone after an attempt",
        "tooltipRemaining": "Still visible after an attempt",
        "tooltipPermission": "Cleanup paused. Check MacPilot’s control permissions in Privacy & Security. On macOS 27, check System & App Protection Overrides.",
        "tooltipSettings": "Open Privacy & Security",
        "tooltipRules": "How detection works",
        "tooltipDetection": "Stationary tooltips away from the pointer are cleared after 10 seconds when the mouse is idle. If a background app keeps refreshing a tooltip next to the pointer, MacPilot tracks that window and moves it offscreen again when it returns.",
        "tooltipSafety": "Only verified help tags are moved. Cleanup pauses while a mouse button is down. No mouse input is simulated or preferences changed. Custom or immovable tooltips may remain."
    ]
}
