import AppKit
import AVFoundation
import CoreImage
import Foundation
import ImageIO
import Vision

/// A lightweight history record for captures made through the Snapzy-style
/// screenshot flow.  The record intentionally stores a path instead of an
/// image so history never keeps full-resolution bitmaps alive in memory.
enum SmartCaptureHistoryKind: String, Codable, CaseIterable, Sendable {
    case screenshot
    case video
    case gif

    var isMedia: Bool {
        self == .video || self == .gif
    }
}

struct SmartCaptureHistoryItem: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let path: String
    let date: Date
    let width: Int
    let height: Int
    let byteCount: Int64
    let kind: SmartCaptureHistoryKind
    let duration: TimeInterval?
    let fileIdentity: CaptureHistoryFileIdentity?

    init(
        id: UUID = UUID(),
        url: URL,
        date: Date = Date(),
        width: Int,
        height: Int,
        byteCount: Int64,
        kind: SmartCaptureHistoryKind = .screenshot,
        duration: TimeInterval? = nil,
        fileIdentity: CaptureHistoryFileIdentity? = nil
    ) {
        self.id = id
        self.path = url.path
        self.date = date
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.kind = kind
        self.duration = duration
        self.fileIdentity = fileIdentity ?? CaptureHistoryFileIdentity(url)
    }

    private enum CodingKeys: String, CodingKey {
        case id, path, date, width, height, byteCount, kind, duration, fileIdentity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        path = try container.decode(String.self, forKey: .path)
        date = try container.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        width = try container.decodeIfPresent(Int.self, forKey: .width) ?? 0
        height = try container.decodeIfPresent(Int.self, forKey: .height) ?? 0
        byteCount = try container.decodeIfPresent(Int64.self, forKey: .byteCount) ?? 0
        kind = try container.decodeIfPresent(SmartCaptureHistoryKind.self, forKey: .kind) ?? .screenshot
        duration = try container.decodeIfPresent(TimeInterval.self, forKey: .duration)
        // A legacy row must not automatically trust whatever occupies its path now.
        fileIdentity = try? container.decodeIfPresent(CaptureHistoryFileIdentity.self, forKey: .fileIdentity)
    }

    var url: URL { URL(fileURLWithPath: path) }
}

enum SmartCaptureHistoryStore {
    private static let defaultsKey = "MacPilot.smartCapture.history.v1"
    private static let maximumItems = 60

    static func load(defaults: UserDefaults = .standard) -> [SmartCaptureHistoryItem] {
        entries(defaults: defaults).filter {
            let status = CaptureHistoryFileStatus.check($0)
            return status == .available || status == .unverified
        }
    }

    /// Reading history must not erase offline volumes. The settings UI uses the
    /// full list, and consumers that require a readable file call load instead.
    static func entries(defaults: UserDefaults = .standard) -> [SmartCaptureHistoryItem] {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([SmartCaptureHistoryItem].self, from: data) else {
            return []
        }
        return Array(decoded.sorted { $0.date > $1.date }.prefix(maximumItems))
    }

    static func save(_ items: [SmartCaptureHistoryItem], defaults: UserDefaults = .standard) {
        let trimmed = Array(items
            .sorted { $0.date > $1.date }
            .prefix(maximumItems))
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        defaults.set(data, forKey: defaultsKey)
    }

    static func remove(_ id: UUID, from items: [SmartCaptureHistoryItem]) -> [SmartCaptureHistoryItem] {
        items.filter { $0.id != id }
    }

    /// Posted after a non-model writer mutates the persisted list, so the live
    /// model reloads instead of keeping two diverging copies.
    static let externalChangeNotification = Notification.Name("MacPilot.smartCaptureHistoryDidChangeExternally")

    static func contains(path: String, defaults: UserDefaults = .standard) -> Bool {
        let target = URL(fileURLWithPath: path).standardizedFileURL
        return entries(defaults: defaults).contains { $0.url.standardizedFileURL == target }
    }

    static func remove(path: String, defaults: UserDefaults = .standard) {
        let standardized = URL(fileURLWithPath: path).path
        let remaining = entries(defaults: defaults).filter {
            URL(fileURLWithPath: $0.path).path != standardized
        }
        save(remaining, defaults: defaults)
        notifyExternalChange()
    }

