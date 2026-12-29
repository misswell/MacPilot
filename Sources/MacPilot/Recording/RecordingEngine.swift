//
//  RecordingEngine.swift
//  MacPilot
//
//  The ScreenCaptureKit + AVAssetWriter session behind `ScreenRecordingModel`.
//  Constructed from the plans in `RecordingCapturePlanning` and
//  `RecordingOutputPlanning`, it runs the stream, feeds the writer inputs
//  (video, system audio, microphone), removes paused stretches from the
//  timeline, honors save-frame requests, gates frames while the system
//  presenter overlay transitions, and hands the finished file through the
//  audio mixer when a mixdown was requested.
//
//  Callbacks arrive on a private serial queue and are guarded by one lock
//  so the main-actor model can stop the stream without racing the final
//  video/audio samples.
//

import AVFoundation
import AppKit
import AudioToolbox
import CoreAudio
import CoreMedia
import CoreVideo
import OSLog
@preconcurrency import ScreenCaptureKit
import VideoToolbox

final class ScreenRecordingEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "ScreenRecordingEngine")

    private var stream: SCStream?
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput?
    private let systemAudioInput: AVAssetWriterInput?
    private let workURL: URL
    /// The file the finished recording is delivered under.
    private let finalURL: URL
    private let settings: ScreenRecordingSettings
    /// AppKit screen coordinates for the fixed display crop shown to the user.
    let capturedScreenRect: CGRect?
    private let audioEngine = AVAudioEngine()
    private let sleepAssertion = DisplaySleepAssertion()
    private let sampleQueue = DispatchQueue(label: "com.misswell.macpilot.screen-recording.samples", qos: .userInitiated)
    private let micSampleQueue = DispatchQueue(label: "com.misswell.macpilot.screen-recording.mic", qos: .userInitiated)
    /// PNG encoding for save-frame requests runs here so a slow encode
    /// never blocks sample delivery on the recording queue.
    private let frameSaveQueue = DispatchQueue(label: "com.misswell.macpilot.screen-recording.frames", qos: .utility)
    private let lock = NSLock()

    private var microphoneInput: AVAssetWriterInput?
    private var micCaptureSession: AVCaptureSession?
    private var didCaptureVideo = false
    private var didCaptureAudio = false
    private var streamFailure: Error?
    private var isTerminated = false
    private var isPaused = false
    private var pausedDuration = CMTime.zero
    private var pauseStartedAt: CMTime?
    private var lastVideoSample: CMSampleBuffer?
    private var lastAudioTime: [Int: CMTime] = [:]
    private var lastFrameClock: CMTime?
    private var lastFramePause = CMTime.zero
    private var stopClock: CMTime?
    private var droppedFrames = 0
    private var droppedAudio = 0
    private var lastSystemLevelAt = 0.0
    private var capturedMic = false
    private var capturedSystem = false
    private var overlayGeneration = 0
    private var firstSampleTime: CMTime?
    private var monitorStarted: CMTime?
    private(set) var magnifierBounds: CGRect?
    private var magnifierContext: CIContext?
    private var monitor: Task<Void, Never>?
    private var initialFrame: (SCContentFilter, SCStreamConfiguration)?
    private var lastMicrophoneTime: CMTime?
    private var consecutiveVideoDrops = 0
    private(set) var deliveryWarning: String?
    var interruptionHandler: (@Sendable (String) -> Void)?
    var systemAudioLevelHandler: (@Sendable (Float) -> Void)?
    private var language: AppLanguage = .system

    /// End timestamps of recently delivered frames; a frame whose end time
    /// is already in this window is a duplicate and gets dropped.

    // MARK: Presenter overlay

    private var presenterOverlayActive = false
    private var presenterOverlayReady = false
    private var presenterOverlayState = "OFF"
    private var presenterOverlaySafeDelay: Int { settings.presenterOverlaySafeDelay }

    /// Fired with `true` when the system presenter overlay takes over (the
    /// floating camera window should hide) and `false` when it ends.
    var presenterOverlayActivityHandler: (@MainActor (Bool) -> Void)?
    var frameSavedHandler: (@MainActor (URL) -> Void)?
    /// Live input level (0...1) for the floating controller meter. Reported
    /// at most ~10×/s from the microphone tap.
    var microphoneLevelHandler: (@Sendable (Float) -> Void)?
    private var lastMicrophoneLevelForwardAt: CFAbsoluteTime = 0

    // MARK: Frame saving


    private init(
        writer: AVAssetWriter,
        videoInput: AVAssetWriterInput?,
        systemAudioInput: AVAssetWriterInput?,
        workURL: URL,
        finalURL: URL,
        settings: ScreenRecordingSettings,
        capturedScreenRect: CGRect?
    ) {
        self.writer = writer
        self.videoInput = videoInput
        self.systemAudioInput = systemAudioInput
        self.workURL = workURL
        self.finalURL = finalURL
        self.settings = settings
        self.capturedScreenRect = capturedScreenRect
    }

    /// Wires the stream after construction because `SCStream` receives its
    /// delegate at initialization time and the engine is that delegate.
    fileprivate func attach(stream: SCStream) {
        self.stream = stream
    }

    private var isAudioOnly: Bool { settings.captureMode == .audio }

    // MARK: - Session construction

    /// Builds the stream and the writer for one recording. The microphone
    /// permission must already be granted when `settings.capturesMicrophone`
    /// is set; the model resolves that request before calling in.
    @MainActor
    static func makeSession(
        settings: ScreenRecordingSettings,
        captureRect: CGRect?,
        frontmostWindowOnly: Bool = false,
        target: RecordingTarget? = nil,
        language: AppLanguage = .english,
        onEncoderFallback: (@MainActor (ScreenRecordingVideoEncoder) -> Void)? = nil
    ) async throws -> ScreenRecordingEngine {
        var settings = settings
        let isAudioOnly = settings.captureMode == .audio
        let wantsSystemAudio = settings.capturesSystemAudio
        guard !isAudioOnly || wantsSystemAudio || settings.capturesMicrophone else {
            throw ScreenRecordingError.noAudioCaptured
        }
        var blueprint: ScreenRecordingCapturePlanner.Blueprint?
        var captureBounds: CGRect?
        var outputWidth = 2
        var outputHeight = 2
        if !isAudioOnly || wantsSystemAudio {
            guard CGPreflightScreenCaptureAccess() else { throw ScreenRecordingError.permissionRequired }
            let pinned = try target ?? RecordingTarget.resolve(mode: settings.captureMode, rect: captureRect, frontmost: frontmostWindowOnly)
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let plan = try ScreenRecordingCapturePlanner.blueprint(content: content, target: pinned, settings: settings)
            blueprint = plan
            if settings.captureMode == .area { captureBounds = captureRect }
            if settings.captureMode == .fullscreen {
                captureBounds = NSScreen.screens.first { $0.displayID == pinned.displayID }?.frame
            }
            if !isAudioOnly {
                let ratio = Double(plan.filter.pointPixelScale)
                let pixelScale = ratio.isFinite && ratio > 0 ? ratio : pinned.scale
                let scale = settings.highRes ? pixelScale : 1
                outputWidth = ScreenRecordingCodecPlanner.snapToEven(Int((plan.renderSize.width * scale).rounded()))
                outputHeight = ScreenRecordingCodecPlanner.snapToEven(Int((plan.renderSize.height * scale).rounded()))
                if settings.effectiveEncoder == .h264 && !supportsH264(width: outputWidth, height: outputHeight),
                   offerEncoderFallback(language: language) {
                    settings.encoder = .hevc
                    onEncoderFallback?(.hevc)
                }
            }
        }
        try Task.checkCancellation()
        let targets = try makeRecordingTargets(for: settings)
        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: targets.workURL, fileType: settings.recordingWorkType)
        } catch {
            throw ScreenRecordingError.writerCreationFailed
        }

        var videoInput: AVAssetWriterInput?
        if !isAudioOnly {
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: ScreenRecordingCodecPlanner.videoCompressionSettings(
                    width: outputWidth,
                    height: outputHeight,
                    framesPerSecond: settings.framesPerSecond,
                    encoder: settings.effectiveEncoder,
                    alphaEnabled: settings.withAlpha,
                    hdr: settings.recordHDR,
                    quality: settings.videoQuality
                )
            )
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw ScreenRecordingError.writerCreationFailed }
            writer.add(input)
            videoInput = input
        }

        let audioFormat = settings.recordingTrackFormat
        var systemAudioInput: AVAssetWriterInput?
        if wantsSystemAudio {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: ScreenRecordingCodecPlanner.audioCompressionSettings(
                    sampleRate: 48_000,
                    channels: 2,
                    format: audioFormat,
                    quality: settings.audioQuality
                )
            )
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw ScreenRecordingError.writerCreationFailed }
            writer.add(input)
            systemAudioInput = input
        }

        let engine = ScreenRecordingEngine(
            writer: writer, videoInput: videoInput, systemAudioInput: systemAudioInput,
            workURL: targets.workURL, finalURL: targets.finalURL, settings: settings,
            capturedScreenRect: settings.captureMode == .area ? captureRect : nil
        )
        engine.language = language
        engine.magnifierBounds = captureBounds
        if let blueprint {
            let configuration = makeStreamConfiguration(settings: settings, blueprint: blueprint,
                outputWidth: outputWidth, outputHeight: outputHeight, systemAudioEnabled: wantsSystemAudio)
            let stream = SCStream(filter: blueprint.filter, configuration: configuration, delegate: engine)
            engine.attach(stream: stream)
            if !isAudioOnly {
                engine.initialFrame = (blueprint.filter, configuration)
                try stream.addStreamOutput(engine, type: .screen, sampleHandlerQueue: engine.sampleQueue)
            }
            if wantsSystemAudio {
                try stream.addStreamOutput(engine, type: .audio, sampleHandlerQueue: engine.sampleQueue)
            }
        }
        return engine
    }

    /// Stream-level capture options derived from the settings: HDR adopts
    /// the system capture preset on macOS 15+, the pixel format/color space
    /// and background fill apply to video. Every frame interval has a positive timescale.
    private static func makeStreamConfiguration(
        settings: ScreenRecordingSettings,
        blueprint: ScreenRecordingCapturePlanner.Blueprint,
        outputWidth: Int,
        outputHeight: Int,
        systemAudioEnabled: Bool
    ) -> SCStreamConfiguration {
        let isAudioOnly = settings.captureMode == .audio
        let configuration: SCStreamConfiguration
        if !isAudioOnly, settings.recordHDR, #available(macOS 15.0, *) {
            configuration = SCStreamConfiguration(preset: .captureHDRStreamLocalDisplay)
        } else {
            configuration = SCStreamConfiguration()
        }
        configuration.width = outputWidth
        configuration.height = outputHeight
        if !isAudioOnly {
            if settings.recordHDR {
                // Capture HDR into a BT.2020 PQ container.
                configuration.colorSpaceName = CGColorSpace.itur_2100_PQ
                configuration.queueDepth = 8
            } else {
                configuration.pixelFormat = settings.pixelFormat.pixelFormat ?? kCVPixelFormatType_32BGRA
                configuration.colorSpaceName = CGColorSpace.sRGB
            }
            if let fill = ScreenRecordingCapturePlanner.backgroundFill(for: settings) {
                configuration.backgroundColor = fill
            }
            configuration.showsCursor = settings.showsCursor
            if let cropRect = blueprint.cropRect {
                configuration.sourceRect = cropRect
            }
        }
        configuration.capturesAudio = systemAudioEnabled
        configuration.excludesCurrentProcessAudio = true
        if systemAudioEnabled {
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
        }
        configuration.minimumFrameInterval = frameInterval(for: settings)
        return configuration
    }

    static func frameInterval(for settings: ScreenRecordingSettings) -> CMTime {
        CMTime(value: 1, timescale: CMTimeScale(settings.captureMode == .audio ? 1 : max(1, min(settings.framesPerSecond, 60))))
    }

    private static func makeRecordingTargets(for settings: ScreenRecordingSettings) throws -> (workURL: URL, finalURL: URL) {
        let folder = try ScreenRecordingOutput.prepareFolder(for: settings)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let timestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let baseName = "MacPilot-" + timestamp
        let containerExtension = settings.captureMode == .audio
            ? settings.audioFormat.fileExtension
            : settings.effectiveFormat.fileExtension

        let workExtension = settings.needsLosslessMix ? "mov" : containerExtension
        let workURL = folder.appendingPathComponent("\(baseName)-\(UUID().uuidString).recpart.\(workExtension)")
        var finalURL = folder.appendingPathComponent("\(baseName).\(containerExtension)")
        var suffix = 2
        while FileManager.default.fileExists(atPath: finalURL.path) {
            finalURL = folder.appendingPathComponent("\(baseName)-\(suffix).\(containerExtension)")
            suffix += 1
        }
        return (workURL, finalURL)
    }

    /// Checks that a hardware H.264 encoder can handle the requested size;
    /// offers a switch to HEVC (persisted through the model) when it can't.
    private static func supportsH264(width: Int, height: Int) -> Bool {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        // The probe session holds a hardware encoder and its buffers until it is
        // invalidated. Release it on both the success and failure paths; the
        // function only needs the status code.
        if let session {
            VTCompressionSessionInvalidate(session)
        }
        return status == noErr
    }

    @MainActor
    private static func offerEncoderFallback(language: AppLanguage) -> Bool {
        let alert = NSAlert()
        alert.messageText = AppText.value("scRecordingEncoderWarningTitle", language: language)
        alert.informativeText = AppText.value("scRecordingEncoderWarningBody", language: language)
        alert.addButton(withTitle: AppText.value("scRecordingEncoderWarningSwitch", language: language))
        alert.addButton(withTitle: AppText.value("scRecordingEncoderWarningContinue", language: language))
        alert.alertStyle = .critical
        return alert.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Lifecycle

    func start() async throws {
        if settings.capturesMicrophone {
            try startMicrophoneCapture()
        }
        try Task.checkCancellation()
        try await stream?.startCapture()
        requestInitialFrameIfNeeded()
        lock.withLock { monitorStarted = CMClockGetTime(CMClockGetHostTimeClock()) }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self else { return }
                self.checkRecordingHealth()
            }
        }
        if settings.preventSleep {
            sleepAssertion.acquire(reason: "MacPilot screen recording in progress")
        }
    }

    // Schedule the fallback without delaying health monitoring or the sleep assertion.
    private func requestInitialFrameIfNeeded() {
        if let (filter, configuration) = initialFrame, !lock.withLock({ didCaptureVideo }) {
            // Static windows may only report idle after stream setup. Use the
            // exact same filter and crop, and let a racing stream frame win.
            SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: configuration) { [weak self] sample, _ in
                guard let self, let sample, sample.imageBuffer != nil else { return }
                self.lock.withLock {
                    guard !self.isTerminated, !self.isPaused, !self.didCaptureVideo else { return }
                    let time = CMClockGetTime(CMClockGetHostTimeClock()) - self.pausedDuration
                    guard let frame = Self.copyFrame(sample, at: time) else { return }
                    self.appendFrameLocked(frame)
                }
            }
        }
        initialFrame = nil
    }

    func pause() {
        lock.lock()
        defer { lock.unlock() }
        guard !isTerminated, !isPaused else { return }
        isPaused = true
        pauseStartedAt = CMClockGetTime(CMClockGetHostTimeClock())
    }

    func resume() {
        lock.lock()
        defer { lock.unlock() }
        guard !isTerminated, isPaused else { return }
        if let pauseStartedAt {
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            pausedDuration = pausedDuration + CMTimeMaximum(.zero, now - pauseStartedAt)
            if lastMicrophoneTime != nil { lastMicrophoneTime = now }
        }
        self.pauseStartedAt = nil
        isPaused = false
    }

    func stop() async throws -> URL {
        guard beginTermination() else { throw ScreenRecordingError.notRecording }
        monitor?.cancel()
        stopMicrophoneCapture()
        if streamFailure == nil { try? await stream?.stopCapture() }
        else if let stream { Task { try? await stream.stopCapture() } }
        sleepAssertion.release()
        let writtenURL = try await finalizeWriting()
        return try await assembleOutput(writtenURL: writtenURL)
    }

    func cancel() async {
        let shouldTerminate = beginTermination()
        if shouldTerminate {
            stopMicrophoneCapture()
            try? await stream?.stopCapture()
        }
        sleepAssertion.release()
        discardIncompleteRecording()
    }

    /// Synchronous best-effort teardown for app termination. `willTerminate`
    /// returns straight into `exit()`, so the writer and partial file are
    /// released synchronously. When a feature is switched off without exiting,
    /// the stream stop also runs so its capture resources are released.
    func cancelImmediately() {
        let shouldTerminate = beginTermination()
        if shouldTerminate {
            stopMicrophoneCapture()
        }
        if let stream {
            Task { try? await stream.stopCapture() }
        }
        sleepAssertion.release()
        discardIncompleteRecording()
    }

    private func discardIncompleteRecording() {
        // A completed writer may still have a recoverable file after a
        // delivery error. Only discard unfinished work during teardown.
        guard writer.status != .completed else { return }
        if writer.status == .writing { writer.cancelWriting() }
        try? FileManager.default.removeItem(at: workURL)
    }

    private func beginTermination() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !isTerminated else { return false }
        isTerminated = true
        monitor?.cancel()
        stopClock = pauseStartedAt ?? CMClockGetTime(CMClockGetHostTimeClock())
        return true
    }

    /// The chosen name may have been taken while we were recording.
    /// Publish without replacing it, keeping the original for recovery.
    static func moveWorkFileToFinal(_ workURL: URL, to finalURL: URL, mixedURL: URL? = nil) throws -> URL {
        do {
            try FileManager.default.moveItem(at: mixedURL ?? workURL, to: finalURL)
        } catch {
            throw ScreenRecordingError.streamFailed("\(error.localizedDescription) (\(workURL.path))")
        }
        if mixedURL != nil { try? FileManager.default.removeItem(at: workURL) }
        return finalURL
    }

    // MARK: - Frame saving

    /// Snapshot the last successfully written frame, including while paused.
    /// Keeping a single sample also bounds ScreenCaptureKit surface retention.
    func requestFrameSave(completion: @escaping (URL?) -> Void) {
        let frame = lock.withLock { isTerminated ? nil : lastVideoSample?.imageBuffer }
        guard let frame else { completion(nil); return }
        nonisolated(unsafe) let image = frame
        nonisolated(unsafe) let handler = completion
        let settings = settings
        frameSaveQueue.async { [weak self] in
            let url = Self.writeFramePNG(from: image, settings: settings)
            Task { @MainActor in
                handler(url)
                if let url { self?.frameSavedHandler?(url) }
            }
        }
    }

    /// Use only the accepted filtered recording frame. A second screen
    /// capture could expose a blocked app, another display or a hidden desktop.
    func magnifiedImage(at point: CGPoint) async -> CGImage? {
        guard let bounds = magnifierBounds, bounds.contains(point), bounds.width > 0, bounds.height > 0 else { return nil }
        return await withCheckedContinuation { continuation in
            frameSaveQueue.async {
                guard let frame = self.lock.withLock({ self.lastVideoSample?.imageBuffer }) else {
                    continuation.resume(returning: nil)
                    return
                }
                let image = CIImage(cvPixelBuffer: frame)
                let scaleX = image.extent.width / bounds.width
                let scaleY = image.extent.height / bounds.height
                let region = CGRect(x: (point.x - bounds.minX - 67) * scaleX,
                                    y: (point.y - bounds.minY - 58) * scaleY,
                                    width: 134 * scaleX, height: 116 * scaleY)
                let context = self.magnifierContext ?? CIContext()
                self.magnifierContext = context
                continuation.resume(returning: context.createCGImage(image, from: region))
            }
        }
    }

    // MARK: - Microphone

    /// Records the microphone onto its own track. The default device uses
    /// an AVAudioEngine input tap (with voice processing for echo
    /// cancellation and the configured ducking level); a named device is
    /// captured through AVCaptureAudioDataOutput. Never substitute a
    /// different device or silently start without the requested track.
    private func startMicrophoneCapture() throws {
        let audioFormat = settings.recordingTrackFormat

        func makeWriterInput(sampleRate: Int, channels: Int) -> AVAssetWriterInput {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: ScreenRecordingCodecPlanner.audioCompressionSettings(
                    sampleRate: sampleRate,
                    channels: channels,
                    format: audioFormat,
                    quality: settings.audioQuality
                )
            )
            input.expectsMediaDataInRealTime = true
            return input
        }

        func registerWriterInput(_ input: AVAssetWriterInput) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard writer.canAdd(input) else {
                Self.logger.error("Microphone track could not be added to the writer")
                return false
            }
            writer.add(input)
            microphoneInput = input
            return true
        }

        if settings.microphoneDeviceName != "default" {
            let devices = ScreenRecordingDeviceDiscovery.availableMicrophones()
            guard let id = Self.microphoneID(settings.microphoneDeviceName, devices: devices.map { ($0.uniqueID, $0.localizedName) }),
                  let device = devices.first(where: { $0.uniqueID == id }) else {
                throw ScreenRecordingError.deviceNotFound
            }
            // Named device: AVCaptureSession path.
            let session = AVCaptureSession()
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                throw ScreenRecordingError.deviceNotFound
            }
            session.addInput(input)
            let output = AVCaptureAudioDataOutput()
            output.setSampleBufferDelegate(self, queue: micSampleQueue)
            guard session.canAddOutput(output) else {
                throw ScreenRecordingError.writerCreationFailed
            }
            session.addOutput(output)
            guard let format = CMAudioFormatDescriptionGetStreamBasicDescription(device.activeFormat.formatDescription)?.pointee,
                  format.mSampleRate.isFinite, format.mSampleRate >= 8000, format.mChannelsPerFrame > 0 else {
                throw ScreenRecordingError.noAudioCaptured
            }
            let writerInput = makeWriterInput(sampleRate: Int(format.mSampleRate), channels: min(2, Int(format.mChannelsPerFrame)))
            guard registerWriterInput(writerInput) else { throw ScreenRecordingError.writerCreationFailed }
            micCaptureSession = session
            session.startRunning()
            guard session.isRunning else { throw ScreenRecordingError.noAudioCaptured }
            return
        }

        let input = audioEngine.inputNode
        if settings.microphoneEchoCancellation {
            try input.setVoiceProcessingEnabled(true)
            configureDucking(for: input)
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate >= 8_000, format.channelCount > 0 else {
            throw ScreenRecordingError.noAudioCaptured
        }
        let writerInput = makeWriterInput(sampleRate: Int(format.sampleRate), channels: min(2, Int(format.channelCount)))
        guard registerWriterInput(writerInput) else { throw ScreenRecordingError.writerCreationFailed }

        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, time in
            guard let self else { return }
            guard let sample = buffer.hostClockSampleBuffer(at: time) else { return }
            self.handleMicrophoneSample(sample)
        }
        do {
            try audioEngine.start()
        } catch {
            Self.logger.error("Microphone engine failed to start: \(error.localizedDescription, privacy: .public)")
            input.removeTap(onBus: 0)
            lock.lock()
            microphoneInput = nil
            lock.unlock()
            throw error
        }
    }

    /// Ducks the system ("other") audio while the voice-processed
    /// microphone is live, at the configured strength.
    private func configureDucking(for node: AVAudioInputNode) {
        guard settings.microphoneEchoCancellation, let audioUnit = node.audioUnit else { return }
        let level: AUVoiceIOOtherAudioDuckingLevel
        switch settings.audioDuckingLevel {
        case .min: level = .min
        case .mid: level = .mid
        case .max: level = .max
        }
        var configuration = AUVoiceIOOtherAudioDuckingConfiguration()
        configuration.mEnableAdvancedDucking = true
        configuration.mDuckingLevel = level
        let status = withUnsafePointer(to: &configuration) { pointer in
            AudioUnitSetProperty(
                audioUnit,
                kAUVoiceIOProperty_OtherAudioDuckingConfiguration,
                kAudioUnitScope_Global,
                0,
                pointer,
                UInt32(MemoryLayout<AUVoiceIOOtherAudioDuckingConfiguration>.size)
            )
        }
        if status != noErr {
            Self.logger.debug("Ducking level property not applied: \(status)")
        }
    }

    static func microphoneRMS(of buffer: AVAudioPCMBuffer) -> Float {
        guard let sample = buffer.hostClockSampleBuffer() else { return 0 }
        return RecordingAudioSample.level(sample)
    }

    static func microphoneID(_ requested: String, devices: [(id: String, name: String)]) -> String? {
        if devices.contains(where: { $0.id == requested }) { return requested }
        let matches = devices.filter { $0.name == requested }
        return matches.count == 1 ? matches.first?.id : nil
    }

    private func recordFailureLocked(_ error: Error) {
        guard !isTerminated, streamFailure == nil else { return }
        streamFailure = error
        interruptionHandler?(message(error))
    }

    private func message(_ error: Error) -> String {
        if let capture = error as? ScreenRecordingError {
            if case .streamFailed(let reason) = capture { return reason }
            return AppText.value(capture.messageKey, language: language)
        }
        return error.localizedDescription
    }

    private func checkRecordingHealth() {
        let free = try? workURL.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        lock.withLock {
            guard !isTerminated, !isPaused, let monitorStarted else { return }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if let bytes = free?.volumeAvailableCapacityForImportantUsage, bytes < 32 * 1024 * 1024 {
                recordFailureLocked(ScreenRecordingError.streamFailed(AppText.value("recNoStorage", language: language)))
            } else if writer.status == .failed {
                recordFailureLocked(writer.error ?? ScreenRecordingError.writerCreationFailed)
            } else if settings.capturesMicrophone, (now - (lastMicrophoneTime ?? monitorStarted)).seconds > 6 {
                recordFailureLocked(ScreenRecordingError.noAudioCaptured)
            } else if !isAudioOnly && !didCaptureVideo && (now - monitorStarted).seconds > 10 {
                recordFailureLocked(ScreenRecordingError.noVideoFrames)
            } else if isAudioOnly && !didCaptureAudio && (now - monitorStarted).seconds > 10 {
                recordFailureLocked(ScreenRecordingError.noAudioCaptured)
            }
        }
    }

    private func beginWritingLocked(at pts: CMTime) -> Bool {
        guard pts.isNumeric, streamFailure == nil else { return false }
        if let firstSampleTime { return pts >= firstSampleTime }
        guard writer.startWriting() else {
            recordFailureLocked(writer.error ?? ScreenRecordingError.writerCreationFailed)
            return false
        }
        writer.startSession(atSourceTime: pts)
        firstSampleTime = pts
        return true
    }

    private func handleMicrophoneSample(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock {
            guard !isTerminated, !isPaused, let microphoneInput,
                  let sample = sampleBufferRetimed(sampleBuffer, shiftingBy: pausedDuration) else { return }
            appendAudioLocked(sample, to: microphoneInput, microphone: true)
        }
    }

    private func appendAudioLocked(_ sample: CMSampleBuffer, to input: AVAssetWriterInput, microphone: Bool) {
        let pts = sample.presentationTimeStamp
        let track = microphone ? 1 : 0
        guard sample.numSamples > 0, sample.isValid, beginWritingLocked(at: pts) else { return }
        guard input.isReadyForMoreMediaData, lastAudioTime[track].map({ pts > $0 }) ?? true else {
            droppedAudio += 1
            return
        }
        guard input.append(sample) else {
            recordFailureLocked(writer.error ?? ScreenRecordingError.noAudioCaptured)
            return
        }
        didCaptureAudio = true
        lastAudioTime[track] = pts
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if microphone {
            capturedMic = true
            lastMicrophoneTime = now
            if now.seconds - lastMicrophoneLevelForwardAt > 0.1 {
                lastMicrophoneLevelForwardAt = now.seconds
                microphoneLevelHandler?(RecordingAudioSample.level(sample))
            }
        } else {
            capturedSystem = true
            if now.seconds - lastSystemLevelAt > 0.1 {
                lastSystemLevelAt = now.seconds
                systemAudioLevelHandler?(RecordingAudioSample.level(sample))
            }
        }
    }

    private func stopMicrophoneCapture() {
        lock.lock()
        let hadMicrophone = microphoneInput != nil
        if writer.status == .writing { microphoneInput?.markAsFinished() }
        microphoneInput = nil
        lock.unlock()
        guard hadMicrophone else { return }
        if let captureSession = micCaptureSession {
            if captureSession.isRunning { captureSession.stopRunning() }
            micCaptureSession = nil
        } else {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
    }

    // MARK: - Stream output

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        lock.lock()
        defer { lock.unlock() }
        guard !isTerminated, !isPaused, streamFailure == nil,
              let sampleBuffer = sampleBufferRetimed(sampleBuffer, shiftingBy: pausedDuration) else { return }

        switch type {
        case .screen:
            guard !isAudioOnly else { return }
            guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let attachments = attachmentsArray.first else { return }
            guard let statusRawValue = attachments[SCStreamFrameInfo.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRawValue),
                  status == .complete else { return }

            let timestamp = sampleBuffer.presentationTimeStamp
            guard timestamp.isNumeric, sampleBuffer.imageBuffer != nil else { return }

            // While the system presenter overlay transitions between its
            // states, frames are dropped until the overlay is ready.
            if #available(macOS 14.2, *), let rect = attachments[.presenterOverlayContentRect] as? [String: Any] {
                let overlayState = Self.presenterOverlayState(for: rect)
                if overlayState != presenterOverlayState {
                    deferOverlayLocked()
                    presenterOverlayState = overlayState
                }
                if presenterOverlayActive && !presenterOverlayReady { return }
            }

            appendFrameLocked(sampleBuffer)
        case .audio:
            if let systemAudioInput { appendAudioLocked(sampleBuffer, to: systemAudioInput, microphone: false) }
        case .microphone:
            break
        @unknown default:
            break
        }
    }

    private func appendFrameLocked(_ sampleBuffer: CMSampleBuffer) {
        guard let videoInput else { return }
        let timestamp = sampleBuffer.presentationTimeStamp
        if let lastVideoSample, timestamp <= lastVideoSample.presentationTimeStamp { return }
        guard beginWritingLocked(at: timestamp) else { return }
        guard videoInput.isReadyForMoreMediaData else {
            droppedFrames += 1
            consecutiveVideoDrops += 1
            if consecutiveVideoDrops > settings.framesPerSecond * 3 {
                recordFailureLocked(writer.error ?? ScreenRecordingError.writerCreationFailed)
            }
            return
        }
        guard videoInput.append(sampleBuffer) else {
            recordFailureLocked(writer.error ?? ScreenRecordingError.writerCreationFailed)
            return
        }
        consecutiveVideoDrops = 0
        didCaptureVideo = true
        lastVideoSample = sampleBuffer
        lastFrameClock = CMClockGetTime(CMClockGetHostTimeClock())
        lastFramePause = pausedDuration
    }

    static func copyFrame(_ sample: CMSampleBuffer, at time: CMTime) -> CMSampleBuffer? {
        guard time.isNumeric else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var result: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sample,
                sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleBufferOut: &result) == noErr else { return nil }
        return result
    }

    /// Classifies the presenter overlay content rect: X == ∞ means the
    /// overlay turned off, X == 0 the small tile, anything else the large
    /// tile.
    @available(macOS 14.2, *)
    private static func presenterOverlayState(for rect: [String: Any]) -> String {
        let x = rect["X"] as? CGFloat
        if x == .infinity { return "OFF" }
        if x == 0.0 { return "Small" }
        if x != nil { return "Big" }
        return "OFF"
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        defer { lock.unlock() }
        guard !isTerminated else { return }
        recordFailureLocked(error)
    }

    // MARK: Presenter overlay lifecycle

    private func deferOverlayLocked() {
        overlayGeneration &+= 1
        let generation = overlayGeneration
        presenterOverlayReady = presenterOverlaySafeDelay == 0
        guard !presenterOverlayReady else { return }
        sampleQueue.asyncAfter(deadline: .now() + TimeInterval(presenterOverlaySafeDelay)) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard self.overlayGeneration == generation, !self.isTerminated else { return }
                self.presenterOverlayReady = true
            }
        }
    }

    func outputVideoEffectDidStart(for stream: SCStream) {
        lock.lock()
        presenterOverlayActive = true
        deferOverlayLocked()
        lock.unlock()
        Task { @MainActor [weak self] in
            self?.presenterOverlayActivityHandler?(true)
        }
    }

    func outputVideoEffectDidStop(for stream: SCStream) {
        lock.lock()
        presenterOverlayActive = false
        overlayGeneration &+= 1
        presenterOverlayReady = false
        presenterOverlayState = "OFF"
        lock.unlock()
        Task { @MainActor [weak self] in
            self?.presenterOverlayActivityHandler?(false)
        }
    }

    // MARK: - Frame writing

    /// Writes the frame to "<folder>/Capturing at <date>.png". HDR captures
    /// go through a 10-bit PNG pipeline with a +1 EV adjustment.
    private static func writeFramePNG(from imageBuffer: CVPixelBuffer, settings: ScreenRecordingSettings) -> URL? {
        let folder = ScreenRecordingOutput.folder(for: settings)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withDashSeparatorInDate, .withColonSeparatorInTime]
        let timestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = folder.appendingPathComponent("Capturing at \(timestamp)-\(UUID().uuidString).png")
        let ciImage = CIImage(cvPixelBuffer: imageBuffer)
        let context = CIContext()
        do {
            if settings.recordHDR {
                let exposed = ciImage.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.0])
                let colorSpace = CGColorSpace(name: CGColorSpace.itur_2100_PQ) ?? CGColorSpaceCreateDeviceRGB()
                if #available(macOS 14.0, *) {
                    try context.writePNGRepresentation(of: exposed, to: url, format: .RGB10, colorSpace: colorSpace)
                } else {
                    try context.writePNGRepresentation(of: exposed, to: url, format: .RGBA8, colorSpace: colorSpace)
                }
            } else {
                guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
                let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                guard let tiff = image.tiffRepresentation,
                      let rep = NSBitmapImageRep(data: tiff),
                      let png = rep.representation(using: .png, properties: [:]) else { return nil }
                try png.write(to: url)
            }
            return url
        } catch {
            Self.logger.error("Could not save frame: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Finishing

    private func finalizeWriting() async throws -> URL {
        do {
            try finishInputs()
        } catch {
            if !didCaptureVideo && !didCaptureAudio {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: workURL)
            } else {
                throw ScreenRecordingError.streamFailed("\(message(error)) (\(workURL.path))")
            }
            throw error
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.writer.finishWriting {
                if self.writer.status != .completed {
                    let detail = self.writer.error?.localizedDescription ?? self.message(ScreenRecordingError.writerCreationFailed)
                    continuation.resume(throwing: ScreenRecordingError.streamFailed("\(detail) (\(self.workURL.path))"))
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
        return workURL
    }

    private func finishInputs() throws {
        lock.lock()
        defer { lock.unlock() }
        guard writer.status == .writing else {
            if let error = writer.error ?? streamFailure { throw error }
            throw isAudioOnly ? ScreenRecordingError.noAudioCaptured : ScreenRecordingError.noVideoFrames
        }
        if isAudioOnly {
            guard didCaptureAudio else { throw ScreenRecordingError.noAudioCaptured }
        } else if !didCaptureVideo {
            guard didCaptureAudio else { throw ScreenRecordingError.noVideoFrames }
            warn(message(ScreenRecordingError.noVideoFrames))
        }
        if (settings.capturesMicrophone && !capturedMic) || (settings.capturesSystemAudio && !capturedSystem) {
            warn(AppText.value("recMissingTrack", language: language))
        }
        if droppedAudio + droppedFrames > 0 {
            warn(AppText.value("recDropped", language: language, droppedFrames, droppedAudio))
        }
        if let lastVideoSample, let lastFrameClock, let stopClock, let videoInput {
            let delta = stopClock - lastFrameClock - (pausedDuration - lastFramePause)
            let step = Self.frameInterval(for: settings)
            if delta > step {
                let end = lastVideoSample.presentationTimeStamp + delta
                if !videoInput.isReadyForMoreMediaData ||
                    Self.copyFrame(lastVideoSample, at: end - step).map({ videoInput.append($0) }) != true {
                    warn(AppText.value("recTailFailed", language: language))
                }
                let lastAudio = lastAudioTime.values.max() ?? .zero
                if end > lastAudio && writer.status == .writing { writer.endSession(atSourceTime: end) }
            }
        }
        lastVideoSample = nil
        videoInput?.markAsFinished()
        systemAudioInput?.markAsFinished()
        microphoneInput?.markAsFinished()
    }

    // MARK: - Output assembly

    private func warn(_ message: String) {
        deliveryWarning = [deliveryWarning, message].compactMap { $0 }.joined(separator: "\n")
    }

    private func assembleOutput(writtenURL: URL) async throws -> URL {
        let mix = settings.capturesMicrophone && settings.capturesSystemAudio && (settings.remuxAudio || settings.needsLosslessMix)
        guard mix else { return try Self.moveWorkFileToFinal(writtenURL, to: finalURL) }
        let container: AVFileType = isAudioOnly ? settings.audioFormat.fileType : settings.effectiveFormat.fileType
        let mixedURL = finalURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString)").appendingPathExtension(finalURL.pathExtension)
        defer { try? FileManager.default.removeItem(at: mixedURL) }
        let result = await ScreenRecordingAudioMixer.mixAndRemux(inputURL: writtenURL, outputURL: mixedURL,
            container: container, format: isAudioOnly ? settings.audioFormat : .aac, quality: settings.audioQuality)
        switch result {
        case .success:
            return try Self.moveWorkFileToFinal(writtenURL, to: finalURL, mixedURL: mixedURL)
        case .failure:
            warn(AppText.value("recMixFailed", language: language))
            let url = settings.needsLosslessMix ? finalURL.deletingPathExtension().appendingPathExtension("mov") : finalURL
            return try Self.moveWorkFileToFinal(writtenURL, to: url)
        }
    }
}

// MARK: - Named-device microphone capture

extension ScreenRecordingEngine: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        handleMicrophoneSample(sampleBuffer)
    }
}
