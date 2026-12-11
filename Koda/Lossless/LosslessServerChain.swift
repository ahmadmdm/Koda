import Foundation

/// A song found and opened on one of the listener's servers.
nonisolated struct LosslessHit: Sendable {
    let server: LosslessServer
    let track: LosslessTrack
    /// Nil for a `find`, which never opens one.
    let source: LosslessSource?
}

/// Asks the listener's servers about one song, in the order they ranked them (port of upstream
/// `LosslessServerChain.kt`).
///
/// `.inOrder` asks the first server and moves on only when it lacks the song or fails. `.allAtOnce`
/// searches every server together and still lets rank decide: the answers are taken top down, so a
/// lower server that answered first waits for a higher one, up to the budget. Either way only the
/// chosen server is asked for a stream address, and if that fails the next one that has the song
/// is tried. Finding and opening are closures, so the walk is tested without a network.
nonisolated struct LosslessServerChain: Sendable {
    typealias Finder = @Sendable (LosslessServer) async throws -> LosslessTrack?
    typealias Opener = @Sendable (LosslessServer, LosslessTrack) async throws -> LosslessSource
    typealias Reporter = @Sendable (LosslessServer, LosslessAttempt) -> Void

    let servers: [LosslessServer]
    let order: LosslessLookupOrder
    let finder: Finder
    let opener: Opener
    var onAttempt: Reporter = { _, _ in }

    /// The first server, by rank, that has the song and hands out an address for it; nil when none
    /// does within `budget`. `perServer` caps one server's turn in order, so a slow first server
    /// leaves the next some time.
    func resolve(budget: Duration? = nil, perServer: Duration? = nil) async -> LosslessHit? {
        await walk(budget: budget, perServer: perServer, open: true)
    }

    /// Which server, by rank, has the song; nothing is opened.
    func find(budget: Duration? = nil, perServer: Duration? = nil) async -> LosslessHit? {
        await walk(budget: budget, perServer: perServer, open: false)
    }

    private func walk(budget: Duration?, perServer: Duration?, open: Bool) async -> LosslessHit? {
        guard !servers.isEmpty else { return nil }
        let deadline = budget.map { ContinuousClock.now + $0 }
        if order == .allAtOnce, servers.count > 1 { return await together(deadline: deadline, open: open) }
        return await inOrder(deadline: deadline, perServer: perServer, open: open)
    }

    private func remaining(_ deadline: ContinuousClock.Instant?) -> Duration? {
        deadline.map { $0 - ContinuousClock.now }
    }

    private func inOrder(deadline: ContinuousClock.Instant?, perServer: Duration?, open: Bool) async -> LosslessHit? {
        for server in servers {
            if Task.isCancelled { return nil }
            let left = remaining(deadline)
            if let left, left <= .zero { break }
            let cap: Duration? = switch (perServer, left) {
            case let (p?, l?): min(p, l)
            case let (p?, nil): p
            case let (nil, l): l
            }
            guard let track = await findOn(server, timeout: cap) else { continue }
            guard open else { return LosslessHit(server: server, track: track, source: nil) }
            guard let source = await openOn(server, track, timeout: remaining(deadline)) else { continue }
            return LosslessHit(server: server, track: track, source: source)
        }
        return nil
    }

    private func together(deadline: ContinuousClock.Instant?, open: Bool) async -> LosslessHit? {
        let searches = servers.map { server in
            Task { await findOn(server, timeout: remaining(deadline)) }
        }
        return await withTaskCancellationHandler {
            for (index, search) in searches.enumerated() {
                guard let track = await search.value else { continue }
                let server = servers[index]
                var hit: LosslessHit?
                if !open {
                    hit = LosslessHit(server: server, track: track, source: nil)
                } else if let source = await openOn(server, track, timeout: remaining(deadline)) {
                    hit = LosslessHit(server: server, track: track, source: source)
                }
                if let hit {
                    // Lower servers are no longer needed; their calls end with them.
                    for later in searches.dropFirst(index + 1) { later.cancel() }
                    return hit
                }
            }
            return nil
        } onCancel: {
            for search in searches { search.cancel() }
        }
    }

    /// The song on `server`, or nil for anything short of a match, reported either way.
    private func findOn(_ server: LosslessServer, timeout: Duration?) async -> LosslessTrack? {
        if let timeout, timeout <= .zero { return nil }
        switch await Self.attempt(timeout: timeout, { try await finder(server) }) {
        case .done(let track):
            report(server, track != nil ? .found : .missing)
            return track
        case .failed(let attempt):
            // A cancelled lower server (its answer no longer needed) is not the server's fault.
            if !Task.isCancelled { report(server, attempt) }
            return nil
        }
    }

    /// The address `server` hands out for `track`; a failure here is reported and moves on.
    private func openOn(_ server: LosslessServer, _ track: LosslessTrack, timeout: Duration?) async -> LosslessSource? {
        if let timeout, timeout <= .zero { return nil }
        switch await Self.attempt(timeout: timeout, { try await opener(server, track) }) {
        case .done(let source): return source
        case .failed(let attempt):
            if !Task.isCancelled { report(server, attempt) }
            return nil
        }
    }

    private func report(_ server: LosslessServer, _ attempt: LosslessAttempt) {
        LosslessServerHealth.shared.record(server.id, attempt)
        onAttempt(server, attempt)
    }

    enum Outcome<T: Sendable>: Sendable {
        case done(T)
        case failed(LosslessAttempt)
    }

    /// `block`'s answer, or `.failed(.timedOut)` past `timeout`, or the failure it threw, classified.
    static func attempt<T: Sendable>(timeout: Duration?, _ block: @escaping @Sendable () async throws -> T) async -> Outcome<T> {
        do {
            guard let timeout else { return .done(try await block()) }
            return try await withThrowingTaskGroup(of: Outcome<T>.self) { group in
                group.addTask { .done(try await block()) }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    return .failed(.timedOut)
                }
                defer { group.cancelAll() }
                return try await group.next() ?? .failed(.timedOut)
            }
        } catch {
            return .failed(classify(error))
        }
    }

    static func classify(_ error: Error) -> LosslessAttempt {
        if let lossless = error as? LosslessError {
            switch lossless {
            case .refused: return .refused
            case .unavailable: return .missing
            default: return .failed
            }
        }
        if error is CancellationError { return .timedOut }
        if let url = error as? URLError {
            switch url.code {
            case .timedOut: return .timedOut
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet, .networkConnectionLost,
                 .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
                 .appTransportSecurityRequiresSecureConnection, .internationalRoamingOff, .dataNotAllowed:
                return .unreachable
            case .cancelled: return .timedOut
            default: return .failed
            }
        }
        return .failed
    }

    /// A chain over `servers` (by default every active one) for one song, on the real network.
    static func forSong(config: LosslessConfig, title: String, artist: String, durationMs: Int, quality: LosslessQuality,
                        servers: [LosslessServer]? = nil, onAttempt: @escaping Reporter = { _, _ in }) -> LosslessServerChain {
        LosslessServerChain(
            servers: servers ?? config.activeServers,
            order: config.lookupOrder,
            finder: { server in
                try await LosslessClient(server: server).find(title: title, artist: artist, durationMs: durationMs, quality: quality)
            },
            opener: { server, track in
                let client = LosslessClient(server: server)
                return try await client.source(try await client.streamURL(trackId: track.id, quality: quality))
            },
            onAttempt: onAttempt
        )
    }
}

