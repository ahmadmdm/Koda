import Foundation

/// The client chain of NewPipe Extractor v0.26.5 (the version Koda for Android pins), as far as it
/// works without a server and without the player JavaScript.
///
/// What NewPipe does per extraction (`YoutubeStreamExtractor.onFetchPage`, `YoutubeStreamHelper`):
/// each client gets a visitorData minted for it alone (`visitor_id` under that client's own context
/// and User-Agent), then asks `/player` on youtubei.googleapis.com with `t=` and `id=` in the query and
/// a `cpn` in the body, and appends that `cpn` to every stream URL.
/// - ANDROID through `reel/reel_item_watch`: answers OK but, without a poToken, only with formats
///   that carry neither a `url` nor a `signatureCipher` (SABR only), so it gives nothing to play and
///   is not ported.
/// - IOS: off by default in NewPipe (`setFetchIosClient`), ported here as the second try.
/// - VISIONOS: the client whose plain URLs NewPipe actually plays.
/// - WEB: metadata only (`$fields=microformat,…`), never streams.
nonisolated enum NewPipeClients {
    struct Client: Sendable {
        var name: String
        var version: String
        var id: String
        var userAgent: String
        /// `clientScreen`, `platform` and the device fields of NewPipe's `InnertubeClientRequestInfo`.
        var fields: [String: String]
        /// Where its visitorData is minted (NewPipe's `getVisitorDataFromInnertube` endpoint argument).
        var visitorBase: String
    }

    static let wwwBase = "https://www.youtube.com/youtubei/v1/"
    static let gapisBase = "https://youtubei.googleapis.com/youtubei/v1/"

    /// `ClientsConstants.VISIONOS_*`; its User-Agent is `InnerTube.visionUA`, so its URLs keep
    /// fetching with the User-Agent `InnerTube.userAgent(for:)` gives `c=VISIONOS`.
    static let visionOS = Client(
        name: "VISIONOS", version: "1.02", id: "101", userAgent: InnerTube.visionUA,
        fields: ["clientScreen": "WATCH", "platform": "MOBILE", "deviceMake": "Apple",
                 "deviceModel": "RealityDevice14,1", "osName": "visionOS", "osVersion": "25.6.0.23O471"],
        visitorBase: wwwBase)

    /// `ClientsConstants.IOS_*`.
    static let iOS = Client(
        name: "IOS", version: "21.03.2", id: "5",
        userAgent: "com.google.ios.youtube/21.03.2(iPhone16,2; U; CPU iOS 18_7_2 like Mac OS X; GB)",
        fields: ["clientScreen": "WATCH", "platform": "MOBILE", "deviceMake": "Apple",
                 "deviceModel": "iPhone16,2", "osName": "iOS", "osVersion": "18.7.2.22H124"],
        visitorBase: wwwBase)

    /// The order tried, each under a visitorData of its own: visionOS, IOS, and visionOS once more
    /// (a new identity is what clears a refused one) while the budget lasts.
    static let chain: [Client] = [visionOS, iOS, visionOS]

    /// How long playback waits on this step, as Koda for Android's `NEWPIPE_STREAM_BUDGET_MS`.
    static let budget: Duration = .seconds(8)

    /// `cpn` and `t`: random characters from YouTube's nonce alphabet.
    static func nonce(_ count: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        return String((0..<count).map { _ in alphabet.randomElement()! })
    }

    /// NewPipe's `prepareJsonBuilder`: the client, then `request` and `user` as it sends them.
    static func context(_ client: Client, visitorData: String?, hl: String, gl: String) -> [String: Any] {
        var c: [String: Any] = client.fields
        c["clientName"] = client.name
        c["clientVersion"] = client.version
        if let visitorData { c["visitorData"] = visitorData }
        c["hl"] = hl
        c["gl"] = gl
        c["utcOffsetMinutes"] = 0
        return [
            "client": c,
            "request": ["internalExperimentFlags": [Any](), "useSsl": true],
            "user": ["lockedSafetyMode": false],
        ]
    }

    static func visitorURL(_ client: Client) -> String { client.visitorBase + "visitor_id?prettyPrint=false" }

    static func visitorBody(_ client: Client, hl: String, gl: String) -> [String: Any] {
        ["context": context(client, visitorData: nil, hl: hl, gl: gl)]
    }

    static func playerURL(videoId: String, t: String) -> String {
        gapisBase + "player?prettyPrint=false&t=\(t)&id=\(videoId)"
    }

    static func playerBody(_ client: Client, videoId: String, cpn: String, visitorData: String, hl: String, gl: String) -> [String: Any] {
        ["context": context(client, visitorData: visitorData, hl: hl, gl: gl),
         "videoId": videoId, "cpn": cpn, "contentCheckOk": true, "racyCheckOk": true]
    }

    /// NewPipe's `getMobileClientHeaders`.
    static func headers(_ client: Client) -> [String: String] {
        ["User-Agent": client.userAgent, "X-Goog-Api-Format-Version": "2"]
    }

    static func visitorData(from response: J) -> String? {
        response.path("responseContext.visitorData").string.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `url` with `&cpn=` added, as NewPipe's `buildAndAddItagInfoToList` does to every stream URL.
    static func appendingCPN(_ url: URL, cpn: String) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = (components.percentEncodedQueryItems ?? []).filter { $0.name != "cpn" }
        items.append(URLQueryItem(name: "cpn", value: cpn))
        components.percentEncodedQueryItems = items
        return components.url ?? url
    }

    /// Every googlevideo URL of `info` with the request's `cpn`. The HLS manifest is left alone.
    static func stampingCPN(_ info: StreamInfo, cpn: String) -> StreamInfo {
        var info = info
        info.audioURL = info.audioURL.map { appendingCPN($0, cpn: cpn) }
        info.lowAudioURL = info.lowAudioURL.map { appendingCPN($0, cpn: cpn) }
        info.progressiveURL = info.progressiveURL.map { appendingCPN($0, cpn: cpn) }
        info.adaptiveFormats = info.adaptiveFormats.map { var f = $0; f.url = appendingCPN(f.url, cpn: cpn); return f }
        return info
    }

    /// The offset of the last byte of a stream URL worth asking googlevideo about, as Koda for Android's
    /// `StreamProbe.lastByteOffset`: a refused identity is served the first minute or so (about 1 MB)
    /// and then 403 for every later range, so the last byte tells. Nil when the URL states no length
    /// (`clen`) or duration (`dur`), or the stream is short enough to fit inside that opening window.
    static func lastByteOffset(_ url: URL) -> Int64? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        guard let length = value("clen").flatMap({ Int64($0) }), length > 0,
              let duration = value("dur").flatMap({ Double($0) }), duration >= 120 else { return nil }
        return length - 1
    }
}
