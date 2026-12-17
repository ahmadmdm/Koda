import Foundation
import Testing
@testable import Koda

@MainActor
@Suite struct SearchSessionTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SearchSession-\(UUID())")
    private func card(_ id: String) -> MusicCard {
        MusicCard(kind: .artist, id: id, title: id, subtitle: "")
    }

    @Test func editAndResubmitRejectAnOlderAnswer() async {
        let offline = OfflineStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let search = SearchSession<MusicCard>()
        search.begin("first")
        let first = search.id
        await search.load(key: UUID().uuidString, online: true, offline: offline) {
            search.edit("first ")
            #expect(search.submitted == "first")
            search.edit("new")
            #expect(search.submitted.isEmpty && !search.loading)
            search.begin("first")
            return ([card("stale")], "next")
        }
        #expect(search.id != first)
        #expect(search.items.isEmpty && search.loading && search.continuation == nil)
    }

    @Test func duplicateRowsAndCyclicTokens() async {
        let offline = OfflineStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let search = SearchSession<MusicCard>()
        search.begin("test")
        await search.load(key: UUID().uuidString, online: true, offline: offline) {
            ([card("a"), card("a")], "one")
        }
        await search.loadMore("one") { ([card("a"), card("b"), card("b")], "two") }
        await search.loadMore("two") { ([card("c")], "one") }
        #expect(search.items.map(\.id) == ["a", "b", "c"])
        #expect(search.continuation == nil)
    }

    @Test func failedPageCanRetryAndStalePageCannotAppend() async {
        let offline = OfflineStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let search = SearchSession<MusicCard>()
        search.begin("test")
        await search.load(key: UUID().uuidString, online: true, offline: offline) { ([card("one")], "next") }
        await search.loadMore("next") { throw URLError(.timedOut) }
        #expect(search.pageFailed && search.continuation == "next")
        #expect(search.items.map(\.id) == ["one"])
        search.retryPage()
        #expect(!search.pageFailed)
        await search.loadMore("next") {
            search.begin("new")
            return ([card("stale")], "more")
        }
        #expect(search.items.isEmpty && search.loading)
        #expect(search.continuation == nil)
    }

    @Test func offlineResultsAreIdentifiedAndNeverFetch() async {
        let offline = OfflineStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let search = SearchSession<MusicCard>()
        let key = UUID().uuidString
        await offline.saveSearchInBackground([card("saved")], key: key)
        search.begin("search")
        await search.load(key: key, online: false, offline: offline) {
            Issue.record("Unexpected fetch")
            return ([], nil)
        }
        #expect(search.saved && !search.loading && search.error == nil)
        #expect(search.items.map(\.id) == ["saved"])
    }

    @Test func hiddenVideosAndShortsAreNotQueued() {
        let visible = Video(id: "1", title: "One", channel: "A")
        let hidden = Video(id: "2", title: "Two", channel: "B")
        let short = Video(id: "3", title: "Three", channel: "C", isShort: true)
        let channel = ChannelSummary(id: "4", name: "Four")
        let results: [VideoSearchResult] = [.video(visible), .video(hidden), .channel(channel), .video(short)]
        let shown = results.visibleResults(hideShorts: true) { $0.channel == "B" }
        #expect(shown == [.video(visible), .channel(channel)])
    }

    @Test func savingDisabledByStringPreference() throws {
        let name = "SearchPreference-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("NO", forKey: RecentSearches.enabledKey)
        #expect(!RecentSearches.isEnabled(in: defaults))
        defaults.set("YES", forKey: RecentSearches.enabledKey)
        #expect(RecentSearches.isEnabled(in: defaults))
    }

    @Test func arabicSearchVariants() {
        #expect(RecentSearches.deduplicated(["مُحَمَّد", "محمد", "  محمّد  ", "رَحْمَٰن", "رحمن"]) == ["مُحَمَّد", "رَحْمَٰن"])
    }
}
