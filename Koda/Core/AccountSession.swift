import CryptoKit
import Foundation
import Security
import UIKit

/// A signed-in YouTube account: the cookie string captured from Google's own sign-in page and
/// what YouTube says about who it belongs to. Ported from Koda for Android (`docs/identity.md`).
nonisolated struct YouTubeAccount: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var cookies: String
    var name: String?
    var handle: String?
    var avatar: String?
    var datasyncId: String?
    var expired = false
}

/// `expired` came later: a stored account without it is not expired. Synthesized decoding would
/// reject the whole list, and the next save would sign every account out.
nonisolated extension YouTubeAccount {
    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
                  cookies: try c.decode(String.self, forKey: .cookies),
                  name: try c.decodeIfPresent(String.self, forKey: .name),
                  handle: try c.decodeIfPresent(String.self, forKey: .handle),
                  avatar: try c.decodeIfPresent(String.self, forKey: .avatar),
                  datasyncId: try c.decodeIfPresent(String.self, forKey: .datasyncId),
                  expired: try c.decodeIfPresent(Bool.self, forKey: .expired) ?? false)
    }
}

/// Where the account list is kept: the Keychain in the app, memory in tests.
nonisolated protocol AccountStorage: Sendable {
    func read() -> StoredRead
    func write(_ data: Data)
}

/// What reading a Keychain item found.
nonisolated enum StoredRead: Equatable, Sendable {
    case found(Data)
    /// No item: nothing was ever stored.
    case missing
    /// The item can't be read now (`errSecInteractionNotAllowed`: the app started before the first
    /// unlock after a reboot). Not the same as no item: nothing may be written over it.
    case locked
}

nonisolated struct KeychainAccountStorage: AccountStorage {
    func read() -> StoredRead { Keychain.readResult() }
    func write(_ data: Data) { Keychain.write(data) }
}

