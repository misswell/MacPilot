# 问题与修复速记

## 2026-12-30 接电达到充电上限（跨版本和实际插拔待验收）

- 接电充至 80% 上限时两个 IOPS 充电标志均为否 → 仅在有效手动上限与当前电量一致且系统标明充电结束时补显示对勾，保留真实电量弧，未知或暂停不猜测 → MenuBarCoffeeTelemetryTests、MenuBarCoffeeIconTests。

## 2026-12-30 ⌘Q 只关当前窗口（待实机复核）

- 默认退出命令可能让 ⌘Q 触发退出确认 → 将 ⌘Q 绑定到当前窗口的标准关闭操作，应用菜单与状态栏的“退出 MacPilot”仍需确认 → AppLifecycleTests、MainWindowOpenerTests。

## 2026-12-30 手动退出确认（待实机复核）

- 菜单或快捷键一次操作即可结束常驻进程 → 手动退出先确认并记录选择，录制中复用保存提示，关窗、更新、系统关机和显示恢复保持原流程 → AppLifecycleTests、RecordingWorkflowTests。

## 2026-12-30 退出来源诊断（意外退出触发条件待实机复核）

- 仅有模块收尾日志，无法区分关窗、菜单选择与退出请求 → 记录菜单快照命令、动作、退出来源、延迟与否决结果，退出前限时排空日志，不改变原决策 → MenuBarMenuSessionTests、AppLifecycleTests、DiagnosticLogTests。

## 2026-12-30 双路握手调度（待 USB 真机验收）

- `dual-link-001-session-ownership` 云端在完整 6 秒内发出 PING 后仍未收到应答，监听轮询和阻塞转发共用全局队列有饥饿风险 → 监听与连接各自独立执行，启动前保留连接名额，停用统一关闭，保持超时与上限 → `BridgeTests.testPingIsServedWhileEarlierConnectionsWaitForHeaders`、PilotNest 模拟器重绑握手、完整安全回归。

## 2026-12-30 PilotNest 模拟器握手回归（待 USB 真机验收）

- `dual-link-001-session-ownership` 首次云端执行在 3 秒时仅报告 replied 为假，测试在协作线程阻塞收包，超时与实际 USB 校验不一致 → 用独立线程按实际 6 秒预算读取完整应答，报告失败阶段和错误码，前后台重启后再次校验真实握手，不改分发代码 → `DualLinkControllerTests.realLoopbackSessionStopsOnBackgroundAndRebindsOnRequest`。

## 2026-12-30 录屏首帧与发布构建（待静态窗口实机验收）

- `81cb1d7` 为静态窗口补首帧，在异步启动方法中调用回调版 API 触发严格编译错误 → 在独立同步方法中发起请求，保留原过滤范围、弱引用与锁内终止、暂停和首帧判定，启动不等待截图 → `shot-006`、`RecordingWorkflowTests`、全新 Release 编译并将警告视为错误。

## 2026-12-29 双路网络（待实机验收）

- 实验版自动监听与随窗口退出不适用于常驻应用 → 两端默认关闭、按会话启动，停用取消任务，单独确认接管并核对原代理后恢复 → `DualLinkIntegrationTests`、`MacPilotDualLinkTests`、PilotNest `DualLinkControllerTests`。

## 2026-12-29 跟随提示窗经过桌面空白处时中断（待边缘实机复核）

- 实窗移到桌面空白处后，下方窗口缺失被算成失败，短暂经过菜单栏也会清空跟踪 → 只对已确认的同一窗口容许桌面空白，保护区域限时暂停，恢复跟踪时移除旧待确认计数 → `TooltipCleanupTests`。

## 2026-12-29 跟随指针刷新的提示窗（已验证真实重绘，待长期验收）

- 持续刷新会改变提示窗位置和宽度，清空静止计时，单次移出后还会重现 → 按进程与窗口号累计跟随和变宽证据，后台确认后只跟踪该窗口，重绘时重新核对系统角色和坐标，停止刷新后释放任务，不注入输入 → `TooltipCleanupTests`。

## 2026-12-29 截图标注填充与双击复制（待实机验收）

- 填充额外乘了 35%，双击只接受空白位置 → 拖绘、预览与导出按所设不透明度填充，同一标注或空白处双击复制成功才关闭，拖动仍可移动或缩放 → `ScreenCaptureTests`、`RecentRegressionTests`、`AnnotationInteractionParityTests`。

## 2026-12-29 剪贴板换行后预览停在上一条（待实机验收）

- 右栏的 `visibleRect` 可覆盖整块面板，误将左栏换行判为移入旧详情 → 行和右栏均只在自身边界与可见区域的交集内命中，停满 0.7 秒原位切换，移入右栏仍保留详情 → `ClipboardPreviewTests`。

## 2026-12-29 菜单栏间距批量调整（待多屏实机验收）

- 逐行操作会重复修改同一应用的多个图标 → 按应用去重，批量增减、统一留白或恢复前核对显示值，跳过只读项并逐项保留恢复记录 → `menu-005`、`MenuBarSpacingTests`。

## 2026-12-29 异常提示窗清理（待长期与多屏实机验收）

- 菜单栏提示窗错位滞留，窗口命中测试可能返回下层应用 → 首页独立开关，按进程、窗口号和坐标复核 AXHelpTag，只移出屏幕，不发送输入事件 → `TooltipCleanupTests`。

## 2026-12-28 菜单栏间距滚动与预览（待实机鼠标、触控板及多屏验收）

- 固定页头无法随列表滚动，系统滚动条可隐藏 → 表单共用一个常驻纵向滚动条，预览只截取主屏状态区，拖动按点预览、松手按应用保存 → `menu-005`、`MenuBarSpacingTests`。

## 2026-12-27 菜单栏间距（待多显示器和第三方应用验收）

- 全局间距会连带其他应用，按钮宽度也可能小于实际占宽 → 按屏幕位置排序，按应用调整本机留白，保留首次修改前的值并支持离线恢复 → `menu-005`、`MenuBarSpacingTests`、`MenuBarSpacingRegistrationTests`。

## 2026-12-27 录屏三阶段回归（待实机验收）

- 异步取消、目标失效和退出可能错录或丢片，混音和裁剪可能漏音、覆盖文件 → 固定目标和声源，等待唯一一次收尾，校验成品并防止覆盖，历史与预览独立 → `shot-006`、`RecordingWorkflowTests`、`RecordingDeliveryTests`、`RecordingMediaRegressionTests`、[实机清单](acceptance/recording-workflow-2026-12-27.md)。

## 2026-12-27 屏幕控制复核（待 Beta 发布、待实机验收）

- 系统重新启用屏幕、主屏改变或虚拟屏消失后仍可确认或续期 → 核对当前输出后再确认，变化时回滚，不停用新接入的屏幕，移除虚拟屏前必须有独立物理输出 → `DisplayTopologyLifecycleTests`。
- 单屏恢复可能打断全部解除，回执丢失会拖累其他屏幕，在线恢复失败被当成拔线 → 全部解除优先，按原事务和屏幕身份核实回执，保留失败记录并重试 → `DisplayControlIntegrationTests`、`DisplayTopologyLifecycleTests`。
- 助手失联、审批后刷新、首次写入失败或快捷键暂时冲突可能导致误操作或无法再次控制 → 禁止冲突操作，重新接管退出恢复，复查存储并重试快捷键注册 → `DisplayControlIntegrationTests`、`DisplayTopologyLifecycleTests`、`DisplayRecoveryEventHandlerTests`。

## 2026-12-27 Dock 分组排版（待实机验收）

- 窄窗口下四个按钮挤得分组统计逐字换行 → 保留完整统计和「新建分组」文字，空间不足时其余按钮显示图标和悬停提示 → `DockGroupsPerformanceTests`。

## 2026-12-27 输入法自动切换（待实机验收）

- 激活时初读已匹配却随后恢复为 ABC，唤醒时又在登录窗口耗尽重试 → 初读匹配仍复核，登录窗口和锁屏期间不自动选源，解锁后重读前台规则，确认期间尊重第三种输入源 → `InputSourceSwitchTests`。

## 2026-12-27 屏幕控制和解除（待 Beta 发布、待实机验收）

- 主进程与助手在唤醒后仍存活，未证实这次退出原因。菜单丢失绑定、热插拔后仍使用旧目标 → 修复现有入口，拒绝过期控制并保留解除动作 → `MenuBarStatusItemVisibilityTests`、`DisplayControlMenuTests`。
- 系统提交失败后再次取消无效对象、显示器状态回读滞后或保留目标被替换 → 一次提交、按身份核验并回滚，保留未恢复记录 → `DisplayTopologyLifecycleTests`。修正单独改动 Objective-C 桥接时漏选测试 → `test_regression_index_guard.py`。
- 断线后解除可能续租、单屏重试可能恢复旧控制、断开待恢复被当作完成 → 解除优先，核对事务、助手和终端等待稳定结果，未完成不得注销 → `DisplayControlIntegrationTests`、`DisplayRecoveryClientTests`、`DisplayControlSafetyTests`。
- 全套测试在端口关闭后异步刷新前就断言扫描次数 → 按模拟信号改变数据并等快照落地，保留扫描次数并核验 SIGTERM 和空列表 → `LocalPortsModelTests.successfulCloseClearsPlanAndRefreshesSnapshot`。

