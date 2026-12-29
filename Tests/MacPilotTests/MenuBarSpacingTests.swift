import SwiftUI
import Testing
@testable import MacPilot

@MainActor
struct MenuBarSpacingTests {
    private final class Preferences: MenuBarSpacingPreferences {
        var values: [String: Int] = [:]
        var failing: Set<String> = []
        var writes: [String] = []

        func local(_ id: String) -> MenuBarSpacingSetting? { values[id].map(MenuBarSpacingSetting.integer) }
        func inherited(_ id: String) -> Int { 3 }
        func set(_ value: MenuBarSpacingSetting?, for id: String) throws {
            writes.append(id)
            guard !failing.contains(id) else { throw MenuBarSpacingError.unavailable }
            values[id] = value?.points
        }
    }

    private func isolated(_ test: (Preferences, UserDefaults, MenuBarSpacingStore) throws -> Void) throws {
        let suite = "MenuBarSpacingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences()
        try test(preferences, defaults, MenuBarSpacingStore(preferences: preferences, defaults: defaults))
    }

    private func item(_ pid: pid_t, _ bundleID: String, _ name: String,
                      ordinal: Int = 0) -> MenuBarSpacingItem {
        var item = MenuBarSpacingItem(pid: pid, bundleID: bundleID, name: name,
                                      frame: .zero, hosted: true)
        item.ordinal = ordinal
        return item
    }

