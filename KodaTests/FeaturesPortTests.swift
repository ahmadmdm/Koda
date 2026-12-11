import Foundation
import Testing
@testable import Koda

// Tests for the December 2026 upstream ports: song links, ListenBrainz, LRCLIB word timing,
// the clock-time sleep timer, skipping recent songs, search's best match and keyboard seeking.

@Suite struct SongLinkTests {
    private func song(_ title: String, _ artist: String, _ seconds: Int) -> SongQuery {
        SongQuery(title: title, artists: splitArtists(artist), durationMs: seconds * 1000)
    }

    @Test func normalizesAccentsButKeepsArabicMarks() {
        #expect(SongText.normalize("Beyoncé & JAY-Z") == "beyonce and jay z")
        #expect(SongText.key("AC/DC") == SongText.key("ACDC"))
        // A shadda is spelling in Arabic: it stays.
        #expect(SongText.normalize("حبّيتك").unicodeScalars.contains { $0.value == 0x0651 })
        // Emoji-only titles compare as written, so two different ones never match.
        #expect(SongText.similarity("🔥🔥", "💧💧") < 0.5)
    }

    @Test func parsesVersionsFeaturesAndUploadNoise() {
        let live = TitleParser.parse("Yellow (Live at Glastonbury)")
        #expect(live.core == "Yellow")
        #expect(live.versions.map(\.kind) == ["live"])
        let feat = TitleParser.parse("Señorita (feat. Camila Cabello)")
        #expect(feat.featured == ["Camila Cabello"])
        let upload = TitleParser.parse("Amr Diab - Tamally Maak (Official Music Video)", artists: ["Amr Diab"])
        #expect(upload.core == "Tamally Maak")
        #expect(upload.versions.isEmpty)
        let remaster = TitleParser.parse("Bohemian Rhapsody - 2011 Remaster")
        #expect(remaster.core == "Bohemian Rhapsody")
        #expect(remaster.versions.isEmpty)
        let kept = TitleParser.parse("(I Can't Get No) Satisfaction")
        #expect(kept.core == "(I Can't Get No) Satisfaction")
    }

    @Test func matchesOnlyTheSameRecording() {
        let query = song("Espresso", "Sabrina Carpenter", 175)
        let right = MatchCandidate(title: "Espresso", artist: "Sabrina Carpenter", durationMs: 175_459, url: "a")
        let live = MatchCandidate(title: "Espresso (Live)", artist: "Sabrina Carpenter", durationMs: 176_000, url: "b")
        let long = MatchCandidate(title: "Espresso", artist: "Sabrina Carpenter", durationMs: 200_000, url: "c")
        let other = MatchCandidate(title: "Espresso", artist: "Some Barista", durationMs: 175_000, url: "d")
        #expect(SongMatcher.best(query, [live, long, other, right])?.url == "a")
        #expect(SongMatcher.best(query, [live, long, other]) == nil)
        let remix = MatchCandidate(title: "Espresso (Remix)", artist: "Sabrina Carpenter", durationMs: 175_000, url: "e")
        #expect(SongMatcher.score(query, remix) == nil)
    }

    @Test func unknownArtistNeedsExactTitleAndLength() {
        let query = SongQuery(title: "Nour", artists: [], durationMs: 200_000)
        #expect(SongMatcher.score(query, MatchCandidate(title: "Nour", artist: "X", durationMs: 201_000, url: "")) != nil)
        #expect(SongMatcher.score(query, MatchCandidate(title: "Nour", artist: "X", durationMs: 210_000, url: "")) == nil)
        #expect(SongMatcher.score(query, MatchCandidate(title: "Noura", artist: "X", durationMs: 200_000, url: "")) == nil)
    }

    @Test func matchesArabicTitlesAndArtists() {
        let query = song("تملي معاك", "عمرو دياب", 280)
        let hit = MatchCandidate(title: "تملي معاك", artist: "عمرو دياب", durationMs: 281_000, url: "ok")
        #expect(SongMatcher.best(query, [hit])?.url == "ok")
    }

