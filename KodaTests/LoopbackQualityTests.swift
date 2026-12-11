import Foundation
import Testing
@testable import Koda

/// The iPhone's own player keeps every quality through the loopback proxy; Cast keeps H.264 ≤ 1080p.
@Suite struct LoopbackQualityTests {
    static let master = """
    #EXTM3U
    #EXT-X-STREAM-INF:BANDWIDTH=1,CODECS="avc1.4d401f,mp4a.40.2",RESOLUTION=1920x1080
    h264-1080.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=2,CODECS="vp09.00.51.08,mp4a.40.2",RESOLUTION=3840x2160
    vp9-2160.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=3,CODECS="hvc1.2.4.L153,mp4a.40.2",RESOLUTION=2560x1440
    hevc-1440.m3u8
    """
    static let base = URL(string: "https://manifest.googlevideo.com/m/x")!

    @Test func castKeepsOnlyFriendlyVariants() {
        let out = HLSPlaylistRewriter.rewrite(Self.master, base: Self.base) { url, _ in url.absoluteString }
        #expect(out.contains("h264-1080.m3u8"))
        #expect(!out.contains("vp9-2160.m3u8"))
        #expect(!out.contains("hevc-1440.m3u8"))
    }

    @Test func loopbackKeepsEveryVariant() {
        let out = HLSPlaylistRewriter.rewrite(Self.master, base: Self.base, filterForCast: false) { url, _ in url.absoluteString }
        #expect(out.contains("h264-1080.m3u8"))
        #expect(out.contains("vp9-2160.m3u8"))
        #expect(out.contains("hevc-1440.m3u8"))
        #expect(out.components(separatedBy: "#EXT-X-STREAM-INF:").count == 4)
    }
}
