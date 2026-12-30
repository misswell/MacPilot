import AppKit
import AVFoundation
import Testing
@testable import MacPilot

@MainActor
struct RecordingWorkflowTests {
    @Test func stopDuringCountdownInvalidatesThePendingLaunch() throws {
        let recorder = ScreenRecordingModel()
        recorder.applyLoadedSettings(.init(captureMode: .audio, capturesSystemAudio: true, countdownSeconds: 3), activate: false)
        var finish: (() -> Void)?
        var checked = 0
        recorder.hasCaptureAccess = { checked += 1; return false }
        recorder.presentCountdown = { _, callback in finish = callback }
        recorder.start()
        let stale = try #require(finish)
        recorder.stop()
        stale()
        #expect(checked == 0)
        #expect(recorder.errorMessage == nil)
        #expect(recorder.state == .idle)
    }
}

private final class RecordingFixture: ScreenRecordingSession, @unchecked Sendable {
    let result: URL?
    private let lock = NSLock()
    private var stops = 0
    private var cancellations = 0
    var stopCount: Int { lock.withLock { stops } }
    var cancelCount: Int { lock.withLock { cancellations } }
    init(result: URL? = URL(fileURLWithPath: "/fixture/final.mov")) { self.result = result }
    func pause() {}
    func resume() {}
    func stop() async throws -> URL {
        lock.withLock { stops += 1 }
        await Task.yield()
        guard let result else { throw ScreenRecordingError.streamFailed("not saved") }
        return result
    }
    func cancel() async { lock.withLock { cancellations += 1 } }
    func cancelImmediately() { Issue.record("Application shutdown must drain the writer first") }
    func requestFrameSave(completion: @escaping (URL?) -> Void) { completion(nil) }
}

extension RecordingWorkflowTests {
    private func recorder() -> ScreenRecordingModel {
        let model = ScreenRecordingModel()
        model.showNotification = { _, _, _ in }
        return model
    }

