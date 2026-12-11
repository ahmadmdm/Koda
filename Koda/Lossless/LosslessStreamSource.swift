import os
import Foundation
import Network

/// The lossless step of the player's stream resolution (port of upstream
/// `LosslessStreamSource.kt`): a song kept whole on this device first, then the listener's servers
/// in the order they ranked them (`LosslessServerChain`), all before YouTube is asked.
///
/// It only ever adds a better source and never takes one away. Whatever goes wrong - streaming
/// off, mobile data with "Only on Wi-Fi", every server slow, refusing, or without the song, a
/// manifest that can't be read - the answer is nil and the player carries on to YouTube exactly as
/// before. What a server said is remembered per server: a song one server lacks is not asked of it
/// again for a while, a server that refused is left alone for minutes, one that could not be reached
/// for a couple. Everything learnt belongs to the servers and secrets it was learnt under
/// (`LosslessConfig.fingerprint`) and is forgotten when they change.
nonisolated final class LosslessStreamSource: @unchecked Sendable {
    static let shared = LosslessStreamSource()

    /// Search, stream address and a look at what it points to; well under the player's patience.
    static let budget: Duration = .seconds(7)
    /// One server's turn when others follow it in order.
    static let perServer: Duration = .milliseconds(4500)
    static let notFoundRest: TimeInterval = 30 * 60
    static let failureRest: TimeInterval = 10 * 60
    static let serverRest: TimeInterval = 5 * 60
    static let unreachableRest: TimeInterval = 2 * 60
    /// How long a resolved address is replayed from memory.
    static let urlTTL: TimeInterval = 20 * 60

    private let settings: LosslessSettings
    private let lock = NSLock()
    private var fingerprint: String?
    /// "server id|song id" -> until when that server is not asked about that song.
    private var restUntil: [String: Date] = [:]
    /// Server id -> until when the whole server is left alone.
    private var serverRestUntil: [String: Date] = [:]
    private var resolved: [String: (url: URL, expires: Date)] = [:]
    private var origins: [String: LosslessOriginInfo] = [:]
    private let monitor = NWPathMonitor()
    private var expensivePath = false

    init(settings: LosslessSettings = .shared) {
        self.settings = settings
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            lock.withLock { self.expensivePath = path.isExpensive || path.isConstrained }
        }
        monitor.start(queue: DispatchQueue(label: "com.koda.lossless-path"))
    }

    /// A fresh read, with what was learnt under other servers or secrets forgotten.
    private func config() -> LosslessConfig {
        let config = settings.read()
        let current = config.fingerprint
        lock.withLock {
            if current != fingerprint {
                fingerprint = current
                restUntil.removeAll()
                serverRestUntil.removeAll()
                resolved.removeAll()
            }
        }
        return config
    }

    /// Where the last lossless resolution of `songId` came from; nil when it played from YouTube.
    func origin(for songId: String) -> LosslessOriginInfo? { lock.withLock { origins[songId] } }

    private func record(_ songId: String, _ info: LosslessOriginInfo?) {
        lock.withLock {
            if origins.count > 256 { origins.removeAll() }
            origins[songId] = info
        }
    }

    /// The lossless URL to play `song` from, or nil to let YouTube have it.
    func url(for song: Song) async -> URL? {
        guard !song.isLocal else { return nil }
        let config = config()
        guard config.streamsLossless else { record(song.id, nil); return nil }
        let quality = config.streamingQuality

        // Kept whole on this device: no server, no network, mobile data or not.
        if config.cacheEnabled, let kept = LosslessKeptCache.shared.file(for: song.id, quality: quality) {
            let earlier = origin(for: song.id)
            record(song.id, LosslessOriginInfo(origin: .kept, serverId: earlier?.serverId, serverName: earlier?.serverName))
            return kept
        }
        if let known = lock.withLock({ resolved[song.id] }), known.expires > .now { return known.url }

        let servers = candidates(config, songId: song.id)
        guard !servers.isEmpty, !song.title.isEmpty else { record(song.id, nil); return nil }
        let chain = LosslessServerChain.forSong(
            config: config, title: song.title, artist: song.artist, durationMs: (song.duration ?? 0) * 1000, quality: quality,
            servers: servers, onAttempt: { [weak self] server, attempt in self?.learn(server, songId: song.id, attempt) }
        )
        guard let hit = await chain.resolve(budget: Self.budget, perServer: servers.count > 1 ? Self.perServer : nil),
              let source = hit.source else {
            record(song.id, nil)
            return nil
        }
        let url: URL
        switch source {
        case .file(let file):
            url = file
        case .dash(let manifestURL, let manifest):
            do {
                let playlist = try DashManifest.parse(manifest, manifestURL: manifestURL).hlsPlaylist()
                url = try await LosslessPlaylistServer.shared.publish(playlist, key: "\(quality.rawValue)-\(song.id)")
            } catch {
                losslessLog.error("manifest for \(song.id, privacy: .public) unusable: \(error.localizedDescription, privacy: .public)")
                rest(hit.server.id, song.id, Self.failureRest)
                record(song.id, nil)
                return nil
            }
        }
        losslessLog.info("lossless \(song.id, privacy: .public) from \(hit.server.displayName, privacy: .private)")
        lock.withLock {
            if resolved.count > 64 { resolved = resolved.filter { $0.value.expires > .now } }
            resolved[song.id] = (url, Date().addingTimeInterval(Self.urlTTL))
        }
        record(song.id, LosslessOriginInfo(origin: .server, serverId: hit.server.id, serverName: hit.server.displayName))
        if config.cacheEnabled {
            LosslessKeptCache.shared.keep(song.id, quality: quality, source: source, limit: config.cacheSize.bytes)
        }
        return url
    }

    /// The active servers, in rank, that may be asked about `songId` now.
    private func candidates(_ config: LosslessConfig, songId: String) -> [LosslessServer] {
        let now = Date()
        return lock.withLock {
            if config.streamingUnmeteredOnly, expensivePath { return [] }
            return config.activeServers.filter { server in
                (serverRestUntil[server.id] ?? .distantPast) <= now && (restUntil["\(server.id)|\(songId)"] ?? .distantPast) <= now
            }
        }
    }

    /// What one server's answer means for the next songs.
    private func learn(_ server: LosslessServer, songId: String, _ attempt: LosslessAttempt) {
        switch attempt {
        case .found: break
        case .missing: rest(server.id, songId, Self.notFoundRest)
        case .refused:
            // A wrong address or secret fails every song the same way.
            losslessLog.warning("lossless server refused access; pausing it")
            restServer(server.id, Self.serverRest)
        case .unreachable:
            restServer(server.id, Self.unreachableRest)
            rest(server.id, songId, Self.failureRest)
        case .timedOut, .failed: rest(server.id, songId, Self.failureRest)
        }
    }

    /// The lossless stream for `songId` failed to play: the server it came from is not asked about
    /// it for a while (a kept copy is dropped), so the next resolution tries the next server, then
    /// YouTube.
    func playbackFailed(_ songId: String) {
        guard let info = origin(for: songId) else { return }
        lock.withLock { resolved[songId] = nil }
        if info.origin == .kept {
            for quality in LosslessQuality.allCases {
                if let file = LosslessKeptCache.shared.file(for: songId, quality: quality) { try? FileManager.default.removeItem(at: file) }
            }
        }
        if let serverId = info.serverId {
            rest(serverId, songId, Self.failureRest)
        } else {
            for server in settings.read().activeServers { rest(server.id, songId, Self.failureRest) }
        }
        record(songId, nil)
    }

    private func rest(_ serverId: String, _ songId: String, _ seconds: TimeInterval) {
        lock.withLock {
            restUntil["\(serverId)|\(songId)"] = Date().addingTimeInterval(seconds)
            if restUntil.count > 512 { restUntil = restUntil.filter { $0.value > .now } }
        }
    }

    private func restServer(_ serverId: String, _ seconds: TimeInterval) {
        lock.withLock { serverRestUntil[serverId] = Date().addingTimeInterval(seconds) }
    }

    func clear() {
        lock.withLock {
            restUntil.removeAll()
            serverRestUntil.removeAll()
            resolved.removeAll()
        }
    }
}
