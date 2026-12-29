import SwiftUI

struct DualLinkConnectionGuide: View {
    let language: AppLanguage

    private func text(_ key: String) -> String {
        AppText.value(key, language: language)
    }

    var body: some View {
        SettingsCard {
            Label(text("dualLinkGuideTitle"), systemImage: "wifi")
                .font(.headline)
            Text(text("dualLinkGuideIntro"))
            Text(text("dualLinkGuideCheck")).font(.headline)
            Text(text("dualLinkGuideSharing"))
            Text(text("dualLinkGuideSettings")).fontWeight(.medium)
            Text(text("dualLinkGuideSteps"))
            Text(text("dualLinkGuideVerify")).font(.headline)
            Text(text("dualLinkGuidePhone"))
            Text(text("dualLinkGuideStart"))
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