    /// Records or re-points exactly one history entry. Quick Access calls this
    /// after a temporary artifact is promoted so history holds the permanent
    /// path and never a second, dead temporary record.
    @discardableResult
    static func record(
        url: URL,
        width: Int,
        height: Int,
        byteCount: Int64,
        kind: SmartCaptureHistoryKind = .screenshot,
        duration: TimeInterval? = nil,
        previousPath: String? = nil,
        defaults: UserDefaults = .standard
    ) -> SmartCaptureHistoryItem {
        let standardizedURL = URL(fileURLWithPath: url.path)
        let previousStandardized = previousPath.map { URL(fileURLWithPath: $0).path }
        var items = entries(defaults: defaults).filter { item in
            let itemPath = URL(fileURLWithPath: item.path).path
            return itemPath != standardizedURL.path && itemPath != previousStandardized
        }
        let item = SmartCaptureHistoryItem(
            url: standardizedURL,
            width: width,
            height: height,
            byteCount: byteCount,
            kind: kind,
            duration: duration
        )
        items.insert(item, at: 0)
        save(items, defaults: defaults)
        notifyExternalChange()
        return item
    }

    private static func notifyExternalChange() {
        NotificationCenter.default.post(name: externalChangeNotification, object: nil)
    }
}

enum SmartCaptureThumbnail {
    static func load(url: URL, maximumPixelSize: Int = 320) async -> CGImage? {
        let result: SendableScreenshotImage? = await Task.detached(priority: .utility) {
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let image = CGImageSourceCreateThumbnailAtIndex(
                source,
                0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
                    kCGImageSourceCreateThumbnailWithTransform: true
                ] as CFDictionary
               ) {
                return SendableScreenshotImage(value: image)
            }

            // AVAssetImageGenerator is the same lightweight first-frame path
            // used by the Quick Access media card. Keeping it here makes the
            // persistent history useful for videos and GIFs as well as images.
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maximumPixelSize, height: maximumPixelSize)
            guard let image = try? generator.copyCGImage(at: .zero, actualTime: nil) else { return nil }
            return SendableScreenshotImage(value: image)
        }.value
        return result?.value
    }
}

/// Vertical image compositor used by the scrolling screenshot flow.  It
/// detects the largest matching strip between adjacent frames, which avoids
/// duplicating the stationary part of a page when the scroll amount varies.
enum ScreenCaptureVerticalStitcher {
    private struct Raster {
        let data: [UInt8]
        let width: Int
        let height: Int
        let bytesPerRow: Int

        func difference(to other: Raster, row: Int, otherRow: Int) -> Double {
            guard width == other.width else { return .greatestFiniteMagnitude }
            var total = 0.0
            var count = 0
            var x = 0
            while x < width {
                let lhs = row * bytesPerRow + x * 4
                let rhs = otherRow * other.bytesPerRow + x * 4
                for channel in 0..<3 {
                    total += abs(Double(data[lhs + channel]) - Double(other.data[rhs + channel]))
                }
                count += 3
                x += 1
            }
            return count == 0 ? .greatestFiniteMagnitude : total / Double(count)
        }
    }

    /// Columns a frame is reduced to before overlap search.
    ///
    /// The search reads five rows per candidate and steps across them, so a
    /// full-resolution copy of both frames costs ~24 MB per pair on a Retina
    /// display and contributes nothing to the decision. Vertical resolution is
    /// kept exact because the overlap is measured in rows.
    private static let rasterSampledWidth = 256