## 2026-12-27 截图三阶段回归（待实机验收）

- 部分截断图片仍可被系统解码，PNG 检查又会误链本机单架构压缩库 → 校验文件结构、PNG 块校验值及完整解码，使用本地查表同时支持两种架构 → `CaptureArtifactStoreTests.truncatedImageFailsFullDecodeValidation`、`Scripts/preflight-ci.sh --skip-ios`。

- 手动图过期、同名写入互相覆盖、移除历史误删原件 → 区分保留策略，串行提交同名文件，核对文件身份，移除记录与移到废纸篓分开 → `ScreenCaptureTests`、`CaptureArtifactStoreTests`、`ScreenCaptureClipboardRegressionTests`。
- 标注或卡片交付失败后画面消失、迟到的结果覆盖剪贴板 → 输出成功才关闭，保留可重试的编辑结果，核对会话与剪贴板代次 → `SnapzyCaptureTests`、`QuickAccessAnnotationTransactionTests`、`ImageHostingTests`。
- 选区刷新、窗口遮挡、输入中的文字和导出不一致 → 统一画面来源、提交时机与按键上下文，补齐捕获和工具状态验证 → [三阶段验收](acceptance/screenshot-workflow-2026-12-27.md)。

## 2026-12-26 代码审查的 18 项修复（待 Beta 发布）

- P1 ① 清理截图时误删日期目录 → 只删带当前文件归属标记且无租约的过期截图，保留旧文件和链接 → `ScreenCaptureTests`。
- P1 ② 关闭截图后权限回调重启循环 → 停止时注销观察、取消首次捕获并检查运行状态 → `ScreenCapturePermissionRecoveryTests`。
- P1 ③ 单条坏记录拖垮整个剪贴板索引 → 逐条读取、原件先备份，恢复前禁止空写和孤儿回收 → `ClipboardHistoryTests`。
- P1 ④ 保护快照挤掉恢复目标 → 创建、等待重启时同时保护目标和撤销点 → `VersionSwitchCoordinatorTests`。
- P1 ⑤ 跨存储恢复部分写入 → 校验暂存、回退文件与钥匙串，中断后按持久化标记恢复保护快照，失败请求不重放 → `ConfigurationSnapshotTests`、`KeychainSnapshotTests`、`VersionSwitchRecoveryTests`。
- ⑥ 旧保存晚于清空提交 → 防抖提交和退出写入共用串行队列 → `ClipboardHistoryTests`。
- ⑦ 同版本坏包和缺失助手可进入降级 → 校验历史摘要、压缩内容、构建信息和助手，失败时保留旧助手并停止降级 → `ConfigurationSnapshotTests`、`VersionSwitchCoordinatorTests`。
- ⑧ 未知格式参与恢复 → 主程序和独立恢复器隔离未知快照，界面提示兼容版本 → `ConfigurationSnapshotTests`。
- ⑨⑩ 手动失败占用更新器、访问版本管理改变自动更新 → 失败释放忙碌状态，按安装意图区分路径 → `VersionSwitchCoordinatorTests`。
- ⑪⑫ 防休眠迟到事件重启会话、重复 ID 导致启动失败 → 按启用状态和监控轮次过滤事件，载入保留首条并隔离原始配置 → `AwakeTriggerTests`。
- ⑬⑭ 未知录屏选项清空整段设置、设备录屏回调串台 → 枚举逐字段回退并备份原始配置，按录制 ID 一次性完成成功和失败回调 → `ScreenRecordingTests`。
- ⑮ 输入法二次延迟丢失最后修改 → 立即交给配置存储，在退出和切换版本时同步写完 → `ConfigStoreTests`。
- ⑯⑰ 远程桌面误用上次协商的屏幕、音量覆盖亮度 → 默认屏重新协商，指定屏不可用时等待选择，每类控制保留最新值 → PilotNest 的 `RemoteVideoZoomTests`、`RemoteConnectionRetryTests`。
- ⑱ 画中画停止后权限通知重装监听 → 注销观察并拒绝停止后的回调 → `PictureInPictureTests`。

既有测试主要覆盖正常读写与单次启停，本次补充混合目录、损坏输入、写入失败、启动中断和跨会话事件。实际授权变化、设备断连、显示器热插拔与跨版本恢复仍待隔离实机验收。

## 2026-12-26：更新时旧进程慢退出（待 Beta 发布、待实机升级验收）

合盖防睡眠退出清理的同步 XPC 阻塞约 591 秒，旧更新器已在一分钟后放弃，未执行替换或重启 → 两秒期限覆盖连接、发送和回调，失败保留服务端看门狗恢复；更新器兼容旧版慢退出，核实进程退出、安装目录未变且未重开才替换 → `ClosedLidPowerHelperShutdownReleaseTests`、`ClosedLidSleepTests`、`UpdaterLaunchPlanTests`、`FinderSyncRegistrationTests`。

## 2026-12-26：侧栏反馈、监控列表和菜单跟踪（待 Beta 发布）

侧栏高亮等重页面布局，菜单跟踪时隐藏的命令树仍响应刷新 → 单独提交选中态并合并连续改选，原生快照只释放一次性源菜单，保留动作目标到关闭后派发完毕，监控图标去重、分批发布且不回填过期路径 → `ProcessIconStoreTests`、`FeatureSelectionTests`、`MenuBarMenuSessionTests`、`MenuBarOwnedMenuTests`。

## 2026-12-26：保持唤醒设置与菜单栏时长同步（待 Beta 发布）

设置页仅列出到 4 小时，较长预设回显为自定义 → 会话设置、方案编辑与菜单栏共用小时档位，按原分钟数保存，指定日期优先，自定义输入不中断 → `AwakeProfileOptionParityTests`、`AwakeTests`，实机长时运行待验收。

## 2026-12-26：菜单栏快速亮屏时长（v1.2.5-beta.21 已发布）

定时亮屏原先最长只列出 4 小时 → 增加 6、8、12、16、24 小时，菜单文案和会话秒数由同一小时数生成，保留无限期和默认休眠策略 → `AwakeTests`，长时间实机亮屏待验收。

## 2026-12-26：菜单与侧栏响应（待 beta，待实机验收）

- 进程分组反复拆路径、菜单跟踪重复构建、切页等待采样锁、连续输入反复查询显示器 → 按路径前缀查表，原生弹窗每次打开固定快照，侧栏只依赖导航状态，清缓存不等扫描且过期结果不回填，保留休眠与手动锁屏恢复 → `MemoryMonitorTests`、`MenuBarOwnedMenuTests`、`FeatureSelectionTests`、`ProcessCacheTests`、`BLEMonitoringRestorationTests`。

## 2026-12-26：版本切换、恢复与后台任务（待 beta，待真机验收）

- 短暂启动、写盘失败、错配恢复请求会提前清理回滚或套用错误配置 → 仅在落盘成功后切换，绑定目标安装路径、版本和事务，进程存活与初始化双确认后清理对应备份 → `ConfigStoreTests`、`VersionSwitchRecoveryTests`、`FinderSyncRegistrationTests`。
- 快照复用或提前删除安装源、恢复目录错位、压缩阻塞主线程 → 后台归档，按清单验证、按引用保留，退出旧进程后恢复配置和在线 SQLite，启动成功后移交临时目录 → `ConfigurationSnapshotTests`、`SQLiteSnapshotTests`、`VersionSwitchCoordinatorTests`、`FinderSyncRegistrationTests`。
- 剪贴板补录停用期内容、渲染重复读盘、清理重复遍历、搜索读取全量结果 → 启用重置基线，按需加载和单次遍历，冻结查询后只按下标读取上限内结果 → `ClipboardCaptureTests`、`QuickSearchSpotlightHonestyTests`。
- 端口刷新与显示助手跨会话回写 → 隔离刷新代次，关闭时取消准备并等待已开始的注销 → `LocalPortsModelTests`、`DisplayControlIntegrationTests`。
- 远控重启沿用动态端口状态、过时连接回调、画质统计丢失、蓝牙写入堆积 → 按监听器校验归属，完整窗口采样，限制排队字节和帧数并在溢出时结束连接 → `RemoteBonjourPublisherTests`、`RemoteVideoEncoderTests`、`L2CAPStreamTransportTests`。

## 2026-12-26：菜单栏充电状态（待随 v1.2.5-beta.20 发布）

