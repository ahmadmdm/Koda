import AVFoundation
import Foundation
import Testing
import UIKit
@testable import Koda

// The follow-up audit: data kept safe when A! starts before the first unlock, accounts and profiles,
// work that must not land in another profile or account, clean-ups, and pasted layouts.

/// An account list kept in memory, which can also act as a Keychain still locked after a reboot.
nonisolated final class MemoryAccountStorage: AccountStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var state: StoredRead
    private var writes = 0

    init(_ state: StoredRead = .missing) { self.state = state }

    func read() -> StoredRead { lock.withLock { state } }
    func write(_ data: Data) { lock.withLock { state = .found(data); writes += 1 } }
    func set(_ new: StoredRead) { lock.withLock { state = new } }
    var writeCount: Int { lock.withLock { writes } }
}

private let testCookies = "SID=made-up-sid; SAPISID=made-up-sapisid"

private func tempDirectory(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// A file that is there but can't be read, as one is before the first unlock after a reboot.
/// (An atomic write still replaces it: that is what a store must not do.)
private func makeUnreadable(_ url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
}

private func makeReadable(_ url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
}

private func song(_ id: String) -> Song { Song(id: id, title: "Song \(id)", artist: "Artist") }

/// Lets notifications delivered through the main queue arrive.
@MainActor private func settle() async {
    for _ in 0..<5 { await Task.yield() }
}

// MARK: 1. Launched before the first unlock

@MainActor
@Suite struct LockedAtLaunchTests {
    @Test func aFileThereButUnreadableIsLockedNotMissing() throws {
        let url = try tempDirectory("ProtectedFile").appendingPathComponent("store.json")
        #expect(ProtectedFile.read(url) == .missing)
        try Data("[1]".utf8).write(to: url)
        #expect(ProtectedFile.read(url) == .data(Data("[1]".utf8)))
        try makeUnreadable(url)
        defer { try? makeReadable(url) }
        #expect(ProtectedFile.read(url) == .locked)
    }

    @Test func theKeychainSaysMissingRatherThanLocked() {
        let service = "com.koda.tests.\(UUID().uuidString)"
        defer { Keychain.delete(service: service, account: "x") }
        #expect(Keychain.readResult(service: service, account: "x") == .missing)
        Keychain.write(Data("v".utf8), service: service, account: "x")
        #expect(Keychain.readResult(service: service, account: "x") == .found(Data("v".utf8)))
    }

    @Test func lockedAccountsAreNeverSavedOverAndReadOnceOpen() throws {
        let storage = MemoryAccountStorage()
        let first = AccountSession(storage: storage, retriesWhenUnlocked: false)
        let mine = first.signIn(cookies: testCookies)
        guard case .found(let stored) = storage.read() else { Issue.record("nothing stored"); return }
        let writes = storage.writeCount

        storage.set(.locked)
        let launched = AccountSession(storage: storage, retriesWhenUnlocked: false)
        #expect(!launched.isLoaded)
        #expect(launched.all.isEmpty)
        // A switch (a profile linked to no account) while locked: nothing reaches the Keychain.
        launched.switchTo(nil)
        #expect(storage.writeCount == writes)
        #expect(!launched.reloadIfLocked())

        storage.set(.found(stored))
        #expect(launched.reloadIfLocked())
        #expect(launched.isLoaded)
        #expect(launched.all.map(\.id) == [mine.id])
        #expect(launched.active?.id == mine.id)
        launched.switchTo(nil)
        #expect(storage.writeCount == writes + 1)
    }

    @Test func lockedAffinityIsNotSavedOverAndWhatWasLearnedMeanwhileIsKept() throws {
        let url = try tempDirectory("Affinity").appendingPathComponent("affinity.json")
        var before = AffinityData()
        before.blocked = [song("old")]
        AffinityMath.record(.completed, for: song("loved"), in: &before, now: .now)
        try JSONEncoder().encode(before).write(to: url)
        try makeUnreadable(url)
        defer { try? makeReadable(url) }

        let store = AffinityStore(fileURL: url)
        #expect(store.isWaitingForFile)
        #expect(store.data.blocked.isEmpty)
        store.block(song("new"))
        store.flush()
        try makeReadable(url)
        let untouched = try JSONDecoder().decode(AffinityData.self, from: Data(contentsOf: url))
        #expect(untouched.blocked.map(\.id) == ["old"])

        store.retryLockedLoad()
        #expect(!store.isWaitingForFile)
        #expect(store.data.blocked.map(\.id) == ["new", "old"])
        #expect(store.data.songs["loved"] != nil)
        store.flush()
        let saved = try JSONDecoder().decode(AffinityData.self, from: Data(contentsOf: url))
        #expect(saved.blocked.map(\.id) == ["new", "old"])
        #expect(saved.songs["loved"] != nil)
    }

    @Test func lockedLayoutsAreNotSavedOverAndOneMadeMeanwhileIsAdded() throws {
        let dir = try tempDirectory("Layouts")
        let saved = PlayerLayoutPresets.build(.classic, name: "Mine")
        PlayerLayoutStore(directory: dir).save(saved)
        let file = dir.appending(path: "layouts.json")
        try makeUnreadable(file)
        defer { try? makeReadable(file) }

        let store = PlayerLayoutStore(directory: dir)
        #expect(store.isWaitingForFile)
        #expect(store.layouts.isEmpty)
        let made = PlayerLayoutPresets.build(.blank, name: "While locked")
        store.save(made)
        try makeReadable(file)
        #expect(PlayerLayoutStore(directory: dir).layouts.map(\.id) == [saved.id])

        store.retryLockedLoad()
        #expect(!store.isWaitingForFile)
        #expect(store.layouts.map(\.id) == [saved.id, made.id])
        #expect(PlayerLayoutStore(directory: dir).layouts.map(\.id) == [saved.id, made.id])
    }

    @Test func videoDownloadsReadLateKeepWhatHappenedMeanwhile() {
        func video(_ id: String) -> Video { Video(id: id, title: id, channel: "C") }
        let a = DownloadedVideo(video: video("a"), quality: "720p", isAudioOnly: false, relativePath: "a.movpkg", bytes: 1, date: .now)
        let b = DownloadedVideo(video: video("b"), quality: "720p", isAudioOnly: false, relativePath: "b.movpkg", bytes: 1, date: .now)
        let pendingB = PendingVideoDownload(video: video("b"), quality: "720p", isAudioOnly: false, relativePath: "b.movpkg")
        let pendingC = PendingVideoDownload(video: video("c"), quality: "1080p", isAudioOnly: false, relativePath: "c.movpkg")
        // On disk: a finished, b and c downloading. In memory: b finished before the file could be read.
        let merged = VideoDownloadManager.merged(stored: [a], storedPending: ["b": pendingB, "c": pendingC],
                                                 memory: [b], memoryPending: [:])
        #expect(merged.items.map(\.id) == ["b", "a"])
        #expect(Set(merged.pending.keys) == ["c"])
        #expect(merged.pending["c"]?.relativePath == "c.movpkg")
    }
}

// MARK: 2. Accounts and profiles

@Suite struct AccountSignOutTests {
    @Test func signingOutTheActiveAccountLeavesNoneActive() {
        let session = AccountSession(storage: MemoryAccountStorage(), retriesWhenUnlocked: false)
        let other = session.signIn(cookies: testCookies)
        let mine = session.signIn(cookies: testCookies)
        #expect(session.active?.id == mine.id)
        session.signOut(mine.id)
        // Not `other`: that is someone else's account (another profile's).
        #expect(session.active == nil)
        #expect(session.all.map(\.id) == [other.id])
    }

    @Test func aRowReplacedByANewSignInOfTheSameAccountIsFollowed() {
        let storage = MemoryAccountStorage()
        let session = AccountSession(storage: storage, retriesWhenUnlocked: false)
        let old = session.signIn(cookies: testCookies)
        session.updateProfile(old.id, name: "Me", handle: nil, avatar: nil, datasyncId: "dsid-me")
        let kid = session.signIn(cookies: testCookies)
        session.updateProfile(kid.id, name: "Kid", handle: nil, avatar: nil, datasyncId: "dsid-kid")
        let again = session.signIn(cookies: testCookies)
        session.updateProfile(again.id, name: "Me", handle: nil, avatar: nil, datasyncId: "dsid-me")
        #expect(session.all.map(\.id) == [kid.id, again.id])
        #expect(session.current(for: old.id) == again.id)
        #expect(session.current(for: kid.id) == kid.id)
        #expect(session.current(for: UUID()) == nil)

        // Kept across launches, and followed through a second re-sign-in.
        let relaunched = AccountSession(storage: storage, retriesWhenUnlocked: false)
        #expect(relaunched.current(for: old.id) == again.id)
        let third = relaunched.signIn(cookies: testCookies)
        relaunched.updateProfile(third.id, name: "Me", handle: nil, avatar: nil, datasyncId: "dsid-me")
        #expect(relaunched.current(for: old.id) == third.id)
        #expect(relaunched.current(for: again.id) == third.id)
        relaunched.signOut(third.id)
        #expect(relaunched.current(for: old.id) == nil)
    }
}

@MainActor
@Suite struct ProfileAccountLinkTests {
    private func tempFiles() throws -> ProfileFiles { ProfileFiles(base: try tempDirectory("FollowUpProfiles")) }

    @Test func signingOutInOneProfileDoesNotSignItIntoAnotherProfilesAccount() async throws {
        let session = AccountSession(storage: MemoryAccountStorage(), retriesWhenUnlocked: false)
        let profiles = ProfileStore(files: try tempFiles(), currentAccount: { session.active?.id })
        let library = LibraryStore(profiles: profiles, linksAccounts: true, accounts: session)
        let me = try #require(profiles.active)
        let mine = session.signIn(cookies: testCookies)
        await settle()
        #expect(profiles.profile(me.id)?.accountId == mine.id)

        let kid = try #require(library.createProfile(name: "Kid", emoji: "🐼", colour: 1))
        await settle()
        let kids = session.signIn(cookies: testCookies)
        await settle()
        #expect(profiles.profile(kid.id)?.accountId == kids.id)

        library.switchProfile(to: me.id)
        await settle()
        #expect(session.active?.id == mine.id)
        session.signOut(mine.id)
        await settle()
        #expect(session.active == nil)
        #expect(profiles.profile(me.id)?.accountId == nil)
        #expect(profiles.profile(kid.id)?.accountId == kids.id)
    }

    @Test func aProfileLinkedToAReplacedRowFollowsTheNewSignIn() async throws {
        let session = AccountSession(storage: MemoryAccountStorage(), retriesWhenUnlocked: false)
        let profiles = ProfileStore(files: try tempFiles(), currentAccount: { session.active?.id })
        let library = LibraryStore(profiles: profiles, linksAccounts: true, accounts: session)
        let me = try #require(profiles.active)
        let mine = session.signIn(cookies: testCookies)
        session.updateProfile(mine.id, name: "Me", handle: nil, avatar: nil, datasyncId: "dsid-me")
        let kid = try #require(library.createProfile(name: "Kid", emoji: "🐼", colour: 1))
        await settle()
        let kids = session.signIn(cookies: testCookies)
        session.updateProfile(kids.id, name: "Kid", handle: nil, avatar: nil, datasyncId: "dsid-kid")
        await settle()
        #expect(profiles.profile(kid.id)?.accountId == kids.id)

        // Back in my profile, the kid's Google account is signed in again: its old row goes.
        library.switchProfile(to: me.id)
        await settle()
        let kidsAgain = session.signIn(cookies: testCookies)
        session.updateProfile(kidsAgain.id, name: "Kid", handle: nil, avatar: nil, datasyncId: "dsid-kid")
        await settle()
        #expect(!session.all.contains { $0.id == kids.id })
        #expect(profiles.profile(kid.id)?.accountId == kidsAgain.id)
        library.switchProfile(to: kid.id)
        await settle()
        #expect(session.active?.id == kidsAgain.id)
    }

    @Test func lockedAccountsDoNotUnlinkAProfile() async throws {
        let storage = MemoryAccountStorage()
        let session = AccountSession(storage: storage, retriesWhenUnlocked: false)
        let profiles = ProfileStore(files: try tempFiles(), currentAccount: { session.active?.id })
        let library = LibraryStore(profiles: profiles, linksAccounts: true, accounts: session)
        let me = try #require(profiles.active)
        let mine = session.signIn(cookies: testCookies)
        let kid = try #require(library.createProfile(name: "Kid", emoji: "🐼", colour: 1))
        await settle()
        #expect(profiles.profile(me.id)?.accountId == mine.id)

        guard case .found(let stored) = storage.read() else { Issue.record("nothing stored"); return }
        storage.set(.locked)
        let launched = AccountSession(storage: storage, retriesWhenUnlocked: false)
        let relaunchedLibrary = LibraryStore(profiles: ProfileStore(files: profiles.files, currentAccount: { launched.active?.id }),
                                             linksAccounts: true, accounts: launched)
        relaunchedLibrary.switchProfile(to: me.id)
        await settle()
        #expect(relaunchedLibrary.profiles.profile(me.id)?.accountId == mine.id)
        #expect(relaunchedLibrary.profiles.profile(kid.id) != nil)

        // Readable again: the profile switched to meanwhile gets its account, rather than following
        // the one stored active (none: the kid's profile was last).
        storage.set(.found(stored))
        #expect(launched.reloadIfLocked())
        await settle()
        #expect(launched.active?.id == mine.id)
        #expect(relaunchedLibrary.profiles.profile(me.id)?.accountId == mine.id)
    }
}

// MARK: 3. Subscriptions fetched for one profile

@MainActor
@Suite struct SubscriptionImportProfileTests {
    @Test func subscriptionsLandInTheProfileThatAskedForThem() throws {
        let profiles = ProfileStore(files: ProfileFiles(base: try tempDirectory("FollowUpImport")))
        let library = LibraryStore(profiles: profiles)
        let asked = try #require(profiles.active)
        library.createProfile(name: "Other", emoji: "🐸", colour: 2)
        let account = UUID()
        let channel = ChannelSummary(id: "UC-made-up-1", name: "One")
        #expect(library.importSubscriptions([channel], account: account, complete: true, into: asked.id))
        #expect(library.data.subscriptions.isEmpty)

        library.switchProfile(to: asked.id)
        #expect(library.data.subscriptions.map(\.id) == ["UC-made-up-1"])
        #expect(library.data.subscriptions.first?.accounts == [account.uuidString])
        // The active profile's own import still goes to the library on screen.
        #expect(library.importSubscriptions([ChannelSummary(id: "UC-made-up-2", name: "Two")], account: account, complete: false))
        #expect(Set(library.data.subscriptions.map(\.id)) == ["UC-made-up-1", "UC-made-up-2"])
    }
}

// MARK: 4. Smart downloads turned off

@Suite struct BatchDownloadRemovalTests {
    private func library(_ ids: [String]) throws -> Data {
        var data = LibraryData()
        data.downloads = ids.map { DownloadedSong(song: song($0), fileName: "\($0).m4a", bytes: 1, date: .now) }
        return try JSONEncoder().encode(data)
    }

    @Test func otherProfilesDownloadsAreReadOnceForAll() throws {
        let dir = try tempDirectory("FollowUpDownloads")
        let a = dir.appendingPathComponent("a.json"), b = dir.appendingPathComponent("b.json")
        let missing = dir.appendingPathComponent("missing.json"), broken = dir.appendingPathComponent("broken.json")
        try library(["x", "y"]).write(to: a)
        try library(["z"]).write(to: b)
        try Data("{\"downloads\": [".utf8).write(to: broken)
        #expect(LibraryStore.downloadFileNames(listedIn: [a, b, missing, broken]) == ["x.m4a", "y.m4a", "z.m4a"])
        #expect(LibraryStore.downloadFileNames(listedIn: []) == [])

        // One library locked: it may list any file, so none can be known to be free.
        try makeUnreadable(b)
        defer { try? makeReadable(b) }
        #expect(LibraryStore.downloadFileNames(listedIn: [a, b]) == nil)
    }

    @Test func onlyFilesNothingListsAreRemoved() {
        let removed = ["a", "b", "c", "a"].map { DownloadedSong(song: song($0), fileName: "\($0).m4a", bytes: 1, date: .now) }
        #expect(DownloadManager.filesToRemove(removed, keptElsewhere: ["b.m4a"], listedNow: ["c.m4a"]) == ["a.m4a"])
        #expect(DownloadManager.filesToRemove(removed, keptElsewhere: [], listedNow: []) == ["a.m4a", "b.m4a", "c.m4a"])
    }
}

// MARK: 5. Splits cut off mid-way

@Suite struct UnfinishedSplitTests {
    private func folder(_ name: String, in root: URL, files: [String]) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for file in files { try Data("x".utf8).write(to: url.appendingPathComponent(file)) }
        return url
    }

    @Test func unfinishedSplitsGoAndEverythingElseStays() throws {
        let root = try tempDirectory("FollowUpClips")
        let fm = FileManager.default
        let earlierRun = try folder(".splitting-AAAAAAAA-\(UUID().uuidString)", in: root, files: ["Song - Part 1 of 2.mp4", ".part-2.mp4"])
        let thisRun = try folder(".splitting-BBBBBBBB-\(UUID().uuidString)", in: root, files: [".part-1.mp4"])
        let finished = try folder("Song", in: root, files: ["Song - Part 1 of 2.mp4", "Song - Part 2 of 2.mp4"])
        let olderBuildCutOff = try folder("Song (2)", in: root, files: ["Song - Part 1 of 3.mp4", ".part-2.mp4"])
        let arabicCutOff = try folder("أغنية", in: root, files: ["أغنية - جزء 01 من 12.mp4", ".part-2.mp4"])
        let finishedUnlisted = try folder("Other", in: root, files: ["Other - Part 1 of 1.mp4"])
        let usersOwn = try folder("Holiday", in: root, files: [".part-1.mp4", "notes.txt"])
        try Data("x".utf8).write(to: root.appendingPathComponent("loose.mp4"))

        ClipSplitter.removeUnfinishedSplits(in: root, listed: ["Song"], currentToken: "BBBBBBBB")

        #expect(!fm.fileExists(atPath: earlierRun.path))
        #expect(fm.fileExists(atPath: thisRun.path))
        #expect(fm.fileExists(atPath: finished.path))
        #expect(!fm.fileExists(atPath: olderBuildCutOff.path))
        #expect(!fm.fileExists(atPath: arabicCutOff.path))
        // No part being written: whatever it is, not a split cut off mid-way.
        #expect(fm.fileExists(atPath: finishedUnlisted.path))
        #expect(fm.fileExists(atPath: usersOwn.path))
        #expect(fm.fileExists(atPath: root.appendingPathComponent("loose.mp4").path))
    }

    @Test func withoutTheClipsListOlderFoldersWait() throws {
        let root = try tempDirectory("FollowUpClips")
        let earlierRun = try folder(".splitting-AAAAAAAA-\(UUID().uuidString)", in: root, files: [".part-1.mp4"])
        let olderBuildCutOff = try folder("Song", in: root, files: ["Song - Part 1 of 3.mp4", ".part-2.mp4"])
        ClipSplitter.removeUnfinishedSplits(in: root, listed: nil, currentToken: "BBBBBBBB")
        #expect(!FileManager.default.fileExists(atPath: earlierRun.path))
        #expect(FileManager.default.fileExists(atPath: olderBuildCutOff.path))
    }

    @Test func partNamesAreRecognisedInBothLanguages() {
        #expect(ClipSplitter.isPartFile(ClipSplitter.partFileName(title: "My video", number: 3, count: 12)))
        #expect(ClipSplitter.isPartFile("فيديو - جزء 03 من 12.mp4"))
        #expect(!ClipSplitter.isPartFile("holiday.mp4"))
        #expect(ClipSplitter.isPartBeingWritten(".part-12.mp4"))
        #expect(!ClipSplitter.isPartBeingWritten("part-12.mp4"))
    }
}

