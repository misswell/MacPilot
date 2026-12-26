//
//  ClipboardHistoryStorage.swift
//  MacPilot
//
//  剪贴板历史的磁盘职责：加载、防抖保存、终止前落盘、旧版内联数据迁移。
//

import Foundation
import OSLog

@MainActor
final class ClipboardHistoryStorage {
    nonisolated private static let logger = Logger(subsystem: "com.misswell.macpilot", category: "Clipboard")

    let storageURL: URL
    let isDefaultStorage: Bool
    private var saveTask: Task<Void, Never>?

    private let writer = DispatchQueue(label: "MacPilot.ClipboardHistory.writer", qos: .utility)
    private var writesBlocked = false
    private(set) var needsRecovery = false
    private var recoveryFolder: URL { storageURL.appendingPathExtension("recovery") }
    var canCollectAttachments: Bool {
        isDefaultStorage && !writesBlocked && !needsRecovery &&
            !FileManager.default.fileExists(atPath: recoveryFolder.path)
    }

    init(storageURL: URL? = nil) {
        let defaultURL = Self.defaultStorageURL()
        let resolved = storageURL ?? defaultURL
        self.storageURL = resolved
        self.isDefaultStorage = resolved == defaultURL
    }

    // MARK: - Load

    func loadItems() -> [ClipboardItem]? {
        let data: Data
        do {
            data = try Data(contentsOf: storageURL)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            writesBlocked = true
            Self.logger.error("Clipboard history read failed. Preserving original.")
            return nil
        }
        let decoder = JSONDecoder()
        if let items = try? decoder.decode([ClipboardItem].self, from: data) { return items }

        // Keep the damaged index in place on a read-only launch. A later edit
        // must first preserve it, including references from unreadable rows.
        needsRecovery = true
        guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return nil }
        return rows.compactMap { row in
            guard let bytes = try? JSONSerialization.data(withJSONObject: row, options: .fragmentsAllowed) else {
                return nil
            }
            return try? decoder.decode(ClipboardItem.self, from: bytes)
        }
    }

    func scheduleSave(_ items: [ClipboardItem]) {
        guard !writesBlocked else { return }
        if needsRecovery {
            do {
                try FileManager.default.createDirectory(at: recoveryFolder, withIntermediateDirectories: true)
                try FileManager.default.copyItem(
                    at: storageURL, to: recoveryFolder.appendingPathComponent(UUID().uuidString + ".json")
                )
                needsRecovery = false
            } catch {
                Self.logger.error("Clipboard recovery copy failed. Preserving original.")
                return
            }
        }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.enqueueSave(items)
        }
    }

    // Submission and cancellation are ordered on MainActor. Even if an old
    // encode is already in flight, the final write runs after it on the FIFO.
    func enqueueSave(_ items: [ClipboardItem]) {
        guard !writesBlocked, !needsRecovery else { return }
        let url = storageURL
        writer.async {
            do { try Self.persist(items, to: url) }
            catch { Self.logger.error("Clipboard save failed: \(error.localizedDescription)") }
        }
    }

    func flush(_ items: [ClipboardItem]) {
        saveTask?.cancel()
        saveTask = nil
        guard !writesBlocked, !needsRecovery else { return }
        let url = storageURL
        do { try writer.sync { try Self.persist(items, to: url) } }
        catch { Self.logger.error("Clipboard flush failed: \(error.localizedDescription)") }
    }

    private nonisolated static func persist(_ items: [ClipboardItem], to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(items)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Defaults

    private static func defaultStorageURL() -> URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacPilot", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("ClipboardHistory.json")
    }
}