电量弧无法区分充电与已充满 → 同一电源快照读取系统充电标志，外圈右上角显示闪电或对勾，暂停充电不推断为已满 → `MenuBarCoffeeTelemetryTests`、`MenuBarCoffeeIconTests`，真实插拔和充满状态待验收。

## 2026-12-26：咖啡杯图标与系统图标比例（待随 v1.2.5-beta.20 发布）

beta.17 的 22 pt 图标在 1× 和 2× 菜单栏中偏大 → 改为 19 pt，外圈减细，杯身收窄 5%，四点上移 0.3 pt，保持蒸汽线宽与按钮点击区域 → `MenuBarCoffeeIconTests`，更新后双屏观感待验收。

## 2026-12-26：咖啡时间菜单栏图标（v1.2.5-beta.17 已发布）

原图标只显示单个系统符号 → 原生按钮与旧版菜单共用电量弧、唤醒蒸汽和四级 Wi-Fi 信号，告警优先，移除图标即取消采样，不重建菜单 → `MenuBarCoffeeIconTests`、`MenuBarCoffeeTelemetryTests`、`MenuBarDisplayControllerTests`、`MenuBarIconLabelTests`。

## 2026-12-25：更新替换后未自动重启（待随 v1.2.5-beta.16 发布，待实机升级验收）

beta.13 → beta.15 直启时系统签名验证被中断，旧更新器只检查启动请求 → 先由 LaunchServices 打开安装路径，核实目标进程，未启动才直启并检查早退；在启动前写入回滚记录，保留原签名和 FinderSync 恢复约束 → `FinderSyncRegistrationTests`、`SoftwareUpdateInstallerTests`、`VersionSwitchRecoveryTests`。

## 2026-12-25：剪贴板下方圆角露出黑边（待发布，待实机验收）

内容层未裁切，向下偏移的阴影延伸到矩形边缘 → 宿主层按面板连续圆角裁切，仅保留系统阴影 → `ClipboardPanelPlacementTests`。

## 2026-12-25：图片行直接粘贴 OCR 文字与跨行悬停（待发布，待实机验收）

图片按钮只检查文本格式，跨行立即收起详情 → 按钮复用本机识别，面板关闭后禁止延迟粘贴，新行停满 0.7 秒才切换详情 → `ClipboardCaptureTests`、`ClipboardPreviewTests`。

## 2026-12-25：剪贴板图片详情闪退与重复识别（待发布，待实机验收）

行与右栏退出事件乱序会误收起，重建视图又重新识别 → 按记录核对悬停和实际指针位置，同一图片共用识别任务，结果随历史保存和清理 → `ClipboardPreviewTests`。

## 2026-12-24：快速 ⌥Tab 往返时跳到无关窗口（待发布，待实机验收）

仅按指针位移解锁悬停，快速切换也能从第 2 格跳到第 10 格 → 每次键盘选择后保护 250 毫秒，松开 Option 同步关闭悬停，保留主动移动和点击 → `WindowSwitcherTests.quickOptionTabKeepsThePreviousWindowWhenThePointerCrossesAnotherTile`。

## 2026-12-24：剪贴板整行预览与图片文字识别（待发布，待实机验收）

短文本行的留白缺少整行命中区域，重复进入还会重启计时 → 整行连续悬停 0.7 秒展开，图片按需本地识别，切换或关闭丢弃旧结果 → `ClipboardPreviewTests`。

## 2026-12-24：截图能粘贴却不进剪贴板历史（待发布，待实机验收）

截图与历史回放共用防重复标记，轮询把新截图也过滤掉 → 截图复制成功后同步通知已开启的同一剪贴板监听器，历史独立保留原图文件，轮询和回放不重复入库 → `ScreenCaptureClipboardRegressionTests`。

## 2026-12-24：剪贴板逐条粘贴纯文本（待发布，待实机验收）

原来的去格式动作会保留文件，缺少纯文本时还会粘贴原内容 → 行尾按钮和去格式快捷键只粘贴完整文字，可从 RTF、HTML 提取正文，无法提取时保留剪贴板和历史 → `ClipboardCaptureTests`、`ClipboardLocalizationTests`。

## 2026-12-23：切换器选中 Chrome 无痕窗口却打开普通窗口（待发布，待实机验收）

同名或重叠窗口按枚举顺序配错缩略图，冷启动还可能只确认应用已激活 → 优先按系统窗口编号绑定、找回和核验目标，已知编号不得借用同进程窗口，保留当前空间与最小化筛选 → `WindowSwitcherTests`、`WindowSwitcherFirstPressTests`、`WindowFocusServiceTests`。

## 2026-12-19：解除屏幕控制被已断开的屏幕卡住（待随 v1.2.5-beta.8 发布，待实机验收）

外接屏被本功能停用后拔掉 → 恢复状态机把“断开待恢复”误当成“仍持有控制”，`recoveryRequired` 每秒重试却永不结束，手动「解除屏幕控制」无效 → 显式解除与紧急恢复立即释放控制（`state=idle`），持久保留 `manualOverride` 和待恢复 journal；断开屏幕重连后由助手自动恢复并清除记录，自动租约失败仍保持 `recoveryRequired` → `explicitReleaseKeepsDisconnectedDisplayRecoveryPendingUntilReconnect`、`display-recovery` 回归套件。

## 2026-12-16：快速搜索多词查询与 Spotlight 探测（待实机验收）

访达能搜到 `千问办公与 WorkBuddy …md`，快速搜索却显示「无法确认 Spotlight 是否能搜索所选位置」→ 查询谓词把整段输入（含空格）当成连续子串 `*term*`，而真实文件名是 `千问办公与WorkBuddy…md` 没有空格；空结果后的探测又只等 `DidUpdate`，初次 gathering 期间 `resultCount` 已增长但通知迟到，拖到 1.2 秒超时误报未确认 → 按空白把搜索词拆成 token，每个 token 在显示名或真实文件名命中且全部 token 为 AND（与访达一致）；探测在 gathering 期间每 50ms 轮询 `resultCount`，有结果立即确认索引可用并照常释放在飞探测与观察者；查询谓词仍用常量表达式防注入 → `QuickSearchSpotlightPlanTests`、`QuickSearchSpotlightHonestyTests`、完整安全回归门禁。真实面板中文多词搜索与索引关闭提示待实机验收。

## 2026-12-16：Gitee 图床上传报 `sha is missing`

Gitee 新建文件必须 `POST /contents/{path}`，`PUT` 只用于带 `sha` 的更新；原实现沿用 GitHub 的 `PUT` 新建，Gitee 对每个新路径返回 HTTP 400 `sha is missing` → 按平台选择方法：GitHub `PUT`、Gitee `POST`（每次上传仍用唯一路径，不会覆盖旧图）；同时把 Gitee 的 `messages` 数组解析为可读错误，不再直接显示原始 JSON → `ImageHostingTests`（含新用例 `giteeValidationMessagesAreSurfacedWithoutRawJSON`，`giteeUploadUsesGiteeAPIAndAuthenticationScheme` 断言 POST）、完整安全回归门禁。真实 Gitee 仓库上传待实机验收。

## 2026-12-16：本地复现 CI 门禁（本地预检脚本）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| `v1.2.5-beta.4` 的 `Regression Gate (macos-15)` 在 GitHub 排队 15 分钟未分配 Runner 被取消，连带 Release Beta 的 release-gate 阻断；此前本地已通过回归与 Release 构建，但推送前没有一个命令覆盖全部本地可复现 CI 步骤 | 新增 `Scripts/preflight-ci.sh`，在推送/打 tag 前依次复现 release 脚本测试、完整安全回归、`build.yml` 测试过滤与协议/Quick Search 套件、`build-app.sh` 打包与签名/DR 校验、PilotNest 的 xcodegen、模拟器单测和无签名 Release 归档；iOS 运行时优先匹配当前 Xcode 的模拟器 SDK 并显式启动等待 bootstatus。本机若因 CoreSimulator 服务异常（DTServiceHubClient）无法连接测试 Runner，可用 `--skip-ios` 跳过并在说明中标注，由 CI 的 PilotNest job 验证。不代替 GitHub 侧 Runner 分配、macOS 15/26 运行镜像、Apple 公证与密钥导入，这些仍以流水线结果为准 | `bash Scripts/preflight-ci.sh` |

## 2026-12-16：日常操作、停用与数据保护

