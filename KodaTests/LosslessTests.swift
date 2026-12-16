import Accelerate
import AVFoundation
import Foundation
import Testing
@testable import Koda

/// Which lossless containers AVPlayer plays on this iOS, against fixtures made on the Mac with
/// `afconvert` and AVAssetWriter, served by a Range-capable server on 127.0.0.1:8765. Skipped when
/// the fixtures aren't there (they live outside the repo: KODA_LOSSLESS_FX, else /tmp/koda-lossless-fx).
@Suite(.serialized) struct LosslessContainerProbeTests {
    nonisolated static let dir = ProcessInfo.processInfo.environment["KODA_LOSSLESS_FX"] ?? "/tmp/koda-lossless-fx"
    nonisolated static var available: Bool { FileManager.default.fileExists(atPath: dir + "/sweep.flac") && serverUp }

    /// The fixtures' stand-in server is started by hand on the Mac; without it these tests skip.
    nonisolated static var serverUp: Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(8765).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// Ready to play and actually advancing, or the failure.
    @MainActor
    static func plays(_ url: URL) async -> String {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        for _ in 0..<80 {
            try? await Task.sleep(for: .milliseconds(100))
            if item.status == .failed { return "failed: \(item.error.map { ($0 as NSError).code.description + " " + $0.localizedDescription } ?? "?")" }
            if item.status == .readyToPlay, player.currentTime().seconds > 0.3 {
                let duration = item.duration.seconds
                player.pause()
                return "plays (duration \(Int(duration.rounded())))"
            }
        }
        return "stalled status=\(item.status.rawValue) at \(player.currentTime().seconds) rate \(player.rate) duration \(item.duration.seconds) \(player.reasonForWaitingToPlay?.rawValue ?? "")"
    }

