import Foundation
import Network
import os

nonisolated let losslessLog = Logger(subsystem: "com.koda.ios", category: "lossless")

/// Serves HLS playlists made from a lossless server's DASH manifests to the iPhone's own player,
/// on 127.0.0.1 only.
///
/// AVPlayer has no DASH, but it plays FLAC and ALAC in fragmented MP4 through HLS (`EXT-X-MAP` and
/// the DASH segments listed as they are; verified on the iOS 26 simulator). An HLS playlist has to
/// come over HTTP, so this hands out just the playlist text; every segment URI in it is the
/// server's own absolute address, which AVPlayer fetches directly. A random token in every path
/// keeps other apps on the device from reading the playlists.
nonisolated final class LosslessPlaylistServer: @unchecked Sendable {
    static let shared = LosslessPlaylistServer()

    private let queue = DispatchQueue(label: "com.koda.lossless-playlists")
    private let token: String
    // Only touched on `queue`.
    private var listener: NWListener?
    private var port: UInt16?
    private var waiting: [CheckedContinuation<UInt16, Error>] = []
    private var playlists: [String: String] = [:]
    private var order: [String] = []

    init() {
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        token = bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Publishes `playlist` under `key` and returns the loopback URL the player opens.
    func publish(_ playlist: String, key: String) async throws -> URL {
        let port = try await start()
        let name = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? UUID().uuidString
        queue.sync {
            if playlists[name] == nil { order.append(name) }
            playlists[name] = playlist
            // A few dozen songs' playlists at most: each is a few kilobytes.
            while order.count > 32 { playlists[order.removeFirst()] = nil }
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/\(name).m3u8") else { throw URLError(.badURL) }
        return url
    }

    private func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                if let port { continuation.resume(returning: port); return }
                waiting.append(continuation)
                guard listener == nil else { return }
                do {
                    let parameters = NWParameters.tcp
                    parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
                    let listener = try NWListener(using: parameters)
                    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
                    listener.stateUpdateHandler = { [weak self, weak listener] state in
                        guard let self, let listener else { return }
                        self.queue.async { self.listenerChanged(listener, state) }
                    }
                    self.listener = listener
                    listener.start(queue: queue)
                } catch {
                    fail(error)
                }
            }
        }
    }

    private func listenerChanged(_ changed: NWListener, _ state: NWListener.State) {
        guard changed === listener else { return }
        switch state {
        case .ready:
            guard let value = changed.port?.rawValue else { return }
            port = value
            let resumed = waiting
            waiting = []
            for continuation in resumed { continuation.resume(returning: value) }
        case .failed(let error):
            changed.cancel()
            fail(error)
        case .cancelled:
            if listener === changed { listener = nil; port = nil }
        default: break
        }
    }

    private func fail(_ error: Error) {
        listener = nil
        port = nil
        let failed = waiting
        waiting = []
        for continuation in failed { continuation.resume(throwing: error) }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            guard let self else { connection.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(connection, head: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
            } else if error != nil || complete || buffer.count > 16_384 {
                connection.cancel()
            } else {
                self.receive(connection, buffer: buffer)
            }
        }
    }

    private func respond(_ connection: NWConnection, head: String) {
        let parts = head.split(separator: "\r\n").first?.split(separator: " ") ?? []
        let method = parts.first.map(String.init) ?? ""
        let path = parts.count > 1 ? String(parts[1]).components(separatedBy: "?")[0] : ""
        let components = path.split(separator: "/").map(String.init)
        var status = "404 Not Found"
        var body = Data()
        if (method == "GET" || method == "HEAD"), components.count == 2, components[0] == token, components[1].hasSuffix(".m3u8"),
           let playlist = playlists[String(components[1].dropLast(5))] {
            status = "200 OK"
            body = Data(playlist.utf8)
        }
        var response = "HTTP/1.1 \(status)\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(body.count)\r\n"
        response += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(response.utf8)
        if method != "HEAD" { out.append(body) }
        connection.send(content: out, completion: .contentProcessed { _ in connection.cancel() })
    }
}