| 现象与根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 落盘内容只比大小，固定记录被同长度的新内容替换；隐藏搜索框仍按旧词筛选 | 同类型同大小后核对文件字节，匹配全部有效内容；隐藏搜索即清除过滤，不加载闲置历史 | `ClipboardHistoryTests` |
| 配置坏节或分片缺失后启动写回默认值 | 先隔离原始文件，备份失败拒绝写入；优先恢复可读分片，未知启动模式仅回退该项 | `ConfigStoreTests`、`LaunchRuleCodingTests` |
| 启动任务排队前丢失取消句柄，编辑后仍显示过期待启动状态 | 统一持有到启动动作结束，取消可移出队列；按原计划起点重算编辑后的截止时间 | `LaunchRuleCodingTests` |
| 停用保持唤醒后接电监听仍可重建会话 | 仅在运行期间监听，拒绝上次订阅的回调 | `AwakeTests` |
| 停用录屏误走退出清理，倒计时回调可重启采集；文件移动失败仍报告完成 | 停用时完成现有写入，撤销待启动操作；混音先写独立文件，交付失败保留已完成的原片且不覆盖目标 | `ScreenRecordingTests`、`RecordingEngineTests` |
| 仅录音误进区域选择，区域快捷键继承上次全屏设置 | 仅录音跳过框选，快捷键请求携带实际模式直到开始录制 | `ScreenRecordingTests` |
| 切换图床后复用旧令牌草稿 | 切换时清空输入，保存时再次验证草稿所属平台 | `ImageHostingTests` |
| Spotlight 探测无结论误报无匹配；窗口合并和重新打开看图目录复用旧清单 | 未确认时单独提示；窗口筛选变化使缓存失效；显式重开目录刷新共享索引 | `QuickSearchSpotlightHonestyTests`、`WindowSwitcherTests`、`ImageViewerLifecycleTests` |
| Finder 工具栏无选择时存在将目录作为删除目标的风险，多选显示只处理首项 | 删除只接收明确的选择，拒绝旧工具栏回退目标；对所选项目逐个更改可见性 | `RightClickOpenWithTests` |
| Dock 分组名称净化或截断后使用同一路径 | 按实际文件名去重，在锁内为已有冲突分组加序号，保留 ID 和成员 | `DockGroupsCoreTests` |
| 并行测试占用主线程或后台读取尚未调度时，画布和 UU 监听测试提前断言 | 等待解码完成并保留测试超时，模拟监听在首次轮询前等待初次读取，保留状态断言 | `ImageViewerWindowTests`、`DisplayControlIntegrationTests` |

待实机验收：Finder 工具栏和多选、Dock 图标、图床切换、Spotlight 隐私目录、窗口切换和看图、录制与混音、接电、登录启动及跨版本配置恢复。自动化不操作用户文件或电源。

## 2026-12-16：磁盘写满时诊断日志导致崩溃

数据卷空间耗尽（ENOSPC）时，`DiagnosticLog.append` 通过 `FileHandle.write(Data)` 写日志，旧 API 抛出的 `NSFileHandleOperationException` 无法被 Swift `do/catch` 捕获，诊断线程直接终止整个 App → 改用可抛错的 `seekToEnd()` / `write(contentsOf:)`，所有日志 I/O 失败只写系统日志兜底，不终止业务进程；保留原有异步队列、24 小时清理和日志路径 → `DiagnosticLogTests.fileHandleAppendAddsDataAfterExistingContent`、`DiagnosticLogTests.fileHandleWriteFailureIsThrownInsteadOfTerminating`；完整安全回归门禁。

## 2026-12-09：最小化窗口未进入切换器

DeepSeek 主窗口被最小化后，`AXMinimized=true`、`isOnScreen=false`；采集层先按可见记录筛应用，随后只匹配当前 Space 记录，导致默认开启的「包含最小化窗口」完全失效 → 应用候选保留潜在屏幕外记录，仅当 AX 明确证明该窗口最小化且设置允许时才匹配它，普通其他 Space 窗口仍排除，隐藏应用改由自己的设置控制 → `win-004-offscreen-window-settings`、`WindowSwitcherTests`、`WindowSwitcherFirstPressTests`。真实置前切换待发布后验收。

## 2026-11-27：安全键盘输入下继续使用 ⌥Tab

beta.127 在系统保护持续时只有鼠标入口。现场无可见密码框时，macOS 仍报告保护开启且监听器显示启用 → 改由系统注册两个方向的快捷键，保护期间直接切换一次，解除后沿用按住 Option 浏览。首页警告按 ⌥Tab 实际可用通路显示 → `win-003-secure-input-switcher`、`WindowSwitcherFirstPressTests`、`CarbonHotKeyRoutingTests`。现场已验证保护开启时系统接受两个注册，真实按键与窗口置前待隔离桌面验收。

重叠快捷键被占用 → 「抢回快捷键」重试冲突组合并重新置顶键盘监听。按系统返回值提示仍占用，读取到真实快捷键才确认监听接管 → `WindowSwitcherFirstPressTests.reclaimRetriesRegistrationAndListenerWithoutClaimingAnOccupiedShortcut`、`HomeAttentionTests`。与另一真实应用同时争用的验收待完成。

## 2026-11-26：安全键盘输入期间的窗口切换

⌥Tab 无响应时系统仍将监听器标为启用，定期检查遗漏了键盘保护 → 在现有检查中采样保护状态，丢弃中断的快捷键会话，菜单和首页提供鼠标切换，系统恢复投递后清除暂停提示 → `win-003-secure-input-switcher`、`WindowSwitcherFirstPressTests`、`HomeAttentionTests`。新构建的原生菜单点击及安全输入转换待隔离桌面验收。

## 2026-11-20：快速滚动鼠标只切一张（未发布，待鼠标实机验收）

鼠标滚轮的 0.1 秒冷却丢弃了快速连续事件 → 每个非精确非零滚动事件各翻一张，不按时间合并；触控板一次手势一张及缩放映射不变 → `ImageViewerScrollGestureTests.everyMouseWheelNotchNavigatesEvenDuringARapidScroll`（旧实现复现失败后通过）、`img-006-scroll-gesture-mapping`。

每次修复追加一行：**现象/根因 → 修复与不变量 → 自动回归**。旧历史见 [目录册](REGRESSION_CATALOG.md)；未解决、未发布、待实机验收分开标明。

## 2026-11-13：登录启动恢复（beta.102 已发布，待实机重启验收）

| 问题 / 根因 | 修复与不可破坏的规则 | 回归入口 |
|---|---|---|
| 开机后滚轮/窗口切换失效，系统授权开启但进程 AX=false；现场首次 TCC 查询早于 AppKit 注册，窗口切换恢复又被旧权限值禁用 | AppKit 完成启动后的下一轮才构造所有功能模型；恢复以功能意图武装，不能依赖上一次权限结论 | `AppLifecycleTests`、`WindowSwitcherFirstPressTests`、`SmoothScrollRecoveryTests`；真实 tccd 重启恢复待验收 |
| 后台启动菜单打不开窗口；opener 惰性依赖窗口，creator 晚到不消费 pending；Release 又过滤了打开结果日志 | 进程显式持有 opener，Commands 提供 scene 创建动作，late creator 在下一轮消费请求，Release 保留结果日志 | `MainWindowOpenerTests` 新用例在旧代码创建次数 0（红）；菜单真实冷启动待验收 |
| 冷启动经 URL 打开时深链早于 `didFinishLaunching` 送达，模型延后构造会错过 | `AppDelegate` 缓冲启动期 URL，模型构造后重放一次，此后不再缓冲 | `AppLifecycleTests.deepLinksDeliveredBeforeServicesAreBufferedAndDrainedOnce` |

## 2026-11-09：屏幕控制菜单入口

| 问题 / 根因 | 修复与不可破坏的规则 | 回归入口 |
|---|---|---|
| 菜单栏「解除屏幕控制」无条件渲染在顶层；关闭屏幕控制后仍占位，启用时也未归入二级菜单 | `DisplayControlMenuSection` 按 `isFeatureEnabled(.displayControl)` 启禁用，功能关闭时连同分隔线整段不渲染；启用时「解除屏幕控制」放在「当前屏幕」二级菜单，顶层不再有该按钮 | `DisplayControlMenuTests.releaseRowIsNestedInsideTheEnabledDisplayControlSubmenu`、`DisplayControlMenuTests.disabledDisplayControlSectionLeavesNoMenuRowOrDivider`；菜单栏实机点击待验收 |

## 2026-11-06：源码修复（beta.98）

已随 `v1.2.2-beta.98`（`ed37eab`）发布；同 SHA 的 Build、macOS 15/26 回归门禁与发布工作流通过。真实设备验收未做。

