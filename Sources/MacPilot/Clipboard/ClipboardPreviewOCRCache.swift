import Foundation

/// One visible image at a time. A recreated detail view can join the same work,
/// and completed results live beside the immutable image, outside history JSON.
@MainActor
final class ClipboardPreviewOCRCache {
    private let directoryOverride: URL?
    private var directory: URL { directoryOverride ?? ClipboardContentStore.directory }
    private var pending: (id: UUID, task: Task<ClipboardPreviewOCR, Never>)?

    init(directory: URL? = nil) {
        directoryOverride = directory
    }

    func result(
        for item: ClipboardItem,
        using recognize: @escaping @MainActor (ClipboardItem) async -> ClipboardPreviewOCR = {
            await ClipboardPreviewOCR.recognize($0)
        }
    ) async -> ClipboardPreviewOCR {
        guard item.isImage, !Task.isCancelled else { return .failed }
        if let pending, pending.id == item.id { return await pending.task.value }
        // Don't queue a whole list of images behind Vision when navigating by keyboard.
        cancelAll()
        let image = ClipboardContentStore.previewImageFile(for: item)
        if let image, let cached = read(image) { return cached }

        let task = Task { @MainActor in
            let result = await recognize(item)
            guard !Task.isCancelled else { return ClipboardPreviewOCR.failed }
            if let image { save(result, for: image) }
            return result
        }
        pending = (item.id, task)
        let result = await task.value
        if pending?.task == task { pending = nil }
        return result
    }

    func cancelAll() {
        pending?.task.cancel()
        pending = nil
    }

    private static let byteLimit = 64 * 1024

    private func read(_ image: String) -> ClipboardPreviewOCR? {
        let url = directory.appendingPathComponent(image + ClipboardContentStore.ocrSuffix)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.byteLimit,
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text.isEmpty ? .empty : .text(text)
    }

    private func save(_ result: ClipboardPreviewOCR, for image: String) {
        let data: Data
        switch result {
        case .failed: return
        case .empty: data = Data()
        case .text(let text):
            guard text.utf8.count <= Self.byteLimit else { return }
            data = Data(text.utf8)
        }
        // History deletion, trimming and this small atomic commit are serialized
        // on MainActor. Never recreate a file after its image has been removed.
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(image).path) else { return }
        try? data.write(to: directory.appendingPathComponent(image + ClipboardContentStore.ocrSuffix), options: .atomic)
    }
}
