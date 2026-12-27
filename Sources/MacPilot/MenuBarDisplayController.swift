import AppKit
import Combine
import MacPilotDisplayControlCore

@MainActor
protocol MenuBarStatusItem: AnyObject {
    var autosaveName: NSStatusItem.AutosaveName! { get set }
    var isVisible: Bool { get set }
    var button: NSStatusBarButton? { get }
    /// The item's own menu. AppKit draws a status-item menu where the menu bar
    /// puts it; a manual `NSMenu.popUp` cannot reproduce that (it lands above
    /// the bar), so the item must own a real menu.
    var menu: NSMenu? { get set }
}

extension NSStatusItem: MenuBarStatusItem {}

struct MenuBarDisplay: Equatable, Sendable {
    let uuid: String
    let frame: CGRect
}

/// Owns reattachment after WindowServer changes the set of menu-bar replicas.
/// Screen reads and menu construction are injectable; tests never create a
/// status item or change the user's display configuration.
@MainActor
final class MenuBarDisplayController: NSObject, NSMenuDelegate, ObservableObject {
    @Published var isInserted = true
    @Published private(set) var targetUUID: String?
    /// Whether the user wants the menu-bar icon at all. Reattachment and
    /// self-healing respect it: a hidden icon must stay hidden across display
    /// topology changes and missed launch notifications.
    @Published private(set) var isEnabled = true
    private let center: NotificationCenter
    private let screens: @MainActor () -> [MenuBarDisplay]
    private let pointer: @MainActor () -> CGPoint
    private let menuFactory: (@MainActor (MenuBarDisplayController) -> NSMenu)?
    private let iconSource: @MainActor (MenuBarCoffeeTelemetry) -> MenuBarCoffeeIcon
    private let debounce: Duration
    private let insertionDelay: Duration
    private let pauseAfterRemoval: @MainActor () async -> Void
    private var topology: [MenuBarDisplay]
    private var trackingMenus = Set<ObjectIdentifier>()
    private var needsReinsert = false
    private var reinserting = false
    private var revision = 0
    private var reinsertTask: Task<Void, Never>?
    private var watchdogTask: Task<Void, Never>?
    private var subscriptions: MenuBarDisplaySubscriptions?
    private var iconSubscriptions = Set<AnyCancellable>()
    private var statusItem: (any MenuBarStatusItem)?
    private let makeStatusItem: @MainActor () -> any MenuBarStatusItem
    private let removeItem: @MainActor (any MenuBarStatusItem) -> Void
    /// Runs a block on a later main-queue turn. Injectable so tests can drain
    /// the post-close session drop themselves.
    private let scheduleDeferred: @MainActor (@escaping @MainActor () -> Void) -> Void
    private var lastIcon: MenuBarCoffeeIcon?
    private var telemetry = MenuBarCoffeeTelemetry.unknown
    private var sampling: AnyCancellable?
    /// The menu the status item owns. AppKit positions, highlights and tracks it
    /// exactly like a system status menu; the controller only supplies content.
    private var ownedMenu: NSMenu?
    /// Retains the relay targets of the tree that is on screen, so an action
    /// still resolves while the menu is closing. Released with the popup, along
    /// with the hosting source it was copied from.
    private var menuSession: MenuBarMenuSession?
    private var isOwnedMenuOpen = false
    var usesNativeMenu: Bool { menuFactory != nil }

