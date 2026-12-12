import Foundation
import Observation
import UIKit
import os

nonisolated let cloudLog = Logger(subsystem: "com.koda.ios", category: "cloud")

/// Koda Cloud on this iPhone, as Koda for Android's `cloud/KodaCloud.kt` runs it: one account per
/// profile, end-to-end encrypted sync of likes, saved albums, playlists and artists, playlists
/// (`own_playlists` where the server keeps it), history, the profile's name, what is kept offline
/// and what other devices send here. The protocol is koda-cloud's v1, ported in `Koda/Cloud`; the
/// app does the networking and maps the collections onto the library. Keys never reach a log.
@MainActor
@Observable
final class KodaCloud {
    static let shared = KodaCloud()
    static let defaultServer = "koda-cloud.ivorisnoob.lol"
    static let platform = "ios"
    static let ownPlaylists = "own_playlists"
    static let keepOffline = "keep_offline"
    /// A device the server hasn't seen sign in for this long is offered for removal.
    static let staleAfterMs: Int64 = 90 * 24 * 60 * 60 * 1000
    static let inboxPlayMs: Int64 = 10 * 60 * 1000
    static let inboxDropMs: Int64 = 30 * 24 * 60 * 60 * 1000

    /// What is kept beside the account per profile (nothing secret).
    struct Meta: Codable {
        var nameRole: String?
        var savedFed = false
        var listsFed = false
        var ownOfflineFed = false
        var listsKnown: [String] = []
        var collections: [String: [String]] = [:]
        var rotationPending = false
        var staleKept: [String] = []
        var keptOffline: [String] = []
    }

    private(set) var hasAccount = false
    private(set) var origin: String?
    private(set) var thisDeviceId: String?
    private(set) var devices: [CloudAccount.DeviceInfo] = []
    private(set) var plan: CloudPlan?
    private(set) var collections: Set<String>?
    private(set) var isSyncing = false
    private(set) var lastSyncedMs: Int64?
    private(set) var lastError: String?
    private(set) var isRemoved = false
    private(set) var justRecovered = false
    private(set) var keptOffline: Set<String> = []
    private(set) var staleKept: Set<String> = []
    /// The server new accounts go to: the last one typed, or the default.
    var server: String {
        get { UserDefaults.standard.string(forKey: "kodaCloudServer").flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultServer }
        set { UserDefaults.standard.set(newValue, forKey: "kodaCloudServer") }
    }

    @ObservationIgnored private(set) var account: CloudAccount?
    @ObservationIgnored private var profile: UUID?
    @ObservationIgnored private var mirror = CloudMirror()
    @ObservationIgnored private var history = CloudHistory()
    @ObservationIgnored private var lists: CloudPlaylists?
    @ObservationIgnored private var meta = Meta()
    @ObservationIgnored private var token: (value: String, expiresMs: Int64)?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var again = false
    @ObservationIgnored private var changingChain = false
    @ObservationIgnored private var applying = false
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var scheduledFor: Date?
    @ObservationIgnored private var statusReadAt: Date?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private var library: LibraryStore { .shared }
    static var nowMs: Int64 { Int64((Date().timeIntervalSince1970 * 1000).rounded()) }

    // MARK: Starting

    static let isAvailable = false

