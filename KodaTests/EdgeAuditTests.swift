import Foundation
import Testing
import UIKit
@testable import Koda

/// The Cast proxy's Host header: the client writes it, and the host ends up in every URI of a rewritten
/// playlist. An unparseable one used to make `proxyURL`'s `URL(string:)` fail and its force unwrap crash.
@Suite struct CastProxyHostHeaderTests {
    @Test func keepsRealHosts() {
        #expect(CastProxyServer.split(hostHeader: "192.168.1.5:50123", fallbackPort: 1) == ("192.168.1.5", 50123))
        #expect(CastProxyServer.split(hostHeader: "[fe80::1]:8080", fallbackPort: 1) == ("fe80::1", 8080))
        #expect(CastProxyServer.split(hostHeader: "[fe80::1%en0]", fallbackPort: 7) == ("fe80::1%en0", 7))
        #expect(CastProxyServer.split(hostHeader: "living-room.local", fallbackPort: 7) == ("living-room.local", 7))
        #expect(CastProxyServer.split(hostHeader: "", fallbackPort: 7) == ("127.0.0.1", 7))
    }

    @Test(arguments: ["evil host", "<script>", "%zz", "[zz", "x/y:80", "a#b", "a\u{0}b", "[]:80", "ｈｏｓｔ", "fe80::1%"])
    func replacesHostsThatWouldNotParse(_ header: String) {
        let (host, _) = CastProxyServer.split(hostHeader: header, fallbackPort: 9)
        #expect(host == "127.0.0.1")
    }

    @Test func proxyURLNeverFailsWhateverTheHost() {
        let server = CastProxyServer()
        defer { server.stop() }
        let upstream = URL(string: "https://rr1---sn-x.googlevideo.com/videoplayback/goap/seg.ts")!
        for host in ["evil host", "<x>", "%zz", "192.168.1.5", "fe80::1%en0"] {
            let url = server.proxyURL(upstream, resource: .segment, host: host, port: 5000)  // used to trap for the first three
            #expect(url.port == 5000 && url.path.hasSuffix(".aac"))
        }
    }

    /// End to end: a raw request with a hostile Host header gets a playlist whose URIs point at loopback.
    @Test func playlistRequestWithHostileHostHeader() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EdgeAuditPlaylistStub.self]
        let server = CastProxyServer(configuration: config)
        defer { server.stop() }
        let port = try await server.start()
        let url = server.playlistURL(for: URL(string: "https://manifest.googlevideo.com/api/manifest/hls_playlist/x/index.m3u8")!,
                                     host: "127.0.0.1", port: port)
        let path = url.path
        let response = try await Task.detached {
            try Self.rawRequest(port: port, "GET \(path) HTTP/1.1\r\nHost: evil host\r\nConnection: close\r\n\r\n")
        }.value
        #expect(response.hasPrefix("HTTP/1.1 200"))
        let uris = response.components(separatedBy: "\n").filter { $0.hasPrefix("http") }
        #expect(uris.count == 2)
        #expect(uris.allSatisfy { $0.hasPrefix("http://127.0.0.1:\(port)/") })
    }

    /// One request over a plain socket (URLSession won't send a Host header like this), read to the end.
    nonisolated static func rawRequest(port: UInt16, _ request: String) throws -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { throw POSIXError(.ECONNREFUSED) }
        let bytes = Array(request.utf8)
        _ = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = recv(fd, &buffer, buffer.count, 0)
            if n <= 0 { break }
            response.append(contentsOf: buffer[0..<n])
        }
        return String(decoding: response, as: UTF8.self)
    }
}

/// googlevideo for the test above: a media playlist with two segments.
nonisolated final class EdgeAuditPlaylistStub: URLProtocol, @unchecked Sendable {
    static let playlist = Data("""
    #EXTM3U
    #EXT-X-TARGETDURATION:5
    #EXTINF:5.0,
    https://rr1---sn-x.googlevideo.com/videoplayback/govp/seg1.ts
    #EXTINF:5.0,
    https://rr1---sn-x.googlevideo.com/videoplayback/govp/seg2.ts
    #EXT-X-ENDLIST
    """.utf8)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix("googlevideo.com") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/vnd.apple.mpegurl"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.playlist)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// CarPlay covers are read and decoded off the main actor now; the result is unchanged: a small copy, cached.
@Suite struct CarPlayArtworkAuditTests {
    @MainActor @Test func coverFromAFileIsShrunkAndCached() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let png = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 600), format: format).pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 600))
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("carplay-cover-\(UUID().uuidString).png")
        try png.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(CarPlayArtwork.cached(file) == nil)
        let image = try #require(await CarPlayArtwork.image(file))
        #expect(max(image.size.width, image.size.height) <= 300)
        #expect(CarPlayArtwork.cached(file) === image)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-cover-\(UUID().uuidString).png")
        #expect(await CarPlayArtwork.image(missing) == nil)
    }
}
