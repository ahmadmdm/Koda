import Foundation
import Testing
@testable import Koda

@Suite struct PlaybackVerificationTests {
    @Test func recognizesYouTubeChallenges() {
        for message in ["يُرجى تسجيل الدخول لتأكيد أنّك لست روبوت دردشة", "Sign in to confirm you’re not a bot"] {
            let root = J(["playabilityStatus": ["status": "UNPLAYABLE", "reason": message]])
            let challenge = PlaybackVerification.challenge(root)
            #expect(challenge?.isBotCheck == true)
            #expect(challenge?.refusesIdentity == true)
        }
        let privateVideo = J(["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Private video"]])
        #expect(PlaybackVerification.challenge(privateVideo)?.reason == "Private video")
        #expect(PlaybackVerification.challenge(privateVideo)?.isBotCheck == false)
        // A LOGIN_REQUIRED refusal is still about the identity, so a fresh one is worth trying.
        #expect(PlaybackVerification.challenge(privateVideo)?.refusesIdentity == true)
        let ageGate = J(["playabilityStatus": ["status": "AGE_CHECK_REQUIRED", "reason": "Age-restricted"]])
        #expect(PlaybackVerification.challenge(ageGate)?.isBotCheck == false)
        #expect(PlaybackVerification.challenge(ageGate)?.refusesIdentity == false)
        #expect(PlaybackVerification.challenge(J(["playabilityStatus": ["status": "UNPLAYABLE", "reason": "Removed"]])) == nil)
        #expect(PlaybackVerification.challenge(J(["playabilityStatus": ["status": "OK"]])) == nil)
    }

    @Test func accountPlaybackNeedsExactPlayableResponse() {
        func result(_ id: String, _ status: String, _ host: String) -> StreamInfo? {
            let response = J(["videoDetails": ["videoId": id], "playabilityStatus": ["status": status],
                              "streamingData": ["hlsManifestUrl": "https://" + host + "/hls"]])
            return InnerTube.verifiedStream(response, videoId: "Y2BDWGoory4", purpose: .video)
        }
        #expect(result("Y2BDWGoory4", "OK", "manifest.googlevideo.com") != nil)
        #expect(result("Y2BDWGoory4", "LOGIN_REQUIRED", "manifest.googlevideo.com") == nil)
        #expect(result("other", "OK", "manifest.googlevideo.com") == nil)
        #expect(result("Y2BDWGoory4", "OK", "tube.clo0.net") == nil)
    }

    @Test func accountResponseOverridesGuestPrompt() throws {
        let id = "VALJStIZ_xQ"
        let playable = J(["playabilityStatus": ["status": "OK"], "videoDetails": ["videoId": id],
                          "streamingData": ["hlsManifestUrl": "https://manifest.googlevideo.com/master"]])
        let result = try InnerTube.accountStream(playable, videoId: id, purpose: .video)
        #expect(result.hlsURL?.host == "manifest.googlevideo.com")
        let removed = J(["playabilityStatus": ["status": "ERROR", "reason": "This video has been removed by the uploader"]])
        #expect(throws: RemovedVideo.self) {
            _ = try InnerTube.accountStream(removed, videoId: id, purpose: .video)
        }
        let unsupported = J(["playabilityStatus": ["status": "OK"], "videoDetails": ["videoId": id]])
        #expect(throws: InnerTubeError.self) {
            _ = try InnerTube.accountStream(unsupported, videoId: id, purpose: .video)
        }
    }

    @Test func nativePlaybackRequiresBothTracks() throws {
        var info = InnerTube.parseStream(try Fixture.json("player_adaptive_visionos_ar"))
        info.hlsURL = nil
        info.progressiveURL = nil
        info.isLive = false
        #expect(InnerTube.StreamPurpose.video.accepts(info))
        #expect(!InnerTube.StreamPurpose.hls.accepts(info))
        info.isLive = true
        #expect(!InnerTube.StreamPurpose.video.accepts(info))
        info.isLive = false
        info.adaptiveFormats.removeAll { $0.isAudio }
        #expect(!InnerTube.StreamPurpose.video.accepts(info))
    }
}

extension PlaybackVerificationTests {
    @Test func accountRecoveryOnlyForMissingStreamsOrVerification() {
        #expect(InnerTube.shouldTryAccount(after: InnerTubeError.noStream))
        #expect(InnerTube.shouldTryAccount(after: PlaybackVerification.identityRefused))
        #expect(!InnerTube.shouldTryAccount(after: RemovedVideo()))
        #expect(!InnerTube.shouldTryAccount(after: CancellationError()))
        #expect(!InnerTube.shouldTryAccount(after: InnerTubeError.http(429)))
    }

    @Test func failedMP4CanStillUseSeparateWebTracks() throws {
        var info = InnerTube.parseStream(try Fixture.json("player_adaptive_visionos_ar"))
        info.hlsURL = nil
        info.isLive = false
        info.progressiveURL = URL(string: "https://r.googlevideo.com/failed")
        info.adaptiveFormats = try info.adaptiveFormats.map { format in
            var track = format
            track.url = try #require(URL(string: track.url.absoluteString.replacingOccurrences(of: "c=VISIONOS", with: "c=WEB")))
            return track
        }
        #expect(InnerTube.StreamPurpose.videoAfterMP4.accepts(info))
        #expect(!InnerTube.StreamPurpose.hls.accepts(info))
        info.adaptiveFormats.removeAll { $0.isVideo }
        #expect(!InnerTube.StreamPurpose.videoAfterMP4.accepts(info))
        #expect(InnerTube.StreamPurpose.video.accepts(info))
        #expect(!AdaptiveHLS.isWholeFileURL(try #require(URL(string: "https://tube.clo0.net/v?c=WEB"))))
    }
}
