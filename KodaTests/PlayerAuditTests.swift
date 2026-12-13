import Foundation
import Testing
@testable import Koda

/// Fixes from the player audit: queue moves that trapped, a new audio route starting the music over
/// a video, and the loudness of a cached song being dropped.
@Suite struct PlayerAuditTests {
    private func songs(_ count: Int) -> [Song] {
        (0..<count).map { Song(id: "s\($0)", title: "Song \($0)", artist: "Artist") }
    }

    // MARK: Up Next moves

    @Test func aMoveWithOffsetsPastUpNextIsRefusedInsteadOfTrapping() {
        // Cloud Live's queue_move sends absolute queue positions: with the song at index 12 of 20, moving
        // the 2nd upcoming song to the 4th place arrives as 14 -> 17, while Up Next holds 7 songs.
        // `move(fromOffsets:toOffset:)` traps on a destination past the end.
        let upNext = songs(7)
        #expect(MusicPlayer.moving(upNext, from: IndexSet(integer: 14), to: 17) == nil)
        // At the start of the queue too: "to the end" of 5 upcoming songs arrives as destination 6.
        #expect(MusicPlayer.moving(songs(5), from: IndexSet(integer: 1), to: 6) == nil)
        // A source past the end, or nothing to move, is refused as well.
        #expect(MusicPlayer.moving(upNext, from: IndexSet(integer: 7), to: 0) == nil)
        #expect(MusicPlayer.moving(upNext, from: IndexSet(), to: 0) == nil)
        #expect(MusicPlayer.moving(upNext, from: IndexSet(integer: 0), to: -1) == nil)
    }

    @Test func aMoveWithinUpNextReordersIt() throws {
        let upNext = songs(3)
        // List's offsets: the destination is the gap before which the rows go, `count` being the end.
        let toEnd = try #require(MusicPlayer.moving(upNext, from: IndexSet(integer: 0), to: 3))
        #expect(toEnd.map(\.id) == ["s1", "s2", "s0"])
        let toStart = try #require(MusicPlayer.moving(upNext, from: IndexSet(integer: 2), to: 0))
        #expect(toStart.map(\.id) == ["s2", "s0", "s1"])
        let two = try #require(MusicPlayer.moving(songs(4), from: IndexSet([0, 1]), to: 4))
        #expect(two.map(\.id) == ["s2", "s3", "s0", "s1"])
    }

    // MARK: A new audio route

    @Test func aNewRouteNeverStartsTheMusicOverAVideo() {
        // AirPods connected while a video plays (the music was paused when it opened).
        #expect(!MusicPlayer.resumesOnNewRoute(wantsPlayback: false, resumeOnBluetooth: true, hasSong: true,
                                               position: 90, isBluetoothOrCar: true, videoOwnsPlayback: true))
        #expect(!MusicPlayer.resumesOnNewRoute(wantsPlayback: true, resumeOnBluetooth: true, hasSong: true,
                                               position: 90, isBluetoothOrCar: true, videoOwnsPlayback: true))
    }

    @Test func resumeWhenBluetoothConnectsIsForBluetoothAndCarRoutes() {
        // The car connects: the paused song carries on.
        #expect(MusicPlayer.resumesOnNewRoute(wantsPlayback: false, resumeOnBluetooth: true, hasSong: true,
                                              position: 90, isBluetoothOrCar: true, videoOwnsPlayback: false))
        // Wired headphones plugged in while paused: stay paused.
        #expect(!MusicPlayer.resumesOnNewRoute(wantsPlayback: false, resumeOnBluetooth: true, hasSong: true,
                                               position: 90, isBluetoothOrCar: false, videoOwnsPlayback: false))
        // The setting off, or a song that had barely started.
        #expect(!MusicPlayer.resumesOnNewRoute(wantsPlayback: false, resumeOnBluetooth: false, hasSong: true,
                                               position: 90, isBluetoothOrCar: true, videoOwnsPlayback: false))
        #expect(!MusicPlayer.resumesOnNewRoute(wantsPlayback: false, resumeOnBluetooth: true, hasSong: true,
                                               position: 3, isBluetoothOrCar: true, videoOwnsPlayback: false))
        // What the listener wanted to hear carries on whatever the route.
        #expect(MusicPlayer.resumesOnNewRoute(wantsPlayback: true, resumeOnBluetooth: false, hasSong: true,
                                              position: 0, isBluetoothOrCar: false, videoOwnsPlayback: false))
    }

    // MARK: Cached songs keep their loudness

    @Test func aCacheEntryKeepsItsLoudness() throws {
        let entry = PlaybackCache.Entry(id: "a", title: "A", artist: "X", bytes: 4_000_000, date: .now, loudness: 6.5)
        let data = try JSONEncoder().encode(["a": entry])
        let decoded = try JSONDecoder().decode([String: PlaybackCache.Entry].self, from: data)
        #expect(decoded["a"]?.loudness == 6.5)
    }

    @Test func cacheEntriesWrittenBeforeLoudnessWasKeptStillLoad() throws {
        // playback-cache.json as earlier versions wrote it: losing it would forget the whole cache.
        let old = #"{"a":{"id":"a","title":"A","artist":"X","bytes":4000000,"date":786000000}}"#
        let decoded = try JSONDecoder().decode([String: PlaybackCache.Entry].self, from: Data(old.utf8))
        #expect(decoded["a"]?.bytes == 4_000_000)
        #expect(decoded["a"]?.loudness == nil)
    }
}
