import Foundation
import Testing
@testable import Koda

@MainActor
@Suite struct ProfilesTests {
    private func tempFiles() throws -> ProfileFiles {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ProfilesTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return ProfileFiles(base: dir)
    }

    private func song(_ id: String) -> Song { Song(id: id, title: "Song \(id)", artist: "Artist") }

    private func legacyLibrary() throws -> Data {
        var data = LibraryData()
        data.likedSongs = [LikedSong(song: song("liked1"), date: Date(timeIntervalSince1970: 1_700_000_000))]
        data.playlists = [LocalPlaylist(name: "Road trip", songs: [song("p1"), song("p2")])]
        data.subscriptions = [ChannelSummary(id: "UCX6OQ3DkcsbYNE6H8uQQuVA", name: "MrBeast", onDevice: true)]
        data.videoHistory = [VideoEntry(video: Video(id: "vid1", title: "A video", channel: "C"), date: .now, position: 120, duration: 600)]
        data.musicSearches = ["fairuz"]
        // Pretty-printed with a key this build doesn't know: the copy must keep it too.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(data)) as! [String: Any]
        json["futureField"] = ["kept": true]
        return try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
    }

    // MARK: Migration

    @Test func migratesTheExistingLibraryIntoADefaultProfileByteForByte() throws {
        let files = try tempFiles()
        let original = try legacyLibrary()
        try original.write(to: files.legacyLibraryURL)

        let profiles = ProfileStore(files: files)
        let roster = try #require(profiles.roster)
        #expect(roster.profiles.count == 1)
        let active = try #require(profiles.active)
        #expect(try Data(contentsOf: files.libraryURL(for: active.id)) == original)
        // The old file is kept, renamed, unchanged; nothing is left at the old name.
        #expect(try Data(contentsOf: files.legacyBackupURL) == original)
        #expect(!FileManager.default.fileExists(atPath: files.legacyLibraryURL.path))

        let library = LibraryStore(profiles: profiles)
        #expect(library.data.likedSongs.map(\.song.id) == ["liked1"])
        #expect(library.data.playlists.first?.songs.count == 2)
        #expect(library.data.subscriptions.map(\.id) == ["UCX6OQ3DkcsbYNE6H8uQQuVA"])
        #expect(library.data.videoHistory.first?.position == 120)

        // A second launch reads the roster and migrates nothing again.
        let again = ProfileStore(files: files)
        #expect(again.roster == roster)
        #expect(try Data(contentsOf: files.libraryURL(for: active.id)) == original)
    }

    @Test func migratesEvenALibraryThatDoesNotDecode() throws {
        let files = try tempFiles()
        let garbage = Data("{\"likedSongs\": [tru".utf8)
        try garbage.write(to: files.legacyLibraryURL)
        let profiles = ProfileStore(files: files)
        let id = try #require(profiles.activeId)
        #expect(try Data(contentsOf: files.libraryURL(for: id)) == garbage)
        #expect(try Data(contentsOf: files.legacyBackupURL) == garbage)
    }

