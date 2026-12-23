// WindowFocusService.swift
//
// The single entry point for bringing a switcher target to the foreground.
// macOS foregrounding is a chain — application activation, Space transfer,
// window raise, AX focus — and any single link can silently fail (cooperative
// activation can drop requests from a background process, an AX server can be
// slow, a minimized window needs restoring first). The pipeline therefore
// verifies the result after every attempt and retries before giving up, the
// way the system ⌘Tab switcher behaves.

import AppKit
import ApplicationServices
import Foundation
import OSLog

// MARK: - Pure policies

/// How long to wait before each retry; index 0 is the delay before the second
/// attempt. Chosen so a failing target still lands within roughly a second —
/// the switcher must never hang the user's shortcut for several seconds.
enum WindowFocusRetryPolicy {
    static let retryDelays: [Duration] = [.milliseconds(150), .milliseconds(400)]
    static let maximumAttempts = retryDelays.count + 1

    static func delayBeforeAttempt(_ attempt: Int) -> Duration {
        guard attempt >= 1 else { return .zero }
        return retryDelays[min(attempt - 1, retryDelays.count - 1)]
    }
}

/// Decides whether one focus attempt may be treated as successful. Pure so the
/// acceptance rules stay testable.
enum WindowFocusVerificationPolicy {
    static func isVerified(
        targetProcessID: pid_t,
        ownProcessID: pid_t,
        frontmostProcessID: pid_t?,
        ownApplicationIsActive: Bool,
        focusedWindowMatchesTarget: Bool?,
        targetWindowNumber: CGWindowID? = nil
    ) -> Bool {
        guard frontmostProcessID == targetProcessID else { return false }
        if targetProcessID == ownProcessID {
            // MacPilot is an LSUIElement process: frontmostApplication alone
            // does not prove its windows came forward, NSApp.isActive does.
            return ownApplicationIsActive
        }
        // A WindowServer tile identifies a window even before the AX
        // inventory is ready. Its PID alone cannot confirm the selection.
        if targetWindowNumber != nil { return focusedWindowMatchesTarget == true }
        return focusedWindowMatchesTarget != false
    }
}

/// Where an attempt is allowed to run. AX aimed at MacPilot's own process
/// re-enters AppKit and must stay on the main actor; AX aimed at another
/// process can block on that process's accessibility server and must stay off
/// the run loop that also delivers the keyboard event tap.
enum WindowFocusExecutionPolicy {
    static func runsOnMainActor(targetProcessID: pid_t, ownProcessID: pid_t) -> Bool {
        targetProcessID == ownProcessID
    }
}

// MARK: - Inputs and outcomes

/// The immutable facts one focus attempt needs. AXUIElement is not Sendable,
/// but the element is only ever touched by the single task that runs the
/// attempt, mirroring the previous WindowSwitcherFocusRequest.
struct WindowFocusTarget: @unchecked Sendable {
    let processID: pid_t
    let axWindow: AXUIElement?
    let windowNumber: CGWindowID?
    let isMinimized: Bool
    let ownProcessID: pid_t

    init(
        processID: pid_t,
        axWindow: AXUIElement?,
        windowNumber: CGWindowID?,
        isMinimized: Bool,
        ownProcessID: pid_t
    ) {
        self.processID = processID
        self.axWindow = axWindow
        self.windowNumber = windowNumber
        self.isMinimized = isMinimized
        self.ownProcessID = ownProcessID
    }

    init(item: WindowSwitcherItem, ownProcessID: pid_t) {
        self.init(
            processID: item.processID,
            axWindow: item.axWindow,
            windowNumber: item.windowID ?? item.windowNumber,
            isMinimized: item.isMinimized,
            ownProcessID: ownProcessID
        )
    }

    /// Fast path for a matching cached AX element. Cold-start tiles and
    /// stale bindings resolve by number within the owning process only.
    func externalWindow(
        number: (AXUIElement) -> CGWindowID? = SwitcherWindowID.read,
        windows: (pid_t) -> [AXUIElement] = WindowFocusTarget.applicationWindows
    ) -> AXUIElement? {
        guard let windowNumber else { return axWindow }
        let cachedNumber = axWindow.flatMap(number)
        if cachedNumber == windowNumber { return axWindow }
        var liveBinding: AXUIElement?
        for candidate in windows(processID) {
            if let id = number(candidate) {
                if id == windowNumber { return candidate }
            } else if cachedNumber == nil, let axWindow, CFEqual(candidate, axWindow) {
                // A title/frame binding is usable only while the same
                // unnumbered AX element still belongs to this application.
                liveBinding = candidate
            }
        }
        return liveBinding
    }

