import AppKit
import Combine
import Testing
@testable import MacPilot

struct ProcessIconStoreTests {
    @MainActor @Test func oneBatchPublishesOnceAndKeepsOnlyCurrentPaths() async throws {
        let finder = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder"))
        let calculator = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calculator"))
        let store = ProcessIconStore()
        defer { store.clear() }
        var updates = 0
        let observation = store.objectWillChange.sink { updates += 1 }
        defer { observation.cancel() }
        store.request(paths: [finder.path, calculator.path, finder.path])
        for _ in 0 ..< 100 where store.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.count == 2)
        #expect(updates == 1)
        store.request(paths: [calculator.path])
        #expect(store.image(for: finder.path) == nil)
        #expect(store.image(for: calculator.path) != nil)
    }

    @Test @MainActor func processIconIsLoadedOutsideTheView() async throws {
        let app = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder"))
        let store = ProcessIconStore()
        store.request(paths: [app.path])
        for _ in 0 ..< 100 where store.image(for: app.path) == nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.image(for: app.path) != nil)
        store.clear()
    }

    @Test @MainActor func clearingTheMonitorReleasesPendingIcons() async throws {
        let app = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder"))
        let store = ProcessIconStore()
        store.request(paths: [app.path])
        store.clear()

        try await Task.sleep(for: .milliseconds(150))
        #expect(store.count == 0)
    }
}
