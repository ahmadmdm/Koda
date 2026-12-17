import Foundation
import Testing
@testable import Koda

/// NewPipe Extractor's client chain (v0.26.5) as `InnerTube.player` uses it for step 2.
@Suite struct NewPipeClientsTests {
    @Test func chainIsVisionOSThenIOSThenVisionOSAgain() {
        #expect(NewPipeClients.chain.map(\.name) == ["VISIONOS", "IOS", "VISIONOS"])
        #expect(NewPipeClients.budget == .seconds(8))
    }

    @Test func clientsMatchNewPipeConstants() {
        let vision = NewPipeClients.visionOS
        #expect(vision.version == "1.02" && vision.id == "101")
        #expect(vision.fields["deviceModel"] == "RealityDevice14,1" && vision.fields["osVersion"] == "25.6.0.23O471")
        // Its URLs are fetched with the User-Agent mapped from c=VISIONOS.
        #expect(vision.userAgent == InnerTube.visionUA)
        let ios = NewPipeClients.iOS
        #expect(ios.version == "21.03.2" && ios.id == "5")
        #expect(ios.fields["osName"] == "iOS" && ios.fields["osVersion"] == "18.7.2.22H124")
        #expect(ios.userAgent.hasPrefix("com.google.ios.youtube/21.03.2(iPhone16,2; U; CPU iOS 18_7_2"))
    }

    @Test func visitorRequestIsTheClientsOwnContextWithoutAToken() throws {
        let body = NewPipeClients.visitorBody(NewPipeClients.visionOS, hl: "ar", gl: "SA")
        let client = try #require((body["context"] as? [String: Any])?["client"] as? [String: Any])
        #expect(client["clientName"] as? String == "VISIONOS")
        #expect(client["clientScreen"] as? String == "WATCH" && client["platform"] as? String == "MOBILE")
        #expect(client["hl"] as? String == "ar" && client["gl"] as? String == "SA")
        #expect(client["visitorData"] == nil)
        #expect(NewPipeClients.visitorURL(NewPipeClients.visionOS) == "https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false")
        // It must serialise: JSONSerialization traps on anything that isn't a JSON value.
        #expect(JSONSerialization.isValidJSONObject(body))
    }

