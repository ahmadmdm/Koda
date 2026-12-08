import Foundation
import Testing
@testable import Koda

@Suite struct OfflineStoreTests {
    @Test @MainActor func musicHomeSnapshotRoundTrips() {
        let store = OfflineStore()
        let song = Song(id: "abc", title: "Song", artist: "Artist", duration: 200, thumbnail: nil)
        let card = MusicCard(kind: .song, id: "abc", title: "Song", subtitle: "Artist", thumbnail: nil, song: song)
        let home = MusicHome(shelves: [MusicShelf(title: "Shelf", items: [card])], continuation: "next")
        let snapshot = MusicHomeSnapshot(home: home, quickPicks: [song], tasteShelf: nil, date: .now)
        store.saveMusicHome(snapshot, key: "round-trip")
        let loaded = store.musicHome(key: "round-trip")
        #expect(loaded?.home.shelves.first?.items.first?.id == "abc")
        #expect(loaded?.home.continuation == "next")
        #expect(loaded?.quickPicks.first?.title == "Song")
    }

    @Test func videoSearchResultsAreCodable() throws {
        let results: [VideoSearchResult] = [
            .video(Video(id: "v", title: "Video", channel: "Channel")),
            .channel(ChannelSummary(id: "c", name: "Channel")),
            .playlist(VideoPlaylistSummary(id: "p", title: "Playlist", channel: "Channel")),
        ]
        let data = try JSONEncoder().encode(results)
        let decoded = try JSONDecoder().decode([VideoSearchResult].self, from: data)
        #expect(decoded.map(\.id) == results.map(\.id))
    }

    @Test @MainActor func transcriptRoundTrips() {
        let store = OfflineStore()
        let cues = [CaptionCue(start: 1, end: 2.5, text: "hello")]
        store.saveTranscript(cues, id: "video")
        #expect(store.transcript(id: "video") == cues)
    }
}