    @Test func previewDragSnapsToOnePointAndOnlyCapturesVisibleMenuSlots() {
        #expect(MenuBarPreviewLayout.spacing(from: 3, translation: 0.49) == 3)
        #expect(MenuBarPreviewLayout.spacing(from: 3, translation: 0.5) == 4)
        #expect(MenuBarPreviewLayout.spacing(from: 3, translation: -1) == 2)
        #expect(MenuBarPreviewLayout.spacing(from: 3, translation: -50) == 0)
        #expect(MenuBarPreviewLayout.spacing(from: 3, translation: 100) == 64)

        #expect(MenuBarPreviewLayout.width(21, baseline: 3, proposed: 4) == 22)
        #expect(MenuBarPreviewLayout.width(21, baseline: 3, proposed: 0) == 18)
        #expect(MenuBarPreviewLayout.width(21, baseline: nil, proposed: 4) == 21)

        let display = CGRect(x: 0, y: 0, width: 900, height: 600)
        let slot = MenuBarSpacingItem(pid: 1, bundleID: "test.a", name: "A",
                                      frame: CGRect(x: 825, y: 1, width: 20, height: 29), hosted: true)
        #expect(MenuBarPreviewLayout.barHeight([slot], top: 0, nominal: 22) == 30)
        var hidden = slot
        hidden.collapsed = true
        #expect(MenuBarPreviewLayout.strip([hidden], display: display, height: 26) == nil)
        #expect(MenuBarPreviewLayout.strip([slot], display: display, height: 26)
                == CGRect(x: 825, y: 0, width: 20, height: 26))
    }

    @Test func shortWindowHasADraggableScrollbarAndCanReachLastRow() throws {
        _ = NSApplication.shared
        let frame = CGRect(x: 0, y: 0, width: 540, height: 280)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        let host = NSHostingView(rootView: MenuBarSpacingScroll {
            VStack {
                ForEach(0..<40) { index in Text("Row \(index)").frame(height: 36) }
            }
        })
        host.frame = frame
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func findScroll(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = findScroll(child) { return scroll }
            }
            return nil
        }
        let scroll = try #require(findScroll(host))
        let document = try #require(scroll.documentView)
        #expect(scroll.hasVerticalScroller && !scroll.autohidesScrollers)
        #expect(scroll.scrollerStyle == .legacy)
        #expect(document.bounds.height > scroll.contentSize.height)
        let bottom = CGRect(x: 0, y: document.bounds.maxY - 1, width: 1, height: 1)
        document.scrollToVisible(bottom)
        #expect(scroll.documentVisibleRect.maxY >= document.bounds.maxY - 1)
    }

    @Test func coordinatesKeepInterleavedIconsAndPreferHostedSlots() {
        let screen = CGRect(x: 0, y: 0, width: 800, height: 600)
        func item(_ pid: pid_t, _ x: Int, _ width: Int = 20, y: Int = 0, hosted: Bool = false) -> MenuBarSpacingItem {
            MenuBarSpacingItem(pid: pid, bundleID: "test.app\(pid)", name: "\(pid)",
                               frame: CGRect(x: x, y: y, width: width, height: 26), hosted: hosted)
        }
        let scanned = MenuBarSpacingScanner.ordered([
            item(1, 151), item(2, 125), item(1, 100), item(1, 150, 21, hosted: true),
            item(3, -150), item(4, 180, 0), item(5, 240, y: 160), item(6, 850),
            item(7, 700, 100), item(8, 750, 50, hosted: true),
            item(8, 750, 50, hosted: true), item(8, 750, 50)
        ], display: screen)
        let items = scanned.filter { !$0.collapsed }
        #expect(items.map(\.pid) == [1, 2, 1])
        #expect(items.last?.hosted == true)
        #expect(scanned.filter(\.collapsed).map(\.pid) == [7, 8, 8])
        #expect(Set(scanned.map(\.id)).count == 6)
    }

    @Test func onePointStepsAreIndependentAndOriginalOverridesSurviveRelaunch() throws {
        try isolated { prefs, defaults, store in
            prefs.values["test.a"] = 8
            #expect(try store.value(for: "test.b") == 3)
            try store.change("test.a", name: "A", to: 9)
            #expect(prefs.values == ["test.a": 9])
            try store.change("test.a", name: "A", to: 10)
            try store.change("test.b", name: "B", to: 2)
            #expect(prefs.values == ["test.a": 10, "test.b": 2])
            let reopened = MenuBarSpacingStore(preferences: prefs, defaults: defaults)
            try reopened.restore("test.a")
            #expect(prefs.values == ["test.a": 8, "test.b": 2])
            #expect(reopened.restoreAll().isEmpty)
            #expect(prefs.values == ["test.a": 8])
            #expect(reopened.records.isEmpty)
            #expect(try reopened.value(for: "test.b") == 3)
            #expect(MenuBarSpacingStore(preferences: prefs, defaults: defaults).records.isEmpty)
        }
    }

    @Test func returningToInheritedValueRemovesTheKeyAndDoesNotPinTheSystemSetting() throws {
        try isolated { prefs, _, store in
            try store.change("test.a", name: "A", to: 0)
            #expect(prefs.values["test.a"] == 0)
            try store.change("test.a", name: "A", to: 3)
            #expect(prefs.values.isEmpty)
            #expect(store.records.isEmpty)
        }
    }

    @Test func restoreAllKeepsFailedBackupsAndDoesNotOverwriteExternalChanges() throws {
        try isolated { prefs, defaults, store in
            for id in ["test.a", "test.b", "test.c"] {
                try store.change(id, name: id, to: 5)
            }
            prefs.failing.insert("test.b")
            prefs.values["test.c"] = 12
            #expect(store.restoreAll() == ["test.b", "test.c"])
            #expect(prefs.values == ["test.b": 5, "test.c": 12])
            #expect(Array(store.records.keys) == ["test.b"])
            prefs.failing.removeAll()
            #expect(MenuBarSpacingStore(preferences: prefs, defaults: defaults).restoreAll().isEmpty)
            #expect(prefs.values == ["test.c": 12])
        }
    }

    @Test func failedWriteDoesNotCreateOrLoseRecoveryData() throws {
        try isolated { prefs, defaults, store in
            prefs.failing.insert("test.a")
            #expect(throws: MenuBarSpacingError.self) { try store.change("test.a", name: "A", to: 6) }
            #expect(store.records.isEmpty)
            prefs.failing.removeAll()
            try store.change("test.a", name: "A", to: 5)
            prefs.failing.insert("test.a")
            #expect(throws: MenuBarSpacingError.self) { try store.change("test.a", name: "A", to: 6) }
            #expect(MenuBarSpacingStore(preferences: prefs, defaults: defaults).records["test.a"]?.applied == 5)
        }
    }

    @Test func interruptedWriteCanRestoreEitherSideOfThePendingChange() throws {
        try isolated { prefs, defaults, _ in
            let record = MenuBarSpacingRecord(name: "A", original: .integer(7), applied: 4, pending: 5)
            for value in [4, 5, 7] {
                defaults.set(try JSONEncoder().encode(["test.a": record]), forKey: MenuBarSpacingStore.recoveryKey)
                prefs.values["test.a"] = value
                let store = MenuBarSpacingStore(preferences: prefs, defaults: defaults)
                try store.restore("test.a")
                #expect(prefs.values["test.a"] == 7)
                #expect(store.records.isEmpty)
            }
        }
    }

    @Test func batchOffsetDeduplicatesByBundleAndClampsToRange() throws {
        try isolated { prefs, _, store in
            prefs.values = ["test.a": 60, "test.b": 2]
            let items = [
                item(1, "test.a", "A"),
                item(2, "test.a", "A Duplicate", ordinal: 1),
                item(3, "test.b", "B")
            ]
            let displayed = ["test.a": 60, "test.b": 2]
            let selected: Set<String> = ["test.a", "test.b"]

            #expect(store.apply(.offset(10), to: items, selected: selected,
                                displayed: displayed).isEmpty)
            #expect(prefs.values == ["test.a": 64, "test.b": 12])
            #expect(prefs.writes == ["test.a", "test.b"])

            #expect(store.apply(.offset(-20), to: [items[2]], selected: ["test.b"],
                                displayed: ["test.b": 12]).isEmpty)
            #expect(prefs.values == ["test.a": 64, "test.b": 0])
            #expect(prefs.writes == ["test.a", "test.b", "test.b"])
        }
    }

    @Test func batchApplySkipsUnselectedReadOnlyAndMissingDisplayedItems() throws {
        try isolated { prefs, _, store in
            prefs.values = ["test.selected": 5, "test.unselected": 6,
                            "com.apple.controlcenter": 7, "test.missing": 8]
            let items = [
                item(1, "test.unselected", "Unselected"),
                item(2, "com.apple.controlcenter", "System"),
                item(3, "test.missing", "Missing"),
                item(4, "test.selected", "Selected")
            ]
            let displayed = ["test.selected": 5, "test.unselected": 6,
                             "com.apple.controlcenter": 7]
            let selected: Set<String> = ["test.selected", "com.apple.controlcenter", "test.missing"]

            #expect(store.apply(.offset(2), to: items, selected: selected,
                                displayed: displayed).isEmpty)
            #expect(prefs.writes == ["test.selected"])
            #expect(prefs.values == ["test.selected": 7, "test.unselected": 6,
                                    "com.apple.controlcenter": 7, "test.missing": 8])
        }
    }

    @Test func batchSetAndRestorePreserveExactAndOriginalValues() throws {
        try isolated { prefs, _, store in
            prefs.values = ["test.existing": 7]
            let items = [item(1, "test.existing", "Existing"),
                         item(2, "test.inherited", "Inherited")]
            let selected: Set<String> = ["test.existing", "test.inherited"]
            let displayed = ["test.existing": 7, "test.inherited": 3]

            #expect(store.apply(.set(12), to: items, selected: selected,
                                displayed: displayed).isEmpty)
            #expect(prefs.values == ["test.existing": 12, "test.inherited": 12])
            #expect(store.records["test.existing"]?.original == .integer(7))
            #expect(store.records["test.inherited"]?.original == nil)

            #expect(store.apply(.restore, to: items, selected: selected,
                                displayed: ["test.existing": 12, "test.inherited": 12]).isEmpty)
            #expect(prefs.values == ["test.existing": 7])
            #expect(store.records.isEmpty)
        }
    }

    @Test func batchApplyContinuesAfterFailuresAndReportsNamesInInputOrder() throws {
        try isolated { prefs, _, store in
            prefs.values = ["test.z": 10, "test.a": 20, "test.m": 30]
            prefs.failing = ["test.z", "test.a"]
            let items = [
                item(1, "test.z", "Zed"),
                item(2, "test.z", "Zed Duplicate", ordinal: 1),
                item(3, "test.a", "Alpha"),
                item(4, "test.m", "Middle")
            ]
            let displayed = ["test.z": 10, "test.a": 20, "test.m": 30]
            let selected: Set<String> = ["test.z", "test.a", "test.m"]

            #expect(store.apply(.offset(1), to: items, selected: selected,
                                displayed: displayed) == ["Zed", "Alpha"])
            #expect(prefs.values == ["test.z": 10, "test.a": 20, "test.m": 31])
            #expect(prefs.writes == ["test.z", "test.a", "test.m"])
        }
    }

    @Test func batchApplySkipsStaleDisplayedValuesForEveryAction() throws {
        try isolated { prefs, _, store in
            prefs.values = ["test.offset": 5, "test.set": 5, "test.restore": 7]
            try store.change("test.restore", name: "Restore", to: 9)
            let baselineWrites = prefs.writes

            let offsetItem = item(1, "test.offset", "Offset")
            let setItem = item(2, "test.set", "Set")
            let restoreItem = item(3, "test.restore", "Restore")

            #expect(store.apply(.offset(1), to: [offsetItem], selected: ["test.offset"],
                                displayed: ["test.offset": 4]) == ["Offset"])
            #expect(store.apply(.set(12), to: [setItem], selected: ["test.set"],
                                displayed: ["test.set": 4]) == ["Set"])
            #expect(store.apply(.restore, to: [restoreItem], selected: ["test.restore"],
                                displayed: ["test.restore": 8]) == ["Restore"])
            #expect(prefs.writes == baselineWrites)
            #expect(prefs.values == ["test.offset": 5, "test.set": 5, "test.restore": 9])
            #expect(store.records["test.restore"]?.applied == 9)
        }
    }

    @Test func systemDomainsAndUnreadableBackupNeverAllowWrites() throws {
        try isolated { prefs, defaults, store in
            for id in ["", "NSGlobalDomain", ".GlobalPreferences", "com.apple.controlcenter",
                       "COM.Apple.MenuBarAgent", "com..example", "../bad", "com.example/path"] {
                #expect(throws: MenuBarSpacingError.self) { try store.change(id, name: "", to: 9) }
            }
            for invalid in [-1, 65] {
                #expect(throws: MenuBarSpacingError.self) { try store.change("test.app", name: "", to: invalid) }
            }
            let invalid = Data([1, 2, 3])
            defaults.set(invalid, forKey: MenuBarSpacingStore.recoveryKey)
            let reopened = MenuBarSpacingStore(preferences: prefs, defaults: defaults)
            #expect(!reopened.canEdit)
            #expect(throws: MenuBarSpacingError.self) { try reopened.change("test.app", name: "", to: 9) }
            #expect(defaults.data(forKey: MenuBarSpacingStore.recoveryKey) == invalid)
            #expect(prefs.writes.isEmpty)
        }
    }

    @Test func systemAdapterIsIsolatedToTheCurrentHostOfATemporaryApplication() throws {
        let prefs = SystemMenuBarSpacingPreferences()
        let id = "org.macpilot.spacingtests.x\(UUID().uuidString)"
        let key = "NSStatusItemSpacing" as CFString
        let padding = "NSStatusItemSelectionPadding" as CFString
        let user = kCFPreferencesCurrentUser
        let host = kCFPreferencesCurrentHost
        let any = kCFPreferencesAnyHost
        defer {
            for layer in [host, any] {
                CFPreferencesSetValue(key, nil, id as CFString, user, layer)
                CFPreferencesSynchronize(id as CFString, user, layer)
            }
        }
        CFPreferencesSetValue(key, 11 as NSNumber, id as CFString, user, any)
        #expect(CFPreferencesSynchronize(id as CFString, user, any))
        #expect(try prefs.local(id) == nil)
        #expect(try prefs.inherited(id) == 11)
        try prefs.set(.integer(12), for: id)
        #expect(CFPreferencesCopyValue(key, id as CFString, user, host) as? Int == 12)
        #expect(CFPreferencesCopyValue(padding, id as CFString, user, host) == nil)
        try prefs.set(.text("03"), for: id)
        try isolated { _, defaults, _ in
            let store = MenuBarSpacingStore(preferences: prefs, defaults: defaults)
            #expect(try store.value(for: id) == 3)
            try store.change(id, name: "App", to: 4)
            try store.restore(id)
            #expect(CFPreferencesCopyValue(key, id as CFString, user, host) as? String == "03")
        }
        try prefs.set(nil, for: id)
        #expect(try prefs.local(id) == nil)
        #expect(try prefs.inherited(id) == 11)
    }
}