    @Test func playerRequestCarriesTokenCpnAndChecks() throws {
        let body = NewPipeClients.playerBody(NewPipeClients.iOS, videoId: "kJQP7kiw5Fk", cpn: "abcdefghijklmnop",
                                             visitorData: "Cgt0b2tlbg%3D%3D", hl: "en", gl: "US")
        #expect(JSONSerialization.isValidJSONObject(body))
        #expect(body["videoId"] as? String == "kJQP7kiw5Fk" && body["cpn"] as? String == "abcdefghijklmnop")
        #expect(body["contentCheckOk"] as? Bool == true && body["racyCheckOk"] as? Bool == true)
        let context = try #require(body["context"] as? [String: Any])
        let client = try #require(context["client"] as? [String: Any])
        #expect(client["visitorData"] as? String == "Cgt0b2tlbg%3D%3D")
        #expect(client["clientName"] as? String == "IOS" && client["deviceMake"] as? String == "Apple")
        #expect(client["utcOffsetMinutes"] as? Int == 0)
        #expect((context["user"] as? [String: Any])?["lockedSafetyMode"] as? Bool == false)
        #expect((context["request"] as? [String: Any])?["useSsl"] as? Bool == true)
        #expect(NewPipeClients.playerURL(videoId: "kJQP7kiw5Fk", t: "T12")
                == "https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false&t=T12&id=kJQP7kiw5Fk")
        #expect(NewPipeClients.headers(NewPipeClients.iOS) == [
            "User-Agent": NewPipeClients.iOS.userAgent, "X-Goog-Api-Format-Version": "2",
        ])
    }

    @Test func noncesUseYouTubesAlphabet() {
        let cpn = NewPipeClients.nonce(16)
        #expect(cpn.count == 16)
        #expect(cpn.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
    }

    @Test func visitorDataParsing() {
        #expect(NewPipeClients.visitorData(from: J(data: Data(#"{"responseContext":{"visitorData":"CgtB%3D%3D"}}"#.utf8))) == "CgtB%3D%3D")
        #expect(NewPipeClients.visitorData(from: J(data: Data(#"{"responseContext":{"visitorData":""}}"#.utf8))) == nil)
        #expect(NewPipeClients.visitorData(from: J(data: Data("not json".utf8))) == nil)
    }

    @Test func cpnIsAppendedOnceKeepingTheSignedQuery() throws {
        let url = try #require(URL(string: "https://rr1---sn-x.googlevideo.com/videoplayback?expire=1&sig=AB%3D%3D&c=VISIONOS&cpn=old"))
        let stamped = NewPipeClients.appendingCPN(url, cpn: "NEWcpn-_")
        let query = try #require(URLComponents(url: stamped, resolvingAgainstBaseURL: false)?.percentEncodedQuery)
        #expect(query == "expire=1&sig=AB%3D%3D&c=VISIONOS&cpn=NEWcpn-_")
        #expect(InnerTube.userAgent(for: stamped) == InnerTube.visionUA)
    }

    @Test func stampingCoversEveryGooglevideoURLButNotHLS() throws {
        let json = #"""
        {"streamingData":{"hlsManifestUrl":"https://manifest.googlevideo.com/api/manifest/hls_variant/x",
         "adaptiveFormats":[{"itag":140,"url":"https://r.googlevideo.com/videoplayback?itag=140&c=IOS","mimeType":"audio/mp4; codecs=\"mp4a.40.2\"","bitrate":130000},
                            {"itag":139,"url":"https://r.googlevideo.com/videoplayback?itag=139&c=IOS","mimeType":"audio/mp4; codecs=\"mp4a.40.5\"","bitrate":49000}],
         "formats":[{"itag":18,"url":"https://r.googlevideo.com/videoplayback?itag=18&c=IOS","mimeType":"video/mp4; codecs=\"avc1.42001E, mp4a.40.2\"","height":360}]},
         "videoDetails":{"title":"T","author":"A","lengthSeconds":"200"}}
        """#
        let info = NewPipeClients.stampingCPN(InnerTube.parseStream(J(data: Data(json.utf8))), cpn: "C")
        #expect(info.audioURL?.absoluteString.hasSuffix("itag=140&c=IOS&cpn=C") == true)
        #expect(info.lowAudioURL?.absoluteString.hasSuffix("itag=139&c=IOS&cpn=C") == true)
        #expect(info.progressiveURL?.absoluteString.hasSuffix("itag=18&c=IOS&cpn=C") == true)
        #expect(info.adaptiveFormats.allSatisfy { $0.url.absoluteString.hasSuffix("&cpn=C") })
        #expect(info.hlsURL?.absoluteString == "https://manifest.googlevideo.com/api/manifest/hls_variant/x")
        #expect(InnerTube.userAgent(for: try #require(info.audioURL)) == InnerTube.iosUA)
    }

    @Test func lastByteProbeOnlyForLongStreamsThatStateTheirLength() throws {
        func url(_ q: String) throws -> URL { try #require(URL(string: "https://r.googlevideo.com/videoplayback?" + q)) }
        #expect(NewPipeClients.lastByteOffset(try url("clen=4344453&dur=268.261")) == 4344452)
        #expect(NewPipeClients.lastByteOffset(try url("clen=900000&dur=59.9")) == nil)
        #expect(NewPipeClients.lastByteOffset(try url("dur=268.2")) == nil)
        #expect(NewPipeClients.lastByteOffset(try url("clen=0&dur=268.2")) == nil)
        #expect(NewPipeClients.lastByteOffset(try url("clen=abc&dur=268.2")) == nil)
        #expect(NewPipeClients.lastByteOffset(try url("clen=4344453")) == nil)
    }

    @Test func relayIsOffByDefault() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: AudioRelay.enabledKey)
        defer { defaults.set(saved, forKey: AudioRelay.enabledKey) }
        defaults.removeObject(forKey: AudioRelay.enabledKey)
        #expect(AudioRelay.isEnabled == false)
        #expect(AudioRelay.isAvailable == false)
    }
}
