import AppKit
import ApplicationServices
import Combine
import Darwin
import OSLog
import MacPilotRemoteTransport
import MacPilotDualLink
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

extension Notification.Name {
    static let macPilotDeepLink = Notification.Name("MacPilot.deepLink")
    static let macPilotShowMainWindow = Notification.Name("MacPilot.showMainWindow")
}

/// Lets the eagerly created opener reach the model that only exists after
/// AppKit finishes launching.
@MainActor
private final class MainWindowContentBox {
    weak var model: MacPilotModel?
    weak var delegate: AppDelegate?

    func useDelegate(_ delegate: AppDelegate) {
        self.delegate = delegate
    }
}

/// The process owns the session, independently of the settings window.
@MainActor
final class OnDemandFeatureSession<Session: AnyObject> {
    private let make: () -> Session
    private let stop: (Session) -> Void
    private var current: Session?
    private var enabled = false
    private var terminated = false

    init(make: @escaping () -> Session, stop: @escaping (Session) -> Void) {
        self.make = make
        self.stop = stop
    }

    func setEnabled(_ enabled: Bool) {
        guard !terminated else { return }
        self.enabled = enabled
        if !enabled { releaseSession() }
    }

    func session() -> Session? {
        guard enabled, !terminated else { return nil }
        if let current { return current }
        let session = make()
        current = session
        return session
    }

    func shutdown() {
        guard !terminated else { return }
        terminated = true
        enabled = false
        releaseSession()
    }

    private func releaseSession() {
        guard let session = current else { return }
        current = nil
        stop(session)
    }
}

@main
enum MacPilotEntryPoint {
    @MainActor
    static func main() {
        if DualLinkWatchdog.runIfRequested() { return }
        MacPilotApp.main()
    }
}

struct MacPilotApp: App {
    @StateObject private var startup: AppLaunchBootstrap<MacPilotAppServices>
    @StateObject private var mainWindowOpener: MainWindowOpener
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let contentBox: MainWindowContentBox

    init() {
        // Capture login-launch facts while the original parent still exists.
        _ = AppLaunchContext.wasLaunchedAtLogin
        let isAcceptanceRun: Bool = {
            #if DEBUG
            MacPilotAcceptanceRunner.isRequested
            #else
            false
            #endif
        }()
        // The opener touches no privacy permission, so it exists from the
        // first moment a reopen/deep link can request the window. Only the
        // models behind `AppLaunchBootstrap` wait for AppKit launch.
        let contentBox = MainWindowContentBox()
        self.contentBox = contentBox
        let opener = MainWindowOpener(
            loadContent: { contentBox.model?.loadMainWindowContent() },
            activate: { NSApp.activate() },
            requiresExplicitOpen: !isAcceptanceRun
        )
        _mainWindowOpener = StateObject(wrappedValue: opener)
        _startup = StateObject(wrappedValue: AppLaunchBootstrap(
            startsAutomatically: !isAcceptanceRun
        ) {
            MacPilotAppServices(opener: opener, contentBox: contentBox)
        })
    }

    var body: some Scene {
        let _ = contentBox.useDelegate(appDelegate)
        Window("MacPilot", id: "main") {
            Group {
                if let services = startup.value {
                    MainWindowRoot(opener: services.opener).environmentObject(services.model)
                } else {
                    Color.clear.frame(minWidth: 900, minHeight: 620)
                }
            }
            .background(MainWindowAttachment(opener: mainWindowOpener))
        }
        .windowToolbarStyle(.unified(showsTitle: false))
        // File URLs belong to the application delegate. Settings is opened by
        // the opener, including when an explicit deep link requests it.
        .handlesExternalEvents(matching: [])
        .commands { MainWindowSceneCommands(startup: startup, opener: mainWindowOpener) }

        MenuBarExtra(isInserted: Binding(
            get: {
                guard let menuBar = startup.value?.menuBar else { return false }
                return !menuBar.usesNativeMenu && menuBar.isInserted
            },
            set: {
                guard let menuBar = startup.value?.menuBar, !menuBar.usesNativeMenu else { return }
                menuBar.isInserted = $0
            }
        )) {
            if let services = startup.value {
                MenuBarView.mainMenu(model: services.model, context: services.menuBar,
                    showMainWindow: { services.opener.requestOpen() })
                    .environmentObject(services.model)
            }
        } label: {
            if let services = startup.value {
                MenuBarView.iconLabel(model: services.model, context: services.menuBar)
                    .environmentObject(services.model)
            }
        }
        .menuBarExtraStyle(.menu)
    }
}

/// Process-owned services, created only after AppKit finishes launching.
/// In particular, the window notification receiver is never a lazy StateObject
/// whose construction depends on the very window it is supposed to open.
@MainActor
final class MacPilotAppServices: ObservableObject {
    let model: MacPilotModel
    let menuBar: MenuBarDisplayController
    let presence: AppPresenceController
    let opener: MainWindowOpener
    private var changes = Set<AnyCancellable>()

    fileprivate init(opener: MainWindowOpener, contentBox: MainWindowContentBox) {
        let delegate = contentBox.delegate ?? NSApp.delegate as? AppDelegate
        let model = MacPilotModel(
            showsMainWindowAtLaunch: opener.hasExplicitOpenRequest,
            mainWindowOpener: opener,
            windowSwitcher: WindowSwitcherModel(hotKeys: WindowSwitcherHotKeys())
        )
        contentBox.model = model
        delegate?.confirmQuit = { [weak model] in
            AppTermination.confirmQuit(language: model?.language ?? .system)
        }
        // The model's deep-link observer exists now; hand it the URLs that
        // arrived during launch before anything else can miss them.
        if let delegate {
            let urls = delegate.takePendingDeepLinks()
            if !urls.isEmpty, !AppLaunchContext.wasLaunchedAtLogin,
               !delegate.imageViewerFileRouter.hasOutstandingDocuments, !opener.hasExplicitOpenRequest {
                opener.requestOpen()
            }
            for url in urls {
                NotificationCenter.default.post(name: .macPilotDeepLink, object: url)
            }
        }
        let controller: MenuBarDisplayController
        if #available(macOS 14.4, *) {
            controller = MenuBarDisplayController(menuFactory: { [weak model] context in
                guard let model else { return NSMenu() }
                model.windowSwitcher.refreshSecureInputState()
                // Sample once per popup. The displayed AppKit tree stays fixed
                // while tracking; the next popup gets fresh monitor rows.
                if model.isFeatureEnabled(.memoryMonitor) { _ = MemoryMonitorModel.menuSnapshot() }
                if model.isFeatureEnabled(.cpuMonitor) { _ = CPUMonitorModel.menuSnapshot() }
                if model.isFeatureEnabled(.localPorts) {
                    model.localPorts.refreshForMenu(allowsRefresh: true)
                }
                return MenuBarMenuSession.hostingSource(MenuBarView.mainMenu(model: model, context: context,
                    showMainWindow: {
                        opener.requestOpen()
                    }).environmentObject(model))
            }, iconSource: { [weak model] telemetry in
                MenuBarCoffeeIcon(awake: model?.awake.isKeepingAwake == true,
                                  needsAttention: model?.homeAttentionIssues.isEmpty == false,
                                  telemetry: telemetry)
            })
        } else {
            controller = MenuBarDisplayController()
            MonitorMenuActivity.shared.setLegacyRootMatcher { [weak model] menu in
                guard let model else { return false }
                let titles = Set(menu.items.map(\.title))
                return ["settings", "quitApp", "turnOffScreenNow"].allSatisfy {
                    titles.contains(model.t($0))
                }
            }
        }
        controller.observeIconChanges(model.objectWillChange.eraseToAnyPublisher())
        controller.observeIconChanges(model.awake.objectWillChange.eraseToAnyPublisher())
        controller.observeIconChanges(
            model.windowSwitcher.$isSecureInputActive
                .combineLatest(model.windowSwitcher.$shortcutRegistration)
                .map { active, registration in active && !registration.registered.contains(.forward) }
                .removeDuplicates()
                .map { _ in () }
                .eraseToAnyPublisher()
        )
        controller.startWatchdog()
        // Apply both switches from the moment the app finishes launching. The
        // Dock icon also has to follow the main window, so a fresh launch with
        // no window open shows the menu-bar icon only. A login launch gets an
        // extra rule: the window SwiftUI builds for itself is not the user
        // asking for it, so the Dock icon stays away until they do.
        let presence = AppPresenceController(
            settings: model.appPresence,
            isLaunched: true,
            defersDockIcon: AppLaunchContext.wasLaunchedAtLogin
        )
        presence.attachMenuBarIcon { [weak controller] shows in controller?.setEnabled(shows) }
        model.connectPresence(presence)
        // The only signal that the user wants the window: the opener answers a
        // menu-bar click, a Dock click, a deep link or a Finder reopen.
        opener.onUserRequest = { [weak presence] in presence?.mainWindowRequestedByUser() }
        self.model = model
        self.menuBar = controller
        self.presence = presence
        self.opener = opener
        model.objectWillChange.merge(with: controller.objectWillChange, model.imageViewer.objectWillChange)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &changes)
        if let delegate {
            delegate.imageViewerFileRouter.attach(schedule: { DispatchQueue.main.async(execute: $0) }) { [weak model] urls in
                model?.openImageViewerDocuments(urls)
            }
        }
        DiagnosticLog.write("AppStartup", "services started after AppKit launch; login=\(AppLaunchContext.wasLaunchedAtLogin)")
    }
}

/// Commands have a scene environment even when the login-launched app has
/// never displayed a window. Keep its creation action outside window onAppear.
private struct MainWindowSceneCommands: Commands {
    @ObservedObject var startup: AppLaunchBootstrap<MacPilotAppServices>
    let opener: MainWindowOpener
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        // The opener is process-owned, so this install does not wait for the
        // bootstrap: the first commands evaluation is enough. `install` drains
        // a request that arrived before this environment existed.
        let _ = opener.install(createWindow: { openWindow(id: "main") })
        CommandGroup(replacing: .appInfo) {
            if let model = startup.value?.model {
                Button(model.t("aboutMacPilot")) {
                    NSApp.orderFrontStandardAboutPanel(options: [
                        .applicationVersion: AppVersionInfo.current().version,
                        .credits: NSAttributedString(string: model.t(
                            AppChannel.installed() == .stable ? "installedStableChannel" : "installedBetaChannel"
                        ))
                    ])
                }
            }
        }
        // Keep ⌘Q local to the key window, even when the last window closes.
        CommandGroup(replacing: .appTermination) {
            let language = startup.value?.model.language ?? .system
            Button(AppText.value("closeCurrentWindow", language: language)) {
                NSApp.keyWindow?.performClose(nil)
            }
            .keyboardShortcut("q", modifiers: .command)
            Button(AppText.value("quitApp", language: language)) {
                AppTermination.request(.appMenu)
            }
        }
        if let model = startup.value?.model, let runtime = model.imageViewer.runtime {
            CommandMenu(model.t("imageViewer")) {
                if model.isFeatureEnabled(.imageViewer) {
                    Button(model.t("viewerOpenImage")) { runtime.chooseFiles() }
                    Button(model.t("viewerOpenFolder")) { runtime.chooseFolder() }
                    Button(model.t("viewerOpenBatch")) { runtime.chooseFiles(multiple: true) }
                    Divider()
                }
                ForEach(ImageViewerCommand.allCases) { command in
                    Button(model.t(command.key)) { runtime.perform(command) }
                        .disabled(!runtime.hasKeyDocument)
                }
            }
        }
    }
}

private struct MenuBarIconView: View {
    @ObservedObject var awake: AwakeSessionManager
    let needsAttention: Bool
    @State private var telemetry = MenuBarCoffeeTelemetry.unknown

    var body: some View {
        Image(nsImage: MenuBarCoffeeIcon(awake: awake.isKeepingAwake, needsAttention: needsAttention,
                                         telemetry: telemetry).image())
            .contentShape(Rectangle())
            .task { await MenuBarCoffeeTelemetry.observe { telemetry = $0 } }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let imageViewerFileRouter = ImageViewerFileRouter()
    var scheduleActivation: (@escaping @MainActor () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
    /// 登录启动期间为 true，用于隐藏主窗口，避免开机时窗口闪现。
    private var hideWindowDuringLaunch = false

    var confirmQuit: () -> Bool = { AppTermination.confirmQuit(language: .system) }
    private var isConfirmingQuit = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // The settings Window is not the lifetime of this resident app.
        // A native NSStatusItem does not count as a SwiftUI MenuBarExtra scene;
        // without this override closing the window can stop BLE and all other
        // background services. Explicit Quit still uses applicationShouldTerminate.
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let appleEvent = NSAppleEventManager.shared().currentAppleEvent
        let context = AppTermination.context(event: sender.currentEvent, appleEvent: appleEvent)
        guard !isConfirmingQuit else {
            AppTermination.log("delegate \(context) decision=cancel reason=confirmationOpen")
            return .terminateCancel
        }
        guard !DisplayControlTermination.isWaiting else {
            AppTermination.log("delegate \(context) decision=defer reason=alreadyWaiting")
            return .terminateLater
        }
        let control = DisplayControlTermination.owner
        let recorder = ScreenRecordingModel.terminationOwner
        if let recorder, recorder.isFinishingForQuit && !recorder.quitDrained {
            AppTermination.log("delegate \(context) decision=cancel reason=recordingBusy")
            return .terminateCancel
        }
        // A recording already asks whether to save, discard or stay open.
        if recorder?.showsQuitChoice != true, AppTermination.shouldConfirm(appleEvent: appleEvent) {
            isConfirmingQuit = true
            let confirmed = confirmQuit()
            isConfirmingQuit = false
            AppTermination.log("confirmation \(context) decision=\(confirmed ? "confirm" : "cancel")")
            guard confirmed else { return .terminateCancel }
        }
        let needsSave = recorder?.hasPendingWork == true && recorder?.quitDrained != true
        let needsRestore = control?.hasControl == true || control?.isBusy == true
        guard needsSave || needsRestore else {
            AppTermination.log("delegate \(context) decision=allow")
            return .terminateNow
        }
        AppTermination.log("delegate \(context) decision=defer recording=\(needsSave) display=\(needsRestore)")
        DisplayControlTermination.isWaiting = true
        Task { @MainActor in
            if let recorder, !recorder.isFinishingForQuit, !(await recorder.finishForTermination()) {
                DisplayControlTermination.isWaiting = false
                AppTermination.log("reply \(context) decision=cancel reason=recording")
                sender.reply(toApplicationShouldTerminate: false)
                recorder.showDeliveryFailureIfNeeded()
                return
            }
            let restored = await control?.restoreBeforeTermination() ?? true
            if !restored { recorder?.resumeAfterFailedQuit() }
            DisplayControlTermination.isWaiting = false
            AppTermination.log("reply \(context) decision=\(restored ? "allow" : "cancel") displayRestored=\(restored)")
            sender.reply(toApplicationShouldTerminate: restored)
            if !restored, let control {
                let alert = NSAlert()
                alert.messageText = control.t("displayQuitRecoveryFailed")
                alert.informativeText = control.t("displayError_recoveryIncomplete")
                alert.runModal()
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppTermination.log("willTerminate")
        DiagnosticLog.flushBeforeExit()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // 尽早判断登录启动：此时 SwiftUI 尚未完成窗口显示，先隐藏已存在的窗口以减少闪现。
        // 手动双击启动时父进程不是 loginwindow，主窗口正常显示。
        hideWindowDuringLaunch = AppLaunchContext.wasLaunchedAtLogin
        if hideWindowDuringLaunch { hideRegularWindows() }
    }

    /// Reopening a running app (double-click in Finder, `open -b`, a URL) has to
    /// go through the same path as the menu bar: the window may exist with no
    /// content, and only this notification rebuilds it.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        requestSettingsForActivation(in: sender)
        return false
    }

    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        !AppLaunchContext.wasLaunchedAtLogin && !isOpeningOrShowingImage(in: sender)
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        guard applicationShouldOpenUntitledFile(sender) else { return false }
        requestSettingsForActivation(in: sender)
        return true
    }

    private var hasScheduledActivation = false

    private func requestSettingsForActivation(in sender: NSApplication) {
        guard !hasScheduledActivation, !isOpeningOrShowingImage(in: sender) else { return }
        hasScheduledActivation = true
        scheduleActivation { [weak self, weak sender] in
            guard let self else { return }
            self.hasScheduledActivation = false
            guard let sender, !self.isOpeningOrShowingImage(in: sender) else { return }
            NotificationCenter.default.post(name: .macPilotShowMainWindow, object: nil)
        }
    }

    private func isOpeningOrShowingImage(in sender: NSApplication) -> Bool {
        imageViewerFileRouter.hasOutstandingDocuments
            || sender.windows.contains { $0 is ImageViewerDocumentWindow && ($0.isVisible || $0.isMiniaturized) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if MacPilotAcceptanceRunner.isRequested {
            hideRegularWindows()
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            MacPilotAcceptanceRunner.run()
            return
        }
        #endif
        // 启动路径不得触碰任何隐私授权（CMIO 捕获标志、通知、辅助功能等），
        // 否则每次更新重启都会弹出系统授权框。权限请求只由功能入口触发：
        // 移动设备捕获标志在录制页/录制器中设置，通知权限在录制开始时请求。
        notifyIfTranslocated()
        // 登录启动时不弹出主窗口，仅保留菜单栏图标，应用在后台运行。
        guard hideWindowDuringLaunch else { return }
        hideRegularWindows()
        // SwiftUI 可能在本回调之后才完成主窗口的显示，
        // 延迟一小段时间再次隐藏以兜底，确保开机时无窗口闪现。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            // 仅当应用仍处于后台（用户尚未主动激活）时隐藏，
            // 避免误隐藏用户从菜单栏主动打开的窗口。
            guard NSApp.isActive == false else { return }
            self?.hideRegularWindows()
        }
        hideWindowDuringLaunch = false
    }

    /// A cold launch delivers URLs before `applicationDidFinishLaunching`,
    /// while the model — the only `.macPilotDeepLink` consumer — is built one
    /// turn after it. Keep those URLs until the services replay them.
    private var pendingDeepLinks: [URL] = []
    private var buffersDeepLinks = true

    func application(_ application: NSApplication, open urls: [URL]) {
        imageViewerFileRouter.receive(urls)
        for url in urls where !url.isFileURL {
            if buffersDeepLinks { pendingDeepLinks.append(url) }
            NotificationCenter.default.post(name: .macPilotDeepLink, object: url)
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        let received = imageViewerFileRouter.receive(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: received ? .success : .failure)
    }

    func takePendingDeepLinks() -> [URL] {
        buffersDeepLinks = false
        defer { pendingDeepLinks.removeAll() }
        return pendingDeepLinks
    }

    /// 从下载目录直接运行隔离包会触发 App Translocation（随机只读路径），
    /// 辅助功能、屏幕录制和自动化等隐私授权会反复失效。提示用户把应用
    /// 移到「应用程序」文件夹。
    private func notifyIfTranslocated() {
        guard Bundle.main.bundleURL.path.contains("/AppTranslocation/") else { return }
        let alert = NSAlert()
        alert.messageText = AppText.value("updateTranslocationTitle", language: .system)
        alert.informativeText = AppText.value("updateTranslocationBody", language: .system)
        alert.addButton(withTitle: AppText.value("scOK", language: .system))
        alert.alertStyle = .warning
        alert.runModal()
    }

    /// Hide document/settings windows, never a status item's menu-bar window.
    private func hideRegularWindows() {
        for window in NSApp.windows where window.canBecomeMain
            && !(window is NSPanel) && !(window is ImageViewerDocumentWindow) {
            window.orderOut(nil)
        }
    }
}

struct QuitRule: Identifiable, Codable, Hashable {
    var id = UUID()
    var appName: String
    var bundleIdentifier: String
    var bundlePath: String?
    var inactiveHideMinutes: Int?
    var inactiveCloseMinutes: Int?
    var inactiveQuitMinutes: Int?
    var hiddenQuitMinutes: Int?
    var isEnabled = true
    // Optional for compatibility with rules saved before Wi-Fi triggers existed.
    var quitWiFiNames: [String]? = nil

    var hasAction: Bool { !(quitWiFiNames ?? []).isEmpty || inactiveHideMinutes != nil || inactiveCloseMinutes != nil || inactiveQuitMinutes != nil || hiddenQuitMinutes != nil }
}

struct AppVersionInfo: Equatable {
    let version: String
    let build: String

    static func current(bundle: Bundle = .main) -> AppVersionInfo {
        AppVersionInfo(
            version: (bundle.object(forInfoDictionaryKey: "MacPilotVersion") as? String)
                ?? (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                ?? BuildInfo.version,
            build: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        )
    }

    func localizedDescription(language: AppLanguage) -> String {
        AppText.value("versionLabel", language: language, version, build)
    }
}

private struct QuitRuntimeState {
    var wiFiQuitPID: pid_t?
    var wiFiQuitAt: Date?
    var lastActiveAt: Date?
    var hiddenAt: Date?
    var didHideSinceActive = false
    var didCloseSinceActive = false
}

private enum WindowCloseResult {
    case noClosableWindows
    case closed
    case failed

    var postLaunchResult: Bool? {
        switch self {
        case .noClosableWindows: nil
        case .closed: true
        case .failed: false
        }
    }
}

struct QuitterImportPreview: Identifiable {
    let id = UUID()
    let rules: [QuitRule]
    let skippedCount: Int
    let isEnforcing: Bool?
}

enum LaunchVisibilityMode: String, CaseIterable, Codable, Identifiable {
    case foreground
    case hidden
    case closeWindows

    var id: String { rawValue }
    var requiresAccessibility: Bool { self == .closeWindows }

    var titleKey: String {
        switch self {
        case .foreground: "launchModeForeground"
        case .hidden: "launchModeHidden"
        case .closeWindows: "launchModeCloseWindows"
        }
    }

    var hintKey: String {
        switch self {
        case .foreground: "launchForegroundHint"
        case .hidden: "launchHiddenHint"
        case .closeWindows: "launchCloseWindowsHint"
        }
    }
}

struct AccessibilityResetCommand: Sendable {
    let bundleIdentifier: String

    var executableURL: URL { URL(fileURLWithPath: "/usr/bin/tccutil") }
    var arguments: [String] { ["reset", "Accessibility", bundleIdentifier] }

    @discardableResult
    func run() throws -> Int32 {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

enum AccessibilityResetExecution: Sendable {
    case success(Int32)
    case failure(String)
}

struct AccessibilityRecoveryRequest {
    private static let key = "MacPilot.requestAccessibilityAfterReset"
    private static let legacyKey = "OctoPilot.requestAccessibilityAfterReset"

    static func consume(
        from defaults: UserDefaults = .standard,
        legacyDefaults: UserDefaults? = nil
    ) -> Bool {
        if consumeKey(from: defaults) { return true }
        guard let legacyDefaults, legacyDefaults !== defaults else { return false }
        return consumeKey(from: legacyDefaults)
    }

    private static func consumeKey(from defaults: UserDefaults) -> Bool {
        if defaults.bool(forKey: key) {
            defaults.removeObject(forKey: key)
            return true
        }
        guard defaults.bool(forKey: legacyKey) else { return false }
        defaults.removeObject(forKey: legacyKey)
        return true
    }
}

struct LaunchRule: Identifiable, Codable, Hashable {
    var id = UUID()
    var appName: String
    var bundleIdentifier: String
    var bundlePath: String
    var delaySeconds: Int = 30
    var isEnabled = true
    var visibilityMode: LaunchVisibilityMode = .hidden

    init(
        id: UUID = UUID(),
        appName: String,
        bundleIdentifier: String,
        bundlePath: String,
        delaySeconds: Int = 30,
        isEnabled: Bool = true,
        visibilityMode: LaunchVisibilityMode = .hidden
    ) {
        self.id = id
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.bundlePath = bundlePath
        self.delaySeconds = delaySeconds
        self.isEnabled = isEnabled
        self.visibilityMode = visibilityMode
    }

    private enum CodingKeys: String, CodingKey {
        case id, appName, bundleIdentifier, bundlePath, delaySeconds, isEnabled, visibilityMode, activateOnLaunch
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        appName = try container.decode(String.self, forKey: .appName)
        bundleIdentifier = try container.decode(String.self, forKey: .bundleIdentifier)
        bundlePath = try container.decode(String.self, forKey: .bundlePath)
        delaySeconds = try container.decodeIfPresent(Int.self, forKey: .delaySeconds) ?? 30
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        if let storedMode = try? container.decode(LaunchVisibilityMode.self, forKey: .visibilityMode) {
            visibilityMode = storedMode
        } else {
            visibilityMode = try container.decodeIfPresent(Bool.self, forKey: .activateOnLaunch) == true ? .foreground : .hidden
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(appName, forKey: .appName)
        try container.encode(bundleIdentifier, forKey: .bundleIdentifier)
        try container.encode(bundlePath, forKey: .bundlePath)
        try container.encode(delaySeconds, forKey: .delaySeconds)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(visibilityMode, forKey: .visibilityMode)
        try container.encode(visibilityMode == .foreground, forKey: .activateOnLaunch)
    }
}

enum LaunchRuntimeState: Equatable {
    case pending(Date)
    case launching
    case launched
    case skippedAlreadyRunning
    case cancelled
    case failed(String)
}

/// Own each launch through its timer, FIFO wait, workspace call and post-launch
/// actions. An edited rule keeps its original plan start, not the edit time.
@MainActor
final class LaunchPlanScheduler {
    private struct Entry {
        let start: Date
        let operation: @MainActor () async -> LaunchRuntimeState
        let task: Task<Void, Never>
    }

    @Published private(set) var states: [UUID: LaunchRuntimeState] = [:]
    private var entries: [UUID: Entry] = [:]
    private var isOccupied = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    var waitingCount: Int { waiters.count }
    var isRunning: Bool { !entries.isEmpty }

    @discardableResult
    func schedule(
        _ rule: LaunchRule, from start: Date,
        operation: @escaping @MainActor () async -> LaunchRuntimeState
    ) -> Task<Void, Never> {
        let id = rule.id
        cancel(id)
        let deadline = start.addingTimeInterval(Double(rule.delaySeconds))
        states[id] = .pending(deadline)
        let task = Task { [weak self] in
            let delay = deadline.timeIntervalSinceNow
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
            }
            guard let self, !Task.isCancelled, await self.acquire(id) else { return }
            defer { self.release() }
            guard !Task.isCancelled else { return }
            self.states[id] = .launching
            let startedAt = Date()
            let result = await operation()
            // Cancellation has already removed this entry. A replacement can
            // share its rule ID, so the old task must not publish or remove it.
            guard !Task.isCancelled else { return }
            self.states[id] = result
            let remaining = 3 - Date().timeIntervalSince(startedAt)
            if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            if !Task.isCancelled { self.entries[id] = nil }
        }
        entries[id] = Entry(start: start, operation: operation, task: task)
        return task
    }

    func edit(_ rule: LaunchRule) {
        if rule.isEnabled, case .pending = states[rule.id], let entry = entries[rule.id] {
            schedule(rule, from: entry.start, operation: entry.operation)
        } else {
            remove(rule.id)
        }
    }

    func skip(_ id: UUID) {
        cancel(id)
        states[id] = .skippedAlreadyRunning
    }

    func remove(_ id: UUID) {
        cancel(id)
        states[id] = nil
    }

    func cancelAll(pendingOnly: Bool = false) {
        for id in Array(entries.keys) {
            if pendingOnly {
                guard case .pending = states[id] else { continue }
            }
            cancel(id)
        }
    }

    func cancel(_ id: UUID) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        entry.task.cancel()
        if let index = waiters.firstIndex(where: { $0.id == id }) {
            waiters.remove(at: index).continuation.resume(returning: false)
        }
        switch states[id] {
        case .pending, .launching: states[id] = .cancelled
        default: break
        }
    }

    private func acquire(_ id: UUID) async -> Bool {
        if !isOccupied {
            isOccupied = true
            return true
        }
        return await withCheckedContinuation { waiters.append((id, $0)) }
    }

    private func release() {
        if waiters.isEmpty { isOccupied = false }
        else { waiters.removeFirst().continuation.resume(returning: true) }
    }
}

enum AppLanguage: String, CaseIterable, Codable, Identifiable {
    case system
    case english
    case simplifiedChinese

    var id: String { rawValue }
    var locale: Locale {
        switch self {
        case .system: .autoupdatingCurrent
        case .english: Locale(identifier: "en")
        case .simplifiedChinese: Locale(identifier: "zh-Hans")
        }
    }
}

enum AppText {
    private static let chinese: [String: String] = [
        "dualLink": "双路网络", "dualLinkSubtitle": "通过 USB 连接 iPhone，用两路 Wi-Fi 分片下载，或为应用分配连接。",
        "home": "首页", "homeSubtitle": "选择需要的工具；未开启的功能不会显示在左侧，也不会在后台运行。",
        "homeFeatureHint": "首页开关控制功能入口和后台运行。打开后，功能会出现在左侧菜单中。",
        "homeEnabledCount": "已启用 %d 个功能", "homeAutomation": "自动化", "homeUtilities": "效率工具",
        "homeNeedsAttention": "需要处理",
        "homeNeedsAttentionHint": "这里列出菜单栏警告的原因。",
        "homeNeedsAttentionOpenAwake": "查看「保持唤醒」",
        "homeNeedsAttentionRetryCleanup": "重新尝试释放",
        "awakeIssueSystemSleepTitle": "无法阻止系统休眠",
        "awakeIssueSystemSleepDetail": "系统未接受阻止休眠的电源断言（%@），Mac 仍可能进入睡眠。",
        "awakeIssueDisplaySleepTitle": "无法阻止显示器休眠",
        "awakeIssueDisplaySleepDetail": "系统未接受保持显示器的电源断言（%@），显示器仍可能按系统设置关闭。",
        "awakeIssueClosedLidTitle": "合盖防休眠未生效",
        "awakeIssueRetirementTitle": "后台电源服务未退出",
        "awakeIssueRetirementDetail": "保持唤醒已关闭，但后台电源服务没有按预期卸载（%@），它可能仍在后台运行。",
        "awakeIssueClosedLidRegistrationDetail": "后台电源服务注册失败（%@），合盖后 Mac 仍可能进入睡眠。请在“系统设置 → 通用 → 登录项与扩展”中允许 MacPilot 后台电源服务，再到「保持唤醒」重新检查。",
        "quitWiFi": "连接指定 Wi-Fi 时退出",
        "quitWiFiHint": "每行一个 Wi-Fi 名称，区分大小写。连接任意一个后即退出应用（包括前台应用）；约每 10 秒检查一次。",
        "quitWiFiPlaceholder": "Wi-Fi 名称（每行一个）",
        "quitWiFiSummary": "连接 Wi-Fi 时退出：%@",
        "quitWiFiPermission": "读取 Wi-Fi 名称需要定位权限；未授权或名称不可读时不会触发退出。",
        "quitWiFiAuthorize": "允许读取 Wi-Fi 名称",
        "quitWiFiSettings": "打开定位服务设置",
        "rules": "退出", "settings": "设置", "addApp": "添加应用", "apps": "应用",
        "versionLabel": "版本 %@（构建 %@）",
        "rulesSubtitle": "按闲置时间自动隐藏、关闭窗口或退出，也可在连接指定 Wi-Fi 时退出应用。",
        "dropApp": "拖入应用以添加规则", "invalidDrop": "请拖入 macOS 应用（.app）以创建规则。",
        "duplicateRule": "已存在 \"%@\" 的规则。", "selfRule": "MacPilot 不能管理自身。", "enforcing": "规则执行中", "paused": "规则已暂停",
        "enabledChecked": "%d 条已启用 · 检查于 %@", "noApps": "尚未添加应用",
        "noAppsDetail": "添加一个应用，在闲置后自动隐藏、关闭窗口或退出。", "addFirstApp": "添加第一个应用",
        "edit": "编辑", "editRule": "编辑规则", "deleteRule": "删除规则", "remove": "移除",
        "removeConfirmTitle": "确认移除", "removeConfirmMessage": "确定要移除“%@”吗？此操作会删除对应规则。",
        "hideAfter": "闲置 %d 分钟后隐藏", "closeAfter": "闲置 %d 分钟后关闭窗口", "quitAfter": "闲置 %d 分钟后退出", "quitHidden": "隐藏 %d 分钟后退出",
        "addRule": "添加应用规则", "editAppRule": "编辑应用规则", "ruleDetail": "选择一个应用，然后设置一个或多个自动操作。",
        "hideInactive": "闲置后隐藏", "closeInactive": "闲置后关闭窗口", "quitInactive": "闲置后退出", "quitAfterHidden": "隐藏后退出",
        "closeWindowHint": "关闭应用的可关闭窗口，但保留后台进程。MacPilot 会模拟在前台点击关闭按钮，能否移除 Dock 图标取决于该应用是否据此转入菜单栏后台。",
        "accessibilityRequired": "“关闭窗口”需要辅助功能权限。如果升级后已勾选但仍无效，可一键重置权限并退出 MacPilot；重新打开后再允许权限。当前应用：%@",
        "openAccessibilitySettings": "打开辅助功能设置",
        "resetAccessibility": "重置权限并退出",
        "resettingAccessibility": "正在重置…",
        "accessibilityRecoveryHint": "系统仍未确认当前版本的权限。如果列表中已开启但这里仍显示，请直接重置旧授权记录。",
        "accessibilityResetFailed": "无法重置辅助功能权限：%@",
        "accessibilityResetStatus": "tccutil 退出状态：%d",
        "cancel": "取消", "save": "存储", "chooseApp": "选择应用", "chooseRunning": "选择正在运行的应用",
        "browse": "浏览…", "minute": "分钟", "minutes": "分钟", "language": "语言",
        "application": "应用", "selectedApp": "已选应用", "changeApp": "更换应用", "runningApps": "正在运行的应用",
        "browseApplications": "从磁盘选择应用", "noRunningApps": "未检测到可选的运行应用",
        "configFile": "配置文件", "configDescription": "规则和偏好保存在此本机文件中。更新或替换 MacPilot.app 不会影响它。",
        "revealInFinder": "在访达中显示", "configSaveError": "无法保存配置文件：%@",
        "importQuitter": "导入 Quitter 配置", "importQuitterDescription": "直接从 Quitter 的本机偏好文件导入规则；已存在相同应用标识的规则会被跳过。",
        "importQuitterSuccess": "已导入 %d 条规则，跳过 %d 条重复或无效规则。", "importQuitterEmpty": "没有发现可导入的新规则。",
        "importQuitterError": "无法导入配置文件：%@", "importQuitterInvalid": "这不是受支持的 Quitter 偏好文件。",
        "importQuitterNotFound": "未找到 Quitter 配置文件：%@",
        "importQuitterConfirmTitle": "确认导入", "importQuitterConfirmMessage": "找到 %d 条可导入规则，另有 %d 条重复或无效规则将被跳过。是否导入？",
        "import": "导入",
        "languageDescription": "选择 MacPilot 的显示语言。更改会立即生效。", "systemLanguage": "跟随系统",
        "english": "English", "simplifiedChinese": "简体中文", "checkNow": "立即检查", "startAtLogin": "登录时启动",
        "startAtLoginHint": "登录 Mac 后自动在后台启动 MacPilot。",
        "appPresence": "窗口与图标", "appPresenceHint": "选择 MacPilot 在系统中的入口。安装后 Dock 图标与菜单栏图标都显示，可在这里手动隐藏其中一个。",
        "showDockIcon": "显示 Dock 图标", "showMenuBarIcon": "显示菜单栏图标",
        "appPresenceOneRequiredHint": "Dock 图标与菜单栏图标至少保留一个，否则将无法再打开 MacPilot。关闭主窗口后 Dock 图标会一并隐藏；只保留 Dock 图标时它会一直显示。登录启动时只显示菜单栏图标，等你打开主窗口后 Dock 图标才会出现。",
        "closeCurrentWindow": "关闭当前窗口",
        "quitConfirmTitle": "确定要退出 MacPilot 吗？",
        "quitConfirmMessage": "退出后，自动化规则、快捷键和远程控制等后台功能将停止运行。",
        "quitApp": "退出 MacPilot", "enabledStatus": "MacPilot：已启用",
        "disabledStatus": "MacPilot：已停用", "disableApp": "停用 MacPilot", "enableApp": "启用 MacPilot",
        "loginError": "无法更新登录启动项：%@", "loginItemNeedsApproval": "macOS 正在等待你允许 MacPilot 登录时启动，请在“系统设置 → 通用 → 登录项与扩展”里打开它。", "aboutAutomation": "自动化", "manageRules": "管理应用规则和界面偏好。", "githubProject": "GitHub 项目", "githubProjectDescription": "在 GitHub 查看 MacPilot 的源代码、版本发布和问题反馈。", "githubProjectLink": "github.com/%@",
        "quitsIn": "将在 %d 分钟后退出",
        "awake": "保持唤醒", "awakeSubtitle": "控制 Mac 的睡眠行为，并根据需要保持系统运行。",
        "awakeKeepAwake": "保持唤醒", "awakeStop": "停止保持唤醒", "awakeActive": "保持唤醒中", "awakeSessionRunning": "会话运行中",
        "awakeMultipleSessions": "%d 个 Session 正在运行", "awakeOpenSettings": "打开 Awake 设置…",
        "awakeDuration": "亮屏时长", "awake30Minutes": "30 分钟", "awakeOneHour": "1 小时", "awakeTwoHours": "2 小时", "awakeFourHours": "4 小时", "awakeUnlimited": "无限期",
        "awakeScreenOnHours": "%d 小时",
        "awakeCustomDuration": "自定义时长", "awakeCustomDurationValue": "%d 分钟", "awakeUntilDate": "直到指定时间",
        "awakeStartSession": "开始 Session", "awakeSessionDuration": "Session 时长", "awakeDisplaySleepAllowed": "允许显示器休眠",
        "awakeDisplaySleepHint": "系统保持运行，但显示器仍可按系统设置关闭。", "awakeStart": "开始", "awakeStopSession": "停止此 Session", "awakeStopSessionMenuItem": "停止第 %d 个 Session：%@ · 开始时间 %@", "awakeActiveSessions": "活跃 Session",
        "awakeSessionDetails": "Session 详情", "awakeNoActiveSession": "当前没有活跃 Session。", "awakeSource": "来源", "awakeManualSource": "手动",
        "awakeTriggerSource": "自动规则", "awakeStartedAt": "开始时间", "awakeEndsAt": "结束时间", "awakeRunningFor": "已运行 %@",
        "awakeSystemSleep": "系统休眠", "awakeDisplaySleep": "显示器休眠", "awakePrevented": "已阻止", "awakeAllowed": "允许",
        "awakeBatteryProtection": "电量保护", "awakeLowBatteryProtection": "低于指定电量时停止保持唤醒",
        "awakeBatteryProtectionHint": "电量低于此阈值时，所有 Awake Session 都会结束。",
        "awakeSafetyActive": "电量过低，已停止保持唤醒", "awakePowerState": "电源状态", "awakeBattery": "电量", "awakeBatteryValue": "%d%%",
        "awakeExternalPower": "外接电源", "awakeCharging": "正在充电", "awakeConnected": "已连接", "awakeDisconnected": "未连接",
        "awakeYes": "是", "awakeNo": "否", "awakeUnknown": "未知", "awakeAssertionError": "无法保持 Mac 唤醒：%@",
        "awakeAutomation": "自动规则", "awakeAutomationHint": "当应用、进程、电源或显示器状态满足条件时自动保持唤醒。",
        "awakeNoTriggers": "尚未添加自动规则。", "awakeAddTrigger": "添加规则", "awakeEditTrigger": "编辑自动规则",
        "awakeTriggerName": "规则名称", "awakeCondition": "条件", "awakeAllConditions": "全部满足", "awakeAnyCondition": "任意满足",
        "awakeAddCondition": "添加条件", "awakeRemoveCondition": "删除条件", "awakeApplicationRunning": "应用正在运行",
        "awakeApplicationFrontmost": "应用位于前台", "awakeProcessRunning": "进程正在运行", "awakeProcessExecutable": "可执行文件正在运行",
        "awakePowerAdapter": "已连接电源适配器", "awakeChargingCondition": "正在充电", "awakeBatteryLevelCondition": "电池电量",
        "awakeExternalDisplay": "外接显示器", "awakeDisplayMirroringCondition": "显示器镜像已开启", "awakeMinimumDisplayCount": "至少连接的显示器数量",
        "awakeComparison": "比较方式", "awakeComparisonLessThan": "小于", "awakeComparisonLessThanOrEqual": "小于或等于",
        "awakeComparisonEqual": "等于", "awakeComparisonGreaterThanOrEqual": "大于或等于", "awakeComparisonGreaterThan": "大于",
        "awakeBundleID": "Bundle ID", "awakeProcessName": "进程名称", "awakeExecutablePath": "可执行文件路径",
        "awakeSystemSleepToggle": "阻止系统休眠", "awakeDisplaySleepToggle": "阻止显示器休眠",
        "awakeActivationDelay": "启动延迟（秒）", "awakeDeactivationDelay": "停止延迟（秒）",
        "awakeConditionMatched": "条件已满足", "awakeSessionStopped": "已手动停止", "awakeConditionNotMatched": "条件未满足",
        "awakeDefaultSession": "默认会话", "awakeDefaultSessionHint": "自动开启的会话会使用这里的默认时长设置。",
        "awakeSessionConfig": "Session 配置", "awakeSessionConfigHint": "这里是第 1 步：设置时长和保持唤醒行为。点击开始 Session 后，在第 2 步选择自动开启选项，其他保护选项收在高级设置里。",
        "awakeSessionProtectionTitle": "第 2 步：Session 保护", "awakeSessionProtectionHint": "选择自动开启选项；显示器、屏幕保护程序、强制睡眠、电量保护和电源适配器都在高级设置里，默认折叠。确认后才会开始 Session。每次打开都从默认值开始，不会记住上次的选择。", "awakeSessionProtectionConfirm": "确认并开始 Session",
        "awakeAdvancedSettings": "高级设置", "awakeAdvancedSettingsHint": "显示器、屏幕保护程序、强制睡眠、电量保护与电源适配器",
        "awakeDefaultDuration": "默认时长", "awakeAutoStartOnLaunch": "启动 MacPilot 时自动开启",
        "awakeAutoStartOnWake": "从睡眠唤醒时自动开启",
        "awakeForceSleep": "强制睡眠", "awakeEndOnForcedSleep": "Mac 强制睡眠时结束会话",
        "awakeDisplaySection": "显示器", "awakeAllowSystemSleepWhenDisplayOff": "当显示器关闭时允许系统睡眠",
        "awakeScreenSaver": "屏幕保护程序", "awakeBlockScreenSaver": "会话期间阻止屏幕保护程序", "awakeScreenSaverAllowsAfter": "闲置 %d 分钟后允许运行",
        "awakeScreenSaverAccessibilityHint": "阻止屏幕保护程序需要辅助功能权限。",
        "awakeEndSessionBelowBattery": "当电量低于 %d%% 时结束会话", "awakeWarnBeforeBatteryEnd": "在结束会话前提示",
        "awakePowerAdapterSection": "电源适配器", "awakeIgnoreBatteryOnPower": "如果连接了电源适配器，则忽略电量",
        "awakeRestartOnPowerReconnect": "如果电源适配器重新连接，启动一个新会话", "awakeRestartUsesDefaultDuration": "使用默认时长",
        "awakeAutoStart": "自动开启",
        "awakeClosedLidSleep": "合盖后继续运行",
        "awakeClosedLidSleepHint": "合上 MacBook 后关闭内置显示器，但保持系统与后台任务继续运行。",
        "awakeClosedLidSleepWarning": "合盖运行会增加耗电和发热。运行高负载任务时请保持良好散热，不要将正在运行的 Mac 放入包中。",
        "awakeClosedLidSleepDetail": "合盖休眠",
        "awakeClosedLidServiceRequired": "需要允许 MacPilot 后台电源服务，才能阻止 MacBook 合盖休眠。",
        "awakeClosedLidServiceApprove": "允许后台服务",
        "awakeClosedLidServiceRequiresApproval": "请在“系统设置 → 通用 → 登录项与扩展”中允许 MacPilot 后台电源服务。",
        "awakeClosedLidServiceOpenSettings": "打开系统设置",
        "awakeClosedLidServiceUnavailable": "当前版本无法使用后台电源服务，请使用已签名的正式版本。",
        "awakeClosedLidServiceReady": "后台服务已就绪。开始会话并显示“已生效”后，再合上 MacBook。",
        "awakeClosedLidServiceEnabling": "正在开启并检查合盖防休眠，请等待验证完成…",
        "awakeClosedLidServiceVerified": "已生效：合盖后继续运行，使用电池或接电源均适用。",
        "awakeClosedLidServiceNotApplied": "合盖防休眠尚未生效，合上 MacBook 仍可能进入睡眠。请重新检查并修复。",
        "awakeClosedLidServiceRepair": "重新检查并修复",
        "awakeClosedLidNotApplied": "尚未生效",
        "awakeClosedLidError": "无法保持合盖运行：%@",
        "awakeAgentPresets": "Agent 预设",
        "awakeAgentClaudeCode": "Claude Code",
        "awakeAgentCodex": "Codex",
        "awakeAgentOpenCode": "OpenCode",
        "awakeNotifyBatteryTitle": "MacPilot：电量不足", "awakeNotifyBatteryBody": "电量即将低于 %d%%，保持唤醒会话即将结束。",
        "awakeSaveProfile": "保存方案", "awakeProfiles": "我的方案",
        "awakeProfilesHint": "方案保存一次完整的 Session 配置（含第二步的保护选项），点击「开始」即可按原样启动，无需重新选择参数。",
        "awakeProfilesEmpty": "还没有方案。点击「开始 Session」进入第二步，再点击「保存方案」保存当前配置。",
        "awakeProfileNew": "新建方案", "awakeProfileStart": "开始",
        "awakeProfileSaveTitle": "保存当前 Session 配置",
        "awakeProfileSaveHint": "保存 Session 时长、显示器、合盖运行与电量保护配置，随时一键开始。",
        "awakeProfileName": "方案名称", "awakeProfileNamePlaceholder": "例如：AI 编程",
        "awakeProfileOverwriteTitle": "覆盖方案？", "awakeProfileOverwriteMessage": "已有“%@”。是否覆盖它的配置？", "awakeProfileOverwrite": "覆盖",
        "awakeProfileEditTitle": "编辑方案", "awakeProfileDuplicate": "复制方案", "awakeProfileDelete": "删除方案",
        "awakeProfileDuplicateSuffix": "副本", "awakeProfileSaveChanges": "保存修改", "awakeProfileActions": "方案操作",
        "awakeProfileDeleteTitle": "删除方案？", "awakeProfileDeleteMessage": "“%@”将被删除，删除后不可恢复。",
        "awakeProfileLastUsed": "最近使用：%@", "awakeProfileNeverUsed": "从未使用",
        "awakeQuickLaunch": "快速启动",
        "awakeProfileSwitchTitle": "切换 Session？", "awakeProfileSwitchMessage": "当前已有：%1$@。是否切换到：%2$@？", "awakeProfileSwitchConfirm": "切换",
        "awakeRemaining": "剩余 %@",
        "awakeLaunchProfileEnabled": "启动 MacPilot 后自动运行方案", "awakeLaunchProfilePicker": "默认方案",
        "awakeLaunchProfileMissing": "所选方案已被删除，请重新选择。"
        , "launch": "启动", "launchSubtitle": "在登录后按设定延迟启动应用。", "launchApps": "启动应用",
        "addLaunchApp": "添加启动应用", "addLaunchRule": "添加启动规则", "editLaunchRule": "编辑启动规则",
        "launchRuleDetail": "选择一个应用，并设置从 MacPilot 登录启动开始计算的延迟秒数。",
        "launchAfter": "登录后 %d 秒启动", "delaySeconds": "延迟秒数", "launchVisibility": "启动后模式",
        "launchModeForeground": "显示到前台", "launchModeHidden": "隐藏应用", "launchModeCloseWindows": "关闭窗口，保留后台",
        "launchForegroundHint": "应用启动后显示到前台。",
        "launchHiddenHint": "应用启动后自动隐藏，并恢复之前的前台应用。",
        "launchCloseWindowsHint": "应用启动 10 秒后切到前台并模拟点击关闭按钮，保留后台或菜单栏进程。能否移除 Dock 图标取决于该应用。",
        "launchCloseFailed": "应用已启动，但无法关闭其窗口",
        "runNow": "立即执行", "cancelLaunches": "取消待启动任务", "launchEnabled": "启动计划已启用", "launchPaused": "启动计划已暂停",
        "launchIn": "%d 秒后启动", "launching": "正在启动", "launched": "已启动", "alreadyRunning": "已跳过：应用已在运行",
        "launchCancelled": "已取消", "launchFailed": "启动失败：%@", "noLaunchApps": "尚未添加启动应用",
        "noLaunchAppsDetail": "添加应用并设置登录后的启动延迟。", "addFirstLaunchApp": "添加第一个启动应用",
        "loginRequired": "启用“登录时启动”后，启动规则会在每次开机登录时自动执行。", "seconds": "秒",
        "launchDuplicate": "已存在 \"%@\" 的启动规则。", "launchPlanRunning": "%d 个任务正在等待启动",
        "launchPlanIdle": "没有待启动任务", "launchPlanDone": "本次启动计划已完成",
        "bleUnlock": "BLE 解锁", "ble": "BLE", "bleUnlockSubtitle": "根据 BLE 设备（iPhone、Apple Watch 等）的接近程度自动锁定和解锁 Mac。",
        "bleAdvertisementStalledTitle": "蓝牙广播接收异常",
        "bleAdvertisementStalledMessage": "MacPilot 已经很长时间没有收到任何蓝牙广播，接近解锁暂时无法工作。扫描无回调不代表已确认系统故障；设备广播减少或连接异常也可能导致无新信号。MacPilot 会尝试恢复已绑定设备的连接，仅在收到新信号后允许自动解锁。",
        "bleConflictingInstanceTitle": "检测到其他 MacPilot 实例",
        "bleConflictingInstanceCount": "另有 %d 个 MacPilot 实例正在运行。此检测无法确认对方是否启用蓝牙功能，也不能据此认定存在蓝牙冲突。",
        "proximityGATTAdvertising": "Mac 广播",
        "proximityGATTSubscribers": "通知订阅数",
        "proximityGATTYes": "是",
        "proximityGATTNo": "否",
        "proximityGATTLastReceived": "最近接收",
        "proximityGATTReceivedBytes": "接收字节数",
        "proximityGATTSentBytes": "发送字节数",
        "proximityGATTServiceUUID": "服务 UUID",
        "proximityGATTEchoUUID": "通知 UUID",
        "proximityGATTWriteUUID": "写入 UUID",
        "proximityGATTClearLog": "清理测试日志",
        "proximityGATTTitle": "GATT 连通性测试（实验）",
        "proximityGATTSubtitle": "在 Mac 上广播测试服务，等 PilotNest 连接并回传 16 字节数据。只验证反向 BLE 链路，不参与锁定或解锁。先在 Mac 开始广播，再到 PilotNest 的「设置 › 连接方式」里开始扫描。",
        "proximityGATTStart": "开始广播",
        "proximityGATTStop": "停止广播",
        "proximityGATTStatusIdle": "未启动",
        "proximityGATTStatusStarting": "正在启动…",
        "proximityGATTStatusAdvertising": "正在广播，等待 iPhone 连接",
        "proximityGATTStatusConnected": "iPhone 已订阅通知",
        "proximityGATTStatusFailed": "失败：%@",
        "proximityGATTLog": "事件日志",
        "proximityGATTLastEcho": "最近通知入队（回环由 iPhone 校验）：%@",
        "proximityGATTNoEvents": "还没有事件。",
        "remoteControl": "远程控制",
        "remoteControlSubtitle": "用同一局域网内的 iPhone 远程执行锁屏、黑屏、解锁和唤醒解锁。登录密码始终只保存在这台 Mac 上。",
        "remoteMobileAppTitle": "手机端 PilotNest",
        "remoteMobileAppHint": "扫描二维码下载，或打开 App Store 页面。",
        "remoteMobileAppQRCodeLabel": "扫描二维码下载 PilotNest",
        "remoteMobileAppStoreLink": "在 App Store 中查看",
        "remoteMobileAppSearchLabel": "App Store 搜索词",
        "remoteMobileAppSearchTerms": "Mac、锁屏、解锁、黑屏、远程、遥控、唤醒、电脑、专注、助手",
        "remoteEnableSection": "iPhone 遥控",
        "remoteDeviceName": "设备名称",
        "remoteDeviceNameHint": "iPhone 在发现列表中看到的名称。修改后会自动重新发布服务。",
        "remoteApplyName": "应用",
        "remotePairingSection": "首次配对",
        "remoteStartPairing": "开始配对",
        "remotePairingOpenHint": "点击后 2 分钟内允许一台 iPhone 发起配对，配对码会显示在这里。",
        "remotePairingWaiting": "等待 iPhone 发起配对…",
        "remotePairingWindowOpen": "配对窗口剩余 %d 秒",
        "remotePairingCancel": "取消配对",
        "remotePairingCodeFor": "请在 %@ 上输入以下配对码",
        "remotePairingCodeHint": "配对码只用于确认双方之间没有中间人，真正的长期密钥会分别保存在两台设备的钥匙串中。",
        "remotePairingCodeTitle": "配对码 %@：请在 %@ 上输入这 6 位数字。",
        "remotePairedDevices": "已配对设备",
        "remoteNoPairedDevices": "还没有已配对的 iPhone。",
        "remoteNeverConnected": "尚未连接",
        "remoteJustNow": "刚刚连接",
        "remoteMinutesAgo": "%d 分钟前连接",
        "remoteHoursAgo": "%d 小时前连接",
        "remoteDaysAgo": "%d 天前连接",
        "remotePermissions": "权限与状态",
        "remoteStatus": "服务状态",
        "remoteStatusStopped": "已关闭",
        "remoteStatusStarting": "正在启动…",
        "remoteStatusRunning": "监听中 · 端口 %d",
        "remoteStatusFailed": "启动失败：%@",
        "remoteAccessibility": "辅助功能",
        "remoteCredential": "解锁密码",
        "remoteLocalNetwork": "局域网服务",
        "remoteNetworkRegistering": "正在确认设备发现…",
        "remoteNetworkPermissionDenied": "设备发现被系统阻止",
        "remoteNetworkFailed": "设备发现暂不可用 · 错误 %d",
        "remoteNetworkPermissionHint": "MacPilot 需要本地网络权限，才能让 PilotNest 发现并连接这台 Mac。首次使用时，请在系统提示中选择“允许”。",
        "remoteNetworkNoticeTitle": "远程控制暂时不可用",
        "remoteNetworkNoticeProblemLine": "可能的问题：%1$@",
        "remoteNetworkNoticeStepsLine": "处理方法：%1$@",
        "remoteNetworkDeniedProblem": "macOS 拒绝了 MacPilot 这次的设备发现请求（错误 -65570），即使“本地网络”开关已经开启。应用更新后，系统可能保留旧的授权状态。",
        "remoteNetworkDeniedSteps": "先重新打开 MacPilot；如果仍被拒绝，退出 MacPilot，在“系统设置 → 隐私与安全性 → 本地网络”中把 MacPilot 的开关关闭再打开，然后重新启动。已有配对会保留。",
        "remoteNetworkOtherConsoleUserProblem": "本地网络的授权属于控制台账户「%1$@」，而 MacPilot 正在「%2$@」的会话中运行，macOS 正在套用「%1$@」的拒绝结果。",
        "remoteNetworkOtherConsoleUserSteps": "切换到「%1$@」（或注销该账户），在它的“系统设置 → 隐私与安全性 → 本地网络”中允许 MacPilot，然后切回「%2$@」并重新打开 MacPilot。在「%2$@」里重开应用或重置开关不会生效；已有配对会保留。",
        "remoteNetworkFailedProblem": "MacPilot 暂时无法发布设备发现服务，可能是网络切换、VPN 或防火墙拦截造成的。",
        "remoteNetworkFailedSteps": "检查当前网络、VPN 与防火墙设置；MacPilot 会自动重试，持续失败时重新打开 MacPilot。已有配对会保留。",
        "remoteOpenLocalNetworkSettings": "打开本地网络设置",
        "remoteRelaunchMacPilot": "重新打开 MacPilot",
        "remoteScreenState": "屏幕状态",
        "remoteGranted": "已授权",
        "remoteNotGranted": "未授权",
        "remoteConfigured": "已配置",
        "remoteNotConfigured": "未配置",
        "remoteAvailable": "可用",
        "remoteUnavailable": "不可用",
        "remoteScreenLocked": "已锁定",
        "remoteScreenUnlocked": "已解锁",
        "remoteScreenUnknown": "未知",
        "bleNotConfigured": "尚未选择设备", "bleDeviceNotDetected": "未检测到设备", "bleNoDevice": "尚未选择设备",
        "bleLockNow": "立即锁定屏幕", "turnOffScreenNow": "关闭屏幕", "bleDevice": "设备", "bleScanning": "正在扫描…", "bleSelectDevice": "选择设备",
        "bleDeviceHint": "打开设备菜单开始扫描附近的 BLE 设备，选择你的 iPhone、Apple Watch 或其他 BLE 设备。需要使用固定 MAC 地址的设备。",
        "bleSecondDevice": "第二设备（可选）", "bleSecondDeviceInfo": "可以再添加一个设备，并选择两个设备如何共同判断是否在范围内。",
        "bleRemoteIdentity": "关联远程控制设备", "bleRemoteIdentityNone": "不关联（仅原 UUID）",
        "bleRemoteIdentityHint": "确认是同一台设备后再关联。只要 PilotNest 仍在运行（无需打开或保持前台），Mac 就会在它轮换蓝牙地址后通过配对密钥自动认证并学习新 UUID；iOS 偶尔会暂停后台广播，此时打开 App 可让它更快重新出现。首次关联、重新绑定或更换手机仍需打开 App。网络在线不会直接解锁。",
        "bleIdentityAliasCount": "已认证 UUID 别名：%d / 8（仅最新地址参与监控，其余保留用于重新认证）",
        "bleIdentityAliasCurrent": "当前",
        "bleIdentityClearAliases": "清除学习的 UUID",
        "bleAddSecondDevice": "添加第二设备", "bleRemoveSecondDevice": "移除第二设备",
        "bleDeviceRelation": "设备关系", "bleRelationAny": "任意一个在范围内", "bleRelationAll": "两个都在范围内",
        "bleDeviceRelationInfo": "“任意一个”表示任一设备在范围内就保持解锁；“两个都在”表示只有两台设备都在范围内才保持解锁。",
        "bleUnlockRSSI": "解锁 RSSI", "bleLockRSSI": "锁定 RSSI", "bleLockDelay": "锁定延迟", "bleNoSignalTimeout": "无信号超时",
        "bleCloser": "更近", "bleFarther": "更远", "bleDisabled": "禁用",
        "bleUnlockRSSIInfo": "蓝牙信号强度阈值，达到此值时解锁。数值越大，设备需要越靠近才能解锁。选择“禁用”可关闭自动解锁。",
        "bleLockRSSIInfo": "蓝牙信号强度阈值，低于此值时锁定。数值越小，设备需要越远离才会锁定。选择“禁用”可关闭自动锁定。",
        "bleLockDelayInfo": "检测到设备远离后，等待多久再锁定。若在此时间内设备重新靠近，则不会锁定。",
        "bleTimeoutInfo": "距离最后一次收到信号到判定“信号丢失”并锁定的时间。若频繁出现“信号丢失”锁定，请增大此值。",
        "bleWakeOnProximity": "接近时唤醒", "bleWakeWithoutUnlocking": "唤醒但不解锁", "blePauseNowPlaying": "锁定时暂停播放",
        "bleUseScreensaver": "用屏幕保护程序锁定", "bleTurnOffScreen": "锁定时关闭屏幕", "blePassiveMode": "被动模式",
        "blePassiveModeInfo": "默认主动连接设备读取 RSSI，更稳定。若与其他蓝牙设备相互干扰，可开启被动模式仅靠扫描。",
        "bleReverseGATT": "反向 GATT 靠近识别",
        "bleReverseGATTInfo": "绑定 iPhone 后默认开启：Mac 会在控制台会话中广播反向 GATT 服务，已绑定的 iPhone 连接并订阅，Mac 每次发出一次性挑战，iPhone 用配对密钥对当时测得的 RSSI 和时间戳签名回传。只有挑战、密钥和设备绑定全部校验通过的样本才作为该已绑定设备的靠近证据；未认证、过期、重复或未知设备的样本一律忽略。反向信号与手机广播信号分别维护，不混入同一条 RSSI 曲线，也不会写入身份别名。手动关闭后会记住该选择，不会因重新绑定而自动打开。需要支持反向靠近的 PilotNest 1.2.5 或更新版本。",
        "bleReverseGATTStatus": "反向靠近链路",
        "bleReverseGATTStatusOff": "已关闭",
        "bleReverseGATTStatusWaiting": "等待已绑定手机连接",
        "bleReverseGATTStatusActive": "已收到经过认证的距离",
        "bleReverseGATTSource": "当前距离来源",
        "bleReverseGATTSourceLegacy": "手机广播",
        "bleReverseGATTSourceReverse": "反向链路",
        "bleReverseGATTSourceNone": "暂无",
        "bleSetPassword": "设置密码…",
        "bleBluetoothOff": "蓝牙未打开", "bleBackgroundSession": "已挂起：其他账户正在使用本机屏幕（后台仍会学习新蓝牙地址）", "bleSuspendedLoginWindow": "已挂起：请在屏幕上登录本账户后自动恢复", "bleEnterPassword": "请输入登录密码", "blePasswordInfo": "密码将安全保存在钥匙串中，仅在屏幕锁定时用于解锁。",
        "blePasswordStored": "密码已保存到钥匙串。", "blePasswordFailed": "无法保存密码：%@", "blePasswordNotSet": "尚未设置登录密码。请使用“设置密码…”。",
        "bleMinRSSI": "设置最小 RSSI…", "bleManage": "管理 BLE 解锁", "bleManageDevices": "在主窗口管理设备…",
        "bleNear": "接近", "bleAway": "离开", "bleLost": "信号丢失", "bleActive": "活动", "bleCurrentDevice": "当前设备", "bleChangeDevice": "更换设备",
        "bleRSSIDBm": "%ddBm", "bleRSSIActive": "%ddBm（活动）", "bleSeconds": "秒",
        "bleSignalStrength": "信号强度", "bleProximityStatus": "接近状态", "bleMonitoring": "正在监控", "bleIdle": "空闲",
        "bleThresholds": "触发阈值", "bleTiming": "时间参数", "bleBehavior": "行为选项", "bleSecurity": "密码与锁定",
        "bleRangeNear": "近", "bleRangeMid": "中", "bleRangeFar": "远", "bleRangeFarFar": "很远",
        "bleUnlockZone": "解锁区", "bleLockZone": "锁定区", "bleCurrent": "当前",
        "bleNoPassword": "未设置密码", "blePasswordSet": "密码已保存",
        "bleAccessRequired": "BLE 解锁需要辅助功能权限来模拟键盘解锁并锁定屏幕。当前应用：%@", "bleBluetoothRequired": "需要蓝牙权限才能扫描 BLE 设备。",
        "bleNoDevicesFound": "未发现附近 BLE 设备。",
        "bleScreenLockHistory": "近期锁屏记录", "bleScreenLockHistoryInfo": "记录最近的锁屏和解锁时间，最多保留 30 条。", "bleScreenLockHistoryEmpty": "暂无锁屏记录。",
        "bleClearScreenLockHistory": "清除记录", "bleClearScreenLockHistoryTitle": "清除锁屏记录？", "bleClearScreenLockHistoryMessage": "确定清除所有近期锁屏记录吗？",
        "bleScreenLockLockedAt": "锁屏：%@", "bleScreenLockUnlockedAt": "解锁：%@", "bleScreenLockLockSource": "锁屏来源：%@", "bleScreenLockUnlockSource": "解锁来源：%@",
        "bleScreenLockStillLocked": "当前仍处于锁屏状态", "bleScreenLockDuration": "锁定时长：%@", "bleScreenLockAutomatic": "自动", "bleScreenLockManual": "手动", "bleScreenLockRemote": "iPhone 远程", "bleHour": "小时", "bleHours": "小时",
        "inputSources": "输入法", "inputSourcesSubtitle": "按应用或浏览器网站自动切换 macOS 输入法，并显示切换提示。",
        "inputSourcesCycleNow": "切换到下一个输入法",
        "inputSourcesUnavailable": "没有找到可切换的键盘输入源。", "inputSourcesCurrent": "当前输入法", "inputSourcesNotDetected": "尚未检测到输入法",
        "inputSourcesActiveApp": "当前应用：%@", "refresh": "刷新", "inputSourcesDefault": "默认输入法",
        "inputSourcesDefaultHint": "没有匹配到应用或网站规则时使用此输入法；留空则保留系统当前选择。", "inputSourcesNoDefault": "不自动切换",
        "inputSourcesIndicator": "屏幕提示", "inputSourcesShowIndicator": "切换时显示输入法提示", "inputSourcesIndicatorPosition": "提示位置",
        "inputSourcesNearCursor": "鼠标附近", "inputSourcesScreenCenter": "屏幕中央", "inputSourcesIndicatorDuration": "显示时长",
        "inputSourcesShortcuts": "快捷键", "inputSourcesCycleShortcut": "启用全局切换快捷键",
        "inputSourcesCycleShortcutHint": "按 ⌥⌘I 切换到下一个可用输入法。全局快捷键需要辅助功能权限。",
        "inputSourcesCustomShortcuts": "自定义输入法快捷键", "inputSourcesAddShortcut": "添加快捷键",
        "inputSourcesNoShortcuts": "尚未配置直接切换快捷键。", "inputSourcesShortcutHint": "按下带修饰键的组合键来记录快捷键，例如 ⌥⌘1。相同组合键只保留最后一条。",
        "inputSourcesRecordShortcut": "按下快捷键…",
        "inputSourcesAccessibilityRequired": "需要辅助功能权限才能在其他应用中监听快捷键。", "inputSourcesGrantAccessibility": "授权辅助功能…",
        "inputSourcesAppRules": "应用规则", "inputSourcesAppRulesHint": "为每个应用指定输入法，也可以强制使用英文标点或功能键模式。",
        "inputSourcesNoAppRules": "尚未添加应用规则。", "inputSourcesBrowserRules": "浏览器网站规则",
        "inputSourcesBrowserRulesHint": "在 Safari、Chrome、Firefox 等浏览器中按域名或 URL 自动切换。",
        "inputSourcesNoBrowserRules": "尚未添加浏览器网站规则。", "inputSourcesEnglishPunctuation": "强制英文标点",
        "inputSourcesFunctionKeys": "标准功能键 F1–F12", "inputSourcesMediaKeys": "媒体键（亮度、音量等）",
        "inputSourcesAddAppRule": "添加应用输入法规则", "inputSourcesEditAppRule": "编辑应用输入法规则",
        "inputSourcesChooseApp": "选择应用", "inputSourcesTarget": "目标输入法", "inputSourcesFunctionKeyMode": "功能键模式",
        "inputSourcesUseSystemDefault": "使用系统默认", "inputSourcesAddBrowserRule": "添加浏览器网站规则",
        "inputSourcesEditBrowserRule": "编辑浏览器网站规则", "inputSourcesBrowser": "浏览器",
        "inputSourcesAnyBrowser": "所有支持的浏览器", "inputSourcesRuleType": "匹配类型",
        "inputSourcesDomainSuffix": "域名后缀", "inputSourcesDomain": "精确域名", "inputSourcesURLRegex": "URL 正则",
        "inputSourcesRuleValue": "域名或 URL 模式",
        "bleSortBy": "排序", "bleSortAdded": "加载顺序", "bleSortName": "名称", "bleSortSignal": "信号",
        "aboutMacPilot": "关于 MacPilot", "updateChannel": "更新通道", "stableChannel": "正式版", "betaChannel": "开发版",
        "stableChannelHint": "仅接收稳定版本更新", "betaChannelHint": "提前体验新功能，可能存在稳定性问题",
        "switchBetaTitle": "切换到开发版？", "switchBetaBody": "开发版包含正在测试中的功能，可能存在未知问题。是否继续？", "switchChannel": "切换",
        "installedStableChannel": "Stable Channel · 正式版", "installedBetaChannel": "Beta Channel · 开发版",
        "softwareUpdate": "软件更新", "updateDescription": "从 GitHub Releases 检查经过签名和 Apple 公证的新版本。",
        "automaticUpdateChecks": "自动检查更新", "automaticUpdateChecksHint": "关闭后启动时不会发出任何网络请求，只能手动点击「检查更新…」。",
        "checkForUpdates": "检查更新…", "checkingForUpdates": "正在检查更新…", "upToDate": "已是最新版本。",
        "updateAvailable": "发现新版本 %@。", "downloadAndInstall": "下载并安装", "downloadingUpdate": "正在下载更新…",
        "preparingUpdate": "正在验证并准备安装…", "updateFailed": "更新失败：%@", "currentVersion": "当前版本：%@",
        "releaseNotes": "发布说明", "updateWillRestart": "安装后 MacPilot 将自动重新启动。",
        "updateErrorRelease": "GitHub Release 信息或 macOS 安装包无效。", "updateErrorIntegrity": "下载文件的 SHA-256 校验失败。",
        "updateErrorSource": "GitHub 暂时没有返回版本信息（可能触发了 API 限流），请稍后重试。",
        "updateErrorVerification": "更新包未通过版本、开发者签名或 Gatekeeper 验证。", "updateErrorSystem": "目标版本需要更新的 macOS 系统，无法在此 Mac 上安装。",
        "updateErrorLocation": "无法从当前位置自动更新。请先将 MacPilot 移到可写的“应用程序”文件夹。",
        "updateErrorHelper": "当前 MacPilot 安装中缺少更新 helper。", "updateErrorNetwork": "网络请求失败：%@",
        "updateErrorCommand": "准备更新失败：%@",
        "fileCompression": "存储压缩", "fileCompressionSubtitle": "安全地减少文本类文件的实际磁盘占用，并保留内容、创建时间和修改时间。",
        "compressionFolder": "监控文件夹", "compressionNoFolder": "尚未选择文件夹", "compressionChooseFolder": "选择文件夹…",
        "compressionAddFolders": "添加文件夹…", "compressionRemoveFolder": "移除文件夹", "compressionFolderCount": "已添加 %d 个文件夹",
        "compressionRemoveFolderTitle": "移除监控文件夹？", "compressionRemoveFolderMessage": "移除后将不再扫描此文件夹，但不会删除或恢复其中的文件。\n%@",
        "compressionChoose": "选择", "compressionAutomatic": "定期自动压缩", "compressionAutomaticHint": "按文件变化增量处理；点击说明图标了解扫描方式。",
        "compressionAutomaticInfo": "自动扫描方式", "compressionAutomaticInfoHelp": "查看自动扫描方式",
        "compressionAutomaticInfoBody": "• 使用 macOS 文件事件监控多个文件夹，只检查新增或变化的路径。\n• 重复事件会短暂合并；文件在设定时间内未修改后才处理。\n• 首次启用时扫描全部目录；以后仅扫描新增目录，并每 24 小时校验一次。文件事件异常时扫描受影响的目录。\n• 文件逐个压缩，避免持续占用 CPU 和磁盘。\n\n系统限制：单个文件超过 512 MiB 时，macOS 不提供此类文件系统压缩，应用会在扫描阶段跳过。",
        "compressionRules": "压缩规则", "compressionExtensions": "文件后缀", "compressionRecommended": "使用推荐后缀",
        "compressionApply": "应用", "compressionExtensionsHint": "使用逗号或空格分隔。默认推荐文本、日志与结构化数据文件。",
        "compressionMinimumSize": "最小文件大小", "compressionStableFor": "保持未修改", "compressionMinimumSavings": "最低节省比例",
        "compressionMinutesValue": "%d 分钟", "compressionSafetyHint": "自动跳过正在使用的文件、Resource Fork、符号/硬链接、稀疏文件、云端占位文件、应用包和隐藏目录。替换前会校验内容与元数据。",
        "compressionAnalysis": "空间分析", "compressionScanNow": "立即扫描", "compressionScanPrompt": "选择文件夹并扫描，查看可安全压缩的文件。",
        "compressionCandidates": "待压缩文件", "compressionAlreadyCompressed": "已压缩文件", "compressionSpaceSaved": "已节省空间",
        "compressionViewAllCompressed": "查看全部 %d 个已压缩文件", "compressionCompressedListTitle": "已压缩文件",
        "compressionPreviousPage": "上一页", "compressionNextPage": "下一页",
        "compressionSearchFiles": "搜索文件路径", "compressionNoMatchingFiles": "没有匹配的文件", "compressionClose": "关闭",
        "compressionSortBy": "排序", "compressionSortLogicalSize": "逻辑大小（从大到小）", "compressionSortActualSize": "实际大小（从大到小）",
        "compressionUses": "实际占用 %@", "compressionLogical": "逻辑大小 %@", "compressionSizeDetail": "逻辑 %@ · 实际 %@", "compressionCompressFiles": "压缩 %d 个文件",
        "compressionRestoreFiles": "恢复 %d 个文件", "compressionCompressResult": "已压缩 %d 个文件，节省 %@；跳过 %d 个，失败 %d 个。",
        "compressionRestoreResult": "已恢复 %d 个文件，失败 %d 个。", "compressionCompressing": "正在压缩文件…", "compressionRestoring": "正在恢复文件…",
        "compressionFailedFile": "未处理：%@", "compressionRecoveryPreserved": "已保留原文件用于恢复：%@",
        "compressionErrorNoFolder": "请先选择文件夹。", "compressionErrorFolderUnavailable": "所选文件夹不可用。", "compressionErrorFileSystem": "所选文件夹使用 %@ 文件系统；透明压缩需要 APFS 或 HFS+。",
        "compressionErrorMonitoringUnavailable": "无法启动文件夹变化监控。请重新启用定期自动压缩。",
        "compressionErrorScan": "无法扫描文件夹：%@", "compressionErrorFileChanged": "文件在扫描后发生了变化。",
        "compressionErrorUnavailable": "macOS 未能压缩此文件。", "compressionErrorVerification": "压缩副本与原文件校验不一致。",
        "compressionErrorCommand": "macOS 压缩命令失败：%@", "compressionErrorCoordination": "无法安全协调文件访问：%@", "compressionErrorFileInUse": "文件正被其他进程使用，已跳过。", "compressionErrorReplacement": "无法原子替换原文件。",
        "compressionFolderIssue": "%@：%@"
        ,
        "screenCapture": "截屏与贴图", "screenCaptureSubtitle": "使用可自定义快捷键智能识别窗口和界面元素边界，支持贴图、OCR、标注与低资源定时截屏。",
        "scScreenshotDisabled": "截图功能已停用，请在首页重新启用。",
        "scRecording": "屏幕录制", "scRecordingStart": "开始录制", "scRecordingStop": "停止录制", "scRecordingPause": "暂停录制", "scRecordingResume": "继续录制", "scRecordingCancel": "取消录制", "scRecordingOpenFolder": "打开录制文件夹", "scRecordingFormat": "格式", "scRecordingCaptureMode": "录制范围", "scRecordingArea": "框选区域", "scRecordingFullscreen": "全屏", "scRecordingApplication": "应用窗口", "scRecordingFPS": "帧率", "scRecordingFPSValue": "%d 帧/秒", "scRecordingCursor": "包含鼠标光标", "scRecordingSystemAudio": "录制系统声音", "scRecordingEncoder": "编码器", "scRecordingEncoderH264": "H.264（兼容性更好）", "scRecordingEncoderHEVC": "HEVC（文件更小）", "scRecordingMicrophone": "录制麦克风", "scRecordingEchoCancellation": "回声消除", "scRecordingMicTrackHint": "麦克风将保存为独立音轨，方便后期剪辑时单独调整音量。", "scRecordingMicPermissionRequired": "需要麦克风权限才能录制麦克风。", "scRecordingAudioMode": "纯音频", "scRecordingAudioFormat": "音频格式", "scRecordingAudioFormatAAC": "AAC", "scRecordingAudioFormatALAC": "ALAC（无损）", "scRecordingAudioFormatFLAC": "FLAC（无损）", "scRecordingAudioQuality": "音质", "scRecordingAudioQualityNormal": "标准 - 128Kbps", "scRecordingAudioQualityGood": "良好 - 192Kbps", "scRecordingAudioQualityHigh": "高 - 256Kbps", "scRecordingAudioQualityExtreme": "极高 - 320Kbps", "scRecordingWithAlpha": "录制透明通道（HEVC With Alpha）", "scRecordingHDR": "录制 HDR（macOS 15+）", "scRecordingHighRes": "Retina 原生分辨率", "scRecordingPixelFormat": "像素格式", "scRecordingPixelAuto": "默认", "scRecordingPixelYUV420p8v": "YUV 4:2:0 8-bit（视频）", "scRecordingPixelYUV420p8f": "YUV 4:2:0 8-bit（全幅）", "scRecordingPixelYUV420p10v": "YUV 4:2:0 10-bit（视频）", "scRecordingPixelYUV420p10f": "YUV 4:2:0 10-bit（全幅）", "scRecordingPixelBGRA": "BGRA 32-bit", "scRecordingBackground": "窗口背景", "scRecordingBackgroundWallpaper": "保留桌面壁纸", "scRecordingBackgroundClear": "透明", "scRecordingBackgroundBlack": "黑色", "scRecordingBackgroundWhite": "白色", "scRecordingBackgroundRed": "红色", "scRecordingBackgroundGreen": "绿色", "scRecordingBackgroundYellow": "黄色", "scRecordingBackgroundOrange": "橙色", "scRecordingBackgroundGray": "灰色", "scRecordingBackgroundBlue": "蓝色", "scRecordingBackgroundCustom": "自定义", "scRecordingCustomBackground": "自定义颜色（#RRGGBB）", "scRecordingVideoQuality": "画质", "scRecordingQualityLow": "低", "scRecordingQualityMedium": "中", "scRecordingQualityHigh": "高", "scRecordingCountdown": "录制前倒计时（秒）", "scRecordingAutoStopMinutes": "定时停止（分钟，0 为关闭）", "scRecordingRemuxAudio": "将麦克风混入主音轨", "scRecordingRemuxHint": "关闭后系统声音与麦克风将保存为两条独立音轨，方便后期分别调整。", "scRecordingMicDevice": "麦克风设备", "scRecordingDucking": "录制时压低系统音量", "scRecordingDuckingMin": "弱", "scRecordingDuckingMid": "中", "scRecordingDuckingMax": "强", "scRecordingHighlightMouse": "鼠标点击高亮", "scRecordingHideDesktopFiles": "隐藏桌面文件", "scRecordingHideControlCenter": "隐藏控制中心图标", "scRecordingIncludeMenuBar": "录制包含菜单栏", "scRecordingExcludeSelf": "录制时排除本应用窗口", "scRecordingPreventSleep": "录制期间防止休眠", "scRecordingShowPreview": "录制完成后显示快捷操作卡片", "scRecordingShowController": "录制时显示悬浮控制条", "scRecordingPresenterOverlayDelay": "演示者叠加保护延迟（秒）", "scRecordingBlocklist": "应用黑名单", "scRecordingBlocklistHint": "全屏/区域录制时将排除所选应用；录制开始后才启动的应用无法排除。", "scRecordingHotKeys": "录制快捷键", "scRecordingHotKeyStop": "停止录制", "scRecordingHotKeyPauseResume": "暂停/继续", "scRecordingHotKeyStartAudio": "按所选声源录音", "scRecordingHotKeyStartScreen": "录制当前屏幕", "scRecordingHotKeyStartWindow": "录制最前窗口", "scRecordingHotKeyStartArea": "框选区域录制", "scRecordingHotKeySaveFrame": "保存当前帧", "scRecordingHotKeyMagnifier": "屏幕放大镜开关", "scRecordingHotKeyOff": "未设置", "scRecordingCameraPermissionRequired": "需要摄像头权限才能使用摄像头或移动设备。", "scRecordingDeviceNotFound": "未找到所选设备。", "scRecordingNoAudio": "没有录到任何音频。", "scRecordingCompletedTitle": "录制完成", "scRecordingCompletedBody": "文件已保存：%@", "scRecordingSaveFailedTitle": "保存失败", "scRecordingSaveFailedBody": "%@", "scRecordingMixingTitle": "正在处理", "scRecordingMixingBody": "正在混音音轨…", "scRecordingFrameSaved": "已保存当前帧", "scRecordingFrameSavedBody": "截图已保存：%@", "scRecordingNoCameras": "未找到摄像头", "scRecordingDeviceLocked": "请解锁设备", "scRecordingEncoderWarningTitle": "编码器警告", "scRecordingEncoderWarningBody": "VideoToolbox 硬件 H.264 编码器不支持当前分辨率。继续使用软件编码会显著增加 CPU 占用。\n\n是否改用 H.265？", "scRecordingEncoderWarningSwitch": "改用 H.265", "scRecordingEncoderWarningContinue": "继续使用 H.264", "scRecordingAudioOnlyHint": "纯音频模式将系统声音（和可选的麦克风）录成音频文件，不录制画面。", "scRecordingSubtitle": "屏幕、窗口与区域录制，支持系统声音与麦克风、摄像头叠加和 iPhone/iPad 录制。", "scRecordingVideoGroup": "画面", "scRecordingAudioGroup": "声音", "scRecordingBehaviorGroup": "录制行为", "scRecordingOutputGroup": "输出", "scRecordingCameraRow": "摄像头", "scRecordingDeviceRow": "iPhone / iPad", "scRecordingCameraHint": "全屏或区域录制时，放在录制范围内的摄像头和设备预览可以一起录入。", "scRecordingStartDeviceRecording": "录制设备画面", "scRecordingToggleShortcut": "主快捷键", "scRecordingAlphaHint": "开启透明通道后将强制使用 HEVC 编码与 MOV 容器。", "scSecondsValue": "%d 秒", "scRecordingCountdownValue": "录制前倒计时：%d 秒", "scRecordingAutoStopValue": "定时停止：%d 分钟（0 为关闭）", "scRecordingPresenterOverlayDelayValue": "演示者叠加保护延迟：%d 秒", "scRecordingCamera": "摄像头与设备", "scRecordingStopDeviceRecording": "停止设备录制", "scRecordingEditHotKey": "设置", "scRecordingClearHotKey": "清除快捷键", "scRecordingBlocklistEmpty": "当前没有可排除的应用。", "scDelayedCaptureShortcut": "延迟截图快捷键", "scDelayedCapture": "延迟截图", "scDelayedCaptureHint": "倒计时结束后自动打开截图选区。", "scDelayedCaptureSeconds": "延迟秒数", "scDelayedCaptureSecondsHint": "倒计时结束后立即框选", "scDelayedCaptureCancel": "取消", "scRecordingMicLevel": "麦克风电平", "scRecordingCancelArmed": "再次点击确认取消录制", "scRecordingGIFFPS": "GIF 帧率", "scRecordingGIFWidth": "GIF 最大宽度", "scRecordingGIFWidthValue": "%d px", "scRecordingPrepare": "准备录制", "scRecordingAspectHorizontal": "16:9 横屏", "scRecordingAspectVertical": "9:16 竖屏", "scRecordingShowPrepareBar": "录制前显示准备工具条", "updateTranslocationTitle": "请将 MacPilot 移到「应用程序」文件夹", "updateTranslocationBody": "MacPilot 正在从临时的隔离位置运行，辅助功能、屏幕录制和自动化等授权会因此反复失效。请退出应用，将它拖入「应用程序」文件夹后重新打开。", "scRecordingIdle": "未录制", "scRecordingPreparing": "准备中…", "scRecordingActive": "录制中 %@", "scRecordingPaused": "已暂停 %@", "scRecordingStopping": "正在保存…", "scRecordingLastFile": "最近录制：%@", "scRecordingExportGIF": "导出 GIF", "scRecordingConvertingGIF": "正在生成 GIF…", "scRecordingActions": "录制快捷操作", "scOpen": "打开",
        "scRecordingPermissionRequired": "需要屏幕录制权限才能录制屏幕。", "scRecordingNoDisplay": "没有可录制的显示器。", "scRecordingAlreadyRunning": "屏幕录制已经在进行中。", "scRecordingNotRunning": "当前没有进行中的屏幕录制。", "scRecordingWriterFailed": "无法创建录制文件。", "scRecordingNoVideoFrames": "没有收到可用的视频帧。", "scRecordingStreamFailed": "屏幕录制失败：%@", "scRecordingUnknownError": "屏幕录制失败，请重试。", "scRecordingGIFSourceUnavailable": "无法读取要转换的录制文件。", "scRecordingGIFNoFrames": "录制文件没有可用于 GIF 的画面。", "scRecordingGIFDestinationUnavailable": "无法创建 GIF 输出文件。", "scRecordingGIFFailed": "无法生成 GIF 文件。",
        "scSmartCapture": "智能截图", "scSmartCaptureHint": "移动鼠标自动识别窗口或界面元素，单击截图，Esc 或右键取消。",
        "scSmartCaptureNow": "开始截图", "scAreaCaptureNow": "区域框选截图", "scApplicationWindowCaptureNow": "应用窗口框选截图", "scFullscreenCaptureNow": "全屏截图", "scActiveWindowCaptureNow": "当前窗口截图", "scAreaAnnotateNow": "区域截图并标注", "scOCRCaptureNow": "区域截图并 OCR", "scScrollingCaptureNow": "滚动长截图", "scObjectCutoutNow": "抠图截图", "scEditShortcuts": "修改截图快捷键", "scEnableSmartCapture": "启用全局快捷键", "scChangeShortcut": "修改快捷键",
        "scShortcutModes": "截图快捷入口", "scStartMode": "开始", "scSmartCaptureShortcut": "智能元素截图快捷键", "scAreaCaptureShortcut": "区域框选截图快捷键", "scRepeatAreaShortcut": "重复上次区域快捷键", "scApplicationWindowShortcut": "应用窗口截图快捷键", "scFullscreenCaptureShortcut": "全屏截图快捷键", "scActiveWindowCaptureShortcut": "当前窗口截图快捷键", "scAreaAnnotateShortcut": "区域截图并标注快捷键", "scOCRShortcut": "OCR 截图快捷键", "scScrollingShortcut": "滚动长截图快捷键", "scObjectCutoutShortcut": "抠图截图快捷键", "scPinCaptureShortcut": "剪贴板贴图快捷键", "scPostSelectionPinShortcut": "框选后贴图快捷键",
        "scRepeatArea": "重复上次区域", "scNoLastArea": "还没有可重复的区域截图。",
        "scSmartCaptureAccessibilityRequired": "智能截图需要辅助功能权限。请在设置中明确点击授权后再试。",
        "scPinAfterSmartCapture": "截图后自动贴图", "scPinCornerStyle": "贴图边角", "scPinCornerRounded": "圆角", "scPinCornerSquare": "直角", "scPinCornerStyleHint": "只改变贴图窗口自身的四个角，截图文件与图床上传的内容都不受影响；切换后已经贴出来的图会立即跟着变形。", "scSaveAfterCapture": "截图后自动保存到本地", "scSaveAfterCaptureHint": "自动完成时按下方文件夹、格式和质量保存。模式单独设置优先。手动点“保存”总会写入文件。", "scCopyAfterCapture": "截图后复制到剪贴板", "scShowQuickAccess": "截图后显示快捷操作", "scQuickAccessTitle": "截图快捷操作", "scQuickAccessHint": "快捷卡片支持复制、编辑、保存和贴图。可单独设置按钮、快捷键与双指滑动。", "scPostCapturePerMode": "按截图模式设置后处理", "scPostCapturePerModeHint": "自动截图和“按设置完成”使用这里的动作。普通选区按回车复制，标注时按回车完成，滚动截图按回车开始拼接。单独点复制、保存或贴图只执行该动作。", "scPostCaptureModeLabel": "截图模式", "scPostCaptureFollowGlobal": "跟随全局设置", "scPostCaptureFollowGlobalHint": "%@ 当前使用全局开关。取消勾选即可单独配置该模式。", "scPostCaptureOpenAnnotation": "截图后打开标注", "scPostCaptureModeArea": "区域截图", "scPostCaptureModeApplicationWindow": "应用窗口截图", "scPostCaptureModeActiveWindow": "当前窗口截图", "scPostCaptureModeFullscreen": "全屏截图", "scPostCaptureModeSmartElement": "智能元素截图", "scPostCaptureModeScrolling": "滚动截图", "scPostCaptureModeOther": "其他截图", "scCaptureAreaUnavailable": "上次选择的区域已不可用。", "scCaptureCoordinateUnavailable": "无法定位鼠标所在显示器，请重试。", "scCaptureOutsideDisplay": "所选区域不在显示器范围内。", "scCaptureMultiDisplayAllocationFailed": "无法创建跨显示器截图。", "scCaptureMultiDisplayCompositionFailed": "无法合成跨显示器截图。", "scCaptureTimedOut": "屏幕截图等待画面超时。", "scCapturePreparationTimedOut": "截图准备超时，请重试。", "scCaptureCancelled": "屏幕截图已取消。", "scCaptureAlreadyFinished": "屏幕截图会话已结束。", "scCaptureInvalidFrame": "屏幕录制服务返回了无效画面。", "scActiveWindowUnavailable": "没有找到当前应用窗口。",
        "scImageHosting": "图床上传", "scImageHostingHint": "仅在点击截图工具栏或贴图右键菜单的上传按钮时提交图片。支持 GitHub/Gitee，图片会先写入临时磁盘并分块上传，不会自动上传。", "scImageHostingEnable": "启用手动上传", "scImageHostingProvider": "代码托管平台", "scImageHostingGitHub": "GitHub", "scImageHostingGitee": "Gitee", "scImageHostingRepository": "仓库", "scImageHostingRepositoryOwnerPlaceholder": "所有者（例如 misswell）", "scImageHostingRepositoryNamePlaceholder": "仓库名称（例如 images）", "scImageHostingRepositoryHint": "填写有写入权限的仓库。仅在点击上传时提交当前图片，不会自动上传。", "scImageHostingBranch": "分支", "scImageHostingBranchPlaceholder": "main", "scImageHostingDirectory": "图片目录", "scImageHostingDirectoryPlaceholder": "screenshots（可留空表示根目录）", "scImageHostingInvalidRepository": "请填写有效的仓库所有者、仓库名称、分支和目录。", "scImageHostingNotConfigured": "图床上传尚未配置。", "scImageHostingMissingCredential": "请先保存当前平台的访问 Token。", "scImageHostingUploadInProgress": "已有图片正在上传，请稍候。", "scImageHostingFileUnavailable": "找不到要上传的截图文件。", "scImageHostingUnsupportedFile": "只能上传图片文件。", "scImageHostingFileWriteFailed": "无法准备要上传的图片文件。", "scImageHostingRequestFailed": "图床请求失败：%@", "scImageHostingServerRejected": "图床服务返回 HTTP %d：%@", "scImageHostingServerRejectedDefaultMessage": "图床服务拒绝了上传。", "scImageHostingInvalidResponse": "图床服务返回了无效响应。", "scImageHostingNoPublicURL": "图床响应中没有公开图片链接。", "scImageHostingToken": "访问 Token（仅存钥匙串）", "scImageHostingTokenPlaceholder": "输入 GitHub/Gitee Token", "scImageHostingTokenSave": "保存 Token", "scImageHostingTokenClear": "清除 Token", "scImageHostingTokenStored": "Token 已保存到钥匙串", "scImageHostingTokenNotStored": "未设置 Token", "scImageHostingCredentialSaveFailed": "无法将访问 Token 保存到钥匙串。", "scImageHostingConfiguredHint": "仅在点“上传”后发送图片。若期间复制了新内容，上传完成后可手动复制链接。", "scImageHostingUpload": "上传图片", "scImageHostingUploading": "正在上传图片…", "scImageHostingPreparing": "正在准备图片…", "scImageHostingUploadProgress": "已上传 %d%%", "scImageHostingFinalizing": "正在确认上传结果…", "scImageHostingUploadSuccess": "上传成功", "scImageHostingUploadSuccessMessage": "上传成功，图片链接已复制到剪贴板：%@", "scImageHostingLastError": "最近一次上传失败：%@", "scImageHostingUploadFailed": "图床上传失败", "scImageHostingUploadFailureMessage": "上传失败：%@",
        "scImageHostingTokenGuideGitHub": "获取方法：打开 GitHub → Settings → Developer settings → Personal access tokens → Fine-grained tokens，新建仅授权该仓库的 Token，再把 Repository permissions → Contents 设为 Read and write。Token 只用于写入上面的仓库，并保存在本机钥匙串。",
        "scImageHostingTokenGuideGitee": "获取方法：打开 Gitee → 设置 → 私人令牌 → 生成新令牌，勾选 projects 权限后复制令牌（只显示一次）。Token 只用于写入上面的仓库，并保存在本机钥匙串。",
        "scImageHostingTokenOpenSettings": "在 %@ 创建 Token",
        "scShortcutHint": "裸键仅支持 F1–F20；字母、数字和其他普通键请至少加 Command、Option、Control 或 Shift。Esc 不能作为截图快捷键。",
        "scShortcutReserved": "Esc 保留用于取消框选，不能设为截图快捷键。",
        "scShortcutModifierRequired": "字母、数字和普通键必须带至少一个修饰键。",
        "scShortcutRegistrationFailed": "快捷键注册失败，可能已被系统或其他应用占用；已保留原快捷键。", "scShortcutDuplicate": "该快捷键已分配给 %@，请换一个组合键。", "scShortcutUsedByScreenshot": "该快捷键已被截图入口使用，请换一个组合键。",
        "scShortcutSystemConflict": "该组合键已被 macOS 截图快捷键占用，请换一个组合键，或在系统设置中关闭冲突项。",
        "scSystemShortcutArea": "与 macOS 的区域截图快捷键冲突",
        "scSystemShortcutFullscreen": "与 macOS 的全屏截图快捷键冲突",
        "scSystemShortcutOptions": "与 macOS 的截图工具快捷键冲突",
        "scOpenKeyboardSettings": "打开系统键盘快捷键设置",
        "scRecordShortcut": "点击后按下快捷键…", "scResetShortcut": "恢复默认（%@）", "scConfirm": "确认", "scPin": "贴图",
        "scSmartCaptureResources": "空闲时仅监听自定义快捷键，不采集屏幕、不轮询；OCR 与标注仅在使用时加载。智能元素识别需要辅助功能权限。",
        "scPinTitle": "MacPilot 贴图", "scShare": "分享", "scShareFailed": "无法准备分享文件。", "scCopy": "复制", "scAnnotate": "标注", "scClose": "关闭", "scReveal": "在访达中显示", "scDelete": "删除", "scOCR": "OCR", "scEditMedia": "编辑", "scMediaEditor": "媒体编辑", "scMediaGIFEditorHint": "GIF 暂不支持裁剪；你可以打开文件或在访达中查看。", "scMediaTrimStart": "开始", "scMediaTrimEnd": "结束", "scMediaExportTrim": "导出裁剪片段", "scMediaExporting": "正在导出…", "scMediaExported": "已导出：%@", "scMediaInvalidTrimRange": "裁剪范围无效，至少保留 0.25 秒。", "scMediaExporterUnavailable": "当前视频格式无法导出。", "scMediaExportFailed": "媒体导出失败。", "scScrollingSample": "采集当前画面", "scScrollingRetry": "未找到重叠内容。请向上滚回上一画面，再小幅向下滚动；本帧尚未加入长截图。", "scScrollingTitle": "滚动长截图", "scScrollingHint": "选择移动的正文区域，沿同一方向滚动；侧边预览显示已拼接内容。结束后点击“完成”。", "scScrollingFrames": "已拼接 %d 帧", "scScrollingPreview": "长截图预览", "scScrollingCaptured": "已拼接", "scScrollingSyncing": "同步中", "scScrollingPaused": "已暂停", "scScrollingHeight": "高度 %d px", "scScrollingLimit": "采样已达内存上限，继续滚动不会再拼接；请点击“完成”。", "scScrollingStitching": "正在拼接…", "scObjectCutoutFailed": "抠图失败：%@", "scClipboardImageUnavailable": "剪贴板中没有可贴图的图片。",
        "scHistory": "截图与媒体历史", "scHistoryEmpty": "还没有截图、视频或 GIF 记录。", "scHistoryScreenshot": "截图", "scHistoryVideo": "视频", "scHistoryGIF": "GIF", "scScrollingStitchFailed": "无法拼接滚动截图。请减少滚动幅度后重试。", "scObjectCutoutNoForeground": "没有检测到前景对象。", "scObjectCutoutMaskFailed": "无法生成前景蒙版。",
        "scOCRNoText": "未识别到文字。", "scOCRFailed": "文字识别失败。", "scOCRCopied": "OCR 文字已复制", "scOK": "好",
        "scAnnotateTitle": "MacPilot 标注", "scAnnotationTool": "工具", "scAnnotationRectangle": "矩形",
        "scAnnotationArrow": "箭头", "scAnnotationFilledRectangle": "填充矩形", "scAnnotationEllipse": "椭圆", "scAnnotationLine": "直线", "scAnnotationBlur": "模糊", "scAnnotationSpotlight": "聚光灯", "scAnnotationCounter": "计数器", "scAnnotationHighlighter": "荧光笔", "scAnnotationPencil": "铅笔", "scAnnotationWatermark": "水印", "scAnnotationCrop": "裁剪", "scAnnotationText": "文字", "scUndo": "撤销", "scRedo": "重做", "scCopyAndClose": "复制并关闭", "scClearAnnotations": "清除标注", "scCancel": "取消",
        "scDone": "完成", "scAnnotationTextTitle": "标注文字", "scAnnotationWatermarkTitle": "添加水印", "scText": "文字", "scAdd": "添加", "scAnnotationWheelHint": "滚轮调整粗细；按住 Option + 滚轮调整透明度", "scAnnotationStyleValue": "粗细 %d · 透明度 %d%%", "scAnnotationLineWidth": "线宽", "scAnnotationOpacity": "透明度", "scAnnotationColor": "颜色", "scAnnotationFill": "填充", "scAnnotationLineStyle": "线型", "scAnnotationLineSolid": "实线", "scAnnotationLineDashed": "虚线", "scAnnotationLineDotted": "点线", "scAnnotationHideOptions": "收起编辑选项",
        "scAnnotationEraser": "橡皮擦", "scToolDragBar": "拖动工具栏", "scToolPickVariant": "选择样式", "scToolOCR": "识别文字", "scToolAnnotate": "标注", "scToolFinish": "完成并继续", "scToolSave": "保存截图", "scToolMore": "更多操作", "scToolSize": "大小", "scToolClearAll": "全部清除", "scToolRoundedCorners": "圆角截图", "scToolShadow": "阴影或边框", "scToolRefresh": "刷新截图", "scToolReselect": "重新选择", "scAdjustSelection": "调整选区",
        "scOutputFolder": "保存文件夹", "scNoFolder": "尚未选择文件夹", "scChooseFolder": "选择文件夹…",
        "scCaptureAllDisplays": "定时截取所有显示器，分别保存", "scCaptureAllDisplaysHint": "此选项仅用于定时截图。单次全屏截图使用鼠标所在的显示器。",
        "scShowCursor": "在定时和单次全屏截图中包含鼠标光标",
        "scSchedule": "截屏计划", "scEnableCapture": "启用定时截屏", "scCaptureNow": "立即截屏",
        "scBusyHours": "忙时时段", "scStart": "开始", "scEnd": "结束",
        "scBusyHoursHint": "设置忙时（工作时段）的范围。忙时和闲时可分别设置不同截屏间隔。开始等于结束表示无忙时时段。",
        "scBusyInterval": "忙时间隔", "scIdleInterval": "闲时间隔",
        "scCurrentInterval": "当前间隔：%d 分钟", "scMinutesValue": "%d 分钟",
        "scQuality": "画质与压缩", "scFormat": "图片格式",
        "scFormatHEIC": "HEIC", "scFormatJPEG": "JPEG", "scFormatPNG": "PNG",
        "scCompressionQuality": "压缩质量", "scQualityHint": "HEIC 在 60%–80% 时肉眼几乎无损且体积远小于 PNG。数值越低体积越小，越高画质越好。",
        "scRetention": "自动清理", "scRetentionDisabled": "不自动清理", "scRetentionDays": "保留 %d 天",
        "scRetentionHint": "只清理到期且仍由 MacPilot 管理的定时截图。手动保存的文件保留。设为 0 可关闭自动清理。",
        "scStatus": "状态", "scPermissionRequired": "需要屏幕录制权限才能截屏。",
        "scCompositeMissingDisplays": "截图不完整：缺少显示器 {displays}。",
        "scCompositeCropFailed": "无法从显示器 {display} 获取截图区域。",
        "scCompositeEmpty": "截图为空，未生成图片。",
        "scCompositeSizeMismatch": "截图尺寸异常：预期 {expected}，实际 {actual}。",
        "qaArtifactPreparing": "正在写入截图文件…",
        "qaArtifactFailed": "截图文件写入失败。",
        "qaArtifactFallback": "自动保存失败，已保留临时截图。",
        "qaClipboardFailed": "无法复制到剪贴板。",
        "qaDeleteFailed": "无法删除截图。",
        "scGrantPermission": "授权屏幕录制…", "scOpenPermissionSettings": "打开屏幕录制设置",
        "scResetPermission": "重置权限并退出", "scResettingPermission": "正在重置…",
        "scPermissionRecoveryHint": "如果系统设置中已经允许但仍无法截屏，请重置旧的屏幕录制授权记录。",
        "scPermissionRestartHint": "授权后会自动恢复，无需重启 MacPilot；如果仍无法截屏，请重置权限并退出。",
        "scPermissionResetFailed": "无法重置屏幕录制权限：%@", "scPermissionResetStatus": "tccutil 退出状态：%d",
        "scStatusRunning": "运行中", "scCaptureCount": "截屏次数", "scScreenshotCount": "截图数量",
        "scDiskUsage": "输出文件夹占用", "scLastCapture": "上次截屏", "scLastSize": "上次大小",
        "scNextCapture": "下次截屏：%@", "scYes": "是", "scNo": "否",
        "pictureInPicture": "画中画", "pictureInPictureSubtitle": "将任意窗口或窗口区域变成跨 Space 的实时悬浮面板。",
        "pipCaptureFocused": "捕获当前窗口", "pipCloseAll": "关闭全部画中画",
        "pipNoSessions": "还没有画中画窗口", "pipNoSessionsDetail": "使用设置中的全局快捷键捕获当前窗口，或使用下方按钮开始。",
        "pipCreate": "创建", "pipShowHide": "显示与隐藏", "pipFocus": "聚焦", "pipZoom": "缩放",
        "pipGeneral": "通用", "pipWindowBehavior": "窗口行为", "pipPanelUI": "面板 UI", "pipCapture": "捕获", "pipMedia": "媒体", "pipDetection": "检测", "pipPatches": "补丁",
        "pipGlobalShortcut": "全局快捷键", "pipGlobalShortcutHint": "当前为 %@；在其他 App 中使用需要辅助功能权限。加 Shift 可选择窗口区域。",
        "pipShortcutModifier": "组合键", "pipShortcutKey": "触发键",
        "pipShortcutCommandOption": "Option + Command", "pipShortcutCommandControl": "Control + Command", "pipShortcutControlOption": "Control + Option", "pipShortcutCommandControlOption": "Control + Option + Command",
        "pipShowMenuBarIcon": "显示菜单栏图标", "pipCheatSheet": "快捷键速查",
        "pipCheatSheetBody": "%@ 捕获窗口 · %@ + Shift 选择区域 · %@ 双击快速区域 · 滚轮缩放 · ⌘+滚轮平移 · Backspace 关闭 · 空格快速查看 · +/- 缩放 · ⌘ 双击重置缩放",
        "pipPosition": "位置", "pipPositionTopLeft": "左上", "pipPositionTopRight": "右上", "pipPositionBottomLeft": "左下", "pipPositionBottomRight": "右下",
        "pipAutoHide": "悬停时自动隐藏", "pipAutoHideHint": "鼠标移到面板上时淡出，让你操作后面的窗口；移开后恢复。",
        "pipClickToFocus": "点击聚焦源窗口", "pipClickToFocusHint": "单击画中画面板将源窗口带到前台。",
        "pipSourceFocused": "源窗口获得焦点时", "pipDoNothing": "不处理", "pipHidePanel": "隐藏面板", "pipClosePanel": "关闭面板",
        "pipFullscreenSpaces": "显示在全屏 Space", "pipMultiWindow": "多窗口模式", "pipMultiWindowHint": "允许同时捕获多个不同窗口，每个窗口拥有自己的画中画面板。",
        "pipShowHoverHints": "显示悬停提示", "pipDimOnHover": "悬停时调暗", "pipBlur": "模糊", "pipCornerRadius": "圆角", "pipQuickLook": "按空格快速查看源窗口",
        "pipFrameRate": "帧率", "pipFrameRateHint": "帧率越低越省 CPU；终端通常 1–5 fps，视频可用 30–60 fps。", "pipEnhanceContrast": "增强对比度", "pipQuickRegion": "启用 %@ 双击快速区域捕获", "pipAspectLimit": "区域宽高比上限",
        "pipMediaControls": "启用媒体控制", "pipSeekBar": "显示进度与方向键控制", "pipSpacePlayPause": "空格播放 / 暂停", "pipYoutubeCaptions": "YouTube 字幕按钮",
        "pipDetectionThreshold": "空闲/变化检测阈值", "pipSensitiveDetection": "敏感检测", "pipDetectionScript": "检测脚本", "pipDetectionScriptHint": "事件触发时运行 shell。环境变量：PIPIRI_EVENT、PIPIRI_APP、PIPIRI_BUNDLE_ID、PIPIRI_WINDOW_ID。", "pipScriptTimeout": "脚本超时",
        "pipPatchesTitle": "离屏渲染修复", "pipPatchesBody": "部分浏览器或 Electron 应用在窗口被遮挡后会暂停渲染。为应用启用修复后，MacPilot 会用后台渲染参数重新启动它；应用包体不会被修改。",
        "pipPatchesNoApps": "没有检测到支持的浏览器或 Electron 应用。", "pipPatchRunning": "正在运行", "pipPatchRelaunch": "使用修复参数重新启动", "pipPatchAutoApply": "自动保持修复生效", "pipPatchAutoApplyHint": "启用的应用正常启动时，MacPilot 会将它重新启动一次并附加离屏渲染参数。关闭开关即可撤销；下次正常启动不会再应用。", "pipPatchFailed": "无法应用离屏渲染修复", "pipPatchDetails": "详细信息", "pipPatchDetailsBody": "此修复使用 Chromium/Electron 官方支持的启动参数。应用当前正在运行时，需要先退出再重新启动，未保存的内容可能丢失，因此只有点击按钮或启用自动应用时才会执行。",
        "pipCustomPatchTitle": "自定义合成器应用", "pipCustomPatchBody": "Firefox、kitty 和 Ghostty 没有后台渲染启动参数。MacPilot 可以在备份原 App 后，为其主程序注入一个独立的轻量组件，使 AppKit 始终报告窗口可见。", "pipCustomPatchNoApps": "没有检测到可补丁的自定义合成器应用。", "pipCustomPatchWarning": "补丁会修改并重新签名第三方 App，可能使它重新请求屏幕录制、辅助功能等权限。操作前必须退出目标 App；原始 App 会保存在 MacPilot 的 Application Support 中并可随时恢复。", "pipPatchInstall": "安装补丁", "pipPatchRestore": "恢复原版", "pipPatchInstalled": "补丁已安装", "pipPatchQuitFirst": "请先退出 App", "pipPatchUpdateDetected": "检测到更新，可重新安装补丁", "pipPatchConfirmTitle": "修改并重新签名这个 App？", "pipPatchConfirmBody": "MacPilot 会先完整备份原 App，再注入离屏渲染组件并使用临时签名重新签名。此操作可能让 macOS 再次询问权限。", "pipRestoreConfirmTitle": "恢复原始 App？", "pipRestoreConfirmBody": "MacPilot 会用安装补丁前保存的完整备份替换当前 App。请确认目标 App 已退出。", "pipPatchAnotherApp": "补丁另一个 App…", "pipPatchRemoveCustom": "从列表移除", "choose": "选择",
        "pipPermissionRequired": "需要屏幕录制权限才能创建画中画。", "pipGrantPermission": "授权屏幕录制…", "pipOpenSettings": "打开设置",
        "pipMediaPaused": "媒体已暂停", "pipBack5Seconds": "后退 5 秒", "pipForward5Seconds": "快进 5 秒", "pipToggleCaptions": "切换字幕", "pipPause": "暂停", "pipPlay": "播放",
        "pipAccessibilityRequired": "需要辅助功能权限才能在其他 App 中拦截全局快捷键。", "pipGrantAccessibility": "授权辅助功能…", "pipOpenAccessibility": "打开辅助功能设置",
        "windowSwitcher": "窗口切换", "windowSwitcherTitle": "窗口切换器", "windowSwitcherSubtitle": "使用 ⌥Tab 在所有应用窗口之间快速切换。按住 Option 连续切换，松开后聚焦选中的窗口。",
        "windowSwitcherShortcut": "⌥Tab",
        "windowSwitcherIncludeMinimized": "显示最小化窗口", "windowSwitcherIncludeHidden": "显示已隐藏应用的窗口",
        "windowSwitcherShowThumbnails": "显示窗口缩略图（需要屏幕录制权限）", "windowSwitcherShowTitles": "显示窗口标题",
        "windowSwitcherShowIconsOnly": "仅显示应用图标", "windowSwitcherPreviewSize": "预览图大小",
        "windowSwitcherPreviewSmall": "小", "windowSwitcherPreviewMedium": "中", "windowSwitcherPreviewLarge": "大",
        "windowSwitcherAccessibilityRequired": "窗口切换需要辅助功能权限，才能读取和聚焦其他应用的窗口。",
        "windowSwitcherGrantAccessibility": "授权辅助功能…", "windowSwitcherAccessibilityReady": "辅助功能权限已就绪",
        "windowSwitcherTestNow": "立即显示窗口切换器", "windowSwitcherNoWindows": "当前没有可切换的窗口。",
        "windowSwitcherMerge": "合并窗口",
        "windowSwitcherMergeHint": "把指定应用的多个窗口在窗口切换器中折叠为一个卡片，不改变应用实际窗口。",
        "windowSwitcherAutoMerge": "自动合并窗口",
        "windowSwitcherAddMergeApp": "添加应用…",
        "windowSwitcherNoMergeApps": "尚未添加合并应用",
        "windowSwitcherMergeNow": "合并窗口",
        "windowSwitcherNotRunning": "未运行",
        "windowSwitcherRemove": "移除",
        "smoothScrolling": "平滑滚动", "smoothScrollingSubtitle": "把鼠标滚轮转换成类似触控板的连续平滑滚动，保留必要的精准控制。",
        "smoothScrollingReverseSection": "鼠标反向", "smoothScrollingReverseSectionHint": "独立于平滑滚动，关闭平滑滚动不会关闭鼠标反向。",
        "smoothScrollingReverseEnable": "启用鼠标反向",
        "smoothScrollingVertical": "垂直平滑", "smoothScrollingHorizontal": "水平平滑", "smoothScrollingReverse": "反转方向",
        "smoothScrollingReverseVertical": "反转垂直方向", "smoothScrollingReverseHorizontal": "反转水平方向",
        "smoothScrollingStep": "最短步长", "smoothScrollingSpeed": "速度增益", "smoothScrollingDuration": "持续时长",
        "smoothScrollingDeadZone": "死区", "smoothScrollingSimulatePhases": "模拟触控板相位",
        "smoothScrollingAdaptiveSpeed": "滚轮越快加速越多", "smoothScrollingAdaptiveSpeedMaximum": "自动加速上限",
        "smoothScrollingBlockWithCommand": "按住 Command 时禁用平滑滚动",
        "smoothScrollingAccessibilityRequired": "平滑滚动或鼠标反向需要辅助功能权限来读取并改写其他应用中的滚轮事件。",
        "smoothScrollingGrantAccessibility": "授权辅助功能…", "smoothScrollingOpenAccessibility": "打开辅助功能设置",
        "smoothScrollingAccessibilityReady": "辅助功能权限已就绪",
        "smoothScrollingExcludedApps": "排除应用",
        "smoothScrollingExcludedAppsHint": "这些应用不进行平滑处理，可分别设置是否反转滚动方向。",
        "smoothScrollingNoExcludedApps": "尚未排除应用",
        "smoothScrollingNoAvailableApps": "没有可添加的运行中应用",
        "smoothScrollingAddExcludedApp": "添加排除应用…",
        "smoothScrollingBrowseExcludedApp": "从磁盘选择应用…",
        "smoothScrollingChooseExcludedApp": "选择要排除的应用",
        "smoothScrollingExcludedAppNotRunning": "未运行",
        "smoothScrollingExcludedAppReverse": "反转方向",
        "smoothScrollingRemoveExcludedApp": "移除排除应用",
        "eventTapRetry": "重新检测",
        "windowSwitcherSecureInputTitle": "安全键盘输入期间，⌥Tab 暂时不可用",
        "windowSwitcherMouseSwitch": "用鼠标切换窗口",
        "windowSwitcherSecureInputHint": "macOS 正在保护键盘输入，系统快捷键暂不可用。你可以重新申请 ⌥Tab，或用鼠标切换。",
        "windowSwitcherDirectShortcutHint": "按一次 ⌥Tab 直接切换窗口。系统解除键盘输入保护后，按住 Option 连续选择会自动恢复。",
        "windowSwitcherTapUnavailableHint": "按一次 ⌥Tab 仍可切换窗口。重新检测键盘监听，可恢复按住 Option 连续选择。",
        "windowSwitcherReclaimShortcut": "抢回快捷键",
        "windowSwitcherShortcutConflict": "macOS 报告 %@ 已被占用。",
        "windowSwitcherReclaimRegistered": "macOS 已为 MacPilot 注册 ⌥Tab。",
        "windowSwitcherReclaimAwaitingPress": "请按一次 ⌥Tab，确认 MacPilot 能收到快捷键。",
        "windowSwitcherReclaimVerified": "MacPilot 已收到 ⌥Tab。",
        "windowSwitcherReclaimOccupied": "⌥Tab 仍被占用。解除占用后可以再试。",
        "windowSwitcherReclaimUnavailable": "暂时无法接收 ⌥Tab。可以用鼠标切换窗口。",
        "eventTapDeniedMissingTitle": "等待辅助功能授权",
        "eventTapDeniedMissingDetail": "系统还没有允许 MacPilot 读取并改写滚轮与键盘事件。授权后功能会自动恢复，不需要重启应用。",
        "eventTapDeniedSystemTitle": "系统拒绝了事件捕获",
        "eventTapDeniedSystemDetail": "辅助功能里已列出 MacPilot，但系统仍拒绝安装事件 tap，所以平滑滚动和鼠标反向不会生效。请在「系统设置 › 隐私与安全性 › 辅助功能」里把 MacPilot 的开关关掉再打开（或先移除再重新添加），然后点「重新检测」——不需要重启应用。",
        "windowSwitcherEventTapDeniedSystemDetail": "辅助功能里已列出 MacPilot，但系统仍拒绝安装事件 tap，所以 ⌥Tab 不会响应。请在「系统设置 › 隐私与安全性 › 辅助功能」里把 MacPilot 的开关关掉再打开（或先移除再重新添加），然后点「重新检测」——不需要重启应用。窗口清单与置前仍可用下面的按钮。",
        "rightClickMenu": "访达右键菜单", "rightClickMenuSubtitle": "在 Finder 的右键菜单中提供文件操作、应用和新建文件快捷入口。",
        "clipboard": "剪切板", "clipboardSubtitle": "记录复制历史，随时搜索、固定并重新粘贴，支持文本、图片与文件。",
        "clipboardHotkey": "全局快捷键", "clipboardHotkeyRecord": "点击后按下新快捷键…",
        "clipboardStorageLimit": "历史记录数量上限",
        "clipboardRetentionHint": "相同内容合并为一条记录，不按时间自动过期。内容总量超过 2 GiB 时，优先清理最旧的未固定记录。",
        "clipboardPasteByDefault": "点击条目时默认粘贴（关闭则仅复制）",
        "clipboardShowSearch": "打开面板时显示搜索框",
        "clipboardClearSystemClipboard": "清除历史时同时清空系统剪贴板",
        "clipboardPinsAtTop": "固定条目置顶",
        "clipboardOpenNow": "打开剪切板面板",
        "clipboardClearHistory": "清除历史", "clipboardClearAllHistory": "清空全部历史",
        "clipboardClearAllConfirm": "确定要清空全部剪切板历史吗？此操作无法撤销。",
        "clipboardAccessibilityRequired": "粘贴需要辅助功能权限来模拟 ⌘V。",
        "clipboardGrantAccessibility": "授权辅助功能…",
        "clipboardAccessibilityReady": "辅助功能权限已就绪",
        "clipboardSearchPlaceholder": "搜索剪贴板历史…",
        "clipboardDragHint": "拖动标题栏移动窗口，下次打开会记住位置",
        "clipboardHistoryEmpty": "剪贴板历史为空",
        "clipboardImageLabel": "图片",
        "clipboardItemCount": "%d 条",
        "clipboardHintSelect": "选择",
        "clipboardHintPaste": "粘贴",
        "clipboardPastePlainText": "仅粘贴纯文本",
        "clipboardHintCopy": "复制",
        "clipboardHintDelete": "删除",
        "clipboardKindText": "文本",
        "clipboardKindRichText": "富文本",
        "clipboardKindFiles": "文件",
        "clipboardKindLink": "链接",
        "clipboardPreviewCharacters": "%d 字符",
        "clipboardPreviewLines": "%d 行",
        "clipboardPreviewCopies": "复制 %d 次",
        "clipboardPreviewDimensions": "%d × %d 像素",
        "clipboardPreviewFileCount": "%d 个文件",
        "clipboardPreviewTruncated": "仅预览前 %d 个字符",
        "clipboardPreviewEmpty": "没有可预览的内容"
    ]

    // 版本管理（Version Manager）。单独成表，避免继续撑大历史主字典。
    private static let versionManagerChinese: [String: String] = [
        "versionManager": "版本管理",
        "versionManagerOpen": "版本管理…",
        "versionManagerSubtitle": "查看历史版本，可升级、降级或切换正式版/开发版。",
        "versionManagerCurrentInstall": "当前安装",
        "versionManagerLatestStable": "最新正式版",
        "versionManagerLatestBeta": "最新开发版",
        "versionManagerFilterAll": "全部",
        "versionManagerSearch": "搜索版本",
        "versionManagerBadgeCurrent": "当前版本",
        "versionManagerBadgeLatestStable": "最新正式版",
        "versionManagerBadgeLatestBeta": "最新开发版",
        "versionManagerBadgeHistory": "历史版本",
        "versionManagerCompatibilityUnknown": "配置兼容性未知",
        "versionManagerCompatibilityIncompatible": "旧版本可能无法读取当前配置",
        "versionManagerUpgradeTo": "升级到 %@",
        "versionManagerDowngradeTo": "降级到 %@",
        "versionManagerInstallStable": "安装正式版 %@",
        "versionManagerInstallBeta": "安装开发版 %@",
        "versionManagerLoadFailed": "暂时无法加载版本列表",
        "versionManagerRetry": "重试",
        "versionManagerRefresh": "刷新",
        "versionManagerLoading": "正在加载版本列表…",
        "versionManagerEmpty": "没有可安装的历史版本。",
        "versionManagerProtection": "降级保护",
        "versionManagerActiveProtection": "当前保护",
        "versionManagerRestore": "恢复",
        "versionManagerRestoreConfiguration": "恢复此配置",
        "versionManagerRestoreConfigurationTitle": "恢复这份配置快照？",
        "versionManagerRestoreConfigurationMessage": "重启应用后，当前全部配置将被这份快照的内容替换。恢复前会自动为当前配置创建一个新的保护快照，恢复本身可以撤销。",
        "versionManagerRestoreConfigurationConfirm": "恢复并重启",
        "versionManagerRestoreConfigurationFailed": "恢复配置失败：%@",
        "versionManagerDelete": "删除",
        "versionManagerStatusCompleted": "已完成",
        "versionManagerStatusRestored": "已恢复",
        "versionManagerStatusCorrupted": "已损坏",
        "versionManagerStatusReady": "可用",
        "versionManagerSnapshotDeleteFailed": "无法删除快照：%@",
        "versionManagerUnsupportedSnapshots": "已保留当前版本无法读取的快照。请使用创建这些快照的 MacPilot 版本恢复。",
        "versionManagerConfirmDowngradeTitle": "降级 MacPilot",
        "versionManagerConfirmInstallTitle": "安装 %@",
        "versionManagerProtectTitle": "安装前将自动保护：",
        "versionManagerProtectSettings": "MacPilot 设置与功能配置",
        "versionManagerProtectShortcuts": "快捷键",
        "versionManagerProtectDockGroups": "Dock Groups（含自定义图标）",
        "versionManagerProtectRightClick": "右键菜单数据库",
        "versionManagerProtectPreferences": "系统偏好（UserDefaults）",
        "versionManagerProtectRemotePairing": "iPhone 配对密钥",
        "versionManagerProtectUnlockPassword": "Mac 解锁密码",
        "versionManagerClipboardNote": "大型剪贴板历史内容不会复制。",
        "versionManagerRestoreNote": "安装完成后将自动还原该快照的配置与密钥；当前状态会先另行备份。",
        "versionManagerIncompatibleNote": "旧版本可能无法读取新版创建的配置。MacPilot 会在安装前创建独立恢复快照；即使旧版修改或覆盖配置，原配置仍可恢复。",
        "versionManagerConfirmProceed": "创建保护快照并安装",
        "versionManagerConfirmProceedDowngrade": "创建保护快照并降级",
        "versionManagerPhaseDownloading": "正在下载目标版本…",
        "versionManagerPhaseVerifying": "正在验证安装包…",
        "versionManagerPhasePreparing": "正在准备配置…",
        "versionManagerPhaseSnapshotting": "正在创建保护快照…",
        "versionManagerPhaseReady": "即将安装…",
        "versionManagerPhaseReplacing": "正在替换应用…",
        "versionManagerPhaseAwaiting": "等待重新启动…",
        "versionManagerSwitchFailed": "版本切换失败：%@(详细原因见诊断日志)",
        "versionManagerRestoreSourceMissing": "未找到 %@ 的可安装版本，无法自动恢复该快照。请先更新到最新版本。",
        "versionManagerRestoreUnavailable": "目标版本不支持自动恢复配置，将以普通方式安装（快照仍会保留）。",
        "versionManagerChannelStableToBeta": "正式版 → 开发版",
        "versionManagerChannelBetaToStable": "开发版 → 正式版"
    ]

    private static let versionManagerEnglish: [String: String] = [
        "versionManager": "Version Manager",
        "versionManagerOpen": "Version Manager…",
        "versionManagerSubtitle": "Browse past releases; upgrade, downgrade, or move between Stable and Beta.",
        "versionManagerCurrentInstall": "Installed",
        "versionManagerLatestStable": "Latest Stable",
        "versionManagerLatestBeta": "Latest Beta",
        "versionManagerFilterAll": "All",
        "versionManagerSearch": "Search versions",
        "versionManagerBadgeCurrent": "Current version",
        "versionManagerBadgeLatestStable": "Latest Stable",
        "versionManagerBadgeLatestBeta": "Latest Beta",
        "versionManagerBadgeHistory": "Historical release",
        "versionManagerCompatibilityUnknown": "Configuration compatibility unknown",
        "versionManagerCompatibilityIncompatible": "This older release may not read the current configuration",
        "versionManagerUpgradeTo": "Upgrade to %@",
        "versionManagerDowngradeTo": "Downgrade to %@",
        "versionManagerInstallStable": "Install Stable %@",
        "versionManagerInstallBeta": "Install Beta %@",
        "versionManagerLoadFailed": "The version list could not be loaded",
        "versionManagerRetry": "Retry",
        "versionManagerRefresh": "Refresh",
        "versionManagerLoading": "Loading releases…",
        "versionManagerEmpty": "No installable historical releases.",
        "versionManagerProtection": "Downgrade protection",
        "versionManagerActiveProtection": "Active protection",
        "versionManagerRestore": "Restore",
        "versionManagerRestoreConfiguration": "Restore Configuration",
        "versionManagerRestoreConfigurationTitle": "Restore this configuration snapshot?",
        "versionManagerRestoreConfigurationMessage": "After the app restarts, your entire current configuration will be replaced by this snapshot. A protection snapshot of the current state is created first, so the restore itself can be undone.",
        "versionManagerRestoreConfigurationConfirm": "Restore and Restart",
        "versionManagerRestoreConfigurationFailed": "Configuration restore failed: %@",
        "versionManagerDelete": "Delete",
        "versionManagerStatusCompleted": "Completed",
        "versionManagerStatusRestored": "Restored",
        "versionManagerStatusCorrupted": "Corrupted",
        "versionManagerStatusReady": "Available",
        "versionManagerSnapshotDeleteFailed": "Couldn't delete the snapshot: %@",
        "versionManagerUnsupportedSnapshots": "Some snapshots use an unsupported format and were kept. Restore them with the MacPilot version that created them.",
        "versionManagerConfirmDowngradeTitle": "Downgrade MacPilot",
        "versionManagerConfirmInstallTitle": "Install %@",
        "versionManagerProtectTitle": "The following will be protected before installing:",
        "versionManagerProtectSettings": "MacPilot settings and feature configuration",
        "versionManagerProtectShortcuts": "Keyboard shortcuts",
        "versionManagerProtectDockGroups": "Dock Groups (including custom icons)",
        "versionManagerProtectRightClick": "Right-click database",
        "versionManagerProtectPreferences": "System preferences (UserDefaults)",
        "versionManagerProtectRemotePairing": "iPhone pairing keys",
        "versionManagerProtectUnlockPassword": "Mac unlock password",
        "versionManagerClipboardNote": "Large clipboard history files are not copied.",
        "versionManagerRestoreNote": "That snapshot's configuration and keys will be restored after the install; the current state is backed up separately first.",
        "versionManagerIncompatibleNote": "This older release may not read configurations written by newer versions. MacPilot creates an independent recovery snapshot before installing; even if the old version modifies or overwrites the configuration, the original stays recoverable.",
        "versionManagerConfirmProceed": "Create Protection Snapshot and Install",
        "versionManagerConfirmProceedDowngrade": "Create Protection Snapshot and Downgrade",
        "versionManagerPhaseDownloading": "Downloading the target version…",
        "versionManagerPhaseVerifying": "Verifying the package…",
        "versionManagerPhasePreparing": "Preparing configuration…",
        "versionManagerPhaseSnapshotting": "Creating the protection snapshot…",
        "versionManagerPhaseReady": "Ready to install…",
        "versionManagerPhaseReplacing": "Replacing the app…",
        "versionManagerPhaseAwaiting": "Waiting for relaunch…",
        "versionManagerSwitchFailed": "Version switch failed: %@ (details in the diagnostic log)",
        "versionManagerRestoreSourceMissing": "No installable release for %@ was found, so this snapshot cannot be restored automatically. Update to the latest version first.",
        "versionManagerRestoreUnavailable": "The target release cannot apply a configuration restore automatically; installing normally (the snapshot is kept).",
        "versionManagerChannelStableToBeta": "Stable → Beta",
        "versionManagerChannelBetaToStable": "Beta → Stable"
    ]

    static func value(_ key: String, language: AppLanguage, _ arguments: CVarArg...) -> String {
        value(key, language: language, arguments: arguments)
    }

    // Kept beside the lookup rather than appended to the intentionally dense
    // legacy dictionaries above. These labels belong to the recording-ready
    // pill and stay localized through the same AppText API.
    private static let recordingWorkflowChinese: [String: String] = [
        "recSelectSource": "请至少选择系统声音或麦克风。",
        "recFrameFailed": "无法保存当前画面，请检查存储空间并重试。",
        "recPartialSaved": "已保存 %@，请检查录制内容。%@",
        "recWarningTitle": "录制需要检查",
        "recDiscardTitle": "放弃这次录制？",
        "recDiscardDetail": "放弃后无法找回本次录制。",
        "recDiscard": "放弃录制",
        "recQuitTitle": "录制还在进行中",
        "recQuitDetail": "保存后退出会等待文件写完。",
        "recSaveQuit": "保存并退出",
        "recKeepRecording": "继续录制",
        "recDiscardQuit": "放弃并退出",
        "recCancelStart": "取消启动录制",
        "recDuplicateShortcut": "此快捷键已用于“%@”。",
        "recKeysFailed": "这些快捷键未注册成功，请更换组合。%@",
        "recClipTooLong": "最多可导出 900 帧，请缩短片段或降低帧率。",
        "recClipFrames": "预计 %d 帧",
        "recClipStart": "开始",
        "recClipEnd": "结束",
        "recFolderFailed": "无法打开或写入此文件夹，请另选位置。",
        "recChooseFolder": "选择文件夹…",
        "recResetFolder": "恢复默认位置",
        "recRefresh": "刷新",
        "recEsc": "Esc 取消",
        "recCountdown": "倒计时中",
        "recWindowOverlay": "单窗口录制只包含选定窗口。摄像头、设备预览和鼠标浮层不会录入。",
        "recMobileAudio": "设备能提供声音时会录入设备声音。无可用音轨时会提示。",
        "recHDRAlpha": "HDR 和透明通道只能选一个。两者均使用 HEVC，透明通道使用 MOV。",
        "recDefaultMic": "系统默认麦克风",
        "recMissingMic": "原麦克风不可用，请重新选择",
        "recExternalMic": "指定麦克风时无法使用回声消除和自动降低系统音量。",
        "recMixed": "系统声音和麦克风将合并到同一条音轨。",
        "recSeparate": "系统声音和麦克风将分轨保存，便于分别调整音量。",
        "recAllowNotifications": "允许录制完成和失败通知…",
        "recCameraFailed": "无法打开摄像头，请检查设备和权限。",
        "recMagnifierUnavailable": "当前录制范围或排除规则不支持放大镜。",
        "recDeviceSilent": "设备没有提供声音，本次将仅录制画面。",
        "recNoStorage": "剩余空间不足，无法继续录制。",
        "recDeviceFailed": "录制设备已断开或写入失败。请检查文件 %@",
        "recDeviceStarting": "正在连接设备…",
        "recDropped": "写入跟不上，已跳过 %d 个视频帧和 %d 个音频块。",
        "recFlacMix": "双声源 FLAC 将合并为一条音轨。",
        "recFlip": "水平翻转",
        "recInvalidRegion": "请在同一台显示器内选择有效区域。",
        "recMissingTrack": "有声源没有录到，请检查权限和输入设备。",
        "recMixFailed": "混音失败，已保留原始分轨文件。",
        "recTailFailed": "最后一帧未能补齐，请检查视频结尾。",
        "recTargetExcluded": "所选窗口在排除范围内，请调整排除设置。",
        "recTargetUnavailable": "录制目标不可用，请重新选择。",
        "recSelectionBusy": "已有选区任务，请先完成或取消。",
        "recCopyFile": "复制文件",
        "recFileFailed": "文件可能已移动或被替换，操作失败。可从历史记录重新定位原文件。",
        "recClipMinimum": "请选择至少 0.25 秒的片段。",
        "recPlayRange": "播放选段",
        "recAudio": "录音",
        "recTrimTracks": "保留选段内所有音轨，另存新文件",
        "recDeleteFailed": "未能移入废纸篓。请检查文件是否正在使用、已被替换或缺少权限。",
        "recKeepHistory": "将新录制和导出加入历史记录",
        "recFreeSpace": "可用空间 %@",
    ]

    private static let recordingSelectionChinese: [String: String] = [
        "scRecordingQualityHighHint": "高质量，保留细节",
        "scRecordingQualityLowHint": "小体积，更省空间",
        "scRecordingCameraToggle": "摄像头叠加",
        "scRecordingPrepareSettings": "录屏设置",
    ]

    private static let recordingWorkflowEnglish: [String: String] = [
        "recSelectSource": "Select system audio, the microphone, or both.",
        "recFrameFailed": "Couldn’t save this frame. Check available space and try again.",
        "recPartialSaved": "Saved %@. Please check the recording. %@",
        "recWarningTitle": "Check the saved recording",
        "recDiscardTitle": "Discard this recording?",
        "recDiscardDetail": "The current recording will be lost.",
        "recDiscard": "Discard",
        "recQuitTitle": "Recording in progress",
        "recQuitDetail": "Save and Quit waits for the recording to finish writing.",
        "recSaveQuit": "Save and Quit",
        "recKeepRecording": "Keep Recording",
        "recDiscardQuit": "Discard and Quit",
        "recCancelStart": "Cancel Start",
        "recDuplicateShortcut": "This shortcut is assigned to “%@”.",
        "recKeysFailed": "These shortcuts are unavailable. Choose different keys. %@",
        "recClipTooLong": "Choose a shorter clip or lower the frame rate to stay within 900 frames.",
        "recClipFrames": "About %d frames",
        "recClipStart": "Start",
        "recClipEnd": "End",
        "recFolderFailed": "Can’t open or write to this folder. Choose a different location.",
        "recChooseFolder": "Choose Folder…",
        "recResetFolder": "Use Default Folder",
        "recRefresh": "Refresh",
        "recEsc": "Esc to cancel",
        "recCountdown": "Counting down",
        "recWindowOverlay": "Window recording includes only the selected window. Camera, device and pointer overlays are excluded.",
        "recMobileAudio": "Device audio is included when available. You’ll be warned if the recording is silent.",
        "recHDRAlpha": "Choose HDR or transparency. Both use HEVC. Transparency requires MOV.",
        "recDefaultMic": "System Default Microphone",
        "recMissingMic": "Microphone unavailable. Choose another.",
        "recExternalMic": "Echo cancellation and ducking are available with the default microphone.",
        "recMixed": "System audio and microphone audio will be mixed into one track.",
        "recSeparate": "System audio and microphone audio will be saved as separate tracks.",
        "recAllowNotifications": "Allow Recording Notifications…",
        "recCameraFailed": "Couldn’t start the camera. Check the device and permissions.",
        "recMagnifierUnavailable": "The magnifier is unavailable for this capture area or exclusion policy.",
        "recDeviceSilent": "No audio is available from this device. Video only.",
        "recNoStorage": "There isn’t enough free space to continue recording.",
        "recDeviceFailed": "Device disconnected or write failed. Check the file at %@",
        "recDeviceStarting": "Connecting to device…",
        "recDropped": "The writer skipped %d video frames and %d audio buffers.",
        "recFlacMix": "Both sources will be mixed into a single FLAC track.",
        "recFlip": "Mirror horizontally",
        "recInvalidRegion": "Select a valid region within a single display.",
        "recMissingTrack": "An audio source is missing. Check permissions and input devices.",
        "recMixFailed": "Mixing failed. The original multitrack file was kept.",
        "recTailFailed": "The last frame could not be extended. Check the end of the recording.",
        "recTargetExcluded": "This window is excluded. Check your exclusion settings.",
        "recTargetUnavailable": "Recording target unavailable. Select it again.",
        "recSelectionBusy": "Complete or cancel the current selection first.",
        "recCopyFile": "Copy File",
        "recFileFailed": "File unavailable or replaced. Locate the original in History.",
        "recClipMinimum": "Select at least 0.25 seconds.",
        "recPlayRange": "Play Selection",
        "recAudio": "Audio",
        "recTrimTracks": "Keep every audio track in the selection and save a new file",
        "recDeleteFailed": "Could not move to Trash. Check if the file is in use, has changed, or is read-only.",
        "recKeepHistory": "Add new recordings and exports to History",
        "recFreeSpace": "%@ available",
    ]

    private static let recordingSelectionEnglish: [String: String] = [
        "scRecordingQualityHighHint": "High quality · preserve detail",
        "scRecordingQualityLowHint": "Small file · save space",
        "scRecordingCameraToggle": "Camera overlay",
        "scRecordingPrepareSettings": "Recording settings",
    ]

    private static let memoryMonitorChinese: [String: String] = [
        "memoryMonitor": "内存监控",
        "memoryMonitorSubtitle": "实时查看各软件占用的内存，同一应用的多个进程会自动汇总。",
        "memoryOverview": "系统概览",
        "bootedAt": "开机于",
        "uptime": "已运行",
        "appRunningFor": "运行 %@",
        "physicalMemory": "物理内存",
        "usedMemory": "已使用内存",
        "appMemory": "App 内存",
        "wiredMemory": "联机内存",
        "compressedMemory": "已压缩",
        "cachedFiles": "已缓存文件",
        "swapUsed": "已使用的交换",
        "memoryPressure": "内存压力",
        "pressureNormal": "正常",
        "pressureWarning": "偏高",
        "pressureCritical": "严重",
        "appMemoryList": "应用内存占用",
        "processCount": "%d 个进程",
        "processID": "PID %d",
        "memoryTopApps": "内存占用前十",
        "memoryMonitorOpen": "打开内存监控…",
        "autoRefresh": "自动刷新",
        "refreshNow": "立即刷新",
        "searchApps": "搜索应用",
        "noMatchingApps": "没有匹配的应用。",
        "loadingProcesses": "正在读取进程…",
        "lastUpdated": "更新于 %@",
    ]

    private static let memoryMonitorEnglish: [String: String] = [
        "memoryMonitor": "Memory Monitor",
        "memoryMonitorSubtitle": "See how much memory each app uses; scattered processes are rolled up per app.",
        "memoryOverview": "System Overview",
        "bootedAt": "Booted",
        "uptime": "Uptime",
        "appRunningFor": "running %@",
        "physicalMemory": "Physical Memory",
        "usedMemory": "Memory Used",
        "appMemory": "App Memory",
        "wiredMemory": "Wired",
        "compressedMemory": "Compressed",
        "cachedFiles": "Cached Files",
        "swapUsed": "Swap Used",
        "memoryPressure": "Memory Pressure",
        "pressureNormal": "Normal",
        "pressureWarning": "Warning",
        "pressureCritical": "Critical",
        "appMemoryList": "App Memory Usage",
        "processCount": "%d processes",
        "processID": "PID %d",
        "memoryTopApps": "Top 10 by Memory",
        "memoryMonitorOpen": "Open Memory Monitor…",
        "autoRefresh": "Auto Refresh",
        "refreshNow": "Refresh Now",
        "searchApps": "Search apps",
        "noMatchingApps": "No matching apps.",
        "loadingProcesses": "Reading processes…",
        "lastUpdated": "Updated %@",
    ]

    private static let cpuMonitorChinese: [String: String] = [
        "cpuMonitor": "CPU 监控",
        "cpuMonitorSubtitle": "实时查看各软件的 CPU 占用，同一应用的多个进程会自动汇总。",
        "cpuOverview": "系统 CPU 概览",
        "cpuTotalUsage": "总使用率",
        "cpuUserUsage": "用户占用",
        "cpuSystemUsage": "系统占用",
        "cpuNiceUsage": "低优先级占用",
        "cpuIdleUsage": "空闲",
        "cpuLogicalCores": "逻辑核心",
        "cpuLoadOne": "1 分钟负载",
        "cpuLoadFive": "5 分钟负载",
        "cpuLoadFifteen": "15 分钟负载",
        "appCPUList": "应用 CPU 占用",
        "cpuTopApps": "CPU 占用前十",
        "cpuMonitorOpen": "打开 CPU 监控…",
        "cpuWaitingForSample": "正在收集 CPU 占用…",
    ]

    private static let cpuMonitorEnglish: [String: String] = [
        "cpuMonitor": "CPU Monitor",
        "cpuMonitorSubtitle": "See how much CPU each app uses; scattered processes are rolled up per app.",
        "cpuOverview": "System CPU Overview",
        "cpuTotalUsage": "Total Usage",
        "cpuUserUsage": "User",
        "cpuSystemUsage": "System",
        "cpuNiceUsage": "Nice",
        "cpuIdleUsage": "Idle",
        "cpuLogicalCores": "Logical Cores",
        "cpuLoadOne": "1-Minute Load",
        "cpuLoadFive": "5-Minute Load",
        "cpuLoadFifteen": "15-Minute Load",
        "appCPUList": "App CPU Usage",
        "cpuTopApps": "Top 10 by CPU",
        "cpuMonitorOpen": "Open CPU Monitor…",
        "cpuWaitingForSample": "Collecting CPU usage…",
    ]

    private static let screenCaptureFeedbackChinese: [String: String] = [
        "qaSaveChangesQuestion": "如何保存这次标注？",
        "qaSaveCopy": "另存副本",
        "qaUpdateOriginal": "更新原图",
        "scStartStitching": "开始拼接（回车）",
        "scCopyCurrentFrame": "仅复制当前帧",
        "scAnnotationPrivacyDetecting": "正在本机识别敏感内容…",
        "scAnnotationPrivacyFound": "找到 %d 处可能需要遮挡的内容",
        "scAnnotationPrivacyPendingHint": "目前只标出了位置。请应用遮挡并核对图片后再导出。",
        "scAnnotationPrivacyApply": "应用遮挡",
        "scAnnotationPrivacyNoCandidates": "没有识别到敏感内容，请自行核对。",
        "scPinFailed": "无法贴出这张截图。",
        "scHelpSelection": "拖动框选 · 点击窗口 · 方向键微调 · ⌥ 方向键按像素微调 · Esc 取消",
        "scHelpApplication": "点击窗口 · 在空白处拖动框选 · Esc 取消",
        "scHelpScrolling": "拖选滚动区域 · 回车开始拼接 · Esc 取消",
        "scHelpAnnotation": "拖动绘制 · 字母键切换工具 · ⌘Z 撤销 · 回车完成 · Esc 取消",
        "scHelpResult": "拖动边框调整 · 方向键移动 · ⌥ 方向键按像素微调 · 回车复制 · Esc 取消",
        "scHelpRecording": "拖动选择录制区域 · 回车确认 · Esc 取消",
        "scScrollingRetryDown": "没有找到重叠内容。请向上滚回上一画面，再小幅向下滚动。",
        "scScrollingRetryUp": "没有找到重叠内容。请向下滚回上一画面，再小幅向上滚动。",
        "scScrollingLastRows": "最近拼接 %d 行",
        "scToolCompleteBySettings": "按设置完成",
        "scAnnotationRedaction": "实色遮挡",
        "scAnnotationSmartRedaction": "智能遮挡",
        "scAnnotationPrivacyFailed": "本机识别失败，请重试或手动遮挡。",
        "scRefreshDisplayDisconnected": "显示器已断开，已保留上一次截图。请重新框选。",
        "scRefreshIncompleteDisplays": "部分显示器没有返回新画面，已保留上一次截图。请重试。",
        "scInlineAnnotationUnavailable": "无法在当前截图位置打开标注编辑器。",
        "scAnnotationOpenFailed": "无法打开标注编辑器。",
        "qaDeleteChanged": "原文件已被替换或不再是普通文件，未移到废纸篓。",
        "scCaptureContentUnavailable": "无法读取屏幕内容，请重试。",
        "scStorageRefresh": "刷新统计",
        "scStorageScope": "数量按输出文件夹中以 MacPilot_ 或 MacPilotCapture 开头的图片统计。占用大小包含目录中的所有普通文件，均排除符号链接。",
        "scUploadReview": "检查将要上传的图片",
        "scUploadReviewHint": "请核对遮挡范围和上传位置。公开仓库中的图片可能被其他人查看。",
        "scUploadConfirm": "确认上传",
        "scQAConflictDisabled": "冲突的卡片快捷键已暂停，请点击对应按键重新设置。",
        "scQALossless": "从卡片保存时使用 PNG",
        "scQALosslessHint": "保存到相同的截图目录，使用 PNG 避免再次有损压缩。已丢失的细节无法恢复。",
        "scMagnifierCopyColorPrefix": "按",
        "scMagnifierCopyColorSuffix": "复制色值",
        "scMagnifierColorCopied": "已复制",
        "scWindowSelectionLoadingHint": "正在识别窗口…",
        "scWindowSelectionUnavailableHint": "窗口列表不可用 · 拖动选择区域",
        "scWindowSelectionPermissionHint": "需要屏幕录制权限 · 拖动选择区域",
        "scWindowSelectionEmptyHint": "此处没有窗口 · 拖动选择区域",
        "scApplicationModeHint": "应用窗口 · %@",
        "scManualModeHint": "手动框选 · %@",
        "scSnapshotDisplayDisconnected": "显示器已断开（%@），无法刷新截图。请重新选择区域。",
        "scSnapshotDisplayUnavailable": "显示器暂时没有返回画面（%@）。请稍后重试。",
        "scWindowCaptureUnavailable": "目标窗口已关闭或无法单独截取，请重新选择。",
        "scCapturePermissionRequired": "需要屏幕录制权限才能截图。",
        "scWindowCaptureChanged": "目标窗口在截图期间发生了变化，请重试。",
        "qaActionSave": "保存",
        "qaActionOpen": "打开",
        "qaActionMoveToTrash": "移到废纸篓",
        "qaActionEditVideo": "编辑视频",
        "qaActionPinToScreen": "固定到屏幕",
        "qaActionUnpin": "取消固定",
        "qaActionRetry": "重试",
        "qaKeepLosslessCopy": "保留无损副本",
        "qaPinLock": "锁定贴图",
        "qaPinUnlock": "解锁贴图",
        "qaPinZoom": "缩放贴图",
        "qaPinZoomIn": "放大",
        "qaPinZoomOut": "缩小",
        "qaPinZoomFit": "适合窗口",
        "qaPinDragToApp": "拖到应用中以共享",
        "qaPinExportFailed": "未能导出当前贴图，已取消拖动。",
        "qaAnnotationSaving": "正在写入标注后的截图…",
        "qaAnnotationSaveFailed": "未能保存标注，已保留你的修改。",
        "scHistoryOptions": "历史记录选项",
        "scHistoryRefresh": "重新检查文件",
        "scHistoryChanged": "此路径的文件已更改",
        "scHistoryFileChanged": "原文件已移动、被替换或暂时不可用。历史记录已保留。",
        "scHistoryUnavailable": "文件暂时不可用",
        "scHistoryLocate": "重新定位…",
        "scHistoryTrash": "移到废纸篓",
        "scHistoryTrashQuestion": "将“%@”移到废纸篓并移除记录吗？",
        "scHistoryFileBusy": "原图正在被剪贴板或编辑器使用。请先复制其他内容或完成编辑。",
        "scHistoryTrashFailed": "文件无法移到废纸篓，已保留记录。%@",
        "scHistoryRelocationFailed": "请选择移动后的原文件，且不要重复关联已记录的图片或视频。",
        "scHistoryActionFailed": "历史记录操作未完成",
        "scCaptureCropFailed": "无法裁剪所选区域，请重新框选。",
        "scSelectionShortcutReserved": "这个组合键用于复制、保存、文字编辑或微调选区。请换一个贴图快捷键。",
        "scShortcutDone": "完成",
        "scUploadLinkPending": "上传成功，链接未复制。可点下方按钮复制。%@",
        "scCopyUploadedLink": "复制链接",
        "scClipboardPreserved": "未自动复制结果",
        "scClipboardRetryHint": "剪贴板已变化或暂时无法写入。可在下方选取内容，或点“重新复制”替换剪贴板内容。",
        "scClipboardWriteFailed": "无法写入剪贴板，请重试或手动选择文字。",
        "scCopyAgain": "重新复制",
        "scHistoryRemoveOnly": "移除记录",
        "scHistoryRemoveHint": "仅从历史中移除，保留磁盘上的原文件。",
        "scActionsEmpty": "没有选择动作。截图后会显示快捷卡片，以便保留或复制图片。",
        "scImageHostingClearQuestion": "要从钥匙串移除 %@ 的上传令牌吗？",
        "scImageHostingCredentialClearFailed": "令牌未能移除。请检查钥匙串访问权限后重试。",
        "scImageHostingDestination": "上传到 %@ · %@/%@ · 分支 %@ · /%@",
        "scActionPresets": "常用组合",
        "scPresetCopy": "仅复制",
        "scPresetSaveCopy": "保存并复制",
        "scPresetReview": "仅显示快捷卡片",
        "scPresetAnnotate": "先打开标注",
        "scActionSummary": "完成后将执行 %@",
        "scResultSave": "保存到文件夹",
        "scResultCopy": "复制",
        "scResultCard": "显示快捷卡片",
        "scResultPin": "贴图",
        "scResultAnnotate": "打开标注",
        "scConfigureQuickAccess": "设置快捷卡片…",
        "scQAPreview": "卡片预览",
        "scQASwapHint": "选择位置会交换两个按钮。取消勾选可停用动作。设置即时生效。",
        "scQAHoverKeys": "鼠标悬停时启用卡片快捷键",
        "scQAPauseHover": "鼠标悬停时暂停倒计时",
        "scQAReset": "恢复卡片默认设置",
        "scQAResetQuestion": "恢复卡片的按钮、快捷键、保存格式和滑动设置吗？",
        "scQAAction_copy": "复制",
        "scQAAction_saveOrOpen": "保存或打开",
        "scQAAction_dismiss": "收起",
        "scQAAction_delete": "移到废纸篓",
        "scQAAction_edit": "编辑",
        "scQAAction_pinToScreen": "贴图",
        "scQASlot_centerTop": "中间上方",
        "scQASlot_centerBottom": "中间下方",
        "scQASlot_topTrailing": "右上角",
        "scQASlot_topLeading": "左上角",
        "scQASlot_bottomLeading": "左下角",
        "scQASlot_bottomTrailing": "右下角",
        "scQAOnlyMenu": "不在卡片上显示",
        "scQASwipes": "允许双指横向滑动卡片",
        "scQASwipeMode": "卡片移动方向",
        "scQASame": "跟随手指",
        "scQAReverse": "反向移动",
        "scQALeft": "卡片向左",
        "scQARight": "卡片向右",
        "scQANone": "无动作",
        "scQAKeyHint": "请按下包含 ⌘、⌥ 或 ⌃ 的组合键。快捷键只在鼠标悬停于卡片上时生效。",
        "scQAKeyConflict": "这个组合键已被系统、截图或其他卡片动作使用。",
        "scQuickCopySavedTitle": "已复制并保存",
        "scQuickCopySaveFailedTitle": "自动保存失败",
        "scCaptureFailedTitle": "截图失败",
    ]

    private static let screenCaptureFeedbackEnglish: [String: String] = [
        "qaSaveChangesQuestion": "How would you like to save these changes?",
        "qaSaveCopy": "Save a Copy",
        "qaUpdateOriginal": "Update Original",
        "scStartStitching": "Start Stitching (Return)",
        "scCopyCurrentFrame": "Copy This Frame Only",
        "scAnnotationPrivacyDetecting": "Detecting sensitive content on this Mac…",
        "scAnnotationPrivacyFound": "%d possible sensitive areas",
        "scAnnotationPrivacyPendingHint": "These boxes mark suggestions. Apply redactions and check the image before exporting.",
        "scAnnotationPrivacyApply": "Apply Redaction",
        "scAnnotationPrivacyNoCandidates": "No matches found. Check the image before sharing.",
        "scPinFailed": "Could not pin this screenshot.",
        "scHelpSelection": "Drag an area or click a window · Arrows move · ⌥ Arrows move by pixel · Esc cancels",
        "scHelpApplication": "Click a window or drag on empty space · Esc cancels",
        "scHelpScrolling": "Drag the scrolling area · Return starts stitching · Esc cancels",
        "scHelpAnnotation": "Drag to draw · Letter keys switch tools · ⌘Z undoes · Return finishes · Esc cancels",
        "scHelpResult": "Drag edges · Arrows move · ⌥ Arrows move by pixel · Return copies · Esc cancels",
        "scHelpRecording": "Drag the recording area · Return confirms · Esc cancels",
        "scScrollingRetryDown": "No overlap found. Scroll back up to the previous view, then down in smaller steps.",
        "scScrollingRetryUp": "No overlap found. Scroll back down to the previous view, then up in smaller steps.",
        "scScrollingLastRows": "Last stitched %d rows",
        "scToolCompleteBySettings": "Finish Using Settings",
        "scAnnotationRedaction": "Redact",
        "scAnnotationSmartRedaction": "Smart Redact",
        "scAnnotationPrivacyFailed": "Detection failed on this Mac. Try again or apply redactions manually.",
        "scRefreshDisplayDisconnected": "A display disconnected. The previous image was kept. Select the area again.",
        "scRefreshIncompleteDisplays": "Some displays did not return a frame. The previous image was kept. Try again.",
        "scInlineAnnotationUnavailable": "Could not open the annotation editor over this selection.",
        "scAnnotationOpenFailed": "Could not open the annotation editor.",
        "qaDeleteChanged": "The original file was replaced or is no longer a regular file, so it wasn’t moved to the Trash.",
        "scCaptureContentUnavailable": "Couldn't read the screen content. Try again.",
        "scStorageRefresh": "Refresh Statistics",
        "scStorageScope": "The count includes images named MacPilot_… or MacPilotCapture… in the output folder. Size includes all regular files. Both exclude symbolic links.",
        "scUploadReview": "Review the image before uploading",
        "scUploadReviewHint": "Check the redactions and destination. Other people can view images in a public repository.",
        "scUploadConfirm": "Upload Image",
        "scQAConflictDisabled": "The conflicting card shortcuts are off. Click a shortcut to choose another key.",
        "scQALossless": "Save cards as PNG",
        "scQALosslessHint": "Use PNG in the same capture folder to avoid another lossy conversion. Previously lost detail cannot be restored.",
        "scMagnifierCopyColorPrefix": "Press",
        "scMagnifierCopyColorSuffix": "to Copy",
        "scMagnifierColorCopied": "Copied",
        "scWindowSelectionLoadingHint": "Identifying windows…",
        "scWindowSelectionUnavailableHint": "Window list unavailable · drag to select an area",
        "scWindowSelectionPermissionHint": "Screen Recording permission is required · drag to select an area",
        "scWindowSelectionEmptyHint": "No window here · drag to select an area",
        "scApplicationModeHint": "Application window · %@",
        "scManualModeHint": "Area selection · %@",
        "scSnapshotDisplayDisconnected": "A display was disconnected (%@), so the screenshot couldn't be refreshed. Select the area again.",
        "scSnapshotDisplayUnavailable": "A display didn't return a frame (%@). Try again in a moment.",
        "scWindowCaptureUnavailable": "The selected window is closed or can't be captured on its own. Select it again.",
        "scCapturePermissionRequired": "Screen Recording permission is required to take a screenshot.",
        "scWindowCaptureChanged": "The selected window changed while capturing. Try again.",
        "qaActionSave": "Save",
        "qaActionOpen": "Open",
        "qaActionMoveToTrash": "Move to Trash",
        "qaActionEditVideo": "Edit Video",
        "qaActionPinToScreen": "Pin to Screen",
        "qaActionUnpin": "Unpin",
        "qaActionRetry": "Retry",
        "qaKeepLosslessCopy": "Keep Lossless Copy",
        "qaPinLock": "Lock Pin",
        "qaPinUnlock": "Unlock Pin",
        "qaPinZoom": "Zoom Pin",
        "qaPinZoomIn": "Zoom In",
        "qaPinZoomOut": "Zoom Out",
        "qaPinZoomFit": "Fit to Window",
        "qaPinDragToApp": "Drag to an app to share",
        "qaPinExportFailed": "Couldn’t export this pin. Drag canceled.",
        "qaAnnotationSaving": "Writing the annotated screenshot…",
        "qaAnnotationSaveFailed": "Couldn’t save the annotation. Your edits are still here.",
        "scHistoryOptions": "History options",
        "scHistoryRefresh": "Check file again",
        "scHistoryChanged": "File at this path has changed",
        "scHistoryFileChanged": "The original was moved, replaced or is unavailable. The history entry was kept.",
        "scHistoryUnavailable": "File unavailable",
        "scHistoryLocate": "Locate…",
        "scHistoryTrash": "Move to Trash",
        "scHistoryTrashQuestion": "Move “%@” to Trash and remove its history entry?",
        "scHistoryFileBusy": "The clipboard or an editor is using this file. Copy something else or finish editing first.",
        "scHistoryTrashFailed": "The file could not be moved to Trash. Its history entry was kept. %@",
        "scHistoryRelocationFailed": "Choose the original file in its new location. Files already in history cannot be added twice.",
        "scHistoryActionFailed": "History action failed",
        "scCaptureCropFailed": "Could not crop the selection. Select the area again.",
        "scSelectionShortcutReserved": "This key is used for copying, saving, editing text or adjusting the selection. Choose a different pin shortcut.",
        "scShortcutDone": "Done",
        "scUploadLinkPending": "Uploaded. The link was not copied. Click below to copy it. %@",
        "scCopyUploadedLink": "Copy Link",
        "scClipboardPreserved": "Result Was Not Copied",
        "scClipboardRetryHint": "The clipboard changed or could not be written. Select text below or choose Copy Again to replace the clipboard contents.",
        "scClipboardWriteFailed": "Could not write to the clipboard. Retry or select the text manually.",
        "scCopyAgain": "Copy Again",
        "scHistoryRemoveOnly": "Remove Entry",
        "scHistoryRemoveHint": "Remove from history and keep the original file.",
        "scActionsEmpty": "No action selected. Quick Access will open so you can keep or copy the screenshot.",
        "scImageHostingClearQuestion": "Remove the %@ upload token from Keychain?",
        "scImageHostingCredentialClearFailed": "Could not remove the token. Check Keychain access and try again.",
        "scImageHostingDestination": "Upload to %@ · %@/%@ · branch %@ · /%@",
        "scActionPresets": "Presets",
        "scPresetCopy": "Copy only",
        "scPresetSaveCopy": "Save and copy",
        "scPresetReview": "Quick Access only",
        "scPresetAnnotate": "Open editor first",
        "scActionSummary": "On completion  %@",
        "scResultSave": "Save to folder",
        "scResultCopy": "Copy",
        "scResultCard": "Show Quick Access",
        "scResultPin": "Pin",
        "scResultAnnotate": "Open editor",
        "scConfigureQuickAccess": "Customize Quick Access…",
        "scQAPreview": "Card preview",
        "scQASwapHint": "Changing positions swaps buttons. Uncheck an action to disable it. Changes take effect immediately.",
        "scQAHoverKeys": "Enable shortcuts while hovering",
        "scQAPauseHover": "Pause countdown while hovering",
        "scQAReset": "Reset Card Settings",
        "scQAResetQuestion": "Reset card buttons, shortcuts, save format and swipes?",
        "scQAAction_copy": "Copy",
        "scQAAction_saveOrOpen": "Save or open",
        "scQAAction_dismiss": "Dismiss",
        "scQAAction_delete": "Move to Trash",
        "scQAAction_edit": "Edit",
        "scQAAction_pinToScreen": "Pin",
        "scQASlot_centerTop": "Upper center",
        "scQASlot_centerBottom": "Lower center",
        "scQASlot_topTrailing": "Top right",
        "scQASlot_topLeading": "Top left",
        "scQASlot_bottomLeading": "Bottom left",
        "scQASlot_bottomTrailing": "Bottom right",
        "scQAOnlyMenu": "Hide on card",
        "scQASwipes": "Enable two-finger swipes on cards",
        "scQASwipeMode": "Card movement",
        "scQASame": "Follow fingers",
        "scQAReverse": "Reverse",
        "scQALeft": "Card left",
        "scQARight": "Card right",
        "scQANone": "No action",
        "scQAKeyHint": "Press a shortcut with ⌘, ⌥ or ⌃. It works only while hovering over a card.",
        "scQAKeyConflict": "This shortcut conflicts with a system, screenshot or card action.",
        "scQuickCopySavedTitle": "Copied & Saved",
        "scQuickCopySaveFailedTitle": "Auto Save Failed",
        "scCaptureFailedTitle": "Screenshot Failed",
    ]

    private static let dockGroupsChinese: [String: String] = [
        "dockGroups": "Dock 分组",
        "dockGroupsSubtitle": "把应用收进原生 Dock 的二级分组，让 Dock 更简洁。MacPilot 不修改、不注入、不重新签名任何被管理的应用。",
        "dockGroupsNewGroup": "新建分组",
        "dockGroupsNewGroupName": "新建分组",
        "dockGroupsNoGroups": "还没有 Dock 分组",
        "dockGroupsNoGroupsDetail": "创建一个分组，把常用应用放进去，再把生成的 Helper 拖到 Dock 上。",
        "dockGroupsRevealFolder": "在访达中显示",
        "dockGroupsRegenerate": "重新生成",
        "dockGroupsCleanup": "清理分组数据",
        "dockGroupsCleanupAction": "清理全部数据",
        "dockGroupsCleanupMessage": "只删除 MacPilot 自己生成的 Helper App、分组配置与图标缓存；不会删改任何第三方应用。",
        "dockGroupsAppCount": "%d 个应用",
        "dockGroupsRunningCount": "%d 个正在运行",
        "dockGroupsMissingCount": "%d 个未找到",
        "dockGroupsLayoutGrid": "网格",
        "dockGroupsLayoutList": "列表",
        "dockGroupsDeleteGroup": "删除分组",
        "dockGroupsDeleteGroupAction": "删除分组",
        "dockGroupsDeleteGroupMessage": "确定要删除“%@”吗？只会删除 MacPilot 自己生成的 Helper 和配置，不会动任何第三方应用。",
        "dockGroupsRevealHelper": "显示 Helper",
        "dockGroupsAppMissing": "应用未找到",
        "dockGroupsRelocate": "重新定位",
        "dockGroupsRemoveApp": "从分组移除",
        "dockGroupsSearchApps": "搜索应用",
        "dockGroupsDone": "完成",
        "dockGroupsBasics": "分组设置",
        "dockGroupsName": "名称",
        "dockGroupsIcon": "图标",
        "dockGroupsIconComposite": "组合",
        "dockGroupsIconSymbol": "符号",
        "dockGroupsIconEmoji": "Emoji",
        "dockGroupsIconImage": "图片",
        "dockGroupsIconHint": "默认为前 4 个应用图标的 2×2 组合预览。",
        "dockGroupsIconStyle": "图标外观",
        "dockGroupsIconStyleSystem": "跟随系统",
        "dockGroupsIconStyleLight": "浅色",
        "dockGroupsIconStyleDark": "深色",
        "dockGroupsIconStyleHint": "Dock 上的 Helper 图标用哪套外观。跟随系统会在你切换深浅色时自动重建图标。",
        "dockGroupsDockIconCacheHint": "macOS 会缓存已经固定在 Dock 上的图标：改完外观或图标后如果 Dock 上还是旧图标，把这个图标从 Dock 移除再拖回来（或重新登录一次）就会更新。",
        "dockGroupsChooseImage": "选择图片…",
        "dockGroupsApps": "应用（%d）",
        "dockGroupsAppsFooter": "拖拽可排序。MacPilot 只保存引用，不复制、不移动、不修改应用本身。",
        "dockGroupsDropHint": "也可以把 .app 拖到这里",
        "dockGroupsRunning": "运行中",
        "dockGroupsHelper": "Dock Helper",
        "dockGroupsHelperUnavailable": "找不到 MacPilot 的 Helper 可执行文件，暂未生成 Helper App。请用 ./Scripts/build-app.sh 构建完整的 MacPilot.app。",
        "dockGroupsConfigWarning": "分组配置无法读取（%@）。已暂停显示分组，修复或删除 groups.json 后即可恢复。",
        "dockGroupsAddToDock": "添加到 Dock",
        "dockGroupsAddToDockHint": "在访达中把生成的 .app 拖到 Dock 上即可固定。MacPilot 不会改写系统的 Dock 配置。",
        "dockGroupsAddToDockGuide": "如何添加到 Dock",
        "dockGroupsAddToDockGuideBody": "1. 点「在访达中显示」打开 DockGroups 文件夹。\n2. 把分组的 .app 拖到 Dock 上（放在分隔线左侧）。\n3. 点击 Dock 图标即可展开二级列表。",
        "dockGroupsSafetyNote": "安全说明：Dock Groups 只生成 MacPilot 自己的 Helper，不修改、不注入、不重新签名任何第三方应用，因此应用更新、TCC 权限与代码签名都不会受影响。",
        "dockGroupsReadOnlyNote": "被管理的应用始终只读：MacPilot 只读取图标与版本信息，启动应用使用公开的 Workspace API。",
        "dockGroupsGroupMissing": "该分组已被删除。",
        "dockGroupsScanning": "正在扫描应用…",
        "dockGroupsNoMatchingApps": "没有匹配的应用",
        "dockGroupsAlreadyAdded": "已添加",
        "dockGroupsDefaultLayout": "默认布局",
        "dockGroupsShowRunningState": "显示运行状态",
        "dockGroupsGroupSettings": "分组设置",
        "dockGroupsLayoutHint": "新建分组时默认使用的布局。",
        "dockGroupsGroupsSection": "分组",
        "dockGroupsGroupSummary": "%d 个分组 · %d 个应用",
    ]

    private static let dockGroupsEnglish: [String: String] = [
        "dockGroups": "Dock Groups",
        "dockGroupsSubtitle": "Tuck apps into secondary groups on the native Dock. MacPilot never modifies, injects into, or re-signs the apps you manage.",
        "dockGroupsNewGroup": "New Group",
        "dockGroupsNewGroupName": "New Group",
        "dockGroupsNoGroups": "No Dock groups yet",
        "dockGroupsNoGroupsDetail": "Create a group, add your apps, then drag the generated helper into the Dock.",
        "dockGroupsRevealFolder": "Reveal in Finder",
        "dockGroupsRegenerate": "Regenerate",
        "dockGroupsCleanup": "Clean Up Group Data",
        "dockGroupsCleanupAction": "Remove All Group Data",
        "dockGroupsCleanupMessage": "Removes only the helper apps, group configuration and icon cache that MacPilot created. No third-party app is deleted or modified.",
        "dockGroupsAppCount": "%d apps",
        "dockGroupsRunningCount": "%d running",
        "dockGroupsMissingCount": "%d missing",
        "dockGroupsLayoutGrid": "Grid",
        "dockGroupsLayoutList": "List",
        "dockGroupsDeleteGroup": "Delete Group",
        "dockGroupsDeleteGroupAction": "Delete Group",
        "dockGroupsDeleteGroupMessage": "Delete “%@”? Only MacPilot's own helper app and configuration are removed; no third-party app is touched.",
        "dockGroupsRevealHelper": "Reveal Helper",
        "dockGroupsAppMissing": "App not found",
        "dockGroupsRelocate": "Locate…",
        "dockGroupsRemoveApp": "Remove from group",
        "dockGroupsSearchApps": "Search apps",
        "dockGroupsDone": "Done",
        "dockGroupsBasics": "Group Settings",
        "dockGroupsName": "Name",
        "dockGroupsIcon": "Icon",
        "dockGroupsIconComposite": "Composite",
        "dockGroupsIconSymbol": "Symbol",
        "dockGroupsIconEmoji": "Emoji",
        "dockGroupsIconImage": "Image",
        "dockGroupsIconHint": "Defaults to a 2×2 preview of the first four app icons.",
        "dockGroupsIconStyle": "Icon Appearance",
        "dockGroupsIconStyleSystem": "Match System",
        "dockGroupsIconStyleLight": "Light",
        "dockGroupsIconStyleDark": "Dark",
        "dockGroupsIconStyleHint": "Which appearance the helper icon in the Dock uses. Match System rebuilds it when you switch between light and dark.",
        "dockGroupsDockIconCacheHint": "macOS caches the icon of an item already pinned to the Dock. If it still shows the old icon after a change, remove it from the Dock and drag the helper back in (or log out and back in).",
        "dockGroupsChooseImage": "Choose Image…",
        "dockGroupsApps": "Apps (%d)",
        "dockGroupsAppsFooter": "Drag to reorder. MacPilot only stores a reference; it never copies, moves, or modifies the app itself.",
        "dockGroupsDropHint": "Or drag an .app here",
        "dockGroupsRunning": "Running",
        "dockGroupsHelper": "Dock Helper",
        "dockGroupsHelperUnavailable": "MacPilot's Dock helper executable is missing, so no helper app was generated. Build the full MacPilot.app with ./Scripts/build-app.sh.",
        "dockGroupsConfigWarning": "The group configuration could not be read (%@). Groups are hidden until groups.json is fixed or removed.",
        "dockGroupsAddToDock": "Add to Dock",
        "dockGroupsAddToDockHint": "Drag the generated .app onto the Dock in Finder. MacPilot never rewrites your Dock configuration.",
        "dockGroupsAddToDockGuide": "How to add to the Dock",
        "dockGroupsAddToDockGuideBody": "1. Click “Reveal in Finder” to open the DockGroups folder.\n2. Drag the group's .app onto the Dock (left of the divider).\n3. Click the Dock icon to open the secondary list.",
        "dockGroupsSafetyNote": "Safety: Dock Groups only generates MacPilot's own helpers. It never modifies, injects into, or re-signs any third-party app, so updates, TCC permissions, and code signatures are unaffected.",
        "dockGroupsReadOnlyNote": "Managed apps stay read-only: MacPilot only reads icons and version information, and launches apps through the public Workspace API.",
        "dockGroupsGroupMissing": "This group no longer exists.",
        "dockGroupsScanning": "Scanning apps…",
        "dockGroupsNoMatchingApps": "No matching apps",
        "dockGroupsAlreadyAdded": "Added",
        "dockGroupsDefaultLayout": "Default layout",
        "dockGroupsShowRunningState": "Show running state",
        "dockGroupsGroupSettings": "Group settings",
        "dockGroupsLayoutHint": "The layout new groups start with.",
        "dockGroupsGroupsSection": "Groups",
        "dockGroupsGroupSummary": "%d groups · %d apps",
    ]

    private static let localPortsChinese: [String: String] = [
        "localPorts": "本地端口",
        "localPortsSubtitle": "查看本机正在监听的服务，以及它们所属的项目和进程。",
        "localPortsListening": "%d 个监听端口",
        "localPortsClosable": "%d 个可关闭",
        "localPortsLAN": "%d 个 LAN",
        "localPortsPortCount": "监听端口",
        "localPortsClosableCount": "可关闭",
        "localPortsLANCount": "LAN 可达",
        "localPortsLastUpdated": "最后更新 %@",
        "localPortsLANWarning": "LAN 表示监听地址可能被局域网设备访问，不代表防火墙一定允许访问。",
        "localPortsScanLimitations": "部分进程信息不可用",
        "localPortsProjects": "开发项目",
        "localPortsServices": "其他服务",
        "localPortsUnknown": "未知服务",
        "localPortsProtected": "无法关闭的进程（%d）",
        "localPortsSearch": "搜索端口、项目、进程或 PID",
        "localPortsRefresh": "刷新",
        "localPortsOpen": "打开本地端口…",
        "localPortsOverview": "监听总览",
        "localPortsProcessList": "监听进程",
        "localPortsMenuMore": "还有 %d 个进程未显示…",
        "localPortsRefreshing": "正在刷新…",
        "localPortsLocal": "LOCAL",
        "localPortsLANScope": "LAN",
        "localPortsPort": "端口 %@",
        "localPortsPorts": "端口",
        "localPortsPID": "PID %@",
        "localPortsPPID": "PPID %@",
        "localPortsParentChain": "父进程链",
        "localPortsProcess": "进程",
        "localPortsUser": "用户",
        "localPortsUID": "用户 UID",
        "localPortsExecutable": "可执行文件",
        "localPortsWorkingDirectory": "工作目录",
        "localPortsArguments": "启动参数",
        "localPortsUptime": "运行时间 %@",
        "localPortsMemory": "内存占用",
        "localPortsUptimeUnderMinute": "不足 1 分钟",
        "localPortsUptimeDays": "%d 天",
        "localPortsUptimeHours": "%d 小时",
        "localPortsUptimeMinutes": "%d 分钟",
        "localPortsUptimeDaysCompact": "%d天",
        "localPortsUptimeHoursCompact": "%d小时",
        "localPortsUptimeMinutesCompact": "%d分钟",
        "localPortsStartTime": "启动时间",
        "localPortsAddresses": "监听地址",
        "localPortsProjectRoot": "项目目录 %@",
        "localPortsOwnerEvidence": "识别依据",
        "localPortsEvidenceProject": "项目标记 %@（%@）",
        "localPortsEvidenceDirectApplication": "当前进程来自应用 %@",
        "localPortsEvidenceParentApplication": "父进程 PID %d 来自应用 %@",
        "localPortsEvidenceSystemExecutable": "系统可执行文件 %@",
        "localPortsEvidenceNodePackage": "Node 包 %@（目录 %@）",
        "localPortsEvidencePythonModule": "Python 模块 %@",
        "localPortsEvidenceKnownService": "已知服务 %@",
        "localPortsEvidenceUserExecutable": "用户可执行文件 %@",
        "localPortsEvidenceUnknown": "没有足够证据",
        "localPortsOpenBrowser": "在浏览器打开",
        "localPortsRevealProject": "在访达中显示项目目录",
        "localPortsCopyPort": "复制端口",
        "localPortsCopyPID": "复制 PID",
        "localPortsCopyPath": "复制路径",
        "localPortsClose": "关闭服务",
        "localPortsCloseTitle": "关闭 %@ 的服务？",
        "localPortsCloseHint": "关闭服务会发送 SIGTERM，让进程自行退出；强制结束会发送 SIGKILL，进程来不及保存数据。",
        "localPortsOtherPorts": "该进程还监听：%@。关闭该进程将同时释放这些端口。",
        "localPortsCloseConfirm": "关闭服务",
        "localPortsForceKill": "强制结束",
        "localPortsCloseFailed": "无法关闭服务",
        "localPortsCloseResult": "关闭结果",
        "localPortsVerifying": "正在验证…",
        "localPortsClosing": "正在发送停止请求…",
        "localPortsProtectedReason": "关闭状态",
        "localPortsOtherUser": "PID %d 属于其他用户，无法关闭。",
        "localPortsProtectedRoot": "当前进程以 root 运行，不执行关闭操作。",
        "localPortsProtectedPID": "PID %d 是系统或 MacPilot 自身，不能停止。",
        "localPortsUnknownUser": "无法确认 PID %d 的用户身份。",
        "localPortsClosableProcess": "可发送停止或强制结束信号",
        "localPortsPortFreed": "端口已释放。",
        "localPortsProcessStoppedPortTaken": "原进程已停止监听，但端口现在由其他进程占用。",
        "localPortsStillListening": "已发送停止请求，但该进程仍在监听。可以再次关闭并选择强制结束。",
        "localPortsStillListeningAfterKill": "已发送强制结束信号，但该进程仍在监听。",
        "localPortsNoServices": "当前没有监听中的 TCP 服务",
        "localPortsNoSearchResults": "没有匹配的监听服务",
        "localPortsScanFailed": "扫描失败",
        "localPortsCommandFailed": "%@ 执行失败（状态码 %d）。",
        "localPortsMissingTool": "找不到系统工具 %@。",
        "localPortsNothingListening": "端口 %d 当前没有监听服务。",
        "localPortsMultipleOwners": "端口 %d 由多个进程占用（%@），请选择明确的进程。",
        "localPortsProcessNotListening": "PID %d 已不再监听端口 %d。",
        "localPortsMissingIdentity": "无法确认 PID %d 的身份，不会发送信号。",
        "localPortsMissingStartTime": "无法确认 PID %d 的启动时间，不会发送信号。",
        "localPortsProcessDisappeared": "PID %d 已退出，不会发送信号。",
        "localPortsNewPortOwner": "端口 %d 已被新的 PID %d 抢占，不会发送信号。",
        "localPortsIdentityChanged": "PID %d 的身份已变化，不会发送信号。",
        "localPortsSignalFailed": "无法向 PID %d 发送 SIGTERM（错误码 %d）。",
        "localPortsForceKillSignalFailed": "无法向 PID %d 发送 SIGKILL（错误码 %d）。",
        "localPortsVerificationFailed": "关闭前的身份验证失败，不会发送信号。",
        "localPortsRescanFailed": "已发送停止请求，但无法重新检查端口状态。",
    ]

    private static let localPortsEnglish: [String: String] = [
        "localPorts": "Local Ports",
        "localPortsSubtitle": "See listening services on this Mac and the projects and processes behind them.",
        "localPortsListening": "%d listening ports",
        "localPortsClosable": "%d closable",
        "localPortsLAN": "%d LAN",
        "localPortsPortCount": "Listening ports",
        "localPortsClosableCount": "Closable",
        "localPortsLANCount": "Reachable on LAN",
        "localPortsLastUpdated": "Updated %@",
        "localPortsLANWarning": "LAN means the bind address may be reachable from the local network; it is not a firewall verdict.",
        "localPortsScanLimitations": "Some process details are unavailable",
        "localPortsProjects": "Development Projects",
        "localPortsServices": "Other Services",
        "localPortsUnknown": "Unknown Service",
        "localPortsProtected": "Processes That Can't Be Stopped (%d)",
        "localPortsSearch": "Search ports, projects, processes, or PIDs",
        "localPortsRefresh": "Refresh",
        "localPortsOpen": "Open Local Ports…",
        "localPortsOverview": "Listening Overview",
        "localPortsProcessList": "Listening Processes",
        "localPortsMenuMore": "%d more processes not shown…",
        "localPortsRefreshing": "Refreshing…",
        "localPortsLocal": "LOCAL",
        "localPortsLANScope": "LAN",
        "localPortsPort": "Port %@",
        "localPortsPorts": "Ports",
        "localPortsPID": "PID %@",
        "localPortsPPID": "PPID %@",
        "localPortsParentChain": "Parent chain",
        "localPortsProcess": "Process",
        "localPortsUser": "User",
        "localPortsUID": "User UID",
        "localPortsExecutable": "Executable",
        "localPortsWorkingDirectory": "Working directory",
        "localPortsArguments": "Launch arguments",
        "localPortsUptime": "Uptime %@",
        "localPortsMemory": "Memory",
        "localPortsUptimeUnderMinute": "Under 1 min",
        "localPortsUptimeDays": "%d d",
        "localPortsUptimeHours": "%d h",
        "localPortsUptimeMinutes": "%d min",
        "localPortsUptimeDaysCompact": "%d d",
        "localPortsUptimeHoursCompact": "%d h",
        "localPortsUptimeMinutesCompact": "%d min",
        "localPortsStartTime": "Start time",
        "localPortsAddresses": "Listening addresses",
        "localPortsProjectRoot": "Project %@",
        "localPortsOwnerEvidence": "Recognition evidence",
        "localPortsEvidenceProject": "Project marker %@ (%@)",
        "localPortsEvidenceDirectApplication": "Current process comes from app %@",
        "localPortsEvidenceParentApplication": "Parent PID %d comes from app %@",
        "localPortsEvidenceSystemExecutable": "System executable %@",
        "localPortsEvidenceNodePackage": "Node package %@ (directory %@)",
        "localPortsEvidencePythonModule": "Python module %@",
        "localPortsEvidenceKnownService": "Known service %@",
        "localPortsEvidenceUserExecutable": "User-installed executable %@",
        "localPortsEvidenceUnknown": "Not enough evidence",
        "localPortsOpenBrowser": "Open in Browser",
        "localPortsRevealProject": "Reveal Project in Finder",
        "localPortsCopyPort": "Copy Port",
        "localPortsCopyPID": "Copy PID",
        "localPortsCopyPath": "Copy Path",
        "localPortsClose": "Stop Service",
        "localPortsCloseTitle": "Stop %@'s service?",
        "localPortsCloseHint": "Stop Service sends SIGTERM and lets the process exit on its own. Force Kill sends SIGKILL immediately, so unsaved work will be lost.",
        "localPortsOtherPorts": "This process also listens on: %@. Stopping it releases those ports too.",
        "localPortsCloseConfirm": "Stop Service",
        "localPortsForceKill": "Force Kill",
        "localPortsCloseFailed": "Couldn’t Stop Service",
        "localPortsCloseResult": "Stop Result",
        "localPortsVerifying": "Verifying…",
        "localPortsClosing": "Sending stop request…",
        "localPortsProtectedReason": "Close status",
        "localPortsOtherUser": "PID %d belongs to another user, so MacPilot can't signal it.",
        "localPortsProtectedRoot": "MacPilot is running as root, so it will not stop services.",
        "localPortsProtectedPID": "PID %d is the system or MacPilot itself and can't be stopped.",
        "localPortsUnknownUser": "The user identity for PID %d could not be verified.",
        "localPortsClosableProcess": "Stop or force-kill signals can be sent",
        "localPortsPortFreed": "The port is now free.",
        "localPortsProcessStoppedPortTaken": "The original process stopped listening, but another process now owns the port.",
        "localPortsStillListening": "The stop request was sent, but the process is still listening. Stop it again and choose Force Kill.",
        "localPortsStillListeningAfterKill": "The force-kill signal was sent, but the process is still listening.",
        "localPortsNoServices": "No TCP services are listening",
        "localPortsNoSearchResults": "No listening services match your search",
        "localPortsScanFailed": "Scan Failed",
        "localPortsCommandFailed": "%@ failed with status %d.",
        "localPortsMissingTool": "The system tool %@ is not available.",
        "localPortsNothingListening": "Nothing is listening on port %d.",
        "localPortsMultipleOwners": "Port %d has multiple owners (%@); choose a specific process.",
        "localPortsProcessNotListening": "PID %d is no longer listening on port %d.",
        "localPortsMissingIdentity": "PID %d has no verified identity; no signal was sent.",
        "localPortsMissingStartTime": "PID %d has no verified start time; no signal was sent.",
        "localPortsProcessDisappeared": "PID %d disappeared; no signal was sent.",
        "localPortsNewPortOwner": "Port %d was acquired by new PID %d; no signal was sent.",
        "localPortsIdentityChanged": "PID %d changed identity; no signal was sent.",
        "localPortsSignalFailed": "SIGTERM could not be sent to PID %d (errno %d).",
        "localPortsForceKillSignalFailed": "SIGKILL could not be sent to PID %d (errno %d).",
        "localPortsVerificationFailed": "Identity verification failed before closing; no signal was sent.",
        "localPortsRescanFailed": "The stop request was sent, but the port could not be checked again.",
    ]

    /// 快速搜索的文案。与其它新功能一样单独成表，不去挤已经非常密的 `chinese`
    /// 字典（那里加条目会拖慢类型检查）。
    private static let quickSearchChinese: [String: String] = [
        "quickSearch": "快速搜索",
        "quickSearchSubtitle": "呼出一个输入框，启动应用、打开文件或文件夹。",
        "quickSearchPlaceholder": "搜索应用、文件或文件夹…",
        "quickSearchClearQuery": "清空搜索词",
        "quickSearchOpenNow": "打开快速搜索",
        "quickSearchKindApplication": "应用",
        "quickSearchKindFile": "文件",
        "quickSearchKindFolder": "文件夹",
        "quickSearchSearching": "正在搜索…",
        "quickSearchNoResults": "MacPilot 没找到「%@」",
        "quickSearchMissingFilesHint": "iCloud 云盘等受保护的位置可能未包含在结果中。",
        "quickSearchSearchInFinder": "在访达中搜索",
        "quickSearchSearchInFinderHelp": "在访达中继续搜索当前关键词",
        "quickSearchFinderSearchFailed": "无法打开访达搜索，请在访达中按 ⌘F 重试。",
        "quickSearchRecentEmpty": "输入即可搜索应用与文件；最近用过的应用会显示在这里。",
        "quickSearchHintSelect": "选择",
        "quickSearchHintOpen": "打开",
        "quickSearchHintReveal": "在 Finder 中显示",
        "quickSearchHintClose": "关闭",
        "quickSearchDragHint": "拖动搜索框左侧的抓手可以移动面板，拖动边框可以调整大小；位置和尺寸都会记住，也可以分别回到默认。",
        "quickSearchResetPosition": "回到默认位置",
        "quickSearchResetSize": "回到默认大小",
        "quickSearchMenuAddFavorite": "添加到收藏",
        "quickSearchMenuRemoveFavorite": "从收藏移除",
        "quickSearchFavoriteMark": "已收藏",
        "quickSearchEmptyHint": "空查询时先显示收藏，再显示最近使用的应用。",
        "quickSearchPanelPositionTitle": "面板位置",
        "quickSearchFavoritesTitle": "收藏",
        "quickSearchFavoriteCount": "已收藏 %d 项",
        "quickSearchIndexBuilding": "应用列表正在建立…",
        "quickSearchIndexDisabled": "Spotlight 搜索当前不可用（索引已关闭或尚未建立），文件结果无法确认。",
        "quickSearchIndexScopeMissing": "所选目录没有被 Spotlight 索引，这部分查不出结果。",
        "quickSearchIndexNoScope": "还没有可搜索的范围，请在下方选择主目录、整台 Mac 或自定义目录。",
        "quickSearchIndexUnavailable": "这次文件查询没能启动，应用结果不受影响。",
        "quickSearchIndexUnconfirmed": "无法确认 Spotlight 是否能搜索所选位置。请稍后重试，或在访达中继续搜索。",
        "quickSearchStatusDisabled": "未启用",
        "quickSearchStatusStarting": "启动中",
        "quickSearchStatusReady": "就绪",
        "quickSearchStatusPresenting": "面板已打开",
        "quickSearchStatusSearching": "正在搜索",
        "quickSearchStatusStopping": "正在停止",
        "quickSearchIndexCount": "已索引 %d 个应用",
        "quickSearchRefreshIndex": "重新扫描应用",
        "quickSearchRuntimeTitle": "运行状态",
        "quickSearchHotkey": "全局快捷键",
        "quickSearchHotkeyRecord": "点击后按下新的组合键；Esc 取消",
        "quickSearchHotkeyInvalid": "这个组合不可用：需要修饰键，或使用了被系统保留的按键。",
        "quickSearchHotkeyRegistrationFailed": "快捷键设置失败（系统返回 %d）。请重试或换一个组合；已生效的快捷键会保留。",
        "quickSearchHotkeyCleanupPending": "快捷键清理尚未完成（系统返回 %d）。请重新设置快捷键以重试。",
        "quickSearchHotkeyConflict": "该组合已被「%@」占用，请换一个组合。",
        "quickSearchHotkeyActive": "快捷键已注册，按 %@ 即可呼出。",
        "quickSearchHotkeyInactive": "快捷键当前没有注册，呼出不可用。",
        "quickSearchFileSearchTitle": "文件搜索范围",
        "quickSearchScopeHome": "个人目录",
        "quickSearchScopeEntireMac": "整台 Mac",
        "quickSearchScopeCustom": "指定目录",
        "quickSearchScopeHint": "快速搜索显示所选范围内已被 Spotlight 索引且 MacPilot 可访问的文件。找不到文件时，可以在搜索面板里选择「在访达中搜索」。",
        "quickSearchCustomDirectoriesTitle": "指定目录",
        "quickSearchAddDirectory": "添加目录…",
        "quickSearchRemoveDirectory": "移除",
        "quickSearchNoCustomDirectories": "还没有添加目录。",
        "quickSearchCustomDirectoriesLimit": "最多 %d 个目录。",
        "quickSearchMatchScopeTitle": "匹配范围",
        "quickSearchMatchNameOnly": "只匹配名称",
        "quickSearchMatchNameAndPurpose": "名称 + 用途/描述",
        "quickSearchMatchScopeHint": "「用途」来自软件包内厂商自己写下的声明与说明：Info.plist 的分类、URL 方案、可打开的文件类型和服务菜单名，InternetAccessPolicy 的简介，以及 Electron 应用的 package.json；再按内置的中英词表互译（「下载」↔ download）。描述排在名称与用途标签之后，名称始终最优先。全部离线完成，不联网、不查 App Store。这一项只影响应用结果，文件名搜索始终只匹配名称。",
        "quickSearchErrorApplicationMissing": "%@ 已经不在原来的位置了。",
        "quickSearchErrorLaunchFailed": "%@ 启动失败。",
        "quickSearchErrorItemMissing": "%@ 已不存在或无法访问。",
        "quickSearchErrorOpenFailed": "%@ 打开失败。",
        "quickSearchErrorRevealFailed": "无法在 Finder 中显示 %@。",
        "quickSearchErrorCloudUnavailable": "%@ 还只在云端，需要先下载。",
    ]

    private static let quickSearchEnglish: [String: String] = [
        "quickSearch": "Quick Search",
        "quickSearchSubtitle": "One field to launch an app or open a file or folder.",
        "quickSearchPlaceholder": "Search apps, files and folders…",
        "quickSearchClearQuery": "Clear search",
        "quickSearchOpenNow": "Open Quick Search",
        "quickSearchKindApplication": "App",
        "quickSearchKindFile": "File",
        "quickSearchKindFolder": "Folder",
        "quickSearchSearching": "Searching…",
        "quickSearchNoResults": "MacPilot found no results for “%@”",
        "quickSearchMissingFilesHint": "Results may omit protected locations such as iCloud Drive.",
        "quickSearchSearchInFinder": "Search in Finder",
        "quickSearchSearchInFinderHelp": "Continue searching for this term in Finder",
        "quickSearchFinderSearchFailed": "Couldn't open Finder search. Press ⌘F in Finder to retry.",
        "quickSearchRecentEmpty": "Start typing to search apps and files. Recently used apps appear here.",
        "quickSearchHintSelect": "Select",
        "quickSearchHintOpen": "Open",
        "quickSearchHintReveal": "Reveal in Finder",
        "quickSearchHintClose": "Close",
        "quickSearchDragHint": "Drag the grip at the left of the search field to move the panel, or its border to resize it. Both are remembered, and each can be reset separately.",
        "quickSearchResetPosition": "Reset Position",
        "quickSearchResetSize": "Reset Size",
        "quickSearchMenuAddFavorite": "Add to Favorites",
        "quickSearchMenuRemoveFavorite": "Remove from Favorites",
        "quickSearchFavoriteMark": "Favorited",
        "quickSearchEmptyHint": "With an empty search, favorites show first, then recently used apps.",
        "quickSearchPanelPositionTitle": "Panel Position",
        "quickSearchFavoritesTitle": "Favorites",
        "quickSearchFavoriteCount": "%d favorited",
        "quickSearchIndexBuilding": "Building the app list…",
        "quickSearchIndexDisabled": "Spotlight search is unavailable (indexing is off or still building), so file results can't be confirmed.",
        "quickSearchIndexScopeMissing": "The selected folders are not indexed by Spotlight, so they can't be searched.",
        "quickSearchIndexNoScope": "No searchable scope is selected. Choose Home, the whole Mac, or a custom folder below.",
        "quickSearchIndexUnavailable": "This file query couldn't start. App results are unaffected.",
        "quickSearchIndexUnconfirmed": "Couldn’t verify Spotlight search for the selected locations. Try again later or continue in Finder.",
        "quickSearchStatusDisabled": "Disabled",
        "quickSearchStatusStarting": "Starting",
        "quickSearchStatusReady": "Ready",
        "quickSearchStatusPresenting": "Panel open",
        "quickSearchStatusSearching": "Searching",
        "quickSearchStatusStopping": "Stopping",
        "quickSearchIndexCount": "%d apps indexed",
        "quickSearchRefreshIndex": "Rescan apps",
        "quickSearchRuntimeTitle": "Runtime",
        "quickSearchHotkey": "Global shortcut",
        "quickSearchHotkeyRecord": "Click, then press a new combination; Esc cancels",
        "quickSearchHotkeyInvalid": "This combination can't be used: it needs a modifier, or the key is reserved by the system.",
        "quickSearchHotkeyRegistrationFailed": "Couldn’t set the shortcut (system status %d). Retry or choose another combination; any active shortcut is preserved.",
        "quickSearchHotkeyCleanupPending": "Shortcut cleanup is incomplete (system status %d). Set the shortcut again to retry.",
        "quickSearchHotkeyConflict": "This combination already belongs to “%@”. Choose another one.",
        "quickSearchHotkeyActive": "Registered — press %@ to open Quick Search.",
        "quickSearchHotkeyInactive": "The shortcut isn’t registered right now, so the hot key won’t open the panel.",
        "quickSearchFileSearchTitle": "File search scope",
        "quickSearchScopeHome": "Home folder",
        "quickSearchScopeEntireMac": "Whole Mac",
        "quickSearchScopeCustom": "Selected folders",
        "quickSearchScopeHint": "Quick Search shows indexed files MacPilot can access in the selected scope. If a file is missing, choose Search in Finder from the search panel.",
        "quickSearchCustomDirectoriesTitle": "Selected folders",
        "quickSearchAddDirectory": "Add folder…",
        "quickSearchRemoveDirectory": "Remove",
        "quickSearchNoCustomDirectories": "No folders added yet.",
        "quickSearchCustomDirectoriesLimit": "Up to %d folders.",
        "quickSearchMatchScopeTitle": "Match against",
        "quickSearchMatchNameOnly": "Names only",
        "quickSearchMatchNameAndPurpose": "Names + purpose/description",
        "quickSearchMatchScopeHint": "“Purpose” comes from what the vendor itself wrote inside the app bundle: the Info.plist category, URL schemes, document types and service menu names, the InternetAccessPolicy description, and an Electron app’s package.json. A built-in bilingual lexicon translates between Chinese and English (“下载” ↔ download). Descriptions rank below names and purpose tags — the name always wins. Everything happens offline; no network, no App Store lookup. App results only — file-name search still matches names alone.",
        "quickSearchErrorApplicationMissing": "%@ is no longer where it was.",
        "quickSearchErrorLaunchFailed": "%@ couldn't be launched.",
        "quickSearchErrorItemMissing": "%@ no longer exists or can't be accessed.",
        "quickSearchErrorOpenFailed": "%@ couldn't be opened.",
        "quickSearchErrorRevealFailed": "Couldn't reveal %@ in Finder.",
        "quickSearchErrorCloudUnavailable": "%@ is still in the cloud and needs to be downloaded.",
    ]

    static func value(_ key: String, language: AppLanguage, arguments: [CVarArg]) -> String {
        let useChinese: Bool
        switch language {
        case .simplifiedChinese: useChinese = true
        case .english: useChinese = false
        case .system: useChinese = Locale.autoupdatingCurrent.language.languageCode?.identifier == "zh"
        }
        let template = useChinese
            ? lookup(key, in: chineseTables)
            : lookup(key, in: englishTables)
        return arguments.isEmpty ? template : String(format: template, locale: language.locale, arguments: arguments)
    }

    /// 按优先级依次查表，等价于 `a[key] ?? b[key] ?? … ?? key`。
    ///
    /// 之前这里写成一长串 `??`：每加一个功能字典，类型检查器要枚举的组合就
    /// 翻一倍，加到第七个（CPU 监控）时 CI 上直接报
    /// "unable to type-check this expression in reasonable time"。
    /// 改成遍历数组后，后续新增字典不会再触发这个问题。
    private static func lookup(_ key: String, in tables: [[String: String]]) -> String {
        for table in tables {
            if let value = table[key] { return value }
        }
        return key
    }

    private static var chineseTables: [[String: String]] {
        [
            chinese,
            recordingSelectionChinese,
            recordingWorkflowChinese,
            memoryMonitorChinese,
            cpuMonitorChinese,
            screenCaptureFeedbackChinese,
            dockGroupsChinese,
            localPortsChinese,
            DualLinkText.zh,
            versionManagerChinese,
            quickSearchChinese,
            displayControlChinese,
            menuBarSpacingChinese, tooltipChinese,
            imageViewerChinese
        ]
    }

    private static var englishTables: [[String: String]] {
        [
            english,
            recordingSelectionEnglish,
            recordingWorkflowEnglish,
            memoryMonitorEnglish,
            cpuMonitorEnglish,
            screenCaptureFeedbackEnglish,
            dockGroupsEnglish,
            localPortsEnglish,
            DualLinkText.en,
            versionManagerEnglish,
            quickSearchEnglish,
            displayControlEnglish,
            menuBarSpacingEnglish, tooltipEnglish,
            imageViewerEnglish
        ]
    }

    private static let english: [String: String] = [
            "dualLink": "Dual Link", "dualLinkSubtitle": "Connect an iPhone over USB to split downloads or route app connections across both Wi-Fi paths.",
            "home": "Home", "homeSubtitle": "Choose the tools you need. Disabled features stay out of the sidebar and do not run in the background.",
            "homeFeatureHint": "These switches control each feature's sidebar entry and background runtime. Turn one on to add it to the sidebar.",
            "homeEnabledCount": "%d features enabled", "homeAutomation": "Automation", "homeUtilities": "Utilities",
            "homeNeedsAttention": "Needs attention",
            "homeNeedsAttentionHint": "These are the reasons for the warning in the menu bar.",
            "homeNeedsAttentionOpenAwake": "Open Awake",
            "homeNeedsAttentionRetryCleanup": "Retry release",
            "awakeIssueSystemSleepTitle": "System sleep is not blocked",
            "awakeIssueSystemSleepDetail": "macOS rejected the power assertion that blocks system sleep (%@); the Mac may still sleep.",
            "awakeIssueDisplaySleepTitle": "Display sleep is not blocked",
            "awakeIssueDisplaySleepDetail": "macOS rejected the power assertion that keeps the display on (%@); the display may still turn off.",
            "awakeIssueClosedLidTitle": "Closed-lid sleep prevention is not active",
            "awakeIssueRetirementTitle": "Background power service did not stop",
            "awakeIssueRetirementDetail": "Awake is off, but the background power service did not unload (%@) and may still be running.",
            "awakeIssueClosedLidRegistrationDetail": "The background power service could not register (%@), so the MacBook may still sleep with the lid closed. Allow the MacPilot background power service in System Settings → General → Login Items & Extensions, then check again in Awake.",
            "rules": "Exit", "settings": "Settings", "addApp": "Add app", "apps": "APPS",
            "versionLabel": "Version %@ (Build %@)",
            "quitWiFi": "Quit on selected Wi-Fi networks",
            "quitWiFiHint": "One Wi-Fi name per line, case-sensitive. Quit the app, including when active, on any match. Checked about every 10 seconds.",
            "quitWiFiPlaceholder": "Wi-Fi names (one per line)",
            "quitWiFiSummary": "Quit on Wi-Fi: %@",
            "quitWiFiPermission": "Location access is required to read Wi-Fi names. No quit is triggered when access or names are unavailable.",
            "quitWiFiAuthorize": "Allow Wi-Fi name access",
            "quitWiFiSettings": "Open Location Services settings",
            "rulesSubtitle": "Hide, close windows, or quit inactive apps, or quit apps on selected Wi-Fi networks.", "dropApp": "Drop an app to add its rule",
            "invalidDrop": "Drop a macOS application (.app) to create a rule.", "duplicateRule": "A rule for \"%@\" already exists.",
            "selfRule": "MacPilot cannot manage itself.",
            "enforcing": "Enforcing rules", "paused": "Rules paused", "enabledChecked": "%d enabled • checked %@",
            "noApps": "No apps yet", "noAppsDetail": "Add an app to automatically hide, close its windows, or quit it after inactivity.",
            "addFirstApp": "Add your first app", "edit": "Edit", "editRule": "Edit rule", "deleteRule": "Delete rule", "remove": "Remove",
            "removeConfirmTitle": "Confirm Removal", "removeConfirmMessage": "Remove “%@”? This will delete its rule.",
            "hideAfter": "Hide after %d min inactive", "closeAfter": "Close windows after %d min inactive", "quitAfter": "Quit after %d min inactive", "quitHidden": "Quit %d min after hiding",
            "addRule": "Add app rule", "editAppRule": "Edit app rule", "ruleDetail": "Choose an application, then choose one or more automatic actions.",
            "hideInactive": "Hide after inactivity", "closeInactive": "Close windows after inactivity", "quitInactive": "Quit after inactivity", "quitAfterHidden": "Quit after being hidden",
            "closeWindowHint": "Closes the app's closable windows while leaving its process running. MacPilot simulates clicking the close button in the foreground; whether the Dock icon disappears depends on whether the app retreats to the menu bar.",
            "accessibilityRequired": "Closing windows requires Accessibility access. If it remains unavailable after an update, reset the permission and quit MacPilot in one step, then reopen it and grant access. Current app: %@",
            "openAccessibilitySettings": "Open Accessibility Settings",
            "resetAccessibility": "Reset Permission and Quit",
            "resettingAccessibility": "Resetting…",
            "accessibilityRecoveryHint": "macOS still does not trust this version. If it is already enabled in the list, reset the stale permission record here.",
            "accessibilityResetFailed": "Couldn’t reset Accessibility access: %@",
            "accessibilityResetStatus": "tccutil exited with status %d",
            "cancel": "Cancel", "save": "Save", "chooseApp": "Choose an app", "chooseRunning": "Choose a running app", "browse": "Browse…",
            "application": "Application", "selectedApp": "Selected application", "changeApp": "Change app", "runningApps": "Running applications",
            "browseApplications": "Choose an app from disk", "noRunningApps": "No eligible running applications found",
            "configFile": "Configuration file", "configDescription": "Rules and preferences are stored in this local file. Updating or replacing MacPilot.app will not affect it.",
            "revealInFinder": "Show in Finder", "configSaveError": "Couldn’t save the configuration file: %@",
            "importQuitter": "Import Quitter Configuration", "importQuitterDescription": "Import rules directly from Quitter’s local preferences file; matching app identifiers already in your rules are skipped.",
            "importQuitterSuccess": "Imported %d rules and skipped %d duplicate or invalid rules.", "importQuitterEmpty": "No new rules were found to import.",
            "importQuitterError": "Couldn’t import the configuration file: %@", "importQuitterInvalid": "This is not a supported Quitter preferences file.",
            "importQuitterNotFound": "Quitter configuration file not found: %@",
            "importQuitterConfirmTitle": "Confirm Import", "importQuitterConfirmMessage": "Found %d rules to import. %d duplicate or invalid rules will be skipped. Import them?",
            "import": "Import",
            "minute": "minute", "minutes": "minutes", "language": "Language", "languageDescription": "Choose MacPilot’s display language. Changes apply immediately.",
            "systemLanguage": "System Language", "english": "English", "simplifiedChinese": "Simplified Chinese", "checkNow": "Check now",
            "closeCurrentWindow": "Close Current Window",
            "quitConfirmTitle": "Quit MacPilot?",
            "quitConfirmMessage": "Quitting stops background features such as automation rules, keyboard shortcuts, and remote control.",
            "startAtLogin": "Start at Login", "startAtLoginHint": "Launch MacPilot automatically in the background when you log in.", "quitApp": "Quit MacPilot", "enabledStatus": "MacPilot: Enabled",
            "appPresence": "Windows & Icons", "appPresenceHint": "Choose how MacPilot appears in the system. The Dock icon and the menu-bar icon are both shown after installation; hide either one here.",
            "showDockIcon": "Show Dock icon", "showMenuBarIcon": "Show menu-bar icon",
            "appPresenceOneRequiredHint": "Keep at least one of the two icons, or MacPilot can no longer be opened. Closing the main window also hides the Dock icon; if the Dock icon is the only one kept, it stays visible. A login launch shows only the menu-bar icon; the Dock icon appears once you open the main window.",
            "disabledStatus": "MacPilot: Disabled", "disableApp": "Disable MacPilot", "enableApp": "Enable MacPilot",
            "loginError": "Couldn’t update the login item: %@", "loginItemNeedsApproval": "macOS is waiting for you to allow MacPilot to start at login. Turn it on in System Settings → General → Login Items & Extensions.", "aboutAutomation": "AUTOMATION", "manageRules": "Manage app rules and interface preferences.", "githubProject": "GitHub Project", "githubProjectDescription": "View MacPilot’s source code, releases, and issue tracker on GitHub.", "githubProjectLink": "github.com/%@",
            "quitsIn": "Quits in %d min",
            "awake": "Awake", "awakeSubtitle": "Control Mac sleep behavior and keep the system running when needed.",
            "awakeKeepAwake": "Keep Awake", "awakeStop": "Stop Keeping Awake", "awakeActive": "Keeping Awake", "awakeSessionRunning": "Session running",
            "awakeMultipleSessions": "%d sessions running", "awakeOpenSettings": "Open Awake Settings…",
            "awakeDuration": "Screen-On Duration", "awake30Minutes": "30 minutes", "awakeOneHour": "1 hour", "awakeTwoHours": "2 hours", "awakeFourHours": "4 hours", "awakeUnlimited": "Indefinitely",
            "awakeScreenOnHours": "%d hours",
            "awakeCustomDuration": "Custom duration", "awakeCustomDurationValue": "%d minutes", "awakeUntilDate": "Until a specific time",
            "awakeStartSession": "Start a session", "awakeSessionDuration": "Session duration", "awakeDisplaySleepAllowed": "Allow display sleep",
            "awakeDisplaySleepHint": "The system stays running while the display may still turn off according to System Settings.", "awakeStart": "Start", "awakeStopSession": "Stop this session", "awakeStopSessionMenuItem": "Stop session %d: %@ · Started %@", "awakeActiveSessions": "Active sessions",
            "awakeSessionDetails": "Session Details", "awakeNoActiveSession": "There are no active sessions.", "awakeSource": "Source", "awakeManualSource": "Manual",
            "awakeTriggerSource": "Automation", "awakeStartedAt": "Started", "awakeEndsAt": "Ends", "awakeRunningFor": "Running %@",
            "awakeSystemSleep": "System sleep", "awakeDisplaySleep": "Display sleep", "awakePrevented": "Prevented", "awakeAllowed": "Allowed",
            "awakeBatteryProtection": "Battery Protection", "awakeLowBatteryProtection": "Stop keeping awake below the battery threshold",
            "awakeBatteryProtectionHint": "All Awake sessions end when the battery falls below this threshold.",
            "awakeSafetyActive": "Battery too low; Awake sessions were stopped", "awakePowerState": "Power State", "awakeBattery": "Battery", "awakeBatteryValue": "%d%%",
            "awakeExternalPower": "External power", "awakeCharging": "Charging", "awakeConnected": "Connected", "awakeDisconnected": "Not connected",
            "awakeYes": "Yes", "awakeNo": "No", "awakeUnknown": "Unknown", "awakeAssertionError": "Could not keep the Mac awake: %@",
            "awakeAutomation": "Automation", "awakeAutomationHint": "Keep the Mac awake automatically when application, process, power, or display conditions match.",
            "awakeNoTriggers": "No automation rules yet.", "awakeAddTrigger": "Add Rule", "awakeEditTrigger": "Edit Automation Rule",
            "awakeTriggerName": "Rule name", "awakeCondition": "Condition", "awakeAllConditions": "All conditions", "awakeAnyCondition": "Any condition",
            "awakeAddCondition": "Add condition", "awakeRemoveCondition": "Remove condition", "awakeApplicationRunning": "Application is running",
            "awakeApplicationFrontmost": "Application is frontmost", "awakeProcessRunning": "Process is running", "awakeProcessExecutable": "Executable is running",
            "awakePowerAdapter": "Power adapter connected", "awakeChargingCondition": "Battery is charging", "awakeBatteryLevelCondition": "Battery level",
            "awakeExternalDisplay": "External display", "awakeDisplayMirroringCondition": "Display mirroring is active", "awakeMinimumDisplayCount": "Minimum display count",
            "awakeComparison": "Comparison", "awakeComparisonLessThan": "Less than", "awakeComparisonLessThanOrEqual": "Less than or equal",
            "awakeComparisonEqual": "Equal", "awakeComparisonGreaterThanOrEqual": "Greater than or equal", "awakeComparisonGreaterThan": "Greater than",
            "awakeBundleID": "Bundle ID", "awakeProcessName": "Process name", "awakeExecutablePath": "Executable path",
            "awakeSystemSleepToggle": "Prevent system sleep", "awakeDisplaySleepToggle": "Prevent display sleep",
            "awakeActivationDelay": "Activation delay (seconds)", "awakeDeactivationDelay": "Deactivation delay (seconds)",
            "awakeConditionMatched": "Condition matched", "awakeSessionStopped": "Stopped manually", "awakeConditionNotMatched": "Condition not matched",
            "awakeDefaultSession": "Default Session", "awakeDefaultSessionHint": "Sessions that start automatically use the default duration here.",
            "awakeSessionConfig": "Session Setup", "awakeSessionConfigHint": "Step 1 sets the duration and awake behavior. After you click Start a session, choose automatic-start options in Step 2; other protection options live under Advanced Settings.",
            "awakeSessionProtectionTitle": "Step 2: Session Protection", "awakeSessionProtectionHint": "Choose automatic-start options. Display, screen saver, forced sleep, battery protection, and power-adapter options live under Advanced Settings, collapsed by default. The session starts only after you confirm. Options start from their defaults every time and never remember the last choice.", "awakeSessionProtectionConfirm": "Confirm and Start Session",
            "awakeAdvancedSettings": "Advanced Settings", "awakeAdvancedSettingsHint": "Display, screen saver, forced sleep, battery protection, and power adapter",
            "awakeDefaultDuration": "Default duration", "awakeAutoStartOnLaunch": "Start automatically when MacPilot launches",
            "awakeAutoStartOnWake": "Start automatically when waking from sleep",
            "awakeForceSleep": "Forced Sleep", "awakeEndOnForcedSleep": "End the session when the Mac is forced to sleep",
            "awakeDisplaySection": "Display", "awakeAllowSystemSleepWhenDisplayOff": "Allow system sleep when the display is off",
            "awakeScreenSaver": "Screen Saver", "awakeBlockScreenSaver": "Block the screen saver during sessions", "awakeScreenSaverAllowsAfter": "Allow it after %d idle minutes",
            "awakeScreenSaverAccessibilityHint": "Blocking the screen saver requires Accessibility access.",
            "awakeEndSessionBelowBattery": "End the session below %d%% battery", "awakeWarnBeforeBatteryEnd": "Warn before ending the session",
            "awakePowerAdapterSection": "Power Adapter", "awakeIgnoreBatteryOnPower": "Ignore the battery level when a power adapter is connected",
            "awakeRestartOnPowerReconnect": "Start a new session when the power adapter reconnects", "awakeRestartUsesDefaultDuration": "Uses the default duration",
            "awakeAutoStart": "Automatic Start",
            "awakeClosedLidSleep": "Keep running with lid closed",
            "awakeClosedLidSleepHint": "Keep the Mac running after the lid is closed while allowing the built-in display to turn off.",
            "awakeClosedLidSleepWarning": "Running with the lid closed may increase power usage and heat. Keep the Mac well ventilated and do not place it in a bag while tasks are running.",
            "awakeClosedLidSleepDetail": "Lid sleep",
            "awakeClosedLidServiceRequired": "MacPilot needs its background power service to keep the MacBook running when the lid is closed.",
            "awakeClosedLidServiceApprove": "Allow background service",
            "awakeClosedLidServiceRequiresApproval": "Allow the MacPilot background power service in System Settings → General → Login Items & Extensions.",
            "awakeClosedLidServiceOpenSettings": "Open System Settings",
            "awakeClosedLidServiceUnavailable": "The background power service is unavailable in this build. Use a signed release build.",
            "awakeClosedLidServiceReady": "Background service ready. Start a session and wait for “Verified” before closing your MacBook.",
            "awakeClosedLidServiceEnabling": "Enabling and checking closed-lid sleep prevention. Please wait for verification…",
            "awakeClosedLidServiceVerified": "Verified: keeps running with the lid closed, on battery or external power.",
            "awakeClosedLidServiceNotApplied": "Closed-lid sleep prevention is not active. Your MacBook may still sleep when closed. Check and repair to continue.",
            "awakeClosedLidServiceRepair": "Check and repair",
            "awakeClosedLidNotApplied": "Not active",
            "awakeClosedLidError": "Could not keep running with the lid closed: %@",
            "awakeAgentPresets": "Agent presets",
            "awakeAgentClaudeCode": "Claude Code",
            "awakeAgentCodex": "Codex",
            "awakeAgentOpenCode": "OpenCode",
            "awakeNotifyBatteryTitle": "MacPilot: Battery running low", "awakeNotifyBatteryBody": "The battery is about to drop below %d%% and the Awake sessions will end.",
            "awakeSaveProfile": "Save Profile", "awakeProfiles": "My Profiles",
            "awakeProfilesHint": "A profile stores one complete session setup, including the Step 2 protection options. Click Start to launch it exactly as saved — no need to pick the options again.",
            "awakeProfilesEmpty": "No profiles yet. Click Start a session to open Step 2, then click Save Profile to store the current setup.",
            "awakeProfileNew": "New Profile", "awakeProfileStart": "Start",
            "awakeProfileSaveTitle": "Save Current Session Setup",
            "awakeProfileSaveHint": "Stores the session duration, display, closed-lid, and battery-protection setup for one-click starts.",
            "awakeProfileName": "Profile Name", "awakeProfileNamePlaceholder": "e.g. AI Coding",
            "awakeProfileOverwriteTitle": "Overwrite Profile?", "awakeProfileOverwriteMessage": "“%@” already exists. Overwrite its setup?", "awakeProfileOverwrite": "Overwrite",
            "awakeProfileEditTitle": "Edit Profile", "awakeProfileDuplicate": "Duplicate Profile", "awakeProfileDelete": "Delete Profile",
            "awakeProfileDuplicateSuffix": " copy", "awakeProfileSaveChanges": "Save Changes", "awakeProfileActions": "Profile Actions",
            "awakeProfileDeleteTitle": "Delete Profile?", "awakeProfileDeleteMessage": "“%@” will be deleted. This cannot be undone.",
            "awakeProfileLastUsed": "Last used: %@", "awakeProfileNeverUsed": "Never used",
            "awakeQuickLaunch": "Quick Launch",
            "awakeProfileSwitchTitle": "Switch Session?", "awakeProfileSwitchMessage": "Currently running: %1$@. Switch to %2$@?", "awakeProfileSwitchConfirm": "Switch",
            "awakeRemaining": "%@ remaining",
            "awakeLaunchProfileEnabled": "Run a profile when MacPilot launches", "awakeLaunchProfilePicker": "Default Profile",
            "awakeLaunchProfileMissing": "The selected profile was deleted. Pick another one.",
            "launch": "Launch", "launchSubtitle": "Launch apps after their configured delay following login.", "launchApps": "Launch Apps",
            "addLaunchApp": "Add launch app", "addLaunchRule": "Add launch rule", "editLaunchRule": "Edit launch rule",
            "launchRuleDetail": "Choose an app and set its delay in seconds from when MacPilot starts at login.",
            "launchAfter": "Launch %d sec after login", "delaySeconds": "Delay in seconds", "launchVisibility": "After launch",
            "launchModeForeground": "Bring to front", "launchModeHidden": "Hide application", "launchModeCloseWindows": "Close windows, keep running",
            "launchForegroundHint": "Brings the application to the foreground after launch.",
            "launchHiddenHint": "Hides the application after launch and restores the previous foreground app.",
            "launchCloseWindowsHint": "Waits 10 seconds after launch, then brings the app to the foreground and simulates clicking its close button while keeping the background or menu-bar process running. Whether its Dock icon disappears depends on that app.",
            "launchCloseFailed": "The app launched, but its windows could not be closed",
            "runNow": "Run now", "cancelLaunches": "Cancel scheduled launches", "launchEnabled": "Launch plan enabled", "launchPaused": "Launch plan paused",
            "launchIn": "Launches in %d sec", "launching": "Launching", "launched": "Launched", "alreadyRunning": "Skipped: already running",
            "launchCancelled": "Cancelled", "launchFailed": "Launch failed: %@", "noLaunchApps": "No launch apps yet",
            "noLaunchAppsDetail": "Add an app and set its delay after login.", "addFirstLaunchApp": "Add your first launch app",
            "loginRequired": "Enable Start at Login to run launch rules automatically after each boot login.", "seconds": "seconds",
            "launchDuplicate": "A launch rule for \"%@\" already exists.", "launchPlanRunning": "%d launches are waiting",
            "launchPlanIdle": "No scheduled launches", "launchPlanDone": "This launch plan is complete",
            "bleUnlock": "BLE Unlock", "ble": "BLE", "bleUnlockSubtitle": "Automatically lock and unlock your Mac by proximity of a BLE device (iPhone, Apple Watch, etc.).",
            "bleAdvertisementStalledTitle": "Bluetooth advertisement stream stalled",
            "bleAdvertisementStalledMessage": "MacPilot has not received any Bluetooth advertisements for a long time, so proximity unlock cannot work right now. Missing scan callbacks do not establish a system failure; reduced advertising or connection problems may also cause missing signals. MacPilot will try to reconnect known devices and only allow automatic unlock after a fresh signal.",
            "bleConflictingInstanceTitle": "Other MacPilot instances detected",
            "bleConflictingInstanceCount": "%d other MacPilot instance(s) are running. This check cannot determine whether their Bluetooth features are enabled or establish a Bluetooth conflict.",
            "proximityGATTAdvertising": "Mac advertising",
            "proximityGATTSubscribers": "Notification subscribers",
            "proximityGATTYes": "Yes",
            "proximityGATTNo": "No",
            "proximityGATTLastReceived": "Last received",
            "proximityGATTReceivedBytes": "Received bytes",
            "proximityGATTSentBytes": "Sent bytes",
            "proximityGATTServiceUUID": "Service UUID",
            "proximityGATTEchoUUID": "Notification UUID",
            "proximityGATTWriteUUID": "Write UUID",
            "proximityGATTClearLog": "Clear test log",
            "proximityGATTTitle": "GATT connectivity test (experimental)",
            "proximityGATTSubtitle": "Advertise a test service on the Mac, wait for PilotNest to connect and echo 16 bytes back. This only proves the reversed BLE link; it does not lock or unlock anything. Start advertising here first, then start scanning in PilotNest under Settings › Connection link.",
            "proximityGATTStart": "Start advertising",
            "proximityGATTStop": "Stop advertising",
            "proximityGATTStatusIdle": "Not running",
            "proximityGATTStatusStarting": "Starting…",
            "proximityGATTStatusAdvertising": "Advertising; waiting for the iPhone",
            "proximityGATTStatusConnected": "iPhone subscribed to notifications",
            "proximityGATTStatusFailed": "Failed: %@",
            "proximityGATTLog": "Event log",
            "proximityGATTLastEcho": "Last notification queued (verified by iPhone): %@",
            "proximityGATTNoEvents": "No events yet.",
            "remoteControl": "Remote Control",
            "remoteControlSubtitle": "Lock, blank, unlock and wake-and-unlock this Mac from an iPhone on the same local network. The login password never leaves this Mac.",
            "remoteMobileAppTitle": "PilotNest for iPhone and iPad",
            "remoteMobileAppHint": "Scan the QR code to download PilotNest, or open its App Store page.",
            "remoteMobileAppQRCodeLabel": "Scan this QR code to download PilotNest",
            "remoteMobileAppStoreLink": "View in App Store",
            "remoteMobileAppSearchLabel": "App Store search keywords",
            "remoteMobileAppSearchTerms": "Mac, lock, unlock, remote, control, blank, wake, desktop, companion, focus",
            "remoteEnableSection": "iPhone Remote",
            "remoteDeviceName": "Device name",
            "remoteDeviceNameHint": "The name your iPhone sees while discovering this Mac. Changing it republishes the service.",
            "remoteApplyName": "Apply",
            "remotePairingSection": "First-time pairing",
            "remoteStartPairing": "Start pairing",
            "remotePairingOpenHint": "Allows one iPhone to pair for the next 2 minutes. The pairing code appears here.",
            "remotePairingWaiting": "Waiting for an iPhone to start pairing…",
            "remotePairingWindowOpen": "Pairing window closes in %d s",
            "remotePairingCancel": "Cancel pairing",
            "remotePairingCodeFor": "Enter this code on %@",
            "remotePairingCodeHint": "The code only proves there is no man in the middle. The long-term keys are stored separately in each device's Keychain.",
            "remotePairingCodeTitle": "Pairing code %@: enter these 6 digits on %@.",
            "remotePairedDevices": "Paired devices",
            "remoteNoPairedDevices": "No iPhone has been paired yet.",
            "remoteNeverConnected": "Never connected",
            "remoteJustNow": "Connected just now",
            "remoteMinutesAgo": "Connected %d min ago",
            "remoteHoursAgo": "Connected %d h ago",
            "remoteDaysAgo": "Connected %d d ago",
            "remotePermissions": "Permissions & status",
            "remoteStatus": "Service",
            "remoteStatusStopped": "Off",
            "remoteStatusStarting": "Starting…",
            "remoteStatusRunning": "Listening · port %d",
            "remoteStatusFailed": "Failed to start: %@",
            "remoteAccessibility": "Accessibility",
            "remoteCredential": "Unlock password",
            "remoteLocalNetwork": "Local network",
            "remoteNetworkRegistering": "Checking device discovery…",
            "remoteNetworkPermissionDenied": "Discovery blocked by the system",
            "remoteNetworkFailed": "Discovery unavailable · error %d",
            "remoteNetworkPermissionHint": "MacPilot needs local network access so PilotNest can discover and connect to this Mac. Choose Allow in the system prompt when using it for the first time.",
            "remoteNetworkNoticeTitle": "Remote control is unavailable",
            "remoteNetworkNoticeProblemLine": "Possible problem: %1$@",
            "remoteNetworkNoticeStepsLine": "How to fix: %1$@",
            "remoteNetworkDeniedProblem": "macOS rejected MacPilot's discovery request for this run (error -65570), even though Local Network is on. After an app update the system can keep the previous authorization state.",
            "remoteNetworkDeniedSteps": "Reopen MacPilot first. If discovery is still rejected, quit MacPilot, switch its Local Network toggle off and back on in System Settings → Privacy & Security → Local Network, then reopen it. Existing pairings are kept.",
            "remoteNetworkOtherConsoleUserProblem": "The Local Network permission belongs to the console account “%1$@”, while MacPilot is running in “%2$@”’s session, so macOS is applying “%1$@”’s denial.",
            "remoteNetworkOtherConsoleUserSteps": "Switch to “%1$@” (or log that account out), allow MacPilot in its System Settings → Privacy & Security → Local Network, then switch back to “%2$@” and reopen MacPilot. Reopening the app or resetting the toggle in “%2$@” cannot change it. Existing pairings are kept.",
            "remoteNetworkFailedProblem": "MacPilot cannot publish its discovery service right now, possibly because of a network change, VPN, or firewall.",
            "remoteNetworkFailedSteps": "Check the current network, VPN, and firewall settings. MacPilot retries automatically; reopen it if the failure continues. Existing pairings are kept.",
            "remoteOpenLocalNetworkSettings": "Open Local Network Settings",
            "remoteRelaunchMacPilot": "Reopen MacPilot",
            "remoteScreenState": "Screen",
            "remoteGranted": "Granted",
            "remoteNotGranted": "Not granted",
            "remoteConfigured": "Configured",
            "remoteNotConfigured": "Not configured",
            "remoteAvailable": "Available",
            "remoteUnavailable": "Unavailable",
            "remoteScreenLocked": "Locked",
            "remoteScreenUnlocked": "Unlocked",
            "remoteScreenUnknown": "Unknown",
            "bleNotConfigured": "No device set", "bleDeviceNotDetected": "Not detected", "bleNoDevice": "No device selected",
            "bleLockNow": "Lock Screen Now", "turnOffScreenNow": "Turn Off Screen", "bleDevice": "Device", "bleScanning": "Scanning…", "bleSelectDevice": "Select Device",
            "bleDeviceHint": "Open the device menu to scan for nearby BLE devices and pick your iPhone, Apple Watch, or other BLE device. The device must use a static MAC address.",
            "bleSecondDevice": "Second device (optional)", "bleSecondDeviceInfo": "Add one more device and choose how the two devices should determine presence together.",
            "bleRemoteIdentity": "Link remote-control device", "bleRemoteIdentityNone": "Not linked (original UUID only)",
            "bleRemoteIdentityHint": "Link only after confirming this is the same device. As long as PilotNest is still running (no need to open or keep it in front), the Mac authenticates each rotated Bluetooth address with the pairing key and learns it as an alias; if iOS pauses background advertising, opening the app brings it back sooner. First-time linking, rebinding, or switching phones still requires the app. Network connectivity never directly unlocks.",
            "bleIdentityAliasCount": "Authenticated UUID aliases: %d / 8 (only the newest address is monitored; older ones remain for re-authentication)",
            "bleIdentityAliasCurrent": "Current",
            "bleIdentityClearAliases": "Clear learned UUIDs",
            "bleAddSecondDevice": "Add second device", "bleRemoveSecondDevice": "Remove second device",
            "bleDeviceRelation": "Device relationship", "bleRelationAny": "Either device is near", "bleRelationAll": "Both devices are near",
            "bleDeviceRelationInfo": "“Either device” keeps the Mac unlocked when either device is near; “Both devices” requires both devices to be near.",
            "bleUnlockRSSI": "Unlock RSSI", "bleLockRSSI": "Lock RSSI", "bleLockDelay": "Delay to Lock", "bleNoSignalTimeout": "No-Signal Timeout",
            "bleCloser": "Closer", "bleFarther": "Farther", "bleDisabled": "Disable",
            "bleUnlockRSSIInfo": "Bluetooth signal strength to unlock. A larger value means the device must be closer to unlock. Choose Disable to turn off auto-unlock.",
            "bleLockRSSIInfo": "Bluetooth signal strength to lock. A smaller value means the device must be farther away to lock. Choose Disable to turn off auto-lock.",
            "bleLockDelayInfo": "How long to wait before locking after the device moves away. If it comes closer within this time, no lock occurs.",
            "bleTimeoutInfo": "Time between last signal reception and locking as “signal lost”. Increase this if you see frequent “signal lost” locking.",
            "bleWakeOnProximity": "Wake on Proximity", "bleWakeWithoutUnlocking": "Wake without Unlocking", "blePauseNowPlaying": "Pause “Now Playing” while Locked",
            "bleUseScreensaver": "Use Screensaver to Lock", "bleTurnOffScreen": "Turn Off Screen on Lock", "blePassiveMode": "Passive Mode",
            "blePassiveModeInfo": "By default it actively connects to the device and reads RSSI, which is more stable. If it interferes with other Bluetooth devices, enable Passive Mode to scan only.",
            "bleReverseGATT": "Reverse GATT proximity recognition",
            "bleReverseGATTInfo": "On by default once an iPhone is bound: during a console session the Mac advertises a reverse GATT service. A bound iPhone connects and subscribes; the Mac issues a one-time challenge and the phone signs the RSSI it measured at that moment together with a timestamp using the pairing key. Only a sample whose challenge, key and device binding all verify counts as proximity evidence for that bound device; unauthenticated, expired, replayed or unknown-device samples are ignored. The reverse signal is kept apart from the phone's advertisements, never mixed into the same RSSI series and never written as an identity alias. A manual switch-off is remembered and is not undone by a later binding. Requires a PilotNest 1.2.5 or newer build with reverse proximity support.",
            "bleReverseGATTStatus": "Reverse proximity link",
            "bleReverseGATTStatusOff": "Off",
            "bleReverseGATTStatusWaiting": "Waiting for a bound phone",
            "bleReverseGATTStatusActive": "Authenticated distance received",
            "bleReverseGATTSource": "Current distance source",
            "bleReverseGATTSourceLegacy": "Phone advertisements",
            "bleReverseGATTSourceReverse": "Reverse link",
            "bleReverseGATTSourceNone": "None yet",
            "bleSetPassword": "Set Password…",
            "bleBluetoothOff": "Bluetooth is off", "bleBackgroundSession": "Suspended: another account is using this Mac's display (new BLE addresses are still learned in the background)", "bleSuspendedLoginWindow": "Suspended: log in to this account on this Mac's screen to resume", "bleEnterPassword": "Enter your login password", "blePasswordInfo": "It will be securely stored in Keychain and used only to unlock the locked screen.",
            "blePasswordStored": "Password saved to Keychain.", "blePasswordFailed": "Couldn’t save password: %@", "blePasswordNotSet": "Login password is not set. Use Set Password….",
            "bleMinRSSI": "Set Minimum RSSI…", "bleManage": "Manage BLE Unlock", "bleManageDevices": "Manage devices in main window…",
            "bleNear": "Near", "bleAway": "Away", "bleLost": "Signal lost", "bleActive": "Active", "bleCurrentDevice": "Current device", "bleChangeDevice": "Change device",
            "bleRSSIDBm": "%ddBm", "bleRSSIActive": "%ddBm (Active)", "bleSeconds": "seconds",
            "bleSignalStrength": "Signal Strength", "bleProximityStatus": "Proximity", "bleMonitoring": "Monitoring", "bleIdle": "Idle",
            "bleThresholds": "Trigger Thresholds", "bleTiming": "Timing", "bleBehavior": "Behavior", "bleSecurity": "Password & Lock",
            "bleRangeNear": "Near", "bleRangeMid": "Mid", "bleRangeFar": "Far", "bleRangeFarFar": "Very far",
            "bleUnlockZone": "Unlock zone", "bleLockZone": "Lock zone", "bleCurrent": "Current",
            "bleNoPassword": "No password set", "blePasswordSet": "Password saved",
            "bleAccessRequired": "BLE Unlock needs Accessibility access to simulate keystrokes for unlocking and to lock the screen. Current app: %@", "bleBluetoothRequired": "Bluetooth permission is required to scan for BLE devices.",
            "bleNoDevicesFound": "No nearby BLE devices found.",
            "bleScreenLockHistory": "Recent Screen Locks", "bleScreenLockHistoryInfo": "Records recent screen lock and unlock times. Keeps up to 30 entries.", "bleScreenLockHistoryEmpty": "No screen-lock records yet.",
            "bleClearScreenLockHistory": "Clear History", "bleClearScreenLockHistoryTitle": "Clear screen-lock history?", "bleClearScreenLockHistoryMessage": "Clear all recent screen-lock records?",
            "bleScreenLockLockedAt": "Locked: %@", "bleScreenLockUnlockedAt": "Unlocked: %@", "bleScreenLockLockSource": "Lock source: %@", "bleScreenLockUnlockSource": "Unlock source: %@",
            "bleScreenLockStillLocked": "Still locked", "bleScreenLockDuration": "Locked for: %@", "bleScreenLockAutomatic": "Automatic", "bleScreenLockManual": "Manual", "bleScreenLockRemote": "iPhone Remote", "bleHour": "hour", "bleHours": "hours",
            "inputSources": "Input Sources", "inputSourcesSubtitle": "Automatically switch macOS input sources by app or browser website, with a visual indicator.",
            "inputSourcesCycleNow": "Switch to Next Input Source",
            "inputSourcesUnavailable": "No selectable keyboard input sources were found.", "inputSourcesCurrent": "Current Input Source", "inputSourcesNotDetected": "Input source not detected",
            "inputSourcesActiveApp": "Active app: %@", "refresh": "Refresh", "inputSourcesDefault": "Default Input Source",
            "inputSourcesDefaultHint": "Used when no app or website rule matches. Leave it empty to keep the system selection.", "inputSourcesNoDefault": "Do not switch automatically",
            "inputSourcesIndicator": "On-screen Indicator", "inputSourcesShowIndicator": "Show an indicator when switching", "inputSourcesIndicatorPosition": "Indicator position",
            "inputSourcesNearCursor": "Near cursor", "inputSourcesScreenCenter": "Screen center", "inputSourcesIndicatorDuration": "Display duration",
            "inputSourcesShortcuts": "Shortcuts", "inputSourcesCycleShortcut": "Enable global cycle shortcut",
            "inputSourcesCycleShortcutHint": "Press ⌥⌘I to switch to the next available input source. Accessibility access is required outside MacPilot.",
            "inputSourcesCustomShortcuts": "Custom input source shortcuts", "inputSourcesAddShortcut": "Add Shortcut",
            "inputSourcesNoShortcuts": "No direct-switch shortcuts configured yet.", "inputSourcesShortcutHint": "Press a modified key combination to record it, such as ⌥⌘1. Duplicate combinations keep the last binding.",
            "inputSourcesRecordShortcut": "Press a shortcut…",
            "inputSourcesAccessibilityRequired": "Accessibility access is required to listen for shortcuts in other apps.", "inputSourcesGrantAccessibility": "Grant Accessibility…",
            "inputSourcesAppRules": "Application Rules", "inputSourcesAppRulesHint": "Choose an input source for each app, with optional English punctuation and function-key overrides.",
            "inputSourcesNoAppRules": "No application rules yet.", "inputSourcesBrowserRules": "Browser Website Rules",
            "inputSourcesBrowserRulesHint": "Switch automatically by domain or URL in Safari, Chrome, Firefox, and other supported browsers.",
            "inputSourcesNoBrowserRules": "No browser website rules yet.", "inputSourcesEnglishPunctuation": "Force English punctuation",
            "inputSourcesFunctionKeys": "Standard Function Keys F1–F12", "inputSourcesMediaKeys": "Media Keys (brightness, volume, etc.)",
            "inputSourcesAddAppRule": "Add Application Input Source Rule", "inputSourcesEditAppRule": "Edit Application Input Source Rule",
            "inputSourcesChooseApp": "Choose an application", "inputSourcesTarget": "Target input source", "inputSourcesFunctionKeyMode": "Function-key mode",
            "inputSourcesUseSystemDefault": "Use system default", "inputSourcesAddBrowserRule": "Add Browser Website Rule",
            "inputSourcesEditBrowserRule": "Edit Browser Website Rule", "inputSourcesBrowser": "Browser",
            "inputSourcesAnyBrowser": "All supported browsers", "inputSourcesRuleType": "Match type",
            "inputSourcesDomainSuffix": "Domain suffix", "inputSourcesDomain": "Exact domain", "inputSourcesURLRegex": "URL regex",
            "inputSourcesRuleValue": "Domain or URL pattern",
            "bleSortBy": "Sort", "bleSortAdded": "Added", "bleSortName": "Name", "bleSortSignal": "Signal",
            "aboutMacPilot": "About MacPilot", "updateChannel": "Update channel", "stableChannel": "Stable", "betaChannel": "Beta",
            "stableChannelHint": "Receive stable updates only", "betaChannelHint": "Try new features early; stability issues may occur",
            "switchBetaTitle": "Switch to Beta?", "switchBetaBody": "Beta builds include features still being tested and may contain unknown issues. Continue?", "switchChannel": "Switch",
            "installedStableChannel": "Stable Channel", "installedBetaChannel": "Beta Channel",
            "softwareUpdate": "Software Update", "updateDescription": "Check GitHub Releases for versions signed and notarized by Apple.",
            "automaticUpdateChecks": "Check for updates automatically", "automaticUpdateChecksHint": "When off, launch makes no network request; use \"Check for Updates…\" instead.",
            "checkForUpdates": "Check for Updates…", "checkingForUpdates": "Checking for updates…", "upToDate": "MacPilot is up to date.",
            "updateAvailable": "Version %@ is available.", "downloadAndInstall": "Download and Install", "downloadingUpdate": "Downloading update…",
            "preparingUpdate": "Verifying and preparing the update…", "updateFailed": "Update failed: %@", "currentVersion": "Current version: %@",
            "releaseNotes": "Release Notes", "updateWillRestart": "MacPilot will restart automatically after installation.",
            "updateErrorRelease": "The GitHub release or macOS archive is invalid.", "updateErrorIntegrity": "The downloaded file failed its SHA-256 integrity check.",
            "updateErrorSource": "GitHub did not return release information (its API may be rate limiting). Try again later.",
            "updateErrorVerification": "The update failed its version, developer signature, or Gatekeeper verification.", "updateErrorSystem": "The target release requires a newer macOS version and cannot be installed on this Mac.",
            "updateErrorLocation": "MacPilot cannot update itself from this location. Move it to a writable Applications folder first.",
            "updateErrorHelper": "The updater helper is missing from this MacPilot installation.", "updateErrorNetwork": "Network request failed: %@",
            "updateErrorCommand": "Couldn’t prepare the update: %@",
            "fileCompression": "Storage Compression", "fileCompressionSubtitle": "Safely reduce the disk space used by text-based files while preserving content and visible dates.",
            "compressionFolder": "Monitored folders", "compressionNoFolder": "No folders selected", "compressionChooseFolder": "Choose Folder…",
            "compressionAddFolders": "Add Folders…", "compressionRemoveFolder": "Remove folder", "compressionFolderCount": "Monitoring %d folders",
            "compressionRemoveFolderTitle": "Remove Monitored Folder?", "compressionRemoveFolderMessage": "This folder will no longer be scanned. No files in it will be deleted or restored.\n%@",
            "compressionChoose": "Choose", "compressionAutomatic": "Compress periodically", "compressionAutomaticHint": "Processes file changes incrementally. Click the info icon to see how scanning works.",
            "compressionAutomaticInfo": "Automatic scanning", "compressionAutomaticInfoHelp": "Show automatic scanning details",
            "compressionAutomaticInfoBody": "• Watches multiple folders through macOS file events and checks only new or changed paths.\n• Briefly coalesces repeated events, then waits until a file has remained unchanged for the configured time.\n• Scans all folders when first enabled, then only newly added folders, with reconciliation every 24 hours. If file events become unreliable, it scans the affected folders.\n• Compresses files one at a time to avoid sustained CPU and disk load.\n\nSystem limit: macOS does not provide this filesystem compression for individual files larger than 512 MiB, so the app excludes them during scanning.",
            "compressionRules": "Compression Rules", "compressionExtensions": "File extensions", "compressionRecommended": "Use Recommended",
            "compressionApply": "Apply", "compressionExtensionsHint": "Separate extensions with commas or spaces. The defaults cover text, logs, and structured data.",
            "compressionMinimumSize": "Minimum file size", "compressionStableFor": "Unmodified for", "compressionMinimumSavings": "Minimum savings",
            "compressionMinutesValue": "%d min", "compressionSafetyHint": "Skips open files, resource forks, symbolic and hard links, sparse files, cloud placeholders, app bundles, and hidden folders. Content and metadata are verified before replacement.",
            "compressionAnalysis": "Space Analysis", "compressionScanNow": "Scan Now", "compressionScanPrompt": "Choose a folder and scan it to find files that are safe to compress.",
            "compressionCandidates": "Ready to compress", "compressionAlreadyCompressed": "Compressed files", "compressionSpaceSaved": "Space saved",
            "compressionViewAllCompressed": "View All %d Compressed Files", "compressionCompressedListTitle": "Compressed Files",
            "compressionPreviousPage": "Previous", "compressionNextPage": "Next",
            "compressionSearchFiles": "Search file paths", "compressionNoMatchingFiles": "No matching files", "compressionClose": "Close",
            "compressionSortBy": "Sort", "compressionSortLogicalSize": "Logical Size (Largest First)", "compressionSortActualSize": "Actual Size (Largest First)",
            "compressionUses": "%@ on disk", "compressionLogical": "%@ logical", "compressionSizeDetail": "%@ logical · %@ on disk", "compressionCompressFiles": "Compress %d Files",
            "compressionRestoreFiles": "Restore %d Files", "compressionCompressResult": "Compressed %d files and saved %@; skipped %d, failed %d.",
            "compressionRestoreResult": "Restored %d files; %d failed.", "compressionCompressing": "Compressing files…", "compressionRestoring": "Restoring files…",
            "compressionFailedFile": "Not processed: %@", "compressionRecoveryPreserved": "The original file was preserved for recovery at %@",
            "compressionErrorNoFolder": "Choose a folder first.", "compressionErrorFolderUnavailable": "The selected folder is unavailable.", "compressionErrorFileSystem": "The selected folder uses %@; filesystem compression requires APFS or HFS+.",
            "compressionErrorMonitoringUnavailable": "Folder change monitoring could not be started. Turn periodic compression off and on again.",
            "compressionErrorScan": "Could not scan the folder: %@", "compressionErrorFileChanged": "A file changed after it was scanned.",
            "compressionErrorUnavailable": "macOS could not compress this file.", "compressionErrorVerification": "The compressed copy did not match the original file.",
            "compressionErrorCommand": "The macOS compression command failed: %@", "compressionErrorCoordination": "The file could not be coordinated safely: %@", "compressionErrorFileInUse": "The file is open in another process and was skipped.", "compressionErrorReplacement": "The original file could not be replaced atomically.",
            "compressionFolderIssue": "%@: %@"
            ,
            "screenCapture": "Capture & Pin", "screenCaptureSubtitle": "Use a customizable shortcut to detect window and UI element bounds, then pin, OCR, annotate, or run low-resource scheduled captures.",
            "scScreenshotDisabled": "Screenshot capture is disabled. Enable it on the Home page first.",
            "scRecording": "Screen Recording", "scRecordingStart": "Start Recording", "scRecordingStop": "Stop Recording", "scRecordingPause": "Pause Recording", "scRecordingResume": "Resume Recording", "scRecordingCancel": "Cancel Recording", "scRecordingOpenFolder": "Open Recording Folder", "scRecordingFormat": "Format", "scRecordingCaptureMode": "Capture area", "scRecordingArea": "Selected area", "scRecordingFullscreen": "Full screen", "scRecordingApplication": "Application window", "scRecordingFPS": "Frame rate", "scRecordingFPSValue": "%d fps", "scRecordingCursor": "Show cursor", "scRecordingSystemAudio": "Record system audio", "scRecordingEncoder": "Encoder", "scRecordingEncoderH264": "H.264 (Best compatibility)", "scRecordingEncoderHEVC": "HEVC (Smaller files)", "scRecordingMicrophone": "Record microphone", "scRecordingEchoCancellation": "Echo cancellation", "scRecordingMicTrackHint": "The microphone is saved as a separate audio track so it can be adjusted independently while editing.", "scRecordingMicPermissionRequired": "Microphone permission is required to record the microphone.", "scRecordingAudioMode": "Audio only", "scRecordingAudioFormat": "Audio format", "scRecordingAudioFormatAAC": "AAC", "scRecordingAudioFormatALAC": "ALAC (Lossless)", "scRecordingAudioFormatFLAC": "FLAC (Lossless)", "scRecordingAudioQuality": "Audio quality", "scRecordingAudioQualityNormal": "Normal - 128Kbps", "scRecordingAudioQualityGood": "Good - 192Kbps", "scRecordingAudioQualityHigh": "High - 256Kbps", "scRecordingAudioQualityExtreme": "Extreme - 320Kbps", "scRecordingWithAlpha": "Record with alpha channel (HEVC With Alpha)", "scRecordingHDR": "Record HDR (macOS 15+)", "scRecordingHighRes": "Retina native resolution", "scRecordingPixelFormat": "Pixel format", "scRecordingPixelAuto": "Automatic", "scRecordingPixelYUV420p8v": "YUV 4:2:0 8-bit (Video)", "scRecordingPixelYUV420p8f": "YUV 4:2:0 8-bit (Full)", "scRecordingPixelYUV420p10v": "YUV 4:2:0 10-bit (Video)", "scRecordingPixelYUV420p10f": "YUV 4:2:0 10-bit (Full)", "scRecordingPixelBGRA": "BGRA 32-bit", "scRecordingBackground": "Window background", "scRecordingBackgroundWallpaper": "Keep wallpaper", "scRecordingBackgroundClear": "Transparent", "scRecordingBackgroundBlack": "Black", "scRecordingBackgroundWhite": "White", "scRecordingBackgroundRed": "Red", "scRecordingBackgroundGreen": "Green", "scRecordingBackgroundYellow": "Yellow", "scRecordingBackgroundOrange": "Orange", "scRecordingBackgroundGray": "Gray", "scRecordingBackgroundBlue": "Blue", "scRecordingBackgroundCustom": "Custom", "scRecordingCustomBackground": "Custom color (#RRGGBB)", "scRecordingVideoQuality": "Quality", "scRecordingQualityLow": "Low", "scRecordingQualityMedium": "Medium", "scRecordingQualityHigh": "High", "scRecordingCountdown": "Delay before recording (seconds)", "scRecordingAutoStopMinutes": "Auto stop after (minutes, 0 = off)", "scRecordingRemuxAudio": "Record microphone to main track", "scRecordingRemuxHint": "When off, system audio and the microphone are saved as two separate tracks.", "scRecordingMicDevice": "Microphone", "scRecordingDucking": "Duck other audio while recording", "scRecordingDuckingMin": "Min", "scRecordingDuckingMid": "Mid", "scRecordingDuckingMax": "Max", "scRecordingHighlightMouse": "Highlight the mouse cursor", "scRecordingHideDesktopFiles": "Exclude files on desktop", "scRecordingHideControlCenter": "Hide Control Center icons", "scRecordingIncludeMenuBar": "Include menu bar in recording", "scRecordingExcludeSelf": "Exclude this app's windows while recording", "scRecordingPreventSleep": "Prevent Mac from sleeping while recording", "scRecordingShowPreview": "Show the actions card after recording", "scRecordingShowController": "Show floating controller while recording", "scRecordingPresenterOverlayDelay": "Presenter Overlay safe delay (seconds)", "scRecordingBlocklist": "App blocklist", "scRecordingBlocklistHint": "Fullscreen and area recordings exclude the selected apps; apps launched after recording starts cannot be excluded.", "scRecordingHotKeys": "Recording hot keys", "scRecordingHotKeyStop": "Stop recording", "scRecordingHotKeyPauseResume": "Pause / Resume", "scRecordingHotKeyStartAudio": "Record Selected Audio Sources", "scRecordingHotKeyStartScreen": "Record current screen", "scRecordingHotKeyStartWindow": "Record topmost window", "scRecordingHotKeyStartArea": "Select area to record", "scRecordingHotKeySaveFrame": "Save current frame", "scRecordingHotKeyMagnifier": "Toggle screen magnifier", "scRecordingHotKeyOff": "Not set", "scRecordingCameraPermissionRequired": "Camera permission is required to use the camera or a mobile device.", "scRecordingDeviceNotFound": "The selected device could not be found.", "scRecordingNoAudio": "No audio was captured.", "scRecordingCompletedTitle": "Recording Completed", "scRecordingCompletedBody": "File saved to: %@", "scRecordingSaveFailedTitle": "Failed to save file", "scRecordingSaveFailedBody": "%@", "scRecordingMixingTitle": "Still Processing", "scRecordingMixingBody": "Mixing audio track…", "scRecordingFrameSaved": "Frame Saved", "scRecordingFrameSavedBody": "Screenshot saved to: %@", "scRecordingNoCameras": "No Cameras Found", "scRecordingDeviceLocked": "Please unlock!", "scRecordingEncoderWarningTitle": "Encoder Warning", "scRecordingEncoderWarningBody": "The VideoToolbox H.264 hardware encoder doesn't support the current resolution. Continuing with a software encoder will significantly increase CPU usage.\n\nWould you like to use H.265 instead?", "scRecordingEncoderWarningSwitch": "Use H.265", "scRecordingEncoderWarningContinue": "Continue with H.264", "scRecordingAudioOnlyHint": "Audio-only mode records system audio (and optionally the microphone) into an audio file without video.", "scRecordingSubtitle": "Record the screen, a window, or an area with system audio, microphone, camera overlay, and iPhone/iPad capture.", "scRecordingVideoGroup": "Video", "scRecordingAudioGroup": "Audio", "scRecordingBehaviorGroup": "Recording Behavior", "scRecordingOutputGroup": "Output", "scRecordingCameraRow": "Camera", "scRecordingDeviceRow": "iPhone / iPad", "scRecordingCameraHint": "In screen or area mode, place camera and device previews inside the recording area to include them.", "scRecordingStartDeviceRecording": "Record Device Screen", "scRecordingToggleShortcut": "Primary Shortcut", "scRecordingAlphaHint": "Alpha recording always uses the HEVC codec and the MOV container.", "scSecondsValue": "%d s", "scRecordingCountdownValue": "Delay before recording: %d s", "scRecordingAutoStopValue": "Auto stop after: %d min (0 = off)", "scRecordingPresenterOverlayDelayValue": "Presenter Overlay safe delay: %d s", "scRecordingCamera": "Camera & Devices", "scRecordingStopDeviceRecording": "Stop Device Recording", "scRecordingEditHotKey": "Set", "scRecordingClearHotKey": "Clear Hot Key", "scRecordingBlocklistEmpty": "No excludable apps are running.", "scDelayedCaptureShortcut": "Delayed Capture Shortcut", "scDelayedCapture": "Delayed Capture", "scDelayedCaptureHint": "Opens the capture selector after a countdown.", "scDelayedCaptureSeconds": "Delay (seconds)", "scDelayedCaptureSecondsHint": "draws the selection when it ends", "scDelayedCaptureCancel": "Cancel", "scRecordingMicLevel": "Microphone level", "scRecordingCancelArmed": "Click again to cancel the recording", "scRecordingGIFFPS": "GIF frame rate", "scRecordingGIFWidth": "GIF maximum width", "scRecordingGIFWidthValue": "%d px", "scRecordingPrepare": "Ready to Record", "scRecordingAspectHorizontal": "16:9 landscape", "scRecordingAspectVertical": "9:16 portrait", "scRecordingShowPrepareBar": "Show the ready-to-record bar before recording", "updateTranslocationTitle": "Move MacPilot to the Applications folder", "updateTranslocationBody": "MacPilot is running from a temporary translocated location, which makes Accessibility, Screen Recording, and Automation grants fail repeatedly. Quit the app, drag it into the Applications folder, and reopen it.", "scRecordingIdle": "Idle", "scRecordingPreparing": "Preparing…", "scRecordingActive": "Recording %@", "scRecordingPaused": "Paused %@", "scRecordingStopping": "Saving…", "scRecordingLastFile": "Last recording: %@", "scRecordingExportGIF": "Export GIF", "scRecordingConvertingGIF": "Converting to GIF…", "scRecordingActions": "Recording Actions", "scOpen": "Open",
            "scRecordingPermissionRequired": "Screen Recording permission is required to record the screen.", "scRecordingNoDisplay": "No display is available to record.", "scRecordingAlreadyRunning": "A screen recording is already running.", "scRecordingNotRunning": "There is no active screen recording.", "scRecordingWriterFailed": "The recording file could not be created.", "scRecordingNoVideoFrames": "No usable video frames were received.", "scRecordingStreamFailed": "Screen recording failed: %@", "scRecordingUnknownError": "Screen recording failed. Try again.", "scRecordingGIFSourceUnavailable": "The recording file could not be read.", "scRecordingGIFNoFrames": "The recording has no frames that can be used for a GIF.", "scRecordingGIFDestinationUnavailable": "The GIF output file could not be created.", "scRecordingGIFFailed": "The GIF file could not be generated.",
            "scSmartCapture": "Smart Capture", "scSmartCaptureHint": "Move the pointer to detect a window or UI element, click to capture, or press Escape/right-click to cancel.",
            "scSmartCaptureNow": "Start Capture", "scAreaCaptureNow": "Capture Area", "scApplicationWindowCaptureNow": "Capture Application Window", "scFullscreenCaptureNow": "Capture Full Screen", "scActiveWindowCaptureNow": "Capture Current Window", "scAreaAnnotateNow": "Capture and Annotate", "scOCRCaptureNow": "Capture Area and OCR", "scScrollingCaptureNow": "Scrolling Screenshot", "scObjectCutoutNow": "Object Cutout", "scEditShortcuts": "Edit Screenshot Shortcuts", "scEnableSmartCapture": "Enable the global shortcut", "scChangeShortcut": "Change Shortcut",
            "scShortcutModes": "Screenshot shortcuts", "scStartMode": "Start", "scSmartCaptureShortcut": "Smart element shortcut", "scAreaCaptureShortcut": "Area capture shortcut", "scRepeatAreaShortcut": "Repeat last area shortcut", "scApplicationWindowShortcut": "Application window shortcut", "scFullscreenCaptureShortcut": "Fullscreen capture shortcut", "scActiveWindowCaptureShortcut": "Active window shortcut", "scAreaAnnotateShortcut": "Area and annotate shortcut", "scOCRShortcut": "OCR capture shortcut", "scScrollingShortcut": "Scrolling screenshot shortcut", "scObjectCutoutShortcut": "Object cutout shortcut", "scPinCaptureShortcut": "Paste clipboard image as pin shortcut", "scPostSelectionPinShortcut": "Post-selection pin shortcut",
            "scRepeatArea": "Repeat Last Area", "scNoLastArea": "There is no previous area to repeat.",
            "scSmartCaptureAccessibilityRequired": "Smart Capture requires Accessibility access. Grant it explicitly in Settings, then try again.",
            "scPinAfterSmartCapture": "Pin after smart capture", "scPinCornerStyle": "Pin corners", "scPinCornerRounded": "Rounded", "scPinCornerSquare": "Square", "scPinCornerStyleHint": "Only the pin window's four corners change — the screenshot itself is untouched. Pins already on screen re-shape immediately.", "scSaveAfterCapture": "Save screenshots locally after capture", "scSaveAfterCaptureHint": "Automatic captures use the folder, format and quality below. Mode settings take priority. Clicking Save always writes a file.", "scCopyAfterCapture": "Copy screenshots to the clipboard", "scShowQuickAccess": "Show Quick Access after capture", "scQuickAccessTitle": "Screenshot Actions", "scQuickAccessHint": "Copy, edit, save or pin from a Quick Access card. Customize buttons, shortcuts and two-finger swipes.", "scPostCapturePerMode": "Post-capture actions by capture mode", "scPostCapturePerModeHint": "Automatic captures and Finish use these actions. Return copies a selection, finishes an edit or starts stitching a scrolling capture. Copy, Save and Pin each run only their own action.", "scPostCaptureModeLabel": "Capture mode", "scPostCaptureFollowGlobal": "Follow the global switches", "scPostCaptureFollowGlobalHint": "%@ currently uses the global switches. Clear the checkbox to customize this mode.", "scPostCaptureOpenAnnotation": "Open annotation after capture", "scPostCaptureModeArea": "Area", "scPostCaptureModeApplicationWindow": "Application window", "scPostCaptureModeActiveWindow": "Current window", "scPostCaptureModeFullscreen": "Fullscreen", "scPostCaptureModeSmartElement": "Smart element", "scPostCaptureModeScrolling": "Scrolling", "scPostCaptureModeOther": "Other capture", "scCaptureAreaUnavailable": "The last selected area is no longer available.", "scCaptureCoordinateUnavailable": "The pointer could not be mapped to a display. Try again.", "scCaptureOutsideDisplay": "The selected region is outside the display.", "scCaptureMultiDisplayAllocationFailed": "Unable to allocate a multi-display screenshot.", "scCaptureMultiDisplayCompositionFailed": "Unable to compose the multi-display screenshot.", "scCaptureTimedOut": "The screen capture timed out while waiting for a frame.", "scCapturePreparationTimedOut": "The screenshot didn't start in time. Try again.", "scCaptureCancelled": "The screen capture was cancelled.", "scCaptureAlreadyFinished": "The screen capture session has already finished.", "scCaptureInvalidFrame": "ScreenCaptureKit returned an invalid frame.", "scActiveWindowUnavailable": "No active application window was found.", "scObjectCutoutNoForeground": "No foreground object was detected.", "scObjectCutoutMaskFailed": "The foreground mask could not be rendered.",
            "scImageHosting": "Image Hosting", "scImageHostingHint": "Images are submitted only when you click Upload in the screenshot toolbar or a pin's context menu. Supports GitHub/Gitee; the image is staged on disk and streamed in chunks, with no automatic uploads.", "scImageHostingEnable": "Enable manual uploads", "scImageHostingProvider": "Code host", "scImageHostingGitHub": "GitHub", "scImageHostingGitee": "Gitee", "scImageHostingRepository": "Repository", "scImageHostingRepositoryOwnerPlaceholder": "Owner (for example, misswell)", "scImageHostingRepositoryNamePlaceholder": "Repository name (for example, images)", "scImageHostingRepositoryHint": "Use a repository where the token can write. The current image is submitted only after an explicit upload click.", "scImageHostingBranch": "Branch", "scImageHostingBranchPlaceholder": "main", "scImageHostingDirectory": "Image directory", "scImageHostingDirectoryPlaceholder": "screenshots (leave empty for the root)", "scImageHostingInvalidRepository": "Enter a valid owner, repository, branch, and directory.", "scImageHostingNotConfigured": "Image hosting is not configured.", "scImageHostingMissingCredential": "Save an access token for the selected provider first.", "scImageHostingUploadInProgress": "An image is already uploading. Please wait.", "scImageHostingFileUnavailable": "The screenshot file to upload is unavailable.", "scImageHostingUnsupportedFile": "Only image files can be uploaded.", "scImageHostingFileWriteFailed": "The image file could not be prepared for upload.", "scImageHostingRequestFailed": "Image hosting request failed: %@", "scImageHostingServerRejected": "The image hosting service returned HTTP %d: %@", "scImageHostingServerRejectedDefaultMessage": "The image hosting service rejected the upload.", "scImageHostingInvalidResponse": "The image hosting service returned an invalid response.", "scImageHostingNoPublicURL": "The image hosting response did not contain a public image URL.", "scImageHostingToken": "Access token (stored only in Keychain)", "scImageHostingTokenPlaceholder": "Enter a GitHub/Gitee token", "scImageHostingTokenSave": "Save Token", "scImageHostingTokenClear": "Clear Token", "scImageHostingTokenStored": "Token saved in Keychain", "scImageHostingTokenNotStored": "No token configured", "scImageHostingCredentialSaveFailed": "The access token could not be saved in Keychain.", "scImageHostingConfiguredHint": "Uploads start only when requested. If you copy something else while uploading, you can copy the link manually afterward.", "scImageHostingUpload": "Upload Image", "scImageHostingUploading": "Uploading image…", "scImageHostingPreparing": "Preparing image…", "scImageHostingUploadProgress": "Uploaded %d%%", "scImageHostingFinalizing": "Confirming upload…", "scImageHostingUploadSuccess": "Upload succeeded", "scImageHostingUploadSuccessMessage": "Upload succeeded. The image URL was copied to the clipboard: %@", "scImageHostingLastError": "The last upload failed: %@", "scImageHostingUploadFailed": "Image hosting upload failed", "scImageHostingUploadFailureMessage": "Upload failed: %@",
            "scImageHostingTokenGuideGitHub": "How to get one: open GitHub → Settings → Developer settings → Personal access tokens → Fine-grained tokens, create a token limited to this repository, and set Repository permissions → Contents to Read and write. The token only writes to the repository above and is stored in your Keychain.",
            "scImageHostingTokenGuideGitee": "How to get one: open Gitee → Settings → Private tokens → Generate new token, enable the projects scope, then copy it (shown only once). The token only writes to the repository above and is stored in your Keychain.",
            "scImageHostingTokenOpenSettings": "Create a token on %@",
            "scShortcutHint": "Bare keys are limited to F1–F20; letters, numbers, and other regular keys need Command, Option, Control, or Shift. Escape is reserved for cancel.",
            "scShortcutReserved": "Escape is reserved for cancelling a selection and cannot be used for capture.",
            "scShortcutModifierRequired": "Letters, numbers, and regular keys require at least one modifier.",
            "scShortcutRegistrationFailed": "The shortcut could not be registered; it may be in use by macOS or another app. The previous shortcut was kept.", "scShortcutDuplicate": "This shortcut is already assigned to %@. Choose another combination.", "scShortcutUsedByScreenshot": "This shortcut is already used by a screenshot entry point. Choose another combination.",
            "scShortcutSystemConflict": "macOS already uses this screenshot shortcut. Choose another combination or disable the conflicting item in System Settings.",
            "scSystemShortcutArea": "Conflicts with macOS area screenshot",
            "scSystemShortcutFullscreen": "Conflicts with macOS full-screen screenshot",
            "scSystemShortcutOptions": "Conflicts with macOS screenshot controls",
            "scOpenKeyboardSettings": "Open Keyboard Shortcuts settings",
            "scRecordShortcut": "Click, then press a shortcut…", "scResetShortcut": "Restore default (%@)", "scConfirm": "Confirm", "scPin": "Pin",
            "scSmartCaptureResources": "While idle, MacPilot only listens for your shortcut—no screen stream or polling. OCR and annotation load only when used. Smart elements require Accessibility access.",
            "scPinTitle": "MacPilot Pin", "scShare": "Share", "scShareFailed": "Could not prepare the file to share.", "scCopy": "Copy", "scAnnotate": "Annotate", "scClose": "Close", "scReveal": "Show in Finder", "scDelete": "Delete", "scOCR": "OCR", "scEditMedia": "Edit", "scMediaEditor": "Media Editor", "scMediaGIFEditorHint": "GIF trimming is not supported yet; you can open the file or reveal it in Finder.", "scMediaTrimStart": "Start", "scMediaTrimEnd": "End", "scMediaExportTrim": "Export Trim", "scMediaExporting": "Exporting…", "scMediaExported": "Exported: %@", "scMediaInvalidTrimRange": "Invalid trim range; keep at least 0.25 seconds.", "scMediaExporterUnavailable": "This video format cannot be exported.", "scMediaExportFailed": "Media export failed.", "scScrollingSample": "Capture Frame", "scScrollingRetry": "No overlap found. Scroll back to the previous view, then down in smaller steps. This frame was not added.", "scScrollingTitle": "Scrolling Screenshot", "scScrollingHint": "Select the moving content and scroll in one direction. The preview shows stitched content. Click Done to save.", "scScrollingFrames": "%d stitched frames", "scScrollingPreview": "Capture Preview", "scScrollingCaptured": "Captured", "scScrollingSyncing": "Syncing", "scScrollingPaused": "Paused", "scScrollingHeight": "Height %d px", "scScrollingLimit": "Sampling limit reached. Further scrolling will not be captured; click Done to stitch the captured frames.", "scScrollingStitching": "Stitching…", "scObjectCutoutFailed": "Object cutout failed: %@", "scClipboardImageUnavailable": "The clipboard does not contain an image that can be pinned.",
            "scHistory": "Screenshot & Media History", "scHistoryEmpty": "No screenshots, videos, or GIFs yet.", "scHistoryScreenshot": "Screenshot", "scHistoryVideo": "Video", "scHistoryGIF": "GIF", "scScrollingStitchFailed": "The scrolling frames could not be stitched. Try smaller scroll steps.",
            "scOCRNoText": "No text was detected.", "scOCRFailed": "Text recognition failed.", "scOCRCopied": "OCR copied to clipboard", "scOK": "OK",
            "scAnnotateTitle": "MacPilot Annotate", "scAnnotationTool": "Tool", "scAnnotationRectangle": "Rectangle",
            "scAnnotationArrow": "Arrow", "scAnnotationFilledRectangle": "Filled rectangle", "scAnnotationEllipse": "Ellipse", "scAnnotationLine": "Line", "scAnnotationBlur": "Blur", "scAnnotationSpotlight": "Spotlight", "scAnnotationCounter": "Counter", "scAnnotationHighlighter": "Highlighter", "scAnnotationPencil": "Pencil", "scAnnotationWatermark": "Watermark", "scAnnotationCrop": "Crop", "scAnnotationText": "Text", "scUndo": "Undo", "scRedo": "Redo", "scCopyAndClose": "Copy & Close", "scClearAnnotations": "Clear annotations", "scCancel": "Cancel",
            "scDone": "Done", "scAnnotationTextTitle": "Annotation text", "scAnnotationWatermarkTitle": "Add watermark", "scText": "Text", "scAdd": "Add", "scAnnotationWheelHint": "Scroll to change thickness; hold Option while scrolling to change opacity", "scAnnotationStyleValue": "Width %d · Opacity %d%%", "scAnnotationLineWidth": "Line width", "scAnnotationOpacity": "Opacity", "scAnnotationColor": "Color", "scAnnotationFill": "Fill", "scAnnotationLineStyle": "Line style", "scAnnotationLineSolid": "Solid", "scAnnotationLineDashed": "Dashed", "scAnnotationLineDotted": "Dotted", "scAnnotationHideOptions": "Hide editing options",
            "scAnnotationEraser": "Eraser", "scToolDragBar": "Drag toolbar", "scToolPickVariant": "Choose variant", "scToolOCR": "Extract Text", "scToolAnnotate": "Annotate", "scToolFinish": "Finish and Continue", "scToolSave": "Save Screenshot", "scToolMore": "More Actions", "scToolSize": "Size", "scToolClearAll": "Clear All", "scToolRoundedCorners": "Rounded Corners", "scToolShadow": "Shadow or Border", "scToolRefresh": "Refresh Capture", "scToolReselect": "Reselect", "scAdjustSelection": "Adjust Selection",
            "scOutputFolder": "Output Folder", "scNoFolder": "No folder selected", "scChooseFolder": "Choose Folder…",
            "scCaptureAllDisplays": "Scheduled captures of all displays, saved separately", "scCaptureAllDisplaysHint": "This option applies to scheduled captures. A single full-screen capture uses the display under the pointer.",
            "scShowCursor": "Include the pointer in scheduled and full-screen captures",
            "scSchedule": "Schedule", "scEnableCapture": "Enable periodic capture", "scCaptureNow": "Capture Now",
            "scBusyHours": "Busy Hours", "scStart": "Start", "scEnd": "End",
            "scBusyHoursHint": "Set the busy (working) time range. Busy and idle periods can have different capture intervals. Equal start and end means no busy period.",
            "scBusyInterval": "Busy interval", "scIdleInterval": "Idle interval",
            "scCurrentInterval": "Current interval: %d min", "scMinutesValue": "%d min",
            "scQuality": "Quality & Compression", "scFormat": "Image format",
            "scFormatHEIC": "HEIC", "scFormatJPEG": "JPEG", "scFormatPNG": "PNG",
            "scCompressionQuality": "Compression quality", "scQualityHint": "HEIC at 60%–80% is visually lossless and far smaller than PNG. Lower values reduce size; higher values improve quality.",
            "scRetention": "Auto-cleanup", "scRetentionDisabled": "No auto-cleanup", "scRetentionDays": "Keep %d days",
            "scRetentionHint": "Only expired, managed scheduled captures are cleaned up. Manually saved files are kept. Set to 0 to turn cleanup off.",
            "scStatus": "Status", "scPermissionRequired": "Screen Recording permission is required to capture the screen.",
            "scCompositeMissingDisplays": "Capture incomplete: missing display(s) {displays}.",
            "scCompositeCropFailed": "Couldn’t crop the screenshot from display {display}.",
            "scCompositeEmpty": "The composed screenshot was empty.",
            "scCompositeSizeMismatch": "Unexpected screenshot size: expected {expected}, got {actual}.",
            "qaArtifactPreparing": "Writing the screenshot file…",
            "qaArtifactFailed": "The screenshot file couldn’t be written.",
            "qaArtifactFallback": "Auto-save failed; the screenshot was kept as a temporary file.",
            "qaClipboardFailed": "Couldn’t copy to the clipboard.",
            "qaDeleteFailed": "Couldn’t delete the screenshot.",
            "scGrantPermission": "Grant Screen Recording…", "scOpenPermissionSettings": "Open Screen Recording Settings",
            "scResetPermission": "Reset Permission and Quit", "scResettingPermission": "Resetting…",
            "scPermissionRecoveryHint": "If System Settings already allows access but capture still fails, reset the stale Screen Recording permission record.",
            "scPermissionRestartHint": "Capture recovers automatically once access is granted — no restart needed. If it still fails, reset the permission and quit.",
            "scPermissionResetFailed": "Couldn’t reset Screen Recording access: %@", "scPermissionResetStatus": "tccutil exited with status %d",
            "scStatusRunning": "Running", "scCaptureCount": "Capture runs", "scScreenshotCount": "Screenshots",
            "scDiskUsage": "Output folder size", "scLastCapture": "Last capture", "scLastSize": "Last size",
            "scNextCapture": "Next capture: %@", "scYes": "Yes", "scNo": "No",
            "pictureInPicture": "Picture-in-Picture", "pictureInPictureSubtitle": "Turn any window or region into a live floating panel across Spaces.",
            "pipCaptureFocused": "Capture Focused Window", "pipCloseAll": "Close All PiP",
            "pipNoSessions": "No Picture-in-Picture windows", "pipNoSessionsDetail": "Use the configured global shortcut to capture the focused window, or use the button below.",
            "pipCreate": "Create", "pipShowHide": "Show & hide", "pipFocus": "Focus", "pipZoom": "Zoom",
            "pipGeneral": "General", "pipWindowBehavior": "Window behavior", "pipPanelUI": "Panel UI", "pipCapture": "Capture", "pipMedia": "Media", "pipDetection": "Detection", "pipPatches": "Patches",
            "pipGlobalShortcut": "Global shortcut", "pipGlobalShortcutHint": "Current shortcut: %@. Accessibility access is required in other apps. Add Shift to select a window region.",
            "pipShortcutModifier": "Modifier", "pipShortcutKey": "Trigger key",
            "pipShortcutCommandOption": "Option + Command", "pipShortcutCommandControl": "Control + Command", "pipShortcutControlOption": "Control + Option", "pipShortcutCommandControlOption": "Control + Option + Command",
            "pipShowMenuBarIcon": "Show menubar icon", "pipCheatSheet": "Cheat sheet",
            "pipCheatSheetBody": "%@ capture window · %@ + Shift select region · %@ double-click quick region · Scroll to zoom · ⌘+scroll to pan · Backspace close · Space QuickLook · +/- zoom · ⌘ double-click reset",
            "pipPosition": "Position", "pipPositionTopLeft": "Top Left", "pipPositionTopRight": "Top Right", "pipPositionBottomLeft": "Bottom Left", "pipPositionBottomRight": "Bottom Right",
            "pipAutoHide": "Auto-hide on hover", "pipAutoHideHint": "Fade the panel while the pointer is over it so you can interact with the window behind it.",
            "pipClickToFocus": "Click to focus", "pipClickToFocusHint": "A single click brings the source window to the front.",
            "pipSourceFocused": "When source window gets focused", "pipDoNothing": "Do nothing", "pipHidePanel": "Hide panel", "pipClosePanel": "Close panel",
            "pipFullscreenSpaces": "Show on fullscreen Spaces", "pipMultiWindow": "Multi-window mode", "pipMultiWindowHint": "Allow multiple different windows to be captured at the same time, each with its own PiP panel.",
            "pipShowHoverHints": "Show hover hints", "pipDimOnHover": "Dim on hover", "pipBlur": "Blur", "pipCornerRadius": "Corner radius", "pipQuickLook": "QuickLook with Space",
            "pipFrameRate": "Frame rate", "pipFrameRateHint": "Lower rates save CPU; terminals often need 1–5 fps while video may need 30–60 fps.", "pipEnhanceContrast": "Enhance contrast", "pipQuickRegion": "Enable %@ double-click quick region capture", "pipAspectLimit": "Aspect ratio limit",
            "pipMediaControls": "Enable media controls", "pipSeekBar": "Seek bar and arrow-key seeking", "pipSpacePlayPause": "Play / pause using Space", "pipYoutubeCaptions": "Captions button for YouTube",
            "pipDetectionThreshold": "Idle/change detection threshold", "pipSensitiveDetection": "Sensitive detection", "pipDetectionScript": "Detection script", "pipDetectionScriptHint": "Run a shell command on events. Environment: PIPIRI_EVENT, PIPIRI_APP, PIPIRI_BUNDLE_ID, PIPIRI_WINDOW_ID.", "pipScriptTimeout": "Script timeout",
            "pipPatchesTitle": "Off-screen rendering fixes", "pipPatchesBody": "Some browsers and Electron apps pause rendering when their windows are covered. When a fix is enabled, MacPilot relaunches that app with a background-rendering argument without modifying its app bundle.",
            "pipPatchesNoApps": "No supported browser or Electron app was found.", "pipPatchRunning": "Running", "pipPatchRelaunch": "Relaunch with fix", "pipPatchAutoApply": "Keep fixes applied automatically", "pipPatchAutoApplyHint": "When an enabled app starts normally, MacPilot relaunches it once with the off-screen rendering argument. Turn its switch off to stop applying the fix.", "pipPatchFailed": "Could not apply the off-screen rendering fix", "pipPatchDetails": "Details", "pipPatchDetailsBody": "This fix uses an officially supported Chromium/Electron launch argument. A running app must quit before relaunching, so unsaved work could be lost; MacPilot only does this when you click the button or enable automatic application.",
            "pipCustomPatchTitle": "Custom compositor apps", "pipCustomPatchBody": "Firefox, kitty, and Ghostty have no background-rendering launch flag. After backing up the original app, MacPilot can inject an independent lightweight component that makes AppKit report its windows as visible.", "pipCustomPatchNoApps": "No patchable custom-compositor app was found.", "pipCustomPatchWarning": "Patching modifies and re-signs a third-party app, which may make it request Screen Recording, Accessibility, or other permissions again. Quit the target app first. Its original bundle is stored in MacPilot's Application Support folder and can be restored.", "pipPatchInstall": "Install patch", "pipPatchRestore": "Restore original", "pipPatchInstalled": "Patch installed", "pipPatchQuitFirst": "Quit the app first", "pipPatchUpdateDetected": "Update detected; patch can be reinstalled", "pipPatchConfirmTitle": "Modify and re-sign this app?", "pipPatchConfirmBody": "MacPilot will fully back up the original app, inject its off-screen rendering component, and apply an ad-hoc signature. macOS may ask for the app's permissions again.", "pipRestoreConfirmTitle": "Restore the original app?", "pipRestoreConfirmBody": "MacPilot will replace the current app with the complete backup saved before patching. Make sure the target app is not running.", "pipPatchAnotherApp": "Patch another app…", "pipPatchRemoveCustom": "Remove from list", "choose": "Choose",
            "pipPermissionRequired": "Screen Recording permission is required to create a Picture-in-Picture window.", "pipGrantPermission": "Grant Screen Recording…", "pipOpenSettings": "Open Settings",
            "pipMediaPaused": "Media paused", "pipBack5Seconds": "Back 5 seconds", "pipForward5Seconds": "Forward 5 seconds", "pipToggleCaptions": "Toggle captions", "pipPause": "Pause", "pipPlay": "Play",
            "pipAccessibilityRequired": "Accessibility permission is required to intercept the global shortcut in other apps.", "pipGrantAccessibility": "Grant Accessibility…", "pipOpenAccessibility": "Open Accessibility Settings",
        "windowSwitcher": "Window Switcher", "windowSwitcherTitle": "Window Switcher", "windowSwitcherSubtitle": "Quickly switch between windows across applications with ⌥Tab. Hold Option to keep cycling, then release it to focus the selected window.",
            "windowSwitcherShortcut": "⌥Tab",
            "windowSwitcherIncludeMinimized": "Show minimized windows", "windowSwitcherIncludeHidden": "Show windows from hidden applications",
            "windowSwitcherShowThumbnails": "Show window thumbnails (requires Screen Recording)", "windowSwitcherShowTitles": "Show window titles",
            "windowSwitcherShowIconsOnly": "Show app icons only", "windowSwitcherPreviewSize": "Preview size",
            "windowSwitcherPreviewSmall": "Small", "windowSwitcherPreviewMedium": "Medium", "windowSwitcherPreviewLarge": "Large",
            "windowSwitcherAccessibilityRequired": "Accessibility access is required to read and focus windows from other applications.",
            "windowSwitcherGrantAccessibility": "Grant Accessibility…", "windowSwitcherAccessibilityReady": "Accessibility access is ready",
            "windowSwitcherTestNow": "Show Window Switcher Now", "windowSwitcherNoWindows": "There are no switchable windows right now.",
            "windowSwitcherMerge": "Merge Windows",
            "windowSwitcherMergeHint": "Collapse a chosen app's multiple windows into one switcher card without changing the app's actual windows.",
            "windowSwitcherAutoMerge": "Automatically merge windows",
            "windowSwitcherAddMergeApp": "Add App…",
            "windowSwitcherNoMergeApps": "No merge apps yet",
            "windowSwitcherMergeNow": "Merge",
            "windowSwitcherNotRunning": "Not running",
            "windowSwitcherRemove": "Remove",
            "smoothScrolling": "Smooth Scrolling", "smoothScrollingSubtitle": "Turn mouse-wheel deltas into continuous, trackpad-like scrolling while keeping precise control.",
            "smoothScrollingReverseSection": "Mouse direction reversal", "smoothScrollingReverseSectionHint": "Independent from smooth scrolling; disabling smooth scrolling does not disable reversal.",
            "smoothScrollingReverseEnable": "Enable mouse direction reversal",
            "smoothScrollingVertical": "Smooth vertical", "smoothScrollingHorizontal": "Smooth horizontal", "smoothScrollingReverse": "Reverse direction",
            "smoothScrollingReverseVertical": "Reverse vertical", "smoothScrollingReverseHorizontal": "Reverse horizontal",
            "smoothScrollingStep": "Minimum step", "smoothScrollingSpeed": "Speed gain", "smoothScrollingDuration": "Glide duration",
            "smoothScrollingDeadZone": "Dead zone", "smoothScrollingSimulatePhases": "Simulate trackpad phases",
            "smoothScrollingAdaptiveSpeed": "Accelerate more when scrolling faster", "smoothScrollingAdaptiveSpeedMaximum": "Auto-acceleration limit",
            "smoothScrollingBlockWithCommand": "Disable smooth scrolling while Command is held",
            "smoothScrollingAccessibilityRequired": "Smooth scrolling or mouse reversal needs Accessibility access to read and rewrite wheel events in other apps.",
            "smoothScrollingGrantAccessibility": "Grant Accessibility…", "smoothScrollingOpenAccessibility": "Open Accessibility Settings",
            "smoothScrollingAccessibilityReady": "Accessibility access is ready",
            "smoothScrollingExcludedApps": "Excluded applications",
            "smoothScrollingExcludedAppsHint": "These applications skip smoothing; each can independently reverse its wheel direction.",
            "smoothScrollingNoExcludedApps": "No excluded applications yet",
            "smoothScrollingNoAvailableApps": "No running applications available to add",
            "smoothScrollingAddExcludedApp": "Add excluded application…",
            "smoothScrollingBrowseExcludedApp": "Choose an application from disk…",
            "smoothScrollingChooseExcludedApp": "Choose an application to exclude",
            "smoothScrollingExcludedAppNotRunning": "Not running",
            "smoothScrollingExcludedAppReverse": "Reverse direction",
            "smoothScrollingRemoveExcludedApp": "Remove excluded application",
            "eventTapRetry": "Check again",
            "windowSwitcherSecureInputTitle": "⌥Tab unavailable during Secure Event Input",
            "windowSwitcherMouseSwitch": "Switch Windows with Mouse",
            "windowSwitcherSecureInputHint": "macOS is protecting keyboard input and the system shortcut is unavailable. You can reclaim ⌥Tab or switch with the mouse.",
            "windowSwitcherDirectShortcutHint": "Press ⌥Tab once to switch windows. Holding Option to browse resumes when macOS releases keyboard input protection.",
            "windowSwitcherTapUnavailableHint": "Press ⌥Tab once to switch windows. Recheck keyboard access to restore holding Option to browse.",
            "windowSwitcherReclaimShortcut": "Reclaim Shortcut",
            "windowSwitcherShortcutConflict": "macOS reports that %@ is already in use.",
            "windowSwitcherReclaimRegistered": "macOS registered ⌥Tab for MacPilot.",
            "windowSwitcherReclaimAwaitingPress": "Press ⌥Tab once to check that MacPilot receives the shortcut.",
            "windowSwitcherReclaimVerified": "MacPilot received ⌥Tab.",
            "windowSwitcherReclaimOccupied": "⌥Tab is still in use. Try again when it becomes available.",
            "windowSwitcherReclaimUnavailable": "⌥Tab is temporarily unavailable. You can switch windows with the mouse.",
            "eventTapDeniedMissingTitle": "Waiting for Accessibility access",
            "eventTapDeniedMissingDetail": "macOS has not allowed MacPilot to read and rewrite wheel and keyboard events yet. The feature resumes on its own once access is granted; no restart is needed.",
            "eventTapDeniedSystemTitle": "The system refused event taps",
            "eventTapDeniedSystemDetail": "MacPilot is listed under Accessibility, yet the system still refuses to install the event tap, so smooth scrolling and mouse reversal do nothing. Turn MacPilot off and back on in System Settings › Privacy & Security › Accessibility (or remove and re-add it), then press “Check again” — no need to restart the app.",
            "windowSwitcherEventTapDeniedSystemDetail": "MacPilot is listed under Accessibility, yet the system still refuses to install the event tap, so ⌥Tab never fires. Turn MacPilot off and back on in System Settings › Privacy & Security › Accessibility (or remove and re-add it), then press “Check again” — no need to restart the app. The window list and focusing still work from the button below.",
            "rightClickMenu": "Finder Context Menu", "rightClickMenuSubtitle": "Add file actions, applications, and new-file shortcuts to Finder’s context menu.",
            "clipboard": "Clipboard", "clipboardSubtitle": "Keeps your copy history so you can search, pin, and re-paste text, images, and files.",
            "clipboardHotkey": "Global hotkey", "clipboardHotkeyRecord": "Click and press a new shortcut…",
            "clipboardStorageLimit": "History size limit",
            "clipboardRetentionHint": "Identical content is merged into one record, with no automatic expiry. Above 2 GiB of content, the oldest unpinned records are removed first.",
            "clipboardPasteByDefault": "Paste when clicking an item (otherwise copy only)",
            "clipboardShowSearch": "Show the search field when the panel opens",
            "clipboardClearSystemClipboard": "Also clear the system clipboard when clearing history",
            "clipboardPinsAtTop": "Pinned items on top",
            "clipboardOpenNow": "Open Clipboard Panel",
            "clipboardClearHistory": "Clear History", "clipboardClearAllHistory": "Clear All History",
            "clipboardClearAllConfirm": "Are you sure you want to clear all clipboard history? This cannot be undone.",
            "clipboardAccessibilityRequired": "Pasting requires Accessibility access to simulate ⌘V.",
            "clipboardGrantAccessibility": "Grant Accessibility…",
            "clipboardAccessibilityReady": "Accessibility access is ready",
            "clipboardSearchPlaceholder": "Search clipboard history…",
            "clipboardDragHint": "Drag the header to move the window. Its position is remembered next time.",
            "clipboardHistoryEmpty": "Clipboard history is empty",
            "clipboardImageLabel": "Image",
            "clipboardItemCount": "%d items",
            "clipboardHintSelect": "select",
            "clipboardHintPaste": "paste",
            "clipboardPastePlainText": "Paste as Plain Text",
            "clipboardHintCopy": "copy",
            "clipboardHintDelete": "delete",
            "clipboardKindText": "Text",
            "clipboardKindRichText": "Rich text",
            "clipboardKindFiles": "Files",
            "clipboardKindLink": "Link",
            "clipboardPreviewCharacters": "%d characters",
            "clipboardPreviewLines": "%d lines",
            "clipboardPreviewCopies": "%d copies",
            "clipboardPreviewDimensions": "%d × %d pixels",
            "clipboardPreviewFileCount": "%d files",
            "clipboardPreviewTruncated": "Preview shows the first %d characters",
            "clipboardPreviewEmpty": "Nothing to preview"
        ]
}

@MainActor
final class MacPilotModel: ObservableObject {
    /// The title the main `Window` scene is declared with, and the only thing
    /// that identifies its NSWindow among the app's many panels.
    static let mainWindowTitle = "MacPilot"
    private static let safetyCheckInterval: Duration = .seconds(300)
    private static let closeWindowsLaunchGracePeriod: Duration = .seconds(10)

    struct StoredConfiguration: Codable {
        private static let configurationIssueLogger = Logger(
            subsystem: "com.misswell.macpilot", category: "Configuration"
        )

        var version: Int
        /// Top-level feature switches introduced by the Home page. An array of
        /// raw values keeps the configuration tolerant of future sections.
        var enabledFeatures: [String]
        var rules: [QuitRule]
        var isEnforcing: Bool
        var language: AppLanguage
        var launchRules: [LaunchRule]
        var isLaunchSchedulingEnabled: Bool
        /// Whether the *user* wants MacPilot to start at login.
        ///
        /// This is deliberately separate from the login item's live system
        /// status: replacing the app bundle during an update, or re-signing it,
        /// can make macOS drop the registration, and nothing in the system
        /// remembers what the user asked for. Persisting the intent is what
        /// lets the app re-register it instead of silently never starting again.
        var launchesAtLogin: Bool
        /// Not encoded: whether the file actually carried `launchesAtLogin`.
        /// Only the migration in `apply(_:)` cares, to tell "never opted in"
        /// apart from "opted in before this key existed".
        var launchesAtLoginWasStored = false
        var lastScheduledBootSession: String?
        /// Automatic update checks. Off means no request is issued at launch and
        /// the manual "Check for Updates" button is the only path.
        var automaticUpdateChecks: Bool
        var updateChannel: AppChannel
        var bleUnlock: BLEUnlockSettings
        var fileCompression: FolderCompressionSettings

        var screenCapture: ScreenCaptureSettings
        var screenRecording: ScreenRecordingSettings
        var pictureInPicture: PictureInPictureSettings
        var inputSources: InputSourceSettings
        var windowSwitcher: WindowSwitcherSettings
        var smoothScrolling: SmoothScrollSettings
        var clipboard: ClipboardSettings
        var awake: AwakeSettings
        var awakeTriggers: [AwakeTrigger]
        var awakeProfiles: [AwakeSessionProfile]
        var remoteControl: RemoteControlSettings
        var dockGroups: DockGroupsSettings
        var quickSearch: QuickSearchSettings
        var displayControl: DisplayControlSettings
        /// The two system entry points. Both are on by default and may never
        /// both be off (see `AppPresenceSettings`).
        var appPresence: AppPresenceSettings
        var imageViewer: ImageViewerSettings

        /// Spelled out because the custom `init(from:)` suppresses the
        /// synthesized conformance, and `launchesAtLoginWasStored` must stay a
        /// decode-only companion to `launchesAtLogin` rather than a second key
        /// in the file.
        private enum CodingKeys: String, CodingKey {
            case version, enabledFeatures, rules, isEnforcing, language
            case launchRules, isLaunchSchedulingEnabled, launchesAtLogin
            case lastScheduledBootSession, automaticUpdateChecks, updateChannel
            case bleUnlock, fileCompression
            case screenCapture, screenRecording, pictureInPicture
            case inputSources, windowSwitcher, smoothScrolling, clipboard
            case awake, awakeTriggers, awakeProfiles, remoteControl, dockGroups, quickSearch, displayControl
            case appPresence, imageViewer
        }

        init(enabledFeatures: Set<MainSection>, rules: [QuitRule], isEnforcing: Bool, language: AppLanguage, launchRules: [LaunchRule], isLaunchSchedulingEnabled: Bool, launchesAtLogin: Bool, lastScheduledBootSession: String?, automaticUpdateChecks: Bool, updateChannel: AppChannel = .stable, bleUnlock: BLEUnlockSettings, fileCompression: FolderCompressionSettings, screenCapture: ScreenCaptureSettings, screenRecording: ScreenRecordingSettings, pictureInPicture: PictureInPictureSettings, inputSources: InputSourceSettings, windowSwitcher: WindowSwitcherSettings, smoothScrolling: SmoothScrollSettings, clipboard: ClipboardSettings, awake: AwakeSettings, awakeTriggers: [AwakeTrigger], awakeProfiles: [AwakeSessionProfile], remoteControl: RemoteControlSettings, dockGroups: DockGroupsSettings, quickSearch: QuickSearchSettings, displayControl: DisplayControlSettings = DisplayControlSettings(), appPresence: AppPresenceSettings = .standard, imageViewer: ImageViewerSettings = ImageViewerSettings()) {
            version = ConfigurationSchema.currentVersion
            self.enabledFeatures = enabledFeatures.map(\.rawValue).sorted()
            self.rules = rules
            self.isEnforcing = isEnforcing
            self.language = language
            self.launchRules = launchRules
            self.isLaunchSchedulingEnabled = isLaunchSchedulingEnabled
            self.launchesAtLogin = launchesAtLogin
            self.lastScheduledBootSession = lastScheduledBootSession
            self.automaticUpdateChecks = automaticUpdateChecks
            self.updateChannel = updateChannel
            self.bleUnlock = bleUnlock
            self.fileCompression = fileCompression
            self.screenCapture = screenCapture
            self.screenRecording = screenRecording
            self.pictureInPicture = pictureInPicture
            self.inputSources = inputSources
            self.windowSwitcher = windowSwitcher
            self.smoothScrolling = smoothScrolling
            self.clipboard = clipboard
            self.awake = awake
            self.awakeTriggers = awakeTriggers
            self.awakeProfiles = awakeProfiles
            self.remoteControl = remoteControl
            self.dockGroups = dockGroups
            self.quickSearch = quickSearch
            self.displayControl = displayControl
            self.appPresence = appPresence
            self.imageViewer = imageViewer
        }

        /// Not encoded: sections that existed on disk but could not be decoded
        /// this run. Load uses it to preserve a pristine copy of the raw data
        /// before any save can overwrite it. Decode-only companion, like
        /// `launchesAtLoginWasStored`.
        var unreadableSections: [String] = []

        init(from decoder: Decoder) throws {
            var degraded: [String] = []
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
            // Configurations written before the Home page represent an
            // explicit opt-in through their existing settings, so preserve
            // their visible/running feature set on the first launch.
            enabledFeatures = Self.section([String].self, forKey: .enabledFeatures, in: container, default: MainSection.legacyEnabledFeatures, degraded: &degraded)
            rules = Self.section([QuitRule].self, forKey: .rules, in: container, default: [], degraded: &degraded)
            isEnforcing = Self.section(Bool.self, forKey: .isEnforcing, in: container, default: true, degraded: &degraded)
            language = Self.section(AppLanguage.self, forKey: .language, in: container, default: .system, degraded: &degraded)
            launchRules = Self.section([LaunchRule].self, forKey: .launchRules, in: container, default: [], degraded: &degraded)
            isLaunchSchedulingEnabled = Self.section(Bool.self, forKey: .isLaunchSchedulingEnabled, in: container, default: true, degraded: &degraded)
            launchesAtLogin = Self.section(Bool.self, forKey: .launchesAtLogin, in: container, default: false, degraded: &degraded)
            launchesAtLoginWasStored = container.contains(.launchesAtLogin)
            lastScheduledBootSession = Self.section(String?.self, forKey: .lastScheduledBootSession, in: container, default: nil, degraded: &degraded)
            automaticUpdateChecks = Self.section(Bool.self, forKey: .automaticUpdateChecks, in: container, default: true, degraded: &degraded)
            let storedChannel = Self.section(String.self, forKey: .updateChannel, in: container, default: AppChannel.stable.rawValue, degraded: &degraded)
            updateChannel = AppChannel(rawValue: storedChannel) ?? .stable
            bleUnlock = Self.section(BLEUnlockSettings.self, forKey: .bleUnlock, in: container, default: BLEUnlockSettings(), degraded: &degraded)
            fileCompression = Self.section(FolderCompressionSettings.self, forKey: .fileCompression, in: container, default: FolderCompressionSettings(), degraded: &degraded)
            screenCapture = Self.section(ScreenCaptureSettings.self, forKey: .screenCapture, in: container, default: ScreenCaptureSettings(), degraded: &degraded)
            screenRecording = Self.section(ScreenRecordingSettings.self, forKey: .screenRecording, in: container, default: ScreenRecordingSettings(), degraded: &degraded)
            if screenRecording.usedUnknownOptionFallback { degraded.append(CodingKeys.screenRecording.stringValue) }
            pictureInPicture = Self.section(PictureInPictureSettings.self, forKey: .pictureInPicture, in: container, default: PictureInPictureSettings(), degraded: &degraded)
            inputSources = Self.section(InputSourceSettings.self, forKey: .inputSources, in: container, default: InputSourceSettings(), degraded: &degraded)
            windowSwitcher = Self.section(WindowSwitcherSettings.self, forKey: .windowSwitcher, in: container, default: WindowSwitcherSettings(), degraded: &degraded)
            smoothScrolling = Self.section(SmoothScrollSettings.self, forKey: .smoothScrolling, in: container, default: SmoothScrollSettings(), degraded: &degraded)
            clipboard = Self.section(ClipboardSettings.self, forKey: .clipboard, in: container, default: ClipboardSettings(), degraded: &degraded)
            awake = Self.section(AwakeSettings.self, forKey: .awake, in: container, default: .standard, degraded: &degraded)
            awakeTriggers = Self.section([AwakeTrigger].self, forKey: .awakeTriggers, in: container, default: [], degraded: &degraded)
            if Set(awakeTriggers.map(\.id)).count != awakeTriggers.count {
                degraded.append(CodingKeys.awakeTriggers.stringValue)
            }
            awakeProfiles = Self.section([AwakeSessionProfile].self, forKey: .awakeProfiles, in: container, default: [], degraded: &degraded)
            remoteControl = Self.section(RemoteControlSettings.self, forKey: .remoteControl, in: container, default: RemoteControlSettings(), degraded: &degraded)
            dockGroups = Self.section(DockGroupsSettings.self, forKey: .dockGroups, in: container, default: DockGroupsSettings(), degraded: &degraded)
            quickSearch = Self.section(QuickSearchSettings.self, forKey: .quickSearch, in: container, default: QuickSearchSettings(), degraded: &degraded)
            displayControl = Self.section(DisplayControlSettings.self, forKey: .displayControl, in: container, default: DisplayControlSettings(), degraded: &degraded)
            appPresence = Self.section(AppPresenceSettings.self, forKey: .appPresence, in: container, default: .standard, degraded: &degraded)
            imageViewer = Self.section(ImageViewerSettings.self, forKey: .imageViewer, in: container, default: ImageViewerSettings(), degraded: &degraded)
            unreadableSections = degraded
        }

        /// 任何一节配置读不出来时，只让这一节回到默认值，绝不让整份配置
        /// 解码失败——否则一次降级或字段变动，所有功能的配置就会被默认值
        /// 整体覆盖（v1.1.482-beta.5 → beta.4 降级清空配置的教训）。
        /// 键缺失是正常演化，静默用默认值；键存在但形状对不上才记录日志，
        /// 并把该节记入 `unreadableSections` 供加载层保留原始数据。
        private static func section<T: Decodable>(
            _ type: T.Type,
            forKey key: CodingKeys,
            in container: KeyedDecodingContainer<CodingKeys>,
            default fallback: @autoclosure () -> T,
            degraded: inout [String]
        ) -> T {
            guard container.contains(key) else { return fallback() }
            guard let value = try? container.decode(type, forKey: key) else {
                configurationIssueLogger.notice("Configuration section \(key.stringValue, privacy: .public) was unreadable; falling back to its defaults")
                degraded.append(key.stringValue)
                return fallback()
            }
            return value
        }

        // Written out for the same reason as `CodingKeys`: `launchesAtLoginWasStored`
        // must not become a second persisted key.
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            try container.encode(enabledFeatures, forKey: .enabledFeatures)
            try container.encode(rules, forKey: .rules)
            try container.encode(isEnforcing, forKey: .isEnforcing)
            try container.encode(language, forKey: .language)
            try container.encode(launchRules, forKey: .launchRules)
            try container.encode(isLaunchSchedulingEnabled, forKey: .isLaunchSchedulingEnabled)
            try container.encode(launchesAtLogin, forKey: .launchesAtLogin)
            try container.encodeIfPresent(lastScheduledBootSession, forKey: .lastScheduledBootSession)
            try container.encode(automaticUpdateChecks, forKey: .automaticUpdateChecks)
            try container.encode(updateChannel, forKey: .updateChannel)
            try container.encode(bleUnlock, forKey: .bleUnlock)
            try container.encode(fileCompression, forKey: .fileCompression)
            try container.encode(screenCapture, forKey: .screenCapture)
            try container.encode(screenRecording, forKey: .screenRecording)
            try container.encode(pictureInPicture, forKey: .pictureInPicture)
            try container.encode(inputSources, forKey: .inputSources)
            try container.encode(windowSwitcher, forKey: .windowSwitcher)
            try container.encode(smoothScrolling, forKey: .smoothScrolling)
            try container.encode(clipboard, forKey: .clipboard)
            try container.encode(awake, forKey: .awake)
            try container.encode(awakeTriggers, forKey: .awakeTriggers)
            try container.encode(awakeProfiles, forKey: .awakeProfiles)
            try container.encode(remoteControl, forKey: .remoteControl)
            try container.encode(dockGroups, forKey: .dockGroups)
            try container.encode(quickSearch, forKey: .quickSearch)
            try container.encode(displayControl, forKey: .displayControl)
            try container.encode(appPresence, forKey: .appPresence)
            try container.encode(imageViewer, forKey: .imageViewer)
        }

        /// 首页开关是功能唯一的开关，详情页不再保留自己的总开关（`docs/UI_DESIGN.md`）。
        /// 旧版本允许在详情页关掉功能级开关，历史配置里可能仍是关闭的；这里按首页状态
        /// 校正，避免出现「首页开着、功能却没启动」而用户已无处可改的情况。
        ///
        /// 只改配置、不触碰运行时，所以启动路径不会因此申请蓝牙之类权限；
        /// 运行时仍由 `activateFeatureRuntime` 按校正后的状态启动。
        func aligningHomeControlledSwitches() -> Self {
            var aligned = self
            let home = Set(enabledFeatures.compactMap(MainSection.init(rawValue:)))

            if home.contains(.awake) { aligned.awake.isEnabled = true }
            if home.contains(.ble) { aligned.bleUnlock.isEnabled = true }
            if home.contains(.remoteControl) { aligned.remoteControl.isEnabled = true }
            if home.contains(.inputSources) { aligned.inputSources.isEnabled = true }
            // 截屏与贴图的首页开关对应「启用截图功能」，不是「启用定时截屏」。
            if home.contains(.capture) { aligned.screenCapture.screenshotEnabled = true }
            if home.contains(.screenRecording) { aligned.screenRecording.isEnabled = true }
            if home.contains(.pictureInPicture) { aligned.pictureInPicture.isEnabled = true }
            if home.contains(.windowSwitcher) { aligned.windowSwitcher.isEnabled = true }
            if home.contains(.smoothScrolling) { aligned.smoothScrolling.isEnabled = true }
            if home.contains(.clipboard) { aligned.clipboard.isEnabled = true }
            if home.contains(.dockGroups) { aligned.dockGroups.isEnabled = true }
            if home.contains(.quickSearch) { aligned.quickSearch.isEnabled = true }
            aligned.displayControl.isEnabled = home.contains(.displayControl)

            return aligned
        }
    }

    @Published private(set) var rules: [QuitRule] = []
    @Published private(set) var launchRules: [LaunchRule] = []
    @Published private(set) var enabledSections: Set<MainSection> = []
    @Published var isEnforcing = true { didSet { enforcingChanged() } }
    @Published var isLaunchSchedulingEnabled = true { didSet { launchSchedulingChanged() } }
    /// Automatic update checks. Persisted so the launch-time request can be
    /// switched off entirely.
    @Published var automaticUpdateChecks = true { didSet { saveIfReady() } }
    @Published var updateChannel: AppChannel = .developmentDefault {
        didSet {
            updater.setChannel(updateChannel)
            saveIfReady()
        }
    }
    @Published private(set) var lastChecked = Date()
    @Published var alertMessage: String?
    @Published private(set) var alertOffersAccessibilitySettings = false
    @Published private(set) var alertOffersAccessibilityReset = false
    @Published private(set) var alertOffersLocalNetworkSettings = false
    @Published private(set) var alertOffersRelaunch = false
    @Published private(set) var isResettingAccessibility = false
    @Published private(set) var isResettingScreenCapture = false
    /// Whether the user wants MacPilot to start at login (persisted), not the
    /// live system status. Keeping the two apart is what allows the app to
    /// re-register the login item after an update replaces the bundle: the
    /// registration is a system-side decision that can vanish without the user
    /// ever touching the toggle. `loginItemNeedsApproval` carries the one system
    /// state the user has to resolve by hand.
    @Published private(set) var launchesAtLogin = false { didSet { saveIfReady() } }
    /// True when macOS holds the registration but is waiting for the user to
    /// allow it in System Settings → General → Login Items & Extensions.
    @Published private(set) var loginItemNeedsApproval = false
    @Published var language: AppLanguage = .system { didSet { screenCapture.language = language; screenRecording.language = language; windowSwitcher.language = language; clipboard.language = language; quickSearch.language = language; displayControl.language = language; imageViewer.language = language; saveIfReady() } }
    let ble = BLEUnlockModel()
    let updater = SoftwareUpdater()
    /// True while a version switch transaction owns the app: the settings UI
    /// freezes, automatic update checks stand down, and configuration writes
    /// are blocked so the protection snapshot stays internally consistent.
    @Published private(set) var isVersionSwitching = false
    /// 版本管理：历史 Release、快照与版本切换入口。惰性构建以避免初始化竞争。
    lazy var versionManager = makeVersionManager()
    let fileCompression = FolderCompressionModel()
    let screenCapture = ScreenCaptureModel()
    let screenRecording = ScreenRecordingModel()
    lazy var screenRecordingFeature = ScreenRecordingFeature(recorder: screenRecording)
    let pictureInPicture = PictureInPictureModel()
    /// macOS 会在应用被替换（每次更新）后重置屏幕录制授权的确认状态；
    /// 守望器在授权缺失时轮询、回到前台时复检，授权恢复即广播自愈，
    /// 用户不再需要重启应用。
    let screenPermissionWatcher = ScreenRecordingPermissionWatcher()
    let inputSources = InputSourceModel()
    let windowSwitcher: WindowSwitcherModel
    let smoothScrolling = SmoothScrollModel()
    let clipboard = ClipboardModel()
    /// Awake sessions plus the privileged closed-lid power service. The
    /// service is never registered at launch; it only registers when the user
    /// first turns on "keep running with lid closed".
    let awake: AwakeSessionManager
    let awakeTriggers: AwakeTriggerEngine
    /// 会话方案：Awake 的配置模板存储，持久化在 config.json 的 awakeProfiles。
    let awakeProfiles = AwakeProfileStore()
    let quitWiFiMonitor = QuitWiFiMonitor()
    let featureLifecycle = FeatureLifecycleManager()
    lazy var exitFeature = ClosureManagedFeature(
        identifier: "exit",
        isRunning: { [weak self] in !(self?.workspaceObservers.isEmpty ?? true) },
        start: { [weak self] in
            self?.startObservingWorkspace()
            self?.startSafetyChecks()
            self?.rebuildQuitSchedule()
        },
        stop: { [weak self] in
            self?.quitWiFiMonitor.stop()
            self?.stopSafetyChecks()
            self?.cancelAllQuitTasks(resetRuntime: true)
            self?.stopObservingWorkspace()
        }
    )
    lazy var launchFeature = ClosureManagedFeature(
        identifier: "launch",
        isRunning: { [weak self] in self?.launchPlan.isRunning ?? false },
        start: { [weak self] in self?.scheduleLaunchPlanForCurrentBootIfNeeded() },
        stop: { [weak self] in
            self?.lastScheduledBootSession = nil
            self?.launchPlan.cancelAll()
        }
    )
    lazy var rightClickFeature = ClosureManagedFeature(
        identifier: "rightClick",
        isRunning: { [weak self] in self?.rightClickMenu.isRunning ?? false },
        start: { [weak self] in self?.startRightClickMenu() },
        stop: { [weak self] in self?.rightClickMenu.stop() }
    )
    lazy var memoryMonitor = MemoryMonitorModel()
    lazy var cpuMonitor = CPUMonitorModel()
    /// iPhone remote control. Lazily created so it can reference `self` for
    /// persistence and share the BLE model's screen control service.
    lazy var remoteDeviceStore = RemoteDeviceStore(persist: { [weak self] in self?.saveIfReady() })
    lazy var remoteControl = RemoteControlServer(
        deviceStore: remoteDeviceStore,
        screenControl: ble.screenControl,
        dockGroups: DockGroupsRemoteHost(model: dockGroups),
        sidecar: SidecarService()
    )
    /// Dock Groups：分组配置 + 每个分组的 Helper App。
    let dockGroups = DockGroupsModel()
    /// Local Ports is deliberately idle until its page becomes visible.
    let localPorts = LocalPortsModel()
    private let dualLinkOwner = OnDemandFeatureSession<DualLinkSession>(
        make: { DualLinkSession() }, stop: { $0.shutdown() }
    )

    func dualLinkSessionIfEnabled() -> DualLinkSession? {
        guard !hasShutdown, isFeatureEnabled(.dualLink) else { return nil }
        return dualLinkOwner.session()
    }
    /// 快速搜索：应用启动 + 文件名搜索。构造只做对象分配——扫盘、建面板、
    /// 起 Spotlight 全部推迟到 `start()`。
    let quickSearch = QuickSearchModel()
    let displayControl = DisplayControlModel()
    let tooltipCleanup = TooltipCleanup()
    let imageViewer = ImageViewerFeature()
    /// The Dock and menu-bar icon switches. Persisted intent only; the
    /// controller that applies it lives in `MacPilotApp`, because it needs the
    /// status item that the app owns.
    @Published private(set) var appPresence = AppPresenceSettings.standard
    /// True while the main window is on screen; the Dock icon follows it when
    /// both entry points are enabled. Seeded from the launch context so the
    /// first applied policy already matches the window that is about to
    /// appear — a login launch stays in the menu bar.
    @Published private(set) var isMainWindowOpen: Bool
    /// The live controller, once the App has created it. Weak so a released
    /// controller is never resurrected by a settings change.
    weak var presenceController: AppPresenceController?
    @Published var requestedSection: MainSection?
    /// Whether the main window holds its settings UI, and which page it opens
    /// on. False content is the normal state of a menu-bar app: the window
    /// exists, and nothing else does.
    @Published private(set) var mainContent: MainWindowContentState
    /// Page to show the next time the content is built, so closing the window
    /// no longer costs the user their place in it.
    var lastMainSection: MainSection = .home
    /// Set by the menu bar/deep-link shortcut entry so the capture settings
    /// can present the recorder immediately after the main window is opened.
    @Published var requestedCaptureShortcutEditor = false
    private let launchPlan = LaunchPlanScheduler()
    @Published private(set) var launchStates: [UUID: LaunchRuntimeState] = [:]
    @Published private(set) var quitDeadlines: [UUID: Date] = [:]
    private var quitRuntimeStates: [UUID: QuitRuntimeState] = [:]
    private var quitTasks: [UUID: Task<Void, Never>] = [:]
    private var quitWakeDeadlines: [UUID: Date] = [:]
    private let safetyCheckTask = BackgroundTask()
    private let workspaceObservers = ObserverBag()
    var resourceRuntimeCounts: ResourceRuntimeCounts {
        ResourceRuntimeCounts(
            eventTaps: screenCapture.activeEventTapCount
                + pictureInPicture.activeEventTapCount
                + inputSources.activeEventTapCount
                + windowSwitcher.activeEventTapCount
                + smoothScrolling.activeEventTapCount,
            activeCaptures: (screenCapture.isCapturing ? 1 : 0)
                + (screenRecording.state == .recording || screenRecording.state == .paused || screenRecording.state == .stopping ? 1 : 0),
            externalObservers: rightClickMenu.activeObserverCount,
            processIconEntries: cpuMonitor.store.icons.count + memoryMonitor.store.icons.count,
            processIconBytes: cpuMonitor.store.icons.estimatedBytes + memoryMonitor.store.icons.estimatedBytes,
            windowCacheEntries: windowSwitcher.cachedThumbnailCount,
            windowCacheBytes: windowSwitcher.cachedThumbnailBytes,
            loadedClipboardContentBytes: clipboard.loadedContentBytes
        )
    }
    /// Tokens for observers that live as long as the app (termination, deep
    /// links). Stored so `shutdown()` can remove them deterministically.
    private let lifetimeObservers = ObserverBag()
    private var hasShutdown = false
    private var lastScheduledBootSession: String?
    private var isLoading = false
    private let configurationURL: URL
    private let configurationStore: ConfigStore

    init(showsMainWindowAtLaunch: Bool = !AppLaunchContext.wasLaunchedAtLogin,
         mainWindowOpener: MainWindowOpener? = nil,
         windowSwitcher: WindowSwitcherModel = WindowSwitcherModel()) {
        self.windowSwitcher = windowSwitcher
        isMainWindowOpen = showsMainWindowAtLaunch
        mainContent = MainWindowContentState(loadedAtLaunch: showsMainWindowAtLaunch)
        // Resolve whatever a previous version switch left behind — pending
        // configuration restores and the updater's rollback bookkeeping —
        // before anything reads or writes configuration.
        let switchConfirmation = VersionSwitchStartup.run()
        // A previous session may have died while holding a blank screen; replay
        // its saved backlight levels before anything else touches a display.
        DisplayBlankRecovery.recover(store: .standard)
        DisplayPower.scheduleDisplayRecoveryRetries()
        awake = AwakeSessionManager(
            closedLidSleepController: ClosedLidSleepController(),
            lidStateMonitor: LidStateMonitor()
        )
        // The Home-page selection is loaded before Awake installs any process
        // observers. This keeps a new installation genuinely idle until the
        // user opts into the feature.
        awakeTriggers = AwakeTriggerEngine(sessionManager: awake, activateImmediately: false)
        configurationURL = Self.defaultConfigurationURL()
        configurationStore = ConfigStore(url: configurationURL)
        launchPlan.$states.assign(to: &$launchStates)
        configurationStore.onError = { [weak self] error in
            guard let self else { return }
            self.showAlert(self.t("configSaveError", error.localizedDescription))
        }
        updater.isVersionSwitchInProgress = { [weak self] in self?.isVersionSwitching ?? false }
        isLoading = true
        load()
        // BLE Unlock proves a rotated phone address with the pairing key, so a
        // pocketed phone that never opens PilotNest can still unlock the Mac.
        ble.remoteOwnDeviceIDProvider = { [weak self] in self?.remoteDeviceStore.deviceID }
        ble.remotePairingKeyProvider = { [weak self] clientID in
            self?.remoteDeviceStore.pairingKey(for: clientID)
        }
        ble.reconcileRemoteIdentities(remoteDeviceStore.pairedIdentityFingerprints)
        updater.setChannel(updateChannel)
        isLoading = false
        FeatureRegistry.shared.registerAll(model: self, in: featureLifecycle)
        if !isFeatureEnabled(.displayControl) {
            displayControl.removeUnusedServiceRegistration()
        }
        if !isFeatureEnabled(.awake) {
            awake.cleanupUnusedPowerServiceIfDisabled()
        }
        save()
        refreshLoginItemApprovalState()
        restoreLoginItemIfNeeded()
        remoteControl.onPairingCodePresented = { [weak self] code, clientName in
            self?.presentRemotePairingCode(code: code, clientName: clientName)
        }
        remoteControl.onRunningStateChanged = { [weak self] in
            self?.refreshScreenStateObservation()
        }
        remoteControl.onLocalNetworkPermissionDenied = { [weak self] in
            guard let self else { return }
            if let consoleUser = LocalNetworkSessionDiagnosis.otherConsoleUser(
                consoleUser: self.remoteControl.localNetworkConsoleUser,
                processUser: LocalNetworkSessionDiagnosis.processUserName()
            ) {
                let processUser = LocalNetworkSessionDiagnosis.processUserName()
                let problem = self.t("remoteNetworkOtherConsoleUserProblem", consoleUser, processUser)
                let steps = self.t("remoteNetworkOtherConsoleUserSteps", consoleUser, processUser)
                self.showAlert(
                    self.t("remoteNetworkNoticeProblemLine", problem)
                        + "\n\n"
                        + self.t("remoteNetworkNoticeStepsLine", steps)
                )
            } else {
                self.showAlert(
                    self.t("remoteNetworkNoticeProblemLine", self.t("remoteNetworkDeniedProblem"))
                        + "\n\n"
                        + self.t("remoteNetworkNoticeStepsLine", self.t("remoteNetworkDeniedSteps"))
                )
                self.alertOffersLocalNetworkSettings = true
                self.alertOffersRelaunch = true
            }
        }
        remoteControl.onLocalNetworkAvailable = { [weak self] in
            guard let self, self.alertOffersLocalNetworkSettings else { return }
            self.dismissAlert()
        }
        remoteDeviceStore.onPairedIdentitiesChanged = { [weak self] in
            guard let self else { return }
            self.ble.reconcileRemoteIdentities(self.remoteDeviceStore.pairedIdentityFingerprints)
        }
        remoteControl.isBLEIdentityLearningEnabled = { [weak self] clientID, fingerprint in
            self?.ble.hasIdentityBinding(clientID: clientID, keyFingerprint: fingerprint) ?? false
        }
        remoteControl.onAuthenticatedBLEIdentity = { [weak self] clientID, fingerprint, uuid in
            self?.ble.learnAuthenticatedBLEIdentity(clientID: clientID, keyFingerprint: fingerprint, peripheralUUID: uuid)
        }
        // One observer owns every teardown path. `willTerminate` is delivered
        // synchronously on the main thread, so `shutdown()` must stay
        // synchronous: scheduling it in a `Task` loses the work at exit.
        lifetimeObservers.add(NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdown() }
        })
        lifetimeObservers.add(NotificationCenter.default.addObserver(
            forName: .macPilotDeepLink,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let url = notification.object as? URL else { return }
            Task { @MainActor in self?.handleDeepLink(url) }
        })
        // Closing is the only signal that nothing is showing the content any
        // more. Hiding it (`orderOut`) is not: a window the user may raise
        // again in a second should keep its state, while one they closed
        // should give its view graph back. `willClose` is the AppKit hook, and
        // the release waits a turn so the window never blanks mid-animation.
        lifetimeObservers.add(NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self, weak mainWindowOpener] notification in
            guard let window = notification.object as? NSWindow else { return }
            MainActor.assumeIsolated {
                guard let self,
                      mainWindowOpener?.owns(window) ?? Self.isSettingsWindowCandidate(window) else { return }
                // Deferred one main-actor turn so the window is never blanked
                // while it is still animating closed. The token makes that turn
                // safe to lose: a reopen in the meantime owns the content now.
                DiagnosticLog.write("MainWindow", "willClose")
                let closing = self.mainContent.beginClose()
                self.mainWindowVisibilityChanged(false)
                Task { @MainActor [weak self] in
                    self?.mainContent.completeClose(requestedGeneration: closing)
                }
            }
        })
        // Raising the window does not always route through `showMainWindow`:
        // the system Window menu, session window restoration and scripting all
        // order the existing window front directly, and a raised-but-empty
        // window is indistinguishable from a stuck one. Becoming key or main
        // therefore loads the content too. `load` is idempotent for the normal
        // `showMainWindow` path, and the generation bump it produces is exactly
        // what a close in progress compares against.
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification] {
            lifetimeObservers.add(NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self, weak mainWindowOpener] notification in
                guard let window = notification.object as? NSWindow else { return }
                MainActor.assumeIsolated {
                    guard let self,
                          mainWindowOpener?.acceptsMainWindowAppearance != false,
                          mainWindowOpener?.owns(window) ?? Self.isSettingsWindowCandidate(window) else { return }
                    self.loadMainWindowContent()
                    // A window that came back is a visible window again: the
                    // Dock icon returns with it.
                    self.mainWindowVisibilityChanged(true)
                }
            })
        }
        clearLegacyAccessibilityRecoveryRequest()
        ble.persist = { [weak self] in
            self?.saveIfReady()
            self?.refreshScreenStateObservation()
        }
        fileCompression.persist = { [weak self] in self?.saveIfReady() }
        screenCapture.persist = { [weak self] in self?.saveIfReady() }
        ScreenRecordingModel.terminationOwner = screenRecording
        screenRecording.persist = { [weak self] in self?.saveIfReady() }
        screenCapture.recordingSelectionConfiguration = { [weak screenRecording] in
            guard let screenRecording else { return nil }
            guard screenRecording.settings.showsPrepareBar else { return nil }
            return RecordingSelectionBarConfiguration(
                language: screenRecording.language,
                capturesMicrophone: screenRecording.settings.capturesMicrophone,
                capturesSystemAudio: screenRecording.settings.capturesSystemAudio,
                videoQuality: screenRecording.settings.videoQuality,
                cameraEnabled: !screenRecording.selectedCameraName.isEmpty
            )
        }
        screenRecording.isShortcutInUse = { [weak screenCapture] binding in
            guard let screenCapture else { return false }
            return ScreenCaptureShortcutKind.allCases.contains {
                screenCapture.shortcutBinding(for: $0) == binding
            }
        }
        screenRecording.onCancelSelection = { [weak self] in self?.screenCapture.cancelRecordingSelection() }
        screenCapture.onRecordingTarget = { [weak screenRecording] result in screenRecording?.selectedTarget = result }
        screenCapture.onRecordingSelectionEnded = { [weak screenRecording] reason in screenRecording?.selectionEnded(reason) }
        screenRecording.onRequestSelection = { [weak self] mode in
            self?.screenCapture.startRecordingSelection(mode: mode)
        }
        screenCapture.onRecordingSelection = { [weak self] rect, mode in
            guard let self, self.isFeatureEnabled(.screenRecording) else { return }
            self.screenRecording.prepareRecording(captureRect: rect, captureMode: mode)
        }
        screenCapture.onRecordingSelectionAction = { [weak self] rect, mode, action in
            guard let self, self.isFeatureEnabled(.screenRecording) else { return }
            switch action {
            case .recordingStart:
                self.screenRecording.start(captureRect: rect, captureMode: mode)
            case .recordingToggleMicrophone:
                self.screenRecording.setCapturesMicrophone(!self.screenRecording.settings.capturesMicrophone)
            case .recordingToggleSystemAudio:
                self.screenRecording.setCapturesSystemAudio(!self.screenRecording.settings.capturesSystemAudio)
            case .recordingToggleQuality:
                let next: ScreenRecordingVideoQuality = self.screenRecording.settings.videoQuality == .high ? .low : .high
                self.screenRecording.setVideoQuality(next)
            case .recordingToggleCamera:
                self.screenRecording.toggleCameraOverlayForSelection()
            case .recordingSettings:
                self.screenRecording.selectionEnded()
                self.requestSection(.screenRecording)
                NotificationCenter.default.post(name: .macPilotShowMainWindow, object: nil)
            default:
                break
            }
        }
        screenCapture.shouldKeepRecordingHistory = { [weak self] in
            self?.screenRecording.settings.keepRecordingHistory == true
        }
        screenCapture.shouldShowRecordingPreview = { [weak self] in
            self?.screenRecording.settings.showPreviewAfterRecord == true
        }
        screenRecording.onCompleted = { [weak self] url, preview in
            self?.screenCapture.showRecordingQuickAccess(url: url, showPreview: preview)
        }
        // Persist the H.264 hardware fallback: when the user accepts
        // switching to HEVC in the pre-record alert, remember it for future
        // recordings.
        screenRecording.sessionConfigurationHooks = ScreenRecordingSessionHooks(
            onEncoderFallback: { [weak self] encoder in
                self?.screenRecording.setEncoder(encoder)
            },
            onPresenterOverlayChanged: { [weak screenRecording] active in
                screenRecording?.presenterChanged(active)
            }
        )
        pictureInPicture.persist = { [weak self] in self?.saveIfReady() }
        // ConfigStore already debounces disk writes. Queue the edit now so
        // finish() includes it even on an immediate quit or version switch.
        inputSources.persist = { [weak self] in self?.saveIfReady() }
        windowSwitcher.persist = { [weak self] in self?.saveIfReady() }
        smoothScrolling.persist = { [weak self] in self?.saveIfReady() }
        clipboard.persist = { [weak self] in self?.saveIfReady() }
        quickSearch.persist = { [weak self] in self?.saveIfReady() }
        quickSearch.language = language
        imageViewer.persist = { [weak self] in self?.saveIfReady() }
        displayControl.language = language
        displayControl.persist = { [weak self] in self?.saveIfReady() }
        displayControl.recoveryShortcutConflict = { [weak self] in
            guard let self else { return true }
            return self.conflictingShortcutOwner(for: .displayRecovery) != nil
                || (self.isFeatureEnabled(.quickSearch) && self.quickSearch.settings.hotkey == .displayRecovery)
        }
        // 注册全局快捷键前先问一遍：这个组合是不是已经被 MacPilot 自己的另一个
        // 功能占用了。Carbon 不会报告跨进程占用，所以应用内的冲突只能在这里查。
        quickSearch.shortcutConflictChecker = { [weak self] binding in
            self?.conflictingShortcutOwner(for: binding)
        }
        awake.profileStore = awakeProfiles
        awake.persist = { [weak self] in self?.saveIfReady() }
        awakeTriggers.persist = { [weak self] in self?.saveIfReady() }
        awakeProfiles.persist = { [weak self] in self?.saveIfReady() }
        // Dock Groups 的功能开关保存在 config.json；分组数据在 groups.json。
        dockGroups.persist = { [weak self] in self?.saveIfReady() }
        windowSwitcher.language = language
        clipboard.language = language
        // StateObject can construct this model while SwiftUI is still building
        // its AttributeGraph. Runtime activation mutates published state and
        // Dock Groups may synchronously run codesign, so doing that work here
        // can re-enter the graph during layout and make AttributeGraph abort.
        // Let the initial graph finish before starting configured runtimes.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.activateConfiguredRuntimes()
            if let switchConfirmation, self.configurationStore.quarantineDirectory == nil {
                self.configurationStore.finish()
                if self.configurationStore.canProtectConfiguration {
                    switchConfirmation.finish()
                }
            }
        }
        if automaticUpdateChecks {
            Task { [weak updater] in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { return }
                await updater?.checkForUpdates()
            }
        }
        // 捕获类功能开着而屏幕录制授权正待重新确认时开始监视；授权恢复后
        // 各功能通过通知自愈，用户不需要重启应用。
        let needsScreenPermission = [.capture, .screenRecording, .pictureInPicture, .remoteControl]
            .contains { isFeatureEnabled($0) }
        if needsScreenPermission {
            screenPermissionWatcher.beginWatchingIfDenied()
        }
    }

    private func activateConfiguredRuntimes() {
        guard !hasShutdown else { return }

        // Activate only the features selected on the Home page. Their own
        // settings still decide the finer-grained behavior inside each page.
        for feature in MainSection.featureSections where isFeatureEnabled(feature) {
            activateFeatureRuntime(feature)
        }
        if isFeatureEnabled(.awake) {
            // 方案优先：配置了启动方案时运行方案；未配置、方案已被删除或
            // 已有活跃会话时，回退到原有的默认会话自动启动。
            if awake.startLaunchProfileSessionIfEnabled(from: awakeProfiles) == nil {
                awake.startDefaultSessionOnLaunchIfEnabled()
            }
        }
        if isFeatureEnabled(.exit) {
            evaluateRules()
        }
        if isFeatureEnabled(.launch) {
            scheduleLaunchPlanForCurrentBootIfNeeded()
        }
        refreshScreenStateObservation()
        screenRecording.language = language
    }

    var enabledCount: Int { rules.filter(\.isEnabled).count }
    var enabledLaunchCount: Int { launchRules.filter(\.isEnabled).count }
    var pendingLaunchCount: Int { launchStates.values.reduce(into: 0) { if case .pending = $1 { $0 += 1 } } }
    var configurationFilePath: String { configurationURL.path }

    /// Handles the Snapzy-compatible automation routes used by scripts and
    /// other tools. Unknown routes are intentionally ignored so opening an
    /// unrelated URL never changes the app state.
    func handleDeepLink(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "snapzy" || scheme == "macpilot" else { return }
        var route = url.host.map { [$0.lowercased()] } ?? []
        route.append(contentsOf: url.pathComponents.filter { $0 != "/" }.map { $0.lowercased() })
        guard !route.isEmpty else { return }
        switch route {
        case ["capture", "fullscreen"], ["capture", "full-screen"], ["screenshot", "fullscreen"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.captureFullscreen()
        case ["capture", "area"], ["screenshot", "area"], ["area"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startAreaCapture()
        case ["capture", "repeat-area"], ["screenshot", "repeat-area"], ["repeat-area"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.repeatSmartCapture()
        case ["capture", "delayed"], ["screenshot", "delayed"], ["delayed"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startDelayedAreaCapture()
        case ["capture", "application"], ["capture", "window"], ["screenshot", "application"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startApplicationWindowCapture()
        case ["capture", "active-window"], ["capture", "focused-window"], ["screenshot", "active-window"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.captureActiveWindow()
        case ["capture", "area-annotate"], ["screenshot", "area-annotate"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startAreaAnnotateCapture()
        case ["capture", "scrolling"], ["screenshot", "scrolling"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startScrollingCapture()
        case ["capture", "ocr"], ["screenshot", "ocr"], ["ocr"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startOCRCapture()
        case ["capture", "smart-element"], ["screenshot", "smart-element"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startSmartCapture()
        case ["capture", "object-cutout"], ["screenshot", "object-cutout"]:
            guard isFeatureEnabled(.capture), screenCapture.settings.screenshotEnabled else { return }
            screenCapture.startObjectCutoutCapture()
        case ["record", "screen"], ["record", "fullscreen"]:
            guard isFeatureEnabled(.screenRecording), screenRecording.settings.isEnabled else { return }
            requestSection(.screenRecording)
            screenRecording.startScreenRecording()
        case ["record", "application"], ["record", "window"]:
            guard isFeatureEnabled(.screenRecording), screenRecording.settings.isEnabled else { return }
            requestSection(.screenRecording)
            screenRecording.start(captureRect: nil, captureMode: .application)
        case ["record", "stop"]:
            guard isFeatureEnabled(.screenRecording) else { return }
            screenRecording.stop()
        case ["right-click"], ["rightclick"], ["finder", "menu"]:
            requestSection(.rightClick)
        case ["dock-groups"], ["dockgroups"], ["dock", "groups"]:
            requestSection(.dockGroups)
            NotificationCenter.default.post(name: .macPilotShowMainWindow, object: nil)
        case ["settings"], ["preferences"]:
            requestSection(.settings)
        case ["settings", "capture"], ["settings", "screenshots"]:
            requestSection(.capture)
        case ["show", "shortcuts"], ["open", "shortcuts"]:
            guard isFeatureEnabled(.capture) else { return }
            requestSection(.capture)
            requestedCaptureShortcutEditor = true
        case ["open", "history"], ["history"]:
            requestSection(.capture)
        default:
            break
        }
    }

    @discardableResult
    func requestWindowControlAccess(presentRecoveryGuidance: Bool = true) -> Bool {
        // Feature toggles and startup paths must never trigger a TCC prompt.
        // Permission requests are reserved for explicit Grant buttons.
        let trusted = AXIsProcessTrusted()
        if !trusted && presentRecoveryGuidance { showWindowControlGuidance() }
        return trusted
    }

    func hasWindowControlAccess() -> Bool {
        AXIsProcessTrusted()
    }

    private func showWindowControlGuidance() {
        alertOffersLocalNetworkSettings = false
        alertOffersRelaunch = false
        alertOffersAccessibilitySettings = true
        alertOffersAccessibilityReset = true
        alertMessage = t("accessibilityRequired", Bundle.main.bundleURL.path)
    }

    func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }

    @discardableResult
    func resetAccessibility(presentFailureAlert: Bool = true) async -> String? {
        guard !isResettingAccessibility else { return t("resettingAccessibility") }
        isResettingAccessibility = true
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? AppIdentity.bundleIdentifier
        let command = AccessibilityResetCommand(bundleIdentifier: bundleIdentifier)
        let execution = await Task.detached(priority: .userInitiated) {
            do {
                return AccessibilityResetExecution.success(try command.run())
            } catch {
                return AccessibilityResetExecution.failure(error.localizedDescription)
            }
        }.value

        switch execution {
        case .success(let status):
            guard status == 0 else {
                let message = t("accessibilityResetFailed", t("accessibilityResetStatus", status))
                isResettingAccessibility = false
                if presentFailureAlert { showAlert(message) }
                return message
            }
            return nil
        case .failure(let description):
            let message = t("accessibilityResetFailed", description)
            isResettingAccessibility = false
            if presentFailureAlert { showAlert(message) }
            return message
        }
    }

    @discardableResult
    func resetScreenCapturePermission(presentFailureAlert: Bool = true) async -> String? {
        guard !isResettingScreenCapture else { return t("scResettingPermission") }
        isResettingScreenCapture = true
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? AppIdentity.bundleIdentifier
        let command = ScreenCaptureResetCommand(bundleIdentifier: bundleIdentifier)
        let execution = await Task.detached(priority: .userInitiated) {
            do {
                return ScreenCaptureResetExecution.success(try command.run())
            } catch {
                return ScreenCaptureResetExecution.failure(error.localizedDescription)
            }
        }.value

        switch execution {
        case .success(let status):
            guard status == 0 else {
                let message = t("scPermissionResetFailed", t("scPermissionResetStatus", status))
                isResettingScreenCapture = false
                if presentFailureAlert { showAlert(message) }
                return message
            }
            return nil
        case .failure(let description):
            let message = t("scPermissionResetFailed", description)
            isResettingScreenCapture = false
            if presentFailureAlert { showAlert(message) }
            return message
        }
    }

    func terminateAfterSheetsClose(_ source: AppTermination.Source = .accessibilityReset) {
        guard NSApp.windows.allSatisfy({ $0.attachedSheet == nil }) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.terminateAfterSheetsClose(source)
            }
            return
        }
        AppTermination.request(source)
    }

    private func clearLegacyAccessibilityRecoveryRequest() {
        // Older builds persisted a one-shot flag that prompted again on the
        // next launch. Consume it without requesting access.
        _ = AccessibilityRecoveryRequest.consume()
    }

    func dismissAlert() {
        alertMessage = nil
        alertOffersAccessibilitySettings = false
        alertOffersAccessibilityReset = false
        alertOffersLocalNetworkSettings = false
        alertOffersRelaunch = false
    }

    /// Surfaces a newly derived pairing code: brings the main window forward on
    /// the remote control page and shows the six digits.
    func presentRemotePairingCode(code: String, clientName: String) {
        requestSection(.remoteControl)
        NSApp.activate(ignoringOtherApps: true)
        showAlert(t("remotePairingCodeTitle", code, clientName))
    }

    func showAlert(_ message: String) {
        alertOffersAccessibilitySettings = false
        alertOffersAccessibilityReset = false
        alertOffersLocalNetworkSettings = false
        alertOffersRelaunch = false
        alertMessage = message
    }

    @discardableResult
    func addRule(_ rule: QuitRule) -> Bool {
        guard !isOwnApplication(rule.bundleIdentifier) else {
            showAlert(t("selfRule"))
            return false
        }
        guard !rules.contains(where: { $0.bundleIdentifier == rule.bundleIdentifier }) else {
            showAlert(t("duplicateRule", rule.appName))
            return false
        }
        rules.append(rule)
        save()
        rebuildQuitSchedule()
        return true
    }

    func updateRule(_ rule: QuitRule) {
        guard !isOwnApplication(rule.bundleIdentifier) else {
            showAlert(t("selfRule"))
            return
        }
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index] = rule
        save()
        rebuildQuitSchedule()
    }

    @discardableResult
    func addLaunchRule(_ rule: LaunchRule) -> Bool {
        guard !launchRules.contains(where: { $0.bundleIdentifier == rule.bundleIdentifier }) else {
            showAlert(t("launchDuplicate", rule.appName))
            return false
        }
        launchRules.append(rule)
        save()
        return true
    }

    func updateLaunchRule(_ rule: LaunchRule) {
        guard let index = launchRules.firstIndex(where: { $0.id == rule.id }) else { return }
        launchRules[index] = rule
        launchPlan.edit(rule)
        save()
    }

    func removeLaunchRule(_ rule: LaunchRule) {
        launchPlan.remove(rule.id)
        launchRules.removeAll { $0.id == rule.id }
        save()
    }

    func toggleLaunchRule(_ rule: LaunchRule) {
        guard let index = launchRules.firstIndex(where: { $0.id == rule.id }) else { return }
        launchRules[index].isEnabled.toggle()
        if !launchRules[index].isEnabled { launchPlan.cancel(rule.id) }
        save()
    }

    func runLaunchPlanNow() {
        guard isFeatureEnabled(.launch), isLaunchSchedulingEnabled else { return }
        scheduleLaunchPlan()
    }

    func cancelScheduledLaunches() {
        launchPlan.cancelAll(pendingOnly: true)
    }

    func remove(_ rule: QuitRule) {
        cancelQuitTask(for: rule.id)
        rules.removeAll { $0.id == rule.id }
        quitRuntimeStates[rule.id] = nil
        quitDeadlines[rule.id] = nil
        save()
        rebuildQuitSchedule()
    }

    func move(from offsets: IndexSet, to destination: Int) {
        rules.move(fromOffsets: offsets, toOffset: destination)
        save()
    }

    func toggleRule(_ rule: QuitRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index].isEnabled.toggle()
        save()
        rebuildQuitSchedule()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        launchesAtLogin = enabled
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            showAlert(t("loginError", error.localizedDescription))
        }
        refreshLoginItemApprovalState()
    }

    /// Read the one system state the user has to resolve by hand. The intent
    /// itself is ours (persisted); only "macOS is waiting for approval" can
    /// change behind our back.
    func refreshLoginItemApprovalState() {
        loginItemNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    }

    /// Re-register the login item when the app bundle changed underneath it.
    ///
    /// macOS ties an `SMAppService.mainApp` registration to the signed bundle.
    /// Replacing the app during an update — or re-signing it in place — can drop
    /// it, and because the registration lives in the system rather than in our
    /// configuration, the app used to come back with the toggle off and simply
    /// never start at login again. The user already expressed the intent once,
    /// so honour it here instead of waiting for them to notice.
    func restoreLoginItemIfNeeded() {
        switch LoginItemPolicy.recovery(wanted: launchesAtLogin, status: SMAppService.mainApp.status) {
        case .none:
            break
        case .needsApproval:
            loginItemNeedsApproval = true
        case .register:
            do {
                try SMAppService.mainApp.register()
            } catch {
                // Surfaced in Settings rather than as a launch-time alert: a
                // system that declines the registration is not something the
                // user can fix from a dialog here.
                showAlert(t("loginError", error.localizedDescription))
            }
            refreshLoginItemApprovalState()
        }
    }

    func revealConfigurationFile() {
        save()
        NSWorkspace.shared.activateFileViewerSelecting([configurationURL])
    }

    func prepareQuitterImportFromDefaultLocation() -> QuitterImportPreview? {
        let url = Self.defaultQuitterConfigurationURL()
        guard FileManager.default.fileExists(atPath: url.path) else {
            showAlert(t("importQuitterNotFound", url.path))
            return nil
        }

        do {
            let data = try Data(contentsOf: url)
            let propertyList = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            guard let root = propertyList as? [String: Any],
                  let sourceRules = root["rules"] as? [[String: Any]] else {
                throw ImportError.invalidFormat
            }

            let existingIdentifiers = Set(rules.map(\.bundleIdentifier))
            var imported: [QuitRule] = []
            var skipped = 0
            for sourceRule in sourceRules {
                guard let bundleIdentifier = sourceRule["bundleIdentifier"] as? String,
                      let bundlePath = sourceRule["bundlePath"] as? String,
                      !bundleIdentifier.isEmpty,
                      !isOwnApplication(bundleIdentifier),
                      !existingIdentifiers.contains(bundleIdentifier),
                      !imported.contains(where: { $0.bundleIdentifier == bundleIdentifier }) else {
                    skipped += 1
                    continue
                }

                let hide = minutes(fromQuitterInterval: sourceRule["inactiveHideInterval"])
                let quit = minutes(fromQuitterInterval: sourceRule["inactiveQuitInterval"])
                let hiddenQuit = minutes(fromQuitterInterval: sourceRule["quitIfHiddenInterval"])
                guard hide != nil || quit != nil || hiddenQuit != nil else {
                    skipped += 1
                    continue
                }

                imported.append(QuitRule(
                    appName: appName(forBundlePath: bundlePath),
                    bundleIdentifier: bundleIdentifier,
                    bundlePath: bundlePath,
                    inactiveHideMinutes: hide,
                    inactiveQuitMinutes: quit,
                    hiddenQuitMinutes: hiddenQuit
                ))
            }

            guard !imported.isEmpty else {
                showAlert(t("importQuitterEmpty"))
                return nil
            }
            let importedEnforcementState = (root["active"] as? NSNumber)?.boolValue
            return QuitterImportPreview(rules: imported, skippedCount: skipped, isEnforcing: importedEnforcementState)
        } catch ImportError.invalidFormat {
            showAlert(t("importQuitterInvalid"))
        } catch {
            showAlert(t("importQuitterError", error.localizedDescription))
        }
        return nil
    }

    func importQuitterConfiguration(_ preview: QuitterImportPreview) {
        rules.append(contentsOf: preview.rules)
        if let isEnforcing = preview.isEnforcing {
            isLoading = true
            self.isEnforcing = isEnforcing
            isLoading = false
        }
        save()
        showAlert(t("importQuitterSuccess", preview.rules.count, preview.skippedCount))
    }

    func evaluateRules() {
        guard isFeatureEnabled(.exit) else {
            cancelAllQuitTasks(resetRuntime: true)
            return
        }
        rebuildQuitSchedule()
    }

    private func startObservingWorkspace() {
        guard workspaceObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
            NSWorkspace.didWakeNotification
        ]
        for name in names {
            workspaceObservers.add(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                Task { @MainActor in
                    self?.handleWorkspaceNotification(name: name, application: application)
                }
            }, center: center)
        }
    }

    private func stopObservingWorkspace() {
        workspaceObservers.removeAll()
    }

    private func handleWorkspaceNotification(name: Notification.Name, application: NSRunningApplication?) {
        guard isFeatureEnabled(.exit) else { return }
        let now = Date()
        if name == NSWorkspace.didWakeNotification {
            rebuildQuitSchedule(now: now)
            return
        }
        guard let bundleIdentifier = application?.bundleIdentifier else { return }
        let matchingRules = rules.filter { $0.bundleIdentifier == bundleIdentifier }
        guard !matchingRules.isEmpty else { return }
        for rule in matchingRules {
            var state = quitRuntimeStates[rule.id] ?? QuitRuntimeState()
            switch name {
            case NSWorkspace.didActivateApplicationNotification:
                state.lastActiveAt = now
                state.hiddenAt = nil
                state.didHideSinceActive = false
            case NSWorkspace.didDeactivateApplicationNotification:
                state.lastActiveAt = now
            case NSWorkspace.didHideApplicationNotification:
                state.hiddenAt = now
            case NSWorkspace.didUnhideApplicationNotification:
                state.hiddenAt = nil
            case NSWorkspace.didLaunchApplicationNotification:
                state.lastActiveAt = now
            case NSWorkspace.didTerminateApplicationNotification:
                state = QuitRuntimeState()
            default:
                break
            }
            quitRuntimeStates[rule.id] = state
            if isEnforcing, rule.isEnabled, !isOwnApplication(rule.bundleIdentifier) {
                evaluateQuitRule(
                    rule,
                    app: name == NSWorkspace.didTerminateApplicationNotification ? nil : application,
                    now: now
                )
            }
        }
        if isEnforcing { lastChecked = now }
    }

    private func rebuildQuitSchedule(now: Date = Date()) {
        quitWiFiMonitor.configure(
            enabled: isFeatureEnabled(.exit) && isEnforcing && rules.contains { $0.isEnabled && !($0.quitWiFiNames ?? []).isEmpty },
            onChange: { [weak self] in self?.rebuildQuitSchedule() }
        )
        guard isFeatureEnabled(.exit), isEnforcing else {
            cancelAllQuitTasks()
            return
        }
        var runningApps = [String: NSRunningApplication]()
        for app in NSWorkspace.shared.runningApplications {
            if let identifier = app.bundleIdentifier { runningApps[identifier] = app }
        }
        let enforceableRules = rules.filter { $0.isEnabled && !isOwnApplication($0.bundleIdentifier) }
        let validRuleIDs = Set(enforceableRules.map(\.id))
        for id in Array(quitTasks.keys) where !validRuleIDs.contains(id) { cancelQuitTask(for: id) }
        for id in Array(quitDeadlines.keys) where !validRuleIDs.contains(id) { quitDeadlines[id] = nil }

        for rule in enforceableRules {
            evaluateQuitRule(rule, app: runningApps[rule.bundleIdentifier], now: now)
        }
        lastChecked = now
    }

    private func evaluateQuitRule(_ rule: QuitRule, app: NSRunningApplication?, now: Date) {
        guard let app else {
            cancelQuitTask(for: rule.id)
            quitRuntimeStates[rule.id] = nil
            quitDeadlines[rule.id] = nil
            return
        }

        var state = quitRuntimeStates[rule.id] ?? QuitRuntimeState()
        if QuitWiFiPolicy.matches(names: rule.quitWiFiNames, connectedNames: quitWiFiMonitor.connectedNames) {
            if state.wiFiQuitPID != app.processIdentifier || state.wiFiQuitAt.map({ now.timeIntervalSince($0) >= 60 }) != false {
                quitWithoutAutomationPrompt(app)
                state.wiFiQuitPID = app.processIdentifier
                state.wiFiQuitAt = now
            }
            quitRuntimeStates[rule.id] = state
            quitDeadlines[rule.id] = nil
            scheduleQuitWake(for: rule.id, at: now.addingTimeInterval(60), now: now)
            return
        }
        state.wiFiQuitPID = nil
        state.wiFiQuitAt = nil
        if app.isActive {
            cancelQuitTask(for: rule.id)
            state.lastActiveAt = now
            state.hiddenAt = nil
            state.didHideSinceActive = false
            state.didCloseSinceActive = false
            quitRuntimeStates[rule.id] = state
            quitDeadlines[rule.id] = nil
            return
        }
        if state.lastActiveAt == nil { state.lastActiveAt = now }
        if app.isHidden {
            if state.hiddenAt == nil { state.hiddenAt = now }
        } else {
            state.hiddenAt = nil
        }

        let hideDeadline = state.didHideSinceActive ? nil : deadline(minutes: rule.inactiveHideMinutes, since: state.lastActiveAt)
        let closeDeadline = state.didCloseSinceActive ? nil : deadline(minutes: rule.inactiveCloseMinutes, since: state.lastActiveAt)
        let initialQuitDeadline = [
            deadline(minutes: rule.inactiveQuitMinutes, since: state.lastActiveAt),
            deadline(minutes: rule.hiddenQuitMinutes, since: state.hiddenAt)
        ].compactMap { $0 }.min()

        if let initialQuitDeadline, initialQuitDeadline <= now {
            quitWithoutAutomationPrompt(app)
            quitRuntimeStates[rule.id] = state
            quitDeadlines[rule.id] = nil
            scheduleQuitWake(for: rule.id, at: now.addingTimeInterval(60), now: now)
            return
        }

        var nextDeadlines = [Date]()
        if let closeDeadline, closeDeadline <= now {
            if closeWindows(of: app) != .failed {
                state.didCloseSinceActive = true
            } else {
                nextDeadlines.append(now.addingTimeInterval(60))
            }
        } else if let closeDeadline {
            nextDeadlines.append(closeDeadline)
        }

        if let hideDeadline, hideDeadline <= now {
            app.hide()
            state.didHideSinceActive = true
            state.hiddenAt = now
        } else if let hideDeadline {
            nextDeadlines.append(hideDeadline)
        }

        let inactiveQuitDeadline = deadline(minutes: rule.inactiveQuitMinutes, since: state.lastActiveAt)
        let hiddenQuitDeadline = deadline(minutes: rule.hiddenQuitMinutes, since: state.hiddenAt)
        let quitDeadline = [inactiveQuitDeadline, hiddenQuitDeadline].compactMap { $0 }.min()
        if let inactiveQuitDeadline { nextDeadlines.append(inactiveQuitDeadline) }
        if let hiddenQuitDeadline { nextDeadlines.append(hiddenQuitDeadline) }

        quitRuntimeStates[rule.id] = state
        if let quitDeadline { setQuitDeadline(quitDeadline, for: rule.id) }
        else { quitDeadlines[rule.id] = nil }

        guard let nextDeadline = nextDeadlines.filter({ $0 > now }).min() else {
            cancelQuitTask(for: rule.id)
            return
        }
        scheduleQuitWake(for: rule.id, at: nextDeadline, now: now)
    }

    private func closeWindows(of application: NSRunningApplication) -> WindowCloseResult {
        guard hasWindowControlAccess() else { return .failed }

        let appElement = AXUIElementCreateApplication(application.processIdentifier)
        var windowsValue: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &windowsValue)
        guard result == .success else {
            return result == .noValue || result == .attributeUnsupported ? .noClosableWindows : .failed
        }
        guard let windows = windowsValue as? [AXUIElement] else { return .noClosableWindows }

        var didAttemptClose = false
        var actionFailed = false
        for window in windows {
            var closeButtonValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &closeButtonValue) == .success,
                  let closeButtonValue else { continue }
            didAttemptClose = true
            let closeButton = unsafeDowncast(closeButtonValue, to: AXUIElement.self)
            if AXUIElementPerformAction(closeButton, kAXPressAction as CFString) != .success {
                actionFailed = true
            }
        }
        if actionFailed { return .failed }
        return didAttemptClose ? .closed : .noClosableWindows
    }

    private func scheduleQuitWake(for id: UUID, at deadline: Date, now: Date) {
        if quitTasks[id] != nil, quitWakeDeadlines[id] == deadline { return }
        cancelQuitTask(for: id)
        let delay = max(0, deadline.timeIntervalSince(now))
        quitWakeDeadlines[id] = deadline
        quitTasks[id] = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.wakeQuitRule(id)
        }
    }

    private func startSafetyChecks() {
        guard isFeatureEnabled(.exit), isEnforcing, !safetyCheckTask.isRunning else { return }
        // Workspace notifications and per-rule deadlines handle normal
        // operation. This slower sweep recovers missed notifications.
        safetyCheckTask.start(interval: Self.safetyCheckInterval) { [weak self] in
            self?.rebuildQuitSchedule()
        }
    }

    private func stopSafetyChecks() {
        safetyCheckTask.stop()
    }

    /// Keeps the shared screen-saver observers installed only while a feature
    /// that reads them is on. `MacScreenControlService.screensaverActive` is
    /// consumed by both BLE unlock and the iPhone remote's unlock path.
    private func refreshScreenStateObservation() {
        // During teardown this must not run: `remoteControl.stop()` fires the
        // running-state callback, and the predicate is still true because no
        // enable flag was flipped, so it would re-install the very observers
        // `ble.shutdown()` just removed.
        guard !hasShutdown else { return }
        let needed = (isFeatureEnabled(.ble) && ble.settings.isEnabled)
            || (isFeatureEnabled(.remoteControl) && remoteDeviceStore.settings.isEnabled)
        ble.screenControl.setScreensaverObservationEnabled(needed)
    }

    /// Synchronous teardown for app termination. Must not schedule work on
    /// another turn of the run loop: `willTerminate` returns straight into
    /// `exit()`.
    func shutdown() {
        guard !hasShutdown else { return }
        hasShutdown = true
        dualLinkOwner.shutdown()
        configurationStore.finish()

        screenRecording.shutdown()
        featureLifecycle.stopAll()
        ble.shutdown()
        DisplayPower.shutdown()
        MemoryMonitorModel.clearMenuCache()
        CPUMonitorModel.clearMenuCache()
        awake.shutdown()
        awakeTriggers.shutdown()
        // Dock Groups：停掉运行状态轮询与 Workspace 监听。
        // 生成的 Helper App 保持原样，下次启动可以直接继续用。
        localPorts.shutdown()

        lifetimeObservers.removeAll()
    }

    private func wakeQuitRule(_ id: UUID) {
        quitTasks[id] = nil
        quitWakeDeadlines[id] = nil
        guard isFeatureEnabled(.exit),
              isEnforcing,
              let rule = rules.first(where: { $0.id == id }),
              rule.isEnabled,
              !isOwnApplication(rule.bundleIdentifier) else { return }
        let app = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == rule.bundleIdentifier }
        let now = Date()
        evaluateQuitRule(rule, app: app, now: now)
        lastChecked = now
    }

    private func deadline(minutes: Int?, since date: Date?) -> Date? {
        guard let minutes, let date else { return nil }
        return date.addingTimeInterval(Double(minutes * 60))
    }

    private func isOwnApplication(_ bundleIdentifier: String) -> Bool {
        guard let ownIdentifier = Bundle.main.bundleIdentifier else { return false }
        return bundleIdentifier.caseInsensitiveCompare(ownIdentifier) == .orderedSame
    }

    private func setQuitDeadline(_ deadline: Date, for id: UUID) {
        if quitDeadlines[id] != deadline { quitDeadlines[id] = deadline }
    }

    private func cancelQuitTask(for id: UUID) {
        quitTasks[id]?.cancel()
        quitTasks[id] = nil
        quitWakeDeadlines[id] = nil
    }

    private func cancelAllQuitTasks(resetRuntime: Bool = false) {
        for id in Array(quitTasks.keys) { cancelQuitTask(for: id) }
        if !quitDeadlines.isEmpty { quitDeadlines.removeAll() }
        if resetRuntime { quitRuntimeStates.removeAll() }
    }

    private func load() {
        if let configuration = configurationStore.loadConfiguration() {
            apply(configuration)
            return
        }

        // Do not probe OctoPilot/OctoQuit configuration files or preference
        // suites during startup. macOS treats those locations as another
        // app's data and may show a consent dialog after every signed update.
        // Users can still import supported files through an explicit action.
    }

    private func apply(_ configuration: StoredConfiguration) {
        // 首页开关是唯一的功能开关：先按它校正历史配置里可能关闭的功能级开关。
        let configuration = configuration.aligningHomeControlledSwitches()
        enabledSections = Set(
            configuration.enabledFeatures.compactMap(MainSection.init(rawValue:)).filter(\.isFeature)
        )
        isEnforcing = configuration.isEnforcing
        language = configuration.language
        rules = configuration.rules
        launchRules = configuration.launchRules
        isLaunchSchedulingEnabled = configuration.isLaunchSchedulingEnabled
        // Existing installs enabled the login item before we persisted the
        // intent at all; adopt whatever the system reports on the first launch
        // that sees no such key, so their auto-start keeps being repaired from
        // now on instead of needing a manual off/on toggle.
        launchesAtLogin = configuration.launchesAtLoginWasStored
            ? configuration.launchesAtLogin
            : SMAppService.mainApp.status == .enabled
        automaticUpdateChecks = configuration.automaticUpdateChecks
        updateChannel = configuration.updateChannel
        lastScheduledBootSession = configuration.lastScheduledBootSession
        ble.applyLoadedSettings(configuration.bleUnlock)
        fileCompression.applyLoadedSettings(configuration.fileCompression)
        screenCapture.applyLoadedSettings(configuration.screenCapture)
        screenRecording.applyLoadedSettings(configuration.screenRecording, activate: false)
        pictureInPicture.applyLoadedSettings(configuration.pictureInPicture)
        inputSources.applyLoadedSettings(configuration.inputSources)
        windowSwitcher.applyLoadedSettings(configuration.windowSwitcher)
        smoothScrolling.applyLoadedSettings(configuration.smoothScrolling)
        clipboard.applyLoadedSettings(configuration.clipboard, activate: false)
        var awakeSettings = configuration.awake
        awakeProfiles.load(configuration.awakeProfiles)
        awakeProfiles.migrateLegacyAutomaticStart(in: &awakeSettings)
        awake.applyLoadedSettings(awakeSettings, activate: false)
        awakeTriggers.applyLoadedTriggers(configuration.awakeTriggers, activate: false)
        remoteDeviceStore.applyLoadedSettings(configuration.remoteControl)
        dockGroups.applyLoadedSettings(configuration.dockGroups)
        quickSearch.applyLoadedSettings(configuration.quickSearch, activate: false)
        displayControl.applyLoadedSettings(configuration.displayControl)
        imageViewer.applyLoadedSettings(configuration.imageViewer)
        appPresence = configuration.appPresence.normalized()
    }

    private func save() {
        let configuration = StoredConfiguration(
            enabledFeatures: enabledSections,
            rules: rules,
            isEnforcing: isEnforcing,
            language: language,
            launchRules: launchRules,
            isLaunchSchedulingEnabled: isLaunchSchedulingEnabled,
            launchesAtLogin: launchesAtLogin,
            lastScheduledBootSession: lastScheduledBootSession,
            automaticUpdateChecks: automaticUpdateChecks,
            updateChannel: updateChannel,
            bleUnlock: ble.settings,
            fileCompression: fileCompression.settings,
            screenCapture: screenCapture.settings,
            screenRecording: screenRecording.settings,
            pictureInPicture: pictureInPicture.settings,
            inputSources: inputSources.settings,
            windowSwitcher: windowSwitcher.settings,
            smoothScrolling: smoothScrolling.settings,
            clipboard: clipboard.settings,
            awake: awake.settings,
            awakeTriggers: awakeTriggers.triggers,
            awakeProfiles: awakeProfiles.profiles,
            remoteControl: remoteDeviceStore.settings,
            dockGroups: dockGroups.settings,
            quickSearch: quickSearch.settings,
            displayControl: displayControl.settings,
            appPresence: appPresence,
            imageViewer: imageViewer.settings
        )
        let data: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            data = try encoder.encode(configuration)
        } catch {
            showAlert(t("configSaveError", error.localizedDescription))
            return
        }

        configurationStore.markDirty(data)
    }

    private func saveIfReady() {
        guard !isLoading, !isVersionSwitching else { return }
        save()
    }

    // MARK: - Version switching (Version Manager)

    var currentVersionForUpdate: String { AppVersionInfo.current().version }

    private func makeVersionManager() -> VersionManager {
        let rootDirectory = VersionManagerPaths.rootDirectory
        let snapshotManager = ConfigurationSnapshotManager(
            rootDirectory: rootDirectory,
            configDirectory: VersionManagerPaths.configurationDirectory
        )
        let coordinator = VersionSwitchCoordinator(
            updater: updater,
            snapshotManager: snapshotManager,
            transactionStore: VersionSwitchTransactionStore(rootDirectory: rootDirectory),
            pendingRestoreStore: PendingConfigurationRestoreStore(rootDirectory: rootDirectory),
            recovery: AppRecoveryManager(rootDirectory: rootDirectory),
            currentVersion: { [weak self] in self?.currentVersionForUpdate ?? AppVersionInfo.current().version },
            currentChannel: { [weak self] in self?.updateChannel ?? .stable },
            remoteClientIDs: { [weak self] in
                self?.remoteDeviceStore.settings.pairedDevices.map(\.id) ?? []
            },
            mergedConfiguration: { [weak self] in self?.configurationStore.load() },
            flushConfiguration: { [weak self] in
                guard let self else { throw VersionSwitchError.configurationFlushFailed }
                try self.flushConfigurationForVersionSwitch()
            },
            applyChannelChange: { [weak self] channel in self?.applyVersionSwitchChannel(channel) },
            beginSwitching: { [weak self] in self?.beginVersionSwitch() },
            endSwitching: { [weak self] in
                self?.isVersionSwitching = false
                self?.configurationStore.isVersionSwitching = false
            },
            applicationURL: { [weak self] in self?.applicationBundleURL ?? Bundle.main.bundleURL }
        )
        updater.manualTransaction = { [weak self] release, intent, package in
            guard let self else { throw VersionSwitchError.updaterLaunchFailed("model released") }
            try await self.versionManager.coordinator.runTransaction(for: release, intent: intent, package: package)
        }
        return VersionManager(
            model: self,
            catalog: ReleaseCatalogService(currentVersion: currentVersionForUpdate),
            coordinator: coordinator,
            snapshotManager: snapshotManager
        )
    }

    /// The bundle this process considers itself installed in; tests can point
    /// the version manager elsewhere through the coordinator instead.
    private var applicationBundleURL: URL { Bundle.main.bundleURL }

    func beginVersionSwitch() {
        isVersionSwitching = true
        configurationStore.isVersionSwitching = true
    }

    /// Synchronous flush for the version switch transaction. Called after the
    /// freeze is in place: whatever was still debounced lands on disk now, and
    /// a store that could not reach a clean state refuses the transaction.
    func flushConfigurationForVersionSwitch() throws {
        configurationStore.finish()
        guard configurationStore.canProtectConfiguration else {
            throw VersionSwitchError.configurationFlushFailed
        }
    }

    /// Persists the channel that follows the explicitly chosen release. The
    /// snapshot already protected the previous value, so this one deliberate
    /// write bypasses the freeze and lands before the updater starts.
    func applyVersionSwitchChannel(_ channel: AppChannel) {
        updateChannel = channel
        configurationStore.isVersionSwitching = false
        save()
        configurationStore.isVersionSwitching = true
    }

    private func enforcingChanged() {
        guard !isLoading else { return }
        if isFeatureEnabled(.exit), isEnforcing {
            startSafetyChecks()
            rebuildQuitSchedule()
        } else {
            quitWiFiMonitor.stop()
            stopSafetyChecks()
            cancelAllQuitTasks(resetRuntime: true)
        }
        save()
    }

    private func launchSchedulingChanged() {
        guard !isLoading else { return }
        if !isLaunchSchedulingEnabled { launchPlan.cancelAll() }
        save()
    }

    private func scheduleLaunchPlanForCurrentBootIfNeeded() {
        guard isFeatureEnabled(.launch), isLaunchSchedulingEnabled, launchesAtLogin else { return }
        let bootSession = Self.bootSessionIdentifier()
        guard lastScheduledBootSession != bootSession else { return }
        lastScheduledBootSession = bootSession
        save()
        scheduleLaunchPlan()
    }

    private func scheduleLaunchPlan() {
        guard isFeatureEnabled(.launch), isLaunchSchedulingEnabled else { return }
        launchPlan.cancelAll()
        let now = Date()
        for rule in launchRules where rule.isEnabled {
            if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == rule.bundleIdentifier }) {
                launchPlan.skip(rule.id)
                continue
            }
            launchPlan.schedule(rule, from: now) { [weak self, id = rule.id] in
                guard let self else { return .cancelled }
                return await self.performLaunch(ruleID: id)
            }
        }
    }

    private func performLaunch(ruleID: UUID) async -> LaunchRuntimeState {
        guard isFeatureEnabled(.launch),
              isLaunchSchedulingEnabled,
              let rule = launchRules.first(where: { $0.id == ruleID }), rule.isEnabled else {
            return .cancelled
        }
        if NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == rule.bundleIdentifier }) {
            return .skippedAlreadyRunning
        }
        let url = URL(fileURLWithPath: rule.bundlePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .failed("App not found")
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = rule.visibilityMode == .foreground
        let previousFrontmostApplication = NSWorkspace.shared.frontmostApplication
        do {
            let launchedApplication = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            guard !Task.isCancelled else { return .cancelled }
            switch rule.visibilityMode {
            case .foreground:
                break
            case .hidden:
                await hideAfterLaunch(launchedApplication, restoring: previousFrontmostApplication)
            case .closeWindows:
                guard await closeWindowsAfterLaunch(launchedApplication, restoring: previousFrontmostApplication) else {
                    return .failed(t("launchCloseFailed"))
                }
            }
            return .launched
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func hideAfterLaunch(_ application: NSRunningApplication, restoring previousApplication: NSRunningApplication?) async {
        _ = await retryPostLaunchAction(application, restoring: previousApplication) {
            application.hide()
        }
    }

    private func closeWindowsAfterLaunch(_ application: NSRunningApplication, restoring previousApplication: NSRunningApplication?) async -> Bool {
        do {
            try await Task.sleep(for: Self.closeWindowsLaunchGracePeriod)
        } catch {
            return false
        }
        guard !Task.isCancelled, !application.isTerminated else { return false }
        // 先把目标应用切到前台再模拟点击关闭按钮，使其更接近"用户在前台手动关闭"，
        // 从而让"关闭即缩到菜单栏、移除 Dock 图标"的应用（如 OpenVPN）更可能触发自身逻辑。
        application.activate(options: [])
        return await retryPostLaunchAction(application, restoring: previousApplication) {
            self.closeWindows(of: application).postLaunchResult
        }
    }

    private func retryPostLaunchAction(
        _ application: NSRunningApplication,
        restoring previousApplication: NSRunningApplication?,
        action: () -> Bool?
    ) async -> Bool {
        var completed = true
        // Some apps create or reactivate their first window after the workspace
        // launch callback returns, so retry briefly without keeping a poller alive.
        for delayMilliseconds in [0, 250, 750, 1_500] {
            if delayMilliseconds > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMilliseconds))
                } catch {
                    return completed
                }
            }
            guard !Task.isCancelled, !application.isTerminated else { return false }
            let stoleFocus = application.isActive
            if let result = action() { completed = result }
            if stoleFocus,
               let previousApplication,
               !previousApplication.isTerminated,
               previousApplication.processIdentifier != application.processIdentifier {
                previousApplication.activate(options: [])
            }
        }
        return !application.isTerminated && completed
    }

    private static func defaultConfigurationURL() -> URL {
        let applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return applicationSupport.appendingPathComponent(AppIdentity.configurationDirectoryName, isDirectory: true)
            .appendingPathComponent("config.json")
    }

    private static func bootSessionIdentifier() -> String {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &bootTime, &size, nil, 0) == 0 else {
            return "uptime-\(Int(ProcessInfo.processInfo.systemUptime))"
        }
        return "boot-\(bootTime.tv_sec)"
    }

    private static func defaultQuitterConfigurationURL() -> URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent("Library/Preferences/com.marcoarment.quitter.plist")
    }

    private func minutes(fromQuitterInterval value: Any?) -> Int? {
        guard let seconds = (value as? NSNumber)?.doubleValue, seconds > 0 else { return nil }
        return max(1, Int((seconds / 60).rounded()))
    }

    private func appName(forBundlePath path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let bundle = Bundle(url: url)
        return (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
    }

    private enum ImportError: LocalizedError {
        case invalidFormat
    }

    func t(_ key: String, _ arguments: CVarArg...) -> String { AppText.value(key, language: language, arguments: arguments) }
    var timeString: String { lastChecked.formatted(.dateTime.hour().minute().locale(language.locale)) }
}

extension MacPilotModel {
    var enabledFeatureCount: Int { enabledSections.count }

    func isFeatureEnabled(_ section: MainSection) -> Bool {
        enabledSections.contains(section)
    }

    func isSectionAvailable(_ section: MainSection) -> Bool {
        section == .home || section == .settings || isFeatureEnabled(section)
    }

    /// Requests a page from a menu item or a deep link. Disabled features are
    /// intentionally redirected to Home so an external shortcut cannot expose
    /// a page whose runtime has been switched off.
    func requestSection(_ section: MainSection) {
        requestedSection = isSectionAvailable(section) ? section : .home
    }

    /// The main window, when the scene has one. Panels are never candidates.
    var mainWindow: NSWindow? {
        NSApp.windows.first(where: Self.isSettingsWindowCandidate)
    }

    private static func isSettingsWindowCandidate(_ window: NSWindow) -> Bool {
        window.title == mainWindowTitle && window.canBecomeMain && !(window is ImageViewerDocumentWindow)
    }

    func loadMainWindowContent() {
        mainContent.load()
    }

    /// Switches the Dock icon, refusing a change that would leave neither
    /// entry point on. Returns whether the change was accepted.
    @discardableResult
    func setShowsDockIcon(_ shows: Bool) -> Bool {
        guard let updated = appPresence.allowingDockIconChange(to: shows) else { return false }
        setAppPresence(updated)
        return true
    }

    /// Switches the menu-bar icon with the same rule as the Dock icon.
    @discardableResult
    func setShowsMenuBarIcon(_ shows: Bool) -> Bool {
        guard let updated = appPresence.allowingMenuBarIconChange(to: shows) else { return false }
        setAppPresence(updated)
        return true
    }

    func setAppPresence(_ settings: AppPresenceSettings) {
        let normalized = settings.normalized()
        guard normalized != appPresence else { return }
        appPresence = normalized
        presenceController?.update(settings: normalized)
        saveIfReady()
    }


    /// Called when the main window appears or closes. Only the Dock icon
    /// depends on it; the menu-bar icon is independent.
    func mainWindowVisibilityChanged(_ isOpen: Bool) {
        guard isOpen != isMainWindowOpen else { return }
        isMainWindowOpen = isOpen
        presenceController?.mainWindowVisibilityChanged(isOpen)
    }

    /// Keeps the live presence controller in step with the saved settings.
    /// The App owns the controller (it needs the status item), the model owns
    /// the persisted intent, and this is the one seam between them.
    func connectPresence(_ controller: AppPresenceController) {
        presenceController = controller
        controller.update(settings: appPresence)
        controller.mainWindowVisibilityChanged(isMainWindowOpen)
    }

    /// 这个组合是否已被 MacPilot 内另一个**已启用**的功能占用；返回占用者的标题键。
    /// 只看已启用的功能：未启用的功能没有注册快捷键，报冲突就是误报。
    func conflictingShortcutOwner(for binding: SmartCaptureShortcutBinding) -> String? {
        if isFeatureEnabled(.capture),
           ScreenCaptureShortcutKind.allCases.contains(where: { screenCapture.shortcutBinding(for: $0) == binding }) {
            return MainSection.capture.titleKey
        }
        if isFeatureEnabled(.screenRecording),
           screenRecording.settings.shortcut == binding || screenRecording.settings.hotkeys.values.contains(binding) {
            return MainSection.screenRecording.titleKey
        }
        if isFeatureEnabled(.clipboard), clipboard.settings.hotkey == binding {
            return MainSection.clipboard.titleKey
        }
        if isFeatureEnabled(.inputSources), inputSources.settings.globalShortcutEnabled,
           inputSources.settings.shortcuts.contains(where: {
               $0.keyCode == binding.keyCode && $0.modifiers == binding.modifiers
           }) {
            return MainSection.inputSources.titleKey
        }
        return nil
    }

    func setFeatureEnabled(_ enabled: Bool, for section: MainSection) {
        guard section.isFeature else { return }
        let wasEnabled = isFeatureEnabled(section)
        guard wasEnabled != enabled else { return }

        if enabled {
            enabledSections.insert(section)
            prepareFeatureForUserEnable(section)
            activateFeatureRuntime(section)
        } else {
            enabledSections.remove(section)
            deactivateFeatureRuntime(section)
            if requestedSection == section { requestedSection = .home }
        }
        refreshScreenStateObservation()
        save()
    }

    func openImageViewerDocuments(_ urls: [URL]) {
        guard !hasShutdown else { return }
        if isFeatureEnabled(.imageViewer) { activateFeatureRuntime(.imageViewer) }
        imageViewer.openDocuments(urls)
    }

    /// 详情页不再有自己的总开关，这里的内部开关只是运行时的镜像：
    /// 用户从首页打开功能时把它打开，让 `activateFromConfiguration()` 能真正启动。
    private func prepareFeatureForUserEnable(_ section: MainSection) {
        switch section {
        case .awake:
            awake.setEnabled(true)
        case .ble:
            ble.setEnabled(true)
        case .remoteControl:
            remoteDeviceStore.setEnabled(true)
            requestSection(.remoteControl)
        case .inputSources:
            inputSources.setEnabled(true)
        case .capture:
            // 首页的「截屏与贴图」对应截图功能本身；定时截屏是页内的子开关。
            screenCapture.setScreenshotEnabled(true)
        case .screenRecording:
            screenRecording.setEnabled(true)
        case .pictureInPicture:
            pictureInPicture.setEnabled(true)
        case .windowSwitcher:
            windowSwitcher.setEnabled(true)
        case .smoothScrolling:
            smoothScrolling.setEnabled(true)
        case .clipboard:
            clipboard.setEnabled(true)
        case .dockGroups:
            dockGroups.setEnabled(true)
        case .quickSearch:
            quickSearch.setEnabled(true)
        case .displayControl:
            displayControl.setEnabled(true)
        case .home, .exit, .launch, .compression, .rightClick, .memoryMonitor, .cpuMonitor, .localPorts, .dualLink, .imageViewer, .menuBarSpacing, .tooltipCleanup, .settings:
            break
        }
    }

    private func activateFeatureRuntime(_ section: MainSection) {
        switch section {
        case .home, .settings:
            break
        case .exit:
            featureLifecycle.start(exitFeature.identifier)
        case .launch:
            featureLifecycle.start(launchFeature.identifier)
        case .awake:
            featureLifecycle.start(awake.identifier)
            awakeTriggers.setFeatureEnabled(awake.settings.isEnabled)
        case .ble:
            featureLifecycle.start(ble.identifier)
        case .remoteControl:
            if remoteDeviceStore.settings.isEnabled { featureLifecycle.start(remoteControl.identifier) }
        case .inputSources:
            featureLifecycle.start(inputSources.identifier)
        case .compression:
            featureLifecycle.start(fileCompression.identifier)
        case .capture:
            featureLifecycle.start(screenCapture.identifier)
        case .screenRecording:
            featureLifecycle.start(screenRecordingFeature.identifier)
        case .pictureInPicture:
            featureLifecycle.start(pictureInPicture.identifier)
        case .windowSwitcher:
            featureLifecycle.start(windowSwitcher.identifier)
        case .smoothScrolling:
            featureLifecycle.start(smoothScrolling.identifier)
        case .clipboard:
            if clipboard.settings.isEnabled { featureLifecycle.start(clipboard.identifier) }
        case .rightClick:
            featureLifecycle.start(rightClickFeature.identifier)
        case .dockGroups:
            featureLifecycle.start(dockGroups.identifier)
        case .quickSearch:
            if quickSearch.settings.isEnabled { featureLifecycle.start(quickSearch.identifier) }
        case .displayControl:
            if displayControl.settings.isEnabled { featureLifecycle.start(displayControl.identifier) }
        case .imageViewer:
            imageViewer.keepRuntimeWhenIdle()
            featureLifecycle.start(imageViewer.identifier)
        case .dualLink:
            dualLinkOwner.setEnabled(true)
        case .tooltipCleanup:
            featureLifecycle.start(tooltipCleanup.identifier)
        case .memoryMonitor, .cpuMonitor, .localPorts, .menuBarSpacing:
            break
        }
    }

    private func deactivateFeatureRuntime(_ section: MainSection) {
        switch section {
        case .tooltipCleanup:
            featureLifecycle.stop(tooltipCleanup.identifier)
        case .home, .settings, .menuBarSpacing:
            break
        case .exit:
            featureLifecycle.stop(exitFeature.identifier)
        case .launch:
            featureLifecycle.stop(launchFeature.identifier)
        case .awake:
            featureLifecycle.stop(awake.identifier)
            awakeTriggers.setFeatureEnabled(false)
        case .ble:
            featureLifecycle.stop(ble.identifier)
        case .remoteControl:
            featureLifecycle.stop(remoteControl.identifier)
        case .inputSources:
            featureLifecycle.stop(inputSources.identifier)
        case .compression:
            featureLifecycle.stop(fileCompression.identifier)
        case .capture:
            featureLifecycle.stop(screenCapture.identifier)
        case .screenRecording:
            featureLifecycle.stop(screenRecordingFeature.identifier)
        case .pictureInPicture:
            featureLifecycle.stop(pictureInPicture.identifier)
        case .windowSwitcher:
            featureLifecycle.stop(windowSwitcher.identifier)
        case .smoothScrolling:
            featureLifecycle.stop(smoothScrolling.identifier)
        case .clipboard:
            featureLifecycle.stop(clipboard.identifier)
        case .rightClick:
            featureLifecycle.stop(rightClickFeature.identifier)
        case .dockGroups:
            featureLifecycle.stop(dockGroups.identifier)
        case .quickSearch:
            featureLifecycle.stop(quickSearch.identifier)
        case .displayControl:
            featureLifecycle.stop(displayControl.identifier)
        case .imageViewer:
            featureLifecycle.stop(imageViewer.identifier)
        case .memoryMonitor:
            featureLifecycle.stop("memoryMonitor")
            MemoryMonitorModel.clearMenuCache()
        case .cpuMonitor:
            featureLifecycle.stop("cpuMonitor")
            CPUMonitorModel.clearMenuCache()
        case .localPorts:
            featureLifecycle.stop(localPorts.identifier)
            localPorts.shutdown()
        case .dualLink:
            dualLinkOwner.setEnabled(false)
        }
    }
}

enum MainSection: String, CaseIterable, Codable, Hashable, Identifiable {
    case home
    case exit, launch, awake, ble, remoteControl, inputSources, compression, capture, screenRecording
    case pictureInPicture, windowSwitcher, smoothScrolling, clipboard, rightClick
    case dockGroups, memoryMonitor, cpuMonitor, localPorts, dualLink, quickSearch, displayControl, imageViewer, menuBarSpacing, tooltipCleanup, settings

    var id: Self { self }

    var titleKey: String {
        switch self {
        case .home: "home"
        case .exit: "rules"
        case .launch: "launch"
        case .awake: "awake"
        case .ble: "bleUnlock"
        case .remoteControl: "remoteControl"
        case .inputSources: "inputSources"
        case .compression: "fileCompression"
        case .capture: "screenCapture"
        case .screenRecording: "scRecording"
        case .pictureInPicture: "pictureInPicture"
        case .windowSwitcher: "windowSwitcher"
        case .smoothScrolling: "smoothScrolling"
        case .clipboard: "clipboard"
        case .rightClick: "rightClickMenu"
        case .dockGroups: "dockGroups"
        case .memoryMonitor: "memoryMonitor"
        case .cpuMonitor: "cpuMonitor"
        case .localPorts: "localPorts"
        case .dualLink: "dualLink"
        case .menuBarSpacing: "menuBarSpacing"
        case .tooltipCleanup: "tooltipCleanup"
        case .quickSearch: "quickSearch"
        case .displayControl: "displayControl"
        case .imageViewer: "imageViewer"
        case .settings: "settings"
        }
    }

    var systemImage: String {
        switch self {
        case .home: "house"
        case .exit: "list.bullet.rectangle"
        case .launch: "play.circle"
        case .awake: "sun.max.fill"
        case .ble: "antenna.radiowaves.left.and.right"
        case .remoteControl: "iphone.radiowaves.left.and.right"
        case .inputSources: "keyboard"
        case .compression: "archivebox"
        case .capture: "camera.viewfinder"
        case .screenRecording: "record.circle"
        case .pictureInPicture: "pip.enter"
        case .windowSwitcher: "rectangle.on.rectangle"
        case .smoothScrolling: "scroll"
        case .clipboard: "clipboard"
        case .rightClick: "contextualmenu.and.cursorarrow"
        case .dockGroups: "square.grid.2x2"
        case .memoryMonitor: "memorychip"
        case .cpuMonitor: "cpu"
        case .localPorts: "network"
        case .dualLink: "arrow.triangle.branch"
        case .menuBarSpacing: "arrow.left.and.right.square"
        case .tooltipCleanup: "bubble.left.and.text.bubble.right"
        case .quickSearch: "magnifyingglass.circle"
        case .displayControl: "display.2"
        case .imageViewer: "photo.on.rectangle.angled"
        case .settings: "gearshape"
        }
    }

    var isFeature: Bool {
        self != .home && self != .settings
    }

    static let automationSections: [MainSection] = [
        .exit, .launch, .awake, .ble, .remoteControl, .inputSources
    ]

    static let utilitySections: [MainSection] = [
        .compression, .capture, .screenRecording, .pictureInPicture,
        .windowSwitcher, .smoothScrolling, .clipboard, .rightClick,
        .memoryMonitor, .cpuMonitor, .localPorts, .dualLink, .dockGroups, .menuBarSpacing, .tooltipCleanup, .quickSearch, .displayControl, .imageViewer
    ]

    static var featureSections: [MainSection] {
        automationSections + utilitySections
    }

    static var legacyEnabledFeatures: [String] {
        featureSections.filter { $0 != .displayControl && $0 != .imageViewer && $0 != .menuBarSpacing && $0 != .tooltipCleanup && $0 != .dualLink }.map(\.rawValue)
    }

    var featureDescriptionKey: String {
        switch self {
        case .home, .settings: "homeFeatureHint"
        case .exit: "rulesSubtitle"
        case .launch: "launchSubtitle"
        case .awake: "awakeSubtitle"
        case .ble: "bleUnlockSubtitle"
        case .remoteControl: "remoteControlSubtitle"
        case .inputSources: "inputSourcesSubtitle"
        case .compression: "fileCompressionSubtitle"
        case .capture: "screenCaptureSubtitle"
        case .screenRecording: "scRecordingSubtitle"
        case .pictureInPicture: "pictureInPictureSubtitle"
        case .windowSwitcher: "windowSwitcherSubtitle"
        case .smoothScrolling: "smoothScrollingSubtitle"
        case .clipboard: "clipboardSubtitle"
        case .rightClick: "rightClickMenuSubtitle"
        case .dockGroups: "dockGroupsSubtitle"
        case .memoryMonitor: "memoryMonitorSubtitle"
        case .cpuMonitor: "cpuMonitorSubtitle"
        case .localPorts: "localPortsSubtitle"
        case .dualLink: "dualLinkSubtitle"
        case .menuBarSpacing: "menuBarSpacingSubtitle"
        case .tooltipCleanup: "tooltipCleanupSubtitle"
        case .quickSearch: "quickSearchSubtitle"
        case .displayControl: "displayControlSubtitle"
        case .imageViewer: "imageViewerSubtitle"
        }
    }
}

/// The native list can paint the selection before the detail builds its
/// controls. Only the latest destination survives a burst of key repeats.
@MainActor @Observable
final class SidebarNavigation {
    private(set) var selection: MainSection = .home
    private(set) var detail: MainSection = .home
    private var scheduled = false

    func select(_ section: MainSection,
                schedule: (@escaping @MainActor () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }) {
        guard section != selection else { return }
        selection = section
        guard !scheduled else { return }
        scheduled = true
        schedule { [weak self] in
            guard let self else { return }
            scheduled = false
            if detail != selection { detail = selection }
        }
    }

    // Deep links, restoration and disabled features must take effect immediately.
    func show(_ section: MainSection) {
        selection = section
        detail = section
    }
}

struct ContentView: View {
    @EnvironmentObject private var model: MacPilotModel
    @State private var showingAdd = false
    @State private var editingRule: QuitRule?
    @State private var showingLaunchAdd = false
    @State private var editingLaunchRule: LaunchRule?
    @State private var isDropTarget = false
    @State private var navigation = SidebarNavigation()

    var body: some View {
        NavigationSplitView {
            SidebarNavigationView(navigation: navigation, enabledSections: model.enabledSections, language: model.language)
        } detail: {
            SidebarDetail(navigation: navigation, content: sectionContent)
        }
        .navigationSplitViewStyle(.prominentDetail)
        .sheet(isPresented: $showingAdd) { RuleEditor(rule: nil).environmentObject(model) }
        .sheet(item: $editingRule) { rule in RuleEditor(rule: rule).environmentObject(model) }
        .sheet(isPresented: $showingLaunchAdd) { LaunchRuleEditor(rule: nil).environmentObject(model) }
        .sheet(item: $editingLaunchRule) { rule in LaunchRuleEditor(rule: rule).environmentObject(model) }
        .alert("MacPilot", isPresented: Binding(get: { model.alertMessage != nil }, set: { if !$0 { model.dismissAlert() } })) {
            if model.alertOffersAccessibilityReset {
                Button(model.isResettingAccessibility ? model.t("resettingAccessibility") : model.t("resetAccessibility"), role: .destructive) {
                    Task {
                        if await model.resetAccessibility() == nil {
                            model.terminateAfterSheetsClose()
                        }
                    }
                }
                .disabled(model.isResettingAccessibility)
            }
            if model.alertOffersAccessibilitySettings {
                Button(model.t("openAccessibilitySettings")) {
                    model.openAccessibilitySettings()
                    model.dismissAlert()
                }
            }
            if model.alertOffersLocalNetworkSettings {
                Button(model.t("remoteOpenLocalNetworkSettings")) {
                    RemoteLocalNetworkNotice.openSettings()
                    model.dismissAlert()
                }
            }
            if model.alertOffersRelaunch {
                Button(model.t("remoteRelaunchMacPilot")) {
                    RemoteLocalNetworkNotice.relaunch()
                }
            }
            Button("OK", role: .cancel) { model.dismissAlert() }
        } message: { Text(model.alertMessage ?? "") }
        .onDrop(of: [.fileURL], isTargeted: $isDropTarget, perform: acceptDrop)
        .onChange(of: model.requestedSection) { _, newValue in
            if let s = newValue {
                navigation.show(model.isSectionAvailable(s) ? s : .home)
                model.requestedSection = nil
            }
        }
        .onChange(of: model.enabledSections) { _, _ in
            if !model.isSectionAvailable(navigation.selection) {
                navigation.show(.home)
            } else if !model.isSectionAvailable(navigation.detail) {
                navigation.show(navigation.selection)
            }
        }
        .onAppear {
            navigation.show(model.isSectionAvailable(model.lastMainSection) ? model.lastMainSection : .home)
            if let s = model.requestedSection {
                navigation.show(model.isSectionAvailable(s) ? s : .home)
                model.requestedSection = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Approving the background power service happens in System Settings,
            // so the answer arrives while MacPilot is in the background. Re-read
            // it on the way back instead of showing the state captured at launch.
            model.awake.refreshClosedLidServiceState()
        }
        .overlay {
            if isDropTarget {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .padding(12)
                    .overlay(Text(model.t("dropApp")).font(.headline).padding(16).background(.regularMaterial, in: Capsule()))
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func sectionContent(_ section: MainSection) -> some View {
        switch section {
        case .home:
            HomeView(awake: model.awake, windowSwitcher: model.windowSwitcher)
        case .exit:
            header
            enforcementStatus
            if model.rules.isEmpty { EmptyRulesView(addRule: { showingAdd = true }) }
            else { rulesList }
        case .launch:
            LaunchRulesView(showingAdd: $showingLaunchAdd, editingRule: $editingLaunchRule)
        case .awake:
            AwakeSettingsView(awake: model.awake, triggerEngine: model.awakeTriggers, profiles: model.awakeProfiles)
        case .ble:
            BLEUnlockView(ble: model.ble)
        case .remoteControl:
            RemoteControlSettingsView(server: model.remoteControl, deviceStore: model.remoteDeviceStore)
        case .inputSources:
            InputSourcesView(inputSources: model.inputSources)
        case .compression:
            FileCompressionView(compression: model.fileCompression)
        case .capture:
            ScreenCaptureView(
                capture: model.screenCapture,
                openShortcutEditor: Binding(
                    get: { model.requestedCaptureShortcutEditor },
                    set: { model.requestedCaptureShortcutEditor = $0 }
                )
            )
        case .screenRecording:
            ScreenRecordingPageView(recording: model.screenRecording)
        case .pictureInPicture:
            PictureInPictureView(pictureInPicture: model.pictureInPicture)
        case .windowSwitcher:
            WindowSwitcherSettingsView(windowSwitcher: model.windowSwitcher)
        case .smoothScrolling:
            SmoothScrollSettingsView(smoothScrolling: model.smoothScrolling)
        case .clipboard:
            ClipboardSettingsView(clipboard: model.clipboard)
        case .rightClick:
            RightClickMenuSettingsView()
        case .dockGroups:
            DockGroupsView(dockGroups: model.dockGroups)
        case .memoryMonitor:
            MemoryMonitorView(monitor: model.memoryMonitor, lifecycle: model.featureLifecycle, language: model.language)
        case .cpuMonitor:
            CPUMonitorView(monitor: model.cpuMonitor, lifecycle: model.featureLifecycle, language: model.language)
        case .localPorts:
            LocalPortsView(model: model.localPorts)
        case .dualLink:
            if let session = model.dualLinkSessionIfEnabled() {
                DualLinkSettingsView(model: model, session: session)
            }
        case .menuBarSpacing:
            MenuBarSpacingView()
        case .tooltipCleanup:
            TooltipCleanupView(cleanup: model.tooltipCleanup)
        case .quickSearch:
            QuickSearchSettingsView(quickSearch: model.quickSearch)
        case .displayControl:
            DisplayControlSettingsView(control: model.displayControl)
        case .imageViewer:
            if let runtime = model.imageViewer.runtime {
                ImageViewerHomeView(runtime: runtime, feature: model.imageViewer, language: model.language)
            }
        case .settings:
            SettingsView()
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(model.t("rules")).font(.system(size: 30, weight: .bold))
                Text(model.t("rulesSubtitle")).foregroundStyle(.secondary)
            }
            Spacer()
            Button { showingAdd = true } label: { Label(model.t("addApp"), systemImage: "plus") }
                .macPilotProminentButtonStyle().controlSize(.large)
        }
        .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 22)
    }

    private var enforcementStatus: some View {
        SettingsCard {
            HStack(spacing: 10) {
                Circle().fill(model.isEnforcing ? .green : .orange).frame(width: 8, height: 8)
                Text(model.isEnforcing ? model.t("enforcing") : model.t("paused")).font(.subheadline.weight(.medium))
                Spacer()
                Toggle("", isOn: $model.isEnforcing).labelsHidden().toggleStyle(.switch)
            }
            Text(model.t("enabledChecked", model.enabledCount, model.timeString))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 36).padding(.bottom, 16)
    }

    private var rulesList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.t("apps"))
                .font(.headline)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 36)

        List {
                ForEach(model.rules) { rule in
                    RuleRow(
                        rule: rule,
                        edit: { editingRule = rule },
                        toggle: { model.toggleRule(rule) },
                        remove: { model.remove(rule) }
                    )
                        .contextMenu {
                            Button(model.t("editRule")) { editingRule = rule }
                            Divider()
                            Button(model.t("deleteRule"), role: .destructive) { model.remove(rule) }
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                .onMove(perform: model.move)
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
        .scrollContentBackground(.hidden)
        .padding(.horizontal, 22)
        .padding(.bottom, 20)
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
            let url: URL?
            if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
            else { url = item as? URL }
            guard let url else { return }
            Task { @MainActor in addApp(at: url) }
        }
        return true
    }

    private func addApp(at url: URL) {
        guard url.pathExtension.lowercased() == "app",
              let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier else {
            model.showAlert(model.t("invalidDrop"))
            return
        }
        let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        model.addRule(QuitRule(appName: name, bundleIdentifier: identifier, bundlePath: url.path, inactiveQuitMinutes: 10))
    }
}

/// 侧边栏 Label 样式：图标固定宽度，保证文字起点一致。
private struct SidebarLabelStyle: LabelStyle {
    var iconWidth: CGFloat = 22

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.icon
                .frame(width: iconWidth)
            configuration.title
        }
    }
}

// Keep detail changes local to the column. The window, its sheets and the
// sidebar do not need to be reconciled when the selected page is mounted.
private struct SidebarDetail<Content: View>: View {
    @EnvironmentObject private var model: MacPilotModel
    let navigation: SidebarNavigation
    let content: (MainSection) -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content(navigation.detail)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: navigation.detail) { _, section in
            model.lastMainSection = section
        }
    }
}

// The list only depends on navigation state. Background model publications
// (for example rule deadlines) must not invalidate every row.
// Constructing a Binding reads its current value. Keep that dependency
// here so a highlight never rebuilds the outgoing detail's list of rules.
private struct SidebarNavigationView: View {
    let navigation: SidebarNavigation
    let enabledSections: Set<MainSection>
    let language: AppLanguage

    var body: some View {
        Sidebar(
            section: Binding(get: { navigation.selection }, set: { navigation.select($0) }),
            enabledSections: enabledSections, language: language
        )
    }
}

struct Sidebar: View {
    @Binding var section: MainSection
    let enabledSections: Set<MainSection>
    let language: AppLanguage

    var body: some View {
        VStack(spacing: 0) {
            brandHeader
            List(selection: selection) {
                navigationRows(
                    [.home]
                        + MainSection.featureSections.filter { enabledSections.contains($0) }
                        + [.settings]
                )
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .navigationSplitViewColumnWidth(min: 210, ideal: 230, max: 280)
    }

    private var brandHeader: some View {
        HStack(spacing: 11) {
            Image(systemName: "timer")
                .font(.system(size: 17, weight: .bold))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.tint)
                .frame(width: 34, height: 34)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text("MacPilot").font(.headline)
                Text(AppVersionInfo.current().version.description)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.top, 22)
        .padding(.bottom, 14)
    }

    var selection: Binding<MainSection?> {
        Binding(
            get: { section },
            set: { newValue in
                guard let newValue, newValue != section else { return }
                // Don't carry the list selection animation into an entire
                // page of settings. AppKit still owns the row highlight.
                withTransaction(Transaction(animation: nil)) { section = newValue }
            }
        )
    }

    @ViewBuilder
    private func navigationRows(_ sections: [MainSection]) -> some View {
        ForEach(sections) { item in
            Label(AppText.value(item.titleKey, language: language), systemImage: item.systemImage)
                .labelStyle(SidebarLabelStyle())
                .tag(item)
        }
    }
}

struct EmptyRulesView: View {
    @EnvironmentObject private var model: MacPilotModel
    let addRule: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "moon.zzz").font(.system(size: 46)).foregroundStyle(.blue)
            Text(model.t("noApps")).font(.title2.bold())
            Text(model.t("noAppsDetail")).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(model.t("addFirstApp"), action: addRule).buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 70)
    }
}

struct RuleRow: View {
    @EnvironmentObject private var model: MacPilotModel
    @State private var showingRemoveConfirmation = false
    let rule: QuitRule
    let edit: () -> Void
    let toggle: () -> Void
    let remove: () -> Void
    var body: some View {
        AutomationRuleRowSurface {
            HStack(spacing: 14) {
                AppIcon(path: rule.bundlePath)
                VStack(alignment: .leading, spacing: 4) {
                    Text(rule.appName).font(.body.weight(.semibold))
                    Text(ruleSummary(rule)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if let deadline = model.quitDeadlines[rule.id] {
                    QuitCountdownBadge(deadline: deadline)
                }
                Divider().frame(height: 26)
                Button {
                    edit()
                } label: {
                    Label(model.t("edit"), systemImage: "pencil")
                }
                .buttonStyle(.borderless)
                Button { showingRemoveConfirmation = true } label: {
                    Image(systemName: "trash")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .help(model.t("remove"))
                Toggle("", isOn: Binding(get: { rule.isEnabled }, set: { _ in toggle() }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
        .alert(model.t("removeConfirmTitle"), isPresented: $showingRemoveConfirmation) {
            Button(model.t("remove"), role: .destructive, action: remove)
            Button(model.t("cancel"), role: .cancel) {}
        } message: {
            Text(model.t("removeConfirmMessage", rule.appName))
        }
    }

    private func ruleSummary(_ rule: QuitRule) -> String {
        var items: [String] = []
        if let m = rule.inactiveHideMinutes { items.append(model.t("hideAfter", m)) }
        if let m = rule.inactiveCloseMinutes { items.append(model.t("closeAfter", m)) }
        if let m = rule.inactiveQuitMinutes { items.append(model.t("quitAfter", m)) }
        if let m = rule.hiddenQuitMinutes { items.append(model.t("quitHidden", m)) }
        if let names = rule.quitWiFiNames, !names.isEmpty { items.append(model.t("quitWiFiSummary", names.joined(separator: ", "))) }
        return items.joined(separator: " • ")
    }
}

/// A compact frosted surface for sortable automation rows.
/// The list itself remains the page's scroll container; this only gives each
/// app identity row the same material language as the rest of the settings UI.
private struct AutomationRuleRowSurface<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.06))
            )
    }
}

struct QuitCountdownBadge: View {
    @EnvironmentObject private var model: MacPilotModel
    let deadline: Date

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let remaining = max(0, Int(ceil(deadline.timeIntervalSince(context.date) / 60)))
            Text(model.t("quitsIn", remaining))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .monospacedDigit()
                .padding(.horizontal, 8).padding(.vertical, 5)
                .background(.orange.opacity(0.12), in: Capsule())
        }
    }
}

struct AppIcon: View {
    var path: String?
    var body: some View {
        Group {
            if let path {
                Image(nsImage: AppIconCache.shared.icon(for: path)).resizable().interpolation(.high)
            } else { Image(systemName: "app.fill").resizable().scaledToFit().padding(9).foregroundStyle(.blue) }
        }
        .frame(width: 40, height: 40).background(.quaternary, in: RoundedRectangle(cornerRadius: 9))
    }
}

struct AccessibilityRecoveryView: View {
    @EnvironmentObject private var model: MacPilotModel
    @Environment(\.dismiss) private var dismiss
    @State private var resetFailureMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(model.t("accessibilityRecoveryHint"), systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
            HStack {
                Button(model.t("openAccessibilitySettings")) {
                    model.openAccessibilitySettings()
                }
                Button(model.isResettingAccessibility ? model.t("resettingAccessibility") : model.t("resetAccessibility"), role: .destructive) {
                    Task {
                        resetFailureMessage = await model.resetAccessibility(presentFailureAlert: false)
                        guard resetFailureMessage == nil else { return }
                        dismiss()
                        model.terminateAfterSheetsClose()
                    }
                }
                .disabled(model.isResettingAccessibility)
            }
            if let resetFailureMessage {
                Text(resetFailureMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.orange.opacity(0.35)))
    }
}

struct RuleEditor: View {
    @EnvironmentObject private var model: MacPilotModel
    @Environment(\.dismiss) private var dismiss
    private let original: QuitRule?
    @State private var appName = ""
    @State private var bundleIdentifier = ""
    @State private var bundlePath: String?
    @State private var hideEnabled = false
    @State private var hideMinutes = 10
    @State private var closeEnabled = false
    @State private var closeMinutes = 10
    @State private var inactiveQuitEnabled = true
    @State private var inactiveQuitMinutes = 10
    @State private var hiddenQuitEnabled = false
    @State private var hiddenQuitMinutes = 10
    @State private var wiFiQuitEnabled = false
    @State private var wiFiNames = ""
    @State private var runningApps: [NSRunningApplication] = []
    @State private var needsAccessibilityRecovery = false

    init(rule: QuitRule?) {
        original = rule
        _appName = State(initialValue: rule?.appName ?? "")
        _bundleIdentifier = State(initialValue: rule?.bundleIdentifier ?? "")
        _bundlePath = State(initialValue: rule?.bundlePath)
        _hideEnabled = State(initialValue: rule?.inactiveHideMinutes != nil)
        _hideMinutes = State(initialValue: rule?.inactiveHideMinutes ?? 10)
        _closeEnabled = State(initialValue: rule?.inactiveCloseMinutes != nil)
        _closeMinutes = State(initialValue: rule?.inactiveCloseMinutes ?? 10)
        _inactiveQuitEnabled = State(initialValue: rule?.inactiveQuitMinutes != nil || rule == nil)
        _inactiveQuitMinutes = State(initialValue: rule?.inactiveQuitMinutes ?? 10)
        _hiddenQuitEnabled = State(initialValue: rule?.hiddenQuitMinutes != nil)
        _hiddenQuitMinutes = State(initialValue: rule?.hiddenQuitMinutes ?? 10)
        _wiFiQuitEnabled = State(initialValue: !(rule?.quitWiFiNames ?? []).isEmpty)
        _wiFiNames = State(initialValue: (rule?.quitWiFiNames ?? []).joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(original == nil ? model.t("addRule") : model.t("editAppRule")).font(.title2.bold())
            Text(model.t("ruleDetail")).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    appPicker
                    Divider()
                    ActionSetting(title: model.t("hideInactive"), enabled: $hideEnabled, minutes: $hideMinutes)
                    ActionSetting(title: model.t("closeInactive"), enabled: $closeEnabled, minutes: $closeMinutes)
                    Text(model.t("closeWindowHint")).font(.caption).foregroundStyle(.secondary)
                    if closeEnabled && needsAccessibilityRecovery {
                        AccessibilityRecoveryView()
                    }
                    ActionSetting(title: model.t("quitInactive"), enabled: $inactiveQuitEnabled, minutes: $inactiveQuitMinutes)
                    ActionSetting(title: model.t("quitAfterHidden"), enabled: $hiddenQuitEnabled, minutes: $hiddenQuitMinutes)
                    QuitWiFiEditor(enabled: $wiFiQuitEnabled, names: $wiFiNames)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Spacer(minLength: 0)
            HStack { Spacer(); Button(model.t("cancel")) { dismiss() }; Button(original == nil ? model.t("addApp") : model.t("save")) { save() }.buttonStyle(.borderedProminent).disabled(bundleIdentifier.isEmpty || !(hideEnabled || closeEnabled || inactiveQuitEnabled || hiddenQuitEnabled || (wiFiQuitEnabled && !QuitWiFiPolicy.parse(wiFiNames).isEmpty))) }
        }
        .padding(28).frame(width: 560, height: 700)
        .onAppear {
            runningApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }.sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
            needsAccessibilityRecovery = closeEnabled && !model.hasWindowControlAccess()
        }
        .onChange(of: closeEnabled) { _, enabled in
            needsAccessibilityRecovery = enabled && !model.requestWindowControlAccess(presentRecoveryGuidance: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if closeEnabled { needsAccessibilityRecovery = !model.hasWindowControlAccess() }
        }
    }

    private var appPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.t("application")).font(.headline)
            HStack(spacing: 12) {
                AppIcon(path: bundlePath)
                    .frame(width: 46, height: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text(appName.isEmpty ? model.t("chooseApp") : appName).font(.body.weight(.medium)).lineLimit(1)
                    Text(bundleIdentifier.isEmpty ? model.t("selectedApp") : bundleIdentifier)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Menu {
                    if runningApps.isEmpty {
                        Text(model.t("noRunningApps"))
                    } else {
                        Section(model.t("runningApps")) {
                            ForEach(runningApps, id: \.processIdentifier) { app in
                                Button(app.localizedName ?? app.bundleIdentifier ?? "Unknown") {
                                    selectRunningApp(app.bundleIdentifier ?? "")
                                }
                            }
                        }
                    }
                    Divider()
                    Button(model.t("browseApplications"), action: browseForApp)
                } label: {
                    Label(appName.isEmpty ? model.t("chooseApp") : model.t("changeApp"), systemImage: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton)
            }
            .padding(12)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
        }
    }

    private func selectRunningApp(_ identifier: String) {
        guard let app = runningApps.first(where: { $0.bundleIdentifier == identifier }) else { return }
        appName = app.localizedName ?? identifier
        bundleIdentifier = identifier
        bundlePath = app.bundleURL?.path
    }

    private func browseForApp() {
        let panel = NSOpenPanel()
        panel.title = model.t("chooseApp")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier else { return }
        appName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String) ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? url.deletingPathExtension().lastPathComponent
        bundleIdentifier = identifier
        bundlePath = url.path
    }

    private func save() {
        let rule = QuitRule(
            id: original?.id ?? UUID(), appName: appName, bundleIdentifier: bundleIdentifier, bundlePath: bundlePath,
            inactiveHideMinutes: hideEnabled ? hideMinutes : nil,
            inactiveCloseMinutes: closeEnabled ? closeMinutes : nil,
            inactiveQuitMinutes: inactiveQuitEnabled ? inactiveQuitMinutes : nil,
            hiddenQuitMinutes: hiddenQuitEnabled ? hiddenQuitMinutes : nil,
            isEnabled: original?.isEnabled ?? true,
            quitWiFiNames: wiFiQuitEnabled ? QuitWiFiPolicy.parse(wiFiNames) : nil
        )
        if original == nil {
            if model.addRule(rule) { dismiss() }
        } else {
            model.updateRule(rule)
            dismiss()
        }
    }
}

struct LaunchRulesView: View {
    @EnvironmentObject private var model: MacPilotModel
    @Binding var showingAdd: Bool
    @Binding var editingRule: LaunchRule?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.t("launch")).font(.system(size: 30, weight: .bold))
                    Text(model.t("launchSubtitle")).foregroundStyle(.secondary)
                }
                Spacer()
                Button { showingAdd = true } label: { Label(model.t("addLaunchApp"), systemImage: "plus") }
                    .macPilotProminentButtonStyle().controlSize(.large)
            }
            .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 22)

            launchControls

            if model.launchRules.isEmpty {
                EmptyLaunchRulesView(addRule: { showingAdd = true })
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.t("launchApps"))
                        .font(.headline)
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, 36)

                    List {
                        ForEach(model.launchRules) { rule in
                            LaunchRuleRow(
                                rule: rule,
                                edit: { editingRule = rule },
                                toggle: { model.toggleLaunchRule(rule) },
                                remove: { model.removeLaunchRule(rule) }
                            )
                                .contextMenu {
                                    Button(model.t("edit")) { editingRule = rule }
                                    Divider()
                                    Button(model.t("deleteRule"), role: .destructive) { model.removeLaunchRule(rule) }
                                }
                                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                                .listRowBackground(Color.clear)
                                .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.inset(alternatesRowBackgrounds: false))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 22)
                    .padding(.bottom, 20)
                }
            }
        }
    }

    private var launchControls: some View {
        SettingsCard {
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.t("launchEnabled")).font(.headline)
                    Text(model.launchesAtLogin ? launchPlanMessage : model.t("loginRequired"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if model.loginItemNeedsApproval {
                        Text(model.t("loginItemNeedsApproval"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer()
                Toggle("", isOn: $model.isLaunchSchedulingEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
            HStack(spacing: 10) {
                Spacer()
                Button(model.t("cancelLaunches")) { model.cancelScheduledLaunches() }
                    .disabled(model.pendingLaunchCount == 0)
                Button(model.t("runNow")) { model.runLaunchPlanNow() }
                    .macPilotProminentButtonStyle()
                    .disabled(!model.isLaunchSchedulingEnabled || model.enabledLaunchCount == 0)
            }
        }
        .padding(.horizontal, 36).padding(.bottom, 16)
    }

    private var launchPlanMessage: String {
        if model.pendingLaunchCount > 0 { return model.t("launchPlanRunning", model.pendingLaunchCount) }
        if model.launchRules.isEmpty { return model.t("launchPlanIdle") }
        return model.t("launchPlanDone")
    }
}

struct EmptyLaunchRulesView: View {
    @EnvironmentObject private var model: MacPilotModel
    let addRule: () -> Void
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "play.circle").font(.system(size: 46)).foregroundStyle(.blue)
            Text(model.t("noLaunchApps")).font(.title2.bold())
            Text(model.t("noLaunchAppsDetail")).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Button(model.t("addFirstLaunchApp"), action: addRule).buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).padding(.bottom, 70)
    }
}

struct LaunchRuleRow: View {
    @EnvironmentObject private var model: MacPilotModel
    @State private var showingRemoveConfirmation = false
    let rule: LaunchRule
    let edit: () -> Void
    let toggle: () -> Void
    let remove: () -> Void
    var body: some View {
        AutomationRuleRowSurface {
            HStack(spacing: 14) {
                AppIcon(path: rule.bundlePath)
                VStack(alignment: .leading, spacing: 4) {
                    Text(rule.appName).font(.body.weight(.semibold))
                    Text(model.t("launchAfter", rule.delaySeconds) + " • " + model.t(rule.visibilityMode.titleKey))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                if let state = model.launchStates[rule.id] {
                    LaunchStatusBadge(state: state)
                }
                Divider().frame(height: 26)
                Button {
                    edit()
                } label: {
                    Label(model.t("edit"), systemImage: "pencil")
                }
                .buttonStyle(.borderless)
                Button { showingRemoveConfirmation = true } label: {
                    Image(systemName: "trash")
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.red)
                .help(model.t("remove"))
                Toggle("", isOn: Binding(get: { rule.isEnabled }, set: { _ in toggle() }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
        .alert(model.t("removeConfirmTitle"), isPresented: $showingRemoveConfirmation) {
            Button(model.t("remove"), role: .destructive, action: remove)
            Button(model.t("cancel"), role: .cancel) {}
        } message: {
            Text(model.t("removeConfirmMessage", rule.appName))
        }
    }

}

struct LaunchStatusBadge: View {
    @EnvironmentObject private var model: MacPilotModel
    let state: LaunchRuntimeState

    @ViewBuilder
    var body: some View {
        switch state {
        case .pending(let deadline):
            TimelineView(.periodic(from: .now, by: 1)) { context in
                badge(model.t("launchIn", max(0, Int(ceil(deadline.timeIntervalSince(context.date))))), color: .blue)
            }
        case .launching:
            badge(model.t("launching"), color: .orange)
        case .launched:
            badge(model.t("launched"), color: .green)
        case .skippedAlreadyRunning:
            badge(model.t("alreadyRunning"), color: .secondary)
        case .cancelled:
            badge(model.t("launchCancelled"), color: .secondary)
        case .failed(let message):
            badge(model.t("launchFailed", message), color: .red)
        }
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .monospacedDigit()
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(color.opacity(0.12), in: Capsule())
    }
}

struct LaunchRuleEditor: View {
    @EnvironmentObject private var model: MacPilotModel
    @Environment(\.dismiss) private var dismiss
    private let original: LaunchRule?
    @State private var appName = ""
    @State private var bundleIdentifier = ""
    @State private var bundlePath = ""
    @State private var delaySeconds = 30
    @State private var visibilityMode: LaunchVisibilityMode = .hidden
    @State private var runningApps: [NSRunningApplication] = []
    @State private var needsAccessibilityRecovery = false

    init(rule: LaunchRule?) {
        original = rule
        _appName = State(initialValue: rule?.appName ?? "")
        _bundleIdentifier = State(initialValue: rule?.bundleIdentifier ?? "")
        _bundlePath = State(initialValue: rule?.bundlePath ?? "")
        _delaySeconds = State(initialValue: rule?.delaySeconds ?? 30)
        _visibilityMode = State(initialValue: rule?.visibilityMode ?? .hidden)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(original == nil ? model.t("addLaunchRule") : model.t("editLaunchRule")).font(.title2.bold())
            Text(model.t("launchRuleDetail")).foregroundStyle(.secondary)
            appPicker
            Divider()
            HStack {
                Text(model.t("delaySeconds"))
                Spacer()
                TextField(model.t("seconds"), value: $delaySeconds, format: .number)
                    .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 68)
                Stepper("", value: $delaySeconds, in: 0...86_400).labelsHidden()
                Text(model.t("seconds")).font(.caption).foregroundStyle(.secondary).frame(width: 44, alignment: .leading)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(model.t("launchVisibility")).font(.headline)
                Picker(model.t("launchVisibility"), selection: $visibilityMode) {
                    ForEach(LaunchVisibilityMode.allCases) { mode in
                        Text(model.t(mode.titleKey)).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }
            Text(model.t(visibilityMode.hintKey))
                .font(.caption)
                .foregroundStyle(.secondary)
            if visibilityMode.requiresAccessibility && needsAccessibilityRecovery {
                AccessibilityRecoveryView()
            }
            Spacer()
            HStack {
                Spacer()
                Button(model.t("cancel")) { dismiss() }
                Button(original == nil ? model.t("addLaunchApp") : model.t("save")) { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(bundleIdentifier.isEmpty || bundlePath.isEmpty)
            }
        }
        .padding(28).frame(width: 560, height: needsAccessibilityRecovery ? 590 : 500)
        .onAppear {
            refreshRunningApps()
            needsAccessibilityRecovery = visibilityMode.requiresAccessibility && !model.hasWindowControlAccess()
        }
        .onChange(of: delaySeconds) { _, value in delaySeconds = min(max(value, 0), 86_400) }
        .onChange(of: visibilityMode) { _, mode in
            needsAccessibilityRecovery = mode.requiresAccessibility && !model.requestWindowControlAccess(presentRecoveryGuidance: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if visibilityMode.requiresAccessibility { needsAccessibilityRecovery = !model.hasWindowControlAccess() }
        }
    }

    private var appPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(model.t("application")).font(.headline)
            HStack(spacing: 12) {
                AppIcon(path: bundlePath.isEmpty ? nil : bundlePath).frame(width: 46, height: 46)
                VStack(alignment: .leading, spacing: 3) {
                    Text(appName.isEmpty ? model.t("chooseApp") : appName).font(.body.weight(.medium)).lineLimit(1)
                    Text(bundleIdentifier.isEmpty ? model.t("selectedApp") : bundleIdentifier)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 12)
                Menu {
                    if runningApps.isEmpty {
                        Text(model.t("noRunningApps"))
                    } else {
                        Section(model.t("runningApps")) {
                            ForEach(runningApps, id: \.processIdentifier) { app in
                                Button(app.localizedName ?? app.bundleIdentifier ?? "Unknown") {
                                    selectRunningApp(app)
                                }
                            }
                        }
                    }
                    Divider()
                    Button(model.t("browseApplications"), action: browseForApp)
                } label: {
                    Label(appName.isEmpty ? model.t("chooseApp") : model.t("changeApp"), systemImage: "chevron.up.chevron.down")
                }
                .menuStyle(.borderlessButton)
            }
            .padding(12).background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
        }
    }

    private func refreshRunningApps() {
        var seenIdentifiers = Set<String>()
        runningApps = NSWorkspace.shared.runningApplications
            .filter { app in
                guard app.activationPolicy == .regular,
                      let identifier = app.bundleIdentifier,
                      identifier != Bundle.main.bundleIdentifier,
                      app.bundleURL != nil else { return false }
                return seenIdentifiers.insert(identifier).inserted
            }
            .sorted { ($0.localizedName ?? "").localizedCaseInsensitiveCompare($1.localizedName ?? "") == .orderedAscending }
    }

    private func selectRunningApp(_ app: NSRunningApplication) {
        guard let identifier = app.bundleIdentifier, let url = app.bundleURL else { return }
        appName = app.localizedName ?? identifier
        bundleIdentifier = identifier
        bundlePath = url.path
    }

    private func browseForApp() {
        let panel = NSOpenPanel()
        panel.title = model.t("chooseApp")
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.applicationBundle]
        guard panel.runModal() == .OK, let url = panel.url,
              let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier else { return }
        appName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? url.deletingPathExtension().lastPathComponent
        bundleIdentifier = identifier
        bundlePath = url.path
    }

    private func save() {
        let rule = LaunchRule(
            id: original?.id ?? UUID(),
            appName: appName,
            bundleIdentifier: bundleIdentifier,
            bundlePath: bundlePath,
            delaySeconds: delaySeconds,
            isEnabled: original?.isEnabled ?? true,
            visibilityMode: visibilityMode
        )
        if original == nil {
            if model.addLaunchRule(rule) { dismiss() }
        } else {
            model.updateLaunchRule(rule)
            dismiss()
        }
    }
}

struct ActionSetting: View {
    @EnvironmentObject private var model: MacPilotModel
    let title: String
    @Binding var enabled: Bool
    @Binding var minutes: Int
    var body: some View {
        HStack(spacing: 12) {
            Toggle(title, isOn: $enabled).toggleStyle(.checkbox)
            Spacer()
            HStack(spacing: 6) {
                TextField(model.t("minutes"), value: $minutes, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 56)
                Stepper("", value: $minutes, in: 1...720).labelsHidden()
                Text(minutes == 1 ? model.t("minute") : model.t("minutes"))
                    .font(.caption).foregroundStyle(.secondary).frame(width: 52, alignment: .leading)
            }
            .disabled(!enabled)
        }
        .onChange(of: minutes) { _, newValue in minutes = min(max(newValue, 1), 720) }
    }
}

private enum DeviceSortMode { case added, name, signal }

/// Circular RSSI gauge shared by the aggregate header and each bound-device
/// row, so the strength is read the same way everywhere.
private struct BLESignalGauge: View {
    let rssi: Int?
    var caption: String? = nil
    var diameter: CGFloat = 88
    var lineWidth: CGFloat = 10
    var valueFont: Font = .system(.title3, design: .rounded).bold()
    var includesUnitInValue = false

    private var progress: CGFloat {
        guard let rssi else { return 0 }
        return CGFloat(max(0, min(1, Double(rssi + 100) / 70)))
    }

    private var tint: Color {
        guard let rssi else { return .secondary.opacity(0.35) }
        return rssi >= -60 ? .green : (rssi >= -80 ? .yellow : .red)
    }

    private var valueText: String {
        guard let rssi else { return "—" }
        return includesUnitInValue ? "\(rssi)dBm" : "\(rssi)"
    }

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.15), lineWidth: lineWidth)
            Circle().trim(from: 0, to: progress)
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            VStack(spacing: 0) {
                Text(valueText).font(valueFont)
                if let caption {
                    Text(caption).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: diameter, height: diameter)
    }
}

struct BLEUnlockView: View {
    @EnvironmentObject private var model: MacPilotModel
    @ObservedObject var ble: BLEUnlockModel
    @State private var showPicker = false
    @State private var pickingSecondary = false
    @State private var showingPassword = false
    @State private var passwordEntry = ""
    @State private var showingMinRSSI = false
    @State private var minRSSIEntry = ""
    @State private var passwordMessage: String?
    @State private var resetFailureMessage: String?
    @State private var sortMode: DeviceSortMode = .added
    @State private var showingHistoryClearConfirmation = false
    @ObservedObject private var proximityProbe = ProximityBLEPeripheral.shared
    @State private var showsProximityLog = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                enableSection
                if ble.settings.isEnabled {
                    if ble.advertisementStreamStalled {
                        healthWarnings
                    }
                    deviceSection
                    thresholdSection
                    optionsSection
                    actionsSection
                }
                proximityGATTSection
                screenLockHistorySection
            }
            .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 30)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $showingPassword) { passwordSheet }
        .sheet(isPresented: $showingMinRSSI) { minRSSISheet }
        .alert("MacPilot", isPresented: Binding(get: { passwordMessage != nil }, set: { if !$0 { passwordMessage = nil } })) {
            Button("OK", role: .cancel) { passwordMessage = nil }
        } message: { Text(passwordMessage ?? "") }
        .alert(model.t("bleClearScreenLockHistoryTitle"), isPresented: $showingHistoryClearConfirmation) {
            Button(model.t("cancel"), role: .cancel) { }
            Button(model.t("bleClearScreenLockHistory"), role: .destructive) {
                ble.clearScreenLockHistory()
            }
        } message: {
            Text(model.t("bleClearScreenLockHistoryMessage"))
        }
        .onDisappear {
            if showPicker { showPicker = false; ble.stopScanning() }
            pickingSecondary = false
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text(model.t("bleUnlock")).font(.system(size: 30, weight: .bold))
                Text(model.t("bleUnlockSubtitle")).foregroundStyle(.secondary)
            }
            Spacer()
            signalGauge
        }
    }

    private var signalGauge: some View {
        BLESignalGauge(
            rssi: ble.lastRSSI,
            caption: proximityLabel,
            includesUnitInValue: true
        )
    }

    private var proximityLabel: String {
        if ble.suspendedForBackgroundSession {
            return ble.suspendedAtLoginWindow ? model.t("bleSuspendedLoginWindow") : model.t("bleBackgroundSession")
        }
        if !ble.bluetoothPoweredOn { return model.t("bleBluetoothOff") }
        if ble.lastRSSI == nil { return model.t("bleLost") }
        return ble.presence ? model.t("bleNear") : model.t("bleAway")
    }

    /// BLE 解锁的开关在首页；这里只显示当前运行状态与权限提示。
    private var enableSection: some View {
        SettingsCard {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.t("bleUnlock")).font(.headline)
                statusLine
            }
            if !model.hasWindowControlAccess() {
                accessibilityHint
            }
        }
    }

    @ViewBuilder private var healthWarnings: some View {
        if ble.advertisementStreamStalled {
            inlineWarning(
                icon: "antenna.radiowaves.left.and.right.slash",
                title: model.t("bleAdvertisementStalledTitle"),
                message: model.t("bleAdvertisementStalledMessage")
            )
        }
        if ble.advertisementStreamStalled && ble.otherInstanceCount > 0 {
            inlineWarning(
                icon: "person.2.fill",
                title: model.t("bleConflictingInstanceTitle"),
                message: model.t("bleConflictingInstanceCount", ble.otherInstanceCount)
            )
        }
    }

    private func inlineWarning(icon: String, title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon)
                .font(.subheadline).foregroundStyle(.orange)
            Text(message).font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.orange.opacity(0.35)))
    }

    @ViewBuilder private var accessibilityHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(model.t("bleAccessRequired", Bundle.main.bundleURL.path), systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline).foregroundStyle(.orange)
            HStack {
                Button(model.t("openAccessibilitySettings")) { model.openAccessibilitySettings() }
                Button(model.isResettingAccessibility ? model.t("resettingAccessibility") : model.t("resetAccessibility"), role: .destructive) {
                    Task {
                        resetFailureMessage = await model.resetAccessibility(presentFailureAlert: false)
                        guard resetFailureMessage == nil else { return }
                        model.terminateAfterSheetsClose()
                    }
                }
                .disabled(model.isResettingAccessibility)
            }
            if let resetFailureMessage {
                Text(resetFailureMessage).font(.caption).foregroundStyle(.red)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.orange.opacity(0.35)))
    }

    @ViewBuilder private var statusLine: some View {
        HStack(spacing: 6) {
            Circle().fill(statusColor).frame(width: 8, height: 8)
            Text(statusText).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var statusColor: Color {
        if ble.suspendedForBackgroundSession { return .orange }
        if !ble.bluetoothPoweredOn { return .orange }
        if ble.lastRSSI == nil { return .secondary }
        return ble.presence ? .green : .red
    }

    private var statusText: String {
        if ble.suspendedForBackgroundSession {
            return ble.suspendedAtLoginWindow ? model.t("bleSuspendedLoginWindow") : model.t("bleBackgroundSession")
        }
        if !ble.bluetoothPoweredOn { return model.t("bleBluetoothOff") }
        if ble.lastRSSI == nil { return ble.settings.monitoredDeviceUUID == nil ? model.t("bleNoDevice") : model.t("bleDeviceNotDetected") }
        return ble.presence ? model.t("bleNear") : model.t("bleAway")
    }

    private var deviceSection: some View {
        SettingsCard {
            sectionTitle(model.t("bleDevice"))
            Text(model.t("bleDeviceHint")).font(.subheadline).foregroundStyle(.secondary)
            if ble.settings.monitoredDeviceUUID != nil {
                configuredDeviceRow(
                    name: ble.settings.monitoredDeviceName,
                    uuid: ble.settings.monitoredDeviceUUID,
                    actionTitle: model.t("bleChangeDevice")
                ) {
                    openDevicePicker(forSecondary: false)
                }
                if let uuid = ble.settings.monitoredDeviceUUID {
                    BLEIdentityBindingView(ble: ble, deviceStore: model.remoteDeviceStore, primaryUUID: uuid)
                }
            }
            if !showPicker, ble.settings.monitoredDeviceUUID == nil {
                Button { openDevicePicker(forSecondary: false) } label: {
                    Label(model.t("bleSelectDevice"), systemImage: "viewfinder").frame(maxWidth: .infinity)
                }.buttonStyle(.bordered).controlSize(.large)
            }

            Divider()

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.t("bleSecondDevice")).font(.headline)
                    Text(model.t("bleSecondDeviceInfo")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if ble.settings.secondaryMonitoredDeviceUUID != nil {
                    Button(model.t("bleRemoveSecondDevice"), role: .destructive) {
                        ble.removeSecondaryDevice()
                    }
                }
            }

            if let uuid = ble.settings.secondaryMonitoredDeviceUUID {
                configuredDeviceRow(
                    name: ble.settings.secondaryMonitoredDeviceName,
                    uuid: uuid,
                    actionTitle: model.t("bleChangeDevice")
                ) {
                    openDevicePicker(forSecondary: true)
                }
                BLEIdentityBindingView(ble: ble, deviceStore: model.remoteDeviceStore, primaryUUID: uuid)
                relationPicker
            } else if !showPicker, ble.settings.monitoredDeviceUUID != nil {
                Button {
                    openDevicePicker(forSecondary: true)
                } label: {
                    Label(model.t("bleAddSecondDevice"), systemImage: "plus.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            if showPicker { deviceScanList }
        }
    }

    @ViewBuilder
    private func configuredDeviceRow(
        name: String?,
        uuid: String?,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        let rssi = configuredDeviceRSSI(for: uuid)
        HStack(spacing: 14) {
            BLESignalGauge(
                rssi: rssi,
                caption: rssi == nil ? nil : "dBm",
                diameter: 56,
                lineWidth: 7,
                valueFont: .system(size: 14, weight: .bold, design: .rounded)
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(name.flatMap { $0.isEmpty ? nil : $0 } ?? model.t("bleDevice"))
                    .font(.body.weight(.medium))
                if let uuid { Text(uuid).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            Button(actionTitle, action: action)
        }
    }

    private func configuredDeviceRSSI(for uuid: String?) -> Int? {
        guard let uuid, let deviceUUID = UUID(uuidString: uuid) else { return nil }
        return ble.deviceRSSI[deviceUUID]
    }

    private var relationPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.t("bleDeviceRelation")).font(.headline)
                Spacer()
                Picker(model.t("bleDeviceRelation"), selection: Binding(
                    get: { ble.settings.deviceRelation },
                    set: { ble.setDeviceRelation($0) }
                )) {
                    Text(model.t("bleRelationAny")).tag(BLEDevicePresenceRelation.any)
                    Text(model.t("bleRelationAll")).tag(BLEDevicePresenceRelation.all)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
            }
            Text(model.t("bleDeviceRelationInfo")).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func openDevicePicker(forSecondary: Bool) {
        pickingSecondary = forSecondary
        showPicker = true
        ble.startScanning()
    }

    private var deviceScanList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.t("bleScanning")).foregroundStyle(.secondary).font(.subheadline)
                Spacer()
                Button(model.t("cancel")) {
                    showPicker = false
                    pickingSecondary = false
                    ble.stopScanning()
                }
            }
            if !ble.devices.isEmpty {
                Picker(model.t("bleSortBy"), selection: $sortMode) {
                    Text(model.t("bleSortAdded")).tag(DeviceSortMode.added)
                    Text(model.t("bleSortName")).tag(DeviceSortMode.name)
                    Text(model.t("bleSortSignal")).tag(DeviceSortMode.signal)
                }
                .pickerStyle(.segmented).labelsHidden()
            }
            if ble.devices.isEmpty {
                Text(model.t("bleNoDevicesFound")).foregroundStyle(.secondary).font(.subheadline)
                    .frame(maxWidth: .infinity).padding(.vertical, 12)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(sortedDevices()) { device in deviceRow(device) }
                }
            }
        }
    }

    private func sortedDevices() -> [BLEUnlockDevice] {
        switch sortMode {
        case .added: return ble.devices
        case .name: return ble.devices.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        case .signal: return ble.devices.sorted { $0.rssi > $1.rssi }
        }
    }

    @ViewBuilder private func deviceRow(_ device: BLEUnlockDevice) -> some View {
        HStack(spacing: 12) {
            signalBars(device.rssi)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.displayName).font(.body).lineLimit(1)
                if let mac = device.prettifiedMAC { Text(mac).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            Text("\(device.rssi)dBm").font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            Button(model.t("bleSelectDevice")) {
                showPicker = false
                let selectingSecondary = pickingSecondary
                pickingSecondary = false
                if selectingSecondary {
                    ble.selectSecondaryDevice(device.uuid)
                } else {
                    ble.selectDevice(device.uuid)
                }
            }
                .buttonStyle(.borderedProminent).controlSize(.small)
                .disabled(selectingDeviceIsUnavailable(device.uuid))
        }
        .padding(10).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func selectingDeviceIsUnavailable(_ uuid: UUID) -> Bool {
        if pickingSecondary {
            return uuid.uuidString == ble.settings.monitoredDeviceUUID
        }
        return uuid.uuidString == ble.settings.secondaryMonitoredDeviceUUID
    }

    @ViewBuilder private func signalBars(_ rssi: Int) -> some View {
        let level = rssi >= -55 ? 4 : (rssi >= -65 ? 3 : (rssi >= -75 ? 2 : 1))
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { index in
                Capsule().fill(index <= level ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(width: 4, height: CGFloat(5 + index * 4))
            }
        }.frame(width: 24, height: 22)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.headline)
    }

    private var thresholdSection: some View {
        SettingsCard {
            sectionTitle(model.t("bleThresholds"))
            rssiRangeBar
            rssiPickerRow(model.t("bleUnlockRSSI"), selection: Binding(get: { ble.settings.unlockRSSI }, set: { ble.setUnlockRSSI($0) }), options: [BLEUnlockModel.unlockDisabled] + BLEUnlockModel.rssiOptions, info: model.t("bleUnlockRSSIInfo"))
            rssiPickerRow(model.t("bleLockRSSI"), selection: Binding(get: { ble.settings.lockRSSI }, set: { ble.setLockRSSI($0) }), options: BLEUnlockModel.rssiOptions + [BLEUnlockModel.lockDisabled], info: model.t("bleLockRSSIInfo"))
        }
    }

    private var rssiRangeBar: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let position: (Int) -> CGFloat = { rssi in width * max(0, min(1, CGFloat(rssi + 100) / 70)) }
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15)).frame(height: 12)
                if ble.settings.unlockRSSI != BLEUnlockModel.unlockDisabled {
                    Rectangle().fill(Color.green.opacity(0.5))
                        .frame(width: max(0, width - position(ble.settings.unlockRSSI)), height: 12)
                        .offset(x: position(ble.settings.unlockRSSI)).clipShape(Capsule())
                }
                if ble.settings.lockRSSI != BLEUnlockModel.lockDisabled {
                    Rectangle().fill(Color.red.opacity(0.5))
                        .frame(width: position(ble.settings.lockRSSI), height: 12).clipShape(Capsule())
                }
                if let rssi = ble.lastRSSI {
                    Rectangle().fill(Color.primary).frame(width: 2).offset(x: position(rssi) - 1)
                }
            }
        }.frame(height: 12)
    }

    private func rssiPickerRow(_ title: String, selection: Binding<Int>, options: [Int], info: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Picker(title, selection: selection) {
                    ForEach(options, id: \.self) { value in
                        Text(value == BLEUnlockModel.unlockDisabled || value == BLEUnlockModel.lockDisabled ? model.t("bleDisabled") : "\(value)dBm").tag(value)
                    }
                }.labelsHidden().pickerStyle(.menu).frame(width: 140).controlSize(.small)
            }
            Text(info).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var optionsSection: some View {
        SettingsCard {
            sectionTitle(model.t("bleTiming"))
            timingRow(model.t("bleLockDelay"), selection: Binding(get: { ble.settings.proximityTimeout }, set: { ble.setProximityTimeout($0) }), options: BLEUnlockModel.lockDelayOptions, info: model.t("bleLockDelayInfo"))
            timingRow(model.t("bleNoSignalTimeout"), selection: Binding(get: { ble.settings.signalTimeout }, set: { ble.setSignalTimeout($0) }), options: BLEUnlockModel.timeoutOptions, info: model.t("bleTimeoutInfo"))
        }
    }

    private func timingRow(_ title: String, selection: Binding<Int>, options: [Int], info: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Picker(title, selection: selection) {
                    ForEach(options, id: \.self) { value in Text(durationLabel(value)).tag(value) }
                }.labelsHidden().pickerStyle(.menu).frame(width: 140).controlSize(.small)
            }
            Text(info).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var actionsSection: some View {
        SettingsCard {
            sectionTitle(model.t("bleBehavior"))
            VStack(alignment: .leading, spacing: 12) {
                toggleRow(model.t("bleWakeOnProximity"), isOn: Binding(get: { ble.settings.wakeOnProximity }, set: { ble.setWakeOnProximity($0) }))
                toggleRow(model.t("bleWakeWithoutUnlocking"), isOn: Binding(get: { ble.settings.wakeWithoutUnlocking }, set: { ble.setWakeWithoutUnlocking($0) }))
                toggleRow(model.t("blePauseNowPlaying"), isOn: Binding(get: { ble.settings.pauseNowPlaying }, set: { ble.setPauseNowPlaying($0) }))
                toggleRow(model.t("bleUseScreensaver"), isOn: Binding(get: { ble.settings.useScreensaver }, set: { ble.setUseScreensaver($0) }))
                toggleRow(model.t("bleTurnOffScreen"), isOn: Binding(get: { ble.settings.turnOffScreen }, set: { ble.setTurnOffScreen($0) }))
                toggleRow(model.t("blePassiveMode"), isOn: Binding(get: { ble.settings.passiveMode }, set: { ble.setPassiveMode($0) }))
                Text(model.t("blePassiveModeInfo")).font(.caption).foregroundStyle(.secondary)
                Divider()
                toggleRow(model.t("bleReverseGATT"), isOn: Binding(get: { ble.settings.reverseGATTPresenceEnabled }, set: { ble.setReverseGATTPresenceEnabled($0) }))
                Text(model.t("bleReverseGATTInfo")).font(.caption).foregroundStyle(.secondary)
                if ble.settings.reverseGATTPresenceEnabled {
                    LabeledContent(model.t("bleReverseGATTStatus"), value: model.t(reverseGATTStatusKey))
                    LabeledContent(model.t("bleReverseGATTSource"), value: model.t(reverseGATTSourceKey))
                }
            }
            Divider()
            sectionTitle(model.t("bleSecurity"))
            HStack(spacing: 12) {
                Label(ble.hasPassword ? model.t("blePasswordSet") : model.t("bleNoPassword"), systemImage: ble.hasPassword ? "checkmark.seal.fill" : "key.fill")
                    .font(.subheadline).foregroundStyle(ble.hasPassword ? .green : .secondary)
                Button(model.t("bleSetPassword")) { showingPassword = true; passwordEntry = "" }
                Button(model.t("bleMinRSSI")) { showingMinRSSI = true; minRSSIEntry = String(ble.settings.thresholdRSSI) }
                Spacer()
                Button(model.t("bleLockNow")) { ble.lockNow() }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var reverseGATTStatusKey: String {
        guard ble.settings.reverseGATTPresenceEnabled else { return "bleReverseGATTStatusOff" }
        guard ble.settings.isEnabled,
              !ble.settings.identityRegistry.bindings.isEmpty else {
            return "bleReverseGATTStatusWaiting"
        }
        return ble.reverseLinkActive ? "bleReverseGATTStatusActive" : "bleReverseGATTStatusWaiting"
    }

    private var reverseGATTSourceKey: String {
        switch ble.lastRSSISource {
        case .legacy: return "bleReverseGATTSourceLegacy"
        case .reverse: return "bleReverseGATTSourceReverse"
        case .none: return "bleReverseGATTSourceNone"
        }
    }

    private var proximityGATTSection: some View {
        SettingsCard {
            sectionTitle(model.t("proximityGATTTitle"))
            Text(model.t("proximityGATTSubtitle"))
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Circle().fill(proximityStatusColor).frame(width: 8, height: 8)
                Text(proximityStatusText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                if proximityProbe.isRunning {
                    Button(model.t("proximityGATTStop")) { proximityProbe.stop() }
                } else {
                    Button(model.t("proximityGATTStart")) {
                        showsProximityLog = true
                        proximityProbe.start(macDeviceID: configuredMacDeviceID)
                    }
                    .macPilotProminentButtonStyle()
                }
            }

            LabeledContent(model.t("proximityGATTAdvertising"), value: model.t(proximityProbe.isAdvertising ? "proximityGATTYes" : "proximityGATTNo"))
            LabeledContent(model.t("proximityGATTSubscribers"), value: "\(proximityProbe.subscriberCount)")
            LabeledContent(model.t("proximityGATTReceivedBytes"), value: "\(proximityProbe.receivedBytes)")
            LabeledContent(model.t("proximityGATTSentBytes"), value: "\(proximityProbe.sentBytes)")
            LabeledContent(model.t("proximityGATTLastReceived"), value: proximityProbe.lastReceivedAt?.formatted(date: .omitted, time: .standard) ?? "—")
            Group {
                LabeledContent(model.t("proximityGATTServiceUUID"), value: ProximityGATTService.serviceUUID.uuidString)
                LabeledContent(model.t("proximityGATTEchoUUID"), value: ProximityGATTService.echoCharacteristicUUID.uuidString)
                LabeledContent(model.t("proximityGATTWriteUUID"), value: ProximityGATTService.responseCharacteristicUUID.uuidString)
            }
            .font(.caption.monospaced())
            .textSelection(.enabled)
            Button(model.t("proximityGATTClearLog")) { proximityProbe.clearLog() }

            if let lastEchoAt = proximityProbe.lastEchoAt {
                Text(model.t("proximityGATTLastEcho", lastEchoAt.formatted(date: .omitted, time: .standard)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            DisclosureGroup(isExpanded: $showsProximityLog) {
                if proximityProbe.logLines.isEmpty {
                    Text(model.t("proximityGATTNoEvents"))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(proximityProbe.logLines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 180)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                }
            } label: {
                Text(model.t("proximityGATTLog")).font(.subheadline.weight(.medium))
            }
        }
    }

    private var configuredMacDeviceID: UUID? {
        model.remoteDeviceStore.settings.deviceID.flatMap(UUID.init(uuidString:))
    }

    private var proximityStatusColor: Color {
        switch proximityProbe.status {
        case .idle: return .secondary
        case .starting: return .orange
        case .advertising: return .blue
        case .connected: return .green
        case .failed: return .red
        }
    }

    private var proximityStatusText: String {
        switch proximityProbe.status {
        case .idle: return model.t("proximityGATTStatusIdle")
        case .starting: return model.t("proximityGATTStatusStarting")
        case .advertising: return model.t("proximityGATTStatusAdvertising")
        case .connected: return model.t("proximityGATTStatusConnected")
        case .failed(let reason): return model.t("proximityGATTStatusFailed", reason)
        }
    }

    private var screenLockHistorySection: some View {
        SettingsCard {
            HStack(alignment: .firstTextBaseline) {
                Text(model.t("bleScreenLockHistory")).font(.headline)
                Spacer()
                if !ble.screenLockHistory.isEmpty {
                    Button(model.t("bleClearScreenLockHistory"), role: .destructive) {
                        showingHistoryClearConfirmation = true
                    }
                }
            }
            Text(model.t("bleScreenLockHistoryInfo"))
                .font(.caption)
                .foregroundStyle(.secondary)

            if ble.screenLockHistory.isEmpty {
                Text(model.t("bleScreenLockHistoryEmpty"))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            } else {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(ble.screenLockHistory) { entry in
                        screenLockHistoryRow(entry)
                    }
                }
            }
        }
    }

    private func screenLockHistoryRow(_ entry: ScreenLockHistoryEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: entry.isStillLocked ? "lock.fill" : "lock.open.fill")
                .foregroundStyle(entry.isStillLocked ? .orange : .secondary)
                .frame(width: 20)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text(model.t("bleScreenLockLockedAt", historyDateLabel(entry.lockedAt)))
                    .font(.subheadline.weight(.medium))
                Text(model.t("bleScreenLockLockSource", historySourceLabel(entry.lockSource)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let unlockedAt = entry.unlockedAt {
                    Text(model.t("bleScreenLockUnlockedAt", historyDateLabel(unlockedAt)))
                        .font(.subheadline)
                    if let unlockSource = entry.unlockSource {
                        Text(model.t("bleScreenLockUnlockSource", historySourceLabel(unlockSource)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let duration = entry.unlockDuration {
                        Text(model.t("bleScreenLockDuration", historyDurationLabel(duration)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(model.t("bleScreenLockStillLocked"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
    }

    private func historySourceLabel(_ source: ScreenLockHistorySource) -> String {
        switch source {
        case .automatic: return model.t("bleScreenLockAutomatic")
        case .manual: return model.t("bleScreenLockManual")
        case .remote: return model.t("bleScreenLockRemote")
        }
    }

    private func historyDateLabel(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().second().locale(model.language.locale))
    }

    private func historyDurationLabel(_ duration: TimeInterval) -> String {
        localizedDurationLabel(seconds: Int(duration.rounded()))
    }

    private func localizedDurationLabel(seconds: Int) -> String {
        let totalSeconds = max(0, seconds)
        if totalSeconds < 60 {
            return "\(totalSeconds) \(model.t("bleSeconds"))"
        }

        let totalMinutes = totalSeconds / 60
        if totalMinutes < 60 {
            return "\(totalMinutes) \(model.t(totalMinutes == 1 ? "minute" : "minutes"))"
        }

        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        let hourUnit = model.t(hours == 1 ? "bleHour" : "bleHours")
        guard minutes > 0 else { return "\(hours) \(hourUnit)" }
        let minuteUnit = model.t(minutes == 1 ? "minute" : "minutes")
        return "\(hours) \(hourUnit) \(minutes) \(minuteUnit)"
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn).toggleStyle(.switch).controlSize(.small)
    }

    private func durationLabel(_ seconds: Int) -> String {
        localizedDurationLabel(seconds: seconds)
    }

    private var passwordSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.t("bleEnterPassword")).font(.headline)
            Text(model.t("blePasswordInfo")).font(.subheadline).foregroundStyle(.secondary)
            SecureField(model.t("bleEnterPassword"), text: $passwordEntry)
            HStack {
                Spacer()
                Button(model.t("cancel")) { showingPassword = false }.keyboardShortcut(.cancelAction)
                Button(model.t("save")) {
                    if ble.storePassword(passwordEntry) { passwordMessage = model.t("blePasswordStored") }
                    else { passwordMessage = model.t("blePasswordFailed", "Keychain") }
                    showingPassword = false
                }.keyboardShortcut(.defaultAction).disabled(passwordEntry.isEmpty)
            }
        }.padding(20).frame(width: 360)
    }

    private var minRSSISheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.t("bleMinRSSI")).font(.headline)
            TextField(model.t("bleMinRSSI"), text: $minRSSIEntry)
            HStack {
                Spacer()
                Button(model.t("cancel")) { showingMinRSSI = false }.keyboardShortcut(.cancelAction)
                Button(model.t("save")) {
                    if let value = Int(minRSSIEntry) { ble.setThresholdRSSI(value) }
                    showingMinRSSI = false
                }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 360)
    }
}

/// 菜单栏「内存监控」子菜单：系统内存总览 + 占用前十的应用。
/// 菜单跟踪期间按短缓存采样，底部入口跳转到监控页。
struct MemoryMonitorMenuSection: View {
    @EnvironmentObject private var model: MacPilotModel
    @ObservedObject private var menuActivity = MonitorMenuActivity.shared
    let openMonitor: () -> Void

    // Warm rows before appearance callbacks, then refresh only while the
    // native menu is tracking. Hidden SwiftUI reevaluation reads the cache.
    var snapshot: (apps: [AppMemoryUsage], system: SystemMemorySnapshot?) {
        MemoryMonitorModel.menuSnapshot(allowsRefresh: menuActivity.isTracking)
    }

    var body: some View {
        let snapshot = snapshot
        Menu(model.t("memoryMonitor")) {
            if let system = snapshot.system {
                Section(model.t("memoryOverview")) {
                    overviewRow(model.t("physicalMemory"), system.physicalBytes)
                    overviewRow(model.t("usedMemory"), system.usedBytes)
                    overviewRow(model.t("appMemory"), system.appBytes)
                    overviewRow(model.t("wiredMemory"), system.wiredBytes)
                    overviewRow(model.t("compressedMemory"), system.compressedBytes)
                    overviewRow(model.t("cachedFiles"), system.cachedFilesBytes)
                    overviewRow(model.t("swapUsed"), system.swapUsedBytes)
                    Text("\(model.t("bootedAt")): \(system.bootDate.formatted(date: .abbreviated, time: .shortened))")
                    Text("\(model.t("uptime")): \(MemoryDurationFormatter.string(fromInterval: system.uptimeInterval))")
                    Text("\(model.t("memoryPressure")): \(model.t(system.pressure.labelKey))")
                }
            }
            Divider()
            Section(model.t("memoryTopApps")) {
                let topApps = snapshot.apps.prefix(10)
                if topApps.isEmpty {
                    Text(model.t("loadingProcesses"))
                } else {
                    ForEach(Array(topApps.enumerated()), id: \.offset) { index, app in
                        Text("\(index + 1). \(app.name) — \(MemoryByteFormatter.string(fromBytes: app.footprintBytes))")
                    }
                }
            }
            Divider()
            Button(model.t("memoryMonitorOpen")) { openMonitor() }
        }
    }

    private func overviewRow(_ label: String, _ bytes: UInt64) -> some View {
        Text("\(label): \(MemoryByteFormatter.string(fromBytes: bytes))")
    }
}

/// 菜单栏「CPU 监控」子菜单：系统 CPU 总览 + 占用前十的应用。
/// 菜单跟踪期间按短缓存采样，底部入口跳转到监控页。
struct CPUMonitorMenuSection: View {
    @EnvironmentObject private var model: MacPilotModel
    @ObservedObject private var menuActivity = MonitorMenuActivity.shared
    let openMonitor: () -> Void

    // Warm rows before appearance callbacks, then refresh only while the
    // native menu is tracking. Hidden SwiftUI reevaluation reads the cache.
    var snapshot: (apps: [AppCPUUsage], system: SystemCPUSnapshot?) {
        CPUMonitorModel.menuSnapshot(allowsRefresh: menuActivity.isTracking)
    }

    var body: some View {
        let snapshot = snapshot
        Menu(model.t("cpuMonitor")) {
            if let system = snapshot.system {
                Section(model.t("cpuOverview")) {
                    overviewRow(model.t("cpuTotalUsage"), system.totalPercent)
                    overviewRow(model.t("cpuUserUsage"), system.userPercent)
                    overviewRow(model.t("cpuSystemUsage"), system.systemPercent)
                    overviewRow(model.t("cpuNiceUsage"), system.nicePercent)
                    overviewRow(model.t("cpuIdleUsage"), system.idlePercent)
                    Text("\(model.t("cpuLogicalCores")): \(system.logicalCoreCount)")
                    loadRow(model.t("cpuLoadOne"), system.loadAverage, index: 0)
                    loadRow(model.t("cpuLoadFive"), system.loadAverage, index: 1)
                    loadRow(model.t("cpuLoadFifteen"), system.loadAverage, index: 2)
                }
            }
            Divider()
            Section(model.t("cpuTopApps")) {
                let topApps = snapshot.apps.prefix(10)
                if topApps.isEmpty {
                    Text(model.t("cpuWaitingForSample"))
                } else {
                    ForEach(Array(topApps.enumerated()), id: \.offset) { index, app in
                        Text("\(index + 1). \(app.name) — \(CPUPercentFormatter.string(from: app.cpuPercent))")
                    }
                }
            }
            Divider()
            Button(model.t("cpuMonitorOpen")) { openMonitor() }
        }
    }

    private func overviewRow(_ label: String, _ percent: Double) -> some View {
        Text("\(label): \(CPUPercentFormatter.string(from: percent))")
    }

    private func loadRow(_ label: String, _ values: [Double], index: Int) -> some View {
        let value = values.indices.contains(index) ? String(format: "%.2f", values[index]) : "-"
        return Text("\(label): \(value)")
    }
}

struct MenuBarView: View {
    @EnvironmentObject private var model: MacPilotModel
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var awake: AwakeSessionManager
    @ObservedObject var pictureInPicture: PictureInPictureModel
    @ObservedObject var screenRecording: ScreenRecordingModel
    @ObservedObject var inputSources: InputSourceModel
    @ObservedObject var windowSwitcher: WindowSwitcherModel
    @ObservedObject var smoothScrolling: SmoothScrollModel
    @ObservedObject var clipboard: ClipboardModel
    @ObservedObject var localPorts: LocalPortsModel
    private let menuContext: MenuBarDisplayController?
    private let showMainWindowAction: (@MainActor () -> Void)?
    /// The full menu, or only the status-item icon label. The native status
    /// item keeps this view merely for `MenuBarIconView`'s icon; the popup is
    /// the fixed `MenuBarMenuSession` snapshot. Rendering the command list here
    /// would leave the entire menu built and published in every framework
    /// update tick, which is what made opening and hovering the menu lag.
    private let isMenuContent: Bool

    /// Whether this instance carries the full command tree (the popup) or only
    /// the status icon. Exposed so a test can pin the split.
    var showsMenuContent: Bool { isMenuContent }

    init(
        awake: AwakeSessionManager = AwakeSessionManager(),
        pictureInPicture: PictureInPictureModel,
        screenRecording: ScreenRecordingModel,
        inputSources: InputSourceModel = InputSourceModel(),
        windowSwitcher: WindowSwitcherModel = WindowSwitcherModel(),
        smoothScrolling: SmoothScrollModel = SmoothScrollModel(),
        clipboard: ClipboardModel = ClipboardModel(),
        localPorts: LocalPortsModel,
        menuContext: MenuBarDisplayController? = nil,
        showMainWindow: (@MainActor () -> Void)? = nil,
        isMenuContent: Bool = true
    ) {
        self._awake = ObservedObject(wrappedValue: awake)
        self._pictureInPicture = ObservedObject(wrappedValue: pictureInPicture)
        self._screenRecording = ObservedObject(wrappedValue: screenRecording)
        self._inputSources = ObservedObject(wrappedValue: inputSources)
        self._windowSwitcher = ObservedObject(wrappedValue: windowSwitcher)
        self._smoothScrolling = ObservedObject(wrappedValue: smoothScrolling)
        self._clipboard = ObservedObject(wrappedValue: clipboard)
        self._localPorts = ObservedObject(wrappedValue: localPorts)
        self.menuContext = menuContext
        self.showMainWindowAction = showMainWindow
        self.isMenuContent = isMenuContent
    }

    static func mainMenu(model: MacPilotModel, context: MenuBarDisplayController,
                         showMainWindow: (@MainActor () -> Void)? = nil) -> MenuBarView {
        MenuBarView(awake: model.awake, pictureInPicture: model.pictureInPicture,
                    screenRecording: model.screenRecording, inputSources: model.inputSources,
                    windowSwitcher: model.windowSwitcher, smoothScrolling: model.smoothScrolling,
                    clipboard: model.clipboard, localPorts: model.localPorts,
                    menuContext: context, showMainWindow: showMainWindow)
    }

    /// The status-item label needs only the icon. Keep the heavyweight command
    /// tree out of this view; the popup reads the `MenuBarMenuSession` snapshot.
    static func iconLabel(model: MacPilotModel, context: MenuBarDisplayController) -> MenuBarView {
        MenuBarView(awake: model.awake, pictureInPicture: model.pictureInPicture,
                    screenRecording: model.screenRecording, inputSources: model.inputSources,
                    windowSwitcher: model.windowSwitcher, smoothScrolling: model.smoothScrolling,
                    clipboard: model.clipboard, localPorts: model.localPorts,
                    menuContext: context, showMainWindow: nil, isMenuContent: false)
    }

    var body: some View {
        // The native (macOS 14.4+) status button lives in the controller and
        // pops the fixed `MenuBarMenuSession` snapshot; its SwiftUI label only
        // needs the icon, never the command tree. On the fallback path the
        // `MenuBarExtra` menu owns the click and reads this same command tree.
        if isMenuContent {
            menuContent
        } else {
            MenuBarIconView(awake: awake, needsAttention: !model.homeAttentionIssues.isEmpty)
        }
    }

    @ViewBuilder
    private var menuContent: some View {
        // 保留各功能的即时操作，但只展示首页已启用的功能。
        if model.isFeatureEnabled(.awake) && awake.settings.isEnabled {
            Divider()
            AwakeMenuView(awake: awake, triggerEngine: model.awakeTriggers, profiles: model.awakeProfiles) {
                model.requestSection(.awake)
                showMainWindow()
            }
        }
        if model.isFeatureEnabled(.ble) && model.ble.settings.isEnabled {
            Divider()
            Button(model.t("bleLockNow")) { model.ble.lockNow() }
        }
        if model.isFeatureEnabled(.inputSources) && inputSources.settings.isEnabled {
            Divider()
            Button(model.t("inputSourcesCycleNow")) { inputSources.cycleInputSource() }
                .disabled(inputSources.availableSources.count < 2)
        }
        if model.isFeatureEnabled(.windowSwitcher) && windowSwitcher.settings.isEnabled {
            Divider()
            let shortcutBlocked = windowSwitcher.isShortcutBlockedBySecureInput
            if shortcutBlocked {
                Text(model.t("windowSwitcherSecureInputTitle"))
            }
            if shortcutBlocked || !windowSwitcher.shortcutRegistration.conflicts.isEmpty {
                Button(model.t("windowSwitcherReclaimShortcut")) {
                    deferCaptureAction { windowSwitcher.reclaimShortcut() }
                    model.requestSection(.windowSwitcher)
                    showMainWindow()
                }
            }
            Button(model.t(shortcutBlocked ? "windowSwitcherMouseSwitch" : "windowSwitcherTestNow")) {
                deferCaptureAction { windowSwitcher.showSwitcherNow() }
            }
            .disabled(!windowSwitcher.hasAccessibilityPermission)
        }
        if model.isFeatureEnabled(.clipboard) && clipboard.settings.isEnabled {
            Divider()
            Button(model.t("clipboardOpenNow")) { deferCaptureAction { clipboard.openPanel() } }
        }
        if let menuContext {
            DisplayControlMenuSection(
                control: model.displayControl,
                context: menuContext,
                isFeatureEnabled: model.isFeatureEnabled(.displayControl)
            )
        }
        if model.isFeatureEnabled(.quickSearch) && model.quickSearch.settings.isEnabled {
            Divider()
            Button(model.t("quickSearchOpenNow")) { model.quickSearch.openPanel() }
        }
        if model.isFeatureEnabled(.imageViewer) {
            Divider()
            Menu(model.t("imageViewer")) {
                Button(model.t("viewerOpenImage")) { deferCaptureAction { model.imageViewer.runtime?.chooseFiles() } }
                Button(model.t("viewerOpenFolder")) { deferCaptureAction { model.imageViewer.runtime?.chooseFolder() } }
                Button(model.t("viewerOpenBatch")) { deferCaptureAction { model.imageViewer.runtime?.chooseFiles(multiple: true) } }
            }
        }
        if model.isFeatureEnabled(.capture) && model.screenCapture.settings.screenshotEnabled {
            Divider()
            Button(model.t("scSmartCaptureNow")) {
                deferCaptureAction { model.screenCapture.startSmartCapture() }
            }
        }
        if model.isFeatureEnabled(.pictureInPicture) && pictureInPicture.settings.isEnabled {
            Divider()
            Button(model.t("pipCaptureFocused")) { pictureInPicture.captureFocusedWindowNow() }
        }
        if model.isFeatureEnabled(.screenRecording) && screenRecording.settings.isEnabled {
            Divider()
            if screenRecording.state == .stopping {
                Text(model.t("scRecordingStopping"))
            } else if screenRecording.isPending || screenRecording.isDeviceRecording {
                Button(model.t(screenRecording.isDeviceRecording ? "scRecordingStop" : "recCancelStart")) { screenRecording.stop() }
            } else if screenRecording.state == .recording || screenRecording.state == .paused {
                if screenRecording.state == .recording {
                    Button(model.t("scRecordingPause")) { screenRecording.pause() }
                } else {
                    Button(model.t("scRecordingResume")) { screenRecording.resume() }
                }
                Button(model.t("scRecordingStop")) { screenRecording.stop() }
                Button(model.t("recDiscard")) { deferCaptureAction { screenRecording.confirmDiscard() } }
            } else {
                Menu(model.t("scRecordingStart")) {
                    ForEach(ScreenRecordingCaptureMode.allCases) { mode in
                        Button {
                            deferCaptureAction {
                                model.screenRecording.start(captureMode: mode)
                            }
                        } label: {
                            if mode == screenRecording.settings.captureMode {
                                Label(model.t(mode.titleKey), systemImage: "checkmark")
                            } else {
                                Text(model.t(mode.titleKey))
                            }
                        }
                    }
                }
                .disabled(screenRecording.isBusy)
            }
        }
        if model.isFeatureEnabled(.memoryMonitor) {
            Divider()
            MemoryMonitorMenuSection {
                model.requestSection(.memoryMonitor)
                showMainWindow()
            }
        }
        if model.isFeatureEnabled(.cpuMonitor) {
            Divider()
            CPUMonitorMenuSection {
                model.requestSection(.cpuMonitor)
                showMainWindow()
            }
        }
        if model.isFeatureEnabled(.localPorts) {
            Divider()
            LocalPortsMenuSection(ports: model.localPorts) {
                model.requestSection(.localPorts)
                showMainWindow()
            }
        }
        Divider()
        Button(model.t("turnOffScreenNow")) {
            // Let the menu finish its tracking loop before blanking the
            // display; otherwise the click's own input brings the backlight
            // straight back.
            deferCaptureAction { DisplayPower.turnOffScreen() }
        }
        Divider()
        UpdateMenuItems(updater: model.updater) {
            model.requestSection(.settings)
            showMainWindow()
        }
        Button(model.t("settings")) {
            AppTermination.menuAction("settings")
            model.requestSection(.settings)
            showMainWindow()
        }
        Button(model.t("quitApp")) {
            AppTermination.menuAction("quitApp")
            AppTermination.request(.statusMenu)
        }
    }

    /// NSMenu remains in its tracking loop while a menu item action runs. Let
    /// it close before creating a screen-level overlay such as the clipboard
    /// panel or smart-capture selection UI.
    private func deferCaptureAction(_ action: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async(execute: action)
    }

    private func showMainWindow() {
        if let showMainWindowAction { showMainWindowAction(); return }
        // Load before raising: the window may exist holding nothing, and
        // presenting it empty for a frame looks like a broken settings page.
        model.loadMainWindowContent()
        if let window = model.mainWindow {
            present(window)
            return
        }

        openWindow(id: "main")
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
            if let window = model.mainWindow { present(window) }
        }
    }

    private func present(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }
}

private struct UpdateMenuItems: View {
    @EnvironmentObject private var model: MacPilotModel
    @ObservedObject var updater: SoftwareUpdater
    let showSettings: () -> Void

    var body: some View {
        if let release = updater.state.availableRelease {
            Button(model.t("updateAvailable", release.version.description), action: showSettings)
        } else if let activity = updater.state.activity {
            Text(model.t(activity.rawValue))
        } else {
            Button(model.t("checkForUpdates")) {
                showSettings()
                Task { await updater.checkForUpdates() }
            }
        }
    }

}

struct SettingsView: View {
    @EnvironmentObject private var model: MacPilotModel
    @State private var quitterImportPreview: QuitterImportPreview?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.t("settings")).font(.system(size: 30, weight: .bold))
                    Text(model.t("manageRules")).foregroundStyle(.secondary)
                    Text(model.t(AppChannel.installed() == .stable ? "installedStableChannel" : "installedBetaChannel"))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(AppVersionInfo.current().localizedDescription(language: model.language))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
                SettingsCard {
                    Toggle(model.t("startAtLogin"), isOn: Binding(
                        get: { model.launchesAtLogin },
                        set: { model.setLaunchAtLogin($0) }
                    ))
                    .toggleStyle(.switch)
                    Text(model.t("startAtLoginHint")).font(.subheadline).foregroundStyle(.secondary)
                    if model.loginItemNeedsApproval {
                        Text(model.t("loginItemNeedsApproval"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                SettingsCard {
                    SoftwareUpdateSettingsView(updater: model.updater, language: model.language)
                }
                SettingsCard {
                    Text(model.t("githubProject")).font(.headline)
                    Text(model.t("githubProjectDescription"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Link(destination: AppIdentity.githubURL) {
                        Label(
                            model.t("githubProjectLink", AppIdentity.githubRepository),
                            systemImage: "chevron.left.forwardslash.chevron.right"
                        )
                    }
                }
                SettingsCard {
                    Text(model.t("language")).font(.headline)
                    Text(model.t("languageDescription")).font(.subheadline).foregroundStyle(.secondary)
                    Picker(model.t("language"), selection: $model.language) {
                        Text(model.t("systemLanguage")).tag(AppLanguage.system)
                        Text(model.t("english")).tag(AppLanguage.english)
                        Text(model.t("simplifiedChinese")).tag(AppLanguage.simplifiedChinese)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(width: 220, alignment: .leading)
                }
                SettingsCard {
                    Text(model.t("appPresence")).font(.headline)
                    Text(model.t("appPresenceHint")).font(.subheadline).foregroundStyle(.secondary)
                    // The switch that would remove the last way back into the
                    // app is disabled rather than silently rejected.
                    Toggle(model.t("showDockIcon"), isOn: Binding(
                        get: { model.appPresence.showsDockIcon },
                        set: { model.setShowsDockIcon($0) }
                    ))
                    .toggleStyle(.switch)
                    .disabled(!model.appPresence.showsMenuBarIcon)
                    Toggle(model.t("showMenuBarIcon"), isOn: Binding(
                        get: { model.appPresence.showsMenuBarIcon },
                        set: { model.setShowsMenuBarIcon($0) }
                    ))
                    .toggleStyle(.switch)
                    .disabled(!model.appPresence.showsDockIcon)
                    Text(model.t("appPresenceOneRequiredHint"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                SettingsCard {
                    Text(model.t("configFile")).font(.headline)
                    Text(model.t("configDescription")).font(.subheadline).foregroundStyle(.secondary)
                    Text(model.configurationFilePath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Button(model.t("revealInFinder")) { model.revealConfigurationFile() }
                }
                SettingsCard {
                    Text(model.t("importQuitter")).font(.headline)
                    Text(model.t("importQuitterDescription")).font(.subheadline).foregroundStyle(.secondary)
                    Button(model.t("importQuitter")) { quitterImportPreview = model.prepareQuitterImportFromDefaultLocation() }
                }
            }
            .padding(.horizontal, 36).padding(.top, 34).padding(.bottom, 30)
        }
        .alert(model.t("importQuitterConfirmTitle"), isPresented: Binding(get: { quitterImportPreview != nil }, set: { if !$0 { quitterImportPreview = nil } })) {
            Button(model.t("cancel"), role: .cancel) { quitterImportPreview = nil }
            Button(model.t("import")) {
                if let preview = quitterImportPreview { model.importQuitterConfiguration(preview) }
                quitterImportPreview = nil
            }
        } message: {
            if let preview = quitterImportPreview {
                Text(model.t("importQuitterConfirmMessage", preview.rules.count, preview.skippedCount))
            }
        }
    }

}

private struct SoftwareUpdateSettingsView: View {
    @EnvironmentObject private var model: MacPilotModel
    @ObservedObject var updater: SoftwareUpdater
    let language: AppLanguage
    @State private var confirmsBeta = false
    @State private var showsVersionManager = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(t("softwareUpdate")).font(.headline)
            Text(t("updateDescription")).font(.subheadline).foregroundStyle(.secondary)
            Text(t("currentVersion", updater.currentVersion)).font(.caption).foregroundStyle(.tertiary)

            Text(t(AppChannel.installed() == .stable ? "installedStableChannel" : "installedBetaChannel"))
                .font(.caption).foregroundStyle(.secondary)
            Picker(t("updateChannel"), selection: Binding(
                get: { model.updateChannel },
                set: { channel in
                    if channel == .beta && model.updateChannel != .beta { confirmsBeta = true }
                    else { model.updateChannel = channel }
                }
            )) {
                ForEach(AppChannel.allCases, id: \.self) { channel in
                    Text(t(channel.titleKey)).tag(channel)
                }
            }
            .pickerStyle(.radioGroup)
            .disabled(updater.state.activity == .downloading || updater.state.activity == .installing)
            Text(t(model.updateChannel.descriptionKey)).font(.caption).foregroundStyle(.secondary)

            Toggle(t("automaticUpdateChecks"), isOn: $model.automaticUpdateChecks)
                .toggleStyle(.switch)
            Text(t("automaticUpdateChecksHint"))
                .font(.caption)
                .foregroundStyle(.secondary)

            // 「检查更新…」由下方状态区分支渲染，这里只放版本管理入口，
            // 避免出现两个检查更新按钮。
            Button(t("versionManagerOpen")) {
                showsVersionManager = true
            }
            .disabled(model.isVersionSwitching)
            if model.isVersionSwitching {
                Text(t("versionManagerPhaseReplacing"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch updater.state {
            case .idle:
                checkButton
            case .checking:
                progress(t("checkingForUpdates"))
            case .upToDate:
                Label(t("upToDate"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                checkButton
            case .available(let release):
                Label(t("updateAvailable", release.version.description), systemImage: "arrow.down.circle.fill")
                    .foregroundStyle(.tint)
                if !release.releaseNotes.isEmpty {
                    Text(t("releaseNotes")).font(.subheadline.weight(.semibold))
                    Text(release.releaseNotes)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Text(t("updateWillRestart")).font(.caption).foregroundStyle(.secondary)
                Button(t("downloadAndInstall")) {
                    Task { await updater.downloadAndInstall() }
                }
                .macPilotProminentButtonStyle()
            case .downloading:
                progress(t("downloadingUpdate"))
            case .installing:
                progress(t("preparingUpdate"))
            case .failed(let failure):
                Label(t("updateFailed", localized(failure)), systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                checkButton
            }
        }
        .alert(t("switchBetaTitle"), isPresented: $confirmsBeta) {
            Button(t("cancel"), role: .cancel) {}
            Button(t("switchChannel")) { model.updateChannel = .beta }
        } message: {
            Text(t("switchBetaBody"))
        }
        .sheet(isPresented: $showsVersionManager) {
            VersionManagerSheet(versionManager: model.versionManager)
        }
    }

    private var checkButton: some View {
        Button(t("checkForUpdates")) { Task { await updater.checkForUpdates() } }
            .disabled(updater.state.isBusy)
    }

    private func progress(_ message: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(message).foregroundStyle(.secondary)
        }
    }

    private func t(_ key: String, _ arguments: CVarArg...) -> String {
        AppText.value(key, language: language, arguments: arguments)
    }

    private func localized(_ failure: SoftwareUpdateFailure) -> String {
        if let detail = failure.detail { return t(failure.message.rawValue, detail) }
        return t(failure.message.rawValue)
    }
}
