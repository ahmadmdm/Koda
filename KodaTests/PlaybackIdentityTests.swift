import Foundation
import Synchronization
import Testing
@testable import Koda

/// A scripted YouTube answer: visitor_id mints vd1, vd2, … and /player replies from a list in
/// order (the last entry repeats). No network leaves the process.
private nonisolated final class ScriptedPlayerStub: URLProtocol, @unchecked Sendable {
    struct State: Sendable {
        var visitorCalls = 0
        var playerCalls = 0
        var playerResponses: [String] = []
    }

    static let state = Mutex(State())

    static func configure(playerResponses: [String]) {
        state.withLock { s in
            s.visitorCalls = 0
            s.playerCalls = 0
            s.playerResponses = playerResponses
        }
    }

    static func counts() -> (visitor: Int, player: Int) {
        state.withLock { ($0.visitorCalls, $0.playerCalls) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let body: String
        if url.path.hasSuffix("/player") {
            body = Self.state.withLock { s -> String in
                let i = s.playerCalls
                s.playerCalls += 1
                guard !s.playerResponses.isEmpty else { return Self.bot }
                return s.playerResponses[min(i, s.playerResponses.count - 1)]
            }
        } else {
            body = Self.state.withLock { s -> String in
                s.visitorCalls += 1
                return #"{"responseContext":{"visitorData":"vd\#(s.visitorCalls)"}}"#
            }
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static let bot = #"{"playabilityStatus":{"status":"LOGIN_REQUIRED","reason":"Sign in to confirm you’re not a bot"}}"#
    static let playable = #"{"playabilityStatus":{"status":"OK"},"videoDetails":{"videoId":"v"},"streamingData":{"hlsManifestUrl":"https://manifest.googlevideo.com/master.m3u8"}}"#
}

/// The resolution chain against YouTube's verification/bot check: one fresh visitor identity per
/// refusal, bounded replacements, the NewPipe chain continuing past a refused client, the hold
/// that stops automatic probes repeating, and the visitor token surviving a cold start.
@Suite(.serialized) struct PlaybackIdentityTests {
    private func makeAPI(store: UserDefaults? = nil) -> (InnerTube, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ScriptedPlayerStub.self]
        let session = URLSession(configuration: config)
        return (InnerTube(session: session, identityStore: store), session)
    }

    @Test func watchHandsOffToVerificationImmediately() async throws {
        BotCheckVerdict.reset()
        ScriptedPlayerStub.configure(playerResponses: [ScriptedPlayerStub.bot, ScriptedPlayerStub.playable])
        let (api, session) = makeAPI()
        defer { session.invalidateAndCancel(); BotCheckVerdict.reset() }
        await #expect(throws: PlaybackVerification.self) {
            _ = try await api.player(videoId: "v", purpose: .video, stopOnVerification: true)
        }
        #expect(ScriptedPlayerStub.counts().player == 1)
        #expect(!PlaybackVerification.identityRefused.isBotCheck)
        let login = J(["playabilityStatus": ["status": "LOGIN_REQUIRED"]])
        #expect(PlaybackVerification.challenge(login)?.isBotCheck == false)
    }

    @Test func aRefusedTokenIsReplacedOnceAndTheVideoPlays() async throws {
        BotCheckVerdict.reset()
        ScriptedPlayerStub.configure(playerResponses: [ScriptedPlayerStub.bot, ScriptedPlayerStub.playable])
        let (api, session) = makeAPI()
        defer { session.invalidateAndCancel(); BotCheckVerdict.reset() }

        let info = try await api.player(videoId: "v", purpose: .video)

        #expect(info.hlsURL?.host == "manifest.googlevideo.com")
        let counts = ScriptedPlayerStub.counts()
        #expect(counts.player == 2) // visionOS under the refused token, then under the fresh one
        #expect(counts.visitor == 2)
        #expect(!BotCheckVerdict.isActive())
    }

    @Test func newPipeChainContinuesPastARefusedClient() async throws {
        BotCheckVerdict.reset()
        // visionOS, visionOS (fresh token), NewPipe client 1 refused, NewPipe client 2 plays.
        ScriptedPlayerStub.configure(playerResponses: [ScriptedPlayerStub.bot, ScriptedPlayerStub.bot,
                                                       ScriptedPlayerStub.bot, ScriptedPlayerStub.playable])
        let (api, session) = makeAPI()
        defer { session.invalidateAndCancel(); BotCheckVerdict.reset() }

        let info = try await api.player(videoId: "v", purpose: .video)

        #expect(info.hlsURL?.host == "manifest.googlevideo.com")
        let counts = ScriptedPlayerStub.counts()
        #expect(counts.player == 4)
        #expect(counts.visitor == 4) // first token, fresh token, one mint per NewPipe client tried
        #expect(!BotCheckVerdict.isActive()) // a success clears the hold
    }

    @Test func everyPathRefusedArmsTheHoldAndProbesStandDown() async throws {
        BotCheckVerdict.reset()
        ScriptedPlayerStub.configure(playerResponses: [ScriptedPlayerStub.bot])
        let (api, session) = makeAPI()
        defer { session.invalidateAndCancel(); BotCheckVerdict.reset() }

        await #expect(throws: PlaybackVerification.self) {
            _ = try await api.player(videoId: "challenge", purpose: .video)
        }
        let afterOpen = ScriptedPlayerStub.counts()
        // visionOS + fresh visionOS + three NewPipe clients + ANDROID_VR + IOS = 7 bounded attempts.
        #expect(afterOpen.player == 7)
        #expect(afterOpen.visitor == 5)
        #expect(BotCheckVerdict.isActive())

        // Previews ask nothing while the hold stands, even after a manual token invalidation:
        // the verdict is on the address, not on one token.
        _ = try? await api.player(videoId: "preview", purpose: .video, quick: true)
        #expect(ScriptedPlayerStub.counts().player == afterOpen.player)
        api.invalidateVisitor()
        _ = try? await api.player(videoId: "preview", purpose: .video, quick: true)
        #expect(ScriptedPlayerStub.counts().player == afterOpen.player)

        // A new network clears the verdict and the visitor state: the next probe goes out once.
        api.networkDidChange()
        #expect(!BotCheckVerdict.isActive())
        _ = try? await api.player(videoId: "preview", purpose: .video, quick: true)
        #expect(ScriptedPlayerStub.counts().player == afterOpen.player + 1)
    }

    @Test func aPersistedVisitorSurvivesAColdStartAndIsDroppedOnANewNetwork() async {
        BotCheckVerdict.reset()
        let name = "PlaybackIdentityTests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name); BotCheckVerdict.reset() }
        ScriptedPlayerStub.configure(playerResponses: [ScriptedPlayerStub.playable])
        let (api, session) = makeAPI(store: store)
        defer { session.invalidateAndCancel() }

        #expect(await api.visitorData() == "vd1")
        #expect(store.string(forKey: "innerTube.visitorData") == "vd1")

        // A second InnerTube (a cold start) adopts the persisted token: no second mint.
        let (cold, coldSession) = makeAPI(store: store)
        defer { coldSession.invalidateAndCancel() }
        #expect(await cold.visitorData() == "vd1")
        #expect(ScriptedPlayerStub.counts().visitor == 1)

        // A new network drops it; the next resolve mints again.
        cold.networkDidChange()
        #expect(store.string(forKey: "innerTube.visitorData") == nil)
        #expect(await cold.visitorData() == "vd2")
        #expect(ScriptedPlayerStub.counts().visitor == 2)
    }

    @Test func botCheckHoldExpiresAndIsNotExtendedByFurtherRefusals() {
        BotCheckVerdict.reset()
        defer { BotCheckVerdict.reset() }
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        BotCheckVerdict.note(videoId: "a", now: t0)
        #expect(BotCheckVerdict.isActive(now: t0.addingTimeInterval(1)))
        // A refusal inside the hold does not restart its clock.
        BotCheckVerdict.note(videoId: "b", now: t0.addingTimeInterval(BotCheckVerdict.hold - 1))
        #expect(!BotCheckVerdict.isActive(now: t0.addingTimeInterval(BotCheckVerdict.hold)))
        BotCheckVerdict.note(videoId: "c", now: t0.addingTimeInterval(BotCheckVerdict.hold + 1))
        #expect(BotCheckVerdict.isActive(now: t0.addingTimeInterval(BotCheckVerdict.hold + 2)))
        BotCheckVerdict.clearOnSuccess()
        #expect(!BotCheckVerdict.isActive(now: t0.addingTimeInterval(BotCheckVerdict.hold + 3)))
    }

    @Test func replacementBudgetBoundsFreshTokensPerWindow() {
        let budget = ReplacementBudget(max: 2, window: 600)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(budget.allows(now: t0))
        budget.record(now: t0)
        budget.record(now: t0.addingTimeInterval(10))
        #expect(!budget.allows(now: t0.addingTimeInterval(20)))
        #expect(budget.allows(now: t0.addingTimeInterval(601)))
        budget.reset()
        #expect(budget.allows(now: t0.addingTimeInterval(20)))
    }

    @Test func spentBudgetSkipsTheReplacementInsteadOfMintingAnotherVisitor() async {
        BotCheckVerdict.reset()
        let name = "PlaybackIdentityTests-\(UUID().uuidString)"
        let store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name); BotCheckVerdict.reset() }
        ScriptedPlayerStub.configure(playerResponses: [ScriptedPlayerStub.bot])
        let (api, session) = makeAPI(store: store)
        defer { session.invalidateAndCancel() }

        // Four opens each spend one replacement (the budget): 7 player calls, 5 mints per open.
        for _ in 0..<4 { _ = try? await api.player(videoId: "v", purpose: .video) }
        // The first open mints the identity and its replacement (2) plus one mint per NewPipe
        // client (3); each later open keeps the shared token and mints 1 + 3. Four opens: 17.
        let spent = ScriptedPlayerStub.counts()
        #expect(spent.player == 4 * 7)
        #expect(spent.visitor == 17)

        // The fifth open gets no fresh identity: visionOS once (no retry), three NewPipe clients
        // and the two native fallbacks; only NewPipe mints its own three tokens.
        _ = try? await api.player(videoId: "v", purpose: .video)
        let after = ScriptedPlayerStub.counts()
        #expect(after.player - spent.player == 6)
        #expect(after.visitor - spent.visitor == 3)

        // A new network restores the budget and the identity.
        api.networkDidChange()
        _ = try? await api.player(videoId: "v", purpose: .video)
        let fresh = ScriptedPlayerStub.counts()
        #expect(fresh.player - after.player == 7)
        #expect(fresh.visitor - after.visitor == 5)
    }

    @Test func visitorDataIsAlsoReadFromTheBootstrapPage() {
        let html = #"<script>var x={"visitorData":"Cgt0b2tlbg\u003d\u003d","other":1};</script>"#
        #expect(InnerTube.visitorData(fromBootstrap: html) == "Cgt0b2tlbg==")
        #expect(InnerTube.visitorData(fromBootstrap: "<html></html>") == nil)
        #expect(InnerTube.visitorData(fromBootstrap: #"{"visitorData":""}"#) == nil)
    }

    @Test func embeddedYouTubePlayerRequestChecksTheVideoIDAndReferer() throws {
        let request = try #require(YouTubeInlinePlayer.request(id: "dQw4w9WgXcQ", bundleID: "com.koda.ios.t45n44"))
        let url = try #require(request.url)
        #expect(url.host == "www.youtube.com")
        #expect(url.path == "/embed/dQw4w9WgXcQ")
        #expect(url.query?.contains("playsinline=1") == true)
        #expect(url.query?.contains("autoplay=1") == true)
        #expect(request.value(forHTTPHeaderField: "Referer") == "https://com.koda.ios.t45n44/")
        #expect(YouTubeInlinePlayer.request(id: "tooShort", bundleID: "com.koda.ios.t45n44") == nil)
        #expect(YouTubeInlinePlayer.request(id: "dQw4w9WgXcQ", bundleID: "") == nil)
        #expect(YouTubeInlinePlayer.request(id: "dQw4w9WgXcQextra", bundleID: "com.koda.ios.t45n44") == nil)
    }

    @Test func connectionAdviceIsOnlyForBotChecksWhileOnline() {
        #expect(ConnectionAdvice.forPlayback(isBotCheck: false, verdictActive: false, isOnline: true, isWiFi: true) == nil)
        #expect(ConnectionAdvice.forPlayback(isBotCheck: true, verdictActive: true, isOnline: false, isWiFi: true) == nil)
        #expect(ConnectionAdvice.forPlayback(isBotCheck: true, verdictActive: false, isOnline: true, isWiFi: true)
            == ConnectionAdvice(refusal: .botCheck, network: .wifi))
        #expect(ConnectionAdvice.forPlayback(isBotCheck: false, verdictActive: true, isOnline: true, isWiFi: false)
            == ConnectionAdvice(refusal: .botCheck, network: .mobile))
    }
}
