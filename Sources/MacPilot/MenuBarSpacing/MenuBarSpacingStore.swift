import Combine
import Foundation

// The host-specific application domain is the only writable layer. The value
// below it may come from an all-host app override or either global domain.
enum MenuBarSpacingSetting: Codable, Equatable {
    case integer(Int)
    case text(String)

    var points: Int? {
        switch self {
        case let .integer(value): value
        case let .text(value): Int(value)
        }
    }
}

protocol MenuBarSpacingPreferences {
    func local(_ id: String) throws -> MenuBarSpacingSetting?
    func inherited(_ id: String) throws -> Int
    func set(_ value: MenuBarSpacingSetting?, for id: String) throws
}

enum MenuBarSpacingError: Error {
    case unsupported, unavailable, externalChange, recovery
}

struct SystemMenuBarSpacingPreferences: MenuBarSpacingPreferences {
    private let key = "NSStatusItemSpacing" as CFString

    static func allows(_ id: String) -> Bool {
        let parts = id.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count > 1 && parts.allSatisfy { !$0.isEmpty }
            && !id.lowercased().hasPrefix("com.apple.")
            && id.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte)
                    || (97...122).contains(byte) || [45, 46, 95].contains(byte)
            }
    }

    private func read(_ domain: CFString, _ host: CFString) throws -> MenuBarSpacingSetting? {
        guard let raw = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, host) else { return nil }
        // Some spacing tools use defaults write without -int. Preserve the
        // original type (and spelling) when restoring an existing override.
        if let string = raw as? String, Int(string) != nil { return .text(string) }
        if CFGetTypeID(raw) == CFNumberGetTypeID(), let number = raw as? Int { return .integer(number) }
        throw MenuBarSpacingError.unsupported
    }

    func local(_ id: String) throws -> MenuBarSpacingSetting? {
        guard Self.allows(id) else { throw MenuBarSpacingError.unsupported }
        guard CFPreferencesSynchronize(id as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost) else {
            throw MenuBarSpacingError.unavailable
        }
        return try read(id as CFString, kCFPreferencesCurrentHost)
    }

    func inherited(_ id: String) throws -> Int {
        try read(id as CFString, kCFPreferencesAnyHost)?.points
            ?? read(kCFPreferencesAnyApplication, kCFPreferencesCurrentHost)?.points
            ?? read(kCFPreferencesAnyApplication, kCFPreferencesAnyHost)?.points
            ?? 16
    }

    func set(_ value: MenuBarSpacingSetting?, for id: String) throws {
        guard Self.allows(id) else { throw MenuBarSpacingError.unsupported }
        let raw: CFPropertyList?
        switch value {
        case .integer(let number): raw = NSNumber(value: number)
        case .text(let text): raw = text as CFString
        case nil: raw = nil
        }
        CFPreferencesSetValue(key, raw, id as CFString, kCFPreferencesCurrentUser, kCFPreferencesCurrentHost)
        guard try local(id) == value else { throw MenuBarSpacingError.unavailable }
    }
}

struct MenuBarSpacingRecord: Codable, Equatable {
    let name: String
    let original: MenuBarSpacingSetting?
    var applied: Int
    // Save the intent before touching another app. Both sides of an interrupted
    // write are recoverable, including an originally absent key.
    var pending: Int?

    func owns(_ current: MenuBarSpacingSetting?) -> Bool {
        current == .integer(applied) || (pending != nil && current == pending.map(MenuBarSpacingSetting.integer))
    }
}

@MainActor
final class MenuBarSpacingStore: ObservableObject {
    static let range = 0...64
    static let recoveryKey = "MacPilot.menuBarSpacing.originals.v1"
    @Published private(set) var records: [String: MenuBarSpacingRecord] = [:]
    private(set) var canEdit = true
    private let preferences: any MenuBarSpacingPreferences
    private let defaults: UserDefaults

    init(preferences: any MenuBarSpacingPreferences = SystemMenuBarSpacingPreferences(),
         defaults: UserDefaults = .standard) {
        self.preferences = preferences
        self.defaults = defaults
        guard let raw = defaults.object(forKey: Self.recoveryKey) else { return }
        guard let data = raw as? Data,
              let saved = try? JSONDecoder().decode([String: MenuBarSpacingRecord].self, from: data),
              saved.keys.allSatisfy(SystemMenuBarSpacingPreferences.allows) else {
            canEdit = false
            return
        }
        records = saved
    }

    private func save(_ record: MenuBarSpacingRecord?, for id: String) throws {
        var updated = records
        updated[id] = record
        let data = try JSONEncoder().encode(updated)
        defaults.set(data, forKey: Self.recoveryKey)
        guard defaults.synchronize(), defaults.data(forKey: Self.recoveryKey) == data else {
            throw MenuBarSpacingError.recovery
        }
        records = updated
    }

    func value(for id: String) throws -> Int {
        try preferences.local(id)?.points ?? preferences.inherited(id)
    }

    func change(_ id: String, name: String, to spacing: Int) throws {
        guard canEdit, SystemMenuBarSpacingPreferences.allows(id), Self.range.contains(spacing) else {
            throw MenuBarSpacingError.unsupported
        }
        let current = try preferences.local(id)
        let old = records[id]
        if let old, current != old.original && !old.owns(current) {
            throw MenuBarSpacingError.externalChange
        }
        var record = old ?? MenuBarSpacingRecord(name: name, original: current, applied: spacing)
        let baseline = try record.original?.points ?? preferences.inherited(id)
        if spacing == baseline {
            try restore(id)
            return
        }
        record.pending = spacing
        try save(record, for: id)
        do {
            try preferences.set(.integer(spacing), for: id)
        } catch {
            // Keep the recovery intent if we can't prove the old value survived.
            if let unchanged = try? preferences.local(id) == current, unchanged {
                try save(old, for: id)
            }
            throw error
        }
        record.applied = spacing
        record.pending = nil
        try save(record, for: id)
    }

    func restore(_ id: String) throws {
        guard let record = records[id] else { return }
        let current = try preferences.local(id)
        if current != record.original {
            guard record.owns(current) else {
                // A later edit belongs to its author. Relinquish this entry without writing.
                try save(nil, for: id)
                throw MenuBarSpacingError.externalChange
            }
            try preferences.set(record.original, for: id)
        }
        try save(nil, for: id)
    }

    enum BatchAction {
        case offset(Int), set(Int), restore
    }

    // One preference per app, even when its icons are interleaved or folded.
    func apply(_ action: BatchAction, to items: [MenuBarSpacingItem],
               selected: Set<String>, displayed: [String: Int]) -> [String] {
        var remaining = selected
        var failures: [String] = []
        for item in items {
            let id = item.bundleID
            guard item.editable, let current = displayed[id], remaining.remove(id) != nil else { continue }
            do {
                guard try value(for: id) == current else { throw MenuBarSpacingError.externalChange }
                let target: Int
                switch action {
                case .restore:
                    try restore(id)
                    continue
                case .set(let points):
                    target = points
                case .offset(let delta):
                    guard Self.range.contains(current) else { throw MenuBarSpacingError.unsupported }
                    let step = min(Self.range.upperBound - current, max(Self.range.lowerBound - current, delta))
                    target = current + step
                }
                if target != current { try change(id, name: item.name, to: target) }
            } catch {
                failures.append(item.name)
            }
        }
        return failures
    }

    func restoreAll() -> [String] {
        var failures: [String] = []
        for (id, record) in records.sorted(by: { $0.key < $1.key }) {
            do { try restore(id) } catch { failures.append(record.name) }
        }
        return failures
    }
}
