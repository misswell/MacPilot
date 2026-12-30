//
//  ScreenRecordingModel.swift
//  MacPilot
//
//  Main-actor state machine for the recording feature: owns the settings,
//  the recording session, the capture-device controllers, the secondary
//  hot keys, the countdown/auto-stop timers, and post-recording hand-off
//  (preview panel, notifications, GIF conversion).
//

import AVFoundation
import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import CoreMedia
import OSLog

enum ScreenRecordingState: String, Equatable, Sendable {
    case idle
    case preparing
    case recording
    case paused
    case stopping
}

enum ScreenRecordingError: Error, Equatable, Sendable {
    case permissionRequired
    case microphonePermissionRequired
    case cameraPermissionRequired
    case noDisplayFound
    case targetUnavailable
    case targetExcluded
    case invalidRegion
    case alreadyRecording
    case notRecording
    case writerCreationFailed
    case noVideoFrames
    case noAudioCaptured
    case deviceNotFound
    case streamFailed(String)

    var messageKey: String {
        switch self {
        case .permissionRequired: return "scRecordingPermissionRequired"
        case .microphonePermissionRequired: return "scRecordingMicPermissionRequired"
        case .cameraPermissionRequired: return "scRecordingCameraPermissionRequired"
        case .noDisplayFound: return "scRecordingNoDisplay"
        case .targetUnavailable: return "recTargetUnavailable"
        case .targetExcluded: return "recTargetExcluded"
        case .invalidRegion: return "recInvalidRegion"
        case .alreadyRecording: return "scRecordingAlreadyRunning"
        case .notRecording: return "scRecordingNotRunning"
        case .writerCreationFailed: return "scRecordingWriterFailed"
        case .noVideoFrames: return "scRecordingNoVideoFrames"
        case .noAudioCaptured: return "scRecordingNoAudio"
        case .deviceNotFound: return "scRecordingDeviceNotFound"
        case .streamFailed: return "scRecordingStreamFailed"
        }
    }

}

enum ScreenRecordingOutput {
    static func prepareFolder(for settings: ScreenRecordingSettings) throws -> URL {
        let directory = folder(for: settings)
        let manager = FileManager.default
        if settings.outputFolder.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        // Never recreate an offline custom volume under its former mount path.
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              manager.isWritableFile(atPath: directory.path) else { throw CocoaError(.fileWriteNoPermission) }
        if let free = availableSpace(in: directory), free < 32 * 1024 * 1024 {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        return directory
    }

    static func availableSpace(in folder: URL) -> Int64? {
        try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    static func folder(for settings: ScreenRecordingSettings) -> URL {
        let trimmed = settings.outputFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return URL(fileURLWithPath: trimmed, isDirectory: true)
        }
        let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("MacPilot Recordings", isDirectory: true)
    }
}

/// App-level hooks attached to every recording session: persisting the
/// H.264→HEVC hardware fallback and hiding the floating camera window while
/// the system Presenter Overlay takes over.
struct ScreenRecordingSessionHooks: @unchecked Sendable {
    var onEncoderFallback: (@MainActor (ScreenRecordingVideoEncoder) -> Void)?
    var onPresenterOverlayChanged: (@MainActor (Bool) -> Void)?
}

/// Controls a running session independently of ScreenCaptureKit startup.
protocol ScreenRecordingSession: Sendable {
    func pause()
    func resume()
    func stop() async throws -> URL
    func cancel() async
    func cancelImmediately()
    func requestFrameSave(completion: @escaping (URL?) -> Void)
}

extension ScreenRecordingEngine: ScreenRecordingSession {}

@MainActor
final class ScreenRecordingModel: ObservableObject {
    private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "ScreenRecording")

    @Published private(set) var settings = ScreenRecordingSettings()
    private(set) var isRuntimeActive = false
    @Published private(set) var state: ScreenRecordingState = .idle
    @Published private(set) var lastRecordingURL: URL?
    @Published private(set) var elapsedTime: TimeInterval = 0
    @Published private(set) var errorMessage: String?
    @Published private(set) var isConvertingGIF = false
    @Published private(set) var isDeviceRecording = false
    @Published private(set) var selectedCameraName = ""
    @Published private(set) var selectedDeviceName = ""
    @Published private(set) var availableCameras: [AVCaptureDevice] = []
    @Published private(set) var availableCaptureDevices: [AVCaptureDevice] = []
    @Published private(set) var availableMicrophones: [AVCaptureDevice] = []
    /// Live input level (0...1) for the floating controller meter.
    @Published private(set) var microphoneLevel: Double = 0
    /// True while the ready-to-record bar waits for a confirm/cancel after
    /// the area selection committed.
    @Published private(set) var isPreparingRecording = false

    var language: AppLanguage = .system
    var persist: (() -> Void)?
    /// Injected by the app model so the recording shortcut cannot shadow a
    /// screenshot entry point. Standalone model tests and previews can leave
    /// this unset.
    var isShortcutInUse: ((SmartCaptureShortcutBinding) -> Bool)?
    var onCompleted: ((URL, Bool) -> Void)?
    var onCancelSelection: (() -> Void)?
    @Published private(set) var isSelecting = false
    @Published private(set) var systemAudioLevel: Double = 0
    @Published private(set) var activeSettings: ScreenRecordingSettings?
    @Published private(set) var lastGIFURL: URL?
    @Published private(set) var gifProgress = 0.0
    private(set) var gifTask: Task<Void, Never>?
    private var gifGeneration = UUID()
    private var interruption: String?
    private var deliveryFailed = false
    private var deviceCompletion: CheckedContinuation<Void, Never>?
    private(set) var isFinishingForQuit = false
    private(set) var quitDrained = false
    var isPending: Bool { isSelecting || isPreparingRecording || isCountingDown || state == .preparing }
    var isBusy: Bool { isPending || state != .idle || isDeviceRecording || isFinishingForQuit }
    var hasValidSources: Bool {
        settings.captureMode != .audio || settings.capturesMicrophone || settings.capturesSystemAudio
    }

    var microphoneChoice: String {
        let selected = settings.microphoneDeviceName
        if selected == "default" || availableMicrophones.contains(where: { $0.uniqueID == selected }) { return selected }
        let legacy = availableMicrophones.filter { $0.localizedName == selected }
        return legacy.count == 1 ? legacy[0].uniqueID : selected
    }

    var hasSelectedMicrophone: Bool {
        microphoneChoice == "default" || availableMicrophones.contains { $0.uniqueID == microphoneChoice }
    }