    @Test func buildsQueriesAndLinks() {
        #expect(SongLinkQueries.deezerStrictQuery(title: "Say \"Hi\"", artist: "A") == "artist:\"A\" track:\"Say Hi\"")
        #expect(SongLinkQueries.spotifyIsrcSearch("usum72403305") == "https://open.spotify.com/search/isrc%3AUSUM72403305")
        #expect(SongLinkQueries.spotifyIsrcSearch("nope") == nil)
        #expect(SongLinkQueries.deezerTrack("https://www.deezer.com/track/2743578151") == "https://api.deezer.com/track/2743578151")
        #expect(SongLinkQueries.truncate(String(repeating: "word ", count: 40)).count <= 80)
        #expect(SongLinkQueries.itunesCountry(Locale(identifier: "ar_SA")) == "SA")
        #expect(SongLinkParsers.appleMusicLink("https://music.apple.com/sa/album/espresso/1744253545?i=1744253558&uo=4")
                == "https://music.apple.com/sa/album/espresso/1744253545?i=1744253558")
        #expect(SongLinkParsers.serviceOf("https://open.spotify.com/track/abc") == .spotify)
        #expect(SongLinkParsers.serviceOf("https://open.spotify.com/album/abc") == nil)
        #expect(SongLinkParsers.serviceOf("https://tidal.com/track/356276483") == .tidal)
        #expect(SongLinkParsers.serviceOf("https://music.apple.com/fr/song/1819699861") == .appleMusic)
        #expect(SongLinkParsers.serviceOf("http://open.spotify.com/track/abc") == nil)
    }

    @Test func spotifyFallsBackToALabelledSearch() {
        #expect(spotifyServiceLink(direct: "https://open.spotify.com/track/x", isrc: nil, title: "T", artist: "A", album: "Al")
                == .found(url: "https://open.spotify.com/track/x", detail: "Al"))
        #expect(spotifyServiceLink(direct: nil, isrc: "USUM72403305", title: "T", artist: "A", album: nil)
                == .found(url: "https://open.spotify.com/search/isrc%3AUSUM72403305", isSearch: true))
        #expect(spotifyServiceLink(direct: nil, isrc: nil, title: "Tamally Maak", artist: "Amr Diab", album: nil)
                == .found(url: "https://open.spotify.com/search/Tamally%20Maak%20Amr%20Diab", isSearch: true))
    }

    /// Shapes as the services answered from a Mac on 11 December 2026 (trimmed).
    @Test func readsServiceAnswers() {
        let deezer = Data("""
        {"data":[{"id":2743578151,"title":"Espresso","link":"https://www.deezer.com/track/2743578151","duration":175,
        "isrc":"USUM72403305","artist":{"name":"Sabrina Carpenter"},"album":{"title":"Espresso"}}]}
        """.utf8)
        let found = SongLinkParsers.deezer(deezer)
        #expect(found.first?.durationMs == 175_000)
        #expect(found.first?.isrc == "USUM72403305")
        let itunes = Data("""
        {"resultCount":1,"results":[{"kind":"song","trackName":"Espresso","artistName":"Sabrina Carpenter","trackTimeMillis":175459,
        "trackViewUrl":"https://music.apple.com/sa/album/espresso/1744253545?i=1744253558&uo=4","collectionName":"Espresso - Single"}]}
        """.utf8)
        #expect(SongLinkParsers.itunes(itunes).first?.url == "https://music.apple.com/sa/album/espresso/1744253545?i=1744253558")
        let isrc = Data("""
        {"isrc":"USUM72403305","recordings":[{"title":"Espresso","disambiguation":"explicit","relations":[
        {"url":{"resource":"https://music.youtube.com/watch?v=aB86Ub8dubQ"}},
        {"url":{"resource":"https://tidal.com/track/356276483"}},
        {"url":{"resource":"https://open.spotify.com/track/2qSkIjg1o9h3YT9RAgYN75"}}]},
        {"title":"Espresso (live)","relations":[{"url":{"resource":"https://open.spotify.com/track/LIVE"}}]}]}
        """.utf8)
        let links = SongLinkParsers.musicBrainzISRC(isrc, query: SongQuery(title: "Espresso", artists: ["Sabrina Carpenter"], durationMs: 175_000))
        #expect(links[.spotify] == "https://open.spotify.com/track/2qSkIjg1o9h3YT9RAgYN75")
        #expect(links[.tidal] == "https://tidal.com/track/356276483")
        #expect(SongLinkParsers.deezer(Data("not json".utf8)).isEmpty)
    }

    @Test func musicBrainzSearchKeepsOnlyRecordingsOfTheRightLength() {
        let body = Data("""
        {"recordings":[{"id":"05e5ca93-eb60-491b-9669-8bac0307d52d","title":"Espresso","length":106000,"artist-credit":[{"name":"Sabrina Carpenter"}]},
        {"id":"B013776B-4703-4f41-8743-25ac90abc623","title":"Espresso","length":175000,"artist-credit":[{"name":"Sabrina Carpenter"}]}]}
        """.utf8)
        let query = SongQuery(title: "Espresso", artists: ["Sabrina Carpenter"], durationMs: 175_000)
        #expect(SongLinkParsers.musicBrainzMatch(body, query: query)?.url
                == "https://musicbrainz.org/ws/2/recording/b013776b-4703-4f41-8743-25ac90abc623?inc=url-rels&fmt=json")
    }
}