// MARK: 6. A damaged cached song

@Suite struct DamagedCacheCopyTests {
    @Test func onlyTheCachedCopyFailingCounts() {
        let cached = PlaybackCache.directory.appendingPathComponent("abc.m4a")
        let samePath = URL(fileURLWithPath: PlaybackCache.directory.path + "/./abc.m4a")
        let decodeError = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.fileFormatNotRecognized.rawValue)
        #expect(MusicPlayer.failedFromCache(playing: cached, cached: cached, error: nil))
        #expect(MusicPlayer.failedFromCache(playing: samePath, cached: cached, error: decodeError))
        // A stream, a download, or no cached copy at all: nothing to remove.
        #expect(!MusicPlayer.failedFromCache(playing: URL(string: "https://example.com/videoplayback?id=abc"), cached: cached, error: nil))
        #expect(!MusicPlayer.failedFromCache(playing: DownloadManager.directory.appendingPathComponent("abc.m4a"), cached: cached, error: nil))
        #expect(!MusicPlayer.failedFromCache(playing: cached, cached: nil, error: nil))
        // The media server restarting fails every item: the file is fine.
        let reset = NSError(domain: AVFoundationErrorDomain, code: AVError.Code.mediaServicesWereReset.rawValue)
        #expect(!MusicPlayer.failedFromCache(playing: cached, cached: cached, error: reset))
    }
}

