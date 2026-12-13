import Foundation
import Testing
@testable import Koda

/// The install server's app key: `OTAKey.txt` in the bundle (written there when the server signs a build),
/// sent as `X-OTA-Key` to `/api/latest`; without it the update check is the plain request it always was.
@MainActor
@Suite struct UpdateCheckerKeyTests {
    /// The shape the server writes: 32 random bytes as URL-safe base64.
    nonisolated static let key = "Zx3_k-9QnB0vLr2TwYc8HsUe4JmPaKdGf6NiOqXyVb1"

    // MARK: Reading the key

    @Test func parsesTheKeyAsTheServerWritesIt() {
        #expect(UpdateChecker.parseKey(Data(Self.key.utf8)) == Self.key)
        #expect(UpdateChecker.parseKey(Data("\n  \(Self.key)\r\n".utf8)) == Self.key)
    }

    @Test func rejectsAnythingElse() {
        let bad: [Data] = [
            Data(),
            Data(" \n\t".utf8),
            Data("too-short".utf8),
            Data("a key with spaces inside it is not a key".utf8),
            Data("\(Self.key)\nsecond line".utf8),
            Data(String(repeating: "a", count: 300).utf8),
            Data("مفتاح-غير-صالح-للاستخدام-إطلاقًا".utf8),
            Data([0xFF, 0xFE, 0x00, 0x41, 0x42]),
        ]
        for data in bad {
            #expect(UpdateChecker.parseKey(data) == nil)
        }
    }

    @Test func readsOTAKeyFromTheBundle() throws {
        let fm = FileManager.default
        let withKey = fm.temporaryDirectory.appendingPathComponent("UpdateCheckerKey-\(UUID().uuidString).bundle")
        let withoutKey = fm.temporaryDirectory.appendingPathComponent("UpdateCheckerKey-\(UUID().uuidString).bundle")
        for dir in [withKey, withoutKey] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        defer { for dir in [withKey, withoutKey] { try? fm.removeItem(at: dir) } }
        try Data("\(Self.key)\n".utf8).write(to: withKey.appendingPathComponent("OTAKey.txt"))

        #expect(UpdateChecker.bundledKey(in: try #require(Bundle(url: withKey))) == Self.key)
        #expect(UpdateChecker.bundledKey(in: try #require(Bundle(url: withoutKey))) == nil)
    }

    @Test func buildsFromXcodeCarryNoKey() {
        // Only the install server adds OTAKey.txt; a key file in the project would ship in every build.
        #expect(UpdateChecker.bundledKey() == nil)
        #expect(UpdateChecker.appKey == nil)
    }

    // MARK: The request

    @Test func requestCarriesTheKeyOnlyWhenThereIsOne() {
        let keyed = UpdateChecker.latestRequest(key: Self.key)
        #expect(keyed.url == UpdateChecker.endpoint)
        #expect(keyed.value(forHTTPHeaderField: "X-OTA-Key") == Self.key)
        #expect(keyed.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(keyed.cachePolicy == .reloadIgnoringLocalCacheData)
        for plain in [UpdateChecker.latestRequest(key: nil), UpdateChecker.latestRequest(key: "")] {
            #expect(plain.url == UpdateChecker.endpoint)
            #expect(plain.value(forHTTPHeaderField: "X-OTA-Key") == nil)
            #expect(plain.value(forHTTPHeaderField: "Accept") == "application/json")
        }
    }

    @Test func fetchSendsTheKeyAndGetsLinksCarryingIt() async throws {
        let update = try #require(await UpdateChecker.fetchLatest(key: Self.key, configuration: Self.stubbed()))
        #expect(update.build == "60")
        #expect(update.manifestURL == "https://tube.clo0.net/b/abc/manifest.plist?k=\(Self.key)")
        #expect(update.installURL?.scheme == "itms-services")
    }

    @Test func withoutAKeyAnAnswerWithoutLinksIsIgnored() async {
        // What the server tells a caller without a key once its transition period is over: the version,
        // but nothing to install. The checker treats it like a failed check (silent, keeps what it had).
        #expect(await UpdateChecker.fetchLatest(key: nil, configuration: Self.stubbed()) == nil)
        let json = #"{"version":"5.4","build":"60","published_at":"2026-12-20T10:00:00Z","notes":null}"#
        #expect(UpdateChecker.decode(Data(json.utf8)) == nil)
    }

    static func stubbed() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [LatestEndpointStub.self]
        return config
    }
}

/// Stands in for `/api/latest`: like the server, it returns download links (carrying the key) only to a
/// request that presents `X-OTA-Key`.
nonisolated final class LatestEndpointStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url == UpdateChecker.endpoint }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        var body: [String: Any] = ["version": "5.4", "build": "60", "published_at": "2026-12-20T10:00:00Z",
                                   "notes": NSNull()]
        if let key = request.value(forHTTPHeaderField: "X-OTA-Key") {
            let manifest = "https://tube.clo0.net/b/abc/manifest.plist?k=\(key)"
            body["manifest_url"] = manifest
            body["itms_url"] = "itms-services://?action=download-manifest&url="
                + (manifest.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "")
        }
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