| 问题 / 根因 | 修复与不可破坏的规则 | 回归入口 |
|---|---|---|
| 旧输入法任务覆盖新应用；无需新切换时未失效 | 每次应用激活都取消旧链 | `InputSourceSwitchTests` |
| 反向 BLE 慢读取丢样本；nonce 提前替换 | 保留已送达挑战至消费/本机 TTL；旧读取结束后处理新挑战 | `ProximityGATTProductionRestartTests`、`ReversePresenceCentralTests`、协议包 |
| UU 自动策略失败后不重试；提前标记完成 | 确认获得控制才标记；失败退避，新会话清旧退避，手动恢复优先 | `DisplayControlIntegrationTests` |
| Helper 获批后仍无监控；启动资源未补齐 | 准备成功后补齐监控与终止清理注册 | `DisplayControlIntegrationTests` |
| 崩溃恢复重新关闭用户已手动打开的屏幕 | 非强制恢复尊重已开屏状态；显式恢复仍还原原状态 | `DisplayBlankRecoveryTests` |
| 搜索关闭抢设置窗口焦点；只看进程 active | 尊重其他 key window；旧异步聚焦不得抢回焦点 | `QuickSearchApplicationActivationTests`、`QuickSearchHiddenFieldEditorTests` |
| 超大图标缓存先读入再检查 | 读取前检查，实际读取也限长 | `QuickSearchIconDiskCacheTests` |
| 无操作自行亮屏；ANY 计数被当成输入 | 核对具体输入，忽略静止指针/重复修饰键/计数重置；保留正常熄屏并记录解除类别 | `DisplayPowerTests` |

| 键盘布局只复制资源头，`UCKeyTranslate` 可能越界读取 | 保持完整、对齐的布局数据存活；TIS 在主线程调用；非法 keyCode 提前拒绝 | `QuickAccessTests` |

黑屏补充：只读观察捕获“系统休眠 → ANY-only 变化 → 旧版解除保持”的同类路径；**00:11 那次具体事件源仍未知**。手机端修改需另行 iOS 分发，Mac beta 不等于 TestFlight 上传。

## 2026-11-06：快速搜索多显示器闪一下消失

| 问题 / 根因 | 修复与不可破坏的规则 | 回归入口 |
|---|---|---|
| 设置窗口在一屏、指针在另一屏时唤起快速搜索，面板闪一下即关闭；应用异步激活完成时 AppKit 优先把另一屏的普通窗口选成 key window，面板 resignKey 后触发延迟关闭（`a071a52` 引入临时激活本进程后暴露）。beta.99 的首次修复只在 `didBecomeActive` 重抢一拍，首次仍会闪退，第二次才正常 | 打开时若本进程未激活，在 `NSApplication.didBecomeActiveNotification` 到达后 `makeKeyAndOrderFront`，并保持 0.6 秒 settle：期间每次失 key 都重抢、不关闭；settle 结束仍未拿到 key 才走正常失焦关闭；关闭面板解除观察；激活超时才走兜底 | `QuickSearchPanelActivationTests`、`QuickSearch`；双屏实机验收待做 |

## 2026-11-06：验证与发布问题

以下均已处理；beta.98 的完整 CI 通过，未增加测试豁免。

| 问题 / 根因 | 修复与以后规则 |
|---|---|
| 并发测试堵塞 MainActor，产生超时 | 串行运行相同完整集合，不删测试或放宽断言 |
| 测试写全局 termination owner，污染其他套件 | 注入注册动作，只记录测试对象 |
| 无界面 CI 无法真实启动应用 | 注入启动操作，测试不依赖桌面会话 |
| 路径测试绑定本机 Xcode 版本 | 注入独立注册路径，避免依赖机器安装状态 |
| 测试假设 ditto 自动生成 provenance | 显式创建属性，再验证复制后保留 |
| 截图测试用 0.1 秒判断执行先后 | 改为断言 overlay 与 AX resolver 的事件顺序 |
| 菜单栏测试错认旧插入状态或错过移除窗口 | 等待本轮移除/插入；注入暂停点验证 selfHeal |
| 一次性资源测试依赖 50/70 毫秒调度窗口 | 注入等待，按任务完成顺序断言 |
| PiP 参数文件先出现后写完，被读成空内容 | 写临时文件后原子改名，保留参数精确断言 |
| 隐藏回归日志未上传，崩溃缺少证据 | 上传隐藏日志；失败输出末 50 行，限量收集崩溃栈 |
| 文件树含 main，但提交图未包含 main，push 被拒 | 正常合并并检查祖先关系，不强推；树等价才复用检查 |
| 检查点直接覆盖，异常时留下截断 JSON | 验证旧 JSON，写同目录临时文件后原子替换 |

发布规则：一个 Luna 执行者、持久检查点、同 SHA 门禁、脚本等待、一次最终验收。已发布 tag 不移动；文档后续更正单独提交。

发布验收：附件 SHA-256、应用签名、固定 DR、公证票据与 DMG 校验通过；未安装。本机 Gatekeeper assessment 已关闭，不能据此声称首开验收通过。iOS 修改尚未分发 TestFlight；黑屏/显示器实机与升级验收仍待完成。

## 2026-11-06：beta.99 复查修复

| 复查问题 / 根因 | 修复或澄清与防复发 | 验证入口 |
|---|---|---|
| AX 空结果提前清 pending 且取消 fallback；按键已消费但会话不显示 | pending 与 fallback 由同一生命周期状态机管理；仅最终可展示的非空 AX/cache snapshot resolve；fallback 用代次 token 拒绝旧回调 | `WindowSwitcherFirstPressTests`（旧分支 mutant 红、修复后绿） |
| BLE sampledAt 被误读成可靠的无线测量时间 | 注明它是 iOS 收到 RSSI callback 后写入的诊断墙钟；生产授权仍依赖 Mac 单调 TTL、当前 nonce、设备 ID 与 HMAC；配对密钥持有者仍可伪造 RSSI | `ReversePresenceSampleTests`、`ReversePresenceOperationTrackerTests`、`BLEReversePresenceTests` |
| 发布只等 Build，回归或 iOS CI 未成功也可能出包；合并后旧逻辑测试从移动 main ref 取样导致递归失败 | tag gate 逐项要求同 SHA、main push 的 Build、双 macOS Regression Gate、PilotNest 成功；逐轮扫描所有门禁，任一失败即阻断；历史 build-only 行为固定为带来源 SHA 的只读 shell fixture | `python3 Tests/Release/release-gate-tests.py` |
| 门禁索引可缩减测试/路径或增加豁免 | base 版本 guard 禁止删除规则/状态降级/缩小规则及全量 suite 覆盖/新豁免；索引变化升级全量；macOS 26 改为阻断门禁 | `python3 Tests/Python/test_regression_index_guard.py`；`Regression Gate` |

信任边界：仓库 checker 无法阻止有写权限者同时改 checker 与 workflow。当前 GitHub 主分支保护/Rulesets 未配置；需管理员另设 branch protection 与 CODEOWNERS 强制审查。本次只记录，不更改远端权限。BLE 处理是协议/威胁模型澄清，不代表新发现一条超时绕过漏洞。实机显示器与 BLE 验收待完成；本 PR 未发 beta。完整验证证据见关联 PR。

