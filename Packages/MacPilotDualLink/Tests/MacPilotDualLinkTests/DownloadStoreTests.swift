@testable import MacPilotDualLink
import XCTest
import Foundation

final class DownloadStoreTests: XCTestCase {
    private func withDirectory(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("DownloadStoreTests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }

    private let source = URL(string: "https://example.test/file?token=private-value")!

    private func open(_ destination: URL, source: URL? = nil, etag: String = "\"version-1\"",
                      chunkSize: Int = 4) throws -> DownloadStore {
        try DownloadStore(destination: destination, source: source ?? self.source,
                          length: 10, etag: etag, chunkSize: chunkSize)
    }

    func testResumeVerifiesChunksAndPublishesExactBytes() throws {
        try withDirectory { dir in
            let destination = dir.appendingPathComponent("download.bin")
            do {
                let store = try open(destination)
                try store.commit(index: 0, data: Data("abcd".utf8))
                try store.commit(index: 2, data: Data("ij".utf8))
                XCTAssertEqual(store.completed, [0, 2])
            }
            let metadata = try String(contentsOf: dir.appendingPathComponent("download.bin.part.json"), encoding: .utf8)
            XCTAssertFalse(metadata.contains("private-value"))
            XCTAssertFalse(metadata.contains("example.test"))
            let resumed = try open(destination)
            XCTAssertEqual(resumed.completed, [0, 2])
            try resumed.commit(index: 1, data: Data("efgh".utf8))
            try resumed.finish()
            XCTAssertEqual(try Data(contentsOf: destination), Data("abcdefghij".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("download.bin.part").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("download.bin.part.json").path))
        }
    }

    func testCancelDuringVerificationPreservesResumeDataAndReleasesLock() throws {
        try withDirectory { dir in
            let destination = dir.appendingPathComponent("restart.bin")
            do {
                let first = try open(destination)
                try first.commit(index: 0, data: Data("abcd".utf8))
                try first.commit(index: 1, data: Data("efgh".utf8))
            }
            var checks = 0
            XCTAssertThrowsError(try DownloadStore(
                destination: destination, source: source, length: 10, etag: #""version-1""#,
                chunkSize: 4, cancelled: { checks += 1; return checks == 3 }
            )) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(try open(destination).completed, [0, 1])
        }
    }

    func testOnlyCorruptedChunksAreDiscardedOnResume() throws {
        try withDirectory { dir in
            let destination = dir.appendingPathComponent("download.bin")
            do {
                let store = try open(destination)
                try store.commit(index: 0, data: Data("abcd".utf8))
                try store.commit(index: 1, data: Data("efgh".utf8))
            }
            let part = dir.appendingPathComponent("download.bin.part")
            let file = try FileHandle(forWritingTo: part)
            try file.seek(toOffset: 0)
            try file.write(contentsOf: Data("X".utf8))
            try file.close()
            let resumed = try open(destination)
            XCTAssertEqual(resumed.completed, [1])
            try resumed.commit(index: 0, data: Data("abcd".utf8))
            try resumed.commit(index: 2, data: Data("ij".utf8))
            try resumed.finish()
            XCTAssertEqual(try Data(contentsOf: destination), Data("abcdefghij".utf8))
        }
    }

    func testRejectsConcurrentOwnerAndVersionMismatch() throws {
        try withDirectory { dir in
            let destination = dir.appendingPathComponent("download.bin")
            do {
                let first = try open(destination)
                XCTAssertThrowsError(try open(destination)) { XCTAssertTrue($0 is LabFailure) }
                withExtendedLifetime(first) {}
            }
            XCTAssertThrowsError(try open(destination, etag: "\"version-2\""))
            XCTAssertThrowsError(try open(destination, chunkSize: 5))
            XCTAssertThrowsError(try open(destination, source: URL(string: "https://other.test/")!))
            XCTAssertNoThrow(try open(destination))
        }
    }

    func testRejectsOrphanAndSymlinkWithoutTouchingTheirTargets() throws {
        try withDirectory { dir in
            let destination = dir.appendingPathComponent("download.bin")
            let part = dir.appendingPathComponent("download.bin.part")
            let victim = dir.appendingPathComponent("victim")
            try Data("untouched".utf8).write(to: victim)
            try FileManager.default.createSymbolicLink(at: part, withDestinationURL: victim)
            XCTAssertThrowsError(try open(destination))
            XCTAssertEqual(try Data(contentsOf: victim), Data("untouched".utf8))
            try FileManager.default.removeItem(at: part)
            try Data("orphan".utf8).write(to: part)
            XCTAssertThrowsError(try open(destination))
            XCTAssertEqual(try Data(contentsOf: part), Data("orphan".utf8))
        }
    }

    func testNeverOverwritesDestinationCreatedBeforePublish() throws {
        try withDirectory { dir in
            let destination = dir.appendingPathComponent("download.bin")
            let store = try open(destination)
            try store.commit(index: 0, data: Data("abcd".utf8))
            try store.commit(index: 1, data: Data("efgh".utf8))
            try store.commit(index: 2, data: Data("ij".utf8))
            try Data("existing".utf8).write(to: destination)
            XCTAssertThrowsError(try store.finish())
            XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
        }
    }

    func testInvalidChunksAndWeakETagAreRejected() throws {
        try withDirectory { dir in
            let destination = dir.appendingPathComponent("download.bin")
            XCTAssertThrowsError(try open(destination, etag: "W/\"weak\""))
            let store = try open(destination)
            XCTAssertThrowsError(try store.commit(index: -1, data: Data()))
            XCTAssertThrowsError(try store.commit(index: 2, data: Data("bad".utf8)))
            XCTAssertThrowsError(try store.finish())
            XCTAssertTrue(store.completed.isEmpty)
            try store.commit(index: 0, data: Data("abcd".utf8))
            XCTAssertThrowsError(try store.commit(index: 0, data: Data("xxxx".utf8)))
            XCTAssertEqual(store.completed, [0])
        }
    }
}