    @Test func aFreshInstallStartsWithOneEmptyProfile() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        #expect(profiles.profiles.count == 1)
        #expect(!FileManager.default.fileExists(atPath: files.legacyBackupURL.path))
        let library = LibraryStore(profiles: profiles)
        #expect(library.data.likedSongs.isEmpty)
        // Its first save lands in its own folder.
        library.createPlaylist("First")
        library.flush()
        let id = try #require(profiles.activeId)
        #expect(FileManager.default.fileExists(atPath: files.libraryURL(for: id).path))
    }

    @Test func aLostRosterIsRebuiltFromTheProfilesFolders() throws {
        let files = try tempFiles()
        try legacyLibrary().write(to: files.legacyLibraryURL)
        let first = ProfileStore(files: files)
        let id = try #require(first.activeId)
        try FileManager.default.removeItem(at: files.rosterURL)
        let rebuilt = ProfileStore(files: files)
        #expect(rebuilt.profiles.map(\.id) == [id])
    }

    // MARK: Switching

    @Test func switchingIsolatesLikesHistoryAndPlaylists() throws {
        let files = try tempFiles()
        try legacyLibrary().write(to: files.legacyLibraryURL)
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        let me = try #require(profiles.activeId)

        library.recordPlay(song("heardByMe"), seconds: 60)
        let kid = try #require(library.createProfile(name: "Sara", emoji: "🦄", colour: 3))
        #expect(profiles.activeId == kid.id)
        #expect(library.data.likedSongs.isEmpty)
        #expect(library.data.plays.isEmpty)
        #expect(library.data.playlists.isEmpty)
        #expect(library.data.subscriptions.isEmpty)
        #expect(library.recentSongs.isEmpty)

        library.data.likedSongs.insert(LikedSong(song: song("kidLike"), date: .now), at: 0)
        library.createPlaylist("Cartoons", songs: [song("c1")])
        library.recordWatch(Video(id: "cartoon", title: "Cartoon", channel: "Kids"))

        library.switchProfile(to: me)
        #expect(library.data.likedSongs.map(\.song.id) == ["liked1"])
        #expect(library.data.playlists.map(\.name) == ["Road trip"])
        #expect(library.data.plays.map(\.song.id) == ["heardByMe"])
        #expect(!library.data.videoHistory.contains { $0.video.id == "cartoon" })

        library.switchProfile(to: kid.id)
        #expect(library.data.likedSongs.map(\.song.id) == ["kidLike"])
        #expect(library.data.playlists.map(\.name) == ["Cartoons"])
        #expect(library.data.videoHistory.map(\.video.id) == ["cartoon"])

        // Each profile's file holds its own library.
        library.flush()
        let kidFile = try JSONDecoder().decode(LibraryData.self, from: Data(contentsOf: files.libraryURL(for: kid.id)))
        let myFile = try JSONDecoder().decode(LibraryData.self, from: Data(contentsOf: files.libraryURL(for: me)))
        #expect(kidFile.likedSongs.map(\.song.id) == ["kidLike"])
        #expect(myFile.likedSongs.map(\.song.id) == ["liked1"])
        #expect(myFile.plays.map(\.song.id) == ["heardByMe"])

        // The roster remembers the active profile across launches.
        #expect(ProfileStore(files: files).activeId == kid.id)
    }

    @Test func renamingKeepsTheLibrary() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        var p = try #require(profiles.active)
        p.name = "  Ahmad  "
        p.emoji = "🎧"
        profiles.update(p)
        #expect(profiles.active?.name == "Ahmad")
        #expect(ProfileStore(files: files).active?.emoji == "🎧")
        p.name = "   "
        profiles.update(p)
        #expect(profiles.active?.name == "Ahmad")
    }

    // MARK: Deleting

    @Test func deletingAProfile() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        let me = try #require(profiles.activeId)
        #expect(!library.deleteProfile(me)) // the last profile stays

        let guest = try #require(library.createProfile(name: "Guest", emoji: "🐼", colour: 1))
        library.createPlaylist("Guest list")
        library.flush()
        #expect(profiles.activeId == guest.id)

        // Deleting the active profile switches to another first.
        #expect(library.deleteProfile(guest.id))
        #expect(profiles.activeId == me)
        #expect(profiles.profiles.map(\.id) == [me])
        #expect(library.data.playlists.isEmpty)
        // Its folder is moved aside, not destroyed.
        #expect(!FileManager.default.fileExists(atPath: files.directory(for: guest.id).path))
        let deleted = try FileManager.default.contentsOfDirectory(atPath: files.deletedDirectory.path)
        #expect(deleted.count == 1 && deleted[0].contains(guest.id.uuidString))
        #expect(ProfileStore(files: files).profiles.count == 1)
    }

    @Test func aDownloadedFileListedByAnotherProfileIsKept() throws {
        let files = try tempFiles()
        let profiles = ProfileStore(files: files)
        let library = LibraryStore(profiles: profiles)
        library.data.downloads = [DownloadedSong(song: song("shared"), fileName: "shared.m4a", bytes: 10, date: .now)]
        library.createProfile(name: "Other", emoji: "🐸", colour: 2)
        library.data.downloads = [DownloadedSong(song: song("shared"), fileName: "shared.m4a", bytes: 10, date: .now),
                                  DownloadedSong(song: song("mine"), fileName: "mine.m4a", bytes: 10, date: .now)]
        #expect(library.downloadFileIsKeptByAnotherProfile("shared.m4a"))
        #expect(!library.downloadFileIsKeptByAnotherProfile("mine.m4a"))
    }

    // MARK: Import files

    @Test func parsesANewPipeSubscriptionsExport() throws {
        let file = try SubscriptionImport.read(Fixture.data("newpipe_subscriptions"))
        #expect(file.foreignServiceEntries == 2)
        #expect(file.channels.compactMap(\.id) == ["UCX6OQ3DkcsbYNE6H8uQQuVA", "UCsBjURrPoezykLs9EqgamOA",
                                                   "UCBJycsmduvYEL83R_U4JriQ", "UCsBjURrPoezykLs9EqgamOA"])
        #expect(file.channels.first?.name == "MrBeast")
        let handle = try #require(file.channels.first { $0.id == nil })
        #expect(handle.unresolvedPath == "@veritasium")
        #expect(handle.name == "Veritasium")
        // A bare array, as some converters write, reads the same.
        let bare = SubscriptionImport.parse("[{\"service_id\":0,\"url\":\"https://www.youtube.com/channel/UCBJycsmduvYEL83R_U4JriQ\",\"name\":\"MKBHD\"}]")
        #expect(bare.map(\.id) == ["UCBJycsmduvYEL83R_U4JriQ"])
    }

    @Test func parsesATakeoutCSV() throws {
        let file = try SubscriptionImport.read(Fixture.data("takeout_subscriptions", extension: "csv"))
        #expect(file.channels.map(\.id) == ["UCX6OQ3DkcsbYNE6H8uQQuVA", "UCHnyfMqiRRG1u-2MsSQLbXA", "UC-lHJZR3Gqxm24_Vd_AJ5Yw"])
        #expect(file.channels.last?.name == "Kurzgesagt, \"In a Nutshell\"")
        #expect(file.foreignServiceEntries == 0)
        // No header: Takeout's column order.
        let headerless = SubscriptionImport.parseCSV("UCX6OQ3DkcsbYNE6H8uQQuVA,http://www.youtube.com/channel/UCX6OQ3DkcsbYNE6H8uQQuVA,MrBeast")
        #expect(headerless.map(\.name) == ["MrBeast"])
    }

    @Test func parsesOPML() throws {
        let file = try SubscriptionImport.read(Fixture.data("subscriptions", extension: "opml"))
        #expect(file.channels.map(\.id) == ["UCBa659QWEk1AI4Tg--mrJ2A", "UCsBjURrPoezykLs9EqgamOA"])
        #expect(file.channels.last?.name == "Tips & Tricks")
    }

    @Test func readsTheDatabaseInsideANewPipeBackup() throws {
        // Written with data descriptors, as Java's ZipOutputStream does.
        let file = try SubscriptionImport.read(Fixture.data("newpipe_backup", extension: "zip"))
        #expect(file.channels.map(\.id) == ["UCX6OQ3DkcsbYNE6H8uQQuVA", "UCsBjURrPoezykLs9EqgamOA", "UCBJycsmduvYEL83R_U4JriQ"])
        #expect(file.channels.first?.avatar == "https://yt3.ggpht.com/mrbeast=s240")
        #expect(file.channels.last?.avatar == nil)
        #expect(file.foreignServiceEntries == 1)
    }

    @Test func readsChannelURLsOfEveryShape() {
        #expect(SubscriptionImport.fromURL("https://www.youtube.com/channel/UCX6OQ3DkcsbYNE6H8uQQuVA/", name: nil)?.id == "UCX6OQ3DkcsbYNE6H8uQQuVA")
        #expect(SubscriptionImport.fromURL("UCX6OQ3DkcsbYNE6H8uQQuVA", name: "X")?.id == "UCX6OQ3DkcsbYNE6H8uQQuVA")
        #expect(SubscriptionImport.fromURL("https://www.youtube.com/user/LinusTechTips", name: nil)?.unresolvedPath == "user/LinusTechTips")
        #expect(SubscriptionImport.fromURL("@fireship", name: nil)?.unresolvedPath == "@fireship")
        #expect(SubscriptionImport.fromURL("https://example.com/whatever", name: nil) == nil)
    }

    // MARK: Following what was imported

    @Test func importingSkipsChannelsAlreadyFollowed() {
        let existing = [
            ChannelSummary(id: "UCdevice0000000000000000", name: "Device", onDevice: true),
            ChannelSummary(id: "UCaccount000000000000000", name: "Account", accounts: ["acc-1"], onDevice: false),
        ]
        let incoming = [
            ChannelSummary(id: "UCdevice0000000000000000", name: "Device"),
            ChannelSummary(id: "UCnew1000000000000000000", name: "New 1"),
            ChannelSummary(id: "UCaccount000000000000000", name: "Account"),
            ChannelSummary(id: "UCnew1000000000000000000", name: "New 1 again"),
            ChannelSummary(id: "UCnew2000000000000000000", name: "New 2"),
        ]
        // Signed out: the account-only follow isn't the viewer's, so it becomes a device follow too.
        let signedOut = FollowedChannels.followingOnDevice(incoming, account: nil, into: existing)
        #expect(signedOut.existing == 1)
        #expect(signedOut.added == ["UCnew1000000000000000000", "UCaccount000000000000000", "UCnew2000000000000000000"])
        #expect(signedOut.result.map(\.id) == ["UCdevice0000000000000000", "UCaccount000000000000000",
                                               "UCnew1000000000000000000", "UCnew2000000000000000000"])
        #expect(signedOut.result.allSatisfy { $0.isFollowed(by: nil) })
        #expect(signedOut.result[1].accounts == ["acc-1"]) // the account keeps its subscription

        // Signed into that account: it is already followed.
        let signedIn = FollowedChannels.followingOnDevice(incoming, account: "acc-1", into: existing)
        #expect(signedIn.existing == 2)
        #expect(signedIn.added.count == 2)

        // Importing the same file twice adds nothing the second time.
        let twice = FollowedChannels.followingOnDevice(incoming, account: nil, into: signedOut.result)
        #expect(twice.added.isEmpty && twice.existing == 4)
        #expect(twice.result == signedOut.result)
    }

    @Test func theLibraryFollowsImportedChannelsOnTheDevice() throws {
        let files = try tempFiles()
        let library = LibraryStore(profiles: ProfileStore(files: files))
        let file = try SubscriptionImport.read(Fixture.data("newpipe_subscriptions"))
        let channels = file.channels.compactMap { c in c.id.map { ChannelSummary(id: $0, name: c.name) } }
        let first = library.followOnDevice(channels)
        #expect(first.added.count == 3 && first.existing == 0)
        let second = library.followOnDevice(channels)
        #expect(second.added.isEmpty && second.existing == 3)
        #expect(library.subscriptions(for: nil).count == 3)
        library.updateFollowedChannel("UCX6OQ3DkcsbYNE6H8uQQuVA", name: "Ignored", avatar: "https://yt3.ggpht.com/a")
        #expect(library.data.subscriptions.first?.avatar == "https://yt3.ggpht.com/a")
        #expect(library.data.subscriptions.first?.name == "MrBeast")
    }

    @Test func theImportSummaryReadsInArabicShape() {
        let message = ProfilesSettingsSection.message(for: .init(added: 42, existing: 3))
        #expect(message.contains("42") || message.contains("٤٢"))
    }
}
