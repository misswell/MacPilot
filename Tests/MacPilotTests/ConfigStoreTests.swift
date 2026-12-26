import Foundation
import Testing
@testable import MacPilot

@Suite @MainActor
struct ConfigStoreTests {
    @Test func repairedOptionsAndDuplicateTriggersPreserveOriginalDataForRecovery() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("config.json")
        let trigger = AwakeTrigger(name: "Duplicate", conditions: [.powerAdapter(connected: true)])
        let triggers = try JSONSerialization.jsonObject(with: JSONEncoder().encode([trigger, trigger]))
        let input = try JSONSerialization.data(withJSONObject: [
            "enabledFeatures": [], "awakeTriggers": triggers,
            "screenRecording": ["format": "new-format", "isEnabled": false, "outputFolder": "keep"]
        ])
        try input.write(to: url)
        let store = ConfigStore(url: url)
        let configuration = try #require(store.loadConfiguration())
        #expect(Set(configuration.unreadableSections) == ["screenRecording", "awakeTriggers"])
        #expect(!configuration.screenRecording.isEnabled && configuration.screenRecording.outputFolder == "keep")
        let backup = try #require(store.quarantineDirectory)
        store.markDirty(try JSONEncoder().encode(configuration))
        store.finish()
        #expect(try Data(contentsOf: backup.appendingPathComponent("config.json")) == input)
        #expect(ConfigStore(url: url).loadConfiguration()?.screenRecording.outputFolder == "keep")
    }

    @Test(arguments: [false, true])
    func immediateFinishIncludesTheLastInputSourceChange(_ switching: Bool) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        let store = ConfigStore(url: url)
        let sources = InputSourceModel()
        sources.persist = { [weak sources] in
            guard let settings = sources?.settings,
                  let data = try? JSONEncoder().encode(["inputSources": settings]) else { return }
            store.markDirty(data)
        }
        sources.setShowIndicator(true)
        sources.setShowIndicator(false)
        store.isVersionSwitching = switching
        store.finish()
        let loaded = try #require(ConfigStore(url: url).loadConfiguration())
        #expect(!loaded.inputSources.showIndicator)
    }

    @Test func failedSidecarWriteRemainsDirtyUntilRetried() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        let blocker = directory.appendingPathComponent("features.json")
        try FileManager.default.createDirectory(at: blocker, withIntermediateDirectories: true)
        let store = ConfigStore(url: url)
        store.markDirty(Data(#"{"version":26}"#.utf8))
        store.isVersionSwitching = true
        store.finish()
        #expect(store.isDirty)
        try FileManager.default.removeItem(at: blocker)
        store.finish()
        #expect(!store.isDirty)
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test(arguments: ["config.json", "features.json", "shortcuts.json", "clipboard.json", "window.json", "section"])
    func startupPreservesOriginalBytesBeforeRepair(_ damaged: String) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("config.json")
        let writer = ConfigStore(url: url)
        func writeConfiguration(_ json: String) throws {
            let value = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: Data(json.utf8))
            writer.markDirty(try JSONEncoder().encode(value))
            writer.finish()
        }
        try writeConfiguration(#"{"language":"english","enabledFeatures":["awake"]}"#)
        // The migration backup predates later edits. Healthy files must win.
        try writeConfiguration(#"{"language":"simplifiedChinese","enabledFeatures":["launch"]}"#)
        let healthy = ConfigStore(url: url)
        let baseline = try #require(healthy.loadConfiguration())
        #expect(baseline.unreadableSections.isEmpty)
        #expect(healthy.quarantineDirectory == nil)
        if damaged == "section" {
            try Data(#"{"awake":"broken", "enabledFeatures":["awake"]}"#.utf8)
                .write(to: directory.appendingPathComponent("features.json"))
        } else {
            try Data([0x7b, 0xff, 0x00]).write(to: directory.appendingPathComponent(damaged))
        }
        let originals = try writer.snapshotFileURLs.map { ($0.lastPathComponent, try Data(contentsOf: $0)) }
        let store = ConfigStore(url: url)
        let configuration = store.loadConfiguration()
        if damaged == "section" {
            #expect(configuration?.unreadableSections == ["awake"])
        }
        if damaged != "config.json" {
            #expect(configuration?.language == .simplifiedChinese)
        }
        if damaged != "features.json", damaged != "section" {
            #expect(configuration?.enabledFeatures == ["launch"])
        }
        let backup = try #require(store.quarantineDirectory)
        store.markDirty(Data("{}".utf8))
        store.finish()
        for (name, data) in originals {
            #expect(try Data(contentsOf: backup.appendingPathComponent(name)) == data)
        }
    }

    @Test func quarantineFailurePreventsSubsequentWrites() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config.json")
        let original = Data("{broken".utf8)
        try original.write(to: url)
        try Data().write(to: directory.appendingPathComponent("Quarantine"))
        let store = ConfigStore(url: url)
        var reported = false
        store.onError = { _ in reported = true }
        #expect(store.loadConfiguration() == nil)
        #expect(reported)
        store.markDirty(Data("{}".utf8))
        store.finish()
        #expect(try Data(contentsOf: url) == original)
        #expect(!store.isDirty)
    }

    @Test func legacyConfigurationMigratesAndShortcutEditTouchesOnlyItsFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("config-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("config.json")
        let original: [String: Any] = [
            "version": 25,
            "language": "system",
            "enabledFeatures": ["clipboard"],
            "clipboard": ["isEnabled": true, "hotkey": ["keyCode": 1]],
            "windowSwitcher": ["isEnabled": false]
        ]
        let originalData = try JSONSerialization.data(withJSONObject: original)
        try originalData.write(to: url)

        let store = ConfigStore(url: url)
        #expect(store.load() == originalData)
        store.markDirty(originalData)
        #expect(store.isDirty)
        store.finish()
        #expect(!store.isDirty)
        for name in ["config.json", "features.json", "shortcuts.json", "window.json", "clipboard.json"] {
            #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path))
        }
        let restored = try #require(store.load())
        let restoredObject = try #require(JSONSerialization.jsonObject(with: restored) as? [String: Any])
        let clipboard = try #require(restoredObject["clipboard"] as? [String: Any])
        #expect((clipboard["hotkey"] as? [String: Int])?["keyCode"] == 1)

        let coreBefore = try Data(contentsOf: url)
        let featuresURL = directory.appendingPathComponent("features.json")
        let clipboardURL = directory.appendingPathComponent("clipboard.json")
        let windowURL = directory.appendingPathComponent("window.json")
        let shortcutsURL = directory.appendingPathComponent("shortcuts.json")
        let featuresBefore = try Data(contentsOf: featuresURL)
        let clipboardBefore = try Data(contentsOf: clipboardURL)
        let windowBefore = try Data(contentsOf: windowURL)
        let shortcutsBefore = try Data(contentsOf: shortcutsURL)

        var updated = original
        updated["clipboard"] = ["isEnabled": true, "hotkey": ["keyCode": 2]]
        store.markDirty(try JSONSerialization.data(withJSONObject: updated))
        store.finish()
        #expect(try Data(contentsOf: url) == coreBefore)
        #expect(try Data(contentsOf: featuresURL) == featuresBefore)
        #expect(try Data(contentsOf: clipboardURL) == clipboardBefore)
        #expect(try Data(contentsOf: windowURL) == windowBefore)
        #expect(try Data(contentsOf: shortcutsURL) != shortcutsBefore)

        let shortcutsAfter = try Data(contentsOf: shortcutsURL)
        updated["clipboard"] = ["isEnabled": true, "hotkey": ["keyCode": 2], "storageLimit": 100]
        store.markDirty(try JSONSerialization.data(withJSONObject: updated))
        store.finish()
        #expect(try Data(contentsOf: clipboardURL) != clipboardBefore)
        #expect(try Data(contentsOf: featuresURL) == featuresBefore)
        #expect(try Data(contentsOf: windowURL) == windowBefore)
        #expect(try Data(contentsOf: shortcutsURL) == shortcutsAfter)

        try FileManager.default.removeItem(at: windowURL)
        let recovered = ConfigStore(url: url)
        let recoveredData = try #require(recovered.load())
        let recoveredObject = try #require(JSONSerialization.jsonObject(with: recoveredData) as? [String: Any])
        let recoveredClipboard = try #require(recoveredObject["clipboard"] as? [String: Any])
        #expect((recoveredClipboard["hotkey"] as? [String: Int])?["keyCode"] == 1)
    }

    @Test func versionOneSplitMigratesClipboardWithoutLosingLegacyReadability() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("config-store-v1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func write(_ name: String, _ object: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: object).write(to: directory.appendingPathComponent(name))
        }
        try write("config.json", ["splitConfigurationVersion": 1, "version": 25])
        try write("features.json", ["clipboard": ["isEnabled": true, "storageLimit": 50]])
        try write("shortcuts.json", ["clipboard": ["hotkey": ["keyCode": 3]]])
        try write("window.json", [:])

        let url = directory.appendingPathComponent("config.json")
        let store = ConfigStore(url: url)
        let loaded = try #require(store.load())
        store.markDirty(loaded)
        store.finish()

        let manifest = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        #expect(manifest["splitConfigurationVersion"] as? Int == 2)
        let clipboardFile = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("clipboard.json"))) as? [String: Any])
        #expect(clipboardFile["storageLimit"] as? Int == 50)
        let restored = try #require(ConfigStore(url: url).load())
        let restoredObject = try #require(JSONSerialization.jsonObject(with: restored) as? [String: Any])
        let clipboard = try #require(restoredObject["clipboard"] as? [String: Any])
        #expect(clipboard["storageLimit"] as? Int == 50)
        #expect((clipboard["hotkey"] as? [String: Int])?["keyCode"] == 3)
    }
}
