import Foundation
import Testing
@testable import Koda

/// Regressions for the data-layer audit: downloads and profiles, restore, parsing of untrusted text
/// and files.
@MainActor
@Suite struct DataAuditTests {
    private func tempFiles() throws -> ProfileFiles {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DataAuditTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return ProfileFiles(base: dir)
    }

    private func song(_ id: String) -> Song { Song(id: id, title: "Song \(id)", artist: "Artist") }

    private func download(_ id: String, file: String? = nil) -> DownloadedSong {
        DownloadedSong(song: song(id), fileName: file ?? "\(id).m4a", bytes: 10, date: .now)
    }

    // MARK: A download finishing after a profile switch

    @Test func aDownloadFinishingAfterASwitchIsListedInTheProfileThatAskedForIt() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        let me = try #require(profiles.activeId)
        library.createPlaylist("Road trip", songs: [song("p1")])

        // Started in my profile; Sara's is active by the time it finishes.
        let sara = try #require(library.createProfile(name: "Sara", emoji: "🦄", colour: 3))
        #expect(profiles.activeId == sara.id)
        #expect(library.recordDownload(download("mine"), for: me))
        #expect(library.data.downloads.isEmpty)

        library.switchProfile(to: me)
        #expect(library.data.downloads.map(\.song.id) == ["mine"])
        // The rest of my library is as I left it.
        #expect(library.data.playlists.map(\.name) == ["Road trip"])

