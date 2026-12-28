import Foundation
import Testing
@testable import Koda

private actor ResolutionCount {
    var calls = 0
    func load() async throws -> StreamInfo {
        calls += 1
        try await Task.sleep(for: .milliseconds(40))
        return InnerTube.parseStream(J(["streamingData": ["hlsManifestUrl": "https://manifest.googlevideo.com/master.m3u8"]]))
    }
}

@Suite struct PlaybackResolutionTests {
    private let key = PlaybackResolution.Key(id: "video", scope: .init(region: "SA", generation: 0), account: nil, language: "ar")

    @Test func expiryUsesEarliestDeadline() throws {
        let now = Date(timeIntervalSince1970: 1000)
        for text in ["https://a.googlevideo.com/v?expire=1500", "https://a.googlevideo.com/expire/1500/master"] {
            let url = try #require(URL(string: text))
            #expect(PlaybackExpiry.deadline(url, now: now, lifetime: 900).timeIntervalSince1970 == 1200)
        }
        let url = try #require(URL(string: "https://a.googlevideo.com/v"))
        #expect(PlaybackExpiry.deadline(url, now: now, lifetime: 900) == now.addingTimeInterval(900))
    }

    @Test func previewAndShortShareVideoButRetryAndNetworkChangeRefresh() async throws {
        let cache = PlaybackResolution()
        let count = ResolutionCount()
        for purpose in [InnerTube.StreamPurpose.video, .hls, .video] {
            _ = try await cache.resolve(key, purpose: purpose, quick: purpose == .video, fresh: false) { try await count.load() }
        }
        #expect(await count.calls == 1)
        _ = try await cache.resolve(key, purpose: .video, quick: false, fresh: true) { try await count.load() }
        let next = PlaybackResolution.Key(id: key.id, scope: .init(region: "SA", generation: 1), account: nil, language: "ar")
        _ = try await cache.resolve(next, purpose: .video, quick: false, fresh: false) { try await count.load() }
        #expect(await count.calls == 3)
    }

    @Test func musicPrefetchAndPlaybackShareOnlyPendingWork() async throws {
        let cache = PlaybackResolution()
        let count = ResolutionCount()
        let id = key
        async let first = cache.resolve(id, purpose: .audio, quick: false, fresh: false) { try await count.load() }
        async let second = cache.resolve(id, purpose: .audio, quick: false, fresh: false) { try await count.load() }
        _ = try await (first, second)
        #expect(await count.calls == 1)
        _ = try await cache.resolve(id, purpose: .audio, quick: false, fresh: false) { try await count.load() }
        #expect(await count.calls == 2)
    }
}