    /// Returns the overlap in pixels between the bottom of `previous` and the
    /// top of `current`.  A zero result means no reliable overlap was found.
    static func bestOverlap(
        previous: CGImage,
        current: CGImage,
        minimumOverlap: Int = 12,
        tolerance: Double = 18
    ) -> Int {
        guard previous.width == current.width,
              let lhs = raster(previous), let rhs = raster(current) else { return 0 }
        let maximum = min(lhs.height, rhs.height)
        guard maximum >= minimumOverlap else { return 0 }
        var best = 0
        var bestScore = Double.greatestFiniteMagnitude
        // Large overlaps are common for slow trackpad scrolling, so search
        // from the largest to the smallest and keep the first equally good
        // candidate.  Validate across the strip so repeated blank rows alone do not
        // count as evidence of alignment.
        for overlap in stride(from: maximum, through: minimumOverlap, by: -1) {
            let samples = min(32, overlap)
            var score = 0.0
            for sample in 0..<samples {
                let offset = samples == 1 ? 0 : sample * (overlap - 1) / (samples - 1)
                score += lhs.difference(
                    to: rhs,
                    row: lhs.height - overlap + offset,
                    otherRow: offset
                )
            }
            score /= Double(samples)
            if score < bestScore {
                bestScore = score
                best = overlap
            }
        }
        return bestScore <= tolerance ? best : 0
    }

    static let maximumOutputBytes = 256 * 1_024 * 1_024

    static func stitch(_ images: [CGImage]) -> CGImage? {
        guard let first = images.first else { return nil }
        guard images.count > 1 else { return first }
        guard images.allSatisfy({ $0.width == first.width }) else { return nil }
        var overlaps: [Int] = []
        var totalHeight = first.height
        for index in 1..<images.count {
            let overlap = bestOverlap(previous: images[index - 1], current: images[index])
            guard overlap > 0 else { return nil }
            overlaps.append(overlap)
            totalHeight += images[index].height - overlap
            guard totalHeight <= maximumOutputBytes / 4 / first.width else { return nil }
        }
        guard let context = CGContext(
            data: nil,
            width: first.width,
            height: max(1, totalHeight),
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(NSColor.clear.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: first.width, height: totalHeight))

        // CGImage drawing uses a bottom-left graphics origin.  Placing the
        // first frame at the top and each later frame below it gives the
        // expected visual order for a page scrolled downwards.
        var top = totalHeight
        for (index, image) in images.enumerated() {
            let overlap = index == 0 ? 0 : overlaps[index - 1]
            top -= index == 0 ? image.height : image.height - overlap
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: top, width: first.width, height: image.height))
        }
        return context.makeImage()
    }

    private static func raster(_ image: CGImage) -> Raster? {
        let height = image.height
        let width = min(image.width, rasterSampledWidth)
        guard width > 0, height > 0 else { return nil }
        var data = [UInt8](repeating: 0, count: width * height * 4)
        guard let context = CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Raster(data: data, width: width, height: height, bytesPerRow: width * 4)
    }
}

enum ScreenCaptureObjectCutout {
    enum Error: Swift.Error, Equatable {
        case noForegroundObject
        case maskRenderFailed
    }

    static func removeBackground(from image: CGImage) async throws -> CGImage {
        let sendable = SendableScreenshotImage(value: image)
        return try await Task.detached(priority: .userInitiated) {
            try autoreleasepool {
                let request = VNGenerateForegroundInstanceMaskRequest()
                let handler = VNImageRequestHandler(cgImage: sendable.value, options: [:])
                try handler.perform([request])
                guard let observation = request.results?.first,
                      !observation.allInstances.isEmpty else {
                    throw Error.noForegroundObject
                }
                let maskBuffer = try observation.generateScaledMaskForImage(
                    forInstances: observation.allInstances,
                    from: handler
                )
                let source = CIImage(cgImage: sendable.value)
                let mask = CIImage(cvPixelBuffer: maskBuffer)
                    .cropped(to: source.extent)
                let background = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0))
                    .cropped(to: source.extent)
                let result = source.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: background,
                    kCIInputMaskImageKey: mask
                ])
                let context = CIContext(options: [.cacheIntermediates: false])
                guard let output = context.createCGImage(result, from: source.extent) else {
                    throw Error.maskRenderFailed
                }
                return output
            }
        }.value
    }
}

enum ScreenCaptureQRCode {
    static func detect(in image: CGImage) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        try handler.perform([request])
        return (request.results ?? [])
            .compactMap(\.payloadStringValue)
            .filter { !$0.isEmpty }
    }
}

private struct SendableScreenshotImage: @unchecked Sendable {
    let value: CGImage
}
