import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Single owner of screenshot bytes on disk.
///
/// Every consumer (Quick Access, clipboard, history, pin) references the same
/// artifact; encoding happens once here, through a staging file that is
/// validated before it is atomically committed. The store never deletes a
/// source file before its replacement committed successfully.
final class CaptureArtifactStore: @unchecked Sendable {
    typealias Encoder = @Sendable (CGImage, URL, ScreenCaptureImageFormat, Double) -> Bool
    typealias Validator = @Sendable (URL, Int, Int) -> Bool

    struct WriteRequest: Sendable {
        let captureID: UUID
        let image: SendableScreenCaptureImage
        let directory: URL
        let baseName: String
        let format: ScreenCaptureImageFormat
        let quality: Double
        let isTemporary: Bool

        init(
            captureID: UUID,
            image: SendableScreenCaptureImage,
            directory: URL,
            baseName: String,
            format: ScreenCaptureImageFormat,
            quality: Double,
            isTemporary: Bool
        ) {
            self.captureID = captureID
            self.image = image
            self.directory = directory
            self.baseName = baseName
            self.format = format
            self.quality = quality
            self.isTemporary = isTemporary
        }
    }

    static let shared = CaptureArtifactStore()
    /// The final-name check and move form one critical section. Encoding and
    /// validation still run concurrently outside this lock.
    private static let commitLock = NSLock()

    private let fileManager: FileManager
    private let encoder: Encoder
    private let validator: Validator
    private let nameBuilder: @Sendable (String, ScreenCaptureImageFormat) -> String

    init(
        fileManager: FileManager = .default,
        encoder: Encoder? = nil,
        validator: Validator? = nil,
        nameBuilder: (@Sendable (String, ScreenCaptureImageFormat) -> String)? = nil
    ) {
        self.fileManager = fileManager
        self.encoder = encoder ?? Self.imageIOEncoder
        self.validator = validator ?? Self.imageIODecoderValidator
        self.nameBuilder = nameBuilder ?? { baseName, format in
            "\(baseName).\(format.fileExtension)"
        }
    }

    @discardableResult
    func write(_ request: WriteRequest) throws -> CaptureArtifact {
        do {
            try fileManager.createDirectory(at: request.directory, withIntermediateDirectories: true)
        } catch {
            throw CaptureArtifactError.destinationUnavailable
        }
        guard isWritableDirectory(request.directory) else {
            throw CaptureArtifactError.destinationNotWritable
        }

        let fileName = nameBuilder(request.baseName, request.format)
        let stagingURL = stagingURL(for: request.directory.appendingPathComponent(fileName))

        do {
            guard encoder(request.image.value, stagingURL, request.format, request.quality) else {
                throw CaptureArtifactError.encodeFailed
            }
            guard validator(stagingURL, request.image.value.width, request.image.value.height) else {
                throw CaptureArtifactError.validationFailed
            }
            guard let size = fileSize(at: stagingURL), size > 0 else {
                throw CaptureArtifactError.validationFailed
            }
            let finalURL = try commitStagingFile(
                stagingURL,
                directory: request.directory,
                fileName: fileName
            )
            return CaptureArtifact(
                captureID: request.captureID,
                url: finalURL,
                isTemporary: request.isTemporary,
                format: request.format,
                pixelWidth: request.image.value.width,
                pixelHeight: request.image.value.height,
                byteCount: size,
                state: .ready
            )
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        }
    }

