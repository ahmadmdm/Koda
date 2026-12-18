import Foundation
import Observation
import UIKit
import os

/// Asks the install server (tools/ota-installer, `GET /api/latest`) whether a newer Ad Hoc build is
/// published, and exposes it as `available`. The banner on both Home screens and the Settings row read it.
///
/// Only runs for Ad Hoc builds from the install server: never in the simulator, in Debug builds, or
/// when the embedded provisioning profile is missing or a development/enterprise one.
/// Checks at launch and whenever the app becomes active, at most once every 6 hours (plus "check now").
/// Failures are ignored silently.
///
/// The server only hands out download links to callers that prove they are this app: when it re-signs a
/// build it writes its app key into the bundle as `OTAKey.txt` (sealed by the signature), and the check
/// sends it as `X-OTA-Key`. Without a key (older builds, Xcode builds) the request is the plain one; the
/// server then answers with links only during its transition period, otherwise without them (decodes to nil).
@Observable
@MainActor
final class UpdateChecker {
    static let shared = UpdateChecker()

    nonisolated static let endpoint = URL(string: "https://tube.clo0.net/api/latest")!
    nonisolated static let interval: TimeInterval = 6 * 3600
    /// The header that carries the app key to `/api/latest`.
    nonisolated static let keyHeader = "X-OTA-Key"
    /// The install server's app key from this build's bundle, if it has one (read once).
    nonisolated static let appKey: String? = bundledKey()

    /// What `/api/latest` returns.
    nonisolated struct Update: Codable, Equatable, Sendable {
        var version: String
        var build: String
        var manifestURL: String
        var itmsURL: String
        var publishedAt: String?
        var notes: String?
        var lumenManifest: String? = nil

        enum CodingKeys: String, CodingKey {
            case lumenManifest = "lumen_manifest"
            case version, build, notes
            case manifestURL = "manifest_url"
            case itmsURL = "itms_url"
            case publishedAt = "published_at"
        }

        init(version: String, build: String, manifestURL: String, itmsURL: String,
             publishedAt: String? = nil, notes: String? = nil) {
            self.version = version
            self.build = build
            self.manifestURL = manifestURL
            self.itmsURL = itmsURL
            self.publishedAt = publishedAt
            self.notes = notes
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            version = try c.decode(String.self, forKey: .version)
            // `build` is a string on the server; accept a number too.
            if let s = try? c.decode(String.self, forKey: .build) {
                build = s
            } else {
                build = String(try c.decode(Int.self, forKey: .build))
            }
            manifestURL = try c.decode(String.self, forKey: .manifestURL)
            itmsURL = try c.decode(String.self, forKey: .itmsURL)
            publishedAt = try c.decodeIfPresent(String.self, forKey: .publishedAt)
            lumenManifest = try c.decodeIfPresent(String.self, forKey: .lumenManifest)
            notes = try c.decodeIfPresent(String.self, forKey: .notes)
        }

        var installURL: URL? { URL(string: itmsURL) }
    }

    typealias Fetcher = @Sendable () async -> Update?

    /// A newer build than the one running, if the server has one.
    private(set) var available: Update?
    private(set) var checking = false
    private(set) var lastCheck: Date?
    /// The build whose banner the user closed; a newer build shows the banner again.
    private(set) var dismissedBuild: String?

    let isEnabled: Bool
    let currentVersion: String
    let currentBuild: String

    private let defaults: UserDefaults
    private let now: () -> Date
    private let fetch: Fetcher
    private var observer: (any NSObjectProtocol)?
    nonisolated private static let log = Logger(subsystem: "com.koda.ios", category: "UpdateChecker")

    private enum Key {
        static let lastCheck = "update.lastCheck"
        static let last = "update.lastResult"
        static let dismissed = "update.dismissedBuild"
    }

