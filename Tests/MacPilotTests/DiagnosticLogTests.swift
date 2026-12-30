import Darwin
import Foundation
import Testing
@testable import MacPilot

private final class DiagnosticLogWriteProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func mark() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var didRun: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

struct DiagnosticLogTests {
    @Test func logLevelFiltersVerboseMessages() {
        #expect(LogLevel.warning.allows(.error))
        #expect(LogLevel.warning.allows(.warning))
        #expect(!LogLevel.warning.allows(.info))
        #expect(!LogLevel.none.allows(.error))
    }

    @Test func diagnosticLogWritesAreQueuedOffTheCallingThread() {
        let queue = DispatchQueue(label: "com.misswell.macpilot.tests.diagnostic-log")
        let probe = DiagnosticLogWriteProbe()
        queue.suspend()
        defer { queue.resume() }

        DiagnosticLogWriteScheduling.enqueue(on: queue) {
            probe.mark()
        }

        #expect(!probe.didRun)
    }

    @Test func exitWaitsForEarlierWritesButCanTimeOut() {
        let queue = DispatchQueue(label: "com.misswell.macpilot.tests.exit")
        let probe = DiagnosticLogWriteProbe()
        queue.suspend()
        DiagnosticLogWriteScheduling.enqueue(on: queue) { probe.mark() }
        #expect(!DiagnosticLog.flushBeforeExit(on: queue, timeout: .milliseconds(5)))
        queue.resume()
        #expect(DiagnosticLog.flushBeforeExit(on: queue, timeout: .seconds(2)))
        #expect(probe.didRun)
    }

    @Test func logRetentionKeepsOnlyTheLastDay() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"

        func line(at date: Date, message: String) -> String {
            "[\(formatter.string(from: date))] [Test] \(message)"
        }

        let oneDay: TimeInterval = 24 * 60 * 60
        let content = [
            line(at: now.addingTimeInterval(-oneDay - 1), message: "old"),
            line(at: now.addingTimeInterval(-oneDay), message: "boundary"),
            line(at: now.addingTimeInterval(-60), message: "recent"),
            "legacy line without a timestamp"
        ].joined(separator: "\n") + "\n"

        let retained = DiagnosticLog.retainedLogContent(content, now: now)

        #expect(!retained.contains("old"))
        #expect(retained.contains("boundary"))
        #expect(retained.contains("recent"))
        #expect(!retained.contains("legacy line without a timestamp"))
        #expect(retained.hasSuffix("\n"))
    }

    @Test func fileHandleAppendAddsDataAfterExistingContent() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiagnosticLogTests-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }

        try Data("existing\n".utf8).write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }

        try DiagnosticLog.append(Data("new\n".utf8), to: handle)

        let contents = try String(contentsOf: url, encoding: .utf8)
        #expect(contents == "existing\nnew\n")
    }

    @Test func fileHandleWriteFailureIsThrownInsteadOfTerminating() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiagnosticLogTests-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }

        try Data("readonly\n".utf8).write(to: url)
        let descriptor = open(url.path, O_RDONLY)
        #expect(descriptor >= 0)
        guard descriptor >= 0 else { return }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)

        _ = withExtendedLifetime(handle) {
            #expect(throws: (any Error).self) {
                try DiagnosticLog.append(Data("line\n".utf8), to: handle)
            }
        }
    }
}
