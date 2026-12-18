import Foundation
import Testing
@testable import Koda

@Suite struct ClassicVideoTests {
    @Test func companionIsOptionalAndLimitedToLumenOnTheInstaller() throws {
        let manifest = "https://tube.clo0.net/b/abc-123_X/lumen.plist?g=1700000000.mac"
        let response: [String: String] = ["version": "5.4", "build": "71", "manifest_url": "", "itms_url": "", "lumen_manifest": manifest]
        let decoded = UpdateChecker.decode(try JSONEncoder().encode(response))
        #expect(decoded?.lumenManifest == manifest)
        let link = try #require(LumenInstallButton.installURL(manifest))
        #expect(link.scheme == "itms-services")
        #expect(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.last?.value == manifest)
        for (a,b) in [("tube.clo0.net", "other.test"), ("https:","http:"), ("abc-123_X",".."),
                     ("lumen.plist","manifest.plist"), ("?g=","?k="), ("?g=", "?extra=1&g=")] {
            #expect(LumenInstallButton.installURL(manifest.replacingOccurrences(of: a, with: b)) == nil)
        }
    }

    @Test func stableFeedAndLiveChannelOrder() {
        let first = Video(id: "1", title: "One", channel: "A", channelId: "a")
        let next = Video(id: "2", title: "Two", channel: "A", channelId: "a")
        let last = Video(id: "3", title: "Three", channel: "B", channelId: "b")
        #expect(ClassicTopicFeed.unique([first, first, next, last]) == [first, next, last])
        #expect(ClassicTopicFeed.uniqueChannels([first, next, last]).map(\.id) == ["a","b"])
        #expect(VideoTopic.podcasts.feedQuery(language: "ar") == "بودكاست")
    }
}