    init(
        notificationCenter: NotificationCenter = .default,
        screens: @escaping @MainActor () -> [MenuBarDisplay] = MenuBarDisplayController.liveScreens,
        pointer: @escaping @MainActor () -> CGPoint = { NSEvent.mouseLocation },
        debounce: Duration = .milliseconds(300),
        insertionDelay: Duration = .milliseconds(80),
        pauseAfterRemoval: @escaping @MainActor () async -> Void = {},
        menuFactory: (@MainActor (MenuBarDisplayController) -> NSMenu)? = nil,
        iconSource: @escaping @MainActor (MenuBarCoffeeTelemetry) -> MenuBarCoffeeIcon = {
            .cup(awake: false, telemetry: $0)
        },
        makeStatusItem: @escaping @MainActor () -> any MenuBarStatusItem = {
            NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        },
        removeItem: @escaping @MainActor (any MenuBarStatusItem) -> Void = { item in
            if let item = item as? NSStatusItem { NSStatusBar.system.removeStatusItem(item) }
        },
        scheduleDeferred: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = { work in
            DispatchQueue.main.async(execute: work)
        }
    ) {
        center = notificationCenter
        self.screens = screens
        self.pointer = pointer
        self.debounce = debounce
        self.insertionDelay = insertionDelay
        self.pauseAfterRemoval = pauseAfterRemoval
        self.menuFactory = menuFactory
        self.iconSource = iconSource
        self.makeStatusItem = makeStatusItem
        self.removeItem = removeItem
        self.scheduleDeferred = scheduleDeferred
        topology = screens().sorted { $0.uuid < $1.uuid }
        super.init()
        var tokens: [NSObjectProtocol] = []
        for name in [NSApplication.didChangeScreenParametersNotification,
                     NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification,
                     NSApplication.didFinishLaunchingNotification] {
            tokens.append(notificationCenter.addObserver(forName: name, object: nil, queue: .main) { [weak self] event in
                let name = event.name
                let menuID = (event.object as? NSMenu).map(ObjectIdentifier.init)
                MainActor.assumeIsolated { self?.receive(name: name, menuID: menuID) }
            })
        }
        subscriptions = MenuBarDisplaySubscriptions(center: notificationCenter, tokens: tokens)
        if NSApp?.isRunning == true { installStatusItem() }
    }

    func observeIconChanges(_ publisher: AnyPublisher<Void, Never>) {
        publisher.sink { @Sendable [weak self] _ in
            // objectWillChange fires before the new state is stored.
            Task { @MainActor [weak self] in self?.updateIcon() }
        }.store(in: &iconSubscriptions)
    }