// MARK: 8. Pasted layouts

@Suite struct PastedLayoutTests {
    @Test func aPastedLayoutGetsNewIdsForItselfAndEveryBlock() throws {
        let original = PlayerLayoutPresets.build(.classic, name: "Classic")
        let json = PlayerLayoutCodec.encodeOne(original)
        let pasted = try #require(PlayerLayoutCodec.decodePasted(json))
        #expect(pasted.id != original.id)
        #expect(pasted.name == "Classic")
        #expect(pasted.blocks.map(\.kind) == original.blocks.map(\.kind))
        #expect(Set(pasted.blocks.map(\.id)).isDisjoint(with: original.blocks.map(\.id)))
        #expect(Set(pasted.blocks.map(\.id)).count == pasted.blocks.count)
        // Pasted twice: the copies share no block either.
        let again = try #require(PlayerLayoutCodec.decodePasted(json))
        #expect(Set(again.blocks.map(\.id)).isDisjoint(with: pasted.blocks.map(\.id)))
    }

    @Test func blocksSharingAnIdArePulledApart() throws {
        var layout = PlayerLayoutPresets.build(.blank, name: "Twins")
        layout.blocks = layout.blocks.map { var b = $0; b.id = "same"; return b }
        let pasted = try #require(PlayerLayoutCodec.decodePasted(PlayerLayoutCodec.encodeOne(layout)))
        #expect(Set(pasted.blocks.map(\.id)).count == layout.blocks.count)
    }