    private static func applicationWindows(_ pid: pid_t) -> [AXUIElement] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success
        else { return [] }
        return value as? [AXUIElement] ?? []
    }
}

/// What one attempt actually did, for diagnostics and tests.
struct WindowFocusAttemptOutcome: Sendable, Equatable {
    var foundApplication = false
    var unhidApplication = false
    var activatedApplication = false
    /// `NSRunningApplication.activate` refused the request and the app was
    /// brought forward through its accessibility element instead.
    var activatedThroughAccessibility = false
    var restoredWindow = false
    var raisedWindow = false
    var setWindowMain = false
    var setWindowFocused = false
    var ownWindowOrderedFront = false
}

/// The three public ways to bring another application forward, in the order
/// the switcher tries them.
///
/// macOS 14 made activation cooperative: a background `LSUIElement` process
/// calling `NSRunningApplication.activate` is answered `false`, and the target
/// window then stays behind even though its AX raise succeeded. Measured on
/// macOS 27: `activate=false` on every attempt while `raise=true` and
/// `axFocus=true` — the "switcher does nothing" report. Setting the app's
/// `AXFrontmost` attribute is the documented way to raise an application from a
/// background process and does not consume the activation budget, so it is the
/// fallback, not the first choice.
enum WindowFocusActivationStep: Equatable, Sendable {
    case activateFromCurrentApplication
    case accessibilityFrontmost
}

/// Every step to try after the primary activation returned `false`.
///
/// Pure so the tripwire test can pin the ladder: collapsing it back to one
/// `activate()` call is exactly the regression that leaves the switcher
/// looking dead on macOS 14+.
enum WindowFocusActivationPolicy {
    static func steps(afterPrimaryActivationSucceeded succeeded: Bool) -> [WindowFocusActivationStep] {
        succeeded ? [] : [.activateFromCurrentApplication, .accessibilityFrontmost]
    }
}

struct WindowFocusActivationActions {
    var activate: @Sendable (NSRunningApplication) -> Bool
    var activateFromCurrentApplication: @Sendable (NSRunningApplication) -> Bool
    var setFrontmost: @Sendable (pid_t) -> Bool

    func perform(
        _ step: WindowFocusActivationStep,
        application: NSRunningApplication,
        processID: pid_t
    ) -> Bool {
        switch step {
        case .activateFromCurrentApplication:
            return activateFromCurrentApplication(application)
        case .accessibilityFrontmost:
            return setFrontmost(processID)
        }
    }

    static let live = WindowFocusActivationActions(
        activate: { $0.activate(options: [.activateAllWindows]) },
        activateFromCurrentApplication: { application in
            application.activate(from: NSRunningApplication.current, options: [.activateAllWindows])
        },
        setFrontmost: { processID in
            let element = AXUIElementCreateApplication(processID)
            AXUIElementSetMessagingTimeout(element, 0.1)
            return AXUIElementSetAttributeValue(
                element,
                kAXFrontmostAttribute as CFString,
                true as CFTypeRef
            ) == .success
        }
    )
}

/// Foreground state as observed while deciding whether an attempt succeeded.
struct WindowFocusEnvironmentProbe: Sendable, Equatable {
    var frontmostProcessID: pid_t?
    var ownApplicationIsActive: Bool
    var focusedWindowMatchesTarget: Bool?

    @MainActor
    static func read(_ target: WindowFocusTarget) async -> WindowFocusEnvironmentProbe {
        let frontmostProcessID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var focusedWindowMatchesTarget: Bool?
        if frontmostProcessID == target.processID, target.processID != target.ownProcessID {
            focusedWindowMatchesTarget = await Task.detached(priority: .userInitiated) {
                Self.focusedWindowMatches(target)
            }.value
        }
        return WindowFocusEnvironmentProbe(
            frontmostProcessID: frontmostProcessID,
            ownApplicationIsActive: NSApp.isActive,
            focusedWindowMatchesTarget: focusedWindowMatchesTarget
        )
    }

    private static func focusedWindowMatches(_ target: WindowFocusTarget) -> Bool? {
        let appElement = AXUIElementCreateApplication(target.processID)
        AXUIElementSetMessagingTimeout(appElement, 0.1)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &value
        ) == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let focused = value as! AXUIElement
        if let expected = target.windowNumber, let actual = SwitcherWindowID.read(focused) {
            return expected == actual
        }
        return target.axWindow.map { CFEqual(focused, $0) }
    }
}

// MARK: - Executor

