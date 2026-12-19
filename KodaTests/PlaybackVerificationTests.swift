import Foundation
import Testing
@testable import Koda

@Suite struct PlaybackVerificationTests {
    @Test func recognizesYouTubeChallenges() {
        for message in ["يُرجى تسجيل الدخول لتأكيد أنّك لست روبوت دردشة", "Sign in to confirm you’re not a bot"] {
            let root = J(["playabilityStatus": ["status": "UNPLAYABLE", "reason": message]])
            #expect(PlaybackVerification.challenge(root) != nil)
        }
        let privateVideo = J(["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Private video"]])
        #expect(PlaybackVerification.challenge(privateVideo)?.reason == "Private video")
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

}

import Synchronization

private nonisolated final class ChallengeStub: URLProtocol, @unchecked Sendable {
    static let attempts = Mutex(0)
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        let player = url.lastPathComponent == "player"
        if player { Self.attempts.withLock { $0 += 1 } }
        let body = player
            ? #"{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm you’re not a bot"}}"#
            : #"{"responseContext":{"visitorData":"test"}}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

extension PlaybackVerificationTests {
    @Test func oneRequestPerChallengeAndPreviewsBackOff() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChallengeStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = InnerTube(session: session)
        ChallengeStub.attempts.withLock { $0 = 0 }
        await #expect(throws: PlaybackVerification.self) {
            _ = try await api.player(videoId: "challenge", purpose: .video)
        }
        _ = try? await api.player(videoId: "preview", purpose: .video, quick: true)
        #expect(ChallengeStub.attempts.withLock { $0 } == 1)
        api.invalidateVisitor()
        await #expect(throws: PlaybackVerification.self) {
            _ = try await api.player(videoId: "preview", purpose: .video, quick: true)
        }
        #expect(ChallengeStub.attempts.withLock { $0 } == 2)
    }
}

extension PlaybackVerificationTests {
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