    @Test(.enabled(if: available)) @MainActor func whichContainersPlay() async {
        let names = ["sweep.flac", "flac-in.m4a", "flac-in.mp4", "alac.m4a", "hls-flac/joined.mp4", "hls-alac/joined.mp4"]
        var report: [String] = []
        for name in names {
            report.append("file \(name): \(await Self.plays(URL(fileURLWithPath: Self.dir + "/" + name)))")
            report.append("http \(name): \(await Self.plays(URL(string: "http://127.0.0.1:8765/" + name)!))")
        }
        report.append("file abs.m3u8: \(await Self.plays(URL(fileURLWithPath: Self.dir + "/abs.m3u8")))")
        for name in ["hires.flac", "hires-alac.m4a"] {
            report.append("http \(name): \(await Self.plays(URL(string: "http://127.0.0.1:8765/" + name)!))")
        }
        for name in ["hls-flac/index.m3u8", "hls-alac/index.m3u8", "abs.m3u8"] {
            report.append("http \(name): \(await Self.plays(URL(string: "http://127.0.0.1:8765/" + name)!))")
        }
        let text = report.joined(separator: "\n")
        try? text.write(toFile: Self.dir + "/probe-report.txt", atomically: true, encoding: .utf8)
        print(text)
        #expect(!text.isEmpty)
    }
}

// MARK: - Servers, settings, ranking

@Suite struct LosslessServerTests {
    nonisolated static func server(_ id: String, url: String? = nil, enabled: Bool = true) -> LosslessServer {
        LosslessServer(id: id, url: url ?? "https://\(id).example/a/token", enabled: enabled)
    }

    @Test func listSurvivesStoreWithNamesSecretsAndSwitches() {
        let servers = [
            LosslessServer(id: "a", name: "Home NAS", url: "https://nas.example/a/t1/", secret: "s1"),
            LosslessServer(id: "b", url: "https://b.example/a/t2", enabled: false),
        ]
        #expect(LosslessServer.list(from: LosslessServer.data(for: servers)) == servers)
    }

    @Test func brokenEntriesDroppedRepeatedIdKeepsFirst() {
        let json = #"[{"id":"a","url":"https://a.example"},{"url":"https://no-id.example"},{"id":"b"},{"id":"a","url":"https://again.example"},"nonsense"]"#
        let servers = LosslessServer.list(from: Data(json.utf8))
        #expect(servers.map(\.id) == ["a"])
        #expect(servers.first?.url == "https://a.example")
        #expect(LosslessServer.list(from: Data("not json".utf8)).isEmpty)
        #expect(LosslessServer.list(from: nil).isEmpty)
    }

    @Test func calledByNameElseHostNeverToken() {
        #expect(LosslessServer(id: "a", name: " Home ", url: "https://h.example/a/SECRET").displayName == "Home")
        #expect(LosslessServer(id: "a", url: "https://h.example/a/SECRET").displayName == "h.example")
    }

    @Test func addressesCheckedAndComparedLoosely() {
        #expect(LosslessServer.isServerAddress("https://a.example/a/t"))
        #expect(LosslessServer.isServerAddress("http://192.168.1.5:8080/a/t"))
        #expect(!LosslessServer.isServerAddress("ftp://a.example"))
        #expect(!LosslessServer.isServerAddress("a.example/a/t"))
        #expect(!LosslessServer.isServerAddress(""))
        #expect(LosslessServer.sameAddress("https://A.example/a/t/", "https://a.example/a/t"))
        #expect(!LosslessServer.sameAddress("https://a.example/a/t1", "https://a.example/a/t2"))
        #expect(!LosslessServer.sameAddress("", ""))
    }

    @Test func onlySwitchedOnServersWithAddressCount() {
        let config = LosslessConfig(servers: [Self.server("off", enabled: false), Self.server("bad", url: "nope"), Self.server("on")])
        #expect(config.activeServers.map(\.id) == ["on"])
        #expect(config.primaryServer?.id == "on")
        #expect(config.isConfigured)
        #expect(!LosslessConfig(servers: [Self.server("off", enabled: false)]).isConfigured)
    }

    @Test func fingerprintFollowsOrderAndSecrets() {
        let a = Self.server("a"), b = Self.server("b")
        let base = LosslessConfig(servers: [a, b])
        var swapped = base; swapped.servers = [b, a]
        var secret = base; secret.servers[1].secret = "x"
        var order = base; order.lookupOrder = .allAtOnce
        var renamed = base; renamed.servers[0].name = "Home"
        #expect(base.fingerprint != swapped.fingerprint)
        #expect(base.fingerprint != secret.fingerprint)
        #expect(base.fingerprint != order.fingerprint)
        // A rename changes nothing that was learnt.
        #expect(base.fingerprint == renamed.fingerprint)
    }

    @Test func storedIdsAreFrozen() {
        #expect(LosslessLookupOrder.inOrder.rawValue == "in_order")
        #expect(LosslessLookupOrder.allAtOnce.rawValue == "all_at_once")
        #expect(LosslessLookupOrder.from("unknown") == .inOrder)
        #expect(LosslessQuality.hiRes.apiValue == "hi_res_lossless")
        #expect(LosslessQuality.cd.apiValue == "lossless")
    }

    @Test func settingsRoundTripThroughStore() {
        let suite = "lossless-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = MemoryLosslessStore()
        let settings = LosslessSettings(secrets: store, defaults: defaults)
        #expect(settings.read() == LosslessConfig())
        var config = LosslessConfig()
        config.servers = (0..<10).map { Self.server("s\($0)") }
        config.servers[0].secret = "top-secret"
        config.servers[0].name = "Home"
        config.lookupOrder = .allAtOnce
        config.streaming = true
        config.streamingUnmeteredOnly = false
        config.streamingQuality = .cd
        config.downloads = true
        config.downloadFallback = false
        config.cacheEnabled = false
        config.cacheSize = .gb5
        settings.write(config)
        // A fresh reader over the same stores, as after a relaunch.
        let reread = LosslessSettings(secrets: store, defaults: defaults).read()
        var expected = config
        expected.servers = Array(config.servers.prefix(LosslessServer.maxServers))
        #expect(reread == expected)
        // Secrets and addresses never go to UserDefaults.
        let plist = defaults.dictionaryRepresentation().description
        #expect(!plist.contains("top-secret") && !plist.contains("s0.example"))
        settings.forget()
        #expect(LosslessSettings(secrets: store, defaults: defaults).read() == LosslessConfig())
    }

    @Test func keychainStoreRoundTrip() {
        // The simulator's test host may have no Keychain access; the in-memory store covers the
        // logic above either way.
        let store = KeychainLosslessStore()
        let before = store.read()
        defer { store.write(before) }
        let data = LosslessServer.data(for: [Self.server("k")])
        store.write(data)
        if let read = store.read() { #expect(LosslessServer.list(from: read).map(\.id) == ["k"]) }
    }
}

@Suite struct LosslessChainTests {
    nonisolated final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ s: String) { lock.withLock { items.append(s) } }
        var all: [String] { lock.withLock { items } }
    }

    nonisolated static func track(_ id: String) -> LosslessTrack { LosslessTrack(id: id, title: "Song", artist: "Artist", durationSec: 200) }

    static func chain(_ ids: [String], _ order: LosslessLookupOrder, log: Log = Log(),
                      find: @escaping LosslessServerChain.Finder,
                      open: @escaping LosslessServerChain.Opener = { s, _ in .file(url: URL(string: "https://\(s.id)/f.flac")!) }) -> LosslessServerChain {
        LosslessServerChain(servers: ids.map { LosslessServerTests.server($0) }, order: order, finder: find, opener: open,
                            onAttempt: { s, a in log.add("\(s.id):\(a.rawValue)") })
    }

    @Test func inOrderStopsAtFirstServerWithSong() async {
        let asked = Log(), log = Log()
        let hit = await Self.chain(["a", "b", "c"], .inOrder, log: log, find: { s in
            asked.add(s.id); return s.id == "a" ? nil : Self.track(s.id)
        }).resolve()
        #expect(hit?.server.id == "b")
        #expect(asked.all == ["a", "b"])
        #expect(log.all == ["a:missing", "b:found"])
    }

    @Test func failingServerReportedAndNextAsked() async {
        let log = Log()
        let hit = await Self.chain(["a", "b", "c"], .inOrder, log: log, find: { s in
            switch s.id {
            case "a": throw LosslessError.refused(403)
            case "b": throw URLError(.cannotFindHost)
            default: return Self.track(s.id)
            }
        }).resolve()
        #expect(hit?.server.id == "c")
        #expect(log.all == ["a:refused", "b:unreachable", "c:found"])
    }

    @Test func serverWithSongButNoAddressGivesWay() async {
        let hit = await Self.chain(["a", "b"], .inOrder, find: { s in Self.track(s.id) }, open: { s, _ in
            if s.id == "a" { throw LosslessError.unavailable("no address") }
            return .file(url: URL(string: "https://b/f.flac")!)
        }).resolve()
        #expect(hit?.server.id == "b")
    }

    @Test func slowServerCutOffAndNextAnswers() async {
        let log = Log()
        let hit = await Self.chain(["slow", "quick"], .inOrder, log: log, find: { s in
            if s.id == "slow" { try await Task.sleep(for: .seconds(5)) }
            return Self.track(s.id)
        }).resolve(budget: .seconds(2), perServer: .milliseconds(200))
        #expect(hit?.server.id == "quick")
        #expect(log.all.first == "slow:timedOut")
    }

    @Test func allAtOnceStillLetsRankDecide() async {
        // The lower server answers first; the higher one has it too and wins.
        let hit = await Self.chain(["first", "second"], .allAtOnce, find: { s in
            if s.id == "first" { try await Task.sleep(for: .milliseconds(150)) }
            return Self.track(s.id)
        }).resolve(budget: .seconds(2))
        #expect(hit?.server.id == "first")
    }

    @Test func allAtOnceAsksEveryServerTogether() async {
        let started = ContinuousClock.now
        let hit = await Self.chain(["a", "b", "c"], .allAtOnce, find: { s in
            try await Task.sleep(for: .milliseconds(300))
            return s.id == "c" ? Self.track(s.id) : nil
        }).resolve(budget: .seconds(3))
        #expect(hit?.server.id == "c")
        // Three servers one after another would take 900 ms.
        #expect(ContinuousClock.now - started < .milliseconds(800))
    }

    @Test func allAtOnceFallsToLowerServerWhenTopMisses() async {
        let hit = await Self.chain(["first", "second"], .allAtOnce, find: { s in s.id == "first" ? nil : Self.track(s.id) })
            .find(budget: .seconds(2))
        #expect(hit?.server.id == "second")
        #expect(hit?.source == nil)
    }

    @Test func nobodyHasItIsNil() async {
        #expect(await Self.chain(["a", "b"], .allAtOnce, find: { _ in nil }).resolve() == nil)
        #expect(await Self.chain([], .inOrder, find: { _ in Self.track("x") }).resolve() == nil)
    }

    @Test func errorsAreToldApart() {
        #expect(LosslessServerChain.classify(LosslessError.refused(401)) == .refused)
        #expect(LosslessServerChain.classify(LosslessError.unavailable("x")) == .missing)
        #expect(LosslessServerChain.classify(URLError(.cannotConnectToHost)) == .unreachable)
        #expect(LosslessServerChain.classify(URLError(.timedOut)) == .timedOut)
        #expect(LosslessServerChain.classify(LosslessError.http(500)) == .failed)
    }
}

// MARK: - Matcher, client, manifest

@Suite struct LosslessMatcherTests {
    static func track(_ id: String, _ title: String, _ artist: String, _ seconds: Int = 0) -> LosslessTrack {
        LosslessTrack(id: id, title: title, artist: artist, durationSec: seconds)
    }

    @Test func picksStudioOverLiveAndRemix() {
        let picked = LosslessMatcher.pick(title: "Blinding Lights", artist: "The Weeknd", durationMs: 200_000, candidates: [
            Self.track("live", "Blinding Lights (Live)", "The Weeknd", 210),
            Self.track("remix", "Blinding Lights - Chromatics Remix", "The Weeknd", 330),
            Self.track("studio", "Blinding Lights", "The Weeknd", 200),
        ])
        #expect(picked?.id == "studio")
    }

    @Test func differentArtistIsDifferentSong() {
        #expect(LosslessMatcher.pick(title: "Hello", artist: "Adele", durationMs: 295_000,
                                     candidates: [Self.track("richie", "Hello", "Lionel Richie", 250)]) == nil)
    }

