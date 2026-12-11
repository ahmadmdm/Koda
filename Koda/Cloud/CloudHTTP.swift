import Foundation
import Security

/// The server's HTTP API: protobuf bodies the client made, sent as they are (koda-cloud
/// `docs/protocol.md`). No cookies and no cache: every request carries its own token. Tokens and
/// bodies never reach a log.
nonisolated struct CloudHTTP: Sendable {
    let origin: String

    /// A request the server refused, or one that got no answer (`status` 0).
    struct Failure: Error, Sendable {
        var status: Int
        var code: String
        var limit: String?
        var retryAfterMs: Int64?

        var friendly: String {
            switch code {
            case "": String(localized: "Couldn't reach the Koda Cloud server. Check your connection and the server address.")
            case "session_expired": String(localized: "This device's Koda Cloud session ended. It signs in again by itself.")
            case "device_removed": String(localized: "This device was removed from your Koda Cloud account.")
            case "not_found": String(localized: "That code isn't valid any more. Start again with a new one.")
            case "registration_closed": String(localized: "This server isn't taking new accounts.")
            case "rate_limited": String(localized: "Too many tries. Wait a minute and try again.")
            case "limit_reached":
                switch limit {
                case "devices": String(localized: "Your Koda Cloud plan's device limit is reached. Remove a device you no longer use.")
                case "sync_bytes": String(localized: "Your Koda Cloud storage is full, so changes wait on this device until there's room.")
                default: String(localized: "This account has reached its limit on this server.")
                }
            case "maintenance": String(localized: "The server is down for maintenance. Try again later.")
            default: String(localized: "The server refused the request (\(code)).")
            }
        }
    }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Long enough for the pairing mailbox's 20 s wait.
        c.timeoutIntervalForRequest = 40
        return URLSession(configuration: c)
    }()

    func send(_ method: String, _ path: String, body: Data? = nil, token: String? = nil) async throws -> Data {
        guard let url = URL(string: origin + path) else { throw Failure(status: 0, code: "") }
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.setValue("application/x-protobuf", forHTTPHeaderField: "Accept")
        if let token { r.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if method != "GET" {
            r.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
            r.httpBody = body ?? Data()
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await Self.session.data(for: r) }
        catch { throw Failure(status: 0, code: "") }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = (o?["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "http_\(status)"
            throw Failure(status: status, code: code, limit: (o?["limit"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                          retryAfterMs: (o?["retry_after_ms"] as? NSNumber)?.int64Value)
        }
        return data
    }

    /// `GET /v1/status`, the one answer that is JSON: the collections the server keeps.
    func status() async throws -> (collections: Set<String>, registration: String?) {
        let data = try await send("GET", "/v1/status")
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let list = (o?["collections"] as? [String] ?? []).filter { !$0.isEmpty }
        return (Set(list), (o?["features"] as? [String: Any])?["registration"] as? String)
    }
}

/// Where each profile's Koda Cloud lives: its keys in the Keychain (this device only, never in a
/// backup), the rest in `Application Support/cloud/<profile id>/`, excluded from backups. A
/// restored device joins the account again rather than taking another device's identity.
nonisolated enum CloudStore {
    private static let service = "com.koda.cloud.keys"

    static func directory(_ profile: UUID) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        var dir = base.appendingPathComponent("cloud", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        dir = dir.appendingPathComponent(profile.uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func read(_ profile: UUID, _ name: String) -> Data? { try? Data(contentsOf: directory(profile).appendingPathComponent(name)) }

    static func write(_ profile: UUID, _ name: String, _ data: Data) {
        try? data.write(to: directory(profile).appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func wipe(_ profile: UUID) {
        try? FileManager.default.removeItem(at: directory(profile))
        deleteKeys(profile)
    }

    static func readKeys(_ profile: UUID) -> CloudAccount.Keys? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: profile.uuidString, kSecReturnData as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(CloudAccount.Keys.self, from: d)
    }

    @discardableResult
    static func writeKeys(_ profile: UUID, _ keys: CloudAccount.Keys) -> Bool {
        guard let d = try? JSONEncoder().encode(keys) else { return false }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: profile.uuidString]
        let attrs: [String: Any] = [kSecValueData as String: d, kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                                    kSecAttrSynchronizable as String: false]
        if SecItemUpdate(q as CFDictionary, attrs as CFDictionary) == errSecSuccess { return true }
        return SecItemAdd(q.merging(attrs) { $1 } as CFDictionary, nil) == errSecSuccess
    }

    static func deleteKeys(_ profile: UUID) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: profile.uuidString]
        SecItemDelete(q as CFDictionary)
    }
}
