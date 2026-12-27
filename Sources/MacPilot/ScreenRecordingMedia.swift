import AVFoundation
import CoreMedia
import ImageIO
import UniformTypeIdentifiers

enum ScreenRecordingGIFConverter {
    enum ConversionError: Error, Equatable {
        case clipTooLong
        case sourceUnavailable
        case noFrames
        case destinationUnavailable
        case frameGenerationFailed

        var messageKey: String {
            switch self {
            case .clipTooLong: return "recClipTooLong"
            case .sourceUnavailable: return "scRecordingGIFSourceUnavailable"
            case .noFrames: return "scRecordingGIFNoFrames"
            case .destinationUnavailable: return "scRecordingGIFDestinationUnavailable"
            case .frameGenerationFailed: return "scRecordingGIFFailed"
            }
        }
    }

    // Bound ImageIO's working set. Long recordings are exported as selected clips.
    static let maxFrames = 900

    static func unusedDestination(for source: URL, fileManager: FileManager = .default) -> URL {
        let stem = source.deletingPathExtension()
        for index in 1...999 {
            let name = stem.lastPathComponent + (index == 1 ? "" : " \(index)")
            let url = stem.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension("gif")
            if (try? fileManager.attributesOfItem(atPath: url.path)) == nil { return url }
        }
        return stem.deletingLastPathComponent().appendingPathComponent(UUID().uuidString).appendingPathExtension("gif")
    }

    static func convert(
        videoURL: URL,
        outputURL: URL,
        framesPerSecond: Int = 15,
        maximumWidth: Int = 960,
        range: Range<Double>? = nil,
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> URL {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            let manager = FileManager.default
            guard videoURL.isFileURL, outputURL.isFileURL, outputURL.pathExtension.lowercased() == "gif",
                  (try? manager.attributesOfItem(atPath: outputURL.path)) == nil else {
                throw ConversionError.destinationUnavailable
            }
            let asset = AVURLAsset(url: videoURL)
            guard let duration = try? await asset.load(.duration).seconds, duration.isFinite, duration > 0,
                  let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
                throw ConversionError.sourceUnavailable
            }
            let clip = range ?? 0..<duration
            let rate = Double(min(30, max(1, framesPerSecond)))
            let count = ceil((clip.upperBound - clip.lowerBound) * rate)
            guard clip.lowerBound >= 0, clip.upperBound <= duration + 0.001, count.isFinite, count >= 1 else {
                throw ConversionError.noFrames
            }
            guard count <= Double(maxFrames) else { throw ConversionError.clipTooLong }
            let frames = Int(count)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let width = min(2000, max(1, maximumWidth))
            generator.maximumSize = CGSize(width: width, height: width)
            generator.requestedTimeToleranceAfter = .zero
            generator.requestedTimeToleranceBefore = .positiveInfinity

            try Task.checkCancellation()
            let folder = outputURL.deletingLastPathComponent()
            let staging = folder.appendingPathComponent(".\(UUID().uuidString).gif")
            guard manager.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw ConversionError.destinationUnavailable
            }
            defer { try? manager.removeItem(at: staging) }
            guard let destination = CGImageDestinationCreateWithURL(
                staging as CFURL, UTType.gif.identifier as CFString, frames, nil
            ) else { throw ConversionError.destinationUnavailable }
            CGImageDestinationSetProperties(destination, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
            ] as CFDictionary)
            for index in 0..<frames {
                try Task.checkCancellation()
                let offset = Double(index) / rate
                let time = CMTime(seconds: clip.lowerBound + offset, preferredTimescale: 60_000)
                guard let image = try? await generator.image(at: time).image else {
                    throw ConversionError.frameGenerationFailed
                }
                try Task.checkCancellation()
                let delay = min(1 / rate, clip.upperBound - clip.lowerBound - offset)
                CGImageDestinationAddImage(destination, image, [
                    kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]
                ] as CFDictionary)
                progress(Double(index + 1) / Double(frames + 1))
            }
            try Task.checkCancellation()
            guard CGImageDestinationFinalize(destination),
                  let check = CGImageSourceCreateWithURL(staging as CFURL, nil),
                  CGImageSourceGetCount(check) == frames,
                  CGImageSourceCreateImageAtIndex(check, frames - 1, nil) != nil else {
                throw ConversionError.frameGenerationFailed
            }
            try Task.checkCancellation()
            // Atomic, same-volume publication. A destination created during the
            // conversion (including an empty directory or symlink) wins.
            guard renamex_np(staging.path, outputURL.path, UInt32(RENAME_EXCL)) == 0 else {
                throw ConversionError.destinationUnavailable
            }
            progress(1)
            return outputURL
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
}
