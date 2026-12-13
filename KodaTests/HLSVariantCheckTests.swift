import Foundation
import Testing
@testable import Koda

/// A fresh upload lists H.264 variants and an audio track whose playlists still 404.
@Suite struct HLSVariantCheckTests {
    static let base = URL(string: "https://manifest.googlevideo.com/api/manifest/hls_variant/x/file/index.m3u8")!
    static let master = """
    #EXTM3U
    #EXT-X-MEDIA:URI="https://m.example/a233.m3u8",TYPE=AUDIO,GROUP-ID="233",NAME="Default",DEFAULT=YES
    #EXT-X-MEDIA:URI="https://m.example/a234.m3u8",TYPE=AUDIO,GROUP-ID="234",NAME="Default",DEFAULT=YES
    #EXT-X-STREAM-INF:BANDWIDTH=200000,CODECS="avc1.4D4015,mp4a.40.5",RESOLUTION=426x240,AUDIO="233"
    https://m.example/v229.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=900000,CODECS="avc1.4D401F,mp4a.40.2",RESOLUTION=854x480,AUDIO="234"
    https://m.example/v231.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=1500000,CODECS="avc1.4D401F,mp4a.40.2",RESOLUTION=1280x720,AUDIO="234"
    https://m.example/v232.m3u8
    """

    @Test func listsEveryPlaylist() {
        let uris = HLSVariantCheck.playlistURIs(in: Self.master, base: Self.base).map(\.absoluteString)
        #expect(uris == ["https://m.example/a233.m3u8", "https://m.example/a234.m3u8",
                         "https://m.example/v229.m3u8", "https://m.example/v231.m3u8", "https://m.example/v232.m3u8"])
    }

    @Test func dropsMissingVariantsAndVariantsThatLostTheirAudio() {
        let out = HLSVariantCheck.removingMissing(Self.master, base: Self.base,
                                                  missing: ["https://m.example/a233.m3u8", "https://m.example/v231.m3u8"])
        #expect(!out.contains("a233.m3u8"))
        #expect(!out.contains("v229.m3u8"))   // its only audio group is gone
        #expect(!out.contains("v231.m3u8"))   // missing itself
        #expect(out.contains("v232.m3u8"))
        #expect(out.contains("a234.m3u8"))
        #expect(out.components(separatedBy: "#EXT-X-STREAM-INF:").count == 2)
    }

    @Test func crlfLineEndingsReadLikeLF() {
        let crlf = Self.master.replacingOccurrences(of: "\n", with: "\r\n")
        #expect(HLSVariantCheck.playlistURIs(in: crlf, base: Self.base) == HLSVariantCheck.playlistURIs(in: Self.master, base: Self.base))
        let out = HLSVariantCheck.removingMissing(crlf, base: Self.base, missing: ["https://m.example/v231.m3u8"])
        #expect(!out.contains("v231.m3u8"))
        #expect(out.contains("v232.m3u8") && out.contains("v229.m3u8"))
    }

    @Test func keepsTheMasterWhenNothingWouldBeLeft() {
        let all: Set<String> = ["https://m.example/v229.m3u8", "https://m.example/v231.m3u8", "https://m.example/v232.m3u8"]
        #expect(HLSVariantCheck.removingMissing(Self.master, base: Self.base, missing: all) == Self.master)
        #expect(HLSVariantCheck.removingMissing(Self.master, base: Self.base, missing: []) == Self.master)
    }
}

extension HLSVariantCheckTests {
    @Test func everyAudioTrackMissingMeansNothingPlayable() {
        let missing: Set<String> = ["https://m.example/a233.m3u8", "https://m.example/a234.m3u8"]
        #expect(!HLSVariantCheck.hasPlayableVariant(Self.master, base: Self.base, missing: missing))
        #expect(HLSVariantCheck.hasPlayableVariant(Self.master, base: Self.base, missing: ["https://m.example/v229.m3u8"]))
        #expect(HLSVariantCheck.hasPlayableVariant(Self.master, base: Self.base, missing: []))
    }
}