@Suite struct ListenBrainzTests {
    private func object(_ data: Data?) -> [String: Any] {
        (data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]) ?? [:]
    }

    @Test func buildsAListenLikeTheDocumentation() {
        let listen = ListenBrainzListen(artist: "Amr Diab", track: "Tamally Maak", release: "Tamally Maak", durationMs: 280_000,
                                        mediaId: "EHqUWQDhdZk", streamed: true, listenedAt: 1_765_000_000)
        let body = object(ListenBrainzProtocol.submission(.single, [listen], clientVersion: "2.1"))
        #expect(body["listen_type"] as? String == "single")
        let payload = (body["payload"] as? [[String: Any]])?.first ?? [:]
        #expect(payload["listened_at"] as? Int == 1_765_000_000)
        let metadata = payload["track_metadata"] as? [String: Any] ?? [:]
        #expect(metadata["artist_name"] as? String == "Amr Diab")
        #expect(metadata["release_name"] as? String == "Tamally Maak")
        let info = metadata["additional_info"] as? [String: Any] ?? [:]
        #expect(info["duration_ms"] as? Int == 280_000)
        #expect(info["media_player"] as? String == "Koda")
        #expect(info["submission_client_version"] as? String == "2.1")
        #expect(info["music_service"] as? String == "music.youtube.com")
        #expect(info["origin_url"] as? String == "https://music.youtube.com/watch?v=EHqUWQDhdZk")
    }

    @Test func playingNowHasNoTimestampAndLocalFilesNoService() {
        let file = ListenBrainzListen(artist: "A", track: "T", release: "", durationMs: 0, mediaId: "local:x.mp3",
                                      streamed: false, listenedAt: nil)
        let body = object(ListenBrainzProtocol.submission(.playingNow, [file], clientVersion: ""))
        #expect(body["listen_type"] as? String == "playing_now")
        let payload = (body["payload"] as? [[String: Any]])?.first ?? [:]
        #expect(payload["listened_at"] == nil)
        let metadata = payload["track_metadata"] as? [String: Any] ?? [:]
        #expect(metadata["release_name"] == nil)
        let info = metadata["additional_info"] as? [String: Any] ?? [:]
        #expect(info["music_service"] == nil)
        #expect(info["duration_ms"] == nil)
        // playing_now and single carry exactly one listen.
        #expect(ListenBrainzProtocol.submission(.playingNow, [file, file], clientVersion: "") == nil)
        #expect(ListenBrainzProtocol.queuedType(count: 1) == .single)
        #expect(ListenBrainzProtocol.queuedType(count: 7) == .import)
    }

    @Test func readsTokensUsersAndRateLimits() {
        #expect(ListenBrainzProtocol.isTokenShaped("0d7d3d0e-2e5b-4f6a-9a1c-1a2b3c4d5e6f"))
        #expect(!ListenBrainzProtocol.isTokenShaped("short"))
        #expect(!ListenBrainzProtocol.isTokenShaped("has spaces in it ok"))
        #expect(ListenBrainzProtocol.validatedUser(J(["valid": true, "user_name": "koda"])) == "koda")
        #expect(ListenBrainzProtocol.validatedUser(J(["valid": false, "user_name": "koda"])) == nil)
        #expect(ListenBrainzProtocol.listenCount(J(["payload": ["count": 42]])) == 42)
        #expect(ListenBrainzProtocol.waitSeconds(status: 429, remaining: nil, resetIn: nil) == 10)
        #expect(ListenBrainzProtocol.waitSeconds(status: 429, remaining: "0", resetIn: "0") == 1)
        #expect(ListenBrainzProtocol.waitSeconds(status: 200, remaining: "0", resetIn: "7") == 7)
        #expect(ListenBrainzProtocol.waitSeconds(status: 200, remaining: "5", resetIn: "7") == 0)
    }

    @Test func countsAListenAfterHalfTheSongOrFourMinutes() {
        var clock = ListenClock()
        var fired = 0
        // A 3-minute song: a listen after 90 seconds heard.
        for t in 0...100 where clock.sample(id: "a", position: Double(t), playing: true, duration: 180, now: 1_765_000_000 + t) { fired += 1 }
        #expect(fired == 1)
        #expect(clock.startedAt == 1_765_000_000)
        // A seek forward is not listening.
        var seek = ListenClock()
        _ = seek.sample(id: "b", position: 0, playing: true, duration: 180, now: 0)
        let afterSeek = seek.sample(id: "b", position: 120, playing: true, duration: 180, now: 1)
        #expect(!afterSeek)
        #expect(seek.listened == 0)
        // 30 seconds or less never counts.
        var short = ListenClock()
        var shortFired = false
        for t in 0...30 where short.sample(id: "c", position: Double(t), playing: true, duration: 30, now: 1_765_000_000 + t) { shortFired = true }
        #expect(!shortFired)
        // A long song counts at 4 minutes.
        var long = ListenClock()
        var at = -1
        for t in 0...300 where long.sample(id: "d", position: Double(t), playing: true, duration: 900, now: 1_765_000_000 + t) { at = t }
        #expect(at == 240)
    }
}

