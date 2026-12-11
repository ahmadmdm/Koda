import Foundation

/// Where the server list (addresses carrying tokens, signing secrets) is kept.
nonisolated protocol LosslessSecretStore: Sendable {
    func read() -> Data?
    func write(_ data: Data?)
}

/// The Keychain: this device only, after first unlock, never in a backup.
nonisolated struct KeychainLosslessStore: LosslessSecretStore {
    static let service = "com.koda.ios.lossless"
    static let account = "servers"

    func read() -> Data? { Keychain.read(service: Self.service, account: Self.account) }

    func write(_ data: Data?) {
        if let data { Keychain.write(data, service: Self.service, account: Self.account) }
        else { Keychain.delete(service: Self.service, account: Self.account) }
    }
}

/// For tests, and for a process where the Keychain can't be used.
nonisolated final class MemoryLosslessStore: LosslessSecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: Data?
    init(_ data: Data? = nil) { self.data = data }
    func read() -> Data? { lock.withLock { data } }
    func write(_ data: Data?) { lock.withLock { self.data = data } }
}

/// The lossless settings (port of upstream `LosslessSettings.kt`).
///
/// The server list - addresses with their tokens, names, secrets - is one Keychain item; the
/// switches are plain `UserDefaults` under `lossless.*`. Every read is a fresh snapshot (the
/// server list is held in memory after the first Keychain read and replaced on every write), so
/// a switch flipped in Settings applies to the next song.
nonisolated final class LosslessSettings: @unchecked Sendable {
    static let shared = LosslessSettings(secrets: KeychainLosslessStore(), defaults: .standard)

    /// Posted after every write, for screens that show the configuration.
    static let didChange = Notification.Name("LosslessSettingsDidChange")

    private enum Key {
        static let lookupOrder = "lossless.lookupOrder"
        static let streaming = "lossless.streaming"
        static let unmetered = "lossless.streamingUnmeteredOnly"
        static let streamingQuality = "lossless.streamingQuality"
        static let downloads = "lossless.downloads"
        static let downloadQuality = "lossless.downloadQuality"
        static let downloadFallback = "lossless.downloadFallback"
        static let cacheEnabled = "lossless.cacheEnabled"
        static let cacheSize = "lossless.cacheSize"
        static let all = [lookupOrder, streaming, unmetered, streamingQuality, downloads, downloadQuality,
                          downloadFallback, cacheEnabled, cacheSize]
    }

    private let secrets: LosslessSecretStore
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var servers: [LosslessServer]?

    init(secrets: LosslessSecretStore, defaults: UserDefaults) {
        self.secrets = secrets
        self.defaults = defaults
    }

    func read() -> LosslessConfig {
        let list = lock.withLock {
            if let servers { return servers }
            let loaded = LosslessServer.list(from: secrets.read())
            servers = loaded
            return loaded
        }
        let d = defaults
        return LosslessConfig(
            servers: list,
            lookupOrder: .from(d.string(forKey: Key.lookupOrder)),
            streaming: d.bool(forKey: Key.streaming),
            streamingUnmeteredOnly: d.object(forKey: Key.unmetered) as? Bool ?? true,
            streamingQuality: .from(d.string(forKey: Key.streamingQuality)),
            downloads: d.bool(forKey: Key.downloads),
            downloadQuality: .from(d.string(forKey: Key.downloadQuality)),
            downloadFallback: d.object(forKey: Key.downloadFallback) as? Bool ?? true,
            cacheEnabled: d.object(forKey: Key.cacheEnabled) as? Bool ?? true,
            cacheSize: .from(d.string(forKey: Key.cacheSize))
        )
    }

    func write(_ config: LosslessConfig) {
        let list = Array(config.servers.prefix(LosslessServer.maxServers))
        lock.withLock {
            servers = list
            secrets.write(list.isEmpty ? nil : LosslessServer.data(for: list))
        }
        let d = defaults
        d.set(config.lookupOrder.rawValue, forKey: Key.lookupOrder)
        d.set(config.streaming, forKey: Key.streaming)
        d.set(config.streamingUnmeteredOnly, forKey: Key.unmetered)
        d.set(config.streamingQuality.rawValue, forKey: Key.streamingQuality)
        d.set(config.downloads, forKey: Key.downloads)
        d.set(config.downloadQuality.rawValue, forKey: Key.downloadQuality)
        d.set(config.downloadFallback, forKey: Key.downloadFallback)
        d.set(config.cacheEnabled, forKey: Key.cacheEnabled)
        d.set(config.cacheSize.rawValue, forKey: Key.cacheSize)
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    @discardableResult
    func update(_ transform: (inout LosslessConfig) -> Void) -> LosslessConfig {
        var config = read()
        transform(&config)
        write(config)
        return config
    }

    /// Forget every server and turn everything that needed one off.
    func forget() {
        lock.withLock {
            servers = []
            secrets.write(nil)
        }
        for key in Key.all { defaults.removeObject(forKey: key) }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}
