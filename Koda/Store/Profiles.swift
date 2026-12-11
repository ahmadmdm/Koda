import Foundation
import Observation
import os

/// One person using the app on this iPhone. Koda for Android's local profiles: each has its own
/// library file (likes, playlists, listening and watch history with resume points, searches,
/// follows, hidden channels, taste, the downloaded-songs list) and, optionally, the YouTube
/// account it signs in as. Settings, the downloaded media files and the accounts' sessions stay
/// device-wide.
///
/// Not the Koda Cloud profile name: that is the name a paired cloud shows for this device.
nonisolated struct KodaProfile: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var emoji: String
    /// Index into `KodaProfile.colours`; an index past the end wraps, so a newer build's colour
    /// still draws on an older one.
    var colour: Int
    var created: Date
    /// The YouTube account (`YouTubeAccount.id`) this profile is signed in as, or nil: signed out.
    var accountId: UUID?

    init(id: UUID = UUID(), name: String, emoji: String = "🙂", colour: Int = 0, created: Date = .now, accountId: UUID? = nil) {
        self.id = id
        self.name = name
        self.emoji = emoji
        self.colour = colour
        self.created = created
        self.accountId = accountId
    }

    /// Hues for the avatar's disc (0...1), in a fixed order: append, never reorder.
    static let colours: [Double] = [0.75, 0.58, 0.47, 0.33, 0.12, 0.03, 0.92, 0.66]
    static let emojis = ["🙂", "😎", "🦊", "🐼", "🐱", "🦁", "🐸", "🦄", "🚀", "🎧", "⚽️", "🌸", "🎮", "📚", "🍉", "⭐️"]

    var hue: Double { Self.colours[((colour % Self.colours.count) + Self.colours.count) % Self.colours.count] }

    enum CodingKeys: String, CodingKey { case id, name, emoji, colour, created, accountId }

    /// Tolerant: a field added later reads as its default rather than failing the whole roster.
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = (try? c.decode(String.self, forKey: .name)) ?? ""
        emoji = (try? c.decode(String.self, forKey: .emoji)) ?? "🙂"
        colour = (try? c.decode(Int.self, forKey: .colour)) ?? 0
        created = (try? c.decode(Date.self, forKey: .created)) ?? .distantPast
        accountId = try? c.decodeIfPresent(UUID.self, forKey: .accountId)
    }
}

nonisolated struct ProfileRoster: Codable, Equatable, Sendable {
    var profiles: [KodaProfile]
    var activeId: UUID

    var active: KodaProfile? { profiles.first { $0.id == activeId } }
}

/// Where the profiles' files live, under one base folder (Application Support in the app).
nonisolated struct ProfileFiles: Sendable {
    let base: URL

    static var standard: ProfileFiles {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return ProfileFiles(base: dir)
    }

    var rosterURL: URL { base.appendingPathComponent("profiles.json") }
    /// The single library of builds from before profiles.
    var legacyLibraryURL: URL { base.appendingPathComponent("library.json") }
    /// Where the migration leaves the pre-profiles library, untouched.
    var legacyBackupURL: URL { base.appendingPathComponent("library-before-profiles.json") }
    var profilesDirectory: URL { base.appendingPathComponent("Profiles", isDirectory: true) }
    /// A deleted profile's folder is moved here rather than destroyed.
    var deletedDirectory: URL { profilesDirectory.appendingPathComponent("Deleted", isDirectory: true) }

    func directory(for id: UUID) -> URL { profilesDirectory.appendingPathComponent(id.uuidString, isDirectory: true) }
    func libraryURL(for id: UUID) -> URL { directory(for: id).appendingPathComponent("library.json") }
}

