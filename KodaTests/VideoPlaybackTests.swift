import Foundation
import Testing
@testable import Koda

@Suite struct VideoPlaybackTests {
    /// ANDROID_VR's caption base URLs end in `fmt=srv3`; appending `&fmt=vtt` gave XML, which parses
    /// to no cues (checked with curl: the first `fmt` wins).
    @Test func captionURLReplacesAnExistingFormat() throws {
        let base = "https://www.youtube.com/api/timedtext?v=abc&ei=x&sparams=ip,ipbits&signature=AB.CD&key=yt8&lang=en&fmt=srv3"
        let url = try #require(InnerTube.captionURL(base))
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.filter { $0.name == "fmt" }.map(\.value) == ["vtt"])
        // Everything else, signature included, is kept as it was.
        #expect(url.absoluteString.hasPrefix("https://www.youtube.com/api/timedtext?v=abc&ei=x&sparams=ip,ipbits&signature=AB.CD&key=yt8&lang=en"))
    }

    @Test func captionURLAddsTheFormatWhenThereIsNone() throws {
        let url = try #require(InnerTube.captionURL("https://www.youtube.com/api/timedtext?v=abc&kind=asr&lang=en"))
        #expect(url.absoluteString == "https://www.youtube.com/api/timedtext?v=abc&kind=asr&lang=en&fmt=vtt")
    }

    @Test func parsedStreamCaptionsAskForWebVTT() {
        let root = J([
            "streamingData": ["formats": [["itag": 18, "mimeType": "video/mp4; codecs=\"avc1\"", "height": 360, "url": "https://r1.googlevideo.com/videoplayback?itag=18&c=ANDROID_VR"]]],
            "captions": ["playerCaptionsTracklistRenderer": ["captionTracks": [
                ["baseUrl": "https://www.youtube.com/api/timedtext?v=abc&lang=en&fmt=srv3", "languageCode": "en", "name": ["simpleText": "English"]],
            ]]],
        ] as [String: Any])
        let info = InnerTube.parseStream(root)
        // No HLS (ANDROID_VR): the muxed MP4 is what the video player falls back to.
        #expect(info.hlsURL == nil)
        #expect(info.progressiveURL != nil)
        #expect(info.captions.first?.url.absoluteString == "https://www.youtube.com/api/timedtext?v=abc&lang=en&fmt=vtt")
    }
}
