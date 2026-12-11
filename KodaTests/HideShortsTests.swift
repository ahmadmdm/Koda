import Foundation
import Testing
@testable import Koda

/// "Hide Shorts": what counts as a Short (as Koda for Android's `isShortsLockup` decides) and the filter.
@Suite struct HideShortsTests {
    /// The first object under `key` anywhere in a fixture, as a plain dictionary.
    private func first(_ key: String, in fixture: String) throws -> [String: Any] {
        func find(_ node: Any) -> [String: Any]? {
            if let d = node as? [String: Any] {
                if let hit = d[key] as? [String: Any] { return hit }
                for v in d.values { if let hit = find(v) { return hit } }
            } else if let a = node as? [Any] {
                for v in a { if let hit = find(v) { return hit } }
            }
            return nil
        }
        let root = try JSONSerialization.jsonObject(with: Fixture.data(fixture))
        return try #require(find(root))
    }

    /// A real Short's tap command, from a search response's Shorts shelf.
    private func shortCommand() throws -> [String: Any] {
        let lockup = try first("shortsLockupViewModel", in: "video_search")
        return try #require((lockup["onTap"] as? [String: Any])?["innertubeCommand"] as? [String: Any])
    }

    @Test func realShortsCommandsAreShorts() throws {
        for fixture in ["video_search", "video_topic_gaming_ar"] {
            let lockup = try first("shortsLockupViewModel", in: fixture)
            #expect(VideoAPI.isShortsCommand(J(lockup).path("onTap.innertubeCommand")))
        }
        // Either sign alone is enough.
        #expect(VideoAPI.isShortsCommand(J(["reelWatchEndpoint": ["videoId": "abcdefghijk"]])))
        #expect(VideoAPI.isShortsCommand(J(["commandMetadata": ["webCommandMetadata": ["url": "/shorts/abcdefghijk"]]])))
        #expect(!VideoAPI.isShortsCommand(J(["commandMetadata": ["webCommandMetadata": ["url": "/watch?v=abcdefghijk"]], "watchEndpoint": [:]])))
        #expect(!VideoAPI.isShortsCommand(J(nil)))
    }

    @Test func ordinaryVideosInRealResponsesAreNotShorts() throws {
        let search = VideoAPI.parseSearch(try Fixture.json("video_search")).0.compactMap { if case .video(let v) = $0 { v } else { nil } }
        #expect(search.count >= 10)
        #expect(search.allSatisfy { !$0.isShort })
        let related = VideoAPI.parseWatch(try Fixture.json("video_next_chapters"), videoId: "UoFK7uY9MnY").related
        #expect(!related.isEmpty)
        #expect(related.allSatisfy { !$0.isShort })
        for topic in ["video_topic_gaming_ar", "video_topic_hype_ar", "video_topic_news_ar", "video_topic_music_ar"] {
            let videos = VideoAPI.parseShelves(try Fixture.json(topic)).flatMap(\.videos)
            #expect(!videos.isEmpty)
            #expect(videos.allSatisfy { !$0.isShort }, "\(topic)")
        }
        let channel = VideoAPI.parseChannelTab(try Fixture.json("video_channel"), channelId: "UC", name: "c").videos
        #expect(channel.allSatisfy { !$0.isShort })
    }

    @Test func videoRendererThatOpensAShortIsAShort() throws {
        var renderer = try first("videoRenderer", in: "video_search")
        #expect(VideoAPI.parseVideoRenderer(J(renderer))?.isShort == false)
        renderer["navigationEndpoint"] = try shortCommand()
        let video = try #require(VideoAPI.parseVideoRenderer(J(renderer)))
        #expect(video.isShort)
        // Inside a search page, the same item is still listed (the views filter it), flagged.
        let page: [String: Any] = ["contents": ["itemSectionRenderer": ["contents": [["videoRenderer": renderer]]]]]
        let results = VideoAPI.parseSearch(J(page)).0
        #expect(results.count == 1)
        #expect(results.withoutShorts(true).isEmpty)
        #expect(results.withoutShorts(false).count == 1)
    }

    @Test func lockupThatOpensAShortIsAShort() throws {
        var lockup = try first("lockupViewModel", in: "video_next_chapters")
        #expect(VideoAPI.parseLockup(J(lockup))?.isShort == false)
        lockup["rendererContext"] = ["commandContext": ["onTap": ["innertubeCommand": try shortCommand()]]]
        #expect(VideoAPI.parseLockup(J(lockup))?.isShort == true)
    }

    @Test func shortDurationAloneIsNotAShort() {
        let v = VideoAPI.parseVideoRenderer(J([
            "videoId": "abcdefghijk", "title": ["simpleText": "clip"], "lengthText": ["simpleText": "0:42"],
            "navigationEndpoint": ["commandMetadata": ["webCommandMetadata": ["url": "/watch?v=abcdefghijk"]]],
        ]))
        #expect(v?.isShort == false)
    }

    @Test func rssMarksShortsByTheirLink() {
        let xml = """
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
         <author><name>Chan</name></author>
         <entry><yt:videoId>aaaaaaaaaaa</yt:videoId><yt:channelId>UC1</yt:channelId><title>Long</title>
          <link rel="alternate" href="https://www.youtube.com/watch?v=aaaaaaaaaaa"/><published>2026-11-01T10:00:00+00:00</published></entry>
         <entry><yt:videoId>bbbbbbbbbbb</yt:videoId><yt:channelId>UC1</yt:channelId><title>Short</title>
          <link rel="alternate" href="https://www.youtube.com/shorts/bbbbbbbbbbb"/><published>2026-11-02T10:00:00+00:00</published></entry>
        </feed>
        """
        let videos = ChannelFeedParser.parse(Data(xml.utf8))
        #expect(videos.map(\.id) == ["aaaaaaaaaaa", "bbbbbbbbbbb"])
        #expect(videos.map(\.isShort) == [false, true])
        #expect(videos.withoutShorts(true).map(\.id) == ["aaaaaaaaaaa"])
        #expect(videos.withoutShorts(false).count == 2)
    }

    @Test func filterKeepsChannelsAndPlaylists() {
        var short = Video(id: "s", title: "", channel: ""); short.isShort = true
        let results: [VideoSearchResult] = [
            .video(Video(id: "v", title: "", channel: "")), .video(short),
            .channel(ChannelSummary(id: "c", name: "")),
            .playlist(VideoPlaylistSummary(id: "p", title: "", channel: "")),
        ]
        #expect(results.withoutShorts(true).map(\.id) == ["vv", "cc", "pp"])
        #expect(results.withoutShorts(false).count == 4)
    }

    @Test func storedVideosDecodeWithAndWithoutTheFlag() throws {
        let old = try JSONDecoder().decode(Video.self, from: Data(#"{"id":"a","title":"t","channel":"c"}"#.utf8))
        #expect(!old.isShort)
        var short = Video(id: "b", title: "t", channel: "c"); short.isShort = true
        let back = try JSONDecoder().decode(Video.self, from: JSONEncoder().encode(short))
        #expect(back.isShort)
    }
}
