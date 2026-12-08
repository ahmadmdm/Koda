import Foundation
import Testing
import UIKit
@testable import Koda

/// The app-level pieces added with the Thmanyah typeface and the playback cache.
@Suite struct AppPolishTests {
    @Test func thmanyahFontsAreRegistered() {
        for name in ["thmanyahsans-Regular", "thmanyahsans-Medium", "thmanyahsans-Bold",
                     "thmanyahserifdisplay-Bold", "thmanyahseriftext-Regular"] {
            #expect(UIFont(name: name, size: 17) != nil, "\(name) is missing from the bundle")
        }
    }

    @Test func onlyProgressiveAudioIsCacheable() {
        #expect(PlaybackCache.isCacheable(URL(string: "https://rr1---sn.googlevideo.com/videoplayback?itag=140&mime=audio%2Fmp4")!))
        #expect(!PlaybackCache.isCacheable(URL(string: "https://manifest.googlevideo.com/api/manifest/hls_playlist/foo.m3u8")!))
        #expect(!PlaybackCache.isCacheable(URL(string: "https://rr1---sn.googlevideo.com/videoplayback?mime=application%2Fx-mpegurl")!))
        #expect(!PlaybackCache.isCacheable(URL(string: "file:///tmp/a.m4a")!))
    }

    @Test func cacheFileNamesAreSafe() {
        #expect(PlaybackCache.fileName(for: "dQw4w9WgXcQ").hasSuffix(".m4a"))
        #expect(!PlaybackCache.fileName(for: "a/b:c").contains("/"))
        #expect(!PlaybackCache.fileName(for: "a/b:c").contains(":"))
    }

    @Test func everyHomeTopicCanPageItsFeed() {
        for topic in VideoTopic.all {
            #expect(!topic.feedQuery(language: "en").isEmpty)
            #expect(!topic.feedQuery(language: "ar").isEmpty)
        }
    }
}
