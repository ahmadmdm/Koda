import Foundation
import Testing
@testable import Koda

/// The engineering pass over the recent code: the log's queue-side redaction and single read, the
/// off-main snapshot load, one nonce helper, and a duration that can't trap.
@Suite struct ImproveAuditTests {
    private func tempStore() -> (AppLogStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "applog-\(UUID().uuidString)")
        return (AppLogStore(url: dir.appending(path: "log.txt")), dir)
    }

    @Test func messageIsMadeOnTheQueueAndKeptInOrder() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        store.append(category: "net", date: now) { AppLog.redact("HTTP 403 https://x.googlevideo.com/videoplayback?sig=SECRET") }
        store.append(category: "app", message: "plain", date: now)
        let lines = store.lines(last: 10)
        #expect(lines.count == 2)
        #expect(lines.first?.hasSuffix("[net] HTTP 403 https://x.googlevideo.com/videoplayback?…") == true)
        #expect(lines.allSatisfy { !$0.contains("SECRET") })
        #expect(lines.last?.hasSuffix("[app] plain") == true)
    }

    @Test func linesAndExportComeFromOneRead() {
        let (store, dir) = tempStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        for i in 0..<5 { store.append(category: "app", message: "line \(i)") }
        let (lines, export) = store.linesAndExport(last: 3)
        #expect(lines == store.lines(last: 3))
        #expect(lines.map { $0.hasSuffix("line 4") }.last == true)
        #expect(export.hasPrefix("A! diagnostics log"))
        #expect(export.contains("line 0") && export.contains("line 4"))
    }

    @Test func networkEventsShareOneCategory() {
        #expect(AppLog.Category(rawValue: "net") == nil)
        #expect(AppLog.Category(rawValue: "network") == .network)
    }

    @Test func hugeOrBrokenDurationsDoNotTrap() {
        let western = Locale(identifier: "en_US")
        #expect(LocaleDigits.duration(267, locale: western) == "4:27")
        // Past Int.max `Int(_:)` traps; these come from stream and feed metadata.
        #expect(!Double(1e300).formattedDuration.isEmpty)
        #expect(!Double(Int.max).formattedDuration.isEmpty)
        #expect(Double.nan.formattedDuration == 0.formattedDuration)
        #expect(Double(-5).formattedDuration == 0.formattedDuration)
    }

    @Test func nonceUsesYouTubesAlphabet() {
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let n = NewPipeClients.nonce(16)
        #expect(n.count == 16 && n.allSatisfy(allowed.contains))
        // The legacy visionOS client is NewPipe's identity, so its streams take the same User-Agent.
        #expect(InnerTube.visionOS.userAgent == NewPipeClients.visionOS.userAgent)
        #expect(InnerTube.visionOS.version == NewPipeClients.visionOS.version)
        #expect(InnerTube.visionOS.fields.count == NewPipeClients.visionOS.fields.count)
    }

    @Test @MainActor func snapshotLoadsOffTheMainThread() async {
        let store = OfflineStore()
        let videos = (0..<300).map { Video(id: "v\($0)", title: "Video \($0)", channel: "Channel") }
        let saved = SubscriptionsFeedSnapshot.Saved(key: "k", feed: videos, dates: ["v0": .now], date: .now)
        let key = "improve-audit-feed"
        store.save(saved, key: key)
        let loaded = await store.loadInBackground(SubscriptionsFeedSnapshot.Saved.self, key: key)
        #expect(loaded?.feed.map(\.id) == videos.map(\.id))
        #expect(await store.loadInBackground(SubscriptionsFeedSnapshot.Saved.self, key: key + "-missing") == nil)
    }
}