## 2026-11-16：截图状态、文件生命周期与捕获可靠性重构（beta 待发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| Quick Access 卡片先出现、文件还没写完就能复制/保存/拖拽；写入失败后卡片被移除且截图丢失 | `CaptureArtifactState` 状态机 + `QuickAccessOperationCoordinator` 门控；失败保留卡片、错误与重试；自动保存失败保留一份临时回退文件 | `ScreenshotReliabilityTests`、`QuickAccessTests` |
| 同一张图被 Quick Access、剪贴板、自动保存各自编码多次；工具栏复制绕过保存流程 | `handleCapturedImage` 统一入口 + `PostCaptureRouter` intent 路由；复制/保存/贴图共享同一 `CaptureArtifact`；`.copy` 改走 `.explicitCopy` | `ScreenshotReliabilityTests`、`ScreenCaptureTests` |
| 延迟粘贴丢失截图：剪贴板用懒加载 provider，但清理逻辑只看 `.fileURL` | `ClipboardArtifactLeaseManager` 按 `changeCount` 记录 lease，并支持命名 consumer；自动清理前查询 lease | `ScreenshotReliabilityTests`、`ScreenCaptureClipboardRegressionTests` |
| 「当前窗口截图」截到最大的非焦点窗口；目标显示器按尺寸相似猜测；窗口固定 2× 输出 | `CaptureWindowFocusResolver`（AXFocusedWindow → z-order 回退）、`CaptureDisplayResolver`（仅 DisplayID 精确匹配）、`pointPixelScale` 输出比例 | `ScreenshotReliabilityTests` |
| 跨屏截图缺少某个显示器时静默 `continue`，结果带透明空洞 | `CaptureCompositeValidator` 校验覆盖、裁剪与最终尺寸，失败整次中止 | `ScreenshotReliabilityTests`、`ScreenCaptureTests` |
| 截图 UI 可能被截进图里，而排除整个进程会连普通 MacPilot 窗口一起排除 | `CaptureChromeWindowRegistry` 按 window id 排除选区面板/Quick Access/HUD；`sharingType = .none` | `ScreenshotReliabilityTests`、`SnapzyCaptureTests` |
| 刷新截图的任务不归属会话：旧刷新完成后会恢复新会话面板、替换新会话冻结画面；取消后隐藏状态无人恢复 | 刷新任务绑定 sessionID + 递增 token；面板隐藏改为 `RefreshHideLedger` 引用计数，旧会话 token 无法解除新会话隐藏；会话结束释放全部 token | `RefreshHideLedgerTests`、`SnapzyPopupCaptureOrderingTests`、`ScreenshotPopupWindowProbeTests` |
| 窗口列表未就绪时单击/回车被吞掉；加载失败与“此处无窗口”都表现为什么都不发生 | 引入 loading/ready/failed 状态与对应提示；加载中暂存一次点击并在快照到达后重放，未命中或失败则从该点手动框选 | `WindowSelectionLoadingStateTests`、`ScreenshotReliabilityTests` |
| 定格后的尺寸徽标把点数当像素显示（混合 DPI 下错误） | `expectedOutputPixelSize` 复用真实裁剪的对齐与放大规则预测输出像素；实时气泡显示 pt，定格徽标显示 px | `CapturePixelSizeTests`、`ScreenshotReliabilityTests` |
| 选区提交后的裁剪/合成/圆角阴影仍在主线程执行，5K/跨屏截图会卡住选区与 Quick Access 动画 | 裁剪、合成与样式改为 detached + `CaptureImageWorkGate`（并发上限 2）；冻结会话传递快照值拷贝；编码同样经 gate 限流 | `CaptureImageWorkGateTests`、`ScreenshotReliabilityTests` |
| Quick Access 手动保存后历史里没有正式文件，删除后历史仍留失效路径；标注保存用 `try?` 吞掉写入失败 | `CaptureHistoryStore` 改为委托 `SmartCaptureHistoryStore`，提升时用 `previousPath` 重指向正式路径并发外部变更通知；删除同步移除历史；标注写入改为 staging → 解码校验 → 原子替换，失败保留原图并报错 | `CaptureHistoryServiceTests`、`ScreenshotReliabilityTests` |
| 全屏、当前窗口、滚动截图以 `.other` 调用处理入口，按模式配置永远不生效；设置页也没有任何按模式入口 | 四类入口改为携带真实 `CaptureMode`；`setPerModePostCaptureActions` 写入/删除模式键；设置页新增「按截图模式」卡片，缺省键=跟随全局，取消自定义即删除键 | `PostCaptureRoutingTests`、`ConfigurationSchemaContractTests`、`ConfigStoreTests` |
| 选区操作栏在标注时仍混排 OCR/贴图/更多，框选阶段则被工具按钮占满 | `AreaSelectionActionBar.applyStageVisibility()` 单点切换两阶段：框选=主要动作，标注=工具+完成/取消；完成按原定动作交付，取消丢弃会话 | `SnapzyCaptureTests` |
| 截图界面排除、写入前禁用操作、连续截图与剪贴板 lease 缺少可重复的自动化守护 | `CaptureChromeWindowRegistry` 接受可注入的 window number provider（生产仍读真实窗口）；新增产物状态门禁、20 连拍唯一文件、界面窗口按 session 排除、lease 生成器替换测试 | `CaptureArtifactStoreTests`、`RapidCaptureSequenceTests`、`QuickAccessOperationCoordinatorTests`、`ClipboardArtifactLeaseTests`、`CaptureChromeWindowRegistryTests` |
| 生产落盘绕过 `CaptureArtifactStore`：自动保存直接 `CGImageDestination` 写最终路径，标注覆盖只做临时文件+`replaceItemAt`，临时截图自写 PNG 且先删旧文件再移动，均无解码校验，编码失败可能留下半截文件 | `ScreenCaptureStorage.save`、`ScreenCaptureStorage.replace`（标注覆盖）与 `TempCaptureManager.writeScreenshot`（保留预约路径）统一委托 store；新增 `CaptureArtifactStore.write(to:)`（staging → 解码尺寸校验 → 原子提交，目标已存在时用 `replaceItemAt`），验证失败保留旧文件字节并清掉 staging；删除废弃的 `uniqueFileURL` | `CaptureArtifactStoreTests`、`ScreenCaptureTests` |

| 标注工具被收进「标注」入口再经下拉箭头选变体，常用工具要两次点击；撤销按钮用 `annotations.isEmpty` 判断，删掉最后一个标注后反而不能撤销；没有 Redo 按钮；完整编辑器没有可见 Copy & Close；普通截图复制先关窗后写剪贴板 | 工具区改为常驻独立按钮（分隔线只做视觉分组），属性区默认展开且切换工具不改折叠状态；`SmartAnnotationModel` 新增 `canUndo` 并由历史栈驱动按钮，删除/清空/改属性/移动缩放/文本提交全部入同一事务，连续拖动合并为一步；Inline 与完整编辑器接入 Cmd+Z / Cmd+Shift+Z；Inline Copy 留在会话、Copy & Close 复制成功才关闭；普通截图 Copy 经 `onCaptureReporting` 等剪贴板成功后才关闭选区；完整编辑器与 Quick Access 增加 Copy & Close，失败保留编辑内容 | `AnnotationInteractionParityTests`、`SnapzyCaptureTests`、`QuickAccessTests` |

状态：自动化测试已通过；混合 DPI、跨屏、AX 无权限、按模式配置的实机验收仍待完成。2026-11 标注交互纠偏后，旧的「操作栏阶段分层」契约已废止（旧规则保留在索引中仅供 append-only 校验，实际验收以新条目为准）；标注工具可见性、Undo/Redo、Copy 语义的人工验收见 `docs/engineering/REGRESSION_INDEX.json` 的追加条目。截图可靠性重构已随 `v1.2.2-beta.103` 发布；本轮测试补强随后续 Beta 发布。


## 2026-11-16：标注交互对齐复查补强（beta 待发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 填充矩形按钮首次点击退化成普通矩形：`AreaSelectionAnnotationTool` 没有 `filledRectangle`，工具栏桥接把两种工具合并；水印在 Inline 完全没有入口 | 增加 `.filledRectangle` / `.watermark` 桥接，首次点击以精确工具开始会话；Inline 工具区补齐水印按钮与 `F` / `W` 字母键；文字/水印/计数属性区增加透明度 | `AnnotationInteractionParityTests`、`SnapzyCaptureTests` |
| 撤销属性修改后画布恢复了，但属性栏和下一笔仍用被撤销的颜色：撤销 `Document` 没有包含 `stylesByTool` | `Document` 纳入 `stylesByTool`；`apply` 同时恢复逐工具默认值，撤销后属性栏、工具默认样式与恢复后的对象一致 | `AnnotationInteractionParityTests` |
| 完整编辑器 Cmd+Z 在文本框聚焦时仍会撤销整张图；连续滑块拖动跨多次释放仍合并成一步 | SwiftUI 快捷键在 `inlineTextFocused` 时置空，让位原生文本撤销；`Slider.onEditingChanged` 在释放时结束样式事务，离散色板/线型/填充每次点击各自成步 | `AnnotationInteractionParityTests` |
| Quick Access 标注保存仍自写 staging/PNG，绕过 `CaptureArtifactStore` | `writeAnnotatedImage` 改为 `CaptureArtifactStore.write(to:)`，统一 staging、解码校验与原子替换；失败保留原文件 | `ScreenshotReliabilityTests`、`CaptureArtifactStoreTests` |
| 复制测试直接清空系统剪贴板；复制失败路径无法验证 | `ScreenCaptureModel` / `SnapzyAreaSelectionController` / `QuickAccessManager` 可注入 pasteboard；新增成功与失败路径测试，成功时验证 pasteboard 实际含 PNG，失败时保留 HUD/会话与编辑内容 | `AnnotationInteractionParityTests` |

状态：自动化测试通过；填充矩形/水印的实际鼠标绘制、完整编辑器文本焦点 Cmd+Z、多屏工具栏可达性仍需实机验收。