    /// Hides or shows the status item on the user's request.
    ///
    /// Disabling cancels any queued reattachment first: otherwise the
    /// reinstall that a topology change had already scheduled would bring the
    /// icon straight back.
    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        revision += 1
        reinsertTask?.cancel()
        reinsertTask = nil
        needsReinsert = false
        reinserting = false
        isInserted = enabled
        if enabled {
            installStatusItem()
        } else {
            removeStatusItem()
        }
    }

    func stop() {
        stopWatchdog()
        revision += 1
        reinsertTask?.cancel()
        reinsertTask = nil
        subscriptions = nil
        iconSubscriptions.removeAll()
        if reinserting { finishInsertion() }
        sampling = nil
        needsReinsert = false
        targetUUID = nil
    }

    /// An interrupted reattachment or a lost menu/image can go unnoticed
    /// while both the process and the status item are still registered.
    func startWatchdog(interval: Duration = .seconds(60)) {
        watchdogTask?.cancel()
        watchdogTask = Task { @MainActor [weak self, interval] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                guard let self else { return }
                self.selfHeal()
            }
        }
    }

    func stopWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
    }

    /// Never replace a tracking menu or undo a system visibility choice.
    func selfHeal() {
        guard isEnabled, trackingMenus.isEmpty, !isOwnedMenuOpen else { return }
        if let item = statusItem {
            guard item.isVisible else { return }
            if let ownedMenu, item.menu !== ownedMenu {
                item.menu = ownedMenu
                DiagnosticLog.write("MenuBar", "Reattached missing status menu", level: .warning)
            }
            if let button = item.button, button.image == nil {
                lastIcon = nil
                applyIcon(iconSource(telemetry))
                DiagnosticLog.write("MenuBar", "Restored missing status icon", level: .warning)
            }
            return
        }
        guard reinserting, statusItem == nil else { return }
        reinserting = false
        isInserted = true
        needsReinsert = false
        installStatusItem()
        DiagnosticLog.write("MenuBar", "Recovered an interrupted status item reattachment", level: .warning)
    }

    private func receive(name: Notification.Name, menuID: ObjectIdentifier?) {
        ensureInstalled()
        switch name {
        case NSApplication.didChangeScreenParametersNotification:
            let next = screens().sorted { $0.uuid < $1.uuid }
            guard next != topology else { return }
            topology = next
            targetUUID = nil
            needsReinsert = true
            scheduleReinsert()
        case NSMenu.didBeginTrackingNotification:
            guard let menuID else { return }
            // The native popup captures its screen before materializing rows.
            // Only the legacy MenuBarExtra needs the tracking notification.
            if trackingMenus.isEmpty, !usesNativeMenu { captureTarget() }
            trackingMenus.insert(menuID)
        case NSMenu.didEndTrackingNotification:
            guard let menuID else { return }
            trackingMenus.remove(menuID)
            if trackingMenus.isEmpty, needsReinsert { scheduleReinsert() }
        case NSApplication.didFinishLaunchingNotification:
            installStatusItem()
        default: break
        }
    }

    /// Self-heals every path that could leave the icon uninstalled: a launch
    /// notification missed, or a cancelled reattachment that never got to
    /// reinstall. Reattachment itself is guarded by `reinserting`.
    private func ensureInstalled() {
        guard isEnabled, menuFactory != nil, !reinserting, statusItem == nil else { return }
        installStatusItem()
    }

    private func captureTarget() {
        let point = pointer()
        let target = screens().first(where: { $0.frame.contains(point) })?.uuid
        if target != targetUUID { targetUUID = target }
    }

    private func scheduleReinsert() {
        revision += 1
        let token = revision
        reinsertTask?.cancel()
        // A cancelled task may have already taken the item out of the menu
        // bar and stopped before reinstalling it. Restoring synchronously —
        // before the new pass sleeps — keeps the icon on screen for the whole
        // window, and clears the guard the abandoned task left behind.
        if reinserting { finishInsertion() }
        guard isEnabled else { return }
        guard trackingMenus.isEmpty else {
            needsReinsert = true
            return
        }
        reinsertTask = Task { @MainActor [weak self, debounce] in
            do { try await Task.sleep(for: debounce) } catch { return }
            guard let self, self.revision == token, self.trackingMenus.isEmpty,
                  !self.screens().isEmpty else { return }
            self.reinserting = true
            self.isInserted = false
            self.removeStatusItem()
            await self.pauseAfterRemoval()
            // The item is out of the menu bar from here on. This sleep is
            // cancellable, so every exit — including a cancellation — has to
            // reinstall it. Returning straight out of a cancelled sleep left
            // `reinserting` true with no item and no task left to put one
            // back, which hid the icon until relaunch.
            defer {
                if self.reinserting { self.finishInsertion() }
            }
            do { try await Task.sleep(for: self.insertionDelay) } catch { return }
            guard self.revision == token else { return }
            self.finishInsertion()
            self.needsReinsert = false
            self.reinsertTask = nil
        }
    }

    private func finishInsertion() {
        isInserted = isEnabled
        reinserting = false
        installStatusItem()
    }

    private func installStatusItem() {
        guard isEnabled, menuFactory != nil, statusItem == nil else { return }
        let item = makeStatusItem()
        item.autosaveName = "MacPilotStatusItem"
        // A status item that owns a menu is the only way to get the system's
        // placement: AppKit hangs it off the menu bar by itself. Every manual
        // `popUp(positioning:at:in:)` anchor lands a few points too high,
        // because the popup is offset from the button, not from the bar.
        item.menu = makeOwnedMenu()
        statusItem = item
        item.button?.setAccessibilityLabel("MacPilot")
        lastIcon = nil
        updateIcon()
        if item.button != nil {
            let task = Task { @MainActor [weak self] in
                await MenuBarCoffeeTelemetry.observe { [weak self] sample in
                    self?.telemetry = sample
                    self?.updateIcon()
                }
            }
            sampling = AnyCancellable { task.cancel() }
        }
        // AppKit restores visibility when autosaveName is assigned, including
        // a hidden value left by the previous removal. Our enabled setting
        // owns visibility, so a newly installed item must explicitly be shown.
        item.isVisible = true
    }

    private func makeOwnedMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        ownedMenu = menu
        return menu
    }

    private func removeStatusItem() {
        guard let item = statusItem else { return }
        sampling = nil
        item.menu = nil
        removeItem(item)
        statusItem = nil
        ownedMenu = nil
        isOwnedMenuOpen = false
        menuSession = nil
        lastIcon = nil
    }

    private func updateIcon() {
        ensureInstalled()
        applyIcon(iconSource(telemetry))
    }

    /// Applies the icon directly on the `NSStatusBarButton`.
    ///
    /// The status item stays icon-only on purpose: a SwiftUI label carrying text
    /// rebuilt the whole menu command tree on every model tick (measured 60 ms
    /// when empty vs 909 ms/1704 ms at 30/90 rows). The popup reads a fixed
    /// `MenuBarMenuSession` snapshot taken when it opens, so the button never
    /// owns menu state.
    private func applyIcon(_ icon: MenuBarCoffeeIcon) {
        guard icon != lastIcon, let button = statusItem?.button else { return }
        lastIcon = icon
        button.image = icon.image()
        button.attributedTitle = NSAttributedString(string: "")
        button.imagePosition = .imageOnly
        (statusItem as? NSStatusItem)?.length = NSStatusItem.squareLength
    }

    /// Re-reads the icon source and applies it. Normally driven by the observed
    /// model publishers; exposed so tests can prove the source owns the button.
    func refreshIconForTesting() { updateIcon() }

    /// AppKit asks for the content immediately before it displays the menu, once
    /// per opening. That keeps the on-screen tree a fixed snapshot for the whole
    /// tracking session, and it is also what gives the popup the system's own
    /// placement, item highlight and submenu lifecycle for free — the controller
    /// never positions a menu window itself.
    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === ownedMenu, !isOwnedMenuOpen || menuSession == nil, let menuFactory else { return }
        captureTarget()
        // Fills the attached menu in place, so AppKit sized and placed a menu
        // that already has its final rows.
        menuSession = MenuBarMenuSession(source: menuFactory(self), installingInto: menu)
        // Only the legacy live MenuBarExtra needs tracking-driven refreshes.
        // The factory already sampled the monitors. Registering this fixed
        // snapshot would let its hidden SwiftUI source scan again on hover.
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === ownedMenu else { return }
        isOwnedMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === ownedMenu else { return }
        isOwnedMenuOpen = false
        // macOS 27 changed the dispatch order: the chosen item's action runs
        // after menuDidClose, not before it (measured — menuDidClose, then
        // performActionForItem, within the same run-loop turn). The snapshot's
        // relay targets are what that dispatch resolves through, and NSMenuItem
        // holds its target weakly, so releasing the snapshot here zeroed every
        // target before AppKit dispatched: the popup closed, the click was
        // silently dropped, and no error appeared anywhere. The controller
        // stops owning the snapshot now; the captured reference keeps the
        // relays alive past the dispatch and is released one turn later. The
        // next popup replaces the session either way.
        let snapshot = menuSession
        menuSession = nil
        scheduleDeferred { _ = snapshot }
    }

    /// The snapshot a popup would show. The menu the status item owns installs
    /// this itself in `menuNeedsUpdate(_:)`; tests read it directly.
    func prepareMenuSession() -> MenuBarMenuSession? {
        guard let menuFactory else { return nil }
        captureTarget()
        return MenuBarMenuSession(source: menuFactory(self))
    }

    static func liveScreens() -> [MenuBarDisplay] {
        let displays = MacDisplayTopologyDriver().displays()
        return NSScreen.screens.compactMap { screen in
            guard let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                  let display = displays.first(where: { $0.displayID == id }) else { return nil }
            return MenuBarDisplay(uuid: display.uuid, frame: screen.frame)
        }
    }
}

private final class MenuBarDisplaySubscriptions: @unchecked Sendable {
    let center: NotificationCenter
    let tokens: [NSObjectProtocol]
    init(center: NotificationCenter, tokens: [NSObjectProtocol]) { self.center = center; self.tokens = tokens }
    deinit { for token in tokens { center.removeObserver(token) } }
}
