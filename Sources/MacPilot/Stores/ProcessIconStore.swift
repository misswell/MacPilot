import AppKit
import MacPilotDockGroupsCore

/// Resolves process icons outside SwiftUI body evaluation. A monitor owns one
/// store and releases its pending work and decoded images when it stops.
@MainActor
final class ProcessIconStore: ObservableObject {
    @Published private(set) var images: [String: NSImage] = [:]

    private var queuedPaths: [String] = []
    private var loadTask: Task<Void, Never>?
    private var generation = UUID()

    var count: Int { images.count }
    var estimatedBytes: Int { images.count * 26 * 26 * 4 }

    func image(for path: String) -> NSImage? { images[path] }

    func request(paths: [String]) {
        var wanted = Set<String>()
        let unique = paths.prefix(100).filter { wanted.insert($0).inserted }
        if !Set(images.keys).isSubset(of: wanted) {
            images = images.filter { wanted.contains($0.key) }
        }
        queuedPaths = unique.filter { images[$0] == nil }
        guard !queuedPaths.isEmpty, loadTask == nil else { return }
        let currentGeneration = generation
        loadTask = Task { [weak self] in
            while let self, self.generation == currentGeneration,
                  !Task.isCancelled, !self.queuedPaths.isEmpty {
                // Every visible row observes this store. Decode serially and
                // publish a small batch instead of invalidating all rows per icon.
                let batch = Array(self.queuedPaths.prefix(8))
                let worker = Task.detached(priority: .utility) {
                    var results: [String: Data] = [:]
                    for path in batch {
                        guard !Task.isCancelled else { break }
                        results[path] = DockGroupIconThumbnail.pngData(
                            forFileAt: URL(fileURLWithPath: path), pointSize: 26
                        )
                    }
                    return results
                }
                let data = await withTaskCancellationHandler {
                    await worker.value
                } onCancel: {
                    worker.cancel()
                }
                guard self.generation == currentGeneration, !Task.isCancelled else { return }
                // A newer sample may have replaced the queue while we waited.
                // Consume only paths that are still requested, including misses.
                var loaded: [String: NSImage] = [:]
                self.queuedPaths.removeAll { path in
                    guard batch.contains(path) else { return false }
                    if let bytes = data[path] { loaded[path] = NSImage(data: bytes) }
                    return true
                }
                if !loaded.isEmpty { self.images.merge(loaded) { _, new in new } }
            }
            if let self, self.generation == currentGeneration { self.loadTask = nil }
        }
    }

    func clear() {
        generation = UUID()
        loadTask?.cancel()
        loadTask = nil
        queuedPaths.removeAll()
        images.removeAll()
    }
}