## 2026-11-17：完整编辑器底栏、真实窗口按键与实机验收补强（beta 待发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 完整编辑器把分享/Pin/删除/取消/复制并关闭/完成全部挤在顶部工具行，与 Snapzy 的底部 Action Rail 不一致；旧 HUD 与贴图编辑器也没有分享/删除入口 | standalone 编辑器新增固定底栏：分享（经 `TempCaptureManager`/`CaptureArtifactStore` 生成稳定文件）、Pin（宿主有 pin 目标时）、删除（宿主有可删除源时）、取消、Copy & Close、完成；工具/属性/历史留在顶栏。QA 编辑器、旧 HUD、区域标注窗口都接入对应回调 | `AnnotationInteractionParityTests`、`05-inline-toolbar.png`、实机记录 |
| 完整编辑器的 Cmd+Z 只靠 SwiftUI `keyboardShortcut`，真实按键路径与文本焦点没有被窗口级验证 | 新增 `SmartAnnotationWindow.performKeyEquivalent`：Cmd+Z/Cmd+Shift+Z/Cmd+Shift+C/工具字母键统一进模型，`NSTextView` 为第一响应者时让位；测试用真实 `NSEvent` 驱动窗口 | `AnnotationInteractionParityTests.fullEditorRoutesRealKeyEventsThroughTheWindow` |
| §6.4 缺延迟粘贴与 Quick Access Copy & Close 一致性验证 | 新增 1.2 秒延迟读取懒加载剪贴板 provider 的测试；QA 编辑器 Copy & Close 抽出 `copyAndCloseAnnotatedItem`，测试同时校验剪贴板、源文件解码尺寸与缩略图 | `AnnotationInteractionParityTests` |
| 旧 Quick Access HUD 的 Copy & Close 没有直接测试 | HUD 的标注模型与 Copy & Close 动作加 DEBUG seam，测试验证复制成功、保存回调收到标注图、编辑器退出 | `AnnotationInteractionParityTests` |
| 实机验收只有清单，没有可重复执行的真实 UI 记录 | 新增 DEBUG `--acceptance-annotation` 模式：跳过 `MacPilotAppServices`（不碰全局快捷键/配置/屏幕采集/TCC），启动真实 AppKit 进程，驱动全编辑器/Inline 工具条并写出截图+`acceptance-record.md`。锁屏会话无法投递鼠标事件时标记为「阻塞」，不冒充通过 | `docs/engineering/acceptance/screenshot-annotation-parity-2026-11-16.md` |
| 完整编辑器可被缩到固定控件以下；区域选区 Copy 只有模型级测试，多显示器/小窗口只有人工清单 | 完整编辑器根视图设置 720×420 内容下限（窗口 `minSize` 720×452），工具面板在内部横向滚动；新增真实 `finishSnapzySelectionAction` 裁剪→剪贴板→关闭测试；验收 App 追加 1024×768/1920×1080 工具栏可达、最小窗口、区域选区 80×50 Copy 检查 | `AnnotationInteractionParityTests`、验收记录 `07-area-selection-copy.png` |

状态：自动化测试与可执行项通过；本次验收会话处于锁屏状态，真实鼠标绘制/窗口激活被标记为阻塞，解锁后重新运行 `--acceptance-annotation` 可补齐。

## 2026-11-17：登录启动只显示菜单栏图标（beta 待发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 两个入口都开启时，开机自启仍出现 Dock 图标：登录启动时 SwiftUI 自己建出主窗口并短暂成为 key/main，`didBecomeMain` 把 `mainWindowVisibilityChanged(true)` 喂给 presence，策略从 `.accessory` 切成 `.regular`；随后 `hideRegularWindows` 只是 `orderOut`，不触发 `willClose`，于是 Dock 图标留在整个会话里 | 新增 `AppPresencePolicy.showsDockIcon(..., isDockIconDeferred:)` 与 `AppPresenceController.mainWindowRequestedByUser()`：登录启动期间（`defersDockIcon = AppLaunchContext.wasLaunchedAtLogin`）Dock 图标推迟，窗口自己出现不算用户请求；只有 `MainWindowOpener.requestOpen` 经 `onUserRequest` 通告真实请求（菜单栏、Dock 点击、深链、Finder 重开）后才解除，之后照常跟随窗口。Dock-only 配置忽略推迟，避免开机后无路可回。不在 `orderOut` 里隐藏 Dock 图标 | `AppPresenceTests`、`MainWindowOpenerTests`、`AppLifecycleTests` |

状态：自动化测试通过；真实登录启动（重启/注销后 SMAppService 拉起）的外观验收仍待实机确认。

## 2026-11-17：截图工具栏功能回归与视觉整理（beta 待发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 用户从 beta.102 升级后找不到截图上传：上传仍存在，但上一轮重构把它只留在「更多」菜单，Action Rail 没有直接入口 | 上传恢复为截图操作栏的直接按钮（`icloud.and.arrow.up`），继续使用原有 `ImageHostingUploadCoordinator`/Keychain/图床设置；「更多」菜单移除重复项。贴图右键上传保持不变 | `AnnotationInteractionParityTests.uploadIsADirectActionOnTheRailAgain` |
| 完整编辑器的工具面板被颜色/线宽等属性控件挤到只剩一个可见图标，用户误以为大量工具被删 | standalone 完整编辑器拆为独立的两行：工具行（14 个工具 + 撤销/重做/清空）与属性行（颜色/线宽/透明度/填充/线型）；工具行获得完整宽度，所有工具可见，属性不再压缩工具 | 验收 App `01-full-editor-bottom-bar.png`、AX 工具树、`toolbarUsesTheSharedCardMetrics` |
| 截图工具栏边距、圆角和图标风格不统一 | `CaptureChromeStyle` 统一为 30pt 圆角方形 chip（9pt 圆角）、10pt 卡内边距、7pt 行距、6pt 项距、18pt 分隔线；文字/计数/水印/聚光灯图标改为 `character.textbox`/`list.number`/`seal`/`viewfinder`；Copy & Close 使用合成的“双文档 + 勾选”图标 | `toolbarUsesTheSharedCardMetrics`、`SnapzyCaptureTests`、`05-inline-toolbar.png` |
| 贴图钉住、上传仍要展开菜单/找不到；用户要求放到“截图的右侧竖着列”，而不是工具栏右侧放一圈 | 工具/属性留在截图下方的横栏；OCR/贴图/上传/保存/复制/更多/关闭移入截图右侧常驻的竖向动作栏，标注会话只追加复制并关闭/完成；`AreaSelectionRailLayout` 负责右侧优先、左侧/内侧兜底，`AreaSelectionBarLayout` 避让动作栏，两者不重叠 | `pinAndUploadLiveOnThePersistentSideRail`、`postSelectionHudInstallsTheToolDeckAndSideActionColumn`、`05-inline-toolbar.png` |
| 标注文字输入白底白字看不清；水印按钮与文字按钮输入框完全相同，用户不知道区别 | 文字工具使用白底黑字浅色胶囊，水印工具使用黑底白字深色胶囊，placeholder 分别为“文字”/“添加水印”；水印提交后是半透明白字，文字提交后也只有字形、不再绘制任何背景底板。文字/水印样式通过 `textEntryUsesDarkCapsule` 与渲染像素测试钉住 | `watermarkTextEntryLooksDifferentFromTextEntry`、`smartAnnotationTextIsBareGlyphsWithoutABackgroundPlate`、实机 `10-text-entry.png`/`11-watermark-entry.png` |

功能对照结论：以 `v1.2.2-beta.102` 为基线，`AreaSelectionAction`、`AppText` 键集、Quick Access/贴图上传菜单均没有功能删除；上传只是入口层级变化，已恢复为直接按钮。

## 2026-11-19：新增看图（未发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 独立看图应用的进程级资源和启动入口不能直接用于常驻 MacPilot | 首页默认关闭；Runtime 空闲无解码资源；窗口共享按需 Session，关闭时取消并丢弃过期结果；Finder 等配置加载，文件不进入截图深链 | `ImageViewerLifecycleTests`、`ImageViewerFileRouterTests`、`ImageViewerConfigurationTests` |

真实 Finder 打开、升级降级、打印、混合 DPI 与性能验收，见 [看图验收记录](acceptance/image-viewer.md)。

## 2026-11-19：并发测试中的端口信号与远程空闲截止时间（未发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 普通全量测试下模拟 SIGKILL 没有发出，或远程 hello 尚未进接收路径就超时：前者夹具用扫描次数模拟进程是否存在，后者用 3 秒真实墙钟约束 MainActor 和本地 TCP | 端口用例在确认前主动插入扫描且夹具只随模拟信号改变；远程用例等待真实服务端响应，用受控时钟分别跨越旧、新截止时间，保留生产默认超时与检查间隔；不加豁免 | `LocalPortsModelTests.forceKillConfirmationSendsSigkill`、`RemoteConnectionIdleWatchdogTests.inboundTrafficKeepsTheConnection` |

对照：看图之前的 `9b18182` 全套复现端口失败，远程用例当次通过。修复后两项在专项与并发全套中均通过；选择器安全门禁通过（无豁免），普通全套仍有四项已登记时序失败，不把该次全量结果记作通过。

## Finder 打开图片却只显示设置（未发布，待实机验收）

关闭看图时外部请求走启用提示、SwiftUI 冷启动自动显示设置、扩展将图片标成目录 → 显式打开只建临时文档运行时，冷启动抑制设置的自动出现，扩展一次提交所选文件的真实 URL → `RightClickOpenWithTests`、`ImageViewerFileRouterTests`、`ImageViewerLifecycleTests`、`MainWindowOpenerTests`。

## 看图窗口旁仍出现设置（未发布，待实机验收）