    /// Promotes a temporary artifact into the export folder.
    ///
    /// Returns the artifact unchanged when it already points at a permanent
    /// file: “save” must never produce a second copy of the same screenshot.
    func promote(
        _ artifact: CaptureArtifact,
        to directory: URL,
        baseName: String,
        format: ScreenCaptureImageFormat? = nil
    ) throws -> CaptureArtifact {
        guard artifact.state == .ready else { throw CaptureArtifactError.notReady }
        guard fileManager.fileExists(atPath: artifact.url.path) else {
            throw CaptureArtifactError.sourceMissing
        }
        guard artifact.isTemporary else { return artifact }

        guard artifact.url.standardizedFileURL.deletingLastPathComponent()
            != directory.standardizedFileURL else {
            // Already inside the export folder; only the temp flag is stale.
            return CaptureArtifact(
                id: artifact.id,
                captureID: artifact.captureID,
                url: artifact.url,
                isTemporary: false,
                format: artifact.format,
                pixelWidth: artifact.pixelWidth,
                pixelHeight: artifact.pixelHeight,
                byteCount: artifact.byteCount,
                state: .ready,
                errorDescription: nil,
                createdAt: artifact.createdAt
            )
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw CaptureArtifactError.destinationUnavailable
        }
        guard isWritableDirectory(directory) else {
            throw CaptureArtifactError.destinationNotWritable
        }

        let targetFormat = format ?? artifact.format
        let fileName = nameBuilder(baseName, targetFormat)
        let stagingURL = stagingURL(for: directory.appendingPathComponent(fileName))

        do {
            try fileManager.copyItem(at: artifact.url, to: stagingURL)
            guard validator(stagingURL, artifact.pixelWidth, artifact.pixelHeight) else {
                throw CaptureArtifactError.validationFailed
            }
            guard let size = fileSize(at: stagingURL), size > 0 else {
                throw CaptureArtifactError.validationFailed
            }
            let finalURL = try commitStagingFile(
                stagingURL,
                directory: directory,
                fileName: fileName
            )
            // Only now may the temporary source disappear.
            try? fileManager.removeItem(at: artifact.url)
            return CaptureArtifact(
                id: artifact.id,
                captureID: artifact.captureID,
                url: finalURL,
                isTemporary: false,
                format: targetFormat,
                pixelWidth: artifact.pixelWidth,
                pixelHeight: artifact.pixelHeight,
                byteCount: size,
                state: .ready,
                errorDescription: nil,
                createdAt: artifact.createdAt
            )
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        }
    }

