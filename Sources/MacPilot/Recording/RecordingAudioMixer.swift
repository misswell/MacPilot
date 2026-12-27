//
//  RecordingAudioMixer.swift
//  MacPilot
//
//  Post-recording audio assembly. When a recording captured both system
//  audio and the microphone with "mix microphone into main track" enabled,
//  the finished file's audio tracks are blended into one and re-muxed with
//  the original video. The mix requires a re-encode pass; the re-mux is a
//  passthrough so the video bitstream is untouched.
//

import AVFoundation
import Foundation

enum ScreenRecordingAudioMixer {
    /// Render a single PCM mix before encoding. Inserting each track into
    /// the composition explicitly also includes disabled alternate tracks.
    static func mixAndRemux(
        inputURL: URL,
        outputURL: URL,
        container: AVFileType,
        format: ScreenRecordingAudioFormat = .aac,
        quality: ScreenRecordingAudioQuality = .good
    ) async -> Result<URL, Error> {
        let asset = AVURLAsset(url: inputURL)
        let directory = outputURL.deletingLastPathComponent()
        let audio = directory.appendingPathComponent(".\(UUID().uuidString).\(format.fileExtension)")
        let staged = directory.appendingPathComponent(".\(UUID().uuidString).\(outputURL.pathExtension)")
        defer {
            try? FileManager.default.removeItem(at: audio)
            try? FileManager.default.removeItem(at: staged)
        }
        do {
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let videos = try await asset.loadTracks(withMediaType: .video)
            guard tracks.count >= 2, videos.isEmpty ? container == format.fileType : [.mov, .mp4].contains(container) else {
                throw ScreenRecordingError.noAudioCaptured
            }
            let composition = AVMutableComposition()
            var parameters = [AVAudioMixInputParameters]()
            for track in tracks {
                let inserted = try await insert(track, type: .audio, into: composition)
                let parameter = AVMutableAudioMixInputParameters(track: inserted)
                parameter.setVolume(1 / Float(tracks.count), at: .zero)
                parameters.append(parameter)
            }
            let mix = AVMutableAudioMix()
            mix.inputParameters = parameters
            try await render(composition, mix: mix, to: audio, format: format, quality: quality)
            let mixed = AVURLAsset(url: audio)
            let audioTracks = try await mixed.loadTracks(withMediaType: .audio)
            guard audioTracks.count == 1 else { throw ScreenRecordingError.noAudioCaptured }
            if !videos.isEmpty {
                let output = AVMutableComposition()
                for video in videos {
                    let inserted = try await insert(video, type: .video, into: output)
                    inserted.preferredTransform = try await video.load(.preferredTransform)
                }
                _ = try await insert(audioTracks[0], type: .audio, into: output)
                guard let export = AVAssetExportSession(asset: output, presetName: AVAssetExportPresetPassthrough),
                      export.supportedFileTypes.contains(container) else { throw ScreenRecordingError.writerCreationFailed }
                export.outputURL = staged
                export.outputFileType = container
                await export.export()
                guard export.status == .completed else { throw export.error ?? ScreenRecordingError.writerCreationFailed }
            }
            let result = videos.isEmpty ? audio : staged
            let check = AVURLAsset(url: result)
            let originalDuration = try await asset.load(.duration).seconds
            let duration = try await check.load(.duration).seconds
            guard try await check.loadTracks(withMediaType: .audio).count == 1,
                  try await check.loadTracks(withMediaType: .video).count == videos.count,
                  duration.isFinite, duration > 0, abs(duration - originalDuration) <= 0.35 else {
                throw ScreenRecordingError.writerCreationFailed
            }
            try Task.checkCancellation()
            guard renamex_np(result.path, outputURL.path, UInt32(RENAME_EXCL)) == 0 else {
                throw ScreenRecordingError.writerCreationFailed
            }
            return .success(outputURL)
        } catch { return .failure(error) }
    }

    private static func insert(_ source: AVAssetTrack, type: AVMediaType,
                               into composition: AVMutableComposition) async throws -> AVMutableCompositionTrack {
        let range = try await source.load(.timeRange)
        guard range.duration.isNumeric, range.duration > .zero,
              let destination = composition.addMutableTrack(withMediaType: type, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ScreenRecordingError.writerCreationFailed }
        try destination.insertTimeRange(range, of: source, at: range.start)
        destination.isEnabled = true
        return destination
    }

    private static func render(_ composition: AVMutableComposition, mix: AVAudioMix, to url: URL,
                               format: ScreenRecordingAudioFormat, quality: ScreenRecordingAudioQuality) async throws {
        let reader = try AVAssetReader(asset: composition)
        let tracks = try await composition.loadTracks(withMediaType: .audio)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.audioMix = mix
        let writer = try AVAssetWriter(outputURL: url, fileType: format.fileType)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: ScreenRecordingCodecPlanner.audioCompressionSettings(
            sampleRate: 48000, channels: 2, format: format, quality: quality))
        guard reader.canAdd(output), writer.canAdd(input) else { throw ScreenRecordingError.writerCreationFailed }
        reader.add(output)
        writer.add(input)
        defer {
            if reader.status == .reading { reader.cancelReading() }
            if writer.status == .writing { writer.cancelWriting() }
        }
        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? ScreenRecordingError.writerCreationFailed
        }
        writer.startSession(atSourceTime: .zero)
        var lastProgress = ContinuousClock.now
        while reader.status == .reading {
            try Task.checkCancellation()
            guard writer.status == .writing, lastProgress.duration(to: .now) < .seconds(30) else {
                throw writer.error ?? ScreenRecordingError.writerCreationFailed
            }
            guard input.isReadyForMoreMediaData else {
                try await Task.sleep(for: .milliseconds(4))
                continue
            }
            guard let sample = output.copyNextSampleBuffer() else { break }
            guard input.append(sample) else { throw writer.error ?? ScreenRecordingError.writerCreationFailed }
            lastProgress = .now
        }
        guard reader.status == .completed else { throw reader.error ?? ScreenRecordingError.noAudioCaptured }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? ScreenRecordingError.writerCreationFailed }
    }
}