上一版靠一次启动快照及一次隐藏，队列排空后至文档显示前也未区分 reopen → 只有显式设置请求才解除设置窗口抑制，文件交付完成前及图片窗口可见时拦住隐式设置入口 → `ImageViewerFileRouterTests`、`MainWindowOpenerTests`（`img-004-settings-explicit-open`）。

## 看图设置：格式关联替代最近打开（未发布，待实机验收）

移除最近文件状态；格式关联只读系统当前结果，显式选择后仅修改所选具体类型并回读确认，不改变注册等级、其他格式或首页开关 → `ImageViewerAssociationTests`（`img-005-format-associations`）。

2026-12-27 批量关联（待实机验收）：逐个选应用操作重复 → 勾选后显式设为 MacPilot，按格式串行回读，已关联项跳过，取消后停止后续请求 → `ImageViewerAssociationTests`（`img-005`）。

## 2026-11-19：Beta 118 门禁的关联 URL 尾斜杠（未发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| macOS 15 的 `URL(filePath:directoryHint:.isDirectory)` 保留 `/Preview.app/`，生产规范化得到无尾斜杠 URL，三个关联用例把测试夹具与模型结果直接比较而失败；macOS 26 与本地未复现 | 夹具先走与 `ImageViewerAssociations.canonicalURL` 相同的 `standardizedFileURL.resolvingSymlinksInPath()` 再比较；不改生产关联逻辑，不加豁免 | `ImageViewerAssociationTests` |

对照：`v1.2.2-beta.118` 的 Regression Gate（macos-15）失败 13 个断言，`dist` 跳过、未发布；修复随下一个 Beta 重新走全部门禁。

## 2026-11-20：看图空白和设置、Dock 一起弹出（待 Finder 实机验收）

设置首次打开后一直允许隐式显示，画布也没直接收到解码帧变化 → 关闭设置即收回窗口显示许可，只有实际设置窗口驱动 Dock；画布随解码帧和变换重绘 → `MainWindowOpenerTests.closingSettingsRevokesPermissionForTheNextAutomaticPresentation`、`ImageViewerWindowTests.decodedPhotoAndRotationInvalidateTheNativeCanvas`。

## 2026-11-25：截图标注工具栏悬停名称、拖动与文字输入框（待实机验收）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 截图选区工具栏只有图标；AppKit 原生 `toolTip` 依赖系统提示计时器，非激活的选区面板不保证弹出，用户无法确认每个图标做什么 | 工具/动作 chip 与拖动 grip 增加自己的 hover tracking area，由工具栏在选区窗口内绘制标题气泡（无需系统 tooltip 计时器）；`toolTip` 与 accessibility label 仍保留 | `SnapzyCaptureTests.hoveringAToolbarChipNamesItWithoutTheSystemTooltipTimer` |
| 工具栏左侧的「拖动工具栏」只是一张 `NSImageView`，没有任何拖动实现；工具栏落到选区内部时无法移开，挡住要标注的区域 | 新增专用拖动 grip：`mouseDown/Dragged` 按窗口坐标增量移动工具卡；`AreaSelectionOverlayView` 把用户偏移保存为相对自动锚点的 `actionBarDragOffset`，并在每次 `layout()`/属性行伸缩后重新套用、限制在屏幕内，避免拖动后自动弹回 | `SnapzyCaptureTests.toolbarDragHandleMovesTheDeckAndRelayoutKeepsTheUsersPlacement` |
| 文字输入框画在点击点上方（`anchor.y - fieldHeight`），提交后的字形从点击点向下画，输入态与最终位置上下差一整行；空框固定 28pt 高，输入后又按 12/6pt padding 放大，和字形范围不一致；文字不能缩放 | 输入框改为与最终字形相同的 top-leading 锚点；非空时宽高按真实字体度量（无 28pt 地板），字体按截图宽度/显示缩放和 `SmartAnnotationRenderer` 使用同一公式；右下角新增缩放把手，拖动时按比例改 `textScale`，提交的样式随标注进入 Undo/Redo，导出的字号同步变化 | `SnapzyCaptureTests.textEntryFieldUsesTheExactGlyphBoundsAfterTyping`、`typedTextAndFinalGlyphsShareTheSameTopLeadingAnchor`、`inlineTextFontMatchesTheRenderedImageAtAnyDisplayScale`、`draggingTheTextFieldHandleScalesTheTextWithItsBox`；`AnnotationInteractionParityTests.aResizedTextEntryKeepsItsScaleThroughUndoAndRedo` |

状态：自动化测试通过；非激活面板上的悬停气泡、真实鼠标拖动、文字输入/缩放与导出像素一致性仍需实机验收。

## 2026-11-25：截图标注工具栏层级与 hover 标题省略号（beta 124 待发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 工具栏拖进截图选区后拖不动：内嵌标注画布最后 `addSubview`，AppKit 命中测试按 subview 顺序而不看 layer `zPosition`，鼠标落在画布而不是拖动 grip | `showEmbeddedAnnotationEditor` 与 `attachAnnotationSession` 安装画布后重新把动作栏、工具卡抬到 subview 最前；layer z 只负责绘制层级，命中测试必须单独保证。工具卡拖进选区后仍能接收拖动 | `SnapzyCaptureTests.deckInsideSelectionStaysAboveTheInlineCanvasForHitTesting` |
| 悬停名称大多数显示成“……”。气泡用 `NSTextField.intrinsicContentSize` 算宽度，但那只是裸字形宽，不包含 `NSTextFieldCell` 的内边距；标签帧比实际文本窄 3–4pt，被截断 | 气泡宽度改用 `sizeThatFits`（含 cell 内边距）并多留 2pt；标签帧必须不小于实测文本宽度，禁止把中文工具名截成省略号 | `SnapzyCaptureTests.hoveringAToolbarChipNamesItWithoutTheSystemTooltipTimer` |

状态：自动化测试通过；工具栏在真实选区内拖动与悬停气泡外观仍需实机验收。

## 2026-11-25：水印工具与文字工具几乎相同（beta 125 待发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| 用户认为【文字】和【水印】没有区别。根因：`SmartAnnotation.watermark` 只存一个文字插入点，渲染器也调用同一套 `drawText`；默认只是白字、透明度 0.76，既没有区域、旋转，也没有低透明度，实际就是第二个文字工具 | 水印改为区域标注 `.watermark(String, CGRect)`：默认区域为画布 42%×18%，以点击点为中心并夹在画布内；默认白字、22% 透明度、居中 -24° 倾斜、带轻微阴影；输入态显示虚线区域框、输入框放在区域中心，提交后文字在区域内居中倾斜；区域可像其他盒状标注一样移动/缩放，预览与 `SmartAnnotationRenderer` 使用同一几何 | `AnnotationInteractionParityTests.watermarkTextEntryLooksDifferentFromTextEntry`、`watermarkUsesARegionAndDefaultTextUsesAPoint`；`ScreenCaptureTests.watermarkRendersAFaintCenteredRegionMark`；实机 `11-watermark-entry.png` 的虚线区域 |

状态：自动化测试与真实 AppKit 输入态验收通过；最终导出的水印观感仍需实机截图确认。

## 2026-11-25：Beta 125 发布在 DMG 阶段磁盘耗尽（待 beta 126 发布）

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| `v1.2.2-beta.125` 的 `dist` 连续两次在 `hdiutil create` 报 `No space left on device`，发布未生成；流水线先做了 arm64、x86_64 和 universal 三次构建，`.build`/`build` 留下多 GB 缓存，DMG 还要复制整个 app 并创建临时读写镜像 | `release-common.yml` 在 universal `distribute-app.sh` 完成、app 与 ZIP 已定稿后，先打印磁盘余量并删除 `.build`、`build`、`DerivedData`，再执行 `build-dmg.sh`；清理只针对可重建缓存，不触碰 app、ZIP、签名或公证产物。已推送的 `beta.125` tag 保持不动，修复用新 beta tag 发布 | `SigningRequirementTests`、`python3 Tests/Release/stapler-retry-tests.py`，以及下一次 `dist` 的 DMG 生成与 Release 资产核验 |

状态：修复已进入新 beta；上一失败 tag 不移动，不作为已发布版本。

## 2026-12-03：快速搜索漏掉访达可见的文件

| 现象 / 根因 | 修复与不变量 | 回归入口 |
|---|---|---|
| iCloud 云盘文件在访达可见但 MacPilot 无权访问，原面板将局部结果当成整个搜索结果；另在 macOS 27.2.1 上 `IndexedLocalComputerScope` 漏掉已索引的文件 | 搜索面板说明受保护的位置可能缺席，允许用当前关键词直接在访达继续；系统调用失败保留输入。「整台 Mac」使用 `LocalComputerScope`，仍由 Spotlight 返回结果 | `QuickSearchActionTests`、`QuickSearchSpotlightPlanTests`；访达跳转和签名版 iCloud 权限场景待实机验收 |