    init(enabled: Bool = UpdateChecker.isAdHocInstall(),
         currentVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
         currentBuild: String = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "",
         defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         fetch: @escaping Fetcher = { await UpdateChecker.fetchLatest() },
         observeActivation: Bool = true) {
        self.isEnabled = enabled
        self.currentVersion = currentVersion
        self.currentBuild = currentBuild
        self.defaults = defaults
        self.now = now
        self.fetch = fetch
        lastCheck = defaults.object(forKey: Key.lastCheck) as? Date
        dismissedBuild = defaults.string(forKey: Key.dismissed)
        // The last answer survives relaunches (the throttle may skip the first check after launch);
        // it is checked again against the running build, so an installed update disappears.
        if enabled, let data = defaults.data(forKey: Key.last),
           let saved = try? JSONDecoder().decode(Update.self, from: data),
           Self.isNewer(serverVersion: saved.version, serverBuild: saved.build,
                        currentVersion: currentVersion, currentBuild: currentBuild) {
            available = saved
        }
        guard enabled, observeActivation else { return }
        observer = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.checkIfNeeded() }
        }
        checkIfNeeded()  // launch
    }

    /// Whether the Home banner should show.
    var showsBanner: Bool {
        guard let available else { return false }
        return available.build != dismissedBuild
    }

    /// Launch / becoming active: checks unless the last check was less than 6 hours ago.
    @discardableResult
    func checkIfNeeded() -> Task<Void, Never>? {
        guard isEnabled, !checking, Self.shouldCheck(lastCheck: lastCheck, now: now()) else { return nil }
        return Task { await check() }
    }

    /// "Check now" in Settings: ignores the throttle.
    @discardableResult
    func checkNow() -> Task<Void, Never>? {
        guard isEnabled, !checking else { return nil }
        return Task { await check() }
    }

    func check() async {
        guard isEnabled, !checking else { return }
        checking = true
        defer { checking = false }
        let result = await fetch()
        let stamp = now()
        lastCheck = stamp
        defaults.set(stamp, forKey: Key.lastCheck)
        guard var result else { return }  // network or server trouble: keep what we had, say nothing
        result.lumenManifest = nil // Companion downloads always use a fresh, short-lived URL.
        if Self.isNewer(serverVersion: result.version, serverBuild: result.build,
                        currentVersion: currentVersion, currentBuild: currentBuild) {
            available = result
            defaults.set(try? JSONEncoder().encode(result), forKey: Key.last)
        } else {
            available = nil
            defaults.removeObject(forKey: Key.last)
        }
    }

    /// Hides the banner for this build until a newer one is published.
    func dismiss() {
        guard let available else { return }
        dismissedBuild = available.build
        defaults.set(available.build, forKey: Key.dismissed)
    }

    /// Opens the itms-services link; iOS asks the user to confirm the install itself.
    func install() {
        guard let url = available?.installURL else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - Rules (tested)

    /// Builds compared as integers; if either is not a number, the version, then the build, as strings
    /// (numeric-aware, so "5.10" > "5.9").
    nonisolated static func isNewer(serverVersion: String, serverBuild: String,
                                    currentVersion: String, currentBuild: String) -> Bool {
        let sb = serverBuild.trimmingCharacters(in: .whitespaces)
        let cb = currentBuild.trimmingCharacters(in: .whitespaces)
        if let s = Int(sb), let c = Int(cb) { return s > c }
        switch serverVersion.compare(currentVersion, options: .numeric) {
        case .orderedDescending: return true
        case .orderedAscending: return false
        case .orderedSame: return sb.compare(cb, options: .numeric) == .orderedDescending
        }
    }

    nonisolated static func shouldCheck(lastCheck: Date?, now: Date, interval: TimeInterval = UpdateChecker.interval) -> Bool {
        guard let lastCheck else { return true }
        // A clock moved backwards counts as "due".
        return now.timeIntervalSince(lastCheck) >= interval || now < lastCheck
    }

    nonisolated static func decode(_ data: Data) -> Update? {
        try? JSONDecoder().decode(Update.self, from: data)
    }

    // MARK: - App key

    /// `OTAKey.txt` in `bundle`, written there by the install server when it signs a build; nil when the
    /// file is missing or does not look like a key.
    nonisolated static func bundledKey(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: "OTAKey", withExtension: "txt"),
              let data = try? Data(contentsOf: url) else { return nil }
        return parseKey(data)
    }

    /// The server writes URL-safe base64 (letters, digits, `-`, `_`); surrounding whitespace is ignored.
    nonisolated static func parseKey(_ data: Data) -> String? {
        guard data.count <= 1024, let text = String(data: data, encoding: .utf8) else { return nil }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        guard (16...256).contains(key.utf8.count), key.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return key
    }

    // MARK: - Network

    /// The `/api/latest` request, with the app key when there is one.
    nonisolated static func latestRequest(key: String?) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let key, !key.isEmpty {
            request.setValue(key, forHTTPHeaderField: keyHeader)
        }
        return request
    }

    nonisolated static func fetchLatest(key: String? = appKey,
                                        configuration: URLSessionConfiguration = .ephemeral) async -> Update? {
        let request = latestRequest(key: key)
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            return decode(data)
        } catch {
            log.debug("update check failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - Is this an install-server build?

    nonisolated static func isAdHocInstall() -> Bool {
        #if DEBUG
        return false
        #elseif targetEnvironment(simulator)
        return false
        #else
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else { return false }
        return isAdHocProfile(data)
        #endif
    }

    /// An Ad Hoc profile lists devices and does not allow debugging. Development profiles
    /// (get-task-allow) and ProvisionsAllDevices (enterprise) profiles are not ours.
    nonisolated static func isAdHocProfile(_ data: Data) -> Bool {
        // The .mobileprovision is a CMS envelope around an XML plist; cut the plist out of it.
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any]
        else { return false }
        if plist["ProvisionsAllDevices"] as? Bool == true { return false }
        let entitlements = plist["Entitlements"] as? [String: Any] ?? [:]
        if entitlements["get-task-allow"] as? Bool == true { return false }
        return !((plist["ProvisionedDevices"] as? [String]) ?? []).isEmpty
    }
}