    @Test func lengthsFarApartRejected() {
        #expect(LosslessMatcher.pick(title: "Song", artist: "Band", durationMs: 180_000, candidates: [Self.track("long", "Song", "Band", 420)]) == nil)
    }

    @Test func youtubeDecorationsAndGuestsIgnored() {
        let picked = LosslessMatcher.pick(title: "Stay With Me (Official Video) (feat. Someone)", artist: "Sam Smith", durationMs: 172_000,
                                          candidates: [Self.track("a", "Stay With Me", "Sam Smith", 172)])
        #expect(picked?.id == "a")
    }

    @Test func remasterIsSameSong() {
        let picked = LosslessMatcher.pick(title: "Here Comes the Sun", artist: "The Beatles", durationMs: 185_000,
                                          candidates: [Self.track("r", "Here Comes The Sun - Remastered 2009", "The Beatles", 185)])
        #expect(picked?.id == "r")
    }

    @Test func arabicTitlesMatchWithoutDiacritics() {
        let picked = LosslessMatcher.pick(title: "أَنا لحبيبي", artist: "فيروز", durationMs: 190_000,
                                          candidates: [Self.track("f", "انا لحبيبي", "Fairuz, فيروز", 191)])
        #expect(picked?.id == "f")
    }

    @Test func queryKeepsBareWithDropsGuest() {
        #expect(LosslessMatcher.query(title: "Stay With Me (feat. X)", artist: "Sam Smith, X") == "Stay With Me Sam Smith")
    }

