import Foundation
import Testing
@testable import Koda

@Suite struct AppLogTests {
    // MARK: Redaction

    @Test func urlsKeepOnlyHostAndShortPath() {
        let url = "https://rr3---sn-4g5e6nzz.googlevideo.com/videoplayback?expire=1&ei=abc&ip=10.1.2.3&id=o-AB&itag=140&c=IOS&sig=AOq0QJ8w&lsig=xyz&n=QWE"
        let out = AppLog.redact("load \(url) failed")
        #expect(out == "load https://rr3---sn-4g5e6nzz.googlevideo.com/videoplayback?… failed")
        #expect(!out.contains("sig"))
        #expect(!out.contains("10.1.2.3"))
    }

    @Test func pathSignaturesAndIPsAreDropped() {
        let url = "https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1734567890/ei/xyz/ip/192.168.1.20/sig/AJfQdSswRQIhAKx/file/index.m3u8"
        let out = AppLog.redact(url)
        #expect(out == "https://manifest.googlevideo.com/api/manifest/hls_variant/…")
        #expect(!out.contains("192.168"))
    }

    @Test func tokenParametersAreRedacted() {
        for name in ["k", "t", "g", "key", "token", "sig", "signature", "access_token"] {
            let url = "https://www.youtube.com/youtubei/v1/player?\(name)=SECRET123&prettyPrint=false"
            #expect(!AppLog.redact(url).contains("SECRET123"), "URL with \(name)")
            #expect(AppLog.redact("retry \(name)=SECRET123 later") == "retry \(name)=<redacted> later", "loose \(name)")
        }
        // Words that merely end in a parameter's name are not touched.
        #expect(AppLog.redact("attempt=2 count=3") == "attempt=2 count=3")
    }

    @Test func cookiesAndHeadersAreRedacted() {
        #expect(AppLog.redact("Cookie: SAPISID=abc; __Secure-3PSID=def; PREF=f6=1") == "Cookie: <redacted>")
        #expect(AppLog.redact("Authorization: SAPISIDHASH 123_abcdef") == "Authorization: <redacted>")
        let pairs = AppLog.redact("sent SAPISID=abc __Secure-1PSIDTS=sidts-xyz LOGIN_INFO=AFmmF2 ok")
        #expect(pairs == "sent SAPISID=<redacted> __Secure-1PSIDTS=<redacted> LOGIN_INFO=<redacted> ok")
        #expect(AppLog.redact("token Bearer ya29.a0AfH6SMB") == "token Bearer <redacted>")
    }

    @Test func emailsAndNewlinesAreRedacted() {
        #expect(AppLog.redact("account someone.name+x@gmail.com signed in") == "account <email> signed in")
        #expect(AppLog.redact("a\nb") == "a ⏎ b")
    }

    @Test func fileURLsKeepOnlyTheExtension() {
        #expect(AppLog.redact("file:///var/mobile/Containers/Data/Application/UUID/Documents/My%20Song.m4a") == "file:….m4a")
        #expect(AppLog.host(URL(filePath: "/tmp/a.mp4")) == "file")
        #expect(AppLog.host(URL(string: "http://127.0.0.1:8080/master.m3u8?u=x")) == "127.0.0.1")
    }

    @Test func errorDescriptionsCarryDomainCodeAndHostOnly() {
        let underlying = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [
            NSURLErrorFailingURLErrorKey: URL(string: "https://rr1.googlevideo.com/videoplayback?sig=SECRET")!,
        ])
        let error = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [NSUnderlyingErrorKey: underlying])
        let text = AppLog.describe(error)
        #expect(text == "AVFoundationErrorDomain -11800 ← NSURLErrorDomain -1001 host=rr1.googlevideo.com")
        #expect(AppLog.describe(InnerTubeError.http(403)) == "HTTP 403")
        #expect(AppLog.client(of: URL(string: "https://x.googlevideo.com/videoplayback?c=IOS&sig=1")!) == "IOS")
    }

    // MARK: Ring

    @Test func trimmingKeepsNewestLinesWithinBudgetAndAge() {
        let text = """
        2026-12-01 00:00:00.000 [app] too old
        2026-12-10 00:00:00.000 [app] one
        2026-12-10 00:00:01.000 [app] two
        2026-12-10 00:00:02.000 [app] three

        """
        let all = AppLogStore.trimmed(text, budget: 10_000, cutoff: "2026-12-05 00:00:00.000")
        #expect(all.split(separator: "\n").map { String($0.suffix(5)) } == ["] one", "] two", "three"])
        let lineBytes = "2026-12-10 00:00:02.000 [app] three\n".utf8.count
        let newest = AppLogStore.trimmed(text, budget: lineBytes + 10, cutoff: "2026-12-05 00:00:00.000")
        #expect(newest == "2026-12-10 00:00:02.000 [app] three\n")
    }

    @Test func storeStaysUnderItsSize() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "applog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AppLogStore(url: dir.appending(path: "log.txt"), maxBytes: 4_000)
        let now = Date()
        for i in 0..<500 { store.append(category: "test", message: "event number \(i)", date: now) }
        store.flush()
        let size = try #require(try FileManager.default.attributesOfItem(atPath: dir.appending(path: "log.txt").path)[.size] as? Int)
        #expect(size <= 4_000)
        #expect(store.byteCount == size)
        let lines = store.lines(last: 1_000)
        #expect(lines.last?.hasSuffix("event number 499") == true)
        #expect(lines.count > 50)
        #expect(store.export().contains("event number 499"))
        store.clear()
        #expect(store.lines(last: 10).isEmpty)
        store.append(category: "test", message: "after clear", date: now)
        #expect(store.lines(last: 10).count == 1)
    }

    @Test func oldLinesGoAtTheFirstWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "applog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "log.txt")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("2000-01-01 00:00:00.000 [app] ancient\n".utf8).write(to: file)
        let store = AppLogStore(url: file)
        store.append(category: "app", message: "fresh")
        #expect(store.lines(last: 10).map { $0.hasSuffix("fresh") } == [true])
    }
}
