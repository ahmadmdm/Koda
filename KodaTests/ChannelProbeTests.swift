import Foundation
import Testing
@testable import Koda

/// Live probe (network), on demand: /tmp/koda-probe-channel holds a channel id.
@Suite struct ChannelProbeTests {
    nonisolated static var channelID: String? {
        (try? String(contentsOfFile: "/tmp/koda-probe-channel", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @Test(.enabled(if: channelID != nil)) func probe() async throws {
        let id = try #require(Self.channelID)
        let (page, tab, content) = try await VideoAPI.channel(id)
        var lines = ["name=\(page.name) tabs=\(page.tabs.map { "\($0.kind)" }) default=\(String(describing: tab?.kind))",
                     "videos=\(content.videos.count) shorts=\(content.videos.filter(\.isShort).count) playlists=\(content.playlists.count) continuation=\(content.continuation != nil)"]
        lines += content.videos.prefix(3).map { "  \($0.id) \($0.title.prefix(40))" }
        try? lines.joined(separator: "\n").write(toFile: "/tmp/koda-probe-channel-report.txt", atomically: true, encoding: .utf8)
    }
}