    var canSaveFrame: Bool {
        (state == .recording || state == .paused) && !isDeviceRecording && activeSettings?.captureMode != .audio
    }
    var canShowOverlays: Bool {
        guard !isDeviceRecording else { return false }
        let mode = activeSettings?.captureMode ?? settings.captureMode
        return mode == .area || mode == .fullscreen
    }
    var hasPendingWork: Bool { isBusy || isConvertingGIF || discardTask != nil }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var selectionGeneration = UUID()
    var selectedTarget: AreaSelectionResult?
    private var cameraOpenedForSession = false
    private var cameraGeneration = UUID()
    @Published private(set) var presenterActive = false
    @Published private(set) var selectedCameraID = ""
    @Published private(set) var selectedDeviceID = ""
    nonisolated(unsafe) private var deviceObservers = [NSObjectProtocol]()
    private var previewGeneration = UUID()
    private var deviceGeneration = UUID()
    private var notificationRequested = false
    private var discardTask: Task<Void, Never>?
    enum QuitChoice { case save, keepRecording, discard }
    static weak var terminationOwner: ScreenRecordingModel?
    /// Requests the shared screenshot selection overlay for area/application
    /// recording. The callback is intentionally injected so the recording
    /// model remains independent from the overlay controller.
    var onRequestSelection: ((ScreenRecordingCaptureMode) -> Void)?
    var sessionConfigurationHooks: ScreenRecordingSessionHooks?

    /// Floating camera overlay window controller (owned, not shared).
    let cameraOverlay = ScreenRecordingCameraOverlay()
    /// iPhone/iPad capture recorder.
    let mobileRecorder = ScreenRecordingMobileRecorder()

    lazy var presentCountdown: (Int, @escaping () -> Void) -> Void = { [weak self] seconds, completion in
        guard let self else { return }
        ScreenRecordingCountdownPanel.shared.show(seconds: seconds, language: self.language, onCancel: { [weak self] in
            self?.stop()
        }, atEnd: completion)
    }
    var hasCaptureAccess: () -> Bool = CGPreflightScreenCaptureAccess
    lazy var showNotification: @MainActor (String, String, [CVarArg]) -> Void = { [weak self] title, body, args in
        guard let self, Bundle.main.bundleIdentifier == "com.misswell.macpilot" else { return }
        ScreenRecordingNotifications.show(titleKey: title, bodyKey: body, arguments: args, language: self.language)
    }

    private var session: (any ScreenRecordingSession)?
    private var stoppingSession: (any ScreenRecordingSession)?
    private var startTask: Task<Void, Never>?
    private var startGeneration = UUID()
    private(set) var stopTask: Task<Void, Never>?
    private var stopGeneration = UUID()
    private var timerTask: Task<Void, Never>?
    private var startedAt: TimeInterval?
    private var pauseStartedAt: TimeInterval?
    private var accumulatedPauseDuration: TimeInterval = 0
    private var shortcutContext: ScreenRecordingShortcutContext?
    @Published private var countdownID: UUID?
    var isCountingDown: Bool { countdownID != nil }
    private var bindingsByID: [UInt32: SmartCaptureShortcutBinding] = [:]
    private var unregisterByID: [UInt32: () -> Void] = [:]
    private var nextShortcutID: UInt32 = 0
    var registerShortcut: ((SmartCaptureShortcutBinding, UInt32) -> (() -> Void)?)?
    @Published private(set) var unavailableShortcuts = Set<SmartCaptureShortcutBinding>()
    private var hotKeyEventHandler: EventHandlerRef?
    /// Only touched from the main actor and from deinit, which runs after the
    /// last strong reference is gone — no concurrent access is possible.
    nonisolated(unsafe) private var permissionRecoveryObserver: NSObjectProtocol?

    /// Windows belonging to this app that must remain capturable while
    /// `excludeSelf` is on (the camera/iDevice/mouse/magnifier overlays).
    nonisolated static let capturableOverlayWindowTitles: Set<String> = [
        "Camera Overlayer",
        "iDevice Overlayer",
        "Mouse Pointer",
        "Screen Magnifier"
    ]