enum WindowFocusExecutor {
    /// One blocking attempt, dispatched to the executor its target requires.
    ///
    /// MacPilot is an LSUIElement process: its own scene windows may only be
    /// ordered front on the main actor, while AX aimed at another process must
    /// stay off the run loop that also feeds the event tap.
    ///
    /// The split is static on purpose. The previous shape reached AppKit
    /// through `MainActor.assumeIsolated` from inside a nonisolated helper,
    /// which is a runtime bet: when the bet lost, the assumption trap killed
    /// the app on the main thread (EXC_BREAKPOINT in
    /// `activateOwnApplication`). Typed isolation cannot lose that bet.
    static func perform(
        _ target: WindowFocusTarget,
        actions: WindowFocusActivationActions = .live
    ) async -> WindowFocusAttemptOutcome {
        if WindowFocusExecutionPolicy.runsOnMainActor(
            targetProcessID: target.processID,
            ownProcessID: target.ownProcessID
        ) {
            return await MainActor.run {
                performOwnProcess(target, actions: actions)
            }
        }
        return await Task.detached(priority: .userInitiated) {
            performExternal(target, actions: actions)
        }.value
    }

    /// MacPilot's own windows: activation plus making the target NSWindow key,
    /// which is also what transfers to that window's Space.
    @MainActor
    static func performOwnProcess(
        _ target: WindowFocusTarget,
        actions: WindowFocusActivationActions
    ) -> WindowFocusAttemptOutcome {
        var outcome = WindowFocusAttemptOutcome()
        guard let application = NSRunningApplication(processIdentifier: target.processID) else {
            return outcome
        }
        outcome.foundApplication = true
        if application.isHidden {
            outcome.unhidApplication = application.unhide()
        }
        NSApp.activate(ignoringOtherApps: true)
        outcome.activatedApplication = true
        if let windowNumber = target.windowNumber,
           // NSWindow.windowNumber is -1 until the window is ordered on screen;
           // narrowing it to CGWindowID traps.
           let window = NSApp.windows.first(where: {
               CGWindowID.identifiable($0.windowNumber) == windowNumber
           }) {
            window.makeKeyAndOrderFront(nil)
            outcome.ownWindowOrderedFront = true
        }
        applyWindowFocus(target.axWindow, isMinimized: target.isMinimized, to: &outcome)
        return outcome
    }

    /// Another application's window: cooperative activation, then the
    /// escalation ladder, then the AX raise.
    static func performExternal(
        _ target: WindowFocusTarget,
        actions: WindowFocusActivationActions
    ) -> WindowFocusAttemptOutcome {
        var outcome = WindowFocusAttemptOutcome()
        guard let application = NSRunningApplication(processIdentifier: target.processID) else {
            return outcome
        }
        outcome.foundApplication = true
        if application.isHidden {
            outcome.unhidApplication = application.unhide()
        }
        // Re-activating an already frontmost app can reorder sibling windows.
        let window = target.externalWindow()
        outcome.activatedApplication = (window != nil && application.isActive) || actions.activate(application)
        // A cooperative denial is not a dead end: the raise below only means
        // something once the owning application is frontmost.
        for step in WindowFocusActivationPolicy.steps(
            afterPrimaryActivationSucceeded: outcome.activatedApplication
        ) {
            guard actions.perform(step, application: application, processID: target.processID) else {
                continue
            }
            outcome.activatedApplication = true
            outcome.activatedThroughAccessibility = step == .accessibilityFrontmost
            break
        }
        applyWindowFocus(window, isMinimized: target.isMinimized, to: &outcome)
        return outcome
    }

    /// The AX half, shared by both executors. AX calls are safe from either
    /// executor as long as they target another process or a main-actor caller.
    private static func applyWindowFocus(
        _ axWindow: AXUIElement?,
        isMinimized: Bool,
        to outcome: inout WindowFocusAttemptOutcome
    ) {
        guard let axWindow else { return }
        AXUIElementSetMessagingTimeout(axWindow, 0.1)
        if isMinimized {
            outcome.restoredWindow = AXUIElementSetAttributeValue(
                axWindow,
                kAXMinimizedAttribute as CFString,
                false as CFTypeRef
            ) == .success
        }
        outcome.raisedWindow = AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString) == .success
        outcome.setWindowMain = AXUIElementSetAttributeValue(
            axWindow,
            kAXMainAttribute as CFString,
            true as CFTypeRef
        ) == .success
        outcome.setWindowFocused = AXUIElementSetAttributeValue(
            axWindow,
            kAXFocusedAttribute as CFString,
            true as CFTypeRef
        ) == .success
    }
}

// MARK: - Service

@MainActor
enum WindowFocusService {
    private static let logger = Logger(
        subsystem: "com.misswell.macpilot",
        category: "WindowFocus"
    )
    private static let verificationTimeout = Duration.milliseconds(350)
    private static let verificationPollInterval = Duration.milliseconds(50)