    @Test func quitDuringRecordingPauseOrStopDeliversExactlyOnce() async {
        for phase in [ScreenRecordingState.recording, .paused, .stopping] {
            let model = recorder()
            let session = RecordingFixture()
            var histories = [URL]()
            var clock = 10.0
            model.now = { clock }
            model.setShowPreviewAfterRecord(false)
            model.onCompleted = { url, preview in histories.append(url); #expect(!preview) }
            model.adoptStartedSession(session)
            clock += 4
            if phase == .paused { model.pause(); clock += 20 }
            if phase == .stopping { model.stop(); clock += 20 }
            #expect(model.showsQuitChoice == (phase != .stopping))
            let result = await model.finishForTermination(choice: .save)
            #expect(result)
            #expect(session.stopCount == 1)
            #expect(session.cancelCount == 0)
            #expect(histories == [session.result!])
            #expect(model.elapsedTime == 4)
            model.shutdown()
        }
    }

    @Test func quitVetoAndDiscardNeverCascadeIntoSaving() async {
        let model = recorder()
        let session = RecordingFixture()
        model.adoptStartedSession(session)
        let kept = await model.finishForTermination(choice: .keepRecording)
        #expect(!kept && model.state == .recording)
        let discarded = await model.finishForTermination(choice: .discard)
        #expect(discarded)
        #expect(session.cancelCount == 1)
        #expect(session.stopCount == 0)
        #expect(model.lastRecordingURL == nil)
    }

    @Test func failedDeliveryVetoesQuitAndDoesNotPublish() async {
        let model = recorder()
        model.adoptStartedSession(RecordingFixture(result: nil))
        model.stop()
        model.cancel()
        let delivered = await model.finishForTermination(choice: .save)
        #expect(!delivered)
        #expect(model.errorMessage != nil && model.lastRecordingURL == nil)
        #expect(!model.isBusy)
    }

    @Test func interruptionStopsOnceKeepsPartialResultAndExplainsWhy() async {
        let model = recorder()
        let session = RecordingFixture()
        model.adoptStartedSession(session)
        model.pause()
        #expect(model.canSaveFrame)
        model.recordingInterrupted("Disconnected")
        model.recordingInterrupted("Duplicate")
        model.stop()
        model.cancel()
        await model.stopTask?.value
        #expect(session.stopCount == 1)
        #expect(model.lastRecordingURL == session.result)
        #expect(model.errorMessage?.contains("Disconnected") == true)
        #expect(model.state == .idle)
    }

    @Test func audioWithNoInputsDoesNotStartOrRequestTheScreen() {
        let model = recorder()
        model.applyLoadedSettings(.init(captureMode: .audio), activate: false)
        model.hasCaptureAccess = { Issue.record("No screen consent should be requested"); return false }
        model.start()
        #expect(!model.isBusy && model.errorMessage != nil)
        model.setCapturesMicrophone(true)
        model.setCountdownSeconds(1)
        var go: (() -> Void)?
        model.presentCountdown = { _, completion in go = completion }
        model.start()
        #expect(model.activeSettings?.capturesSystemAudio == false)
        model.toggleFromShortcut()
        go?()
        #expect(!model.isBusy)
        model.adoptStartedSession(RecordingFixture())
        #expect(!model.canSaveFrame)
        model.stop()
    }

    @Test func encoderModesRemainExclusiveAcrossSettingsAndDecode() throws {
        let model = recorder()
        model.setWithAlpha(true)
        model.setRecordHDR(true)
        #expect(!model.settings.withAlpha && model.settings.recordHDR)
        #expect(model.settings.effectiveEncoder == .hevc)
        model.setWithAlpha(true)
        #expect(model.settings.withAlpha && !model.settings.recordHDR)
        #expect(ScreenRecordingSettings(background: .clear).background == .clear)
        #expect(ScreenRecordingSettings(recordHDR: true, background: .clear).background == .wallpaper)
        let decoded = try JSONDecoder().decode(ScreenRecordingSettings.self, from: Data(#"{"recordHDR":true,"withAlpha":true}"#.utf8))
        #expect(decoded.withAlpha && !decoded.recordHDR)
        #expect(decoded.effectiveFormat == .mov)
    }

    @Test func failedShortcutReplacementPreservesLiveStopAndStaleIDDoesNothing() async {
        let model = recorder()
        let stop = SmartCaptureShortcutBinding(keyCode: 35, modifiers: [.control, .option, .shift])
        let occupied = SmartCaptureShortcutBinding(keyCode: 31, modifiers: [.control, .option, .shift])
        var ids: [SmartCaptureShortcutBinding: UInt32] = [:]
        var saves = 0
        model.persist = { saves += 1 }
        model.registerShortcut = { binding, id in
            guard binding != model.settings.shortcut, binding != occupied else { return nil }
            ids[binding] = id
            return { ids[binding] = nil }
        }
        defer { model.suspendShortcut(); model.registerShortcut = nil }
        #expect(model.setHotKey(.stop, stop))
        #expect(!model.setHotKey(.stop, occupied))
        #expect(!model.setHotKey(.pauseResume, stop))
        #expect(model.hotKey(for: .stop) == stop && saves == 1)
        #expect(model.unavailableShortcuts.contains(model.settings.shortcut))
        let id = ids[stop] ?? 0
        model.adoptStartedSession(RecordingFixture())
        model.performRegisteredHotKey(id: id)
        #expect(model.state == .stopping)
        await model.stopTask?.value
        model.suspendShortcut()
        model.adoptStartedSession(RecordingFixture())
        model.performRegisteredHotKey(id: id)
        #expect(model.state == .recording)
        model.stop()
        await model.stopTask?.value
    }

    @Test func savedExclusionSurvivesAppExitWithoutDuplicateRows() {
        let running = ScreenBlocklistApp(bundleID: "one", name: "One")
        let apps = ScreenBlocklistApp.includingSaved([running, running], saved: ["two", "one", "two"])
        #expect(apps.map(\.bundleID) == ["one", "two"])
    }
}
