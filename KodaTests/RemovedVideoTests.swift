import Foundation
import Testing
@testable import Koda

@Suite struct RemovedVideoTests {
    @Test func interstitialAndLegacyReasons() {
        let arabic = "تمّت إزالة هذا الفيديو من قِبل القائم بالتحميل."
        let panel = J(["playabilityStatus": ["errorScreen": ["playerInterstitialRenderer": [
            "content": ["interstitialViewModel": ["description": ["content": arabic]]]
        ]]]])
        #expect(RemovedVideo.matches(InnerTube.refusal(panel, status: "ERROR")))
        let legacy = J(["playabilityStatus": ["errorScreen": ["playerErrorMessageRenderer": [
            "subreason": ["simpleText": "This video has been removed by the uploader."]
        ]]]])
        #expect(RemovedVideo.matches(InnerTube.refusal(legacy, status: "UNPLAYABLE")))
        for message in ["Video unavailable", "Private video", "الفيديو غير متاح", "Sign in", "HTTP 400"] {
            #expect(!RemovedVideo.matches(message))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["KODA_REMOVAL_PROBE"] == "1"))
    func uploaderRemoval() async {
        await #expect(throws: RemovedVideo.self) {
            _ = try await InnerTube.shared.watchStream(videoId: "T0nHvXBpN1A", purpose: .video)
        }
    }
}

extension RemovedVideoTests {
    @MainActor @Test func rememberedRemovalsExpireAndCanBeRestored() throws {
        let name = "RemovedVideoTests-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = RemovedVideoStore(defaults: defaults)
        let now = Date.now
        let id = "T0nHvXBpN1A"
        store.remember(id, now: now)
        store.remember("invalid")
        #expect(!store.contains("invalid"))
        #expect(RemovedVideoStore(defaults: defaults).contains(id))
        #expect(!store.contains(id, now: now.addingTimeInterval(31 * 86400)))
        store.restore(id)
        #expect(!RemovedVideoStore(defaults: defaults).contains(id))
    }
}