@Suite struct LrcLibWordTimingTests {
    private let espresso = """
    version: "1.0"
    metadata:
      title: Espresso
      duration_ms: 175459
    lines:
    - text: "That's that me espresso "
      start_ms: 16774
      end_ms: 18890
      words:
      - text: "That's "
        start_ms: 16774
        end_ms: 17049
      - text: "that "
        start_ms: 17049
        end_ms: 17300
      - text: "me "
        start_ms: 17300
        end_ms: 17585
      - text: es
        start_ms: 17585
        end_ms: 17883
      - text: press
        start_ms: 17883
        end_ms: 18300
      - text: "o "
        start_ms: 18300
        end_ms: 18890
    - text: "(Yes)"
      start_ms: 18500
      end_ms: 19000
      words:
      - text: "(Yes)"
        start_ms: 18500
        end_ms: 19000
    - text: 'It''s next'
      start_ms: 19100
      end_ms: 20000
      words:
      - text: "It's "
        start_ms: 19100
        end_ms: 19500
      - text: next
        start_ms: 19500
        end_ms: 20000
    """

    @Test func readsWordsSyllablesAndBackgroundVocals() throws {
        let lines = try #require(LrcLibLyricsfile.parse(espresso))
        #expect(lines.count == 2)
        #expect(lines[0].text == "That's that me espresso")
        #expect(lines[0].time == 16.774)
        #expect(lines[0].words.count == 6)
        // The last word's trailing space is dropped; syllables join into one word.
        #expect(lines[0].words.last?.text == "o")
        let words = LyricWord.wholeWords(lines[0].words)
        #expect(words.map(\.text) == ["That's ", "that ", "me ", "espresso"])
        #expect(words[3].time == 17.585)
        #expect(words[3].end == 18.89)
        // "(Yes)" overlaps the line before it: background vocals under that line.
        #expect(lines[0].backgroundText == "(Yes)")
        #expect(lines[0].background.first?.time == 18.5)
        #expect(lines[1].text == "It's next")
        #expect(lines.map(\.id) == [0, 1])
    }