/// Reading the roster, and bringing a pre-profiles install forward. Pure file work, so it can be
/// tested against a temporary folder.
nonisolated enum ProfileMigration {
    private static let log = Logger(subsystem: "Koda", category: "Profiles")

    /// The roster, migrating the old single library into a default profile the first time. Nil
    /// when it can't be worked out now (the files are still locked before the first unlock):
    /// nothing is written then, and the caller tries again later.
    static func loadOrMigrate(_ files: ProfileFiles, defaultName: String, accountId: UUID?) -> ProfileRoster? {
        let fm = FileManager.default
        if fm.fileExists(atPath: files.rosterURL.path) {
            guard let raw = try? Data(contentsOf: files.rosterURL) else { return nil }
            if let roster = try? JSONDecoder().decode(ProfileRoster.self, from: raw), !roster.profiles.isEmpty {
                var fixed = roster
                if fixed.active == nil { fixed.activeId = fixed.profiles[0].id; try? save(fixed, files) }
                setAsideLegacy(files)
                return fixed
            }
            // A roster that doesn't decode is kept aside; the profiles' folders say who exists.
            let aside = files.base.appendingPathComponent("profiles-unreadable-\(Int(Date.now.timeIntervalSince1970)).json")
            try? fm.moveItem(at: files.rosterURL, to: aside)
            log.error("Profile roster unreadable, moved aside")
        }
        if let recovered = recoverFromFolders(files) {
            guard (try? save(recovered, files)) != nil else { return nil }
            setAsideLegacy(files)
            return recovered
        }

        // First launch with profiles: the library there is becomes the default profile's.
        let profile = KodaProfile(name: defaultName, emoji: "🙂", colour: 0, accountId: accountId)
        let legacy = files.legacyLibraryURL
        if fm.fileExists(atPath: legacy.path) {
            guard let bytes = try? Data(contentsOf: legacy) else { return nil } // locked: try later
            do {
                try fm.createDirectory(at: files.directory(for: profile.id), withIntermediateDirectories: true)
                let target = files.libraryURL(for: profile.id)
                try bytes.write(to: target, options: .atomic)
                // Byte for byte, or the old file stays the library and nothing changes.
                guard try Data(contentsOf: target) == bytes else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                try? fm.removeItem(at: files.directory(for: profile.id))
                log.error("Library migration failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        let roster = ProfileRoster(profiles: [profile], activeId: profile.id)
        do { try save(roster, files) } catch {
            try? fm.removeItem(at: files.directory(for: profile.id))
            return nil
        }
        setAsideLegacy(files)
        return roster
    }

    static func save(_ roster: ProfileRoster, _ files: ProfileFiles) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: files.profilesDirectory, withIntermediateDirectories: true)
        try encoder.encode(roster).write(to: files.rosterURL, options: .atomic)
    }

    /// The old single library, once a roster exists, is renamed rather than deleted: the backup
    /// the migration promised. One found later (an older build ran in between) gets its own name.
    private static func setAsideLegacy(_ files: ProfileFiles) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: files.legacyLibraryURL.path) else { return }
        var target = files.legacyBackupURL
        if fm.fileExists(atPath: target.path) {
            target = files.base.appendingPathComponent("library-unmerged-\(Int(Date.now.timeIntervalSince1970)).json")
        }
        try? fm.moveItem(at: files.legacyLibraryURL, to: target)
    }

    /// A roster lost (or unreadable) while the profiles' folders are still there: one profile per
    /// folder, so no library goes unreachable. Their names and faces are gone with the roster.
    private static func recoverFromFolders(_ files: ProfileFiles) -> ProfileRoster? {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: files.profilesDirectory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        let found: [(UUID, Date)] = entries.compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent),
                  fm.fileExists(atPath: url.appendingPathComponent("library.json").path) else { return nil }
            let created = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return (id, created)
        }.sorted { $0.1 < $1.1 }
        guard !found.isEmpty else { return nil }
        let profiles = found.enumerated().map { i, item in
            KodaProfile(id: item.0, name: String(localized: "Profile \(i + 1)"), colour: i, created: item.1)
        }
        return ProfileRoster(profiles: profiles, activeId: profiles[0].id)
    }
}

/// The roster of profiles and which one is active. Switching goes through
/// `LibraryStore.switchProfile(to:)`, which saves the library being left and loads the next.
@MainActor
@Observable
final class ProfileStore {
    static let shared = ProfileStore(files: .standard, currentAccount: { AccountSession.shared.active?.id })

