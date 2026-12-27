# 截图三阶段回归清单

审查基线为 `71c73db`。A01–A30、B01–B18 对应 2026-12-27 的截图审查。这里列出验收条件，未勾选的真机检查不代表已经通过。

## 第一阶段　保护原件与导出版本

| 问题 | 验收条件 | 自动化入口 |
| --- | --- | --- |
| A01、A02、A08、A16 | 手动图与定时图同目录过期，只有可确认归属的定时文件可清理。关开截图或保存卡片后，剪贴板仍可粘贴之前复制的版本。 | `ScreenCaptureTests`、`ScreenCaptureStorageReliabilityTests`、`QuickAccessTempCleanupLeaseTests`、`QuickAccessSaveClipboardTests` |
| A14、A15 | 同名并发请求成功数与不同文件数一致。截断的图片不能通过校验，失败不留半张图。 | `CaptureArtifactStoreTests` |
| A09、A12 | 编辑写回失败保留草稿。复制并关闭保留正式原件，临时卡片仍可保存编辑结果。已保存图片可另存副本或更新原图，编辑期间发生替换必须阻止写回。遮挡过的图只能拖出编辑版，导出失败没有原件回退。 | `QuickAccessAnnotationTransactionTests`、`QuickAccessPinDragExportTests` |
| B14、B15 | 临时离线不丢记录。移除记录不删除文件。移动原件需确认，遇到替换、链接、目录或权限失败均保留记录。 | `ScreenCaptureClipboardRegressionTests`、`ScreenCaptureStorageReliabilityTests` |
| A10、A26、A28、B18 | 点选窗口只获取目标窗口。跨屏刷新缺任一屏时保留上一轮，预览与输出同步。截全屏和长图时排除截图工具自身。 | `SnapzyCaptureTests`、`CaptureChromeWindowRegistryTests`、`ScrollingCaptureTests` |

## 第二阶段　让每个动作有明确结果

| 问题 | 验收条件 | 自动化入口 |
| --- | --- | --- |
| A03、A04、A06、A07、A11 | 复制、保存和上传失败后有原因、有重试入口。成功只结束当前任务，旧回调不影响下一次。卡片或贴图恢复悬停。 | `SnapzyCaptureTests`、`AnnotationInteractionParityTests`、`QuickAccessTests` |
| B01、B02、B03、B04、B08 | 单开标注能得到编辑器。回车在普通选区、标注、长图分别执行复制、完成、开始拼接。卡片遵循截图保存位置，光标及多屏开关标明适用范围。 | `PostCaptureRoutingTests`、`ScreenCaptureTests`、`SnapzyCaptureTests`、`QuickAccessSaveClipboardTests` |
| A17、B05、B06、B07、B10 | 尚未结束的文字与水印进入成品，输入时不抢编辑快捷键。取色、OCR、链接实际写入成功才提示已复制。复制新内容后旧任务不得覆盖它。 | `ScreenCaptureClipboardRegressionTests`、`SnapzyCaptureTests`、`AnnotationInteractionParityTests`、`ImageHostingTests` |
| B09、B11、B12、B13 | 关闭快捷键不关闭已有编辑。语言跟随应用，无上次选区与无权限的提示不同。补选定时目录后启动，改间隔不加拍。 | `ScreenCaptureTests`、`QuickAccessCopyAndLanguageTests`、`SnapzyCaptureTests` |

## 第三阶段　改善编辑和响应

| 问题 | 验收条件 | 自动化入口 |
| --- | --- | --- |
| A05、A25、A27、A29、A30 | 同点数不同倍率按显示器身份取像素尺寸。首击等待窗口列表时保留原坐标。首帧到达更新尺寸，圆角与阴影无黑底。 | `SnapzyCaptureTests`、`CaptureDisplayResolverTests`、`CapturePixelSizeTests` |
| A18–A24、B16 | 已有标注可修改，裁剪可返回。绘制参数、缩放手柄、透明度、撤销步长和可用属性一致。窄卡片也能操作全部工具。 | `AnnotationInteractionParityTests`、`RecentRegressionTests` |
| A13、B17 | 大图工作限制并发，逐屏释放帧。多贴图仅目标响应 Esc，复制音效只随成功动作触发。 | `CaptureImageWorkGateTests`、`ScreenCaptureTests`、`QuickAccessPinPerformanceTests` |

## 本机测量

2026-12-27 在隔离目录运行截图专项测试，29 个套件共 466 个测试通过。另在 Swift 调试构建中用同一个临时探针把已生成的 5120 × 2880 合成图交给定时保存流程，连续保存四次 PNG。探针用 5 毫秒的主线程定时任务观测调度间隔，用进程资源统计记录峰值内存。下表按执行顺序列出四次测量值。

| 测量项 | 审查基线 `71c73db` | 修复后 |
| --- | --- | --- |
| 主线程任务最长间隔（毫秒） | 71、70、69、69 | 7、7、7、7 |
| 保存总耗时（毫秒） | 71、63、63、63 | 115、103、104、104 |
| 测试进程峰值内存（MiB） | 183、184、184、184 | 242、242、242、242 |

后台编码期间主线程能继续处理事件。保留完整解码和文件结构校验后，单张保存耗时和峰值内存有所增加。这个测量只覆盖合成图的保存阶段，不含屏幕取帧、窗口绘制和真实多屏负载。

## 防回归依据

1. 问题来自文件归属混用、异步完成早于实际交付、选区与编辑器使用了不同版本的图像或按键状态。
2. 复查 `shot-001` 至 `shot-005`、资源、窗口和配置兼容规则，保留显式保存、剪贴板租约、冻结会话、工具常驻和旧配置键约定。
3. 旧测试以单次成功为主，容易漏掉异步返回前的下一次复制、离线重连、首次失败再成功及编辑后的二次导出。
4. 影响选区、定时保存、卡片、贴图、标注、图床，以及共用历史的录屏和 GIF。升级与降级均需能读旧配置。
5. 用 `python3 Scripts/regression-plan.py --mode local` 复核选择范围，执行 `bash Scripts/run-regressions.sh --force-full`。发布前执行仓库的 macOS 预检。
6. 新增用例以合成图、临时目录、独立粘贴板和模拟网络注入失败，不能写入真实图床或删除用户原件。
7. 以下系统交互另做实机验收，不以单元测试结论替代。

## 隔离桌面和真机

- [ ] 在 macOS 14 和当前系统分别验证首次授权、拒绝、设置返回、权限撤回及恢复。测试登录启动和截图快捷键注册，暂停注册后继续操作卡片。
- [ ] 一块 1× 一块 2×，覆盖左右、上下排列和同逻辑分辨率。窗口被遮住一半时只取目标。框选后刷新、断屏、重连，核对 PNG 和尺寸提示。
- [ ] 选中长页面，分别尝试自动滚动、手动滚动、暂停、无新增内容、停止和取消。检查拼接接缝、光标和工具栏残影。
- [ ] 用中文输入法组词，候选未收起时按回车、撤销和复制。在浅色及深色外观下检查文字、水印、裁剪、聚光灯与遮挡的成品。
- [ ] 5K 连拍并打开多张卡片，故意让导出目录只读，恢复后重试。把遮挡后的贴图拖到另一应用，核对拖出内容、悬停、音效和 Esc 目标。
- [ ] 用无敏感信息的样图检查上传预览、取消和失败重试。只有获授权后才在测试仓库验证真实上传，传输中复制新文字后手动取回链接。
- [ ] 在旧版配置副本上升级、回退。挂载及卸载存储卷，核对历史重新定位、旧记录保护和废纸篓恢复。不得拿真实截图做破坏性测试。
