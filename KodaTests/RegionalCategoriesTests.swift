import Foundation
import Testing
@testable import Koda

@Suite struct RegionalCatalogTests {
    @Test func saudiLeadsWithChartKhaleejiAndShilat() {
        let ids = RegionalCatalog.categoryIds(for: "SA")
        #expect(Array(ids.prefix(3)) == ["top", "trending", "khaleeji"])
        for id in ["shilat", "arabic", "egyptian", "levant", "iraqi", "tarab", "anasheed", "new", "pop", "hipHop"] {
            #expect(ids.contains(id), "SA is missing \(id)")
        }
        #expect(!ids.contains("mahraganat"))
        #expect(Set(ids).count == ids.count)
    }

    @Test func everyGulfCountryGetsTheGulfList() {
        for region in ["AE", "KW", "QA", "BH", "OM", "sa"] {
            #expect(RegionalCatalog.categoryIds(for: region) == RegionalCatalog.categoryIds(for: "SA"))
        }
    }

    @Test func egyptLeadsWithEgyptianAndMahraganat() {
        let ids = RegionalCatalog.categoryIds(for: "EG")
        #expect(Array(ids.prefix(5)) == ["top", "trending", "egyptian", "mahraganat", "shaabi"])
        #expect(!ids.contains("shilat"))
    }

    @Test func otherArabRegionsLeadWithTheirOwnMusic() {
        #expect(RegionalCatalog.categoryIds(for: "LB")[2] == "levant")
        #expect(RegionalCatalog.categoryIds(for: "IQ")[2] == "iraqi")
        #expect(RegionalCatalog.categoryIds(for: "MA")[2] == "maghrebi")
        #expect(RegionalCatalog.categoryIds(for: "YE")[2] == "yemeni")
        for region in ["LB", "IQ", "MA", "YE", "SD", "JO", "TN"] {
            let ids = RegionalCatalog.categoryIds(for: region)
            #expect(Set(ids).count == ids.count, "\(region) repeats a category")
        }
    }

    @Test func nonArabRegionsUseYouTubeGenres() {
        let us = RegionalCatalog.categoryIds(for: "US")
        #expect(Array(us.prefix(4)) == ["top", "trending", "new", "pop"])
        #expect(!us.contains("shilat") && !us.contains("khaleeji"))
        #expect(RegionalCatalog.categoryIds(for: "IN")[3] == "bollywood")
        #expect(RegionalCatalog.categoryIds(for: "KR")[3] == "kpop")
        #expect(RegionalCatalog.categoryIds(for: "MX")[3] == "latin")
        let mx = RegionalCatalog.categoryIds(for: "MX")
        #expect(Set(mx).count == mx.count)
        // Every non-chart category is a YouTube genre there.
        let genres = RegionalCatalog.categories(for: "US").filter { !["top", "trending", "new"].contains($0.id) }
        #expect(genres.allSatisfy { if case .genre = $0.source { true } else { false } })
    }

    @Test func everyIdResolvesToACategory() {
        for region in ["SA", "EG", "LB", "IQ", "MA", "YE", "SD", "US", "IN", "JP", "NG"] {
            #expect(RegionalCatalog.categories(for: region).count == RegionalCatalog.categoryIds(for: region).count, "\(region)")
        }
    }

