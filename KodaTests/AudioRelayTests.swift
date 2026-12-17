import Foundation
import Testing
@testable import Koda

/// The fallback that plays a song YouTube refuses on this connection through the install server.
@Suite struct AudioRelayTests {
    private let base = URL(string: "https://tube.example.test")!

    @Test func onlyYouTubeIdsMakeURLs() {
        #expect(AudioRelay.isValidID("kJQP7kiw5Fk"))
        #expect(AudioRelay.isValidID("a-b_c-d_e-f"))
        for bad in ["", "short", "kJQP7kiw5Fkk", "kJQP7kiw5F$", "../../etc/p", "kJQP7kiw5F/", "local:12345", "kJQP7kiw5Fé"] {
            #expect(!AudioRelay.isValidID(bad), "\(bad)")
            #expect(AudioRelay.audioURL(videoId: bad, key: "k", base: base) == nil)
            #expect(AudioRelay.checkURL(videoId: bad, base: base) == nil)
        }
    }

    @Test func audioURLCarriesTheKeyInTheQuery() throws {
        let url = try #require(AudioRelay.audioURL(videoId: "kJQP7kiw5Fk", key: "Ab-_09xyz", base: base))
        #expect(url.absoluteString == "https://tube.example.test/api/relay/audio/kJQP7kiw5Fk?k=Ab-_09xyz")
        #expect(AudioRelay.checkURL(videoId: "kJQP7kiw5Fk", base: base)?.absoluteString
                == "https://tube.example.test/api/relay/check/kJQP7kiw5Fk")
    }

    @Test func defaultServerIsTheUpdateServer() {
        #expect(AudioRelay.baseURL.host() == UpdateChecker.endpoint.host())
        #expect(AudioRelay.baseURL.path().isEmpty || AudioRelay.baseURL.path() == "/")
    }

    @Test func decodesTheCheck() throws {
        let ok = try #require(AudioRelay.decodeCheck(Data(#"{"ok":true,"reason":null,"duration":282.0,"length":4557665,"mime":"audio/mp4"}"#.utf8)))
        #expect(ok.ok && ok.duration == 282)
        let refused = try #require(AudioRelay.decodeCheck(Data(#"{"ok":false,"reason":"This video is unavailable"}"#.utf8)))
        #expect(!refused.ok && refused.reason == "This video is unavailable" && refused.duration == nil)
        #expect(AudioRelay.decodeCheck(Data("<html>".utf8)) == nil)
    }

    @Test func errorNoteSaysWhatHappenedWithTheRelay() {
        #expect(MusicPlayer.relayNote(tried: true, enabled: true, hasKey: true).contains("\n"))
        #expect(MusicPlayer.relayNote(tried: false, enabled: true, hasKey: true).isEmpty)
        #expect(!MusicPlayer.relayNote(tried: true, enabled: false, hasKey: true).isEmpty)
        // a build without the key has no relay to mention
        #expect(MusicPlayer.relayNote(tried: true, enabled: true, hasKey: false).isEmpty)
    }

    @Test func countryHintBlamesTheAddressNotADNSService() {
        let hint = InnerTube.countryHint(name: "Albania")
        #expect(hint.contains("Albania"))
        #expect(!hint.contains("NextDNS") && !hint.contains("DNS"))
    }
}
