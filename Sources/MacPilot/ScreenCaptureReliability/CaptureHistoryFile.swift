import Darwin
import Foundation

/// A path may now point to a different file or even a directory. Never grant
/// removal permission from the path alone, including for pre-upgrade entries.
struct CaptureHistoryFileIdentity: Codable, Hashable, Sendable {
    private let device: Int32
    private let inode: UInt64
    private let created: Int
    private let createdNanos: Int
    private let modified: Int
    private let modifiedNanos: Int
    let size: Int64

    init?(_ url: URL) {
        guard url.isFileURL else { return nil }
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in
            guard let path else { return false }
            return lstat(path, &info) == 0
        }), (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        created = info.st_birthtimespec.tv_sec
        createdNanos = info.st_birthtimespec.tv_nsec
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        size = info.st_size
    }
}

enum CaptureHistoryFileStatus: Equatable, Sendable {
    case available, unverified, changed, unavailable

    static func check(_ item: SmartCaptureHistoryItem) -> Self {
        guard let actual = CaptureHistoryFileIdentity(item.url) else { return .unavailable }
        guard let expected = item.fileIdentity else { return .unverified }
        return actual == expected ? .available : .changed
    }
}

enum CaptureHistoryFile {
    enum Failure: Error { case changed, incompatible }

    static func trash(
        _ item: SmartCaptureHistoryItem,
        move: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) throws {
        guard CaptureHistoryFileStatus.check(item) == .available else { throw Failure.changed }
        try move(item.url)
    }

    /// Relocation requires a user-selected file. For an identified original
    /// even a same-sized replacement must not gain its identity.
    static func relocated(_ item: SmartCaptureHistoryItem, to url: URL) throws -> SmartCaptureHistoryItem {
        guard let current = CaptureHistoryFileIdentity(url),
              url.pathExtension.lowercased() == item.url.pathExtension.lowercased(),
              item.fileIdentity.map({ $0 == current }) ?? (item.byteCount > 0 && current.size == item.byteCount)
        else { throw Failure.incompatible }
        return SmartCaptureHistoryItem(
            id: item.id, url: url, date: item.date, width: item.width, height: item.height,
            byteCount: current.size, kind: item.kind, duration: item.duration, fileIdentity: current
        )
    }
}
