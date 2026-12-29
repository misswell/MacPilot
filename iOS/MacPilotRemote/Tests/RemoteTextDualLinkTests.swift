import Testing
@testable import PilotNest

struct RemoteTextDualLinkTests {
    @Test func allDualLinkStringsExistInBothLanguages() {
        let keys = ["dualLinkTitle", "dualLinkOpen", "dualLinkHint", "dualLinkStatus",
                    "dualLinkStopped", "dualLinkRunning", "dualLinkActiveConnections", "dualLinkFailed", "dualLinkLocked",
                    "dualLinkCode", "dualLinkStart", "dualLinkStop", "dualLinkForeground",
                    "dualLinkStats", "dualLinkUploadRate", "dualLinkDownloadRate", "dualLinkUpload",
                    "dualLinkDownload", "dualLinkGuide", "dualLinkGuideConnect", "dualLinkGuideSharing",
                    "dualLinkGuideCheck", "dualLinkGuideStart"]
        for key in keys {
            let english = RemoteText.value(key, language: .english)
            let chinese = RemoteText.value(key, language: .simplifiedChinese)
            #expect(english != key)
            #expect(chinese != key)
            #expect(chinese != english)
        }
    }
}
