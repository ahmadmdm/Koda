import os
import Foundation
import Synchronization

nonisolated enum InnerTubeError: LocalizedError {
    case http(Int), unplayable(String), noStream, empty
    var errorDescription: String? {
        switch self {
        case .http(let code): "YouTube answered HTTP \(code)."
        case .unplayable(let reason): reason
        case .noStream: "No playable stream was found."
        case .empty: "Nothing was returned."
        }
    }
}

/// InnerTube on www.youtube.com (WEB), music.youtube.com (WEB_REMIX), and the
/// visionOS `/player` that resolves plain stream URLs - the same split Koda for
/// Android uses (`docs/youtube-data.md`).
nonisolated final class InnerTube: Sendable {
    static let shared = InnerTube()

    static let browserUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
    static let apiKey = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"
    static let webRemixVersion = "1.20260901.12.00"
    static let webVersion = "2.20260903.01.00"
    static let visionUA = "com.google.visionos.youtube/1.02(RealityDevice14,1; U; CPU visionOS 25_6_0 like Mac OS X; GB)"

    private let session: URLSession

    init(session: URLSession? = nil) {
        if let session { self.session = session; return }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Cookies are attached explicitly per account; a shared jar would mix accounts.
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        self.session = URLSession(configuration: config, delegate: MediaNetwork.api, delegateQueue: nil)
    }

    static var defaultLanguage: String { Bundle.main.preferredLocalizations.first == "ar" ? "ar" : "en" }
    var language: String { UserDefaults.standard.string(forKey: "contentLanguage") ?? Self.defaultLanguage }
    var region: String { UserDefaults.standard.string(forKey: "contentRegion") ?? (Locale.current.region?.identifier ?? "US") }

    // MARK: Visitor identity

    /// Tokens and resolved URLs are valid only for this network, account and content region.
    nonisolated struct StreamScope: Sendable, Equatable {
        let region: String
        let generation: UInt64
    }

    private struct VisitorState: Sendable {
        var generation: UInt64 = 0
        var region: String?
        var token: String?
        var expiry = Date.distantPast
        var probesPausedUntil = Date.distantPast
        var task: Task<String?, Never>?
    }
    private let visitor = Mutex(VisitorState())

    var streamScope: StreamScope {
        StreamScope(region: region, generation: visitor.withLock { $0.generation })
    }

    func invalidateVisitor() {
        visitor.withLock { state in
            state.task?.cancel()
            state = VisitorState(generation: state.generation &+ 1)
        }
        verifiedVisitor.withLock { $0 = nil }
    }

    /// Share the pending request. No visitor data survives an app restart or a network handoff.
    func visitorData(forceNew: Bool = false) async -> String {
        var refresh = forceNew
        while !Task.isCancelled {
            let requestedRegion = region
            let result = visitor.withLock { state -> (token: String?, pending: Task<String?, Never>?, generation: UInt64) in
                if let previous = state.region, previous != requestedRegion {
                    state.task?.cancel()
                    state = VisitorState(generation: state.generation &+ 1, region: requestedRegion)
                }
                state.region = requestedRegion
                if let task = state.task { return (nil, task, state.generation) }
                if !refresh, state.expiry > .now, let token = state.token {
                    return (token, nil, state.generation)
                }
                state.token = nil
                let task = Task { await self.fetchVisitorData(region: requestedRegion) }
                state.task = task
                return (nil, task, state.generation)
            }
            guard let pending = result.pending else { return result.token ?? "" }
            let token = await pending.value
            let current = visitor.withLock { state -> Bool in
                guard state.generation == result.generation else { return false }
                if state.task == pending {
                    state.task = nil
                    state.token = token
                    state.expiry = Date().addingTimeInterval(6 * 3600)
                }
                return true
            }
            if current && requestedRegion == region { return token ?? "" }
            refresh = false
        }
        return ""
    }

    private func fetchVisitorData(region: String) async -> String? {
        let body: [String: Any] = ["context": ["client": ["clientName": "WEB", "clientVersion": Self.webVersion, "hl": "en", "gl": region]]]
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.browserUA, forHTTPHeaderField: "User-Agent")
        if let (data, _) = try? await session.data(for: request),
           let token = J(data: data).path("responseContext.visitorData").string?
               .replacingOccurrences(of: "%3D", with: "=").replacingOccurrences(of: "%3d", with: "="),
           !token.isEmpty {
            return token
        }
        return nil
    }

    // MARK: Requests

    /// - Parameter signedInOrigin: when set and an account is signed in, the request carries that
    ///   account's cookies and SAPISIDHASH for this origin. Only WEB can use it for account playback. The
    ///   native player clients answer a signed request with HTTP 400.
    private func post(_ url: String, body: [String: Any], signedInOrigin: String? = nil, headers: [String: String]) async throws -> J {
        try await send(url, body: try JSONSerialization.data(withJSONObject: body), signedInOrigin: signedInOrigin, headers: headers)
    }

    /// `@concurrent`, like the API calls built on it: with approachable concurrency a plain
    /// nonisolated async function runs on its caller's actor, which for views is the main thread, and
    /// parsing a megabyte of JSON (and signing, and the Keychain write of rotated cookies) there drops frames.
    @concurrent private func send(_ url: String, body: Data, signedInOrigin: String?, headers: [String: String]) async throws -> J {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        let account = signedInOrigin.flatMap { AccountSession.shared.authenticate(&request, origin: $0) }
        if let expected = Self.playbackAccount {
            guard account?.id == expected, account?.expired == false, !(await IncognitoMode.isOn) else {
                throw InnerTubeError.noStream
            }
        }
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if let account, let http, let responseURL = http.url {
            AccountSession.shared.mergeRotated(account.id, from: http, url: responseURL)
        }
        guard (200..<300).contains(code) else {
            if let account, code == 401 { AccountSession.shared.markExpired(account.id) }
            AppLog.event(.network, "HTTP \(code) \(url) signedIn=\(account != nil)")
            throw InnerTubeError.http(code)
        }
        let json = J(data: data)
        if let account { Self.noteSessionState(json, account: account) }
        return json
    }

    /// Every authenticated response says whether YouTube still treats the session as signed in,
    /// and carries the account's stable id.
    private static func noteSessionState(_ json: J, account: YouTubeAccount) {
        let params = json.path("responseContext.serviceTrackingParams").findAll("params").flatMap(\.array)
        if params.contains(where: { $0["key"].string == "logged_in" && $0["value"].string == "0" }) {
            AccountSession.shared.markExpired(account.id)
        }
        if account.datasyncId == nil, let id = json.path("responseContext.mainAppWebResponseContext.datasyncId").string {
            AccountSession.shared.updateProfile(account.id, name: nil, handle: nil, avatar: nil,
                                                datasyncId: id.components(separatedBy: "||").first)
        }
    }

    func music(_ endpoint: String, _ body: [String: Any]) async throws -> J {
        let vd = await visitorData()
        var b = body
        b["context"] = ["client": ["clientName": "WEB_REMIX", "clientVersion": Self.webRemixVersion,
                                   "hl": language, "gl": region, "visitorData": vd]]
        return try await post("https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false", body: b, signedInOrigin: "https://music.youtube.com", headers: [
            "User-Agent": Self.browserUA, "Origin": "https://music.youtube.com", "Referer": "https://music.youtube.com/",
            "X-Goog-Visitor-Id": vd, "X-YouTube-Client-Name": "67", "X-YouTube-Client-Version": Self.webRemixVersion,
        ])
    }

    /// `anonymous` sends the request without the signed-in account (public pages that the account's
    /// own view of returns empty).
    func web(_ endpoint: String, _ body: [String: Any], anonymous: Bool = false, market: VideoMarket? = nil) async throws -> J {
        let vd = await visitorData()
        var b = body
        b["context"] = ["client": ["clientName": "WEB", "clientVersion": Self.webVersion,
                                   "hl": market?.language ?? language, "gl": market?.region ?? region, "visitorData": vd]]
        return try await post("https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false", body: b,
                              signedInOrigin: anonymous ? nil : "https://www.youtube.com", headers: [
            "User-Agent": Self.browserUA, "Origin": "https://www.youtube.com", "Referer": "https://www.youtube.com/",
            "X-Goog-Visitor-Id": vd, "X-YouTube-Client-Name": "1", "X-YouTube-Client-Version": Self.webVersion,
        ])
    }

    // MARK: Player

    /// One `/player` client identity. A stream URL is bound to the client that resolved it (its `c=`),
    /// and googlevideo can refuse a fetch whose User-Agent belongs to another client.
    nonisolated struct PlayerClient: Sendable {
        var name: String, version: String, id: String, userAgent: String
        var fields: [String: Any & Sendable]
        var sendsNonce = false
    }

    /// The same identity as NewPipe's (`NewPipeClients.visionOS`), asked under the shared visitorData.
    static let visionOS = PlayerClient(name: NewPipeClients.visionOS.name, version: NewPipeClients.visionOS.version,
                                       id: NewPipeClients.visionOS.id, userAgent: NewPipeClients.visionOS.userAgent,
                                       fields: NewPipeClients.visionOS.fields, sendsNonce: true)
    static let iosUA = "com.google.ios.youtube/21.02.3 (iPhone16,2; U; CPU iOS 18_1_0 like Mac OS X)"
    static let iOSClient = PlayerClient(name: "IOS", version: "21.02.3", id: "5", userAgent: iosUA, fields: [
        "deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.1.0.22B83",
    ])
    static let androidVRUA = "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
    static let androidVR = PlayerClient(name: "ANDROID_VR", version: "1.65.10", id: "28", userAgent: androidVRUA, fields: [
        "androidSdkVersion": 32, "deviceMake": "Oculus", "deviceModel": "Quest 3", "osName": "Android", "osVersion": "12L",
    ])

    /// The User-Agent a fetch of `url` must send: the one of the client named in its `c=`.
    static func userAgent(for url: URL) -> String {
        let c = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "c" }?.value
        switch c {
        case "WEB": return browserUA
        case "IOS": return iosUA
        case "ANDROID_VR": return androidVRUA
        default: return visionUA
        }
    }

    nonisolated enum StreamPurpose: Sendable {
        case audio, video, hls, audioDownload, videoDownload

        func accepts(_ info: StreamInfo) -> Bool {
            switch self {
            case .audio, .videoDownload: info.audioURL != nil || info.hlsURL != nil
            case .video:
                info.hlsURL != nil || info.progressiveURL != nil || Self.hasNativePair(info)
            case .hls: info.hlsURL != nil
            case .audioDownload: info.audioURL != nil
            }
        }

        private static func hasNativePair(_ info: StreamInfo) -> Bool {
            guard !info.isLive else { return false }
            let tracks = AdaptiveHLS.choose(info.adaptiveFormats)
            return !tracks.video.isEmpty && !tracks.audio.isEmpty
        }

        // The tail request validates the standalone audio file. Video uses a
        // different resource (HLS or muxed MP4), even when audioURL is present.
        var checksTail: Bool { self == .audio }
    }

    static let nativeFallbacks = [androidVR, iOSClient]
    private let verifiedVisitor = Mutex<String?>(nil)

    /// Streams for a video, as the Android app resolves them (`AudioStreamResolver`, `VideoStreamResolver`):
    /// 1. visionOS under the current visitorData, then again under a fresh one (a refused token reads as
    ///    "This video is unavailable");
    /// 2. NewPipe Extractor's chain (`NewPipeClients`), each client under an identity minted for it,
    ///    bounded by `NewPipeClients.budget`;
    /// 3. ANDROID_VR and IOS as the last resort (their URLs are often cut off after about 1 MB).
    /// Surface a refusal from the player without deriving a country from visitor data.
    /// `quick` asks visionOS once, for probing alternates where a refusal is the expected answer.
    @concurrent func player(videoId: String, purpose: StreamPurpose = .audio, quick: Bool = false) async throws -> StreamInfo {
        if quick, visitor.withLock({ $0.probesPausedUntil > Date.now }) { throw InnerTubeError.noStream }
        let scope = streamScope
        var lastError: Error = InnerTubeError.noStream
        func attempt(_ client: PlayerClient, freshToken: Bool) async throws -> StreamInfo? {
            try Task.checkCancellation()
            let vd = await visitorData(forceNew: freshToken)
            do {
                let root: J
                var playbackNonce: String?
                if !freshToken && client.name == Self.visionOS.name && (purpose == .video || purpose == .hls) {
                    let np = NewPipeClients.visionOS
                    let nonce = NewPipeClients.nonce(16)
                    playbackNonce = nonce
                    root = try await post(NewPipeClients.playerURL(videoId: videoId, t: NewPipeClients.nonce(12)),
                        body: NewPipeClients.playerBody(np, videoId: videoId, cpn: nonce, visitorData: vd, hl: language, gl: region),
                        headers: NewPipeClients.headers(np))
                } else {
                    root = try await player(videoId: videoId, client: client, visitorData: vd)
                }
                let status = root.path("playabilityStatus.status").string ?? ""
                guard status == "OK" || status.isEmpty else {
                    let reason = Self.refusal(root, status: status)
                    if RemovedVideo.matches(reason) { throw RemovedVideo() }
                    lastError = InnerTubeError.unplayable(reason)
                    if let challenge = PlaybackVerification.challenge(root) {
                        pauseProbes(scope)
                        throw challenge
                    }
                    logRefusal(client.name, videoId: videoId, status: status, root: root)
                    return nil
                }
                var info = Self.parseStream(root)
                if let playbackNonce { info = NewPipeClients.stampingCPN(info, cpn: playbackNonce) }
                guard (quick && purpose == .video ? info.hlsURL != nil || info.progressiveURL != nil : purpose.accepts(info)) else { lastError = InnerTubeError.noStream; return nil }
                // As upstream vets a visionOS identity (StreamProbe): about one token in five is served only
                // the opening minute, then 403, so the song stalls. A refused tail moves on to the next try.
                if !quick, purpose.checksTail, client.name == Self.visionOS.name, let audio = info.audioURL,
                   !verifiedVisitor.withLock({ $0 == vd }), let playable = await servesLastByte(audio) {
                    if playable {
                        if !vd.isEmpty { verifiedVisitor.withLock { $0 = vd } }
                    } else {
                        AppLog.event(.player, "player \(client.name) \(videoId): cut off after the opening")
                        lastError = InnerTubeError.noStream
                        return nil
                    }
                }
                AppLog.event(.player, "player \(client.name) \(videoId): OK hls=\(info.hlsURL != nil) audio=\(info.audioURL != nil) mp4=\(info.progressiveURL != nil) adaptive=\(info.adaptiveFormats.count)")
                return info
            } catch {
                // A closed watch page cancels the load: don't try the remaining clients for it.
                if error is RemovedVideo || error is PlaybackVerification || Self.isCancellation(error) { throw error }
                AppLog.error(.player, "player \(client.name) \(videoId) failed", error)
                lastError = error
                return nil
            }
        }
        let first: [(PlayerClient, Bool)] = quick ? [(Self.visionOS, false)] : [(Self.visionOS, false), (Self.visionOS, true)]
        for (client, fresh) in first {
            if let info = try await attempt(client, freshToken: fresh) { return info }
        }
        if !quick {
            try Task.checkCancellation()
            let (info, error) = await newPipe(videoId: videoId, purpose: purpose)
            if let info { return info }
            try Task.checkCancellation()
            // A refusal keeps its reason for the message; a timeout or a cut-off stream says nothing new.
            if let removed = error as? RemovedVideo { throw removed }
            if let challenge = error as? PlaybackVerification {
                pauseProbes(scope)
                throw challenge
            }
            if let error, case InnerTubeError.unplayable = error { lastError = error }
            for client in Self.nativeFallbacks {
                if let info = try await attempt(client, freshToken: false) { return info }
            }
        }
        throw lastError
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private func logRefusal(_ name: String, videoId: String, status: String, root: J) {
        AppLog.event(.player, "player \(name) \(videoId): \(status)")
        playbackLog.info("player \(name, privacy: .public) \(videoId, privacy: .public): \(status, privacy: .public) hl=\(self.language, privacy: .public) gl=\(self.region, privacy: .public) reason=\(root.path("playabilityStatus.reason").string ?? "", privacy: .public) sub=\(root.path("playabilityStatus.errorScreen.playerErrorMessageRenderer.subreason").text ?? "", privacy: .public)")
    }

    // MARK: NewPipe chain

    /// Step 2 of `player(videoId:)`: NewPipe's clients, waited on for at most `NewPipeClients.budget`.
    /// Past it the chain is cancelled and the last-resort clients get their turn.
    private func newPipe(videoId: String, purpose: StreamPurpose) async -> (StreamInfo?, Error?) {
        let deadline = ContinuousClock.now + NewPipeClients.budget
        return await withTaskGroup(of: (StreamInfo?, Error?)?.self) { group in
            group.addTask { await self.newPipeChain(videoId: videoId, purpose: purpose) }
            group.addTask {
                try? await Task.sleep(until: deadline)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            if let first { return first }
            if !Task.isCancelled {
                AppLog.event(.player, "player NEWPIPE \(videoId): over its \(NewPipeClients.budget) budget")
                playbackLog.info("player NEWPIPE \(videoId, privacy: .public): over budget")
            }
            return (nil, nil)
        }
    }

    private func pauseProbes(_ scope: StreamScope) {
        visitor.withLock { state in
            if state.generation == scope.generation { state.probesPausedUntil = Date.now.addingTimeInterval(600) }
        }
    }

    private func newPipeChain(videoId: String, purpose: StreamPurpose) async -> (StreamInfo?, Error?) {
        var lastError: Error?
        for client in NewPipeClients.chain {
            if Task.isCancelled { break }
            let name = "NEWPIPE-\(client.name)"
            let headers = NewPipeClients.headers(client)
            do {
                let minted = try await post(NewPipeClients.visitorURL(client),
                                            body: NewPipeClients.visitorBody(client, hl: language, gl: region), headers: headers)
                guard let vd = NewPipeClients.visitorData(from: minted) else {
                    AppLog.event(.player, "player \(name) \(videoId): no visitorData")
                    lastError = InnerTubeError.empty
                    continue
                }
                let cpn = NewPipeClients.nonce(16)
                let root = try await post(NewPipeClients.playerURL(videoId: videoId, t: NewPipeClients.nonce(12)),
                                          body: NewPipeClients.playerBody(client, videoId: videoId, cpn: cpn, visitorData: vd, hl: language, gl: region),
                                          headers: headers)
                let status = root.path("playabilityStatus.status").string ?? ""
                guard status == "OK" || status.isEmpty else {
                    let reason = Self.refusal(root, status: status)
                    if RemovedVideo.matches(reason) { return (nil, RemovedVideo()) }
                    lastError = InnerTubeError.unplayable(reason)
                    if let challenge = PlaybackVerification.challenge(root) { return (nil, challenge) }
                    logRefusal(name, videoId: videoId, status: status, root: root)
                    continue
                }
                let info = NewPipeClients.stampingCPN(Self.parseStream(root), cpn: cpn)
                guard purpose.accepts(info) else {
                    AppLog.event(.player, "player \(name) \(videoId): OK but no plain URL")
                    lastError = InnerTubeError.noStream
                    continue
                }
                // A refused identity is served the opening of the file and then 403: ask for the last byte
                // so such a URL is never handed to the player.
                if purpose.checksTail, let audio = info.audioURL, await servesLastByte(audio) == false {
                    AppLog.event(.player, "player \(name) \(videoId): stream cut off (last byte 403)")
                    playbackLog.info("player \(name, privacy: .public) \(videoId, privacy: .public): stream cut off")
                    lastError = InnerTubeError.noStream
                    continue
                }
                AppLog.event(.player, "player \(name) \(videoId): OK hls=\(info.hlsURL != nil) audio=\(info.audioURL != nil) mp4=\(info.progressiveURL != nil) adaptive=\(info.adaptiveFormats.count)")
                playbackLog.info("player \(name, privacy: .public) \(videoId, privacy: .public): OK")
                return (info, nil)
            } catch {
                if Self.isCancellation(error) { break }
                AppLog.error(.player, "player \(name) \(videoId) failed", error)
                lastError = error
            }
        }
        return (nil, lastError)
    }

    /// Whether googlevideo serves the stream's last byte: true on 206, false on 403, nil when the URL
    /// can't say (`NewPipeClients.lastByteOffset`) or the answer was anything else.
    @concurrent func servesLastByte(_ url: URL) async -> Bool? {
        guard MediaNetwork.isYouTube(url), let offset = NewPipeClients.lastByteOffset(url) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(Self.userAgent(for: url), forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=\(offset)-\(offset)", forHTTPHeaderField: "Range")
        request.timeoutInterval = 6
        guard let (bytes, response) = try? await session.bytes(for: request) else { return nil }
        // Only the status matters, even if the origin ignores the Range header.
        defer { bytes.task.cancel() }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 206: return true
        case 403: return false
        default: return nil
        }
    }

    /// A muxed MP4 (itag 18, 360p) for when HLS can't play: ANDROID_VR returns one, visionOS and IOS
    /// don't. A fresh upload whose HLS playlists still answer 404 plays this way until YouTube finishes.
    @concurrent func progressiveStream(videoId: String) async -> URL? {
        let vd = await visitorData()
        guard let root = try? await player(videoId: videoId, client: Self.androidVR, visitorData: vd),
              (root.path("playabilityStatus.status").string ?? "OK") == "OK" else { return nil }
        return Self.parseStream(root).progressiveURL
    }

    /// Visitor data is opaque. Give the reason YouTube actually supplied for this item.
    static func refusal(_ root: J, status: String) -> String {
        let playability = root["playabilityStatus"]
        let message = playability.path("errorScreen.playerErrorMessageRenderer")
        let panel = playability.path("errorScreen.playerInterstitialRenderer.content.interstitialViewModel")
        let reason = playability["reason"].string ?? message["reason"].text ?? panel["title"].text ?? status
        let description = message["subreason"].text ?? panel["description"].text
        guard let detail = description?.trimmingCharacters(in: .whitespacesAndNewlines),
              !detail.isEmpty, !reason.contains(detail) else { return reason }
        return reason + "\n" + detail
    }

    private func player(videoId: String, client: PlayerClient, visitorData vd: String) async throws -> J {
        var context: [String: Any] = client.fields
        context["clientName"] = client.name
        context["clientVersion"] = client.version
        context["hl"] = language
        context["gl"] = region
        context["utcOffsetMinutes"] = 0
        context["visitorData"] = vd
        var body: [String: Any] = [
            "videoId": videoId, "context": ["client": context],
            "contentCheckOk": true, "racyCheckOk": true,
        ]
        if client.sendsNonce {
            body["contentPlaybackNonce"] = NewPipeClients.nonce(16)
            body["t"] = NewPipeClients.nonce(12)
        }
        return try await post("https://youtubei.googleapis.com/youtubei/v1/player?key=\(Self.apiKey)&prettyPrint=false", body: body, headers: [
            "User-Agent": client.userAgent, "X-Goog-Api-Format-Version": "2", "X-YouTube-Client-Name": client.id,
            "X-YouTube-Client-Version": client.version, "Origin": "https://www.youtube.com", "X-Goog-Visitor-Id": vd,
        ])
    }

    /// A caption track's URL asking for WebVTT. Some clients' base URLs (ANDROID_VR) already carry
    /// `fmt=srv3`, and with a second `fmt` appended YouTube keeps the first and answers XML, which
    /// parses to no cues at all: replace the format instead of appending one.
    static func captionURL(_ base: String) -> URL? {
        guard var components = URLComponents(string: base) else { return nil }
        var items = (components.percentEncodedQueryItems ?? []).filter { $0.name != "fmt" }
        items.append(URLQueryItem(name: "fmt", value: "vtt"))
        components.percentEncodedQueryItems = items
        return components.url
    }

    static func parseStream(_ root: J) -> StreamInfo {
        let sd = root["streamingData"]
        let adaptive = sd["adaptiveFormats"].array
        let muxed = sd["formats"].array
        let formats = adaptive + muxed
        func usable(_ row: J) -> Bool { MediaNetwork.streamURL(row["url"].string) != nil }
        /// Among a dubbed video's audio formats the original is the one marked default; YouTube
        /// lists the dubs first, so taking the first matching itag would play a dub.
        func preferred(_ matching: [J]) -> J? {
            matching.first { $0.path("audioTrack.audioIsDefault").bool == true } ?? matching.first
        }
        func audio(_ itag: Int) -> J? { preferred(formats.filter { $0["itag"].int == itag && usable($0) }) }
        let high = audio(140) ?? preferred(formats.filter { ($0["mimeType"].string ?? "").hasPrefix("audio/mp4") && usable($0) })
        let low = audio(139) ?? high
        // A progressive MP4 (usually itag 18, 360p) if HLS is blocked by the network/CDN.
        let progressive = muxed
            .filter { ($0["mimeType"].string ?? "").hasPrefix("video/mp4") && usable($0) }
            .max { ($0["height"].int ?? 0) < ($1["height"].int ?? 0) }
        let details = root["videoDetails"]
        let captions = root.path("captions.playerCaptionsTracklistRenderer.captionTracks").array.compactMap { t -> CaptionTrack? in
            guard let base = t["baseUrl"].string, let url = captionURL(base), MediaNetwork.isYouTube(url) else { return nil }
            return CaptionTrack(isAutoGenerated: t["kind"].string == "asr", language: t["languageCode"].string ?? "",
                                name: t["name"].text ?? "", url: url)
        }
        return StreamInfo(
            audioURL: high?["url"].string.flatMap(URL.init(string:)),
            lowAudioURL: low?["url"].string.flatMap(URL.init(string:)),
            hlsURL: MediaNetwork.streamURL(sd["hlsManifestUrl"].string),
            title: details["title"].string ?? "",
            author: details["author"].string ?? "",
            duration: details["lengthSeconds"].double ?? 0,
            loudnessDb: high?["loudnessDb"].double,
            isLive: details["isLiveContent"].bool == true && (details["isLive"].bool ?? false),
            thumbnail: details["thumbnail"].bestThumbnail,
            captions: captions,
            originalAudioLanguage: formats.first { $0.path("audioTrack.audioIsDefault").bool == true }?
                .path("audioTrack.id").string?.components(separatedBy: ".").first,
            progressiveURL: progressive?["url"].string.flatMap(URL.init(string:)),
            adaptiveFormats: adaptive.compactMap(AdaptiveFormat.init)
        )
    }
}

/// One `streamingData.adaptiveFormats` entry that carries a plain `url` (visionOS resolves them):
/// a video-only or audio-only file, with where its init section and segment index (`sidx`) are.
/// `AdaptiveHLS` turns these into an HLS stream when YouTube's own HLS isn't playable yet.
nonisolated struct AdaptiveFormat: Hashable, Sendable {
    /// An inclusive byte range, as YouTube gives `initRange` and `indexRange`.
    nonisolated struct ByteRange: Hashable, Sendable {
        var start: Int64
        var end: Int64
        var length: Int64 { end - start + 1 }
    }

    nonisolated struct AudioTrack: Hashable, Sendable {
        /// `ar.4`, `en-US.10`: the language tag, then YouTube's own number.
        var id: String
        var displayName: String
        var isDefault: Bool
        var isAutoDubbed: Bool
        var language: String { id.components(separatedBy: ".").first ?? id }
    }

    var itag: Int
    var url: URL
    /// `video/mp4`, `audio/webm`, ... without the codecs parameter.
    var mimeType: String
    /// The `codecs` parameter of the MIME type (`avc1.4D401F`, `mp4a.40.2`, `vp9`).
    var codecs: String
    var bitrate: Int
    var averageBitrate: Int?
    var width: Int?
    var height: Int?
    var fps: Int?
    var initRange: ByteRange?
    var indexRange: ByteRange?
    var contentLength: Int64?
    var approxDurationMs: Int64?
    var audioTrack: AudioTrack?

    var isVideo: Bool { mimeType.hasPrefix("video/") }
    var isAudio: Bool { mimeType.hasPrefix("audio/") }

    init(itag: Int, url: URL, mimeType: String, codecs: String, bitrate: Int, averageBitrate: Int? = nil,
         width: Int? = nil, height: Int? = nil, fps: Int? = nil, initRange: ByteRange? = nil, indexRange: ByteRange? = nil,
         contentLength: Int64? = nil, approxDurationMs: Int64? = nil, audioTrack: AudioTrack? = nil) {
        self.itag = itag; self.url = url; self.mimeType = mimeType; self.codecs = codecs
        self.bitrate = bitrate; self.averageBitrate = averageBitrate
        self.width = width; self.height = height; self.fps = fps
        self.initRange = initRange; self.indexRange = indexRange
        self.contentLength = contentLength; self.approxDurationMs = approxDurationMs
        self.audioTrack = audioTrack
    }

    /// Nil for an entry without a plain `url` (a signature cipher) or without an itag.
    init?(_ j: J) {
        guard let itag = j["itag"].int, let url = MediaNetwork.streamURL(j["url"].string) else { return nil }
        let full = j["mimeType"].string ?? ""
        let parts = full.split(separator: ";", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
        var codecs = ""
        if parts.count > 1, let r = parts[1].range(of: "codecs=") {
            codecs = parts[1][r.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        }
        func range(_ node: J) -> ByteRange? {
            guard let a = node["start"].string.flatMap({ Int64($0) }), let b = node["end"].string.flatMap({ Int64($0) }), b >= a else { return nil }
            return ByteRange(start: a, end: b)
        }
        let track = j["audioTrack"]
        self.init(
            itag: itag, url: url, mimeType: parts.first ?? "", codecs: codecs,
            bitrate: j["bitrate"].int ?? 0, averageBitrate: j["averageBitrate"].int,
            width: j["width"].int, height: j["height"].int, fps: j["fps"].int,
            initRange: range(j["initRange"]), indexRange: range(j["indexRange"]),
            contentLength: j["contentLength"].string.flatMap { Int64($0) },
            approxDurationMs: j["approxDurationMs"].string.flatMap { Int64($0) },
            audioTrack: track.exists ? AudioTrack(id: track["id"].string ?? "", displayName: track["displayName"].string ?? "",
                                                  isDefault: track["audioIsDefault"].bool ?? false,
                                                  isAutoDubbed: track["isAutoDubbed"].bool ?? false) : nil
        )
    }
}