    static func focus(_ item: WindowSwitcherItem) async -> Bool {
        await focus(
            WindowFocusTarget(item: item, ownProcessID: ProcessInfo.processInfo.processIdentifier)
        )
    }

    /// Two hooks, typed by the executor each runs on. A single `@Sendable`
    /// async hook cannot express this: awaiting a nonisolated async closure
    /// from the main actor hops off it, so MacPilot's own window would be
    /// ordered front from a background thread — AppKit answers that with a
    /// main-queue assertion trap (SIGTRAP), which is exactly how the swapper
    /// crashed while focusing MacPilot itself.
    static func focus(
        _ target: WindowFocusTarget,
        ownProcessAttempt: @escaping @MainActor (WindowFocusTarget) -> WindowFocusAttemptOutcome = {
            WindowFocusExecutor.performOwnProcess($0, actions: .live)
        },
        externalAttempt: @escaping @Sendable (WindowFocusTarget) -> WindowFocusAttemptOutcome = {
            WindowFocusExecutor.performExternal($0, actions: .live)
        },
        environment: @escaping @MainActor (WindowFocusTarget) async -> WindowFocusEnvironmentProbe = WindowFocusEnvironmentProbe.read,
        verificationTimeout: Duration = WindowFocusService.verificationTimeout,
        pollInterval: Duration = WindowFocusService.verificationPollInterval,
        retryDelay: (Int) -> Duration = WindowFocusRetryPolicy.delayBeforeAttempt
    ) async -> Bool {
        for attempt in 0..<WindowFocusRetryPolicy.maximumAttempts {
            guard !Task.isCancelled else { return false }
            if attempt > 0 {
                try? await Task.sleep(for: retryDelay(attempt))
                guard !Task.isCancelled else { return false }
            }
            // Nothing AX- or AppKit-facing may run on the run loop that also
            // delivers the swapper's event tap when the target is another
            // process; MacPilot's own windows must run on the main actor.
            let outcome: WindowFocusAttemptOutcome
            if WindowFocusExecutionPolicy.runsOnMainActor(
                targetProcessID: target.processID,
                ownProcessID: target.ownProcessID
            ) {
                outcome = ownProcessAttempt(target)
            } else {
                outcome = await Task.detached(priority: .userInitiated) {
                    externalAttempt(target)
                }.value
            }
            logger.notice("""
                focus attempt \(attempt + 1, privacy: .public)/\(WindowFocusRetryPolicy.maximumAttempts, privacy: .public) \
                pid \(target.processID, privacy: .public): activate=\(outcome.activatedApplication, privacy: .public) \
                axFrontmost=\(outcome.activatedThroughAccessibility, privacy: .public) \
                unhide=\(outcome.unhidApplication, privacy: .public) restore=\(outcome.restoredWindow, privacy: .public) \
                raise=\(outcome.raisedWindow, privacy: .public) axFocus=\(outcome.setWindowFocused, privacy: .public) \
                ownOrderFront=\(outcome.ownWindowOrderedFront, privacy: .public)
                """)
            let verified = await verify(
                target,
                environment: environment,
                timeout: verificationTimeout,
                pollInterval: pollInterval
            )
            if verified { return true }
            guard !Task.isCancelled else { return false }
        }
        logger.error(
            "focus pipeline exhausted \(WindowFocusRetryPolicy.maximumAttempts, privacy: .public) attempts for pid \(target.processID, privacy: .public)"
        )
        DiagnosticLog.write(
            "WindowSwitcher",
            "Window focus pipeline exhausted retries for pid \(target.processID)",
            level: .warning
        )
        return false
    }

    /// Polls until the foreground state confirms the target, the timeout
    /// expires, or the owning task is cancelled. A verified target returns
    /// immediately — the common case adds no perceptible latency.
    private static func verify(
        _ target: WindowFocusTarget,
        environment: @MainActor (WindowFocusTarget) async -> WindowFocusEnvironmentProbe,
        timeout: Duration,
        pollInterval: Duration
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            let probe = await environment(target)
            guard !Task.isCancelled else { return false }
            if WindowFocusVerificationPolicy.isVerified(
                targetProcessID: target.processID,
                ownProcessID: target.ownProcessID,
                frontmostProcessID: probe.frontmostProcessID,
                ownApplicationIsActive: probe.ownApplicationIsActive,
                focusedWindowMatchesTarget: probe.focusedWindowMatchesTarget,
                targetWindowNumber: target.windowNumber
            ) {
                return true
            }
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: pollInterval)
            guard !Task.isCancelled else { return false }
        }
    }
}
