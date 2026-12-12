import AVFoundation
import Foundation
import Testing
@testable import Koda

/// Live probe (network): tries each way the watch page can play one video and reports which work.
/// Run only on demand: KODA_PROBE_VIDEO=<id>.
@Suite(.serialized) struct VideoPathProbeTests {
    nonisolated static var videoID: String? { ProcessInfo.processInfo.environment["KODA_PROBE_VIDEO"] ?? (FileManager.default.fileExists(atPath: "/tmp/koda-probe-video") ? (try? String(contentsOfFile: "/tmp/koda-probe-video", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) : nil) }

    @MainActor static func tryPlay(_ asset: AVURLAsset, label: String) async -> String {
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        for _ in 0..<120 {
            if item.status != .unknown { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        try? await Task.sleep(for: .seconds(4))
        let t = player.currentTime().seconds
        let err = item.error.map { e -> String in let n = e as NSError; return "\(n.domain) \(n.code) \(n.localizedDescription) | \(n.userInfo[NSUnderlyingErrorKey].map { "\($0)" } ?? "")" } ?? "-"
        let log = item.errorLog()?.events.map { "\($0.errorStatusCode) \($0.errorDomain) \($0.errorComment ?? "") \($0.uri ?? "")" }.joined(separator: " || ") ?? ""
        player.pause()
        return "\(label): status=\(item.status.rawValue) t=\(String(format: "%.1f", t)) error=\(err) log=\(log.prefix(300))"
    }

    /// Plays `asset`, then seeks to `seekTo` and checks that it plays on from there too (the far byte
    /// ranges of an adaptive stream).
    @MainActor static func tryPlayAndSeek(_ asset: AVURLAsset, seekTo: Double, label: String) async -> String {
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        for _ in 0..<200 {
            if item.status != .unknown { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        let ready = item.status == .readyToPlay
        try? await Task.sleep(for: .seconds(6))
        let t1 = player.currentTime().seconds
        await player.seek(to: CMTime(seconds: seekTo, preferredTimescale: 600))
        player.play()
        let afterSeek = player.currentTime().seconds
        try? await Task.sleep(for: .seconds(8))
        let t2 = player.currentTime().seconds
        let size = item.presentationSize
        let audio = (try? await asset.loadMediaSelectionGroup(for: .audible))?.options.map(\.displayName).joined(separator: "/") ?? "-"
        let err = item.error.map { e -> String in let n = e as NSError; return "\(n.domain) \(n.code) \(n.localizedDescription)" } ?? "-"
        let log = item.errorLog()?.events.map { "\($0.errorStatusCode) \($0.errorDomain) \($0.errorComment ?? "")" }.joined(separator: " || ") ?? ""
        player.pause()
        let ok = ready && t1 > 3 && t2 > seekTo + 3
        return "\(label): \(ok ? "OK" : "FAIL") ready=\(ready) t=\(String(format: "%.1f", t1)) seek=\(Int(seekTo)) afterSeek=\(String(format: "%.1f", afterSeek)) t2=\(String(format: "%.1f", t2)) size=\(Int(size.width))x\(Int(size.height)) audio=\(audio) error=\(err) log=\(log.prefix(300))"
    }

    nonisolated static var videoIDs: [String] {
        (videoID ?? "").split(whereSeparator: { $0 == "," || $0 == " " || $0 == "\n" }).map(String.init)
    }

    @Test(.enabled(if: videoID != nil)) @MainActor func probe() async throws {
        var reports: [String] = []
        for id in Self.videoIDs { reports.append(try await probe(id)) }
        let text = reports.joined(separator: "\n\n")
        try? text.write(toFile: "/tmp/koda-probe-report.txt", atomically: true, encoding: .utf8)
        print(text)
    }

    @MainActor func probe(_ id: String) async throws -> String {
        let info = try await InnerTube.shared.player(videoId: id)
        var report = ["id \(id) hls=\(info.hlsURL != nil) progressive=\(info.progressiveURL != nil) adaptive=\(info.adaptiveFormats.count) duration=\(info.duration)"]
        do {
            let proxy = CastProxyServer(filtersForCast: false)
            let port = try await proxy.start()
            let master = try await AdaptiveHLS.publish(info.adaptiveFormats, on: proxy, port: port)
            let seekTo = min(1000, max(10, info.duration / 2))
            report.append(await Self.tryPlayAndSeek(AVURLAsset(url: master), seekTo: seekTo, label: "adaptive HLS"))
            proxy.stop()
        } catch {
            report.append("adaptive HLS: FAIL \(error)")
        }
        if let hls = info.hlsURL {
            let check = await HLSVariantCheck.check(master: hls)
            report.append("missing: \(check.missing.count) playable=\(check.playable)")
            report.append(await Self.tryPlay(AVURLAsset(url: hls, options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": InnerTube.userAgent(for: hls)]]), label: "direct HLS"))
            let proxy = CastProxyServer(filtersForCast: false)
            let port = try await proxy.start()
            let url = proxy.playlistURL(for: hls, host: "127.0.0.1", port: port)
            report.append(await Self.tryPlay(AVURLAsset(url: url), label: "loopback proxy HLS"))
            proxy.stop()
        }
        if let p = await InnerTube.shared.progressiveStream(videoId: id) {
            report.append(await Self.tryPlay(AVURLAsset(url: p, options: ["AVURLAssetHTTPHeaderFieldsKey": [
                "User-Agent": InnerTube.userAgent(for: p), "Referer": "https://www.youtube.com/", "Origin": "https://www.youtube.com"]]), label: "progressive MP4"))
        }
        return report.joined(separator: "\n")
    }
}
