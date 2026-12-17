import Foundation
import Network
import os

nonisolated let castLog = Logger(subsystem: "com.koda.ios", category: "cast")

/// A small HTTP server on the iPhone's Wi-Fi address that a Cast receiver fetches media through.
///
/// - `/<token>/m/<url>`: an HLS playlist from googlevideo, fetched with the User-Agent its client needs,
///   rewritten by `HLSPlaylistRewriter` so every URI comes back through here.
/// - `/<token>/s/<url>`: a segment (or init section, key), streamed through as it arrives, with the
///   receiver's `Range` passed on.
/// - `/<token>/f/<id>`: a file on this iPhone (an imported or downloaded song), with `Range` support.
///
/// Every response carries `Access-Control-Allow-Origin: *`: the Default Media Receiver is a web app, and
/// googlevideo's HLS responses have no CORS headers, so it can't load them directly. The random token in
/// every path, and only proxying YouTube's hosts, keep it from being an open proxy on the network.
nonisolated final class CastProxyServer: @unchecked Sendable {
    static let shared = CastProxyServer()

    private let queue = DispatchQueue(label: "com.koda.cast-proxy")
    private let session: URLSession
    /// Segments get their own sessions, one per host: URLSession coalesces HTTP/2 connections
    /// across hosts whose certificate matches, and googlevideo answers the reused connection with
    /// HTTP 421. Separate sessions keep the segment origin's connection to itself.
    private var segmentSessions: [String: URLSession] = [:]
    private let segmentConfiguration: URLSessionConfiguration
    private let token: String
    // State below is only touched on `queue`.
    private var listener: NWListener?
    private var port: UInt16?
    private var waiting: [CheckedContinuation<UInt16, Error>] = []
    private var files: [String: URL] = [:]
    /// Playlists made on the iPhone (`AdaptiveHLS`), served at `/<token>/g/<name>`.
    private var generated: [String: String] = [:]
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// Connections whose request head hasn't arrived yet.
    private var awaitingHead: Set<ObjectIdentifier> = []
    /// Masters the app has already checked (`HLSVariantCheck`), by upstream URL: their missing
    /// playlists, so serving the master doesn't fetch every variant playlist a second time.
    private var checkedMissing: [String: Set<String>] = [:]

    /// False for the loopback proxy the iPhone's own player uses: it keeps every quality.
    private let filtersForCast: Bool

    init(configuration: URLSessionConfiguration = .default, filtersForCast: Bool = true) {
        self.filtersForCast = filtersForCast
        let config = configuration
        config.timeoutIntervalForRequest = 20
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        session = URLSession(configuration: config, delegate: MediaNetwork.cast, delegateQueue: nil)
        segmentConfiguration = config.copy() as? URLSessionConfiguration ?? .ephemeral
        segmentSessions = [:]
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        token = bytes.map { String(format: "%02x", $0) }.joined()
    }

    deinit {
        // The playback proxy is created per video; without this its URLSessions would outlive it.
        session.invalidateAndCancel()
        for segmentSession in segmentSessions.values { segmentSession.invalidateAndCancel() }
    }

    // MARK: Lifecycle

    /// Starts listening on a random port, if not already, and returns the port.
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if let port { continuation.resume(returning: port); return }
                waiting.append(continuation)
                guard listener == nil else { return }
                do {
                    let parameters = NWParameters.tcp
                    parameters.allowLocalEndpointReuse = true
                    let listener = try NWListener(using: parameters, on: .any)
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                    // A stopped or failed listener's last states arrive after its replacement may have
                    // started: only the current one may change `port`.
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard let self, let listener, listener === self.listener else { return }
                        self.listenerChanged(state)
                    }
                    self.listener = listener
                    listener.start(queue: queue)
                } catch {
                    finishWaiting(.failure(error))
                }
            }
        }
    }

    func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
            port = nil
            for c in connections.values { c.cancel() }
            connections = [:]
            awaitingHead = []
            files = [:]
            generated = [:]
            for segmentSession in segmentSessions.values { segmentSession.invalidateAndCancel() }
            segmentSessions = [:]
            // A `start()` still waiting for the stopped listener would otherwise never return.
            finishWaiting(.failure(CancellationError()))
        }
    }

    private func listenerChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            port = listener?.port?.rawValue
            if let port {
                castLog.info("proxy listening on \(port)")
                finishWaiting(.success(port))
            }
        case .failed(let error):
            castLog.error("proxy failed: \(String(describing: error), privacy: .public)")
            listener?.cancel()
            listener = nil
            port = nil
            finishWaiting(.failure(error))
        case .cancelled:
            listener = nil
            port = nil
            finishWaiting(.failure(CancellationError()))
        default:
            break
        }
    }

    private func finishWaiting(_ result: Result<UInt16, Error>) {
        let pending = waiting
        waiting = []
        for c in pending { c.resume(with: result) }
    }

    // MARK: URLs

    /// The URL a receiver on the same network loads `upstream` (a master or media playlist) from.
    func playlistURL(for upstream: URL, host: String, port: UInt16) -> URL {
        proxyURL(upstream, resource: .playlist, host: host, port: port)
    }

    func proxyURL(_ upstream: URL, resource: HLSPlaylistRewriter.Resource, host: String, port: UInt16) -> URL {
        let encoded = Data(upstream.absoluteString.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        // An extension the receiver's player recognises, after the encoded URL.
        let ext = resource == .playlist ? ".m3u8" : Self.segmentExtension(upstream)
        let path = "/\(token)/\(resource.rawValue)/\(encoded)\(ext)"
        // `host` can come from a request's Host header (`split(hostHeader:)` vets it); loopback, which always
        // parses, is the last resort rather than a crash.
        return URL(string: "http://\(Self.hostLiteral(host)):\(port)\(path)") ?? URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    /// Serves a local file at a new URL until the server stops.
    func fileURL(for file: URL, host: String, port: UInt16) -> URL {
        let id = UUID().uuidString.lowercased() + "." + (file.pathExtension.isEmpty ? "bin" : file.pathExtension.lowercased())
        queue.sync { files[id] = file }
        return URL(string: "http://\(Self.hostLiteral(host)):\(port)/\(token)/f/\(id)")!
    }

    /// Serves `playlist`, made on this iPhone, at a new URL until the server stops. Its URIs should
    /// already point back here (`proxyURL`), like a rewritten upstream playlist's.
    func publishPlaylist(_ playlist: String, host: String, port: UInt16) -> URL {
        let name = UUID().uuidString.lowercased() + ".m3u8"
        queue.sync { generated[name] = playlist }
        return URL(string: "http://\(Self.hostLiteral(host)):\(port)/\(token)/g/\(name)")!
    }

    private static func hostLiteral(_ host: String) -> String { host.contains(":") ? "[\(host)]" : host }

    /// YouTube names every HLS segment `seg.ts`, but its audio renditions are packed AAC with an ID3
    /// timestamp (`goap` in the path; video is `govp`). Receivers pick the parser from the extension and
    /// MIME type, so audio is exposed as `.aac` / `audio/aac` and video as `.ts` / `video/mp2t`.
    static func segmentExtension(_ upstream: URL) -> String {
        let path = upstream.path
        if path.contains("/goap/") { return ".aac" }
        if path.hasSuffix(".ts") || path.contains("/govp/") { return ".ts" }
        if path.hasSuffix(".mp4") || path.hasSuffix(".m4s") { return ".mp4" }
        return ""
    }

    static func segmentContentType(_ upstream: URL, fallback: String) -> String {
        switch segmentExtension(upstream) {
        case ".aac": "audio/aac"
        case ".ts": "video/mp2t"
        default: fallback
        }
    }

    static func decodeUpstream(_ component: String) -> URL? {
        var b64 = component
        if let dot = b64.firstIndex(of: ".") { b64 = String(b64[..<dot]) }
        b64 = b64.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 = b64.padding(toLength: (b64.count + 3) / 4 * 4, withPad: "=", startingAt: 0)
        guard let data = Data(base64Encoded: b64), let s = String(data: data, encoding: .utf8) else { return nil }
        return URL(string: s)
    }

    static func isAllowed(_ url: URL) -> Bool {
        MediaNetwork.isCastResource(url)
    }

    /// The iPhone's IPv4 address on Wi-Fi (or wired Ethernet), which a receiver on the network can reach.
    static func lanAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var candidates: [(name: String, address: String)] = []
        for ptr in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let flags = Int32(ptr.pointee.ifa_flags)
            guard let addr = ptr.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: ptr.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            // Link-local addresses aren't reachable from the receiver.
            guard !address.hasPrefix("169.254.") else { continue }
            candidates.append((name, address))
        }
        // en0 is Wi-Fi on an iPhone; then other Ethernet-like interfaces (a USB adapter, the simulator's Mac).
        return candidates.first { $0.name == "en0" }?.address ?? candidates.first { $0.name.hasPrefix("en") }?.address
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                // Handlers run on `queue`, where the table lives.
                self?.connections[id] = nil
                self?.awaitingHead.remove(id)
                if case .failed = state { connection?.cancel() }
            default: break
            }
        }
        connection.start(queue: queue)
        awaitingHead.insert(id)
        // A client that connects and never sends a request would otherwise hold its connection
        // (and a pending receive) until the server stops.
        queue.asyncAfter(deadline: .now() + 30) { [weak self, weak connection] in
            guard let self, self.awaitingHead.remove(id) != nil else { return }
            connection?.cancel()
        }
        receiveHeader(connection, buffer: Data())
    }

    private func receiveHeader(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[..<end.lowerBound], as: UTF8.self)
                self.awaitingHead.remove(ObjectIdentifier(connection))
                self.handle(HTTPRequest(head: head), on: connection)
            } else if error != nil || isComplete || buffer.count > 64 * 1024 {
                connection.cancel()
            } else {
                self.receiveHeader(connection, buffer: buffer)
            }
        }
    }

    struct HTTPRequest {
        var method = "", path = ""
        var headers: [String: String] = [:]
        init(head: String) {
            let lines = head.components(separatedBy: "\r\n")
            let parts = lines.first?.split(separator: " ") ?? []
            if parts.count >= 2 { method = String(parts[0]).uppercased(); path = String(parts[1]) }
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
    }

    private func handle(_ request: HTTPRequest, on connection: NWConnection) {
        if request.method == "OPTIONS" {
            send(connection, status: 204, headers: [:], body: nil)
            return
        }
        guard request.method == "GET" || request.method == "HEAD" else {
            send(connection, status: 405, headers: ["Allow": "GET, HEAD, OPTIONS"], body: nil)
            return
        }
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 3, parts[0] == token else {
            send(connection, status: 404, headers: [:], body: nil)
            return
        }
        let headOnly = request.method == "HEAD"
        castLog.info("proxy \(request.method, privacy: .public) \(parts[1], privacy: .public) range=\(request.headers["range"] ?? "-", privacy: .public) \(Self.decodeUpstream(parts[2])?.lastPathComponent ?? parts[2], privacy: .public)")
        switch parts[1] {
        case "f":
            guard let file = files[parts[2]] else { send(connection, status: 404, headers: [:], body: nil); return }
            serveFile(file, range: request.headers["range"], headOnly: headOnly, on: connection)
        case "g":
            guard let playlist = generated[parts[2]] else { send(connection, status: 404, headers: [:], body: nil); return }
            send(connection, status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl", "Cache-Control": "no-cache"],
                 body: Data(playlist.utf8), headOnly: headOnly)
        case HLSPlaylistRewriter.Resource.playlist.rawValue, HLSPlaylistRewriter.Resource.segment.rawValue:
            guard let upstream = Self.decodeUpstream(parts[2]), Self.isAllowed(upstream) else {
                send(connection, status: 403, headers: [:], body: nil)
                return
            }
            let host = request.headers["host"] ?? ""
            if parts[1] == HLSPlaylistRewriter.Resource.playlist.rawValue {
                // Read the fallback while on `queue`, where `port` lives; the URLSession completion is not.
                servePlaylist(upstream, requestHost: host, fallbackPort: port ?? 0, headOnly: headOnly, on: connection)
            } else {
                streamSegment(upstream, range: request.headers["range"], headOnly: headOnly, on: connection)
            }
        default:
            send(connection, status: 404, headers: [:], body: nil)
        }
    }

    // MARK: Responses

    private static let corsHeaders = [
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, HEAD, OPTIONS",
        "Access-Control-Allow-Headers": "*",
        "Access-Control-Expose-Headers": "Content-Length, Content-Range, Accept-Ranges",
        "Access-Control-Max-Age": "86400",
    ]

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 204: "No Content"
        case 206: "Partial Content"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 416: "Range Not Satisfiable"
        case 502: "Bad Gateway"
        default: HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        }
    }

    private func headerData(status: Int, headers: [String: String]) -> Data {
        var all = Self.corsHeaders
        all["Connection"] = "close"
        for (k, v) in headers { all[k] = v }
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
        for (k, v) in all.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        return Data(head.utf8)
    }

    private func send(_ connection: NWConnection, status: Int, headers: [String: String], body: Data?, headOnly: Bool = false) {
        var headers = headers
        headers["Content-Length"] = String(body?.count ?? 0)
        var data = headerData(status: status, headers: headers)
        if let body, !headOnly { data.append(body) }
        connection.send(content: data, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func upstreamRequest(_ url: URL, range: String? = nil) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue(InnerTube.userAgent(for: url), forHTTPHeaderField: "User-Agent")
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        return request
    }

    /// Tells the proxy what the app's own check of `master` found missing (possibly nothing).
    func useCheckedMissing(_ missing: Set<String>, forMaster master: URL) {
        queue.sync { checkedMissing[master.absoluteString] = missing }
    }

    private func servePlaylist(_ upstream: URL, requestHost: String, fallbackPort: UInt16, headOnly: Bool, on connection: NWConnection) {
        // Rewritten URIs use the address and port the receiver reached this server on.
        let (host, port) = Self.split(hostHeader: requestHost, fallbackPort: fallbackPort)
        session.dataTask(with: upstreamRequest(upstream)) { [weak self] data, response, error in
            guard let self else { return }
            let http = response as? HTTPURLResponse
            guard let data, let http, (200..<300).contains(http.statusCode), let text = String(data: data, encoding: .utf8) else {
                castLog.error("playlist fetch failed: \(http?.statusCode ?? 0) \(String(describing: error), privacy: .public)")
                self.queue.async { self.send(connection, status: 502, headers: [:], body: nil) }
                return
            }
            let base = http.url ?? upstream
            let respond: @Sendable (String) -> Void = { playlist in
                let rewritten = HLSPlaylistRewriter.rewrite(playlist, base: base, filterForCast: self.filtersForCast) { url, resource in
                    self.proxyURL(url, resource: resource, host: host, port: port).absoluteString
                }
                self.queue.async {
                    self.send(connection, status: 200, headers: ["Content-Type": "application/vnd.apple.mpegurl", "Cache-Control": "no-cache"],
                              body: Data(rewritten.utf8), headOnly: headOnly)
                }
            }
            // The phone's own player (not Cast): drop the variants and audio tracks YouTube lists but
            // hasn't made yet (HTTP 404 on a fresh upload), or AVPlayer stalls on the first of them.
            guard !self.filtersForCast, HLSPlaylistRewriter.isMasterPlaylist(text) else { respond(text); return }
            if let known = self.queue.sync(execute: { self.checkedMissing[upstream.absoluteString] }) {
                respond(HLSVariantCheck.removingMissing(text, base: base, missing: known))
                return
            }
            let session = self.session
            Task {
                let missing = await HLSVariantCheck.missing(in: text, base: base, session: session)
                if !missing.isEmpty { castLog.info("playback master: dropping \(missing.count) missing playlist(s)") }
                respond(HLSVariantCheck.removingMissing(text, base: base, missing: missing))
            }
        }.resume()
    }

    static func split(hostHeader: String, fallbackPort: UInt16) -> (String, UInt16) {
        // "192.168.1.5:50123", "[fe80::1]:50123" or just a host.
        var host = hostHeader, port = fallbackPort
        if hostHeader.hasPrefix("["), let close = hostHeader.firstIndex(of: "]") {
            host = String(hostHeader[hostHeader.index(after: hostHeader.startIndex)..<close])
            let rest = hostHeader[hostHeader.index(after: close)...]
            if rest.hasPrefix(":") { port = UInt16(rest.dropFirst()) ?? fallbackPort }
        } else {
            let parts = hostHeader.split(separator: ":")
            if parts.count == 2, let p = UInt16(parts[1]) { (host, port) = (String(parts[0]), p) }
        }
        // The header is the client's to write, and the host goes into every URI of the rewritten playlist:
        // anything but a plain name or address ("a b", "<x>", "%zz", "x/y") made `URL(string:)` fail in
        // `proxyURL`, whose force unwrap then crashed the app.
        return (isPlainHost(host) ? host : "127.0.0.1", port)
    }

    /// A DNS name or IPv4 address (letters, digits, dots, dashes), or an IPv6 literal with an optional zone.
    static func isPlainHost(_ host: String) -> Bool {
        guard !host.isEmpty, host.utf8.count <= 255, host.allSatisfy(\.isASCII) else { return false }
        guard host.contains(":") else { return host.allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" } }
        let parts = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
        return parts[0].allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
            && (parts.count == 1 || (!parts[1].isEmpty && parts[1].allSatisfy { $0.isLetter || $0.isNumber }))
    }

    private func streamSegment(_ upstream: URL, range: String?, headOnly: Bool, on connection: NWConnection) {
        var request = upstreamRequest(upstream, range: range)
        if headOnly { request.httpMethod = "HEAD" }
        let relay = SegmentRelay(connection: connection, queue: queue, headerData: { [weak self] status, headers in
            self?.headerData(status: status, headers: headers) ?? Data()
        })
        let host = upstream.host ?? ""
        let session: URLSession
        if let existing = segmentSessions[host] {
            session = existing
        } else {
            let config = (segmentConfiguration.copy() as? URLSessionConfiguration) ?? .ephemeral
            config.httpMaximumConnectionsPerHost = 6
            let created = URLSession(configuration: config, delegate: MediaNetwork.cast, delegateQueue: nil)
            segmentSessions[host] = created
            session = created
        }
        let task = session.dataTask(with: request)
        task.delegate = relay
        relay.task = task
        task.resume()
    }

    private func serveFile(_ file: URL, range: String?, headOnly: Bool, on connection: NWConnection) {
        guard let handle = try? FileHandle(forReadingFrom: file),
              let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value else {
            send(connection, status: 404, headers: [:], body: nil)
            return
        }
        var start: Int64 = 0, end: Int64 = size - 1, status = 200
        if let range, let parsed = Self.parseRange(range, size: size) {
            (start, end) = parsed
            status = 206
        } else if range != nil {
            send(connection, status: 416, headers: ["Content-Range": "bytes */\(size)"], body: nil)
            try? handle.close()
            return
        }
        var headers = [
            "Content-Type": Self.contentType(forExtension: file.pathExtension),
            "Content-Length": String(max(0, end - start + 1)),
            "Accept-Ranges": "bytes",
        ]
        if status == 206 { headers["Content-Range"] = "bytes \(start)-\(end)/\(size)" }
        connection.send(content: headerData(status: status, headers: headers), completion: .contentProcessed { _ in })
        guard !headOnly, size > 0 else {
            try? handle.close()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            return
        }
        try? handle.seek(toOffset: UInt64(start))
        sendChunks(handle, remaining: end - start + 1, on: connection)
    }

    /// Sends the file a chunk at a time, the next once the last was handed to the network.
    private func sendChunks(_ handle: FileHandle, remaining: Int64, on connection: NWConnection) {
        let chunk = (try? handle.read(upToCount: Int(min(remaining, 256 * 1024)))) ?? Data()
        let left = remaining - Int64(chunk.count)
        let done = chunk.isEmpty || left <= 0
        connection.send(content: chunk, isComplete: done, completion: .contentProcessed { [weak self] error in
            if done || error != nil {
                try? handle.close()
                connection.cancel()
            } else {
                self?.sendChunks(handle, remaining: left, on: connection)
            }
        })
    }

    /// `bytes=a-b`, `bytes=a-` or `bytes=-n` within a file of `size` bytes.
    static func parseRange(_ header: String, size: Int64) -> (Int64, Int64)? {
        guard header.lowercased().hasPrefix("bytes="), size > 0 else { return nil }
        let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let ends = spec.split(separator: "-", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        guard ends.count == 2 else { return nil }
        if ends[0].isEmpty {
            guard let n = Int64(ends[1]), n > 0 else { return nil }
            return (max(0, size - n), size - 1)
        }
        guard let a = Int64(ends[0]), a < size else { return nil }
        // A malformed end (`bytes=0-abc`) is not a request for the whole rest: ignore the range.
        guard !ends[1].isEmpty else { return (a, size - 1) }
        guard let parsed = Int64(ends[1]) else { return nil }
        let b = min(parsed, size - 1)
        return b >= a ? (a, b) : nil
    }

    static func contentType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "m4a", "mp4", "m4b", "aac": ext.lowercased() == "aac" ? "audio/aac" : "audio/mp4"
        case "mp3": "audio/mpeg"
        case "flac": "audio/flac"
        case "wav": "audio/wav"
        case "aif", "aiff": "audio/aiff"
        case "webm", "weba": "audio/webm"
        case "ts": "video/mp2t"
        case "m3u8": "application/vnd.apple.mpegurl"
        default: "application/octet-stream"
        }
    }
}