    @Test func nothingConvincingIsNothing() {
        #expect(LosslessMatcher.pick(title: "Song", artist: "Band", durationMs: 0, candidates: [Self.track("x", "Completely Else", "Band")]) == nil)
    }
}

@Suite struct LosslessClientTests {
    @Test func signatureIsHmacSha256() {
        // echo -n $'1\nGET\n/a/tok/search\ntok' | openssl dgst -sha256 -hmac key
        let sign = LosslessClient.sign(secret: "key", ts: "1", method: "get", path: "/a/tok/search", token: "tok")
        #expect(sign == "c8ce5eabcfbb2d37f9ccdb3ffa50308cee64a2730922087a6747bb7d019b26e9")
        #expect(sign == LosslessClient.sign(secret: "key", ts: "1", method: "GET", path: "/a/tok/search", token: "tok"))
        #expect(sign.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    }

    @Test func tokenComesFromTheAddress() {
        #expect(LosslessClient.token(in: "https://h.example/a/TOK123") == "TOK123")
        #expect(LosslessClient.token(in: "https://h.example/a/TOK/search?q=1") == "TOK")
        #expect(LosslessClient.token(in: "https://h.example/") == "")
    }

    @Test func searchResultsTolerateNumericIdsAndNestedArtists() {
        let body = #"{"tracks":[{"id":12345,"title":"One","artist":{"name":"A"},"duration":200,"quality":"HI_RES_LOSSLESS"},{"id":"x","title":"Two","artist":"B","album":"Al"},{"title":"no id"}]}"#
        let tracks = LosslessClient.parseTracks(Data(body.utf8))
        #expect(tracks.count == 2)
        #expect(tracks.first?.id == "12345")
        #expect(tracks.first?.artist == "A")
        #expect(tracks.first?.durationSec == 200)
        #expect(tracks.last?.album == "Al")
    }

    @Test func encodesLikeAFormEncoderWithSpacesAsPercent20() {
        #expect(LosslessClient.encode("a b&c/é") == "a%20b%26c%2F%C3%A9")
    }

    @Test func khzLabels() {
        #expect(LosslessAudioInfo.formatKhz(44_100) == "44.1 kHz")
        #expect(LosslessAudioInfo.formatKhz(96_000) == "96 kHz")
    }
}

@Suite struct DashManifestTests {
    @Test func templateWithTimelineAndStartNumber() throws {
        let xml = """
        <?xml version="1.0"?>
        <MPD xmlns="urn:mpeg:dash:schema:mpd:2011" mediaPresentationDuration="PT10S">
          <Period>
            <AdaptationSet contentType="audio" mimeType="audio/mp4">
              <Representation id="FLAC" bandwidth="1411000" codecs="flac">
                <SegmentTemplate timescale="44100" initialization="init.mp4?t=1" media="seg-$Number$.mp4?t=1" startNumber="0">
                  <SegmentTimeline>
                    <S d="176128" r="1"/>
                    <S d="88200"/>
                  </SegmentTimeline>
                </SegmentTemplate>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let segments = try DashManifest.parse(xml, manifestURL: URL(string: "https://cdn.example/track/manifest.mpd")!)
        #expect(segments.initURL?.absoluteString == "https://cdn.example/track/init.mp4?t=1")
        #expect(segments.mediaURLs.map(\.absoluteString) == [
            "https://cdn.example/track/seg-0.mp4?t=1", "https://cdn.example/track/seg-1.mp4?t=1", "https://cdn.example/track/seg-2.mp4?t=1",
        ])
        #expect(segments.codecs == "flac")
        #expect(abs(segments.durations[2] - 2.0) < 1e-9)
        let playlist = segments.hlsPlaylist()
        #expect(playlist.contains("#EXT-X-MAP:URI=\"https://cdn.example/track/init.mp4?t=1\""))
        #expect(playlist.contains("#EXTINF:3.994,\nhttps://cdn.example/track/seg-0.mp4?t=1"))
        #expect(playlist.contains("#EXT-X-TARGETDURATION:4"))
        #expect(playlist.hasSuffix("#EXT-X-ENDLIST\n"))
    }

    @Test func fixedDurationCountsFromPeriodLength() throws {
        let xml = """
        <MPD mediaPresentationDuration="PT0H0M9.5S">
          <Period>
            <AdaptationSet mimeType="audio/mp4">
              <SegmentTemplate timescale="1000" duration="4000" initialization="i.mp4" media="s$Number%03d$.mp4"/>
              <Representation id="a" bandwidth="1"/>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let segments = try DashManifest.parse(xml, manifestURL: URL(string: "https://h/x/m.mpd")!)
        // 9.5 s at 4 s a segment is three segments, the last one short.
        #expect(segments.mediaURLs.map(\.absoluteString) == ["https://h/x/s001.mp4", "https://h/x/s002.mp4", "https://h/x/s003.mp4"])
        #expect(abs(segments.durations.last! - 1.5) < 1e-9)
    }