    /// Once, after launch: opens the active profile's account, follows library edits and profile
    /// switches, and syncs.
    func start() {
        // Koda Cloud is switched off (no longer in Settings): nothing opens an account or syncs.
        guard Self.isAvailable, !started else { return }
        started = true
        openActiveProfile()
        observeLibrary()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: LibraryStore.didSwitchProfile, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.openActiveProfile(); self?.syncSoon(1) }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncSoon(2); CloudLive.shared.reconsider() }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.save(); CloudLive.shared.reconsider() }
        })
        CloudKeeper.shared.start()
        CloudLive.shared.start()
        syncSoon(2)
    }

    private func observeLibrary() {
        withObservationTracking {
            _ = library.data
            _ = library.profiles.active?.name
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeLibrary()
                if !self.applying { self.libraryChanged() }
            }
        }
    }

    /// The account of the profile active now (Koda Cloud is per profile).
    func openActiveProfile() {
        let id = library.profiles.activeId
        if id == profile, account != nil || id == nil { return }
        save()
        profile = id
        account = nil
        token = nil
        lists = nil
        mirror = CloudMirror()
        history = CloudHistory()
        meta = Meta()
        isRemoved = false
        plan = nil
        guard let id else { refreshInfo(); return }
        if let m = CloudStore.read(id, "meta.json").flatMap({ try? JSONDecoder().decode(Meta.self, from: $0) }) { meta = m }
        keptOffline = Set(meta.keptOffline)
        staleKept = Set(meta.staleKept)
        if let keys = CloudStore.readKeys(id) {
            do {
                account = try CloudAccount.load(keys: keys, state: CloudStore.read(id, "state.json"))
                mirror = CloudStore.read(id, "mirror.json").flatMap { try? JSONDecoder().decode(CloudMirror.self, from: $0) } ?? CloudMirror()
                history = CloudStore.read(id, "history.json").flatMap { try? JSONDecoder().decode(CloudHistory.self, from: $0) } ?? CloudHistory()
                plan = CloudStore.read(id, "plan.json").flatMap { try? JSONDecoder().decode(CloudPlan.self, from: $0) }
                if let o = account?.origin, let c = meta.collections[o] { collections = Set(c) } else { collections = nil }
            } catch {
                cloudLog.error("Koda Cloud's saved account couldn't be read")
                account = nil
            }
        }
        refreshInfo()
        CloudLive.shared.reconsider()
    }

    func save() {
        guard let id = profile else { return }
        meta.keptOffline = keptOffline.sorted()
        meta.staleKept = staleKept.sorted()
        if let m = try? JSONEncoder().encode(meta) { CloudStore.write(id, "meta.json", m) }
        guard let account else { return }
        CloudStore.writeKeys(id, account.keys)
        if let s = try? account.stateData() { CloudStore.write(id, "state.json", s) }
        if let m = try? JSONEncoder().encode(mirror) { CloudStore.write(id, "mirror.json", m) }
        if let h = try? JSONEncoder().encode(history) { CloudStore.write(id, "history.json", h) }
        if let l = lists { CloudStore.write(id, "playlists.json", l.save()) }
        if let p = plan, let d = try? JSONEncoder().encode(p) { CloudStore.write(id, "plan.json", d) }
    }

    func refreshInfo() {
        hasAccount = account != nil
        origin = account?.origin
        thisDeviceId = account?.deviceHex
        devices = account?.devices ?? []
    }

    /// The canonical origin of what was typed, or why it isn't one.
    static func origin(_ text: String) throws -> String {
        var typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.contains("://") { typed = "https://" + typed }
        let o = try CloudAuth.canonicalOrigin(typed)
        // Plain HTTP only to this device, for a local test server.
        if o.hasPrefix("http://") && !(o.hasPrefix("http://localhost") || o.hasPrefix("http://127.0.0.1")) {
            throw CloudError.malformed(String(localized: "Koda Cloud servers need an https:// address."))
        }
        return o
    }

    /// What this device calls itself in the account's device list.
    static var deviceName: String { clipped(UIDevice.current.name.isEmpty ? UIDevice.current.model : UIDevice.current.name) }

    /// `name` cut to whole characters within 64 UTF-8 bytes.
    static func clipped(_ name: String) -> String {
        var out = ""
        for c in name where out.utf8.count + String(c).utf8.count <= 64 { out.append(c) }
        return out
    }

    // MARK: Making, joining and leaving an account

    /// Creates an account with this device as its first; the 24 recovery words, shown once.
    func createAccount(server text: String) async throws -> String {
        openActiveProfile()
        guard profile != nil else { throw CloudError.malformed("no profile") }
        let o = try Self.origin(text)
        let created = try CloudAccount.create(origin: o, name: Self.deviceName, platform: Self.platform, nowMs: Self.nowMs)
        _ = try await CloudHTTP(origin: o).send("POST", "/v1/accounts", body: created.body)
        server = text
        adopt(created.account)
        // The device that makes the account names it after its profile.
        meta.nameRole = "writes"
        save()
        syncSoon(0.5)
        return created.words
    }

    /// The account becomes this profile's.
    func adopt(_ a: CloudAccount) {
        account = a
        token = nil
        mirror = CloudMirror()
        history = CloudHistory()
        lists = nil
        meta.listsFed = false
        meta.savedFed = false
        meta.ownOfflineFed = false
        meta.listsKnown = []
        isRemoved = false
        save()
        refreshInfo()
        CloudLive.shared.reconsider()
    }

    /// A device that joined by pairing writes no profile name until it has the account's.
    func adoptPaired(_ a: CloudAccount) {
        adopt(a)
        meta.nameRole = "waits"
        save()
    }

    /// Leaves the account on this device only: its keys and files go; the account stays.
    func leave() {
        guard let id = profile else { return }
        CloudLive.shared.stop()
        let t = token?.value, o = origin
        account = nil
        token = nil
        lists = nil
        mirror = CloudMirror()
        history = CloudHistory()
        meta = Meta()
        plan = nil
        collections = nil
        keptOffline = []
        CloudStore.wipe(id)
        refreshInfo()
        if let t, let o { Task { _ = try? await CloudHTTP(origin: o).send("POST", "/v1/auth/logout", token: t) } }
    }

    // MARK: Signing in

    /// A session token, signing in again when the last is near its end.
    func session(for a: CloudAccount? = nil) async throws -> String {
        guard let target = a ?? account else { throw CloudError.malformed("no account") }
        if a == nil, let t = token, t.expiresMs - Self.nowMs > 60_000 { return t.value }
        let http = CloudHTTP(origin: target.origin)
        let challenge = try await http.send("POST", "/v1/auth/challenge", body: target.challengeBody)
        let answer: Data
        do { answer = try await http.send("POST", "/v1/auth/session", body: try target.sessionBody(challenge: challenge)) }
        catch let f as CloudHTTP.Failure {
            // A valid signature is refused with this only when the device was removed.
            if a == nil && f.code == "device_removed" { isRemoved = true }
            throw f
        }
        let s = try CloudAccount.readSession(answer)
        if a == nil { token = (s.token, s.expiresMs) }
        return s.token
    }

    func dropSession() { token = nil }

    /// The chain links after this device's head, then the key updates they bring.
    func fetchChain(_ a: CloudAccount, token: String) async throws {
        let http = CloudHTTP(origin: a.origin)
        while true {
            let path = a.chainAfter.map { "/v1/chain?after=\($0)" } ?? "/v1/chain"
            if try !a.takeChainPage(try await http.send("GET", path, token: token)) { break }
        }
        if a.keyState == .current { return }
        while true {
            if try !a.takeKeyUpdatesPage(try await http.send("GET", "/v1/key-updates?after=\(a.keyUpdatesAfter)", token: token)) { break }
        }
        if try a.applyKeyUpdates() == .missing {
            throw CloudError.conflict(String(localized: "This device is waiting for the account's new keys. Try again in a moment."))
        }
    }

    // MARK: Syncing

    private func libraryChanged() {
        guard account != nil, !isSyncing else { return }
        syncSoon(3)
    }

    /// Syncs after `delay` seconds, or sooner if one is already due sooner.
    func syncSoon(_ delay: Double) {
        guard account != nil else { return }
        let when = Date().addingTimeInterval(delay)
        if let s = scheduledFor, s <= when { return }
        scheduled?.cancel()
        scheduledFor = when
        scheduled = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.scheduledFor = nil
            await self.sync()
        }
    }

    func syncNow() { Task { await sync() } }

    func sync() async {
        openActiveProfile()
        guard let a = account, !isRemoved else { return }
        if isSyncing || changingChain { again = true; return }
        isSyncing = true
        let http = CloudHTTP(origin: a.origin)
        do {
            let t = try await session()
            try await fetchChain(a, token: t)
            await readStatus(http)
            if meta.rotationPending { try await rotateEpoch(a, token: t) }
            if a.cursor.isEmpty { await restoreSnapshots(a, http: http, token: t) }
            if usesOwnPlaylists { await startOwnPlaylists(a, http: http, token: t) }
            writeChanges(a)
            try await push(a, http: http, token: t)
            try await pull(a, http: http, token: t)
            if usesOwnPlaylists, afterPull(a) { try await push(a, http: http, token: t) }
            if let ack = a.ackBody() {
                _ = try await http.send("POST", "/v1/sync/ack", body: ack, token: t)
                a.acked()
            }
            await writeSnapshots(a, http: http, token: t)
            lastSyncedMs = Self.nowMs
            lastError = nil
        } catch let f as CloudHTTP.Failure {
            if f.code == "session_expired" {
                token = nil
                again = true
                lastError = nil
            } else {
                cloudLog.warning("Koda Cloud sync failed: \(f.code, privacy: .public)")
                lastError = f.friendly
            }
        } catch let e as CloudError {
            cloudLog.warning("Koda Cloud sync failed: \(String(describing: e), privacy: .public)")
            lastError = Self.describe(e)
        } catch {
            lastError = error.localizedDescription
        }
        // Also after a refusal: a limit reached is exactly when the plan is worth seeing.
        await readPlan(http)
        isSyncing = false
        save()
        refreshInfo()
        CloudKeeper.shared.reconsider()
        if again { again = false; syncSoon(0.2) }
    }

    static func describe(_ e: CloudError) -> String {
        switch e {
        case .malformed(let s), .conflict(let s), .ended(let s): s
        default: String(describing: e)
        }
    }

    private func readPlan(_ http: CloudHTTP) async {
        guard let t = try? await session() else { return }
        do {
            let read = try CloudPlan.read(try await http.send("GET", "/v1/account", token: t))
            if read != plan { plan = read }
            forgetKeptIfSeen()
        } catch {
            cloudLog.warning("Koda Cloud couldn't read the plan")
        }
    }

    /// The collections the server keeps (`GET /v1/status`), read at most every 15 minutes and kept
    /// per server.
    func readStatus(_ http: CloudHTTP) async {
        if collections != nil, let at = statusReadAt, Date().timeIntervalSince(at) < 15 * 60 { return }
        do {
            let s = try await http.status()
            statusReadAt = Date()
            collections = s.collections
            meta.collections[http.origin] = s.collections.sorted()
        } catch {
            if collections == nil { collections = meta.collections[http.origin].map(Set.init) }
        }
    }

    func serverKeeps(_ c: String) -> Bool { collections?.contains(c) == true }
    private var usesOwnPlaylists: Bool { account != nil && serverKeeps(Self.ownPlaylists) }

    private func registerCollections() -> [String] { CloudLibraryMap.registers + (serverKeeps(Self.keepOffline) ? [Self.keepOffline] : []) }

    /// Keys this app writes. Every `likes` key is: songs, saved albums and playlists, and
    /// followed artists, which Koda for iPhone keeps.
    private func owns(_ collection: String, _ key: String) -> Bool {
        collection != "likes" || key.hasPrefix("song:") || CloudLibraryMap.isSavedKey(key) || key.hasPrefix("artist:")
    }

    private func readable(_ collection: String, _ key: String, _ value: CJ) -> Bool {
        if collection == Self.keepOffline { return CloudLibraryMap.keepReadable(key, value) }
        if collection == "likes" && !key.hasPrefix("song:") { return CloudLibraryMap.card(key: key, value: value) != nil }
        return true
    }

    private func libraryState() -> [String: [String: CJ]] {
        CloudLibraryMap.state(library.data, keptOffline: keptOffline) { [mirror] c, k in mirror.value(c, k) }
    }

    /// Every difference between the library and the mirror.
    private func changes() -> [(String, String, CJ?)] {
        let now = libraryState()
        var out: [(String, String, CJ?)] = []
        for c in registerCollections() {
            if usesOwnPlaylists && c == "playlists" { continue }
            let current = now[c] ?? [:]
            let synced = mirror.values(c).filter { owns(c, $0.key) && readable(c, $0.key, $0.value) }
            for k in current.keys.sorted() where synced[k] != current[k] { out.append((c, k, current[k])) }
            for k in synced.keys.sorted() where current[k] == nil { out.append((c, k, nil)) }
        }
        return out
    }

    /// Once: saved items another device saved, kept unshown until now, are saved here, so both
    /// meet as the union rather than being written as removed.
    private func feedSaved() {
        guard !meta.savedFed else { return }
        applying = true
        defer { applying = false }
        var data = library.data
        for (k, v) in mirror.values("likes") where !k.hasPrefix("song:") {
            guard let card = CloudLibraryMap.card(key: k, value: v) else { continue }
            if card.kind == .artist {
                if !data.followedArtists.contains(where: { CloudLibraryMap.savedKey($0) == k }) { data.followedArtists.append(card) }
            } else if !data.savedCollections.contains(where: { CloudLibraryMap.savedKey($0) == k }) {
                data.savedCollections.append(card)
            }
        }
        library.data = data
        let now = libraryState()["likes"] ?? [:]
        for k in mirror.values("likes").keys where !k.hasPrefix("song:") {
            if let c = mirror.clock("likes", k), let v = now[k] { mirror.set("likes", k, c, v) }
        }
        meta.savedFed = true
    }

    private func writeChanges(_ a: CloudAccount) {
        feedSaved()
        for (c, k, v) in changes() {
            guard let clock = write(a, c, k, v) else { continue }
            mirror.set(c, k, clock, v)
        }
        if usesOwnPlaylists, lists != nil { _ = editLists(a) }
        guard library.profiles.activeId == profile else { return }
        writeProfileName(a)
        for (k, v) in history.unsent(library.data.plays, nowMs: Self.nowMs) {
            guard let clock = write(a, "history", k, v) else { continue }
            _ = history.apply(k, v, clock)
        }
    }

    @discardableResult
    private func write(_ a: CloudAccount, _ collection: String, _ key: String, _ value: CJ?) -> CloudClock? {
        do { return try a.write(collection: collection, change: CloudLibraryMap.change(key: key, value: value), nowMs: Self.nowMs) }
        catch { cloudLog.warning("Koda Cloud refused a change to \(collection, privacy: .public)"); return nil }
    }

    /// Plays removed here become clears, so they go on every device.
    func historyRemoved(from: Int64, to: Int64, songId: String?) {
        guard let a = account, !isRemoved else { return }
        let key = CloudHistory.clearKey(from, to, songId)
        let item = CloudHistory.clearItem(from, to, songId)
        guard let clock = write(a, "history", key, item) else { return }
        _ = history.apply(key, item, clock)
        save()
        syncSoon(3)
    }

    private func push(_ a: CloudAccount, http: CloudHTTP, token: String) async throws {
        var staleTries = 0
        while let (body, count) = a.pushBody() {
            do { _ = try await http.send("POST", "/v1/sync/push", body: body, token: token) }
            catch let f as CloudHTTP.Failure where f.code == "stale_epoch" && staleTries < 3 {
                staleTries += 1
                try await fetchChain(a, token: token)
                _ = try a.pushStale()
                continue
            }
            a.pushed(count)
            save()
        }
    }

    private func pull(_ a: CloudAccount, http: CloudHTTP, token: String) async throws {
        while true {
            let c = a.cursor
            let path = c.isEmpty ? "/v1/sync/pull" : "/v1/sync/pull?cursor=" + (c.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? c)
            let pulled = try a.takePull(try await http.send("GET", path, token: token), nowMs: Self.nowMs)
            merge(pulled.changes)
            if pulled.needChain {
                try await fetchChain(a, token: token)
                merge(a.retry(nowMs: Self.nowMs).changes)
            }
            save()
            if !pulled.hasMore { break }
        }
    }

    private func merge(_ changes: [CloudChange]) {
        guard !changes.isEmpty else { return }
        if usesOwnPlaylists, var l = lists {
            // Both playlist collections go to the merge as they came; only what own_playlists
            // changed is shown (a playlist only in `playlists` shows once converted).
            var changedOwn: [String] = []
            for ch in changes where ch.collection == Self.ownPlaylists || ch.collection == "playlists" {
                if let ids = try? l.apply(collection: ch.collection, change: ch.change, clock: ch.clock), ch.collection == Self.ownPlaylists {
                    for id in ids where !changedOwn.contains(id) { changedOwn.append(id) }
                }
            }
            lists = l
            applyLists(changedOwn)
        }
        var items: [String: [CloudLibraryMap.SnapItem]] = [:]
        var order: [String] = []
        for ch in changes {
            guard let (k, v) = CloudLibraryMap.read(ch.change) else { continue }
            if items[ch.collection] == nil { order.append(ch.collection) }
            items[ch.collection, default: []].append(CloudLibraryMap.SnapItem(key: k, value: v, clock: ch.clock))
        }
        // Saves before marks: a mark counts only while its album or playlist is saved.
        for c in order.sorted(by: { ($0 == "likes" ? 0 : 1) < ($1 == "likes" ? 0 : 1) }) { apply(items[c] ?? [], collection: c) }
    }

    /// Applies changes, from ops or a snapshot, to one collection.
    private func apply(_ items: [CloudLibraryMap.SnapItem], collection: String) {
        switch collection {
        case "history": return applyHistory(items)
        case "inbox": return applyInbox(items)
        case "profile": return applyProfile(items)
        case Self.keepOffline: return applyKeepOffline(items)
        case "likes", "playlists": break
        default: return
        }
        if collection == "playlists" && usesOwnPlaylists {
            // Shown from own_playlists; kept so snapshots written here still hold it.
            for it in items where mirror.clock(collection, it.key).map({ it.clock > $0 }) ?? true { mirror.set(collection, it.key, it.clock, it.value) }
            return
        }
        applying = true
        defer { applying = false }
        var applied: [String] = []
        var data = library.data
        for it in items {
            if let known = mirror.clock(collection, it.key), known >= it.clock { continue }
            if !owns(collection, it.key) || !applyRegister(&data, collection, it.key, it.value) {
                // Not this app's to show, or one this version can't read: kept for snapshots.
                mirror.set(collection, it.key, it.clock, it.value)
                continue
            }
            mirror.set(collection, it.key, it.clock, it.value)
            applied.append(it.key)
        }
        library.data = data
        guard !applied.isEmpty else { return }
        // The mirror keeps each item as this device now writes it, so it isn't written back.
        let now = libraryState()[collection] ?? [:]
        for k in applied { if let c = mirror.clock(collection, k) { mirror.set(collection, k, c, now[k]) } }
    }

    private func applyRegister(_ data: inout LibraryData, _ collection: String, _ key: String, _ value: CJ?) -> Bool {
        if collection == "likes" {
            if key.hasPrefix("song:") {
                let id = String(key.dropFirst(5))
                guard let value else { data.likedSongs.removeAll { $0.song.id == id }; return true }
                guard let song = CloudLibraryMap.song(value), song.id == id else { return false }
                if !data.likedSongs.contains(where: { $0.song.id == id }) { data.likedSongs.insert(LikedSong(song: song, date: .now), at: 0) }
                return true
            }
            let isArtist = key.hasPrefix("artist:")
            guard isArtist || CloudLibraryMap.isSavedKey(key) else { return false }
            guard let value else {
                if isArtist { data.followedArtists.removeAll { CloudLibraryMap.savedKey($0) == key } }
                else { data.savedCollections.removeAll { CloudLibraryMap.savedKey($0) == key } }
                return true
            }
            guard var card = CloudLibraryMap.card(key: key, value: value) else { return false }
            if isArtist {
                if let i = data.followedArtists.firstIndex(where: { CloudLibraryMap.savedKey($0) == key }) {
                    card.id = data.followedArtists[i].id
                    data.followedArtists[i] = card
                } else { data.followedArtists.insert(card, at: 0) }
            } else if let i = data.savedCollections.firstIndex(where: { CloudLibraryMap.savedKey($0) == key }) {
                // One saved here keeps its own id and kind; only what it says is refreshed.
                card.id = data.savedCollections[i].id
                card.kind = data.savedCollections[i].kind
                data.savedCollections[i] = card
            } else {
                data.savedCollections.insert(card, at: 0)
            }
            return true
        }
        // `playlists`: a whole-playlist register.
        guard let uuid = UUID(uuidString: key) else { return false }
        guard let value else { data.playlists.removeAll { $0.id == uuid }; return true }
        guard CloudLibraryMap.canonicalUUID(uuid) == key, let name = value["name"].string else { return false }
        let songs = (value["songs"].array ?? []).compactMap(CloudLibraryMap.song)
        let created = value["created"].double.map { Date(timeIntervalSinceReferenceDate: $0) }
        applyPlaylist(&data, id: uuid, name: name, songs: songs, created: created)
        return true
    }

    /// A playlist from another device: its songs from here that don't travel stay.
    private func applyPlaylist(_ data: inout LibraryData, id: UUID, name: String, songs: [Song], created: Date?) {
        if let i = data.playlists.firstIndex(where: { $0.id == id }) {
            let local = data.playlists[i].songs.filter { !CloudLibraryMap.travels($0) }
            data.playlists[i].name = name
            data.playlists[i].songs = songs + local
            if let created { data.playlists[i].created = created }
        } else {
            data.playlists.insert(LocalPlaylist(id: id, name: name, songs: songs, created: created ?? .now), at: 0)
        }
    }

    /// `keep_offline`: a mark counts only while the item is saved; one for an item not saved here
    /// is kept in the mirror, and the next sync writes its removal.
    private func applyKeepOffline(_ items: [CloudLibraryMap.SnapItem]) {
        let saved = Set(library.data.savedCollections.compactMap(CloudLibraryMap.savedKey))
        for it in items {
            if let known = mirror.clock(Self.keepOffline, it.key), known >= it.clock { continue }
            guard let v = it.value else {
                mirror.set(Self.keepOffline, it.key, it.clock, nil)
                keptOffline.remove(it.key)
                continue
            }
            guard CloudLibraryMap.keepReadable(it.key, v) else { mirror.set(Self.keepOffline, it.key, it.clock, v); continue }
            mirror.set(Self.keepOffline, it.key, it.clock, CloudLibraryMap.keepItem)
            if saved.contains(it.key) { keptOffline.insert(it.key) }
        }
    }

    /// History in one go: clears first, then the plays still shown once every change is in.
    private func applyHistory(_ items: [CloudLibraryMap.SnapItem]) {
        var plays: [CloudHistory.Play] = []
        var clears: [CloudHistory.Clear] = []
        for it in items {
            switch history.apply(it.key, it.value, it.clock) {
            case .newPlay(let p)?: plays.append(p)
            case .newClear(let c)?: clears.append(c)
            default: break
            }
        }
        guard !plays.isEmpty || !clears.isEmpty, library.profiles.activeId == profile else { return }
        applying = true
        defer { applying = false }
        var data = library.data
        for c in clears {
            data.plays.removeAll { r in c.covers(r.song.id, CloudHistory.ms(r.date)) && CloudLibraryMap.travels(r.song) }
        }
        let have = Set(data.plays.map { CloudHistory.playKey($0.song.id, CloudHistory.ms($0.date)) })
        var added = false
        for p in plays where history.isShown(p.songId, p.at) && !have.contains(CloudHistory.playKey(p.songId, p.at)) {
            guard let song = CloudLibraryMap.song(CJ.parse(p.song)) else { continue }
            data.plays.append(PlayRecord(song: song, date: Date(timeIntervalSince1970: Double(p.at) / 1000), seconds: Double(p.heardMs ?? 0) / 1000))
            added = true
        }
        if added {
            data.plays.sort { $0.date < $1.date }
            if data.plays.count > 20000 { data.plays.removeFirst(data.plays.count - 20000) }
        }
        library.data = data
    }

    // MARK: The profile's name

    private func nameRole() -> String? {
        if let r = meta.nameRole { return r }
        let added = devices.filter { $0.active }
        guard let first = added.min(by: { $0.addedSeq < $1.addedSeq }) else { return nil }
        meta.nameRole = first.thisDevice ? "writes" : "waits"
        return meta.nameRole
    }

    private func profileNameItem(_ name: String) -> CJ? {
        let cut = Self.clipped(name.trimmingCharacters(in: .whitespacesAndNewlines))
        return cut.isEmpty ? nil : .object(["name": .string(cut)])
    }

    private func writeProfileName(_ a: CloudAccount) {
        guard nameRole() == "writes", let name = library.profiles.active?.name, let item = profileNameItem(name),
              mirror.value("profile", "name") != item, let clock = write(a, "profile", "name", item) else { return }
        mirror.set("profile", "name", clock, item)
    }

    /// The account's name becomes this profile's, and from then this device keeps it current.
    private func applyProfile(_ items: [CloudLibraryMap.SnapItem]) {
        for it in items {
            if let known = mirror.clock("profile", it.key), known >= it.clock { continue }
            mirror.set("profile", it.key, it.clock, it.value)
            guard it.key == "name", let name = it.value?["name"].string, (1...64).contains(name.utf8.count),
                  !name.trimmingCharacters(in: .whitespaces).isEmpty, var p = library.profiles.active, p.id == profile else { continue }
            applying = true
            p.name = name
            library.profiles.update(p)
            applying = false
            meta.nameRole = "writes"
            if let item = profileNameItem(name) { mirror.set("profile", "name", it.clock, item) }
        }
    }

    // MARK: Send to device

    /// Writes a `play_item` or `open_item` for a device that isn't connected to `inbox`; it carries
    /// it out when it next syncs. False when it can't be sent.
    func sendToInbox(to: String, action: String, item: CloudLiveCore.Item) async -> Bool {
        openActiveProfile()
        guard let a = account, !isRemoved else { return false }
        if collections == nil { await readStatus(CloudHTTP(origin: a.origin)) }
        guard serverKeeps("inbox") else { return false }
        let key = "send:" + CloudBytes.hex(CloudBytes.random(16))
        var itemJSON: [String: CJ] = [:]
        for (k, v) in item.json { itemJSON[k] = CJ.from(v) }
        let value = CJ.object(["action": .string(action), "item": .object(itemJSON), "sent_ms": .number(Double(Self.nowMs)), "to": .string(to)])
        guard let clock = write(a, "inbox", key, value) else { return false }
        mirror.set("inbox", key, clock, value)
        save()
        syncSoon(0.3)
        return true
    }

    /// Inbox items addressed here are removed first (written and saved), then carried out, so each
    /// is carried out once.
    private func applyInbox(_ items: [CloudLibraryMap.SnapItem]) {
        guard let a = account else { return }
        var took = false
        for it in items {
            if let known = mirror.clock("inbox", it.key), known >= it.clock { continue }
            mirror.set("inbox", it.key, it.clock, it.value)
            guard it.key.hasPrefix("send:"), let o = it.value, o["to"].string == a.deviceHex,
                  let action = o["action"].string, action == "play_item" || action == "open_item",
                  case .object(let itemObject) = o["item"], let sentMs = o["sent_ms"].int64 else { continue }
            var raw: [String: Any] = [:]
            for (k, v) in itemObject {
                switch v {
                case .string(let s): raw[k] = s
                case .number(let d): raw[k] = NSNumber(value: Int64(d))
                default: break
                }
            }
            guard let item = CloudLiveCore.Item.from(json: raw), let removed = write(a, "inbox", it.key, nil) else { continue }
            mirror.set("inbox", it.key, removed, nil)
            save()
            took = true
            let age = Self.nowMs - sentMs
            if age > Self.inboxDropMs { continue }
            let carried = action == "play_item" && age > Self.inboxPlayMs ? "open_item" : action
            let from = devices.first { $0.id == it.clock.device }?.name
            CloudLive.shared.carryOutSent(carried, item, from: from)
        }
        if took { syncSoon(1) }
    }

    // MARK: Snapshots

    private func snapshotCollections() -> [String] {
        CloudLibraryMap.registers + ["history", "profile"] + [Self.ownPlaylists, "inbox", Self.keepOffline].filter(serverKeeps)
    }

    private func restoreSnapshots(_ a: CloudAccount, http: CloudHTTP, token: String) async {
        for c in snapshotCollections() { await restoreSnapshot(a, http: http, token: token, collection: c) }
    }

    private func restoreSnapshot(_ a: CloudAccount, http: CloudHTTP, token: String, collection: String) async {
        do {
            let list = try await http.send("GET", "/v1/sync/snapshots?collection=" + collection, token: token)
            guard let pick = try a.snapshotPick(list: list, collection: collection), pick.parts > 0 else { return }
            let id = CloudBytes.base32(pick.id)
            for n in 1...pick.parts {
                try a.snapshotTakePart(n, body: try await http.send("GET", "/v1/sync/snapshots/\(id)/parts/\(n)", token: token))
            }
            let restored = try a.snapshotRestore()
            if collection == Self.ownPlaylists || collection == "playlists", var l = lists {
                let changed = (try? l.applySnapshot(collection: collection, body: restored.body)) ?? []
                lists = l
                if collection == Self.ownPlaylists { applyLists(changed) }
            }
            if collection != Self.ownPlaylists, let items = CloudLibraryMap.readSnapshot(restored.body) { apply(items, collection: collection) }
            save()
        } catch {
            cloudLog.warning("Koda Cloud snapshot of \(collection, privacy: .public) wasn't restored")
        }
    }

    private func writeSnapshots(_ a: CloudAccount, http: CloudHTTP, token: String) async {
        for c in a.snapshotDue(nowMs: Self.nowMs) {
            let body: Data?
            switch c {
            case Self.ownPlaylists:
                body = (try? lists?.snapshot(collection: c)).flatMap { CloudLibraryMap.readSnapshot($0)?.isEmpty == false ? $0 : nil }
            case "history":
                let items = history.snapshotItems()
                body = items.isEmpty ? nil : CloudLibraryMap.snapshot(items)
            case "likes", "playlists", "inbox", "profile", Self.keepOffline:
                let items = mirror.snapshotItems(c)
                body = items.isEmpty ? nil : CloudLibraryMap.snapshot(items)
            default:
                body = nil
            }
            guard let body else { continue }
            do {
                let (made, parts) = try a.snapshotBody(collection: c, body: body, nowMs: Self.nowMs)
                let created = try await http.send("POST", "/v1/sync/snapshots", body: made, token: token)
                let id = try CloudAccount.snapshotCreatedId(created).id
                for n in 1...max(parts, 1) {
                    _ = try await http.send("PUT", "/v1/sync/snapshots/\(id)/parts/\(n)", body: try a.snapshotPart(n), token: token)
                }
                a.snapshotUploaded()
                save()
            } catch {
                cloudLog.warning("Koda Cloud snapshot of \(c, privacy: .public) wasn't written")
            }
        }
    }

    // MARK: Playlists that merge

    /// The merged playlists, opened from `playlists.json` the first time.
    private func openLists() -> CloudPlaylists {
        if let l = lists { return l }
        if let id = profile, let d = CloudStore.read(id, "playlists.json"), let l = try? CloudPlaylists.load(d) { lists = l; return l }
        meta.listsFed = false
        let l = CloudPlaylists()
        lists = l
        return l
    }

    /// The first sync with `own_playlists`: the merge gets the `playlists` items this device has
    /// to convert from, and the newest snapshot of `own_playlists`.
    private func startOwnPlaylists(_ a: CloudAccount, http: CloudHTTP, token: String) async {
        var l = openLists()
        guard !meta.listsFed else { return }
        let items = mirror.snapshotItems("playlists")
        if !items.isEmpty {
            guard (try? l.applySnapshot(collection: "playlists", body: CloudLibraryMap.snapshot(items))) != nil else { return }
            lists = l
        }
        await restoreSnapshot(a, http: http, token: token, collection: Self.ownPlaylists)
        meta.listsFed = true
        save()
    }

    /// After a full pull: converts `playlists`, then writes this device's edits.
    private func afterPull(_ a: CloudAccount) -> Bool {
        guard var l = lists else { return false }
        var wrote = false
        var converted: [String] = []
        for (id, items) in l.conversions() {
            if writeItems(a, &l, items) > 0 { wrote = true }
            converted.append(id)
        }
        lists = l
        // A converted playlist has no `offline` of its own yet: this device's mark stays.
        applyLists(converted, takeOffline: false)
        if editLists(a) { wrote = true }
        meta.listsKnown = library.data.playlists.map { CloudLibraryMap.canonicalUUID($0.id) }
        save()
        return wrote
    }

    private func writeItems(_ a: CloudAccount, _ l: inout CloudPlaylists, _ items: [CloudPlaylists.Item]) -> Int {
        guard let all = try? CloudPlaylists.changes(items) else { return 0 }
        var n = 0
        for c in all {
            guard let clock = try? a.write(collection: Self.ownPlaylists, change: c, nowMs: Self.nowMs) else { continue }
            _ = try? l.apply(collection: Self.ownPlaylists, change: c, clock: clock)
            n += 1
        }
        return n
    }

    /// Shows the merged playlists `ids` here as the merge reads them: changed, added or deleted.
    private func applyLists(_ ids: [String], takeOffline: Bool = true) {
        guard !ids.isEmpty, let l = lists else { return }
        applying = true
        defer { applying = false }
        var data = library.data
        for id in ids {
            guard let uuid = UUID(uuidString: id) else { continue }
            guard let shown = l.get(id) else { data.playlists.removeAll { $0.id == uuid }; continue }
            let created = shown.createdMs > 0 ? Date(timeIntervalSince1970: Double(shown.createdMs) / 1000) : nil
            applyPlaylist(&data, id: uuid, name: shown.name, songs: shown.songs.compactMap(CloudLibraryMap.song), created: created)
            if takeOffline {
                if shown.offline { keptOffline.insert("own:" + id) } else { keptOffline.remove("own:" + id) }
            }
        }
        library.data = data
    }

    private func draft(_ p: LocalPlaylist, current: CloudPlaylists.Playlist?) -> CloudPlaylists.Draft {
        var theirs: [String: [CJ]] = [:]
        for s in current?.songs ?? [] { if let id = CloudPlaylists.songId(s) { theirs[id, default: []].append(s) } }
        var songs: [CJ] = []
        for s in p.songs where CloudLibraryMap.travels(s) {
            if var list = theirs[s.id], !list.isEmpty { songs.append(list.removeFirst()); theirs[s.id] = list }
            else { songs.append(CloudLibraryMap.songJSON(s)) }
        }
        let id = CloudLibraryMap.canonicalUUID(p.id)
        return CloudPlaylists.Draft(createdMs: current?.createdMs ?? CloudHistory.ms(p.created), name: p.name, summary: current?.summary,
                                    offline: keptOffline.contains("own:" + id), songs: songs)
    }

    private func editLists(_ a: CloudAccount) -> Bool {
        guard var l = lists else { return false }
        if !meta.ownOfflineFed {
            // Once: playlists another device kept offline are kept offline here.
            for p in l.list() where p.offline && library.data.playlists.contains(where: { CloudLibraryMap.canonicalUUID($0.id) == p.id }) {
                keptOffline.insert("own:" + p.id)
            }
            meta.ownOfflineFed = true
        }
        let shown = Dictionary(l.list().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var edits: [(String, CloudPlaylists.Draft?)] = []
        var here = Set<String>()
        for p in library.data.playlists {
            let id = CloudLibraryMap.canonicalUUID(p.id)
            here.insert(id)
            let d = draft(p, current: shown[id])
            if let cur = shown[id], cur.name == d.name, (cur.summary ?? "") == (d.summary ?? ""), cur.offline == d.offline,
               cur.songs.map(CloudPlaylists.songId) == d.songs.map(CloudPlaylists.songId) { continue }
            edits.append((id, d))
        }
        let known = Set(meta.listsKnown)
        for id in shown.keys.sorted() where !here.contains(id) && known.contains(id) { edits.append((id, nil)) }
        var wrote = false
        for (id, d) in edits {
            guard let items = try? l.edit(id, draft: d) else { continue }
            if writeItems(a, &l, items) > 0 { wrote = true }
        }
        lists = l
        return wrote
    }

    // MARK: Keep offline

    func isKeptOffline(_ key: String) -> Bool { keptOffline.contains(key) }

    /// "Keep offline everywhere" with a server that carries the mark, "Keep offline" here otherwise.
    func setKeptOffline(_ key: String, _ kept: Bool) {
        if kept { keptOffline.insert(key); CloudKeeper.shared.markedHere(key) } else { keptOffline.remove(key) }
        save()
        CloudKeeper.shared.reconsider()
        syncSoon(1)
    }

    // MARK: Changing the chain

    private func changingChain<T>(_ body: () async throws -> T) async throws -> T {
        while isSyncing || changingChain { try await Task.sleep(for: .milliseconds(150)) }
        changingChain = true
        defer {
            changingChain = false
            if again { again = false; syncSoon(0.2) }
        }
        return try await body()
    }

    private func appendLink(_ a: CloudAccount, token: String, make: () throws -> Data) async throws {
        let http = CloudHTTP(origin: a.origin)
        for attempt in 0..<2 {
            try await fetchChain(a, token: token)
            let body = try make()
            do {
                do { _ = try await http.send("POST", "/v1/chain", body: body, token: token) }
                catch let f as CloudHTTP.Failure where f.status == 0 { _ = try await http.send("POST", "/v1/chain", body: body, token: token) }
                try a.chainWritten()
                save()
                refreshInfo()
                return
            } catch let f as CloudHTTP.Failure {
                a.chainRefused()
                if f.code == "chain_conflict" && attempt == 0 { continue }
                throw f
            }
        }
    }

    func removeDevice(_ id: String) async throws {
        guard let device = CloudBytes.unhex(id) else { return }
        try await changingChain {
            guard let a = account else { throw CloudError.malformed("no account") }
            try await appendLink(a, token: try await session()) { try a.removeDeviceBody(device, nowMs: Self.nowMs) }
        }
        syncSoon(0.3)
    }

    func rename(deviceId: String, to text: String) async throws {
        let name = Self.clipped(text.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !name.isEmpty, let id = CloudBytes.unhex(deviceId) else { return }
        let platform = deviceId == thisDeviceId ? Self.platform : (devices.first { $0.id == deviceId }?.platform ?? "")
        try await changingChain {
            guard let a = account else { throw CloudError.malformed("no account") }
            try await appendLink(a, token: try await session()) { try a.renameBody(deviceId: id, name: name, platform: platform, nowMs: Self.nowMs) }
        }
    }

    /// A device that joined by pairing names itself once it holds the account's keys.
    func nameThisDevice() async {
        guard let id = thisDeviceId else { return }
        do { try await rename(deviceId: id, to: Self.deviceName) } catch { cloudLog.warning("Koda Cloud couldn't name this device") }
    }

    private func rotateEpoch(_ a: CloudAccount, token: String) async throws {
        let was = changingChain
        changingChain = true
        defer { changingChain = was }
        try await appendLink(a, token: token) { try a.rotateEpochBody(nowMs: Self.nowMs) }
        meta.rotationPending = false
    }

    // MARK: Recovery and the account

    /// Recovers the account on this device from the 24 words (recovery.md, "What the device does").
    func recover(server text: String, words: String) async throws {
        openActiveProfile()
        guard profile != nil else { throw CloudError.malformed("no profile") }
        let o = try Self.origin(text)
        let http = CloudHTTP(origin: o)
        let rk = try CloudRecovery.key(fromWords: words)
        let rsk = CloudRecovery.signingSeed(rk), rxk = CloudRecovery.sealingKey(rk)
        let rskPublic = try CloudCrypto.publicKey(seed: rsk)
        let sid = CloudAuth.serverId(o)
        let accountId: Data, opened: CloudRecovery.Opened, grant: String
        do {
            let challenge = try CloudReply(try await http.send("POST", "/v1/recovery/challenge", body: CloudPB.Enc().bytes(1, rskPublic).finish()))
            let nonce = try CloudBytes.exact(challenge.bytes(1), 32, "nonce")
            guard challenge.bytes(3) == sid else { throw CloudError.conflict("the challenge is for another server") }
            let sig = try CloudCrypto.sign(seed: rsk, context: CloudContext.recoverySession, message: sid + rskPublic + nonce)
            let r = try CloudReply(try await http.send("POST", "/v1/recovery/bundle", body: CloudPB.Enc().bytes(1, rskPublic).bytes(2, nonce).bytes(3, sig).finish()))
            accountId = try CloudBytes.exact(r.bytes(1), 16, "account id")
            opened = try CloudRecovery.openBundle(rxk: rxk, accountId: accountId, wrapped: r.bytes(2))
            grant = r.string(3)
            guard !grant.isEmpty else { throw CloudError.malformed("no grant") }
        } catch let f as CloudHTTP.Failure where (400..<500).contains(f.status) && f.code != "rate_limited" {
            throw CloudError.malformed(String(localized: "These words don't open an account on this server. Check each word, and that the server is the one the account was made on."))
        }
        var chain: CloudChain?
        while true {
            let path = chain.map { "/v1/recovery/chain?after=\($0.headSeq)" } ?? "/v1/recovery/chain"
            let r = try CloudReply(try await http.send("GET", path, token: grant))
            for l in r.all(1) {
                let x = try CloudReply(l)
                if var c = chain { try c.append(payload: x.bytes(1), signature: x.bytes(2)); chain = c }
                else { chain = try CloudChain.genesis(accountId: accountId, payload: x.bytes(1), signature: x.bytes(2)) }
            }
            if r.u64(2) == 0 { break }
        }
        guard var c = chain else { throw CloudError.malformed("no chain") }
        try opened.check(c)
        let secrets = opened.secrets
        guard secrets.newestEpoch == c.epoch else { throw CloudError.conflict("the bundle is not of the chain's epoch") }
        let deviceId = CloudBytes.random(16), dsk = CloudCrypto.newSigningSeed(), dxk = CloudBytes.random(32)
        let label = try CloudLabel.seal(ark: secrets.epochs[secrets.epochs.count - 1], accountId: accountId, epoch: c.epoch, deviceId: deviceId,
                                        name: Self.deviceName, platform: Self.platform)
        let entry = try CloudEntry.make(accountId: accountId, aikPublic: try secrets.aikPublic(), deviceId: deviceId, dskSeed: dsk,
                                        dxkPublic: try CloudCrypto.x25519Public(privateKey: dxk), sealedLabel: label)
        let link = try c.writeAddDevice(aikSeed: secrets.aikSeed, entry: entry, createdMs: Self.nowMs)
        _ = try await http.send("POST", "/v1/recovery/device", body: CloudPB.Enc().bytes(1, link.encoded).finish(), token: grant)
        try c.append(payload: link.payload, signature: link.signature)
        let a = CloudAccount(origin: o, accountId: accountId, deviceId: deviceId, dskSeed: dsk, dxkPrivate: dxk)
        a.install(secrets)
        a.setChain(c)
        // Kept before anything else can fail: the device is in the account now.
        adopt(a)
        server = text
        meta.nameRole = "waits"
        meta.rotationPending = true
        justRecovered = true
        save()
        do { try await rotateEpoch(a, token: try await session()) } catch { cloudLog.warning("Koda Cloud recovery's new epoch waits") }
        save()
        refreshInfo()
        syncSoon(0.2)
    }

    func seenRecoveredDevices() { justRecovered = false }

    /// New recovery words; the old ones stop working.
    func replaceRecoveryWords() async throws -> String {
        try await changingChain {
            guard let a = account else { throw CloudError.malformed("no account") }
            let t = try await session()
            try await fetchChain(a, token: t)
            let (words, body) = try a.replaceRecoveryBody()
            _ = try await CloudHTTP(origin: a.origin).send("PUT", "/v1/recovery/bundle", body: body, token: t)
            a.recoveryReplaced()
            save()
            return words
        }
    }

    func deleteAccount() async throws {
        try await changingChain {
            guard let a = account else { throw CloudError.malformed("no account") }
            let t = try await session()
            let http = CloudHTTP(origin: a.origin)
            let challenge = try await http.send("POST", "/v1/account/delete-challenge", token: t)
            _ = try await http.send("DELETE", "/v1/account", body: try a.deleteBody(challenge: challenge), token: t)
        }
        leave()
    }

    // MARK: Old devices

    func lastSeen(_ d: CloudAccount.DeviceInfo) -> Int64? { plan?.seen[d.id] }

    /// The account's other devices not seen for 90 days (one never seen counts from when it was
    /// added), less any the person said to keep since.
    var staleDevices: [CloudAccount.DeviceInfo] {
        let now = Self.nowMs
        return devices.filter { d in
            guard d.active, !d.thisDevice, !staleKept.contains(d.id), let seen = lastSeen(d) else { return false }
            let since = seen > 0 ? seen : d.addedMs
            return since > 0 && now - since >= Self.staleAfterMs
        }
    }

    func keepStaleDevice(_ d: CloudAccount.DeviceInfo) {
        staleKept.insert(d.id)
        save()
    }

    /// A kept device seen again goes quiet again.
    func forgetKeptIfSeen() {
        let now = Self.nowMs
        for id in staleKept {
            if let seen = plan?.seen[id], seen > 0, now - seen < Self.staleAfterMs { staleKept.remove(id) }
        }
    }

    // MARK: Pairing hooks

    func pairingAppended(_ link: CloudLink) throws {
        try account?.takeLink(link)
        save()
        refreshInfo()
    }

    func syncSoonFromPairing() { syncSoon(1) }
}