    @Test func aPastedLayoutKeepsAtMostSixtyBlocks() throws {
        let block = LayoutBlock(kind: .button, x: 0.1, y: 0.1, width: 0.1, height: 0.05)
        let huge = PlayerLayout(name: "Huge", blocks: (0..<500).map { _ in block })
        let pasted = try #require(PlayerLayoutCodec.decodePasted(PlayerLayoutCodec.encodeOne(huge)))
        #expect(pasted.blocks.count == PlayerLayout.maxBlocks)
        #expect(PlayerLayoutCodec.decodePasted(String(repeating: " ", count: PlayerLayoutCodec.maxPastedBytes + 1)) == nil)
        #expect(PlayerLayoutCodec.decodePasted("not a layout") == nil)
    }
}

// MARK: 10. Music Home and account switches

@Suite struct HomeLoadGateTests {
    @Test func aLoadForAnotherAccountOrAnOlderOneIsDropped() {
        var gate = HomeLoadGate()
        let forMe = gate.begin(for: "me|ar|SA")
        #expect(gate.accepts(forMe, currentKey: "me|ar|SA"))
        // Switched accounts while it loaded: it must not show (or save) my Home under the other.
        #expect(!gate.accepts(forMe, currentKey: "kid|ar|SA"))
        // A retry or reconnect started after it: only the newest one writes.
        let retry = gate.begin(for: "me|ar|SA")
        #expect(!gate.accepts(forMe, currentKey: "me|ar|SA"))
        #expect(gate.accepts(retry, currentKey: "me|ar|SA"))
    }
}

// MARK: 11. CarPlay's drawn tiles

@MainActor
@Suite struct CarPlayTileCacheTests {
    @Test func tilesAreBoundedByWhatTheyWeigh() {
        let tile = CarPlayArtwork.tile(symbol: "music.note", colors: [.systemRed, .systemBlue])
        let weight = CarPlayTileCache.cost(of: tile)
        #expect(weight == 480 * 480 * 4)
        let cache = CarPlayTileCache(costLimit: weight * 3)
        for i in 0..<20 { cache["tile\(i)"] = tile }
        #expect((0..<20).filter { cache["tile\($0)"] != nil } == [17, 18, 19])
        // The one just shown stays; the least recently used goes.
        _ = cache["tile17"]
        cache["tile20"] = tile
        #expect(cache["tile17"] != nil)
        #expect(cache["tile18"] == nil)
        cache["tile20"] = nil
        #expect(cache["tile20"] == nil)
        cache.removeAll()
        #expect(cache["tile17"] == nil)
    }
}
