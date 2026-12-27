//
//  RecordingMobileRecorder.swift
//  MacPilot
//
//  iPhone/iPad screen recording: a floating preview window plus an
//  AVCaptureSession with an AVCaptureMovieFileOutput whose encoder and
//  container come from the recording settings. The device's audio
//  connection is removed so only the screen content is written.
//

import AVFoundation
import AppKit
import OSLog

@MainActor
final class ScreenRecordingMobileRecorder: NSObject {
    private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "ScreenRecordingMobileRecorder")

    static let previewWindowTitle = "iDevice Overlayer"

    private var runner: RecordingDeviceSessionRunner?
    private var movieOutput: AVCaptureMovieFileOutput?
    private var previewWindow: NSPanel?
    private var previewID: String?
    private var previewClosedHandler: (() -> Void)?
    private var recording = MobileRecordingLifecycle()
    private var recordingDelegate: MobileRecordingDelegate?
    private var destination: URL?
    private var stopDeadline: Task<Void, Never>?
    private var recordingID: UUID?
    var language: AppLanguage = .system
    private(set) var lastError: String?
    private(set) var previewReady = false

    func showPreview(named id: String, onClosed: @escaping () -> Void) {
        guard !recording.isActive else { return }
        closePreview()
        lastError = nil
        ScreenRecordingDeviceDiscovery.enableMobileDeviceScreenCapture()
        let session = AVCaptureSession()
        if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
        guard let device = ScreenRecordingDeviceDiscovery.availableMobileDevices().first(where: { $0.uniqueID == id }),
              let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            lastError = AppText.value("recCameraFailed", language: language)
            onClosed()
            return
        }
        session.addInput(input)
        let output = AVCaptureMovieFileOutput()
        guard session.canAddOutput(output) else {
            lastError = AppText.value("scRecordingWriterFailed", language: language)
            onClosed()
            return
        }
        session.addOutput(output)
        movieOutput = output
        previewID = id
        let runner = RecordingDeviceSessionRunner(session)
        self.runner = runner

        let panel = NSPanel(
            contentRect: NSRect(x: 200, y: 200, width: 300, height: 500),
            styleMask: [.fullSizeContentView, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = Self.previewWindowTitle
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.backgroundColor = .clear
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true

        let container = CameraPreviewContainerView(frame: NSRect(x: 0, y: 0, width: 300, height: 500))
        container.configure(session: session, mirrored: false, showPlaceholder: true, language: language)
        container.wantsLayer = true
        container.layer?.cornerRadius = 5
        container.layer?.masksToBounds = true
        let closeButton = NSButton(title: "", target: self, action: #selector(closePreviewWindow))
        closeButton.bezelStyle = .circular
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: AppText.value("cancel", language: language))
        closeButton.isBordered = false
        closeButton.frame = NSRect(x: 264, y: 8, width: 24, height: 24)
        container.addSubview(closeButton)
        panel.contentView = container
        panel.center()
        panel.orderFront(nil)
        previewWindow = panel
        previewClosedHandler = onClosed
        runner.start { [weak self] started in
            guard let self, self.runner === runner else { return }
            guard started else {
                self.lastError = AppText.value("recCameraFailed", language: self.language)
                self.closePreview()
                return
            }
            self.previewReady = true
            (self.previewWindow?.contentView as? CameraPreviewContainerView)?.hidePlaceholder()
        }
    }

    @objc private func closePreviewWindow() { closePreview() }

    func closePreview() {
        previewWindow?.close()
        previewWindow = nil
        if !recording.isActive {
            runner?.stop()
            runner = nil
            movieOutput = nil
            previewReady = false
            previewID = nil
        }
        let handler = previewClosedHandler
        previewClosedHandler = nil
        handler?()
    }

    func startRecording(named id: String, settings: ScreenRecordingSettings,
                        onCompleted: @escaping (URL?) -> Void) -> Bool {
        guard !recording.isActive else { return false }
        lastError = nil
        guard previewID == id, previewReady, let output = movieOutput,
              let video = output.connection(with: .video), video.isEnabled else {
            lastError = AppText.value("recDeviceStarting", language: language)
            return false
        }
        // Keep the device's own muxed audio. Never substitute a Mac microphone.
        if output.connection(with: .audio)?.isEnabled != true {
            lastError = AppText.value("recDeviceSilent", language: language)
        }
        let codec: AVVideoCodecType = settings.effectiveEncoder == .hevc ? .hevc : .h264
        output.setOutputSettings([AVVideoCodecKey: codec], for: video)
        let folder: URL
        do { folder = try ScreenRecordingOutput.prepareFolder(for: settings) }
        catch { lastError = error.localizedDescription; return false }
        // AVCaptureMovieFileOutput always writes a QuickTime movie.
        let url = folder.appendingPathComponent("MacPilot-\(UUID().uuidString).mov")
        guard let token = recording.begin(onCompleted) else { return false }
        let delegate = MobileRecordingDelegate { [weak self] url, error in
            Task { @MainActor in self?.handleRecordingFinished(id: token, url: url, error: error) }
        }
        recordingDelegate = delegate
        recordingID = token
        destination = url
        output.startRecording(to: url, recordingDelegate: delegate)
        return true
    }

    func stopRecording() {
        guard let output = movieOutput, recording.requestStop(), let id = recordingID, let destination else { return }
        output.stopRecording()
        stopDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.handleRecordingFinished(id: id, url: destination, error: ScreenRecordingError.writerCreationFailed)
        }
    }

    private func handleRecordingFinished(id: UUID, url: URL, error: Error?) {
        guard let complete = recording.finish(id) else { return }
        stopDeadline?.cancel()
        stopDeadline = nil
        recordingDelegate = nil
        recordingID = nil
        destination = nil
        closePreview()
        guard FileManager.default.fileExists(atPath: url.path) else {
            lastError = error?.localizedDescription ?? AppText.value("scRecordingWriterFailed", language: language)
            complete(nil)
            return
        }
        Task { @MainActor [weak self] in
            let asset = AVURLAsset(url: url)
            let duration = try? await asset.load(.duration)
            let tracks = try? await asset.loadTracks(withMediaType: .video)
            guard let self else { complete(nil); return }
            if let duration, duration.isNumeric, duration > .zero, tracks?.isEmpty == false {
                if let error {
                    self.lastError = error.localizedDescription
                } else if (try? await asset.loadTracks(withMediaType: .audio).isEmpty) != false {
                    self.lastError = AppText.value("recDeviceSilent", language: self.language)
                }
                complete(url)
            } else {
                self.lastError = AppText.value("recDeviceFailed", language: self.language, url.path)
                complete(nil)
            }
        }
    }
}