        // A download for the active profile goes straight into its library, once.
        #expect(library.recordDownload(download("mine"), for: me))
        #expect(library.recordDownload(download("second"), for: me))
        #expect(library.data.downloads.map(\.song.id) == ["second", "mine"])
    }

    @Test func aDownloadForAProfileNeverSavedCreatesItsLibrary() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        let me = try #require(profiles.activeId)
        let guest = try #require(library.createProfile(name: "Guest", emoji: "🐼", colour: 1))
        library.switchProfile(to: me)
        try? FileManager.default.removeItem(at: files.libraryURL(for: guest.id))

        #expect(library.recordDownload(download("guestSong"), for: guest.id))
        #expect(library.data.downloads.isEmpty)
        library.switchProfile(to: guest.id)
        #expect(library.data.downloads.map(\.song.id) == ["guestSong"])
    }

    @Test func aDownloadForADeletedOrUnreadableProfileIsNotListed() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        let me = try #require(profiles.activeId)
        let gone = try #require(library.createProfile(name: "Gone", emoji: "🐸", colour: 2))
        library.switchProfile(to: me)
        #expect(library.deleteProfile(gone.id))
        #expect(!library.recordDownload(download("x"), for: gone.id))
        #expect(library.data.downloads.isEmpty)
        // The deleted profile's folder is not brought back.
        #expect(!FileManager.default.fileExists(atPath: files.directory(for: gone.id).path))

        // A library file that is there but doesn't decode is left as it is.
        let other = try #require(library.createProfile(name: "Other", emoji: "🐱", colour: 4, switchTo: false))
        let garbage = Data("{\"likedSongs\": [tru".utf8)
        try FileManager.default.createDirectory(at: files.directory(for: other.id), withIntermediateDirectories: true)
        try garbage.write(to: files.libraryURL(for: other.id))
        #expect(!library.recordDownload(download("y"), for: other.id))
        #expect(try Data(contentsOf: files.libraryURL(for: other.id)) == garbage)
    }

    @Test func anUnlistedFileIsRemovedButNotOneAnotherProfileLists() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        let other = try #require(library.createProfile(name: "Other", emoji: "🐱", colour: 4, switchTo: false))

        let shared = "audit-\(UUID().uuidString).m4a"
        let sharedURL = DownloadManager.directory.appendingPathComponent(shared)
        try Data([1]).write(to: sharedURL)
        defer { try? FileManager.default.removeItem(at: sharedURL) }
        #expect(library.recordDownload(download("shared", file: shared), for: other.id))
        DownloadManager.removeUnlisted(shared, library: library)
        #expect(FileManager.default.fileExists(atPath: sharedURL.path))

        let lone = "audit-\(UUID().uuidString).m4a"
        let loneURL = DownloadManager.directory.appendingPathComponent(lone)
        try Data([1]).write(to: loneURL)
        defer { try? FileManager.default.removeItem(at: loneURL) }
        DownloadManager.removeUnlisted(lone, library: library)
        #expect(!FileManager.default.fileExists(atPath: loneURL.path))
    }

    @Test func anImportFinishingAfterASwitchFollowsNothingInTheOtherProfile() async throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        let me = try #require(profiles.activeId)
        let other = try #require(library.createProfile(name: "Other", emoji: "🐱", colour: 4, switchTo: false))
        let csv = files.base.appendingPathComponent("subscriptions.csv")
        try Data("Channel Id,Channel Url,Channel Title\nUCX6OQ3DkcsbYNE6H8uQQuVA,http://www.youtube.com/channel/UCX6OQ3DkcsbYNE6H8uQQuVA,MrBeast\n".utf8)
            .write(to: csv)

        let importing = Task { try await SubscriptionImporter.run(csv, library: library) }
        // The import has noted the profile and is reading the file off the main actor: switch now.
        await Task.yield()
        library.switchProfile(to: other.id)
        await #expect(throws: SubscriptionImport.ImportError.self) { try await importing.value }
        #expect(library.data.subscriptions.isEmpty)
        library.switchProfile(to: me)
        #expect(library.data.subscriptions.isEmpty)
    }

    // MARK: Restore

    @Test func restoringAnotherJSONFileLeavesTheLibraryAlone() throws {
        let files = try tempFiles()
        let library = LibraryStore(profiles: ProfileStore(files: files))
        library.data.likedSongs = [LikedSong(song: song("keep"), date: .now)]
        library.createPlaylist("Mine", songs: [song("p1")])

        // NewPipe's subscriptions export: a `subscriptions` list, but of NewPipe's own entries.
        let newPipe = files.base.appendingPathComponent("subscriptions.json")
        try Data(#"{"app_version":"0.27.6","app_version_int":1003,"subscriptions":[{"service_id":0,"url":"https://www.youtube.com/channel/UCX6OQ3DkcsbYNE6H8uQQuVA","name":"MrBeast"}]}"#.utf8)
            .write(to: newPipe)
        #expect(throws: (any Error).self) { try library.importBackup(from: newPipe) }
        let unrelated = files.base.appendingPathComponent("other.json")
        try Data(#"{"name":"not a backup","items":[1,2,3]}"#.utf8).write(to: unrelated)
        #expect(throws: (any Error).self) { try library.importBackup(from: unrelated) }

        #expect(library.data.likedSongs.map(\.song.id) == ["keep"])
        #expect(library.data.playlists.map(\.name) == ["Mine"])
    }

    @Test func restoringABackupStillWorks() throws {
        let files = try tempFiles()
        let library = LibraryStore(profiles: ProfileStore(files: files))
        library.data.likedSongs = [LikedSong(song: song("liked"), date: .now)]
        library.createPlaylist("Mine", songs: [song("p1")])
        library.data.downloads = [download("local")]
        let backup = try library.exportBackup()
        defer { try? FileManager.default.removeItem(at: backup) }

        library.data.likedSongs = []
        library.deletePlaylist(library.data.playlists[0].id)
        library.data.downloads = [download("kept")]
        try library.importBackup(from: backup)
        #expect(library.data.likedSongs.map(\.song.id) == ["liked"])
        #expect(library.data.playlists.map(\.name) == ["Mine"])
        // Downloads stay what is on this device.
        #expect(library.data.downloads.map(\.song.id) == ["kept"])

        // An empty library's backup restores too.
        let empty = files.base.appendingPathComponent("empty.json")
        try Data(#"{"likedSongs":[],"playlists":[]}"#.utf8).write(to: empty)
        try library.importBackup(from: empty)
        #expect(library.data.likedSongs.isEmpty)
    }

    // MARK: Offline snapshots

    @Test func theOfflineSnapshotsKeepOnlyTheNewest() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("OfflinePrune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date.now
        for i in 0..<6 {
            let file = dir.appendingPathComponent("snapshot\(i).json")
            try Data("{}".utf8).write(to: file)
            // snapshot0 is the newest, snapshot5 the oldest.
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-Double(i) * 3600)], ofItemAtPath: file.path)
        }
        OfflineStore.prune(dir, keeping: 10)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 6)
        OfflineStore.prune(dir, keeping: 3)
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: dir.path)) == ["snapshot0.json", "snapshot1.json", "snapshot2.json"])
    }

    @Test func aLosslessFetchCutOffByTheProcessEndingIsNotKeptForever() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KeptCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let quality = root.appendingPathComponent(LosslessQuality.cd.rawValue, isDirectory: true)
        let partial = quality.appendingPathComponent("partial", isDirectory: true)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1024).write(to: partial.appendingPathComponent("koda_lossless_left.bin"))
        try Data([1]).write(to: quality.appendingPathComponent("kept.flac"))

        let cache = LosslessKeptCache(root: root)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(cache.file(for: "kept", quality: .cd) != nil)
    }

    // MARK: Lengths in untrusted text

    @Test func aLengthWithAHugeFieldIsNoLengthRatherThanACrash() {
        #expect("4:27".durationSeconds == 267)
        #expect("1:02:03".durationSeconds == 3723)
        #expect("12:00:00".durationSeconds == 43_200)
        #expect("999999999999999999:00".durationSeconds == nil)
        #expect("1:999999999999999999:00".durationSeconds == nil)
        #expect("-9223372036854775808:00".durationSeconds == nil)
        #expect("9223372036854775807".durationSeconds == nil)
    }

    @Test func aMusicRowWhoseTextLooksLikeAHugeLengthStillParses() throws {
        // Text in a row's second column (a channel's name, say) that only looks like a length.
        let item = J([
            "flexColumns": [
                ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": "Title"]]]]],
                ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [
                    ["text": "Video"], ["text": " • "], ["text": "999999999999999999:00"],
                ]]]],
            ],
            "playlistItemData": ["videoId": "abcdefghijk"],
        ] as [String: Any])
        let card = try #require(MusicAPI.parseListItem(item))
        #expect(card.song?.duration == nil)
        #expect(card.title == "Title")
    }

    // MARK: DASH manifests from a lossless server

    private func manifest(duration: String, template: String) -> String {
        """
        <MPD mediaPresentationDuration="\(duration)"><Period><AdaptationSet contentType="audio">
          <Representation id="a" bandwidth="1">\(template)</Representation>
        </AdaptationSet></Period></MPD>
        """
    }

    private let manifestURL = URL(string: "https://h/x/m.mpd")!

    @Test func aManifestAskingForBillionsOfSegmentsIsRefusedNotListed() {
        // A huge repeat count: billions of segments appended on the player's actor.
        let repeated = manifest(duration: "PT3M", template: #"<SegmentTemplate media="s$Number$.mp4"><SegmentTimeline><S d="1" r="9000000000"/></SegmentTimeline></SegmentTemplate>"#)
        #expect(throws: LosslessError.self) { try DashManifest.parse(repeated, manifestURL: manifestURL) }
        // "Until the end" over a period of centuries in a fine timescale: past Int64, which trapped.
        let untilTheEnd = manifest(duration: "P99999999999D",
                                   template: #"<SegmentTemplate timescale="1000000" media="s$Number$.mp4"><SegmentTimeline><S d="1" r="-1"/></SegmentTimeline></SegmentTemplate>"#)
        #expect(throws: LosslessError.self) { try DashManifest.parse(untilTheEnd, manifestURL: manifestURL) }
        // A fixed duration over such a period: the segment count was converted to Int64 and trapped.
        let fixed = manifest(duration: "P99999999999D", template: #"<SegmentTemplate timescale="48000" duration="1" media="s$Number$.mp4"/>"#)
        #expect(throws: LosslessError.self) { try DashManifest.parse(fixed, manifestURL: manifestURL) }
    }

    @Test func numbersAndTimesPastInt64WrapInsteadOfTrapping() throws {
        let xml = manifest(duration: "PT3M", template: """
        <SegmentTemplate media="s$Number$-$Time$.mp4" startNumber="9223372036854775806"><SegmentTimeline>\
        <S t="9223372036854775800" d="5" r="2"/></SegmentTimeline></SegmentTemplate>
        """)
        let segments = try DashManifest.parse(xml, manifestURL: manifestURL)
        #expect(segments.mediaURLs.count == 3)
        // A normal manifest reads as before.
        let normal = try DashManifest.parse(manifest(duration: "PT9.5S", template: #"<SegmentTemplate timescale="1000" duration="4000" media="s$Number%03d$.mp4"/>"#),
                                            manifestURL: manifestURL)
        #expect(normal.mediaURLs.map(\.lastPathComponent) == ["s001.mp4", "s002.mp4", "s003.mp4"])
    }

    @Test func aTemplateWidthOfBillionsIsCapped() {
        let filled = DashManifest.fill("$Number%01000000000d$", repId: "r", bandwidth: 1, number: 7, time: nil)
        #expect(filled.count == 64)
        #expect(filled.hasSuffix("7"))
        #expect(DashManifest.fill("$Number%05d$", repId: "r", bandwidth: 1, number: 7, time: nil) == "00007")
    }

    // MARK: MP4 boxes from a lossless server

    private func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        let size = UInt32(8 + payload.count)
        return [UInt8(size >> 24), UInt8(size >> 16 & 0xFF), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)] + Array(type.utf8) + payload
    }

    private func file(_ bytes: [UInt8]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("audit-\(UUID().uuidString).mp4")
        try Data(bytes).write(to: url)
        return url
    }

    @Test func aBoxSizeNearTheLimitOfUInt64IsClampedNotACrash() throws {
        // A box after the first whose 64-bit size is UInt64.max: `position + size` overflowed.
        let bytes = box("free", []) + [0, 0, 0, 1] + Array("moov".utf8) + [UInt8](repeating: 0xFF, count: 8)
        let url = try file(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: LosslessError.self) { try Mp4FlacDemuxer.probe(url) }
    }

    @Test func aLargeHeaderPastItsParentsEndIsNoBoxRatherThanACrash() throws {
        // A dfLa box with a 16-byte header of which only 12 bytes are inside its sample entry: its
        // payload began after its end, and `end - payloadStart` underflowed.
        let dfla: [UInt8] = [0, 0, 0, 1] + Array("dfLa".utf8) + [0, 0, 0, 0]
        let entry = box("fLaC", [UInt8](repeating: 0, count: 28) + dfla)
        let stsd = box("stsd", [0, 0, 0, 0, 0, 0, 0, 1] + entry + [0, 0, 0, 32])
        let bytes = box("moov", box("trak", box("mdia", box("minf", box("stbl", stsd)))))
        let url = try file(bytes)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: LosslessError.self) { try Mp4FlacDemuxer.probe(url) }
    }
}
