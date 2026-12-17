import Foundation
import Testing
@testable import Koda

@MainActor
@Suite struct RecentSearchesTests {
    private func store() throws -> (LibraryStore, ProfileStore) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("RecentSearchesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let profiles = ProfileStore(files: ProfileFiles(base: dir))
        return (LibraryStore(profiles: profiles), profiles)
    }

    @Test func newestFirst() throws {
        let (library, _) = try store()
        for q in ["fairuz", "umm kulthum", "abdel halim"] { library.recordSearch(q, mode: .music, incognito: false, saving: true) }
        #expect(library.recentSearches(.music) == ["abdel halim", "umm kulthum", "fairuz"])
    }

    @Test func trimsAndIgnoresEmpty() throws {
        let (library, _) = try store()
        #expect(!library.recordSearch("   \n", mode: .music, incognito: false, saving: true))
        #expect(!library.recordSearch("", mode: .video, incognito: false, saving: true))
        library.recordSearch("  محمد عبده  ", mode: .music, incognito: false, saving: true)
        #expect(library.recentSearches(.music) == ["محمد عبده"])
        #expect(library.recentSearches(.video).isEmpty)
    }

    @Test func dedupesCaseAndDiacriticInsensitivelyKeepingTheNewestSpelling() throws {
        let (library, _) = try store()
        library.recordSearch("Beyonce", mode: .music, incognito: false, saving: true)
        library.recordSearch("other", mode: .music, incognito: false, saving: true)
        library.recordSearch("BEYONCÉ", mode: .music, incognito: false, saving: true)
        #expect(library.recentSearches(.music) == ["BEYONCÉ", "other"])
        // Arabic harakat don't make a different search.
        library.recordSearch("مُحَمَّد", mode: .music, incognito: false, saving: true)
        library.recordSearch("محمد", mode: .music, incognito: false, saving: true)
        #expect(library.recentSearches(.music) == ["محمد", "BEYONCÉ", "other"])
    }

    @Test func capsAtTwenty() throws {
        let (library, _) = try store()
        for i in 0..<30 { library.recordSearch("q\(i)", mode: .video, incognito: false, saving: true) }
        let recent = library.recentSearches(.video)
        #expect(recent.count == RecentSearches.limit)
        #expect(recent.first == "q29")
        #expect(recent.last == "q10")
        #expect(library.data.videoSearches.count == RecentSearches.limit)
    }

    @Test func olderLibrariesAreShownDedupedAndCapped() {
        let legacy = ["a", "A", " ", "b"] + (0..<40).map { "x\($0)" }
        let shown = RecentSearches.deduplicated(legacy)
        #expect(shown.prefix(3) == ["a", "b", "x0"])
        #expect(shown.count == RecentSearches.limit)
    }

    @Test func musicAndVideoAreSeparate() throws {
        let (library, _) = try store()
        library.recordSearch("song", mode: .music, incognito: false, saving: true)
        library.recordSearch("video", mode: .video, incognito: false, saving: true)
        #expect(library.recentSearches(.music) == ["song"])
        #expect(library.recentSearches(.video) == ["video"])
        library.clearSearches(.music)
        #expect(library.recentSearches(.music).isEmpty)
        #expect(library.recentSearches(.video) == ["video"])
        library.clearSearches()
        #expect(library.recentSearches(.video).isEmpty)
    }

    @Test func removeDeletesOnlyThatQuery() throws {
        let (library, _) = try store()
        for q in ["a", "b", "c"] { library.recordSearch(q, mode: .music, incognito: false, saving: true) }
        library.removeSearch("B", mode: .music)
        #expect(library.recentSearches(.music) == ["c", "a"])
    }

    @Test func notRecordedWhileIncognitoOrWhenSavingIsOff() throws {
        let (library, _) = try store()
        #expect(!library.recordSearch("secret", mode: .music, incognito: true, saving: true))
        #expect(!library.recordSearch("secret", mode: .video, incognito: true, saving: true))
        #expect(!library.recordSearch("off", mode: .music, incognito: false, saving: false))
        #expect(library.recentSearches(.music).isEmpty)
        #expect(library.recentSearches(.video).isEmpty)
    }

    @Test func savingDefaultsToOn() throws {
        let defaults = try #require(UserDefaults(suiteName: "RecentSearchesTests-\(UUID().uuidString)"))
        #expect(RecentSearches.isEnabled(in: defaults))
        defaults.set(false, forKey: RecentSearches.enabledKey)
        #expect(!RecentSearches.isEnabled(in: defaults))
    }

    @Test func keptPerProfileAndAcrossRelaunch() throws {
        let (library, profiles) = try store()
        let first = try #require(profiles.activeId)
        library.recordSearch("first profile", mode: .music, incognito: false, saving: true)
        let second = try #require(library.createProfile(name: "Second", emoji: "🙂", colour: 0))
        #expect(library.recentSearches(.music).isEmpty)
        library.recordSearch("second profile", mode: .music, incognito: false, saving: true)
        library.switchProfile(to: first)
        #expect(library.recentSearches(.music) == ["first profile"])
        library.switchProfile(to: second.id)
        #expect(library.recentSearches(.music) == ["second profile"])
        library.flush()
        // A relaunch reads the same profile's list from disk.
        let again = LibraryStore(profiles: ProfileStore(files: profiles.files))
        #expect(again.recentSearches(.music) == ["second profile"])
    }
}
