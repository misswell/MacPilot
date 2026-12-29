import Foundation
import Testing
@testable import MacPilot

@MainActor
struct DualLinkIntegrationTests {
    private final class Session {
        var stops = 0
    }

    @Test func sessionIsCreatedOnDemandAndCannotBeResurrectedAfterDisableOrExit() throws {
        var creations = 0
        let owner = OnDemandFeatureSession<Session>(make: {
            creations += 1
            return Session()
        }, stop: { $0.stops += 1 })

        #expect(owner.session() == nil)
        #expect(creations == 0)
        owner.setEnabled(true)
        #expect(creations == 0)
        let first = try #require(owner.session())
        #expect(owner.session() === first)
        #expect(creations == 1)

        // Hiding or recreating a window does not change the process owner.
        #expect(owner.session() === first)
        owner.setEnabled(false)
        #expect(first.stops == 1)
        #expect(owner.session() == nil)
        owner.setEnabled(false)
        #expect(first.stops == 1)

        owner.setEnabled(true)
        let second = try #require(owner.session())
        #expect(second !== first)
        #expect(creations == 2)
        owner.shutdown()
        owner.shutdown()
        #expect(second.stops == 1)
        owner.setEnabled(true)
        #expect(owner.session() == nil)
        #expect(creations == 2)
    }

    @Test func missingAndHistoricalFeatureListsDoNotEnableDualLink() throws {
        for json in ["{}", #"{"enabledFeatures":["capture","localPorts"]}"#] {
            let configuration = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: Data(json.utf8))
            #expect(!configuration.enabledFeatures.contains(MainSection.dualLink.rawValue))
        }
        #expect(!MainSection.legacyEnabledFeatures.contains(MainSection.dualLink.rawValue))
        #expect(MainSection.utilitySections.contains(.dualLink))
    }

    @Test func explicitFeatureSelectionRoundTripsAsAnExistingStringList() throws {
        let data = Data(#"{"enabledFeatures":["capture","dualLink"]}"#.utf8)
        let configuration = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: data)
        let encoded = try JSONEncoder().encode(configuration)
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["enabledFeatures"] as? [String] == ["capture", "dualLink"])
        let decoded = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: encoded)
        #expect(decoded.enabledFeatures.contains(MainSection.dualLink.rawValue))
    }

    @Test func homeCopyIsLocalized() {
        #expect(AppText.value("dualLink", language: .simplifiedChinese) == "双路网络")
        #expect(AppText.value("dualLink", language: .english) == "Dual Link")
        #expect(!AppText.value("dualLinkSubtitle", language: .simplifiedChinese).isEmpty)
        #expect(!AppText.value("dualLinkSubtitle", language: .english).isEmpty)
        #expect(AppText.value("dualLinkGuideTitle", language: .simplifiedChinese) == "USB 连接与手机 Wi-Fi")
        #expect(AppText.value("dualLinkGuideTitle", language: .english) == "USB connection and iPhone Wi-Fi")
    }

    @Test func dualLinkCopyUsesTheSelectedAppLanguage() {
        #expect(Set(DualLinkText.zh.keys) == Set(DualLinkText.en.keys))
        for (key, chinese) in DualLinkText.zh {
            #expect(AppText.value(key, language: .simplifiedChinese) == chinese)
            #expect(AppText.value(key, language: .english) == DualLinkText.en[key])
            #expect(DualLinkText.en[key] != chinese)
        }
        for language in [AppLanguage.english, .simplifiedChinese] {
            #expect(AppText.value("dualLinkGuideSteps", language: language).contains("iPhone USB"))
            #expect(AppText.value("dualLinkGuideStart", language: language).contains("PilotNest"))
        }
    }
}