    init() {
        // Screen-recording consent re-confirmed after an app update: recording
        // stays user-initiated, but the latched permission error must clear so
        // the UI stops claiming a permission that macOS has granted again.
        permissionRecoveryObserver = NotificationCenter.default.addObserver(
            forName: .screenRecordingPermissionGranted,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.errorMessage == self.localized(ScreenRecordingError.permissionRequired) else { return }
                self.errorMessage = nil
            }
        }
    }

    deinit {
        startTask?.cancel()
        stopTask?.cancel()
        timerTask?.cancel()
        gifTask?.cancel()
        for observer in deviceObservers { NotificationCenter.default.removeObserver(observer) }
        if let permissionRecoveryObserver {
            NotificationCenter.default.removeObserver(permissionRecoveryObserver)
        }
    }

    func applyLoadedSettings(_ settings: ScreenRecordingSettings, activate: Bool = true) {
        self.settings = settings
        if activate && settings.isEnabled { refreshCaptureDeviceLists() }
    }

    func activateFromConfiguration() {
        // A switched-off recorder must not claim global hot keys or enumerate
        // cameras, microphones and Continuity devices at launch.
        guard settings.isEnabled else { return }
        isRuntimeActive = true
        observeDeviceChanges()
        registerAllHotKeys()
        refreshCaptureDeviceLists()
    }

    func setEnabled(_ enabled: Bool) {
        guard settings.isEnabled != enabled else { return }
        updateSettings { $0.isEnabled = enabled }
        if enabled {
            activateFromConfiguration()
        } else {
            deactivate()
        }
    }

    /// Turning off the feature ends capture but leaves the writer alive
    /// until the existing stop task has delivered the user's recording.
    func deactivate() {
        isRuntimeActive = false
        cancelGIF()
        stop()
        stopObservingDevices()
        unregisterAllHotKeys()
        closeAuxiliaryCaptureSurfaces()
    }

    /// An explicit start request (menu, settings page, deep link, hot key)
    /// switches the feature back on, so "off" only removes background cost and
    /// never blocks a deliberate recording.
    private func enableForExplicitStart() {
        guard !settings.isEnabled else { return }
        setEnabled(true)
    }

    /// Releases windows, monitors and preview surfaces that outlive a single
    /// recording. Shared by the disable path and app termination.
    private func closeAuxiliaryCaptureSurfaces() {
        closeCamera()
        previewGeneration = UUID()
        selectedDeviceName = ""
        selectedDeviceID = ""
        ScreenRecordingFloatingController.shared.close()
        cancelPendingStart()
        ScreenRecordingMouseHighlighter.shared.stopMonitoring()
        ScreenRecordingMagnifier.shared.stop()
        mobileRecorder.closePreview()
    }

    private func cancelPendingStart() {
        if isSelecting {
            isSelecting = false
            onCancelSelection?()
        }
        selectionGeneration = UUID()
        selectedTarget = nil
        countdownID = nil
        isPreparingRecording = false
        closeSessionCamera()
        ScreenRecordingPrepareBarController.shared.close()
        ScreenRecordingCountdownPanel.shared.close()
    }

    func suspendShortcut() {
        unregisterAllHotKeys()
    }

    func resumeShortcut() {
        _ = registerAllHotKeys()
    }

    // MARK: - Settings mutation

    func setOutputFolder(_ url: URL?) {
        updateSettings { $0.outputFolder = url?.standardizedFileURL.resolvingSymlinksInPath().path ?? "" }
    }

    func setFormat(_ format: ScreenRecordingFormat) {
        updateSettings { $0.format = format }
    }

    func setCaptureMode(_ mode: ScreenRecordingCaptureMode) {
        updateSettings { $0.captureMode = mode }
    }

    func setFramesPerSecond(_ value: Int) {
        updateSettings { $0.framesPerSecond = min(60, max(5, value)) }
    }

    func setShowsCursor(_ value: Bool) {
        updateSettings { $0.showsCursor = value }
    }

    func setCapturesSystemAudio(_ value: Bool) {
        updateSettings { $0.capturesSystemAudio = value }
    }

    func setCapturesMicrophone(_ value: Bool) {
        updateSettings { $0.capturesMicrophone = value }
    }

    func setMicrophoneEchoCancellation(_ value: Bool) {
        updateSettings { $0.microphoneEchoCancellation = value }
    }

    func setEncoder(_ encoder: ScreenRecordingVideoEncoder) {
        updateSettings { $0.encoder = encoder }
    }

    func setAudioFormat(_ format: ScreenRecordingAudioFormat) {
        updateSettings { $0.audioFormat = format }
    }

    func setAudioQuality(_ quality: ScreenRecordingAudioQuality) {
        updateSettings { $0.audioQuality = quality }
    }

    /// Enabling alpha forces HEVC + MOV; turning it off restores the
    /// wallpaper background from a transparent one.
    func setWithAlpha(_ value: Bool) {
        updateSettings {
            $0.withAlpha = value
            if value {
                $0.encoder = .hevc
                $0.recordHDR = false
                $0.format = .mov
            } else if $0.background == .clear {
                $0.background = .wallpaper
            }
        }
    }

    func setRecordHDR(_ value: Bool) {
        updateSettings {
            $0.recordHDR = value
            if value {
                $0.withAlpha = false
                $0.encoder = .hevc
                if $0.background == .clear { $0.background = .wallpaper }
            }
        }
    }

    func setHighRes(_ value: Bool) {
        updateSettings { $0.highRes = value }
    }

    func setPixelFormat(_ format: ScreenRecordingPixelFormat) {
        updateSettings { $0.pixelFormat = format }
    }

    func setBackground(_ background: ScreenRecordingBackground) {
        if background == .clear { setWithAlpha(true) }
        updateSettings { $0.background = background }
    }

    func setCustomBackgroundHex(_ hex: String) {
        updateSettings { $0.customBackgroundHex = hex }
    }

    func setVideoQuality(_ quality: ScreenRecordingVideoQuality) {
        updateSettings { $0.videoQuality = quality }
    }

    func setCountdownSeconds(_ seconds: Int) {
        updateSettings { $0.countdownSeconds = min(99, max(0, seconds)) }
    }

    func setAutoStopMinutes(_ minutes: Int) {
        updateSettings { $0.autoStopMinutes = min(99 * 24 * 60, max(0, minutes)) }
    }

    func setRemuxAudio(_ value: Bool) {
        updateSettings { $0.remuxAudio = value }
    }

    func setMicrophoneDeviceName(_ name: String) {
        updateSettings { $0.microphoneDeviceName = name }
    }

    func setAudioDuckingLevel(_ level: ScreenRecordingAudioDuckingLevel) {
        updateSettings { $0.audioDuckingLevel = level }
    }

    func setHighlightMouse(_ value: Bool) {
        updateSettings { $0.highlightMouse = value }
    }

    func setHideDesktopFiles(_ value: Bool) {
        updateSettings { $0.hideDesktopFiles = value }
    }

    func setHideControlCenter(_ value: Bool) {
        updateSettings { $0.hideControlCenter = value }
    }

    func setIncludeMenuBar(_ value: Bool) {
        updateSettings { $0.includeMenuBar = value }
    }

    func setExcludeSelf(_ value: Bool) {
        updateSettings { $0.excludeSelf = value }
    }

    func setPreventSleep(_ value: Bool) {
        updateSettings { $0.preventSleep = value }
    }

    func setKeepRecordingHistory(_ value: Bool) {
        updateSettings { $0.keepRecordingHistory = value }
    }

    func setShowPreviewAfterRecord(_ value: Bool) {
        updateSettings { $0.showPreviewAfterRecord = value }
    }

    func setShowRecordingController(_ value: Bool) {
        updateSettings { $0.showRecordingController = value }
    }

    func setShowsPrepareBar(_ value: Bool) {
        updateSettings { $0.showsPrepareBar = value }
    }

    func setPresenterOverlaySafeDelay(_ seconds: Int) {
        updateSettings { $0.presenterOverlaySafeDelay = min(99, max(0, seconds)) }
    }

    func setBlocklist(_ bundleIDs: [String]) {
        updateSettings { $0.blocklist = bundleIDs }
    }

    func setGIFFramesPerSecond(_ value: Int) {
        updateSettings { $0.gifFramesPerSecond = min(30, max(5, value)) }
    }

    func setGIFMaximumWidth(_ value: Int) {
        updateSettings { $0.gifMaximumWidth = min(2_000, max(200, value)) }
    }

    @discardableResult
    func setHotKey(_ purpose: ScreenRecordingHotKeyPurpose, _ binding: SmartCaptureShortcutBinding?) -> Bool {
        var proposed = settings
        proposed.hotkeys[purpose.rawValue] = binding
        return commitShortcut(binding, purpose: purpose, proposed: proposed)
    }

    func hotKey(for purpose: ScreenRecordingHotKeyPurpose) -> SmartCaptureShortcutBinding? {
        settings.hotkeys[purpose.rawValue]
    }

    @discardableResult
    func setShortcut(_ binding: SmartCaptureShortcutBinding) -> Bool {
        var proposed = settings
        proposed.shortcut = binding
        return commitShortcut(binding, purpose: nil, proposed: proposed)
    }

    private func commitShortcut(_ binding: SmartCaptureShortcutBinding?, purpose: ScreenRecordingHotKeyPurpose?,
                                proposed: ScreenRecordingSettings) -> Bool {
        if let binding {
            if let reason = binding.validationError {
                errorMessage = text(reason.messageKey)
                return false
            }
            if isShortcutInUse?(binding) == true {
                errorMessage = text("scShortcutUsedByScreenshot")
                return false
            }
            let other = hotKeyOrder.first { $0 != purpose && hotKey(for: $0) == binding }
            if other != nil || (purpose != nil && binding == settings.shortcut) {
                errorMessage = AppText.value("recDuplicateShortcut", language: language,
                                             text(other?.titleKey ?? "scRecordingStart"))
                return false
            }
            guard SmartCaptureSystemShortcutDetector.conflicts(for: binding).isEmpty,
                  !isRuntimeActive && registerShortcut == nil || acquireShortcut(binding) else {
                errorMessage = text("scShortcutRegistrationFailed")
                return false
            }
        }
        settings = proposed
        persist?()
        errorMessage = nil
        registerAllHotKeys()
        return true
    }

    // MARK: - Capture devices

    func refreshCaptureDeviceLists() {
        availableCameras = ScreenRecordingDeviceDiscovery.availableCameras()
        availableCaptureDevices = ScreenRecordingDeviceDiscovery.availableMobileDevices()
        availableMicrophones = ScreenRecordingDeviceDiscovery.availableMicrophones()
    }

    private func observeDeviceChanges() {
        guard deviceObservers.isEmpty else { return }
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            deviceObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isRuntimeActive else { return }
                    self.refreshCaptureDeviceLists()
                    if !self.selectedCameraID.isEmpty,
                       !self.availableCameras.contains(where: { $0.uniqueID == self.selectedCameraID }) {
                        self.closeCamera()
                        self.errorMessage = self.text("scRecordingDeviceNotFound")
                    }
                    if !self.selectedDeviceID.isEmpty,
                       !self.availableCaptureDevices.contains(where: { $0.uniqueID == self.selectedDeviceID }) {
                        if self.isDeviceRecording {
                            self.recordingInterrupted(self.text("scRecordingDeviceNotFound"))
                        } else {
                            self.closeDevicePreview()
                        }
                    }
                }
            })
        }
    }

    private func stopObservingDevices() {
        for observer in deviceObservers { NotificationCenter.default.removeObserver(observer) }
        deviceObservers.removeAll()
    }

    private func closeCamera() {
        cameraGeneration = UUID()
        selectedCameraName = ""
        selectedCameraID = ""
        cameraOpenedForSession = false
        cameraOverlay.close()
    }

    private func closeSessionCamera() {
        if cameraOpenedForSession { closeCamera() }
        if presenterActive { presenterChanged(false) }
    }

    func presenterChanged(_ active: Bool) {
        guard presenterActive != active else { return }
        presenterActive = active
        if active {
            cameraGeneration = UUID()
            cameraOverlay.close()
        } else if !selectedCameraID.isEmpty {
            requestCamera(id: selectedCameraID)
        }
    }

    private func requestCamera(id: String) {
        let token = UUID()
        cameraGeneration = token
        Task { [weak self] in
            let allowed = await Self.requestCameraAccess()
            guard let self, self.cameraGeneration == token, !self.presenterActive else { return }
            guard allowed, let device = self.availableCameras.first(where: { $0.uniqueID == id }) else {
                self.closeCamera()
                self.errorMessage = self.text(allowed ? "scRecordingDeviceNotFound" : "scRecordingCameraPermissionRequired")
                return
            }
            self.cameraOverlay.show(device: device, language: self.language) { [weak self] in
                guard let self, self.cameraGeneration == token else { return }
                self.closeCamera()
                self.errorMessage = self.text("recCameraFailed")
            }
        }
    }

    func toggleCameraOverlay(named id: String, forSession: Bool = false) {
        if selectedCameraID == id { closeCamera(); return }
        guard !presenterActive, let device = availableCameras.first(where: { $0.uniqueID == id }) else {
            errorMessage = text("scRecordingDeviceNotFound")
            return
        }
        closeCamera()
        selectedCameraID = id
        selectedCameraName = device.localizedName
        cameraOpenedForSession = forSession
        requestCamera(id: id)
    }

    func toggleCameraOverlayForSelection() {
        guard isSelecting else { return }
        if !selectedCameraID.isEmpty { closeCamera(); return }
        refreshCaptureDeviceLists()
        guard let device = availableCameras.first else {
            errorMessage = text("scRecordingNoCameras")
            return
        }
        toggleCameraOverlay(named: device.uniqueID, forSession: true)
    }

    private func closeDevicePreview() {
        previewGeneration = UUID()
        selectedDeviceName = ""
        selectedDeviceID = ""
        mobileRecorder.closePreview()
    }

    func toggleDevicePreview(named id: String) {
        guard !isBusy else { return }
        if selectedDeviceID == id { closeDevicePreview(); return }
        guard let device = availableCaptureDevices.first(where: { $0.uniqueID == id }) else {
            errorMessage = text("scRecordingDeviceNotFound")
            return
        }
        closeDevicePreview()
        let token = previewGeneration
        let name = device.localizedName
        Task { [weak self] in
            let allowed = await Self.requestCameraAccess()
            guard let self, self.previewGeneration == token, !self.isBusy else { return }
            guard allowed else {
                self.errorMessage = self.text("scRecordingCameraPermissionRequired")
                return
            }
            self.selectedDeviceName = name
            self.selectedDeviceID = id
            self.mobileRecorder.language = self.language
            self.mobileRecorder.showPreview(named: id) { [weak self] in
                guard let self, self.previewGeneration == token else { return }
                self.selectedDeviceName = ""
                self.selectedDeviceID = ""
                if let message = self.mobileRecorder.lastError { self.errorMessage = message }
            }
        }
    }

    func startDeviceRecording(named id: String) {
        guard !isBusy, !selectedDeviceID.isEmpty, selectedDeviceID == id else { return }
        let generation = UUID()
        deviceGeneration = generation
        activeSettings = settings
        errorMessage = nil
        deliveryFailed = false
        isDeviceRecording = true
        state = .recording
        elapsedTime = 0
        startedAt = now()
        startTimer()
        mobileRecorder.language = language
        let started = mobileRecorder.startRecording(named: id, settings: settings) { [weak self] url in
            guard let self, self.deviceGeneration == generation else { return }
            self.deviceFinished(url)
        }
        if !started && isDeviceRecording {
            stopTimer()
            isDeviceRecording = false
            resetSession()
            errorMessage = mobileRecorder.lastError ?? text("scRecordingDeviceNotFound")
        } else {
            // Invalidate the preview close callback only after a real start.
            // A "still connecting" result must leave it usable for retry.
            previewGeneration = UUID()
            errorMessage = mobileRecorder.lastError
        }
    }

    private func deviceFinished(_ url: URL?) {
        deviceGeneration = UUID()
        stopTimer()
        if state != .stopping { elapsedTime = elapsedDuration(at: now()) }
        isDeviceRecording = false
        selectedDeviceName = ""
        selectedDeviceID = ""
        defer {
            deviceCompletion?.resume()
            deviceCompletion = nil
        }
        if let url {
            finishRecording(url: url, warning: mobileRecorder.lastError)
        } else {
            failDelivery(mobileRecorder.lastError ?? text("scRecordingDeviceNotFound"))
        }
    }

    func stopDeviceRecording() {
        guard isDeviceRecording, state != .stopping else { return }
        state = .stopping
        elapsedTime = elapsedDuration(at: now())
        startedAt = nil
        stopTimer()
        mobileRecorder.stopRecording()
    }

    func toggleMagnifier() {
        guard state == .recording, canShowOverlays, let activeSettings, let engine = session as? ScreenRecordingEngine else {
            errorMessage = text("recMagnifierUnavailable")
            return
        }
        let enabled = ScreenRecordingMagnifier.shared.toggle(engine: engine)
        if enabled {
            ScreenRecordingMouseHighlighter.shared.startMonitoring(showsCursor: activeSettings.showsCursor, highlight: activeSettings.highlightMouse)
        } else if !activeSettings.highlightMouse {
            ScreenRecordingMouseHighlighter.shared.stopMonitoring()
        }
    }

    // MARK: - Start / stop

    func start() {
        start(captureRect: nil)
    }

    /// Starts a recording for a capture range picked explicitly (menu bar
    /// submenu). The choice also becomes the remembered default, so the
    /// primary hot key and the settings page follow the last explicit pick.
    func start(captureMode: ScreenRecordingCaptureMode) {
        guard !isBusy else { return }
        if settings.captureMode != captureMode {
            setCaptureMode(captureMode)
        }
        start()
    }

    /// Starts a recording immediately with a selection in global AppKit coordinates.
    /// Passing `nil` from the public `start()` path requests the pre-record
    /// area selector for the configured area/application modes.
    func start(captureRect: CGRect?, captureMode: ScreenRecordingCaptureMode? = nil) {
        let mode = captureMode ?? settings.captureMode
        if captureRect != nil { isSelecting = false }
        guard !isBusy else { return }
        enableForExplicitStart()
        errorMessage = nil
        if captureRect == nil, mode == .area || mode == .application {
            guard let onRequestSelection else {
                errorMessage = localized(ScreenRecordingError.noDisplayFound)
                return
            }
            selectionGeneration = UUID()
            selectedTarget = nil
            isSelecting = true
            onRequestSelection(mode)
            return
        }
        queueStart(mode: mode, rect: captureRect)
    }

    func selectionEnded(_ reason: String? = nil) {
        guard isSelecting else { return }
        isSelecting = false
        cancelPendingStart()
        errorMessage = reason
    }

    /// 浮光-style ready-to-record step: after the selection commits, show a
    /// bar pinned to the region for audio toggles and 16:9/9:16 framing
    /// before actually starting. Confirm hands the (possibly reframed) rect
    /// to `start(captureRect:)`, which still honors the countdown setting.
    func prepareRecording(captureRect: CGRect, captureMode: ScreenRecordingCaptureMode? = nil) {
        isSelecting = false
        guard !isBusy else { return }
        let token = UUID()
        selectionGeneration = token
        let mode = captureMode ?? settings.captureMode
        guard settings.showsPrepareBar, mode != .application else {
            start(captureRect: captureRect, captureMode: mode)
            return
        }
        isPreparingRecording = true
        ScreenRecordingPrepareBarController.shared.show(
            captureRect: captureRect,
            model: self,
            onStart: { [weak self] rect in
                guard let self, self.selectionGeneration == token, self.isPreparingRecording else { return }
                self.isPreparingRecording = false
                self.start(captureRect: rect, captureMode: mode)
            },
            onCancel: { [weak self] in
                guard self?.selectionGeneration == token else { return }
                self?.cancelPendingStart()
            }
        )
    }

    /// Starts a recording of the current screen without the selection
    /// overlay, regardless of the configured capture mode (the "record
    /// current screen" hotkey path).
    func startScreenRecording() {
        start(captureRect: nil, captureMode: .fullscreen)
    }

    private func beginCountdownOr(_ action: @escaping () -> Void) {
        let countdown = settings.countdownSeconds
        if countdown > 0 {
            let id = UUID()
            countdownID = id
            presentCountdown(countdown) { [weak self] in
                guard let self, self.countdownID == id else { return }
                self.countdownID = nil
                action()
            }
        } else {
            action()
        }
    }

    /// Starts a recording of the frontmost application's on-screen window
    /// without showing the selection overlay (the "record topmost window"
    /// hotkey path).
    func startFrontmostWindowRecording() {
        guard !isBusy else { return }
        enableForExplicitStart()
        queueStart(mode: .application, rect: nil, directWindow: true)
    }

    func startAudioRecording() {
        start(captureRect: nil, captureMode: .audio)
    }

    private func queueStart(mode: ScreenRecordingCaptureMode, rect: CGRect?, directWindow: Bool = false) {
        var snapshot = settings
        snapshot.captureMode = mode
        errorMessage = nil
        if mode == .audio && !snapshot.capturesMicrophone && !snapshot.capturesSystemAudio {
            errorMessage = text("recSelectSource")
            closeSessionCamera()
            return
        }
        // Freeze the target while the user still sees the selected window or display.
        let target: RecordingTarget?
        let selected = selectedTarget
        selectedTarget = nil
        do {
            target = mode == .audio ? nil : try RecordingTarget.resolve(
                mode: mode, rect: rect, frontmost: directWindow,
                selectedWindow: selected?.target.windowTarget, selectedDisplay: selected?.displayID)
        } catch {
            errorMessage = localized(error)
            closeSessionCamera()
            return
        }
        activeSettings = snapshot
        beginCountdownOr { [weak self] in
            guard let self, self.state == .idle, !self.isDeviceRecording else { return }
            if (mode != .audio || snapshot.capturesSystemAudio) && !self.hasCaptureAccess() {
                self.errorMessage = self.localized(ScreenRecordingError.permissionRequired)
                self.activeSettings = nil
                self.closeSessionCamera()
                return
            }
            self.state = .preparing
            let generation = UUID()
            self.startGeneration = generation
            self.interruption = nil
            self.startTask = Task { @MainActor [weak self] in
                await self?.performStart(snapshot: snapshot, captureRect: rect, frontmostWindowOnly: directWindow,
                                         target: target, generation: generation)
            }
        }
    }

    /// Resolves microphone permission, builds the engine session, and moves
    /// the model into the recording state. Runs off the synchronous start
    /// path so the UI never blocks on session construction.
    private func performStart(
        snapshot: ScreenRecordingSettings,
        captureRect: CGRect?,
        frontmostWindowOnly: Bool,
        target: RecordingTarget?,
        generation: UUID
    ) async {
        var pendingSession: ScreenRecordingEngine?
        defer {
            if startGeneration == generation {
                startTask = nil
                if state == .idle {
                    activeSettings = nil
                    closeSessionCamera()
                }
            }
        }
        do {
            if snapshot.capturesMicrophone {
                let granted = await Self.ensureMicrophonePermission()
                guard startGeneration == generation, !Task.isCancelled else { return }
                guard granted else {
                    state = .idle
                    errorMessage = localized(ScreenRecordingError.microphonePermissionRequired)
                    return
                }
            }
            let session = try await ScreenRecordingEngine.makeSession(
                settings: snapshot,
                captureRect: captureRect,
                frontmostWindowOnly: frontmostWindowOnly,
                target: target, language: language,
                onEncoderFallback: { [weak self] encoder in
                    guard let self, self.startGeneration == generation else { return }
                    self.activeSettings?.encoder = encoder
                }
            )
            pendingSession = session
            guard startGeneration == generation, !Task.isCancelled else {
                session.cancelImmediately()
                return
            }
            session.microphoneLevelHandler = { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.startGeneration == generation, self.state == .recording else { return }
                    self.microphoneLevel = Double(level)
                }
            }
            session.systemAudioLevelHandler = { [weak self] level in
                Task { @MainActor [weak self] in
                    guard let self, self.startGeneration == generation, self.state == .recording else { return }
                    self.systemAudioLevel = Double(level)
                }
            }
            session.interruptionHandler = { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self, self.startGeneration == generation else { return }
                    self.recordingInterrupted(reason)
                }
            }
            session.presenterOverlayActivityHandler = { [weak self] active in
                guard let self, self.startGeneration == generation,
                      self.state == .preparing || self.state == .recording || self.state == .paused else { return }
                self.sessionConfigurationHooks?.onPresenterOverlayChanged?(active)
            }
            try await session.start()
            guard startGeneration == generation, !Task.isCancelled else {
                session.cancelImmediately()
                return
            }
            pendingSession = nil
            if let actual = activeSettings?.encoder, actual != snapshot.encoder {
                sessionConfigurationHooks?.onEncoderFallback?(actual)
            }
            adoptStartedSession(session)
            if interruption != nil { stop(); return }
            if let rect = session.capturedScreenRect {
                ScreenRecordingRangeBorder.shared.show(rect: rect)
            }
            recordingSessionBegan()
        } catch {
            pendingSession?.cancelImmediately()
            guard startGeneration == generation, !Task.isCancelled else { return }
            state = .idle
            errorMessage = localized(error)
            Self.logger.error("Could not start recording: \(error.localizedDescription, privacy: .public)")
        }
    }

    func adoptStartedSession(_ session: any ScreenRecordingSession) {
        self.session = session
        startedAt = now()
        deliveryFailed = false
        if activeSettings == nil { activeSettings = settings }
        pauseStartedAt = nil
        accumulatedPauseDuration = 0
        elapsedTime = 0
        state = .recording
        startTimer()
    }

    private func recordingSessionBegan() {
        guard let plan = activeSettings else { return }
        if plan.showRecordingController {
            ScreenRecordingFloatingController.shared.show(model: self)
        }
        if canShowOverlays, plan.highlightMouse {
            ScreenRecordingMouseHighlighter.shared.startMonitoring(showsCursor: plan.showsCursor)
        }
    }

    func requestNotifications() {
        guard !isBusy, !notificationRequested else { return }
        notificationRequested = true
        ScreenRecordingNotifications.requestAuthorization()
    }

    func recordingInterrupted(_ reason: String) {
        guard interruption == nil, state != .idle else { return }
        interruption = reason
        if state == .recording || state == .paused { stop() }
    }

    private func text(_ key: String) -> String {
        AppText.value(key, language: language)
    }

    private static func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    private static func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        default:
            return false
        }
    }

    // MARK: - Hot key dispatch

    /// Called from the Carbon event handler with the registered hot key
    /// index (0 = primary toggle).
    func handleHotKey(index: Int) {
        // Index 0 is reserved for the primary toggle shortcut.
        if index == 0 {
            toggleFromShortcut()
            return
        }
        let order = hotKeyOrder
        guard index > 0, index <= order.count else { return }
        switch order[index - 1] {
        case .stop:
            stop()
        case .pauseResume:
            if !isDeviceRecording, state == .recording || state == .paused { togglePause() }
        case .startAudio:
            if state == .idle { startAudioRecording() }
        case .startScreen:
            if state == .idle { startScreenRecording() }
        case .startWindow:
            if state == .idle { startFrontmostWindowRecording() }
        case .startArea:
            if state == .idle { start(captureRect: nil, captureMode: .area) }
        case .saveFrame:
            saveFrame()
        case .toggleMagnifier:
            toggleMagnifier()
        }
    }

    func saveFrame() {
        guard canSaveFrame, let session else { return }
        let generation = startGeneration
        session.requestFrameSave { [weak self] url in
            Task { @MainActor in
                guard let self, self.startGeneration == generation else { return }
                if let url {
                    self.showNotification("scRecordingFrameSaved", "scRecordingFrameSavedBody", [url.lastPathComponent])
                } else {
                    self.errorMessage = self.text("recFrameFailed")
                }
            }
        }
    }

    func toggleFromShortcut() {
        if isBusy { stop() } else { start() }
    }

    func pause() {
        guard state == .recording, let session else { return }
        session.pause()
        pauseStartedAt = now()
        microphoneLevel = 0
        systemAudioLevel = 0
        elapsedTime = elapsedDuration(at: now())
        state = .paused
        stopTimer()
    }

    func resume() {
        guard state == .paused, let session else { return }
        session.resume()
        if let pauseStartedAt {
            accumulatedPauseDuration += max(0, now() - pauseStartedAt)
        }
        self.pauseStartedAt = nil
        state = .recording
        startTimer()
    }

    func togglePause() {
        switch state {
        case .recording: pause()
        case .paused: resume()
        default: break
        }
    }

    func stop() {
        if isDeviceRecording { stopDeviceRecording(); return }
        if isPending { cancel(); return }
        guard (state == .recording || state == .paused), let session else { return }
        elapsedTime = elapsedDuration(at: now())
        startedAt = nil
        closeSessionCamera()
        state = .stopping
        ScreenRecordingRangeBorder.shared.close()
        stopTimer()
        self.session = nil
        stoppingSession = session
        let generation = UUID()
        stopGeneration = generation
        ScreenRecordingFloatingController.shared.close()
        ScreenRecordingMouseHighlighter.shared.stopMonitoring()
        ScreenRecordingMagnifier.shared.stop()
        stopTask = Task { [weak self] in
            do {
                let url = try await session.stop()
                guard let self, self.stopGeneration == generation, !Task.isCancelled else { return }
                self.stoppingSession = nil
                self.stopTask = nil
                self.finishRecording(url: url, warning: (session as? ScreenRecordingEngine)?.deliveryWarning)
            } catch {
                guard let self, self.stopGeneration == generation, !Task.isCancelled else { return }
                self.stoppingSession = nil
                self.stopTask = nil
                self.failDelivery(self.localized(error))
                Self.logger.error("Could not finish recording: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func resetSession() {
        startGeneration = UUID()
        startedAt = nil
        pauseStartedAt = nil
        accumulatedPauseDuration = 0
        microphoneLevel = 0
        systemAudioLevel = 0
        interruption = nil
        activeSettings = nil
        state = .idle
    }

    private func failDelivery(_ message: String) {
        deliveryFailed = true
        resetSession()
        errorMessage = message
        showNotification("scRecordingSaveFailedTitle", "scRecordingSaveFailedBody", [message])
    }

    private func finishRecording(url: URL, warning: String? = nil) {
        cancelGIF()
        lastRecordingURL = url
        lastGIFURL = nil
        let preview = activeSettings?.showPreviewAfterRecord ?? settings.showPreviewAfterRecord
        let details = [interruption, warning].compactMap { $0 }.joined(separator: "\n")
        resetSession()
        deliveryFailed = false
        if details.isEmpty {
            errorMessage = nil
            showNotification("scRecordingCompletedTitle", "scRecordingCompletedBody", [url.lastPathComponent])
        } else {
            errorMessage = AppText.value("recPartialSaved", language: language, url.lastPathComponent, details)
            showNotification("recWarningTitle", "recPartialSaved", [url.lastPathComponent, details])
        }
        onCompleted?(url, preview && isRuntimeActive && !isFinishingForQuit)
    }

    func cancel() {
        guard state != .stopping, !isDeviceRecording else { return }
        cancelPendingStart()
        startTask?.cancel()
        startTask = nil
        resetSession()
        ScreenRecordingRangeBorder.shared.close()
        guard let session else {
            state = .idle
            stopTimer()
            return
        }
        self.session = nil
        stopTimer()
        ScreenRecordingFloatingController.shared.close()
        ScreenRecordingMouseHighlighter.shared.stopMonitoring()
        ScreenRecordingMagnifier.shared.stop()
        let previous = discardTask
        discardTask = Task { [weak self] in
            await previous?.value
            await session.cancel()
            if self?.state == .idle { self?.discardTask = nil }
        }
    }

    func confirmDiscard() {
        guard (state == .recording || state == .paused), !isDeviceRecording else { return }
        let token = startGeneration
        let alert = NSAlert()
        alert.messageText = text("recDiscardTitle")
        alert.informativeText = text("recDiscardDetail")
        alert.addButton(withTitle: text("cancel"))
        alert.addButton(withTitle: text("recDiscard")).hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn, token == startGeneration else { return }
        cancel()
    }

    var showsQuitChoice: Bool {
        (state == .recording || state == .paused || isDeviceRecording) && state != .stopping
    }

    private func quitChoice() -> QuitChoice {
        let alert = NSAlert()
        alert.messageText = text("recQuitTitle")
        alert.informativeText = text("recQuitDetail")
        alert.addButton(withTitle: text("recSaveQuit"))
        alert.addButton(withTitle: text("recKeepRecording")).keyEquivalent = "\u{1b}"
        if !isDeviceRecording {
            alert.addButton(withTitle: text("recDiscardQuit")).hasDestructiveAction = true
        }
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .save
        case .alertThirdButtonReturn: return .discard
        default: return .keepRecording
        }
    }

    /// Hold the start gate through display recovery or the updater hand-off.
    /// A stop already in flight owns the only finalization of its writer.
    func finishForTermination(choice: QuitChoice? = nil) async -> Bool {
        guard !isFinishingForQuit else { return false }
        isFinishingForQuit = true
        quitDrained = false
        let waitingForDelivery = state == .recording || state == .paused || state == .stopping || isDeviceRecording
        if showsQuitChoice {
            switch choice ?? quitChoice() {
            case .keepRecording:
                isFinishingForQuit = false
                return false
            case .discard where !isDeviceRecording:
                cancel()
            default:
                stop()
            }
        } else {
            stop()
        }
        let exporting = gifTask
        cancelGIF()
        await stopTask?.value
        if isDeviceRecording {
            await withCheckedContinuation { deviceCompletion = $0 }
        }
        await discardTask?.value
        await exporting?.value
        if waitingForDelivery && deliveryFailed {
            isFinishingForQuit = false
            return false
        }
        quitDrained = true
        return true
    }

    func resumeAfterFailedQuit() {
        quitDrained = false
        isFinishingForQuit = false
    }

    func showDeliveryFailureIfNeeded() {
        guard deliveryFailed, let errorMessage else { return }
        let alert = NSAlert()
        alert.messageText = text("scRecordingSaveFailedTitle")
        alert.informativeText = errorMessage
        alert.runModal()
    }

    func chooseOutputFolder() {
        guard !isBusy else { return }
        let chooser = NSOpenPanel()
        chooser.canChooseDirectories = true
        chooser.canChooseFiles = false
        chooser.canCreateDirectories = true
        chooser.allowsMultipleSelection = false
        chooser.directoryURL = ScreenRecordingOutput.folder(for: settings)
        if chooser.runModal() == .OK, !isBusy, let url = chooser.url {
            guard FileManager.default.isWritableFile(atPath: url.path) else {
                errorMessage = text("recFolderFailed")
                return
            }
            setOutputFolder(url)
            errorMessage = nil
        }
    }

    func openOutputFolder() {
        do {
            let folder = try ScreenRecordingOutput.prepareFolder(for: settings)
            if NSWorkspace.shared.open(folder) { return }
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        errorMessage = text("recFolderFailed")
    }

    var gifSource: URL? {
        guard let url = lastRecordingURL, ["mov", "mp4", "m4v"].contains(url.pathExtension.lowercased()) else { return nil }
        return url
    }

    func cancelGIF() {
        gifGeneration = UUID()
        gifTask?.cancel()
        gifTask = nil
        isConvertingGIF = false
        gifProgress = 0
    }

    func convertLastRecordingToGIF(range: Range<Double>? = nil) {
        guard !isConvertingGIF, !isBusy, let source = gifSource else { return }
        isConvertingGIF = true
        errorMessage = nil
        gifProgress = 0
        let id = UUID()
        gifGeneration = id
        let output = ScreenRecordingGIFConverter.unusedDestination(for: source)
        let plan = settings
        gifTask = Task { [weak self] in
            defer {
                if self?.gifGeneration == id {
                    self?.isConvertingGIF = false
                    self?.gifTask = nil
                }
            }
            do {
                let gif = try await ScreenRecordingGIFConverter.convert(
                    videoURL: source, outputURL: output, framesPerSecond: plan.gifFramesPerSecond,
                    maximumWidth: plan.gifMaximumWidth, range: range
                ) { [weak self] value in
                    Task { @MainActor in
                        guard let self, self.gifGeneration == id, self.isConvertingGIF else { return }
                        self.gifProgress = value
                    }
                }
                guard let self, self.gifGeneration == id, self.lastRecordingURL == source, !Task.isCancelled else { return }
                self.lastGIFURL = gif
                self.onCompleted?(gif, plan.showPreviewAfterRecord && self.isRuntimeActive && !self.isBusy)
            } catch {
                guard let self, self.gifGeneration == id, !Task.isCancelled else { return }
                self.errorMessage = self.localized(error)
            }
        }
    }

    func shutdown() {
        isRuntimeActive = false
        startGeneration = UUID()
        startTask?.cancel()
        startTask = nil
        // The delegate drains all writers before willTerminate. A second
        // lifecycle callback must never cancel a file that is being published.
        cancelGIF()
        stopObservingDevices()
        ScreenRecordingRangeBorder.shared.close()
        stopTimer()
        if isDeviceRecording { stopDeviceRecording() }
        if session != nil || stoppingSession != nil { return }
        state = .idle
        pauseStartedAt = nil
        accumulatedPauseDuration = 0
        unregisterAllHotKeys()
        closeAuxiliaryCaptureSurfaces()
    }

    // MARK: - Timer / auto stop

    private func startTimer() {
        timerTask?.cancel()
        timerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.state == .recording else { return }
                let elapsed = self.elapsedDuration(at: now())
                self.elapsedTime = elapsed
                // Timed auto stop: the configured minute value ends the
                // recording when the elapsed time passes it.
                let limit = self.activeSettings?.autoStopMinutes ?? 0
                if limit > 0, elapsed / 60 >= Double(limit) {
                    self.stop()
                    return
                }
            }
        }
    }

    private func elapsedDuration(at date: TimeInterval) -> TimeInterval {
        guard let startedAt else { return elapsedTime }
        let activePause = pauseStartedAt.map { max(0, date - $0) } ?? 0
        return max(0, date - startedAt - accumulatedPauseDuration - activePause)
    }

    private func stopTimer() {
        timerTask?.cancel()
        timerTask = nil
    }

    private func updateSettings(_ mutate: (inout ScreenRecordingSettings) -> Void) {
        mutate(&settings)
        persist?()
    }

    // MARK: - Hot key registration

    /// Hot key registration order: index 0 = primary toggle, then the
    /// secondary purposes in `ScreenRecordingHotKeyPurpose.allCases` order
    /// for every purpose with an assigned binding.
    private var hotKeyOrder: [ScreenRecordingHotKeyPurpose] {
        ScreenRecordingHotKeyPurpose.allCases.filter { settings.hotkeys[$0.rawValue] != nil }
    }

    private func acquireShortcut(_ binding: SmartCaptureShortcutBinding) -> Bool {
        if bindingsByID.values.contains(binding) { return true }
        nextShortcutID &+= 1
        let id = nextShortcutID
        let release: () -> Void
        if let registerShortcut {
            guard let acquired = registerShortcut(binding, id) else { return false }
            release = acquired
        } else {
            if hotKeyEventHandler == nil {
                var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                let context = ScreenRecordingShortcutContext(model: self)
                var handler: EventHandlerRef?
                guard InstallEventHandler(GetApplicationEventTarget(), screenRecordingCarbonEventHandler, 1, &eventType,
                                          Unmanaged.passUnretained(context).toOpaque(), &handler) == noErr,
                      let handler else { return false }
                shortcutContext = context
                hotKeyEventHandler = handler
            }
            var ref: EventHotKeyRef?
            guard RegisterEventHotKey(UInt32(binding.keyCode), ScreenRecordingCarbonHotKey.modifiers(for: binding),
                                      ScreenRecordingCarbonHotKey.id(for: id), GetApplicationEventTarget(),
                                      OptionBits(kEventHotKeyNoOptions), &ref) == noErr, let ref else { return false }
            release = { UnregisterEventHotKey(ref) }
        }
        bindingsByID[id] = binding
        unregisterByID[id] = release
        return true
    }

    func performRegisteredHotKey(id: UInt32) {
        guard let binding = bindingsByID[id] else { return }
        if settings.shortcut == binding { handleHotKey(index: 0) }
        else if let position = hotKeyOrder.firstIndex(where: { hotKey(for: $0) == binding }) {
            handleHotKey(index: position + 1)
        }
    }

    @discardableResult
    private func registerAllHotKeys() -> Bool {
        guard isRuntimeActive || registerShortcut != nil else { return true }
        let requested = [settings.shortcut] + hotKeyOrder.compactMap { hotKey(for: $0) }
        for (id, binding) in bindingsByID where !requested.contains(binding) {
            unregisterByID.removeValue(forKey: id)?()
            bindingsByID[id] = nil
        }
        var seen = Set<SmartCaptureShortcutBinding>()
        unavailableShortcuts = Set(requested.filter { binding in
            !seen.insert(binding).inserted || !binding.isValid || isShortcutInUse?(binding) == true
                || !SmartCaptureSystemShortcutDetector.conflicts(for: binding).isEmpty || !acquireShortcut(binding)
        })
        if !unavailableShortcuts.isEmpty {
            errorMessage = text("scShortcutRegistrationFailed")
        } else if errorMessage == text("scShortcutRegistrationFailed") {
            errorMessage = nil
        }
        return unavailableShortcuts.isEmpty
    }

    private func unregisterAllHotKeys() {
        for release in unregisterByID.values { release() }
        unregisterByID.removeAll()
        bindingsByID.removeAll()
        if let hotKeyEventHandler { RemoveEventHandler(hotKeyEventHandler) }
        hotKeyEventHandler = nil
        shortcutContext = nil
    }

    private func localized(_ error: Error) -> String {
        if let recordingError = error as? ScreenRecordingError {
            if case .streamFailed(let detail) = recordingError {
                return AppText.value(recordingError.messageKey, language: language, arguments: [detail])
            }
            return AppText.value(recordingError.messageKey, language: language)
        }
        if let conversionError = error as? ScreenRecordingGIFConverter.ConversionError {
            return AppText.value(conversionError.messageKey, language: language)
        }
        return AppText.value("scRecordingUnknownError", language: language)
    }
}