    let files: ProfileFiles
    /// Nil only while the roster can't be read yet (locked before the first unlock).
    private(set) var roster: ProfileRoster?
    @ObservationIgnored private let currentAccount: () -> UUID?
    @ObservationIgnored private let log = Logger(subsystem: "Koda", category: "Profiles")

    init(files: ProfileFiles, currentAccount: @escaping () -> UUID? = { nil }) {
        self.files = files
        self.currentAccount = currentAccount
        roster = ProfileMigration.loadOrMigrate(files, defaultName: String(localized: "Me"), accountId: currentAccount())
    }

    var profiles: [KodaProfile] { roster?.profiles ?? [] }
    var activeId: UUID? { roster?.activeId }
    var active: KodaProfile? { roster?.active }

    func profile(_ id: UUID) -> KodaProfile? { profiles.first { $0.id == id } }

    /// Tries the roster again (after the first unlock). True when it is available now.
    @discardableResult
    func reloadIfNeeded() -> Bool {
        if roster == nil {
            roster = ProfileMigration.loadOrMigrate(files, defaultName: String(localized: "Me"), accountId: currentAccount())
        }
        return roster != nil
    }

    /// The library file of a profile: absent until its first save, which reads as empty.
    func libraryURL(for id: UUID) -> URL { files.libraryURL(for: id) }

    @discardableResult
    func create(name: String, emoji: String, colour: Int, accountId: UUID? = nil) -> KodaProfile? {
        guard var roster else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = KodaProfile(name: trimmed.isEmpty ? String(localized: "Profile \(roster.profiles.count + 1)") : trimmed,
                                  emoji: emoji, colour: colour, accountId: accountId)
        try? FileManager.default.createDirectory(at: files.directory(for: profile.id), withIntermediateDirectories: true)
        roster.profiles.append(profile)
        commit(roster)
        return profile
    }

    /// Name, face or linked account.
    func update(_ profile: KodaProfile) {
        guard var roster, let i = roster.profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        var p = profile
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if p.name.isEmpty { p.name = roster.profiles[i].name }
        guard p != roster.profiles[i] else { return }
        roster.profiles[i] = p
        commit(roster)
    }

    /// Only `LibraryStore` calls this, between saving one library and loading the next.
    func setActive(_ id: UUID) {
        guard var roster, roster.profiles.contains(where: { $0.id == id }), roster.activeId != id else { return }
        roster.activeId = id
        commit(roster)
    }

    /// Takes a profile off the roster; its folder is moved to Profiles/Deleted, not destroyed. The
    /// last profile can't go, nor the active one (switch away first: `LibraryStore.deleteProfile`).
    @discardableResult
    func remove(_ id: UUID) -> Bool {
        guard var roster, roster.profiles.count > 1, roster.activeId != id,
              let i = roster.profiles.firstIndex(where: { $0.id == id }) else { return false }
        let removed = roster.profiles.remove(at: i)
        commit(roster)
        let fm = FileManager.default
        let source = files.directory(for: id)
        if fm.fileExists(atPath: source.path) {
            try? fm.createDirectory(at: files.deletedDirectory, withIntermediateDirectories: true)
            let safeName = removed.name.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
            let target = files.deletedDirectory.appendingPathComponent("\(safeName)-\(id.uuidString)-\(Int(Date.now.timeIntervalSince1970))")
            do { try fm.moveItem(at: source, to: target) } catch {
                log.error("Couldn't move a deleted profile's folder: \(error.localizedDescription, privacy: .public)")
            }
        }
        return true
    }

    /// The other profiles' library files, for questions that span the device (is a downloaded file
    /// still listed by someone else?).
    func otherLibraryURLs(than id: UUID?) -> [URL] {
        profiles.filter { $0.id != id }.map { libraryURL(for: $0.id) }
    }

    private func commit(_ next: ProfileRoster) {
        do { try ProfileMigration.save(next, files) } catch {
            log.error("Couldn't save the profile roster: \(error.localizedDescription, privacy: .public)")
        }
        roster = next
    }
}