    @Test func sourcesMatchWhatYouTubeOffers() {
        let byId = Dictionary(uniqueKeysWithValues: RegionalCatalog.categories(for: "SA").map { ($0.id, $0) })
        #expect(byId["top"]?.source == .topSongs)
        #expect(byId["trending"]?.source == .trending)
        #expect(byId["new"]?.source == .newReleases)
        if case .genre(let params, _) = byId["khaleeji"]?.source { #expect(params == "ggMPOg1uX3B5UlMzM3VYY3Uz") } else { Issue.record("khaleeji") }
        if case .search(let query, _, let parent) = byId["shilat"]?.source {
            #expect(query == "شيلات")
            #expect(parent == "ggMPOg1uX3B5UlMzM3VYY3Uz")
        } else { Issue.record("shilat") }
    }

    @Test func chartCountries() {
        #expect(RegionalCatalog.chartCountry(for: "SA") == "SA")
        #expect(RegionalCatalog.chartCountry(for: "EG") == "EG")
        #expect(RegionalCatalog.chartCountry(for: "AE") == "AE")
        #expect(RegionalCatalog.chartCountry(for: "KW") == "SA")
        #expect(RegionalCatalog.chartCountry(for: "IQ") == "SA")
        #expect(RegionalCatalog.chartCountry(for: "LY") == "EG")
        #expect(RegionalCatalog.chartCountry(for: "LB") == "AE")
        #expect(RegionalCatalog.chartCountry(for: "US") == "US")
        #expect(RegionalCatalog.chartCountry(for: "AQ") == "ZZ")
        #expect(RegionalCatalog.englishCountryName("SA") == "Saudi Arabia")
        #expect(RegionalCatalog.englishCountryName("ZZ") == "Global")
    }

    @Test func genreParamsMatchTheLiveMoodsPage() throws {
        // The Moods & genres page captured with gl=SA, hl=ar lists every params value the catalog uses.
        let live = Set(MusicAPI.parseMoods(try Fixture.json("regional_moods_SA_ar")).flatMap(\.categories).map(\.params))
        for genre in RegionalCatalog.genres.values { #expect(live.contains(genre.params), "\(genre.id) params not on YouTube Music") }
    }

    @Test func arabicKeywordMatching() {
        let cards = [
            MusicCard(kind: .playlist, id: "a", title: "أفضل شيلات ٢٠٢٦", subtitle: ""),
            MusicCard(kind: .playlist, id: "b", title: "Swingin' Christmas", subtitle: ""),
            MusicCard(kind: .playlist, id: "c", title: "أناشيد إسلامية", subtitle: ""),
            MusicCard(kind: .album, id: "d", title: "شيلات", subtitle: ""),
        ]
        #expect(MusicAPI.playlists(cards, matching: ["شيلات"]).map(\.id) == ["a"])
        #expect(MusicAPI.playlists(cards, matching: ["اناشيد"]).map(\.id) == ["c"])
    }
}

@Suite struct RegionalParsingTests {
    @Test func parsesSaudiCharts() throws {
        let charts = MusicAPI.parseCharts(try Fixture.json("regional_charts_SA_ar"))
        #expect(charts.playlists.count >= 2)
        #expect(charts.playlists.allSatisfy { $0.id.hasPrefix("VL") })
        #expect(charts.trending != nil)
        #expect(charts.artists.count >= 10)
        #expect(charts.artists.allSatisfy { $0.id.hasPrefix("UC") })
    }

    @Test func picksTheTopSongsChartNotTheVideosChart() throws {
        let (cards, _) = MusicAPI.parseSearch(try Fixture.json("regional_top_search_SA_ar"))
        let charts = MusicAPI.parseCharts(try Fixture.json("regional_charts_SA_ar"))
        let pick = try #require(MusicAPI.pickTopSongsPlaylist(cards, excluding: Set(charts.playlists.map(\.id))))
        #expect(pick.id.hasPrefix(MusicAPI.chartPlaylistPrefix))
        #expect(!pick.title.contains("فيديو"))
        #expect(pick.title.contains("السعودية"))
    }

    @Test func parsesKhaleejiGenrePage() throws {
        let (songs, shelves) = MusicAPI.parseGenrePage(try Fixture.json("regional_genre_khaleeji_SA_ar"))
        #expect(songs.count >= 20)
        #expect(songs.allSatisfy { $0.id.count == 11 && !$0.title.isEmpty })
        #expect(songs.filter { !$0.artist.isEmpty }.count >= songs.count * 9 / 10)
        let kinds = Set(shelves.flatMap(\.items).map(\.kind))
        #expect(kinds.contains(.playlist) && kinds.contains(.album))
        // The Shilat chip borrows the Khaleeji page's own Shilat playlists.
        #expect(!MusicAPI.playlists(shelves.flatMap(\.items), matching: ["شيلات", "شيلة"]).isEmpty)
    }

    @Test func arabicGenreHoldsEgyptianAndLevantinePlaylists() throws {
        let (_, shelves) = MusicAPI.parseGenrePage(try Fixture.json("regional_genre_arabic_SA_ar"))
        let cards = shelves.flatMap(\.items)
        #expect(!MusicAPI.playlists(cards, matching: ["مصر", "مصري"]).isEmpty)
        #expect(!MusicAPI.playlists(cards, matching: ["شامي", "شامية", "لبناني"]).isEmpty)
    }

    @Test func parsesNewReleases() throws {
        let (shelves, mixes) = MusicAPI.parseNewReleases(try Fixture.json("regional_new_releases_SA_ar"))
        #expect(shelves.count >= 2)
        #expect(!mixes.isEmpty)
        #expect(mixes.allSatisfy { $0.id.hasPrefix("VL") })
    }

    @Test func parsesShilatSongSearch() throws {
        let (cards, next) = MusicAPI.parseSearch(try Fixture.json("regional_shilat_songs_SA_ar"))
        let songs = cards.compactMap(\.song)
        #expect(songs.count >= 10)
        #expect(next != nil)
    }

    @Test func cacheRoundTripsAndExpires() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let category = RegionalCatalog.categories(for: "SA")[0]
        let key = RegionalCache.key(category, region: "SA", language: "ar")
        #expect(key == "SA-ar-top")
        let page = RegionalCategoryPage(songs: [Song(id: "abcdefghijk", title: "t", artist: "a")], shelves: [],
                                        date: Date(timeIntervalSinceNow: -4 * 3600))
        RegionalCache(directory: dir).store(page, key: key)
        // A new instance reads it back from disk.
        let loaded = try #require(RegionalCache(directory: dir).page(key))
        #expect(loaded.songs.map(\.id) == ["abcdefghijk"])
        #expect(!RegionalCache.shared.isFresh(loaded, ttl: category.timeToLive))
        #expect(RegionalCache.shared.isFresh(loaded, ttl: 12 * 3600))
    }
}

/// Live: every Saudi category returns songs. Runs only with `TEST_RUNNER_KODA_LIVE=1`.
@Suite struct RegionalLiveTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KODA_LIVE"] == "1"))
    func everySaudiCategoryHasSongs() async throws {
        let defaults = UserDefaults.standard
        let saved = (defaults.object(forKey: "contentRegion"), defaults.object(forKey: "contentLanguage"))
        defaults.set("SA", forKey: "contentRegion")
        defaults.set("ar", forKey: "contentLanguage")
        defer {
            defaults.set(saved.0, forKey: "contentRegion")
            defaults.set(saved.1, forKey: "contentLanguage")
        }
        for category in RegionalCatalog.categories(for: "SA") {
            let page = try await MusicAPI.regionalPage(category, region: "SA")
            let sample = page.songs.prefix(3).map { "\($0.title) — \($0.artist)" }.joined(separator: " | ")
            let lists = page.shelves.flatMap(\.items).filter { $0.kind == .playlist }.prefix(3).map(\.title).joined(separator: " | ")
            print("LIVE [\(category.id)] \(category.title): \(page.songs.count) songs: \(sample) || playlists: \(lists)")
            #expect(page.songs.count >= 10, "\(category.id)")
        }
    }
}