    @Test func singleBaseURLIsWholeFile() throws {
        let xml = """
        <MPD mediaPresentationDuration="PT3M">
          <Period><AdaptationSet contentType="audio">
            <Representation id="r" bandwidth="900000"><BaseURL>https://files.example/song.flac</BaseURL><SegmentBase indexRange="0-100"/></Representation>
          </AdaptationSet></Period>
        </MPD>
        """
        let segments = try DashManifest.parse(xml, manifestURL: URL(string: "https://h/m.mpd")!)
        #expect(segments.initURL == nil)
        #expect(segments.mediaURLs.map(\.absoluteString) == ["https://files.example/song.flac"])
    }

    @Test func durationsAndTemplates() {
        #expect(abs(DashManifest.parseDuration("PT1H2M3.5S") - 3723.5) < 1e-9)
        #expect(DashManifest.parseDuration("P0DT3M") == 180)
        #expect(DashManifest.fill("$RepresentationID$/$Number%05d$-$Time$-$Bandwidth$$$", repId: "r", bandwidth: 9, number: 7, time: 42) == "r/00007-42-9$")
    }

    @Test func notAManifestThrows() {
        #expect(throws: (any Error).self) { try DashManifest.parse("<html/>", manifestURL: URL(string: "https://h/m.mpd")!) }
    }
}

@Suite struct Mp4FlacTests {
    @Test func markLastBlockFlagsOnlyTheLast() {
        // STREAMINFO (34 bytes) flagged last, then a padding block: only the padding keeps the flag.
        var blocks = Data([0x80, 0, 0, 34]) + Data(repeating: 1, count: 34)
        blocks += Data([0x01, 0, 0, 2, 0, 0])
        let marked = [UInt8](Mp4FlacDemuxer.markLastBlock(blocks))
        #expect(marked[0] == 0x00)
        #expect(marked[38] == 0x81)
        #expect(marked.count == blocks.count)
    }

    @Test func streamInfoParsed() {
        // 44100 Hz, 2 channels, 16 bits: bytes 10..13 of STREAMINFO.
        var info = Data(repeating: 0, count: 34)
        let rate = 44_100, channels = 2, bits = 16
        info[10] = UInt8(rate >> 12)
        info[11] = UInt8((rate >> 4) & 0xFF)
        info[12] = UInt8(((rate & 0x0F) << 4) | ((channels - 1) << 1) | ((bits - 1) >> 4))
        info[13] = UInt8(((bits - 1) & 0x0F) << 4)
        #expect(LosslessAudioFiles.parseStreamInfo(info) == LosslessAudioInfo(sampleRate: 44_100, bitsPerSample: 16, channels: 2))
    }
}

// MARK: - The fake-lossless check

@Suite struct SpectrumAnalysisTests {
    static let n = SpectrumAccumulator.fftSize