/// Streams one upstream response to the receiver's connection as it arrives.
nonisolated private final class SegmentRelay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let connection: NWConnection
    let queue: DispatchQueue
    let headerData: (Int, [String: String]) -> Data
    weak var task: URLSessionTask?
    private var sentHeader = false

    init(connection: NWConnection, queue: DispatchQueue, headerData: @escaping (Int, [String: String]) -> Data) {
        self.connection = connection
        self.queue = queue
        self.headerData = headerData
        super.init()
        // The receiver gave up (seeked, changed quality): stop downloading too.
        let previous = connection.stateUpdateHandler
        connection.stateUpdateHandler = { [weak self] state in
            previous?(state)
            switch state {
            case .failed, .cancelled: self?.task?.cancel()
            default: break
            }
        }
    }

    // This task has its own delegate. Apply the same redirect policy as playlist requests.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        MediaNetwork.cast.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                     newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 502
        castLog.info("proxy upstream \(status) \(http?.value(forHTTPHeaderField: "Content-Type") ?? "-", privacy: .public)")
        let upstreamType = http?.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        var headers: [String: String] = ["Content-Type": (dataTask.originalRequest?.url ?? response.url).map { CastProxyServer.segmentContentType($0, fallback: upstreamType) } ?? upstreamType]
        // URLSession undoes a Content-Encoding, so the upstream length only holds without one.
        if http?.value(forHTTPHeaderField: "Content-Encoding") == nil, response.expectedContentLength >= 0 {
            headers["Content-Length"] = String(response.expectedContentLength)
        }
        if let range = http?.value(forHTTPHeaderField: "Content-Range") { headers["Content-Range"] = range }
        if let ranges = http?.value(forHTTPHeaderField: "Accept-Ranges") { headers["Accept-Ranges"] = ranges }
        let head = headerData(status == 200 || status == 206 ? status : 502, headers)
        queue.async { [self] in
            sentHeader = true
            connection.send(content: head, completion: .contentProcessed { _ in })
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async { [self] in connection.send(content: data, completion: .contentProcessed { _ in }) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async { [self] in
            if !sentHeader {
                castLog.error("segment fetch failed: \(String(describing: error), privacy: .public)")
                let head = headerData(502, ["Content-Length": "0"])
                connection.send(content: head, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
                return
            }
            // Close-delimited when the length was unknown; either way the response ends here.
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        }
    }
}
