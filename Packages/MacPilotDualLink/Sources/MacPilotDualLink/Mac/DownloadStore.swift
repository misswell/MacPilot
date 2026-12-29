#if os(macOS)
import Foundation
import CryptoKit
import Darwin

// One scheduler owns an instance. A persistent lock file prevents other processes
// from using the same destination; it is intentionally never unlinked.
final class DownloadStore {
    private struct Manifest: Codable {
        let format: Int
        let sourceHash: String
        let length: Int64
        let etag: String
        let chunkSize: Int
        var chunks: [String: String]
    }

    private let directory: Int32
    private let lockFile: Int32
    private let partFile: Int32
    private let destinationName: String
    private let partName: String
    private let metadataName: String
    private let count: Int
    private var manifest: Manifest
    private(set) var completed: Set<Int>
    private var finished = false

    init(destination: URL, source: URL, length: Int64, etag: String, chunkSize: Int,
         cancelled: () -> Bool = { false }) throws {
        guard !cancelled() else { throw CancellationError() }
        guard destination.isFileURL, !destination.lastPathComponent.isEmpty,
              destination.lastPathComponent != ".", destination.lastPathComponent != "..",
              length > 0, chunkSize > 0, Int64(exactly: chunkSize) != nil,
              etag.count >= 2, etag.first == "\"", etag.last == "\"",
              !etag.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw LabFailure("下载参数无效")
        }
        let chunkCount = (length - 1) / Int64(chunkSize) + 1
        guard let count = Int(exactly: chunkCount) else { throw LabFailure("下载分块过多") }
        let destinationName = destination.lastPathComponent
        let partName = destinationName + ".part"
        let metadataName = partName + ".json"
        let lockName = "." + partName + ".lock"
        let parent = destination.deletingLastPathComponent().path
        let directory = open(parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw LabFailure("无法安全访问目标目录，请另存为") }
        var lockFile: Int32 = -1
        var partFile: Int32 = -1
        do {
            lockFile = openat(directory, lockName, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard lockFile >= 0, Self.safeRegularFile(lockFile), flock(lockFile, LOCK_EX | LOCK_NB) == 0 else {
                throw LabFailure("下载文件正在使用或锁文件不安全，请另存为")
            }
            guard try !Self.exists(directory, destinationName) else {
                throw LabFailure("目标文件已存在，请另存为")
            }
            let hasPart = try Self.exists(directory, partName)
            let hasMetadata = try Self.exists(directory, metadataName)
            guard hasPart == hasMetadata else { throw LabFailure("发现不完整的下载记录，请另存为") }
            let sourceHash = Self.digest(Data(source.absoluteString.utf8))
            let expected = Manifest(format: 1, sourceHash: sourceHash, length: length,
                                    etag: etag, chunkSize: chunkSize, chunks: [:])
            var stored: Manifest
            if hasPart {
                partFile = openat(directory, partName, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
                guard partFile >= 0, Self.safeRegularFile(partFile) else {
                    throw LabFailure("临时文件不安全，请另存为")
                }
                var partStat = stat()
                guard fstat(partFile, &partStat) == 0, partStat.st_size == length else {
                    throw LabFailure("临时文件大小不匹配，请另存为")
                }
                let metadata = openat(directory, metadataName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                guard metadata >= 0 else { throw LabFailure("无法读取下载记录，请另存为") }
                defer { close(metadata) }
                guard Self.safeRegularFile(metadata) else { throw LabFailure("下载记录不安全，请另存为") }
                do { stored = try JSONDecoder().decode(Manifest.self, from: Self.readAll(metadata)) }
                catch { throw LabFailure("下载记录损坏，请另存为") }
                guard stored.format == 1, stored.sourceHash == expected.sourceHash,
                      stored.length == length, stored.etag == etag, stored.chunkSize == chunkSize else {
                    throw LabFailure("下载来源或版本不匹配，请另存为")
                }
            } else {
                partFile = openat(directory, partName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                guard partFile >= 0 else { throw LabFailure("无法创建临时文件，请另存为") }
                guard ftruncate(partFile, length) == 0, fsync(partFile) == 0 else {
                    throw LabFailure("无法初始化临时文件")
                }
                stored = expected
                try Self.writeManifest(stored, directory: directory, name: metadataName, createOnly: true)
            }
            var verified = Set<Int>()
            var validChunks: [String: String] = [:]
            for (key, hash) in stored.chunks {
                guard !cancelled() else { throw CancellationError() }
                guard let index = Int(key), String(index) == key, index >= 0, index < count,
                      hash.count == 64, hash.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else {
                    throw LabFailure("下载记录格式无效，请另存为")
                }
                let size = Self.chunkLength(index: index, length: length, chunkSize: chunkSize)
                let data = try Self.readChunk(partFile, offset: Int64(index) * Int64(chunkSize), size: size)
                if Self.digest(data) == hash {
                    verified.insert(index)
                    validChunks[key] = hash
                }
            }
            if validChunks.count != stored.chunks.count {
                stored.chunks = validChunks
                try Self.writeManifest(stored, directory: directory, name: metadataName)
            }
            self.directory = directory
            self.lockFile = lockFile
            self.partFile = partFile
            self.destinationName = destinationName
            self.partName = partName
            self.metadataName = metadataName
            self.count = count
            self.manifest = stored
            self.completed = verified
        } catch {
            if partFile >= 0 { close(partFile) }
            if lockFile >= 0 { close(lockFile) }
            close(directory)
            if error is CancellationError { throw error }
            if let failure = error as? LabFailure { throw failure }
            throw LabFailure("无法打开下载存储，请另存为")
        }
    }

    deinit {
        close(partFile)
        flock(lockFile, LOCK_UN)
        close(lockFile)
        close(directory)
    }

    func commit(index: Int, data: Data) throws {
        guard !finished, index >= 0, index < count,
              data.count == Self.chunkLength(index: index, length: manifest.length, chunkSize: manifest.chunkSize) else {
            throw LabFailure("下载分块序号或大小无效")
        }
        try checkPaths()
        let hash = Self.digest(data)
        if completed.contains(index) {
            guard manifest.chunks[String(index)] == hash else { throw LabFailure("已完成分块内容不一致") }
            return
        }
        let offset = Int64(index) * Int64(manifest.chunkSize)
        try Self.writeAll(partFile, data: data, offset: offset)
        guard fsync(partFile) == 0 else { throw LabFailure("无法同步下载分块") }
        var updated = manifest
        updated.chunks[String(index)] = hash
        try Self.writeManifest(updated, directory: directory, name: metadataName)
        manifest = updated
        completed.insert(index)
    }

    func finish() throws {
        guard !finished, completed.count == count else { throw LabFailure("下载尚未完成") }
        try checkPaths()
        var info = stat()
        guard fstat(partFile, &info) == 0, info.st_size == manifest.length else {
            throw LabFailure("临时文件大小已变化，请另存为")
        }
        // Verify again before publication, including chunks modified after opening.
        for index in 0..<count {
            let size = Self.chunkLength(index: index, length: manifest.length, chunkSize: manifest.chunkSize)
            let data = try Self.readChunk(partFile, offset: Int64(index) * Int64(manifest.chunkSize), size: size)
            guard Self.digest(data) == manifest.chunks[String(index)] else {
                throw LabFailure("下载分块校验失败，请重新打开下载")
            }
        }
        guard fsync(partFile) == 0 else { throw LabFailure("无法同步下载文件") }
        // linkat is atomic and fails if anything, including a symlink, exists at the destination.
        guard linkat(directory, partName, directory, destinationName, 0) == 0 else {
            throw LabFailure("无法发布下载文件，目标可能已存在，请另存为")
        }
        finished = true
        guard fsync(directory) == 0 else { throw LabFailure("下载文件已发布，但无法确认目录同步") }
        guard unlinkat(directory, partName, 0) == 0, unlinkat(directory, metadataName, 0) == 0,
              fsync(directory) == 0 else {
            throw LabFailure("下载文件已发布，但临时记录清理失败")
        }
    }

    private static func chunkLength(index: Int, length: Int64, chunkSize: Int) -> Int {
        Int(min(Int64(chunkSize), length - Int64(index) * Int64(chunkSize)))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func safeRegularFile(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1
    }

    private func checkPaths() throws {
        var opened = stat()
        var current = stat()
        guard fstat(partFile, &opened) == 0, fstatat(directory, partName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              (current.st_mode & S_IFMT) == S_IFREG, current.st_nlink == 1,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            throw LabFailure("临时文件已变化，请另存为")
        }
        guard fstatat(directory, metadataName, &current, AT_SYMLINK_NOFOLLOW) == 0,
              (current.st_mode & S_IFMT) == S_IFREG, current.st_nlink == 1 else {
            throw LabFailure("下载记录已变化，请另存为")
        }
    }

    private static func exists(_ directory: Int32, _ name: String) throws -> Bool {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return true }
        guard errno == ENOENT else { throw LabFailure("无法检查下载文件，请另存为") }
        return false
    }

    private static func readAll(_ fd: Int32) throws -> Data {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 0, info.st_size <= 64 * 1024 * 1024 else {
            throw LabFailure("下载记录过大或无法读取")
        }
        return try readChunk(fd, offset: 0, size: Int(info.st_size))
    }

    private static func readChunk(_ fd: Int32, offset: Int64, size: Int) throws -> Data {
        var data = Data(count: size)
        try data.withUnsafeMutableBytes { bytes in
            var done = 0
            while done < size {
                let n = pread(fd, bytes.baseAddress!.advanced(by: done), size - done, offset + Int64(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw LabFailure("无法读取下载分块") }
                done += n
            }
        }
        return data
    }

    private static func writeAll(_ fd: Int32, data: Data, offset: Int64) throws {
        try data.withUnsafeBytes { bytes in
            var done = 0
            while done < data.count {
                let n = pwrite(fd, bytes.baseAddress!.advanced(by: done), data.count - done, offset + Int64(done))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw LabFailure("无法写入下载分块") }
                done += n
            }
        }
    }

    private static func writeManifest(_ value: Manifest, directory: Int32, name: String,
                                      createOnly: Bool = false) throws {
        let data: Data
        do { data = try JSONEncoder().encode(value) } catch { throw LabFailure("无法编码下载记录") }
        guard data.count <= 64 * 1024 * 1024 else { throw LabFailure("下载记录过大，请增大分块后另存为") }
        let temporary = ".download-" + UUID().uuidString + ".tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw LabFailure("无法创建下载记录") }
        defer { close(fd); unlinkat(directory, temporary, 0) }
        try writeAll(fd, data: data, offset: 0)
        guard fsync(fd) == 0 else { throw LabFailure("无法同步下载记录") }
        if createOnly {
            guard renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0 else {
                throw LabFailure("下载记录已存在，请另存为")
            }
        } else {
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
                  renameat(directory, temporary, directory, name) == 0 else {
                throw LabFailure("下载记录已变化，请另存为")
            }
        }
        guard fsync(directory) == 0 else { throw LabFailure("无法同步下载记录目录") }
    }
}
#endif
