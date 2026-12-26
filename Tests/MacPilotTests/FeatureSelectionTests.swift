import Foundation
import SwiftUI
import Testing
@testable import MacPilot

struct FeatureSelectionTests {
    @MainActor @Test func rapidSidebarSelectionIgnoresDeselectionAndDuplicateWrites() {
        var current = MainSection.home
        var writes: [MainSection] = []
        let selection = Binding(get: { current }, set: { current = $0; writes.append($0) })
        let sidebar = Sidebar(section: selection, enabledSections: [.cpuMonitor, .launch], language: .english)
        let binding = sidebar.selection
        binding.wrappedValue = .cpuMonitor
        binding.wrappedValue = nil
        binding.wrappedValue = .cpuMonitor
        binding.wrappedValue = .launch
        binding.wrappedValue = .settings
        #expect(writes == [.cpuMonitor, .launch, .settings])
        #expect(current == .settings)
        current = .home
        #expect(binding.wrappedValue == .home)
    }

    @Test func homeListsEverySidebarFeature() {
        #expect(MainSection.featureSections.allSatisfy { $0.isFeature })
        #expect(!MainSection.featureSections.contains(.home))
        #expect(!MainSection.featureSections.contains(.settings))
        #expect(MainSection.featureSections.count == MainSection.allCases.count - 2)
    }

    @Test func featureSectionsRoundTripThroughCodable() throws {
        let data = try JSONEncoder().encode(MainSection.capture)
        let decoded = try JSONDecoder().decode(MainSection.self, from: data)

        #expect(decoded == .capture)
    }

    @Test func homeCopyStaysLocalized() {
        #expect(AppText.value("home", language: .simplifiedChinese) == "首页")
        #expect(AppText.value("home", language: .english) == "Home")
        #expect(AppText.value("homeFeatureHint", language: .simplifiedChinese).isEmpty == false)
        #expect(AppText.value("homeFeatureHint", language: .english).isEmpty == false)
    }
}