/// The signed-in accounts and which one is active. Cookies are a credential: they live in the
/// Keychain (this device only, never in backups), never in UserDefaults or the library file.
nonisolated final class AccountSession: @unchecked Sendable {
    static let shared = AccountSession(storage: KeychainAccountStorage())

    /// Signs the requests made inside `withValue` as this account instead of the active one (to
    /// read each account's subscriptions).
    @TaskLocal static var signingAccount: UUID?

    private let storage: any AccountStorage
    private let lock = NSLock()
    /// Held across a snapshot and its Keychain write, so concurrent saves (cookie rotations from
    /// parallel requests) land in order and an older snapshot never overwrites a newer one.
    private let persistLock = NSLock()
    private var accounts: [YouTubeAccount] = []
    private var activeId: UUID?
    /// Rows a new sign-in of the same Google account replaced, each with the row that replaced it
    /// (by `uuidString`), so a profile linked to an old row follows to the new one (`current(for:)`).
    private var replaced: [String: UUID] = [:]
    /// The Keychain item couldn't be read (still locked after a reboot). The empty list in memory
    /// is not the stored one: nothing is written until it has been read (`reloadIfLocked`).
    private var locked = false
    private var observers: [NSObjectProtocol] = []

    static let didChange = Notification.Name("KodaAccountDidChange")

    /// `storage` is the Keychain except in tests.
    init(storage: any AccountStorage, retriesWhenUnlocked: Bool = true) {
        self.storage = storage
        load()
        guard retriesWhenUnlocked else { return }
        // Launched before the first unlock (CarPlay, a background download): read it once it opens.
        // Posted on the main thread; this class is thread-safe, so it runs right there.
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.reloadIfLocked()
            })
        }
    }

    private struct Stored: Codable {
        var accounts: [YouTubeAccount]
        var activeId: UUID?
        var replaced: [String: UUID]?
    }

    /// Reads the stored list into memory. False while the Keychain is locked: memory is left alone,
    /// and `locked` keeps every save from replacing what is stored.
    @discardableResult
    private func load() -> Bool {
        let read = storage.read()
        let stored: Stored?
        switch read {
        case .locked:
            lock.withLock { locked = true }
            return false
        case .missing:
            stored = nil
        case .found(let data):
            stored = try? JSONDecoder().decode(Stored.self, from: data)
        }
        lock.withLock {
            accounts = stored?.accounts ?? []
            activeId = stored?.activeId
            replaced = stored?.replaced ?? [:]
            locked = false
        }
        return true
    }

    /// Reads the list again if the Keychain was locked when it was last tried. True once it has
    /// been read (now or before).
    @discardableResult
    func reloadIfLocked() -> Bool {
        let outcome: Bool? = persistLock.withLock {
            guard lock.withLock({ locked }) else { return nil }
            return load()
        }
        if outcome == true {
            // Signed out until now (nothing could be read): the anonymous visitor token isn't this account's.
            UserDefaults.standard.removeObject(forKey: "visitorData")
            UserDefaults.standard.removeObject(forKey: "visitorDataAt")
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
        return outcome != false
    }

    // MARK: Reading

    var all: [YouTubeAccount] { lock.withLock { accounts } }
    var active: YouTubeAccount? { lock.withLock { accounts.first { $0.id == activeId } } }
    var isSignedIn: Bool { active != nil }
    /// False while the stored accounts couldn't be read yet: "no account" then means "not known",
    /// and a profile's link to its account must be left as it is.
    var isLoaded: Bool { lock.withLock { !locked } }

    /// The account to use for one a profile is linked to: `id` while it is signed in; the row that
    /// replaced it when the same Google account signed in again; otherwise nil (signed out).
    func current(for id: UUID?) -> UUID? {
        guard let id else { return nil }
        return lock.withLock {
            if accounts.contains(where: { $0.id == id }) { return id }
            guard let next = replaced[id.uuidString], accounts.contains(where: { $0.id == next }) else { return nil }
            return next
        }
    }

    // MARK: Changing

    /// Saves a session captured at sign-in. The same Google account signed in again replaces its
    /// old row (matched by SID-independent identity once YouTube has told us the datasyncId).
    @discardableResult
    func signIn(cookies: String) -> YouTubeAccount {
        reloadIfLocked()
        let account = YouTubeAccount(cookies: Self.normalize(cookies))
        lock.withLock {
            accounts.append(account)
            activeId = account.id
        }
        persist(changedIdentity: true)
        return account
    }

    func switchTo(_ id: UUID?) {
        reloadIfLocked()
        lock.withLock { activeId = id }
        persist(changedIdentity: true)
    }

    /// Removes the account. If it was the active one, nothing takes its place: each profile signs in
    /// as its own account, and moving on to another row signed this profile in as someone else's
    /// (another profile's account). The listener picks the next account themselves.
    func signOut(_ id: UUID) {
        reloadIfLocked()
        lock.withLock {
            accounts.removeAll { $0.id == id }
            if activeId == id { activeId = nil }
            replaced = replaced.filter { $0.value != id }
        }
        persist(changedIdentity: true)
    }

    func updateProfile(_ id: UUID, name: String?, handle: String?, avatar: String?, datasyncId: String?) {
        lock.withLock {
            guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
            if let name { accounts[i].name = name }
            if let handle { accounts[i].handle = handle }
            if let avatar { accounts[i].avatar = avatar }
            accounts[i].expired = false
            if let datasyncId {
                accounts[i].datasyncId = datasyncId
                // Signing back into an account already in the list: keep the newer session only.
                // (`i` is stale after this.) The active one may be the row that goes: this one takes its place.
                let removed = Set(accounts.filter { $0.id != id && $0.datasyncId == datasyncId }.map(\.id))
                accounts.removeAll { removed.contains($0.id) }
                if let active = activeId, removed.contains(active) { activeId = id }
                if !removed.isEmpty {
                    // A profile linked to a row that went is linked to this one now (`current(for:)`),
                    // not left signed out; so is one linked to a row those had replaced before.
                    replaced = replaced.mapValues { removed.contains($0) ? id : $0 }
                    for old in removed { replaced[old.uuidString] = id }
                }
            }
        }
        persist(changedIdentity: false)
    }

    func markExpired(_ id: UUID) {
        lock.withLock {
            guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
            accounts[i].expired = true
        }
        persist(changedIdentity: false)
    }

    /// Google re-issues the `*PSIDTS` pair every few hours; a session that keeps replaying the
    /// login-time values is eventually answered as signed out. Fold fresh values back in.
    /// A rotation is not a new login, so the account keeps its identity.
    func mergeRotated(_ id: UUID, from response: HTTPURLResponse, url: URL) {
        guard let fields = response.allHeaderFields as? [String: String],
              let key = fields.keys.first(where: { $0.caseInsensitiveCompare("Set-Cookie") == .orderedSame }),
              let value = fields[key] else { return }
        // HTTPCookie looks the key up case-sensitively: pass it the canonical spelling.
        let fresh = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": value], for: url)
        guard !fresh.isEmpty else { return }
        var changed = false
        lock.withLock {
            guard let i = accounts.firstIndex(where: { $0.id == id }) else { return }
            let merged = Self.merge(accounts[i].cookies, updates: fresh.map { ($0.name, $0.value) })
            if merged != accounts[i].cookies { accounts[i].cookies = merged; changed = true }
        }
        if changed { persist(changedIdentity: false) }
    }

    private func persist(changedIdentity: Bool) {
        persistLock.withLock {
            // Never read (locked): the list in memory isn't the stored one, and writing it would
            // replace every account with it.
            let snapshot: Stored? = lock.withLock {
                locked ? nil : Stored(accounts: accounts, activeId: activeId, replaced: replaced.isEmpty ? nil : replaced)
            }
            if let snapshot, let data = try? JSONEncoder().encode(snapshot) { storage.write(data) }
        }
        if changedIdentity {
            // The visitor token is the anti-bot identity: never replay one account's under another.
            UserDefaults.standard.removeObject(forKey: "visitorData")
            UserDefaults.standard.removeObject(forKey: "visitorDataAt")
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    // MARK: Cookies and signing

    static let refreshable: Set<String> = [
        "SID", "HSID", "SSID", "APISID", "SAPISID", "LOGIN_INFO", "SIDCC",
        "__Secure-1PSID", "__Secure-3PSID", "__Secure-1PAPISID", "__Secure-3PAPISID",
        "__Secure-1PSIDTS", "__Secure-3PSIDTS", "__Secure-1PSIDCC", "__Secure-3PSIDCC",
    ]

    static func value(_ name: String, in cookies: String) -> String? {
        for part in cookies.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if pair.count == 2, pair[0] == name, !pair[1].isEmpty { return String(pair[1]) }
        }
        return nil
    }

    static func sapisid(_ cookies: String) -> String? {
        value("SAPISID", in: cookies) ?? value("__Secure-3PAPISID", in: cookies)
    }

    /// The bar the Android sign-in applies: a SAPISID to sign with and the SID session itself.
    static func missingRequired(_ cookies: String) -> [String] {
        var missing: [String] = []
        if sapisid(cookies) == nil { missing.append("SAPISID") }
        if value("SID", in: cookies) == nil { missing.append("SID") }
        return missing
    }

    static func merge(_ existing: String, updates: [(String, String)]) -> String {
        var order: [String] = []
        var values: [String: String] = [:]
        for part in existing.split(separator: ";") {
            let pair = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1).map(String.init)
            guard let name = pair.first, !name.isEmpty else { continue }
            if values[name] == nil { order.append(name) }
            values[name] = pair.count > 1 ? pair[1] : ""
        }
        for (name, value) in updates where !value.isEmpty && (refreshable.contains(name) || values[name] != nil) {
            if values[name] == nil { order.append(name) }
            values[name] = value
        }
        return order.map { "\($0)=\(values[$0] ?? "")" }.joined(separator: "; ")
    }

    /// Tidies a hand-pasted cookie header (DevTools copy, wrapped lines, quotes).
    static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        for prefix in ["Cookie:", "cookie:"] where s.hasPrefix(prefix) { s = String(s.dropFirst(prefix.count)) }
        s = s.replacingOccurrences(of: #"\s*[\r\n]+\s*"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "; ").union(.whitespaces))
    }

    /// `SAPISIDHASH <ts>_<sha1("<ts> <SAPISID> <origin>")>` - per origin.
    static func authorization(_ cookies: String, origin: String) -> String? {
        guard let sapisid = sapisid(cookies) else { return nil }
        let ts = Int(Date().timeIntervalSince1970)
        let digest = Insecure.SHA1.hash(data: Data("\(ts) \(sapisid) \(origin)".utf8))
        return "SAPISIDHASH \(ts)_" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Adds the account's headers to a request for `origin`. Returns the account it signed for,
    /// so a response can be applied to that account and not to whichever is active by then.
    func authenticate(_ request: inout URLRequest, origin: String) -> YouTubeAccount? {
        let chosen = Self.signingAccount.flatMap { id in lock.withLock { accounts.first { $0.id == id } } } ?? active
        guard let account = chosen, let auth = Self.authorization(account.cookies, origin: origin) else { return nil }
        request.setValue(account.cookies, forHTTPHeaderField: "Cookie")
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("0", forHTTPHeaderField: "X-Goog-AuthUser")
        request.setValue(origin, forHTTPHeaderField: "X-Origin")
        return account
    }
}

/// Minimal Keychain storage: generic-password items, this device only, never in backups.
/// With no arguments it reads and writes the YouTube session list, as before.
nonisolated enum Keychain {
    private static func query(service: String, account: String) -> [String: Any] { [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
    ] }

    static func read(service: String = "com.koda.ios.youtube-session", account: String = "accounts") -> Data? {
        if case .found(let data) = readResult(service: service, account: account) { return data }
        return nil
    }

    /// Tells "nothing stored" apart from "can't be read now": before the first unlock after a reboot
    /// the item is there but answers `errSecInteractionNotAllowed`, and taking that for no item lost
    /// every account at the next save.
    static func readResult(service: String = "com.koda.ios.youtube-session", account: String = "accounts") -> StoredRead {
        var q = query(service: service, account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        switch SecItemCopyMatching(q as CFDictionary, &out) {
        case errSecSuccess: return (out as? Data).map(StoredRead.found) ?? .missing
        case errSecItemNotFound: return .missing
        default: return .locked
        }
    }

    static func write(_ data: Data, service: String = "com.koda.ios.youtube-session", account: String = "accounts") {
        let query = query(service: service, account: account)
        let attrs: [String: Any] = [kSecValueData as String: data,
                                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query.merging(attrs) { $1 } as CFDictionary, nil)
        }
    }

    static func delete(service: String, account: String) {
        SecItemDelete(query(service: service, account: account) as CFDictionary)
    }
}