/// A stop is a request. The output owns the file until the delegate
/// reports success or failure. Only the current session can complete it.
@MainActor
struct MobileRecordingLifecycle {
    private var activeID: UUID?
    private var completion: ((URL?) -> Void)?
    private var stopping = false
    var isActive: Bool { activeID != nil }

    mutating func begin(_ completion: @escaping (URL?) -> Void) -> UUID? {
        guard !isActive else { return nil }
        let id = UUID()
        activeID = id
        self.completion = completion
        stopping = false
        return id
    }

    mutating func requestStop() -> Bool {
        guard isActive, !stopping else { return false }
        stopping = true
        return true
    }

    mutating func finish(_ id: UUID) -> ((URL?) -> Void)? {
        guard activeID == id else { return nil }
        activeID = nil
        defer { completion = nil }
        return completion
    }
}

/// Non-isolated shim that forwards AVCaptureFileOutputRecordingDelegate
/// callbacks onto the main actor (the recorder owns AppKit windows).
final class MobileRecordingDelegate: NSObject, AVCaptureFileOutputRecordingDelegate, @unchecked Sendable {
    private let handler: @Sendable (URL, Error?) -> Void

    init(handler: @escaping @Sendable (URL, Error?) -> Void) {
        self.handler = handler
    }

    func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        handler(outputFileURL, error)
    }
}
