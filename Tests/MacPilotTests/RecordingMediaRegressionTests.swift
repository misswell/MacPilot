import AppKit
import AVFoundation
import Testing
@testable import MacPilot

struct RecordingMediaRegressionTests {
    @Test func videoAndAudioClipsPreserveBothTracksAndSource() async throws {
        let folder = try RecordingDeliveryTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        for (ext, type) in [("m4a", AVFileType.m4a), ("mov", .mov), ("mp4", .mp4)] {
            let source = folder.appendingPathComponent("clip.\(ext)")
            try await RecordingDeliveryTests.fixture(source, video: ext != "m4a", type: type)
            let original = try Data(contentsOf: source)
            let taken = folder.appendingPathComponent("clip.trimmed.\(ext)")
            let marker = Data([2, 5, 6])
            try marker.write(to: taken)
            let result = try await SmartMediaEditing.trim(url: source, start: 0.15, end: 0.9)
            #expect(result.pathExtension == ext && result != taken)
            #expect(try Data(contentsOf: taken) == marker)
            #expect(try Data(contentsOf: source) == original)
            let asset = AVURLAsset(url: result)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let videos = try await asset.loadTracks(withMediaType: .video)
            #expect(tracks.count == 2)
            #expect(videos.count == (ext == "m4a" ? 0 : 1))
            #expect(abs(try await asset.load(.duration).seconds - 0.75) < 0.1)
            let cancelled = Task { try await SmartMediaEditing.trim(url: source, start: 0, end: 0.4) }
            cancelled.cancel()
            await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        }
    }

    @Test func flacClipKeepsTheLosslessContainerAndSignal() async throws {
        let folder = try RecordingDeliveryTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("clip.m4a")
        try await RecordingDeliveryTests.fixture(source, video: false, type: .m4a)
        let file = folder.appendingPathComponent("mix.caf")
        let mixed = await ScreenRecordingAudioMixer.mixAndRemux(inputURL: source, outputURL: file,
                                                               container: .caf, format: .flac)
        let result = try await SmartMediaEditing.trim(url: mixed.get(), start: 0.20, end: 0.95)
        #expect(result.pathExtension == "caf")
        try RecordingDeliveryTests.verifyFrequencies(result)
        let waveform = await SmartMediaEditing.waveform(result)
        #expect(waveform.count == 120)
        #expect(waveform.contains { $0 > 0.1 })
    }

    @Test func editorAndExportUseOneRangeContract() {
        #expect(!SmartMediaEditing.valid(start: 0, end: 0.05, duration: 1))
        #expect(!SmartMediaEditing.valid(start: 0, end: 0.2, duration: 1))
        #expect(!SmartMediaEditing.valid(start: 0, end: 0.25, duration: 0.2))
        #expect(!SmartMediaEditing.valid(start: .nan, end: 0.4, duration: 1))
        #expect(!SmartMediaEditing.valid(start: 0.1, end: .infinity, duration: 1))
        #expect(SmartMediaEditing.valid(start: 0.1, end: 0.35, duration: 0.35))
    }
}

extension RecordingMediaRegressionTests {
    @Test @MainActor func previewAndHistoryAreIndependentAndAReplacementCannotBeDeleted() async throws {
        let folder = try RecordingDeliveryTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "RecordingMedia-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let source = folder.appendingPathComponent("clip.m4a")
        try await RecordingDeliveryTests.fixture(source, video: false, type: .m4a)
        let model = ScreenCaptureModel()
        model.mediaHistoryDefaults = defaults
        defer { model.shutdown() }
        model.shouldKeepRecordingHistory = { false }
        model.showRecordingQuickAccess(url: source, showPreview: false)
        #expect(SmartCaptureHistoryStore.entries(defaults: defaults).isEmpty)
        model.shouldKeepRecordingHistory = { true }
        model.showRecordingQuickAccess(url: source, showPreview: false)
        let entry = try #require(model.captureHistory.first)
        #expect(entry.isRecordingAudio)
        #expect(SmartCaptureHistoryStore.entries(defaults: defaults).count == 1)
        #expect(model.testSmartCaptureController == nil)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        #expect(RecordingFile.copy(source, entry.fileIdentity, to: board))
        #expect(board.string(forType: .fileURL) == source.absoluteString)
        board.clearContents()
        board.setString("keep", forType: .string)
        try FileManager.default.moveItem(at: source, to: folder.appendingPathComponent("old.m4a"))
        #expect(!RecordingFile.copy(source, entry.fileIdentity, to: board))
        let marker = Data([42])
        try marker.write(to: source)
        #expect(!RecordingFile.copy(source, entry.fileIdentity, to: board))
        #expect(board.string(forType: .string) == "keep")
        let removed = await model.deleteRecordedMedia(entry, persisted: true)
        #expect(!removed)
        #expect(try Data(contentsOf: source) == marker)
        #expect(model.captureHistory.first?.fileIdentity == entry.fileIdentity)
    }

    @Test @MainActor func magnifierNeverCoversItsOwnInputOrLeavesTheSelectedDisplay() throws {
        let area = CGRect(x: -1800, y: 350, width: 1600, height: 1080)
        let size = CGSize(width: 402, height: 348)
        for point in [area.origin, CGPoint(x: area.midX, y: area.midY), CGPoint(x: area.maxX - 2, y: area.maxY - 2)] {
            let origin = try #require(ScreenRecordingMagnifier.placement(at: point, size: size, in: area))
            let output = CGRect(origin: origin, size: size)
            #expect(area.contains(output))
            #expect(!output.intersects(CGRect(x: point.x - 67, y: point.y - 58, width: 134, height: 116)))
        }
        #expect(ScreenRecordingMagnifier.placement(at: .zero, size: size, in: CGRect(origin: .zero, size: size)) == nil)
    }

    @Test func recordingHistoryDecodesOldSettingsAndPreservesOptOut() throws {
        let old = try JSONDecoder().decode(ScreenRecordingSettings.self, from: Data("{}".utf8))
        #expect(old.keepRecordingHistory)
        var current = old
        current.keepRecordingHistory = false
        let copy = try JSONDecoder().decode(ScreenRecordingSettings.self, from: JSONEncoder().encode(current))
        #expect(!copy.keepRecordingHistory)
    }
}

extension RecordingMediaRegressionTests {
    @Test func unavailableCustomFolderIsNeverRecreatedOrReplacedByTheDefault() throws {
        let root = try RecordingDeliveryTests.folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("移动硬盘 Demo", isDirectory: true)
        var settings = ScreenRecordingSettings()
        settings.outputFolder = folder.path
        #expect(throws: CocoaError.self) { try ScreenRecordingOutput.prepareFolder(for: settings) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(try ScreenRecordingOutput.prepareFolder(for: settings).path == folder.path)
        settings.outputFolder = folder.appendingPathComponent("file").path
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: settings.outputFolder))
        #expect(throws: CocoaError.self) { try ScreenRecordingOutput.prepareFolder(for: settings) }
    }
}