    /// A deterministic generator, so every run measures the same audio.
    struct SplitMix: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// One window of noise whose spectrum is `amplitude` of each frequency, random in phase, over a
    /// faint floor everywhere: built in the frequency domain and turned back into samples.
    static func window(_ sampleRate: Int, _ rng: inout SplitMix, amplitude: (Double) -> Double) -> [Float] {
        let half = n / 2
        var real = [Float](repeating: 0, count: half), imag = [Float](repeating: 0, count: half)
        let binHz = Double(sampleRate) / Double(n)
        for k in 1..<half {
            let a = amplitude(Double(k) * binHz) + 1e-4 * Double.random(in: 0..<1, using: &rng)
            let phase = Double.random(in: 0..<(2 * .pi), using: &rng)
            real[k] = Float(a * cos(phase))
            imag[k] = Float(a * sin(phase))
        }
        var out = [Float](repeating: 0, count: n)
        let setup = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2))!
        defer { vDSP_destroy_fftsetup(setup) }
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                vDSP_fft_zrip(setup, &split, 1, 12, FFTDirection(FFT_INVERSE))
                out.withUnsafeMutableBufferPointer { op in
                    op.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: half) { vDSP_ztoc(&split, 1, $0, 2, vDSP_Length(half)) }
                }
            }
        }
        // A fixed scale, so a window's level (the music getting louder and quieter) survives.
        return out.map { $0 / 64 }
    }

    /// Music-like: louder low down, falling with frequency, up to `toHz`.
    static func music(_ hz: Double, _ toHz: Double, level: Double = 1) -> Double {
        hz < toHz ? level * 0.5 / (1 + hz / 4_000) : 0
    }

    static func measure(_ sampleRate: Int, windows: Int = 120, amplitude: (Int, Double) -> Double) -> (QualityEvidence, QualityAssessment) {
        var rng = SplitMix(state: 7)
        let acc = SpectrumAccumulator(sampleRate: sampleRate)
        // Enough for a verdict at any rate: 120 windows are under the 8 s it needs at 96 kHz.
        let count = max(windows, Int(SpectrumAnalysis.secondsForVerdict) * sampleRate / n + 1)
        for w in 0..<count { acc.add(window(sampleRate, &rng) { amplitude(w, $0) }) }
        let evidence = acc.evidence()
        return (evidence, SpectrumAnalysis.assess(lossless: true, sampleRate: sampleRate, evidence: evidence, seconds: acc.seconds))
    }

    @Test func lossyWallAt16kHzIsLossySource() {
        let (evidence, assessment) = Self.measure(44_100) { _, hz in Self.music(hz, 16_000) }
        #expect((15_500...16_500).contains(evidence.cutoffHz ?? 0), "cutoff \(String(describing: evidence.cutoffHz))")
        #expect((evidence.wallDb ?? 0) >= SpectrumAnalysis.steepWallDb)
        #expect(assessment.verdict == .lossySource)
    }

    @Test func fullCDBandIsLosslessCD() {
        let (evidence, assessment) = Self.measure(44_100) { _, hz in Self.music(hz, 21_600) }
        #expect((evidence.cutoffHz ?? 0) > 21_000)
        #expect(assessment.verdict == .losslessCD)
    }

    @Test func topBandCuttingOutIsLossyEvenAt19kHz() {
        let (evidence, assessment) = Self.measure(44_100) { w, hz in hz > 17_200 && w % 2 == 0 ? 0 : Self.music(hz, 19_200) }
        #expect((evidence.dropoutShare ?? 0) >= 0.35)
        #expect(assessment.verdict == .lossySource)
    }

    @Test func hiResStoppingAt22kHzIsUpsampled() {
        let (evidence, assessment) = Self.measure(96_000) { _, hz in Self.music(hz, 21_800) }
        #expect(assessment.verdict == .upsampledCD, "\(evidence)")
    }

    @Test func ultrasonicThatMovesWithMusicIsGenuineHiRes() {
        let (evidence, assessment) = Self.measure(96_000) { w, hz in Self.music(hz, 40_000, level: w % 3 == 0 ? 0.2 : 1) }
        #expect((evidence.ultrasonicFollow ?? 0) >= 0.5)
        #expect(assessment == QualityAssessment(verdict: .genuineHiRes, confidence: .certain))
    }

    @Test func steadyHissAboveCDIsNotHiRes() {
        let (evidence, assessment) = Self.measure(96_000) { w, hz in
            let level = w % 3 == 0 ? 0.2 : 1.0
            if hz < 21_800 { return Self.music(hz, 21_800, level: level) }
            return (24_000...40_000).contains(hz) ? 0.01 : 0
        }
        #expect((evidence.ultrasonicFollow ?? 0) < 0.25)
        #expect(assessment.verdict == .upsampledCD)
    }

    @Test func gentleFadeBelowCDBandCannotBeJudged() {
        let (_, assessment) = Self.measure(44_100) { _, hz in
            hz < 12_000 ? Self.music(hz, 22_000) : Self.music(hz, 22_000) * pow(10, -(hz - 12_000) / 1_000 * 0.3)
        }
        #expect(assessment.verdict == .inconclusive)
    }

    @Test func tooLittleHeardAndLossyStreams() {
        let evidence = QualityEvidence(cutoffHz: 21_000, enoughTreble: true)
        #expect(SpectrumAnalysis.assess(lossless: true, sampleRate: 44_100, evidence: evidence, seconds: 2).verdict == .listening)
        #expect(SpectrumAnalysis.assess(lossless: true, sampleRate: 44_100, evidence: nil, seconds: 20).verdict == .listening)
        #expect(SpectrumAnalysis.assess(lossless: false, sampleRate: 44_100, evidence: evidence, seconds: 20).verdict == .lossyStream)
        #expect(SpectrumAnalysis.assess(lossless: true, sampleRate: 44_100, evidence: evidence, seconds: 2, minSeconds: 0).verdict == .losslessCD)
        #expect(SpectrumAnalysis.cutoffHz([Float](repeating: -110, count: 2048), sampleRate: 44_100) == nil)
    }

    @Test func longFileSampledEndToEnd() {
        var rng = SplitMix(state: 1)
        let acc = SpectrumAccumulator(sampleRate: 44_100)
        let w = Self.window(44_100, &rng) { Self.music($0, 16_000) }
        for _ in 0..<(SpectrumAccumulator.maxRows * 3) { acc.add(w) }
        #expect(acc.windows == SpectrumAccumulator.maxRows * 3)
        #expect(SpectrumAnalysis.assess(lossless: true, sampleRate: 44_100, evidence: acc.evidence(), seconds: acc.seconds).verdict == .lossySource)
    }

    @Test func bitMeterTellsPadded16From24() {
        var rng = SplitMix(state: 3)
        var padded = BitDepthMeter()
        let sixteen = (0..<4096).map { _ in Float(Int.random(in: -32768..<32768, using: &rng)) / 32768 }
        sixteen.withUnsafeBufferPointer { padded.add($0) }
        #expect(padded.usedBits() == 16)
        var real = BitDepthMeter()
        let twentyFour = (0..<4096).map { _ in Float(Int.random(in: -8_388_608..<8_388_608, using: &rng)) / 8_388_608 }
        twentyFour.withUnsafeBufferPointer { real.add($0) }
        #expect(real.usedBits() == 24)
        var silent = BitDepthMeter()
        [Float](repeating: 0, count: 100).withUnsafeBufferPointer { silent.add($0) }
        #expect(silent.usedBits() == nil)
        var finer = BitDepthMeter()
        [Float(1e-9)].withUnsafeBufferPointer { finer.add($0) }
        #expect(finer.usedBits() == nil)
    }

    /// Writes `seconds` of the signal to a 16-bit FLAC file through Core Audio, as a server's file would be.
    static func flacFile(_ sampleRate: Int, seconds: Int, toHz: Double, sweep: Bool) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("lossless-test-\(UUID().uuidString).flac")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
                                       AVEncoderBitDepthHintKey: 16]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let windows = sampleRate * seconds / n
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n))!
        var rng = SplitMix(state: 11)
        var phase = 0.0
        for w in 0..<windows {
            var samples: [Float]
            if sweep {
                // A sine sweeping 100 Hz -> toHz and back, over noise-like music below it.
                let music = window(sampleRate, &rng) { Self.music($0, toHz) }
                samples = (0..<n).map { i in
                    let t = Double(w * n + i) / Double(sampleRate * seconds)
                    let hz = 100 + (toHz - 200) * (t < 0.5 ? 2 * t : 2 - 2 * t)
                    phase += 2 * .pi * hz / Double(sampleRate)
                    return max(-1, min(1, music[i] * 0.6 + Float(0.2 * sin(phase))))
                }
            } else {
                samples = window(sampleRate, &rng) { Self.music($0, toHz) }.map { max(-1, min(1, $0)) }
            }
            // On a 16-bit grid, as a CD-quality recording would be: the meter must see 16 bits.
            samples = samples.map { ($0 * 32_767).rounded() / 32_768 }
            buffer.frameLength = AVAudioFrameCount(n)
            for c in 0..<2 { samples.withUnsafeBufferPointer { buffer.floatChannelData![c].update(from: $0.baseAddress!, count: n) } }
            try file.write(from: buffer)
        }
        return url
    }

    @Test func wholeFlacFileFullBandIsLossless() async throws {
        let url = try Self.flacFile(44_100, seconds: 12, toHz: 21_600, sweep: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let reading = try #require(await FileQualityAnalyzer.analyze(url))
        #expect(reading.sampleRate == 44_100)
        #expect((reading.evidence.cutoffHz ?? 0) > 21_000)
        #expect(reading.assessment.verdict == .losslessCD)
        let info = try #require(LosslessAudioFiles.readFlacInfo(url))
        #expect(info.sampleRate == 44_100 && info.channels == 2)
        // Core Audio may store 16-bit input in a wider FLAC; the meter sees only the bits used.
        #expect((reading.usedBits ?? 99) <= 16, "file \(info.bitsPerSample)-bit, used \(String(describing: reading.usedBits))")
    }

    @Test func wholeFlacFileLowPassedAt16kHzIsFake() async throws {
        let url = try Self.flacFile(44_100, seconds: 12, toHz: 16_000, sweep: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let reading = try #require(await FileQualityAnalyzer.analyze(url))
        #expect((15_000...16_600).contains(reading.evidence.cutoffHz ?? 0), "cutoff \(String(describing: reading.evidence.cutoffHz))")
        #expect(reading.assessment.verdict == .lossySource)
    }
}

/// The whole path against a stand-in lossless server on 127.0.0.1:8765 (the fixtures' Python server,
/// which speaks the search/stream protocol and checks the HMAC signature with a test secret):
/// lookup, signing, matching, a FLAC file and a DASH manifest turned into HLS, both played by
/// AVPlayer, and a DASH download joined and remuxed to FLAC. Skipped without the fixtures.
@Suite(.serialized) struct LosslessEndToEndTests {
    static let base = "http://127.0.0.1:8765/a/testtoken"

    static func source(secret: String = "test-secret") -> LosslessStreamSource {
        let suite = "lossless-e2e-\(UUID().uuidString)"
        let settings = LosslessSettings(secrets: MemoryLosslessStore(), defaults: UserDefaults(suiteName: suite)!)
        var config = LosslessConfig()
        config.servers = [LosslessServer(id: "dead", name: "Down", url: "https://lossless.invalid/a/x"),
                          LosslessServer(id: "local", name: "Test", url: base, secret: secret)]
        config.streaming = true
        config.streamingUnmeteredOnly = false
        config.cacheEnabled = false
        settings.write(config)
        return LosslessStreamSource(settings: settings)
    }

    @Test(.enabled(if: LosslessContainerProbeTests.available)) @MainActor func fileStreamPlays() async throws {
        let song = Song(id: "e2e-file-\(UUID().uuidString)", title: "Sweep Song (Official Audio)", artist: "Test Artist", duration: 10)
        let url = try #require(await Self.source().url(for: song))
        #expect(url.absoluteString == "http://127.0.0.1:8765/sweep.flac")
        #expect(await LosslessContainerProbeTests.plays(url).hasPrefix("plays"))
    }

    @Test(.enabled(if: LosslessContainerProbeTests.available)) @MainActor func dashStreamPlaysThroughLoopbackHLS() async throws {
        let song = Song(id: "e2e-dash-\(UUID().uuidString)", title: "Dash Song", artist: "Test Artist", duration: 10)
        let source = Self.source()
        let url = try #require(await source.url(for: song))
        #expect(url.host == "127.0.0.1" && url.pathExtension == "m3u8")
        #expect(source.origin(for: song.id)?.serverName == "Test")
        let result = await LosslessContainerProbeTests.plays(url)
        try? "dash via loopback HLS: \(result)".write(toFile: LosslessContainerProbeTests.dir + "/e2e-report.txt", atomically: true, encoding: .utf8)
        #expect(result.hasPrefix("plays"), "\(result)")
    }

    @Test(.enabled(if: LosslessContainerProbeTests.available)) func wrongSecretIsRefusedAndFallsBack() async {
        let song = Song(id: "e2e-refused-\(UUID().uuidString)", title: "Sweep Song", artist: "Test Artist", duration: 10)
        let url = await Self.source(secret: "wrong").url(for: song)
        #expect(url == nil)
        #expect(LosslessServerHealth.shared.report(for: "local")?.attempt == .refused)
    }

    @Test(.enabled(if: LosslessContainerProbeTests.available)) @MainActor func dashDownloadIsJoinedAndRemuxedToFlac() async throws {
        let manifestURL = URL(string: "http://127.0.0.1:8765/manifest.mpd")!
        let manifest = try await LosslessClient.text(manifestURL)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lossless-e2e-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try await LosslessFetcher.fetch(.dash(url: manifestURL, manifest: manifest), into: dir)
        #expect(file.fileExtension == "flac")
        #expect(file.info == LosslessAudioInfo(sampleRate: 44_100, bitsPerSample: 16, channels: 2))
        try? FileManager.default.removeItem(atPath: LosslessContainerProbeTests.dir + "/remuxed.flac")
        try? FileManager.default.copyItem(atPath: file.url.path, toPath: LosslessContainerProbeTests.dir + "/remuxed.flac")
        let reading = try #require(await FileQualityAnalyzer.analyze(file.url))
        #expect(abs(reading.seconds - 10) < 0.5)
        #expect((reading.evidence.cutoffHz ?? 0) > 19_000)
        // STREAMINFO now knows the length, which AVPlayer needs to play a local FLAC.
        #expect(try AVAudioFile(forReading: file.url).length == 441_000)
        #expect(await LosslessContainerProbeTests.plays(file.url).hasPrefix("plays"))
    }
}
