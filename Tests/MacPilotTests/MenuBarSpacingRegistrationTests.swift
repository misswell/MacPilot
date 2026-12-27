import Foundation
import Testing
@testable import MacPilot

@MainActor
struct MenuBarSpacingRegistrationTests {
    @Test func spacingIsAnOptInUtilityAndUsesTheExistingFeatureList() throws {
        let section = MainSection.menuBarSpacing
        #expect(MainSection.utilitySections.filter { $0 == section }.count == 1)
        let legacy = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: Data("{}".utf8))
        #expect(!legacy.enabledFeatures.contains(section.rawValue))
        let data = Data(#"{"enabledFeatures":["menuBarSpacing","capture","futureFeature"]}"#.utf8)
        let config = try JSONDecoder().decode(MacPilotModel.StoredConfiguration.self, from: data)
        let encoded = try JSONEncoder().encode(config)
        let dictionary = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(dictionary["enabledFeatures"] as? [String] == ["menuBarSpacing", "capture", "futureFeature"])
        #expect(dictionary["menuBarSpacing"] == nil)
    }

    @Test func homeAndPageProvideMatchingChineseAndEnglishText() {
        let section = MainSection.menuBarSpacing
        #expect(AppText.value(section.titleKey, language: .simplifiedChinese) == "菜单栏间距")
        #expect(AppText.value(section.titleKey, language: .english) == "Menu Bar Spacing")
        #expect(AppText.menuBarSpacingChinese[section.featureDescriptionKey] != nil)
        #expect(Set(AppText.menuBarSpacingChinese.keys) == Set(AppText.menuBarSpacingEnglish.keys))
        for (key, chinese) in AppText.menuBarSpacingChinese {
            #expect(!chinese.isEmpty)
            #expect(AppText.menuBarSpacingEnglish[key]?.isEmpty == false)
        }
    }
}
