import AVFoundation
import Foundation
import Testing
@testable import Koda

@Suite struct MediaNetworkTests {
    private func stream(_ fields: String) -> StreamInfo {
        InnerTube.parseStream(J(data: Data(#"{"streamingData":{\#(fields)}}"#.utf8)))
    }

    @Test func skipsUntrustedFormatsBeforeRanking() throws {
        let info = stream(#"""
        "adaptiveFormats":[
          {"itag":140,"url":"https://tube.clo0.net/audio","audioTrack":{"audioIsDefault":true}},
          {"itag":140,"url":"https://r.googlevideo.com/audio"},
          {"itag":139,"url":"https://fakegooglevideo.com/low"}],
        "formats":[
          {"itag":18,"height":1080,"mimeType":"video/mp4","url":"https://tube.clo0.net/video"},
          {"itag":18,"height":360,"mimeType":"video/mp4","url":"https://r.googlevideo.com/video"}],
        "hlsManifestUrl":"https://tube.clo0.net/hls"
        """#)
        #expect(info.audioURL?.host == "r.googlevideo.com")
        #expect(info.lowAudioURL == info.audioURL)
        #expect(info.progressiveURL?.host == "r.googlevideo.com")
        #expect(info.hlsURL == nil)
        #expect(info.adaptiveFormats.count == 1)
    }

    @Test func destinationsAndRedirects() throws {
        for address in ["https://tube.clo0.net/media", "https://googlevideo.com.bad.test/a",
                        "https://youtube.com@tube.clo0.net/v", "https://u@r.googlevideo.com/video",
                        "https://r.googlevideo.com:8443/v", "http://r.googlevideo.com/video", "file:///a"] {
            let url = try #require(URL(string: address))
            #expect(MediaNetwork.streamURL(address) == nil)
            #expect(!MediaNetwork.youtube.allows(url))
            #expect(!MediaNetwork.cast.allows(url))
            #expect(!MediaNetwork.api.allows(url))
        }
        #expect(MediaNetwork.streamURL("https://rr1.googlevideo.com/videoplayback") != nil)
        #expect(MediaNetwork.streamURL("https://www.youtube.com/api/timedtext") != nil)
    }

    @Test func installationServiceIsNeverACustomSource() throws {
        for address in [UpdateChecker.endpoint.absoluteString, "https://TUBE.CLO0.NET.:443/foo",
                        "http://sub.tube.clo0.net/", "https://206.168.214.225/stream"] {
            let url = try #require(URL(string: address))
            #expect(!LosslessServer.isServerAddress(address))
            #expect(!MediaNetwork.custom.allows(url))
        }
        #expect(LosslessServer.isServerAddress("http://192.168.1.5:8000"))
        let base = try #require(URL(string: "https://music.example/track.mpd"))
        let manifest = "<MPD><Period><AdaptationSet mimeType=\"audio/mp4\"><Representation id=\"1\"><BaseURL>https://tube.clo0.net/audio</BaseURL></Representation></AdaptationSet></Period></MPD>"
        #expect(throws: LosslessError.self) { try DashManifest.parse(manifest, manifestURL: base) }
    }

    @Test func rejectsInstallationHostInNestedPlaylist() async {
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=64000
        https://tube.clo0.net/variant.m3u8
        """
        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config)
        session.invalidateAndCancel()
        let missing = await HLSVariantCheck.missing(in: master, base: UpdateChecker.endpoint, session: session)
        #expect(missing == ["https://tube.clo0.net/variant.m3u8"])
    }

    @Test func audioSelectionRejectsForeignHostsVideoAndDubs() throws {
        let base = try #require(URL(string: "https://manifest.googlevideo.com/master.m3u8"))
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,DEFAULT=YES,URI="https://example.org/foreign"
        #EXT-X-MEDIA:TYPE=VIDEO,DEFAULT=YES,URI="video.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,DEFAULT=NO,URI="dub.m3u8"
        """
        #expect(HLSVariantCheck.defaultAudio(in: master, base: base) == nil)
        let tracks = master + "\n#EXT-X-MEDIA:TYPE=AUDIO,DEFAULT=YES,URI=\"main.m3u8\""
        #expect(HLSVariantCheck.defaultAudio(in: tracks, base: base)?.lastPathComponent == "main.m3u8")
    }

    @Test func requiredFormatControlsFallback() {
        let audio = stream(#""adaptiveFormats":[{"itag":140,"url":"https://r.googlevideo.com/a"}]"#)
        let mp4 = stream(#""formats":[{"itag":18,"mimeType":"video/mp4","url":"https://r.googlevideo.com/v"}]"#)
        let hls = stream(#""hlsManifestUrl":"https://manifest.googlevideo.com/master.m3u8""#)
        typealias Purpose = InnerTube.StreamPurpose
        #expect(Purpose.audio.accepts(audio))
        #expect(!Purpose.video.accepts(audio))
        #expect(Purpose.video.accepts(mp4))
        #expect(!Purpose.hls.accepts(mp4))
        #expect(Purpose.video.accepts(hls))
        #expect(Purpose.hls.accepts(hls))
        #expect(!Purpose.audioDownload.accepts(hls))
        #expect(Purpose.audio.checksTail)
        #expect(!Purpose.video.checksTail)
        #expect(!Purpose.hls.checksTail)
        #expect(!Purpose.audioDownload.checksTail)
        #expect(InnerTube.nativeFallbacks.map(\.name) == ["ANDROID_VR", "IOS"])
    }

    @Test func sourceShowsOnlyTheHostOfTheActiveAsset() throws {
        let url = try #require(URL(string: "https://r.googlevideo.com/music?sig=private"))
        let relay = try #require(URL(string: "http://127.0.0.1:12345/local"))
        #expect(PlaybackSource.identify(url, mode: .music, casting: false) == .direct("r.googlevideo.com"))
        #expect(PlaybackSource.identify(relay, mode: .video, casting: false) == .localRelay)
        #expect(PlaybackSource.identify(relay, mode: .music, casting: false, lossless: true) == .custom)
        #expect(PlaybackSource.identify(url, mode: .music, casting: true) == .casting)
        #expect(PlaybackSource.identify(URL(fileURLWithPath: "/track"), mode: .music, casting: false) == .local)
        #expect(PlaybackSource.identify(UpdateChecker.endpoint, mode: .video, casting: false) == .unknown)
    }

    /// Opt in with TEST_RUNNER_KODA_DIRECT_PROBE=1. Never print signed queries.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KODA_DIRECT_PROBE"] == "1"))
    @MainActor func liveMediaOrigins() async throws {
        let id = ProcessInfo.processInfo.environment["KODA_MEDIA_ID"] ?? "jNQXAC9IVRw"
        for purpose in [InnerTube.StreamPurpose.audio, .video] {
            let info = if purpose == .video {
                try await InnerTube.shared.watchStream(videoId: id, purpose: purpose)
            } else {
                try await InnerTube.shared.player(videoId: id, purpose: purpose)
            }
            let selected = purpose == .audio
                ? await HLSVariantCheck.audioPlaybackURL(info, low: false, preferSegments: true)
                : info.hlsURL ?? info.progressiveURL
            let url = try #require(selected)
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.setValue(InnerTube.userAgent(for: url), forHTTPHeaderField: "User-Agent")
            if url != info.hlsURL { request.setValue("bytes=0-31", forHTTPHeaderField: "Range") }
            let (bytes, response) = try await MediaNetwork.session.bytes(for: request)
            defer { bytes.task.cancel() }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let host = response.url?.host ?? ""
            print("MEDIA_PROBE \(purpose) host=\(host) status=\(status)")
            #expect(response.url.map(MediaNetwork.isYouTube) == true)
            #expect((200..<300).contains(status))
            var iterator = bytes.makeAsyncIterator()
            let byte = try await iterator.next()
            #expect(byte != nil)
            bytes.task.cancel()

            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": InnerTube.userAgent(for: url)]])
            let item = AVPlayerItem(asset: asset)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            // Exercise the same startup policy as MusicPlayer and the watch page.
            if purpose == .audio {
                item.preferredForwardBufferDuration = 30
                player.playImmediately(atRate: 1)
            } else {
                player.play()
            }
            defer { player.pause() }
            let start = Date()
            for _ in 0..<150 {
                if player.currentTime().seconds > 0.5 || item.status == .failed { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            print("MEDIA_START_SECONDS", Date().timeIntervalSince(start))
            let played = player.currentTime().seconds
            if ProcessInfo.processInfo.environment["KODA_MEDIA_ID"] != nil, info.duration > 60, !info.isLive {
                let target = info.duration / 2
                let sought = await player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                                               toleranceBefore: .zero, toleranceAfter: .zero)
                try #require(sought)
                player.play()
                for _ in 0..<150 {
                    if player.currentTime().seconds > target + 0.5 || item.status == .failed { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                let resumed = player.currentTime().seconds
                print("MEDIA_SEEK \(purpose) target=\(target) seconds=\(resumed)")
                #expect(resumed > target + 0.5)
            }
            let origins = item.accessLog()?.events.compactMap { $0.uri.flatMap(URL.init(string:)) } ?? []
            let hosts = Set(origins.compactMap(\.host))
            print("MEDIA_PLAY \(purpose) seconds=\(played) hosts=\(hosts)")
            #expect(played > 0.5)
            #expect(origins.allSatisfy(MediaNetwork.isYouTube))
            let source = PlaybackSource.identify(url, mode: purpose == .audio ? .music : .video, casting: false)
            if let host = origins.last?.host {
                #expect(source.usingAccessLog(of: item) == .direct(host))
            }
        }
    }
}
