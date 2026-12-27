import AVFoundation
import ImageIO
import Testing
@testable import MacPilot

/// Local synthetic signals only. No display, microphone, camera or TCC access.
struct RecordingDeliveryTests {
    static func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    static func fixture(_ url: URL, video: Bool, type: AVFileType) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: type)
        let inputs = (0..<2).map { _ in
            AVAssetWriterInput(mediaType: .audio, outputSettings: ScreenRecordingCodecPlanner.audioCompressionSettings(
                sampleRate: 48000, channels: 1, format: .aac, quality: .normal))
        }
        inputs[1].marksOutputTrackAsEnabled = false
        for input in inputs {
            try #require(writer.canAdd(input))
            writer.add(input)
        }
        let movie = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 96, AVVideoHeightKey: 64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: movie, sourcePixelBufferAttributes: nil)
        if video { writer.add(movie) }
        guard writer.startWriting() else { throw writer.error ?? ScreenRecordingError.writerCreationFailed }
        writer.startSession(atSourceTime: .zero)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        for index in 0..<50 {
            for (channel, input) in inputs.enumerated() {
                let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
                pcm.frameLength = 960
                let data = try #require(pcm.floatChannelData?[0])
                let frequency = channel == 0 ? 440.0 : 880.0
                for sample in 0..<960 {
                    let seconds = Double(index * 960 + sample) / 48000
                    data[sample] = Float(0.3 * sin(2 * Double.pi * frequency * seconds))
                }
                let raw = try #require(pcm.hostClockSampleBuffer())
                let sample = try #require(sampleBufferRetimed(raw, shiftingBy:
                    raw.presentationTimeStamp - CMTime(value: Int64(index), timescale: 50)))
                try await ready(input)
                guard input.append(sample) else { throw writer.error ?? ScreenRecordingError.noAudioCaptured }
            }
            if video && index % 5 == 0 {
                var pixel: CVPixelBuffer?
                CVPixelBufferCreate(nil, 96, 64, kCVPixelFormatType_32BGRA, nil, &pixel)
                let frame = try #require(pixel)
                CVPixelBufferLockBaseAddress(frame, [])
                memset(CVPixelBufferGetBaseAddress(frame), Int32(100 + index), CVPixelBufferGetDataSize(frame))
                CVPixelBufferUnlockBaseAddress(frame, [])
                try await ready(movie)
                try #require(adaptor.append(frame, withPresentationTime: CMTime(value: Int64(index), timescale: 50)))
            }
        }
        inputs.forEach { $0.markAsFinished() }
        if video { movie.markAsFinished() }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? ScreenRecordingError.writerCreationFailed }
    }

    static func ready(_ input: AVAssetWriterInput) async throws {
        for _ in 0..<500 {
            if input.isReadyForMoreMediaData { return }
            try await Task.sleep(for: .milliseconds(2))
        }
        throw ScreenRecordingError.writerCreationFailed
    }

    static func verifyFrequencies(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let pcm = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 48000))
        try file.read(into: pcm)
        let data = try #require(pcm.floatChannelData?[0])
        let count = Int(pcm.frameLength)
        try #require(count > 20000)
        func strength(_ frequency: Double) -> Double {
            var real = 0.0, imaginary = 0.0
            let step = 2 * Double.pi * frequency / file.processingFormat.sampleRate
            for i in 0..<count {
                real += Double(data[i]) * cos(Double(i) * step)
                imaginary += Double(data[i]) * sin(Double(i) * step)
            }
            return hypot(real, imaginary) / Double(count)
        }
        #expect(strength(440) > 0.02)
        #expect(strength(880) > 0.02)
        #expect(strength(1250) < 0.01)
    }

    @Test func dualAudioMixContainsBothSourcesInOneTrack() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("input.m4a")
        try await Self.fixture(source, video: false, type: .m4a)
        for format in ScreenRecordingAudioFormat.allCases {
            let result = folder.appendingPathComponent("mixed-\(format.rawValue).\(format.fileExtension)")
            let mixed = await ScreenRecordingAudioMixer.mixAndRemux(inputURL: source, outputURL: result,
                                                                   container: format.fileType, format: format)
            let url = try mixed.get()
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
            #expect(tracks.count == 1)
            try Self.verifyFrequencies(url)
        }
        let original = try await AVURLAsset(url: source).loadTracks(withMediaType: .audio)
        #expect(original.count == 2)
    }

    @Test func mixedMovieAndGIFAreDecodableAndNeverReplaceOtherFiles() async throws {
        let folder = try Self.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("input.mov")
        try await Self.fixture(source, video: true, type: .mov)
        let movie = folder.appendingPathComponent("mixed.mov")
        let result = await ScreenRecordingAudioMixer.mixAndRemux(inputURL: source, outputURL: movie, container: .mov)
        let asset = AVURLAsset(url: try result.get())
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        #expect(audio.count == 1 && video.count == 1)
        let existing = folder.appendingPathComponent("input.gif")
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let marker = existing.appendingPathComponent("keep")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: marker)
        let taken = folder.appendingPathComponent("input 2.gif")
        try bytes.write(to: taken)
        let link = folder.appendingPathComponent("input 3.gif")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: marker)
        for url in [existing, taken, link] {
            await #expect(throws: ScreenRecordingGIFConverter.ConversionError.destinationUnavailable) {
                _ = try await ScreenRecordingGIFConverter.convert(videoURL: source, outputURL: url)
            }
        }
        #expect(try Data(contentsOf: taken) == bytes)
        #expect(try Data(contentsOf: marker) == bytes)
        let new = ScreenRecordingGIFConverter.unusedDestination(for: source)
        let gif = try await ScreenRecordingGIFConverter.convert(videoURL: source, outputURL: new, framesPerSecond: 10, range: 0..<0.6)
        let decoded = try #require(CGImageSourceCreateWithURL(gif as CFURL, nil))
        #expect(CGImageSourceGetCount(decoded) == 6)
        let cancelled = folder.appendingPathComponent("cancel.gif")
        let task = Task { try await ScreenRecordingGIFConverter.convert(videoURL: source, outputURL: cancelled) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!FileManager.default.fileExists(atPath: cancelled.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).allSatisfy { !$0.hasPrefix(".") })
    }

    @Test func targetsAndDeviceNamesCannotSilentlyWiden() throws {
        let bounds = CGRect(x: -100, y: -400, width: 500, height: 400)
        let selection = CGRect(x: 0, y: -300, width: 100, height: 100)
        #expect(try RecordingTarget.localCrop(selection, in: bounds).origin == CGPoint(x: 100, y: 100))
        #expect(throws: ScreenRecordingError.invalidRegion) {
            _ = try RecordingTarget.localCrop(selection.offsetBy(dx: 350, dy: 0), in: bounds)
        }
        var settings = ScreenRecordingSettings()
        settings.blocklist = ["excluded"]
        #expect(!RecordingTarget.allowsWindow(bundle: "excluded", pid: 1234, settings: settings))
        #expect(!RecordingTarget.allowsWindow(bundle: "own", pid: ProcessInfo.processInfo.processIdentifier, settings: settings))
        settings.excludeSelf = false
        #expect(RecordingTarget.allowsWindow(bundle: "own", pid: ProcessInfo.processInfo.processIdentifier, settings: settings))
        let devices = [("one", "Mic"), ("two", "Mic"), ("usb", "USB Mic")]
        #expect(ScreenRecordingEngine.microphoneID("Mic", devices: devices) == nil)
        #expect(ScreenRecordingEngine.microphoneID("missing", devices: devices) == nil)
        #expect(ScreenRecordingEngine.microphoneID("two", devices: devices) == "two")
        #expect(ScreenRecordingEngine.microphoneID("USB Mic", devices: devices) == "usb")
        settings.framesPerSecond = 60
        #expect(ScreenRecordingEngine.frameInterval(for: settings) == CMTime(value: 1, timescale: 60))
        settings.captureMode = .audio
        settings.audioFormat = .flac
        settings.capturesMicrophone = true
        settings.capturesSystemAudio = true
        #expect(settings.recordingWorkType == .mov && settings.recordingTrackFormat == .alac)
    }
}