/// How each server last answered, for the settings page. Keyed by the server's id, so a rename
/// keeps it. Memory only, bounded by the server list.
nonisolated final class LosslessServerHealth: @unchecked Sendable {
    static let shared = LosslessServerHealth()
    static let didChange = Notification.Name("LosslessServerHealthDidChange")

    struct Report: Sendable, Equatable {
        let attempt: LosslessAttempt
        let at: Date
        /// How long a connection test took; only tests measure.
        let latencyMs: Int?
    }

    private let lock = NSLock()
    private var reports: [String: Report] = [:]

    func record(_ serverId: String, _ attempt: LosslessAttempt, latencyMs: Int? = nil) {
        lock.withLock {
            if reports.count > 64 { reports.removeAll() }
            // A miss says the server is fine; it must not wipe a measured latency.
            let previous = reports[serverId]
            reports[serverId] = Report(attempt: attempt, at: .now, latencyMs: latencyMs ?? (attempt.answered ? previous?.latencyMs : nil))
        }
        Self.announce()
    }

    /// On the main queue: settings screens redraw from it.
    private static func announce() {
        DispatchQueue.main.async { NotificationCenter.default.post(name: didChange, object: nil) }
    }

    func report(for serverId: String) -> Report? { lock.withLock { reports[serverId] } }

    func forget(_ serverId: String) {
        _ = lock.withLock { reports.removeValue(forKey: serverId) }
        Self.announce()
    }
}
