import AppKit
import Foundation
import ImageIO

/// 剪切板内容文件的磁盘存储。
///
/// 剪贴板历史（尤其是图片）不应常驻内存，也不应 base64 进 JSON。
/// 这里把每条内容按 `itemID-index` 写成独立文件，内存/JSON 只保留
/// 类型、文件名和大小，展示或粘贴时才从磁盘按需读取。
enum ClipboardContentStore {
    /// 内容文件目录；测试可临时覆盖（用后恢复 nil）。
    nonisolated(unsafe) static var directoryOverride: URL?

    private static let defaultDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("MacPilot/Clipboard", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    static var directory: URL {
        directoryOverride ?? defaultDirectory
    }

    static func listFiles() -> [String] {
        return (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    static func write(_ data: Data, itemID: UUID, index: Int) -> String? {
        let fileName = "\(itemID.uuidString)-\(index).bin"
        let url = directory.appendingPathComponent(fileName)
        do {
            try data.write(to: url, options: .atomic)
            return fileName
        } catch {
            return nil
        }
    }

    static func read(file: String) -> Data? {
        try? Data(contentsOf: fileURL(for: file))
    }

    /// Keep the encoded image independently of the screenshot cache and its
    /// pasteboard lease. Copying the file avoids decoding or re-encoding it.
    static func importScreenshot(from url: URL, itemID: UUID) -> ClipboardContent? {
        let source = url.resolvingSymlinksInPath()
        guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
              let type = CGImageSourceGetType(image).map({ $0 as String }),
              ClipboardItem.imageTypeRawValues.contains(type),
              let size = try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0 else { return nil }
        let name = "\(itemID.uuidString)-0.bin"
        let destination = fileURL(for: name)
        do {
            try FileManager.default.copyItem(at: source, to: destination)
            return ClipboardContent(type: type, file: name, size: size)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            return nil
        }
    }

    static func fileURL(for file: String) -> URL {
        directory.appendingPathComponent(file)
    }

    // Match boundedImage's first representation. Only store derived data beside
    // files this record owns, so the existing UUID deletion and clear-all apply.
    static let ocrSuffix = ".ocr-v1.bin"

    static func previewImageFile(for item: ClipboardItem) -> String? {
        guard let file = item.contents.first(where: { ClipboardItem.imageTypeRawValues.contains($0.type) })?.file,
              file.hasPrefix(item.id.uuidString + "-"), file.hasSuffix(".bin"),
              !file.contains("/") else { return nil }
        return file
    }

    /// Called only after supersedes verified all non-transient payloads. A
    /// multi-image record can reorder representations and change the first one.
    static func transferOCRIfUnambiguous(from old: ClipboardItem, to new: ClipboardItem) {
        guard let source = previewImageFile(for: old), let target = previewImageFile(for: new),
              old.contents.filter({ ClipboardItem.imageTypeRawValues.contains($0.type) }).count == 1 else { return }
        try? FileManager.default.moveItem(at: fileURL(for: source + ocrSuffix), to: fileURL(for: target + ocrSuffix))
    }

    /// Replaces an inline value with a file reference when it is large enough
    /// (or is an image). Callers should use this at the history boundary so a
    /// producer cannot accidentally publish a large `Data` value into the
    /// long-lived history model.
    static func externalized(
        _ content: ClipboardContent,
        itemID: UUID,
        index: Int
    ) -> ClipboardContent {
        guard content.file == nil,
              let value = content.value,
              shouldExternalizeContent(type: content.type, dataSize: value.count),
              let file = write(value, itemID: itemID, index: index) else {
            return content
        }
        return ClipboardContent(type: content.type, file: file, size: value.count)
    }

    /// 把条目里仍内联的大数据（图片、>64KB）整体替换为磁盘文件引用。
    /// 加载旧版历史与接收新条目共用这一条路径。
    static func externalizeInlineContent(in item: ClipboardItem) -> ClipboardItem {
        var contents = item.contents
        var changed = false
        for index in contents.indices {
            let externalized = externalized(
                contents[index],
                itemID: item.id,
                index: index
            )
            guard externalized != contents[index] else { continue }
            contents[index] = externalized
            changed = true
        }
        guard changed else { return item }
        var updated = item
        updated.contents = contents
        return updated
    }

    /// 删除一个条目对应的所有内容文件（文件名以 `itemID-` 开头）。
    static func delete(itemID: UUID) {
        delete(itemIDs: [itemID])
    }

    /// 批量删除多个条目的内容文件：整批只列举一次目录。
    /// 清除未固定记录和裁剪历史时，逐条列举会让耗时随条目数乘上目录大小。
    static func delete(
        itemIDs: Set<UUID>,
        listFiles: () -> [String] = ClipboardContentStore.listFiles
    ) {
        guard !itemIDs.isEmpty else { return }
        let identifiers = Set(itemIDs.map(\.uuidString))
        for file in listFiles() where belongs(file, to: identifiers) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    /// 内容文件名是 `<UUID>-<index>.bin`（识别缓存再加 `.ocr-v1.bin` 后缀）。
    private static func belongs(_ file: String, to identifiers: Set<String>) -> Bool {
        guard file.count > 36 else { return false }
        let end = file.index(file.startIndex, offsetBy: 36)
        return file[end] == "-" && identifiers.contains(String(file[file.startIndex..<end]))
    }

    static func deleteAll() {
        for file in listFiles() where file.hasSuffix(".bin") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(file))
        }
    }

    /// Removes content files that are no longer referenced by the persisted
    /// history. The screenshot pasteboard cache uses a different extension and
    /// is intentionally left untouched.
    static func deleteUnreferencedFiles(referencedFileNames: Set<String>) {
        for file in listFiles() where file.hasSuffix(".bin") && !referencedFileNames.contains(file) {
            if file.hasSuffix(ocrSuffix),
               referencedFileNames.contains(String(file.dropLast(ocrSuffix.count))) { continue }
            try? FileManager.default.removeItem(at: fileURL(for: file))
        }
    }

    /// 判断一段内容是否需要落盘（图片一律落盘；其他类型超过 64KB 落盘）。
    static func shouldExternalizeContent(type: String, dataSize: Int) -> Bool {
        let imageTypes: Set<String> = [
            NSPasteboard.PasteboardType.tiff.rawValue,
            NSPasteboard.PasteboardType.png.rawValue,
            NSPasteboard.PasteboardType.jpeg.rawValue,
            NSPasteboard.PasteboardType.heic.rawValue,
        ]
        return imageTypes.contains(type) || dataSize > 64 * 1024
    }
}