    @Test func keepsArabicWordsWholeWithTheirMarks() throws {
        let file = """
        lines:
        - text: "حَبيبي يا نورَ العين"
          start_ms: 1000
          end_ms: 4000
          words:
          - text: "حَبي"
            start_ms: 1000
            end_ms: 1400
          - text: "بي "
            start_ms: 1400
            end_ms: 1800
          - text: "يا "
            start_ms: 1800
            end_ms: 2200
          - text: "نورَ "
            start_ms: 2200
            end_ms: 3000
          - text: "\\u0627لعين"
            start_ms: 3000
            end_ms: 4000
        """
        let lines = try #require(LrcLibLyricsfile.parse(file))
        let words = LyricWord.wholeWords(lines[0].words)
        // A word ending in a vowel mark (نورَ) keeps its space; syllables of حبيبي join.
        #expect(words.map(\.text) == ["حَبيبي ", "يا ", "نورَ ", "العين"])
        #expect(words.map(\.text).joined() == lines[0].text)
        #expect(words[0].end == 1.8)
    }

    @Test func refusesWhatItCannotRead() {
        #expect(LrcLibLyricsfile.parse("lines:\n- text: \"x\"\n  start_ms: oops") == nil)
        #expect(LrcLibLyricsfile.parse("lines:\n- text: \"no words\"\n  start_ms: 10\n  end_ms: 20") == nil)
        #expect(LrcLibLyricsfile.parse("") == nil)
        #expect(LrcLibLyricsfile.unquote("\"a\\\"b\"") == "a\"b")
        #expect(LrcLibLyricsfile.unquote("'it''s'") == "it's")
    }
}

@Suite struct PlaybackExtrasTests {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Riyadh")!
        return c
    }

    private func date(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))!
    }

    @Test func endTimeIsTodayOrTomorrow() {
        let now = date(2026, 12, 11, 22, 30)
        #expect(SleepTimerMath.nextEnd(hour: 23, minute: 15, after: now, calendar: calendar) == date(2026, 12, 11, 23, 15))
        #expect(SleepTimerMath.nextEnd(hour: 1, minute: 0, after: now, calendar: calendar) == date(2026, 12, 12, 1, 0))
        // The same minute as now means tomorrow, not a timer that ends at once.
        #expect(SleepTimerMath.nextEnd(hour: 22, minute: 30, after: now, calendar: calendar) == date(2026, 12, 12, 22, 30))
    }

    @Test func endTimeKeepsWallClockAcrossDaylightSaving() {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        let now = c.date(from: DateComponents(year: 2026, month: 3, day: 28, hour: 23, minute: 0))!
        let end = SleepTimerMath.nextEnd(hour: 7, minute: 0, after: now, calendar: c)
        #expect(c.component(.hour, from: end) == 7)
        #expect(end.timeIntervalSince(now) == 7 * 3600) // one hour skipped that night
    }

    @Test func recentlyHeardCoversTheLastDay() {
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        func play(_ id: String, hoursAgo: Double) -> PlayRecord {
            PlayRecord(song: Song(id: id, title: id, artist: "A"), date: now.addingTimeInterval(-hoursAgo * 3600), seconds: 60)
        }
        let plays = [play("old", hoursAgo: 30), play("a", hoursAgo: 20), play("b", hoursAgo: 1)]
        #expect(RecentlyHeard.ids(in: plays, now: now) == ["a", "b"])
        #expect(RecentlyHeard.ids(in: [], now: now).isEmpty)
    }

    @Test func keyboardSeekStaysInsideTheVideo() {
        #expect(KeyboardSeek.target(from: 5, by: -10, duration: 100) == 0)
        #expect(KeyboardSeek.target(from: 95, by: 10, duration: 100) == 99)
        #expect(KeyboardSeek.target(from: 50, by: 10, duration: 0) == 60)
    }
}

@Suite struct SearchBestMatchTests {
    @Test func readsSuggestionsAndTheArtistBestMatch() throws {
        let found = MusicAPI.parseSuggestions(try Fixture.json("music_search_suggestions"))
        #expect(found.queries.first == "amr diab")
        #expect(found.results.first?.kind == .artist)
        #expect(found.results.contains { $0.song?.id == "EHqUWQDhdZk" })
        #expect(MusicAPI.bestArtist(found, query: "Amr  DIAB")?.title == "Amr Diab")
        #expect(MusicAPI.bestArtist(found, query: "diab amr")?.title == "Amr Diab")
        #expect(MusicAPI.bestArtist(found, query: "amr diab getlak") == nil)
    }
}
