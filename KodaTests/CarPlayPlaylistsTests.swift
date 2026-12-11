import Foundation
import Testing
@testable import Koda

@Suite struct CarPlayPlaylistsTests {
    private func song(_ id: String) -> Song { Song(id: id, title: "Song \(id)", artist: "Artist") }
    private func songs(_ range: Range<Int>, prefix: String = "s") -> [Song] { range.map { song("\(prefix)\($0)") } }
    private func card(_ id: String, _ subtitle: String = "Ahmad • 12 songs", kind: MusicKind = .playlist) -> MusicCard {
        MusicCard(kind: kind, id: id, title: "Playlist \(id)", subtitle: subtitle, thumbnail: nil)
    }

    private func entries(_ section: CarPlayPlaylistSection) -> [CarPlayPlaylistEntry] {
        section.rows.compactMap { if case .playlist(let e) = $0 { e } else { nil } }
    }

    // MARK: Sections

    @Test func signedOutShowsLocalPlaylistsAndAHint() {
        let p = LocalPlaylist(name: "Road trip", songs: [song("a"), song("b")])
        let sections = CarPlayPlaylistCatalog.sections(CarPlayPlaylistInputs(liked: [song("x")], local: [p]))
        #expect(sections.count == 3)
        #expect(entries(sections[0]).map(\.source) == [.liked, .downloads])
        #expect(entries(sections[0]).map(\.count) == [1, 0])
        #expect(entries(sections[1]).map(\.source) == [.local(p.id)])
        #expect(entries(sections[1]).first?.count == 2)
        #expect(sections[2].rows == [.signedOut])
    }

    @Test func accountLoadingShowsALoadingRowOnlyWithoutCache() {
        var inputs = CarPlayPlaylistInputs(accountState: .loading)
        var account = CarPlayPlaylistCatalog.sections(inputs)[1]
        #expect(account.rows.count == 2)
        #expect(account.rows.last == .loading)
        #expect(entries(account).first?.source == .account("VLLM"))

        inputs.account = [card("VLPL1")]
        account = CarPlayPlaylistCatalog.sections(inputs)[1]
        #expect(!account.rows.contains(.loading))
        #expect(entries(account).map(\.source) == [.account("VLLM"), .account("VLPL1")])
    }

    @Test func offlineAndFailedRowsAppearOnlyWhenNothingIsCached() {
        #expect(CarPlayPlaylistCatalog.sections(CarPlayPlaylistInputs(accountState: .offline))[1].rows.last == .offline)
        #expect(CarPlayPlaylistCatalog.sections(CarPlayPlaylistInputs(accountState: .failed))[1].rows.last == .failed)
        let cached = CarPlayPlaylistCatalog.sections(CarPlayPlaylistInputs(account: [card("PL1")], accountState: .offline))[1]
        #expect(!cached.rows.contains(.offline))
        #expect(entries(cached).count == 2)
    }

    @Test func savedPlaylistsSkipAlbumsAndAccountDuplicates() {
        let inputs = CarPlayPlaylistInputs(saved: [card("PL1"), card("VLPL2"), card("MPRE1", kind: .album)],
                                           account: [card("VLPL1"), card("VLLM"), card("MPRE2", kind: .album)],
                                           accountState: .loaded)
        let sections = CarPlayPlaylistCatalog.sections(inputs)
        // The account's own "Liked music" row isn't repeated from its list, and albums stay out.
        #expect(entries(sections[1]).map(\.source) == [.account("VLLM"), .account("VLPL1")])
        #expect(entries(sections[2]).map(\.source) == [.saved("VLPL2")])
    }

    @Test func sourceKeysIgnoreTheVLPrefix() {
        #expect(CarPlayPlaylistSource.account("VLPL1").key == CarPlayPlaylistSource.saved("PL1").key)
        #expect(CarPlayPlaylistSource.liked.key != CarPlayPlaylistSource.downloads.key)
    }

    @Test func subtitlesGiveTheSongCount() {
        #expect(CarPlayPlaylistCatalog.songCount(in: "Ahmad • 25 songs") == 25)
        #expect(CarPlayPlaylistCatalog.songCount(in: "Playlist • Ahmad • 1,204 tracks") == 1204)
        #expect(CarPlayPlaylistCatalog.songCount(in: "Ahmad • 2024") == nil)
        #expect(CarPlayPlaylistCatalog.cleanSubtitle("Playlist • Ahmad • 25 songs") == "Ahmad • 25 songs")
        #expect(CarPlayPlaylistCatalog.cleanSubtitle("Ahmad • 25 songs") == "Ahmad • 25 songs")
    }

    // MARK: Home

    @Test func homeShelfPutsRecentFirstAndSkipsEmpty() {
        let liked = CarPlayPlaylistCatalog.likedEntry([song("a")])
        let downloads = CarPlayPlaylistCatalog.downloadsEntry([])
        let p = CarPlayPlaylistCatalog.localEntry(LocalPlaylist(name: "P", songs: [song("b")]))
        let remote = CarPlayPlaylistCatalog.remoteEntry(card("PL9", "Ahmad"), saved: false)
        let shelf = CarPlayPlaylistCatalog.homeShelf([liked, downloads, p, remote], recentKeys: [remote.source.key, "gone"], limit: 3)
        #expect(shelf.map(\.source.key) == [remote.source.key, liked.source.key, p.source.key])
        #expect(CarPlayPlaylistCatalog.homeShelf([liked], recentKeys: [], limit: 0).isEmpty)
    }

    @Test func rememberKeepsTheNewestFirstWithoutRepeats() {
        var keys = CarPlayPlaylistCatalog.remember("a", in: [])
        keys = CarPlayPlaylistCatalog.remember("b", in: keys)
        keys = CarPlayPlaylistCatalog.remember("a", in: keys)
        #expect(keys == ["a", "b"])
        #expect(CarPlayPlaylistCatalog.remember("z", in: (0..<20).map(String.init), limit: 5).count == 5)
    }

    // MARK: Paging

    @Test func pagerAppendsUntilTheCap() {
        var pager = CarPlaySongPager(cap: CarPlaySongPager.cap(maximumItemCount: 12, reservedRows: 2))
        #expect(pager.cap == 10)
        pager.reset(songs(0..<6), next: "t1")
        #expect(pager.canLoadMore)
        pager.append(songs(4..<9), next: "t2")   // 4 and 5 repeat
        #expect(pager.songs.count == 9)
        pager.append(songs(9..<20), next: "t3")
        #expect(pager.songs.count == 10)
        #expect(!pager.canLoadMore)
        #expect(pager.continuation == nil)
    }

    @Test func pagerStopsOnALoopingOrMissingToken() {
        var pager = CarPlaySongPager(cap: 500)
        pager.reset(songs(0..<5), next: "t")
        pager.append(songs(0..<5), next: "t")
        #expect(!pager.canLoadMore)
        pager.reset(songs(0..<5), next: "")
        #expect(!pager.canLoadMore)
        pager.reset(songs(0..<5), next: nil)
        #expect(pager.continuation == nil)
    }

    @Test func pagerLoadsOnItsOwnOnlyUpToTheAutomaticLimit() {
        var pager = CarPlaySongPager(cap: 500)
        pager.reset(songs(0..<50), next: "t")
        #expect(pager.shouldLoadAutomatically)
        pager.isLoading = true
        #expect(!pager.shouldLoadAutomatically)
        pager.append(songs(50..<CarPlaySongPager.automaticLimit), next: "t2")
        #expect(!pager.shouldLoadAutomatically)
        #expect(pager.canLoadMore)
        pager.failed = true
        #expect(pager.canLoadMore)
    }
}
