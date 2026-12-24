import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MacPilot

struct ScreenCaptureClipboardRegressionTests {
    @Test @MainActor func screenshotCopiesReachHistoryImmediatelyAndSurviveCacheReplacement() throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let cache = directory.appendingPathComponent("LastScreenCapture.png")
        let storage = directory.appendingPathComponent("history.json")
        let monitor = ClipboardMonitor(pasteboard: board, pasteAction: { Issue.record("Unexpected paste") })
        let model = ClipboardModel(historyStorageURL: storage, monitor: monitor)
        defer { model.shutdown() }
        monitor.start()
        #expect(model.diagnosticObserverCount == 1)
        let blue = try makeImage(width: 20, height: 10, color: NSColor.blue.cgColor)
        #expect(SmartCaptureClipboard.copy(image: blue, to: board, cacheURL: cache))
        let bytes = try #require(board.data(forType: .png))
        let first = try #require(model.history.items.first)
        #expect(first.isImage)
        #expect(first.contents.first?.isExternal == true)
        #expect(first.imageData == bytes)
        monitor.checkForChangesInPasteboard()
        #expect(model.history.items.first?.numberOfCopies == 1)

        let red = try makeImage(width: 20, height: 10, color: NSColor.red.cgColor)
        #expect(SmartCaptureClipboard.copy(image: red, to: board, cacheURL: cache))
        #expect(model.history.items.count == 2)
        #expect(model.history.items.first?.imageData == board.data(forType: .png))
        monitor.copy(first)
        #expect(board.data(forType: .png) == bytes)
        #expect(model.history.items.count == 2)
        #expect(model.history.allItems.first(where: { $0.id == first.id })?.numberOfCopies == 1)
        try FileManager.default.removeItem(at: cache)
        model.history.flush()
        let reloaded = ClipboardHistory(storageURL: storage)
        #expect(reloaded.items.count == 2)
        #expect(reloaded.items.first(where: { $0.id == first.id })?.imageData == bytes)
        model.shutdown()
        #expect(model.diagnosticObserverCount == 0)
    }

    @Test(arguments: [ScreenCaptureImageFormat.jpeg, .heic])
    @MainActor func historyKeepsEncodedBytesAndReplaysPNG(format: ScreenCaptureImageFormat) throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let monitor = ClipboardMonitor(pasteboard: board)
        var received: ClipboardItem?
        monitor.onNewCopy { received = $0 }
        monitor.start()
        defer { monitor.stop() }
        let image = try makeImage(width: 64, height: 64, color: NSColor.red.cgColor)
        let source = directory.appendingPathComponent("shot.\(format.fileExtension)")
        let destination = try #require(CGImageDestinationCreateWithURL(
            source as CFURL, format.utType.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImage(destination, image, nil)
        try #require(CGImageDestinationFinalize(destination))
        let bytes = try Data(contentsOf: source)
        #expect(SmartCaptureClipboard.copy(imageURL: source, to: board))
        let item = try #require(received)
        #expect(item.contents.first?.type == format.utType.identifier)
        #expect(item.imageData == bytes)
        #expect(item.thumbnailImage != nil)
        let originalPNG = try #require(board.data(forType: .png))
        try FileManager.default.removeItem(at: source)
        received = nil
        monitor.copy(item)
        ClipboardContentStore.delete(itemID: item.id)
        #expect(board.data(forType: .png) == originalPNG)
        #expect(board.data(forType: NSPasteboard.PasteboardType(format.utType.identifier)) == bytes)
        #expect(received == nil)
    }

    @Test @MainActor func screenshotHistoryOnlyObservesSuccessfulCopiesWhileRunningOnItsBoard() throws {
        let directory = ClipboardContentStoreIsolation.isolate()
        defer { ClipboardContentStoreIsolation.restore(directory) }
        let board = NSPasteboard.withUniqueName()
        let other = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); other.releaseGlobally() }
        let cache = directory.appendingPathComponent("shot.png")
        let monitor = ClipboardMonitor(pasteboard: board)
        var received = [ClipboardItem]()
        monitor.onNewCopy { received.append($0) }
        defer { monitor.stop() }
        let image = try makeImage(width: 4, height: 5, color: NSColor.blue.cgColor)
        #expect(SmartCaptureClipboard.copy(image: image, to: board, cacheURL: cache))
        monitor.start()
        monitor.start()
        monitor.isSuspended = true
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        monitor.isSuspended = false
        #expect(!SmartCaptureClipboard.copy(imageURL: directory.appendingPathComponent("missing.png"), to: board))
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: other))
        monitor.checkForChangesInPasteboard()
        #expect(received.isEmpty)
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        #expect(received.count == 1)
        monitor.stop()
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        #expect(received.count == 1)
        monitor.start()
        #expect(SmartCaptureClipboard.copy(imageURL: cache, to: board))
        #expect(received.count == 2)
    }

    private func makeImage(width: Int, height: Int, color: CGColor) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(color)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }

    @Test func retinaCropUsesNegativeVirtualDisplayOrigin() throws {
        let image = try makeImage(
            width: 200,
            height: 100,
            color: CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        )
        let screenFrame = CGRect(x: -200, y: -50, width: 100, height: 50)
        let selection = CGRect(x: -190, y: -45, width: 20, height: 10)
        let snapshot = FrozenDisplaySnapshot(
            displayID: 101,
            screenFrame: screenFrame,
            scaleFactor: 2,
            colorSpaceName: nil,
            image: image
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)
        let result = try session.cropImage(for: AreaSelectionResult(
            target: .rect(selection),
            displayID: 101,
            mode: .screenshot
        ))

        #expect(result.image.width == 40)
        #expect(result.image.height == 20)
        #expect(result.screenRect == selection)
    }

    @Test func rotatedPortraitDisplayCropUsesItsOwnFrameAndScale() throws {
        let image = try makeImage(
            width: 100,
            height: 200,
            color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        )
        let screenFrame = CGRect(x: -1_000, y: 50, width: 50, height: 100)
        let selection = CGRect(x: -975, y: 75, width: 20, height: 30)
        let snapshot = FrozenDisplaySnapshot(
            displayID: 102,
            screenFrame: screenFrame,
            scaleFactor: 2,
            colorSpaceName: nil,
            image: image
        )
        let session = FrozenAreaCaptureSession.fromSnapshot(snapshot)
        let result = try session.cropImage(for: AreaSelectionResult(
            target: .rect(selection),
            displayID: 102,
            mode: .screenshot
        ))

        #expect(result.image.width == 40)
        #expect(result.image.height == 60)
        #expect(result.screenRect == selection)
    }

    @Test func mixedDisplayScaleCompositeKeepsEachDisplayAtItsGlobalPosition() throws {
        let retinaImage = try makeImage(
            width: 200,
            height: 200,
            color: CGColor(red: 1, green: 0, blue: 0, alpha: 1)
        )
        let standardImage = try makeImage(
            width: 100,
            height: 100,
            color: CGColor(red: 0, green: 0, blue: 1, alpha: 1)
        )
        let snapshots = [
            FrozenDisplaySnapshot(
                displayID: 201,
                screenFrame: CGRect(x: -100, y: 0, width: 100, height: 100),
                scaleFactor: 2,
                colorSpaceName: nil,
                image: retinaImage
            ),
            FrozenDisplaySnapshot(
                displayID: 202,
                screenFrame: CGRect(x: 0, y: 0, width: 100, height: 100),
                scaleFactor: 1,
                colorSpaceName: nil,
                image: standardImage
            )
        ]

        let session = FrozenAreaCaptureSession.fromSnapshots(snapshots)
        let selection = CGRect(x: -50, y: 20, width: 100, height: 40)
        let result = try session.cropCompositeImage(for: AreaSelectionResult(
            target: .rect(selection),
            displayID: 201,
            mode: .screenshot,
            displayIDs: [201, 202]
        ))
        let bitmap = NSBitmapImageRep(cgImage: result.image)
        let leftPixel = try #require(bitmap.colorAt(x: 20, y: 40)?.usingColorSpace(.deviceRGB))
        let rightPixel = try #require(bitmap.colorAt(x: 180, y: 40)?.usingColorSpace(.deviceRGB))

        #expect(result.image.width == 200)
        #expect(result.image.height == 80)
        #expect(result.screenRect == selection)
        #expect(leftPixel.redComponent > 0.8)
        #expect(rightPixel.blueComponent > 0.8)
    }
}