    /// Writes to an exact destination instead of letting the store pick a name.
    ///
    /// Two callers need a known path: temp captures reserve their URL before the
    /// bytes exist (so Quick Access can publish the card immediately), and an
    /// annotation edit rewrites the file it came from. Both go through the same
    /// staging → decode validation → commit sequence, so a failed encode leaves
    /// the previous screenshot untouched and never deletes it first.
    @discardableResult
    func write(
        to url: URL,
        image: SendableScreenCaptureImage,
        format: ScreenCaptureImageFormat,
        quality: Double,
        captureID: UUID = UUID(),
        isTemporary: Bool = false
    ) throws -> CaptureArtifact {
        let directory = url.deletingLastPathComponent()
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw CaptureArtifactError.destinationUnavailable
        }
        guard isWritableDirectory(directory) else {
            throw CaptureArtifactError.destinationNotWritable
        }
        let stagingURL = stagingURL(for: url)
        do {
            guard encoder(image.value, stagingURL, format, quality) else {
                throw CaptureArtifactError.encodeFailed
            }
            guard validator(stagingURL, image.value.width, image.value.height) else {
                throw CaptureArtifactError.validationFailed
            }
            guard let size = fileSize(at: stagingURL), size > 0 else {
                throw CaptureArtifactError.validationFailed
            }
            if fileManager.fileExists(atPath: url.path) {
                _ = try fileManager.replaceItemAt(url, withItemAt: stagingURL)
            } else {
                try fileManager.moveItem(at: stagingURL, to: url)
            }
            return CaptureArtifact(
                captureID: captureID,
                url: url,
                isTemporary: isTemporary,
                format: format,
                pixelWidth: image.value.width,
                pixelHeight: image.value.height,
                byteCount: size,
                state: .ready
            )
        } catch {
            try? fileManager.removeItem(at: stagingURL)
            throw error
        }
    }

    func remove(_ artifact: CaptureArtifact) throws {
        guard fileManager.fileExists(atPath: artifact.url.path) else { return }
        do {
            try fileManager.removeItem(at: artifact.url)
        } catch {
            throw CaptureArtifactError.moveFailed
        }
    }

    func fileExists(at url: URL) -> Bool {
        fileManager.fileExists(atPath: url.path)
    }

    private func isWritableDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return fileManager.isWritableFile(atPath: url.path)
    }

    private func stagingURL(for finalURL: URL) -> URL {
        finalURL.deletingLastPathComponent().appendingPathComponent(
            ".\(finalURL.deletingPathExtension().lastPathComponent).\(UUID().uuidString).staging.\(finalURL.pathExtension)"
        )
    }

    private func uniqueFileURL(in directory: URL, fileName: String) -> URL {
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var candidate = directory.appendingPathComponent(fileName)
        var index = 2
        while fileManager.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)_\(index).\(ext)")
            index += 1
        }
        return candidate
    }

    private func commitStagingFile(
        _ stagingURL: URL,
        directory: URL,
        fileName: String
    ) throws -> URL {
        Self.commitLock.lock()
        defer { Self.commitLock.unlock() }
        let finalURL = uniqueFileURL(in: directory, fileName: fileName)
        try fileManager.moveItem(at: stagingURL, to: finalURL)
        return finalURL
    }

    private func fileSize(at url: URL) -> Int64? {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber else { return nil }
        return size.int64Value
    }

    static func imageIOEncoder(
        _ image: CGImage,
        _ url: URL,
        _ format: ScreenCaptureImageFormat,
        _ quality: Double
    ) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            format.utType.identifier as CFString,
            1,
            nil
        ) else { return false }
        if format.supportsQuality {
            CGImageDestinationAddImage(destination, image, [
                kCGImageDestinationLossyCompressionQuality: max(0.05, min(1, quality))
            ] as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, image, nil)
        }
        return CGImageDestinationFinalize(destination)
    }

    static func imageIODecoderValidator(_ url: URL, _ width: Int, _ height: Int) -> Bool {
        guard CaptureImageIntegrity.isStructurallyComplete(url),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let decoded = CGImageSourceCreateImageAtIndex(
                source,
                0,
                [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        else { return false }
        return decoded.width == width && decoded.height == height
    }
}

/// Format-aware structural validation for the image formats the capture
/// pipeline writes. ImageIO can return a partial image for a truncated file,
/// so the byte stream itself must prove its chunks/segments/boxes are complete
/// before a staging file is allowed to replace or become a screenshot.
private enum CaptureImageIntegrity {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let pngIHDR: UInt32 = 0x49484452
    private static let pngIDAT: UInt32 = 0x49444154
    private static let pngIEND: UInt32 = 0x49454E44
    private static let boxFtyp: UInt32 = 0x66747970
    private static let boxMeta: UInt32 = 0x6D657461
    private static let boxMdat: UInt32 = 0x6D646174
    private static let heifBrands: Set<UInt32> = [
        0x68656963, // heic
        0x68656978, // heix
        0x68657663, // hevc
        0x68657678, // hevx
        0x6D696631, // mif1
        0x6D736631  // msf1
    ]

    static func isStructurallyComplete(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count >= 12 else { return false }
        return data.withUnsafeBytes { rawBuffer -> Bool in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            if isPNG(bytes) { return validatePNG(bytes) }
            if isJPEG(bytes) { return validateJPEG(bytes) }
            if isHEIF(bytes) { return validateHEIF(bytes) }
            return false
        }
    }

    private static func isPNG(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        guard bytes.count >= pngSignature.count else { return false }
        for index in pngSignature.indices where bytes[index] != pngSignature[index] {
            return false
        }
        return true
    }

    private static func isJPEG(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        bytes.count >= 4 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
    }

    private static func isHEIF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        bytes.count >= 16 && readUInt32(bytes, at: 4) == boxFtyp
    }

    private static func validatePNG(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var offset = pngSignature.count
        var sawIHDR = false
        var sawIDAT = false
        while offset < bytes.count {
            guard bytes.count - offset >= 8,
                  let length = readUInt32(bytes, at: offset),
                  let type = readUInt32(bytes, at: offset + 4) else { return false }
            let dataStart = offset + 8
            let lengthInt = Int(length)
            guard bytes.count - dataStart >= 4,
                  lengthInt <= bytes.count - dataStart - 4 else { return false }
            let crcOffset = dataStart + lengthInt
            guard let expectedCRC = readUInt32(bytes, at: crcOffset),
                  pngCRC32(bytes, start: offset + 4, count: 4 + lengthInt) == expectedCRC else {
                return false
            }
            if !sawIHDR {
                guard type == pngIHDR, length == 13,
                      let imageWidth = readUInt32(bytes, at: dataStart),
                      let imageHeight = readUInt32(bytes, at: dataStart + 4),
                      imageWidth > 0, imageHeight > 0 else { return false }
                sawIHDR = true
            } else if type == pngIHDR {
                return false
            }
            if type == pngIDAT { sawIDAT = true }
            let nextOffset = crcOffset + 4
            if type == pngIEND {
                return length == 0 && sawIDAT && nextOffset == bytes.count
            }
            offset = nextOffset
        }
        return false
    }

    private static func validateJPEG(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        // The capture pipeline only validates JPEG files it encoded itself.
        // SOI + EOI plus ImageIO's complete decode rejects truncated output
        // without walking every segment on large screenshots.
        guard bytes.count >= 4,
              bytes[0] == 0xFF, bytes[1] == 0xD8,
              bytes[bytes.count - 2] == 0xFF, bytes[bytes.count - 1] == 0xD9 else {
            return false
        }
        return true
    }

    private static func validateHEIF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        var offset = 0
        var sawFtyp = false
        var sawMeta = false
        var sawMdat = false
        var boxIndex = 0
        while offset < bytes.count {
            guard bytes.count - offset >= 8,
                  let size32 = readUInt32(bytes, at: offset),
                  let type = readUInt32(bytes, at: offset + 4) else { return false }
            let headerSize: Int
            let boxSize: UInt64
            if size32 == 1 {
                guard bytes.count - offset >= 16,
                      let size64 = readUInt64(bytes, at: offset + 8),
                      size64 >= 16 else { return false }
                headerSize = 16
                boxSize = size64
            } else if size32 == 0 {
                return false
            } else {
                guard size32 >= 8 else { return false }
                headerSize = 8
                boxSize = UInt64(size32)
            }
            guard boxSize <= UInt64(bytes.count - offset) else { return false }
            let boxSizeInt = Int(boxSize)
            guard boxSizeInt >= headerSize else { return false }
            if boxIndex == 0 {
                let brandOffset = offset + headerSize
                guard type == boxFtyp, boxSizeInt >= headerSize + 8,
                      let brand = readUInt32(bytes, at: brandOffset),
                      heifBrands.contains(brand) else { return false }
                sawFtyp = true
            }
            if type == boxMeta {
                guard boxSizeInt >= 12 else { return false }
                sawMeta = true
            }
            if type == boxMdat { sawMdat = true }
            offset += boxSizeInt
            boxIndex += 1
        }
        return sawFtyp && sawMeta && sawMdat
    }

    private static func readUInt32(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt32? {
        guard offset >= 0, offset <= bytes.count - 4 else { return nil }
        return (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func readUInt64(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> UInt64? {
        guard offset >= 0, offset <= bytes.count - 8 else { return nil }
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(bytes[offset + index])
        }
        return value
    }

    // PNG stores the CRC-32 of each chunk's type and payload. Keep the small
    // lookup table local so a host-only libz cannot break universal builds.
    private static let pngCRCTable: [UInt32] = (0..<256).map { index in
        var value = UInt32(index)
        for _ in 0..<8 {
            value = (value >> 1) ^ ((value & 1) == 0 ? 0 : 0xedb88320)
        }
        return value
    }

    private static func pngCRC32(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        count: Int
    ) -> UInt32 {
        var checksum = UInt32.max
        for index in start..<(start + count) {
            let slot = UInt8(truncatingIfNeeded: checksum) ^ bytes[index]
            checksum = (checksum >> 8) ^ pngCRCTable[Int(slot)]
        }
        return ~checksum
    }
}
