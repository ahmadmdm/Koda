import Foundation

/// A signed URL can expire before the nominal lifetime, including in HLS /expire/... paths.
nonisolated enum PlaybackExpiry {
    static func deadline(_ url: URL, now: Date, lifetime: TimeInterval) -> Date {
        let fallback = now.addingTimeInterval(lifetime)
        let parts = url.pathComponents
        let pathExpiry = parts.firstIndex(of: "expire").flatMap { i in
            parts.indices.contains(i + 1) ? parts[i + 1] : nil
        }
        let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "expire" }?.value ?? pathExpiry
        guard let value, let epoch = Int64(value), epoch > 0 else { return fallback }
        return min(fallback, Date(timeIntervalSince1970: Double(epoch) - 300))
    }

    static func video(_ info: StreamInfo, now: Date) -> Date {
        let links = [info.hlsURL, info.progressiveURL, info.audioURL].compactMap { $0 }
            + info.adaptiveFormats.map(\.url)
        return links.map { deadline($0, now: now, lifetime: 900) }.min() ?? now
    }
}

/// Shares only anonymous player responses. The signed-in fallback stays on the watch page.
actor PlaybackResolution {
    nonisolated struct Key: Hashable, Sendable {
        let id: String
        let scope: InnerTube.StreamScope
        let account: UUID?
        let language: String
    }

    private struct Request: Hashable {
        let key: Key
        let purpose: InnerTube.StreamPurpose
        let quick: Bool
    }

    private struct Flight {
        let id: UUID
        let task: Task<StreamInfo, Error>
        var callers: Set<UUID>
    }

    private var active: [Request: Flight] = [:]
    private var recent: [(key: Key, info: StreamInfo, expires: Date)] = []

    private func leave(_ request: Request, caller: UUID) {
        guard var flight = active[request], flight.callers.remove(caller) != nil else { return }
        if flight.callers.isEmpty {
            active[request] = nil
            flight.task.cancel()
        } else {
            active[request] = flight
        }
    }

    func resolve(_ key: Key, purpose: InnerTube.StreamPurpose, quick: Bool, fresh: Bool,
                 load: @Sendable @escaping () async throws -> StreamInfo) async throws -> StreamInfo {
        try Task.checkCancellation()
        let video = purpose != .audio
        let request = Request(key: key, purpose: purpose, quick: quick)
        let now = Date.now
        recent.removeAll { $0.expires <= now || (fresh && $0.key == key) }
        if fresh {
            // An older preview may finish for its caller, but cannot populate this retry's cache.
            active = active.filter { $0.key.key != key || ($0.key.purpose == .audio) != (purpose == .audio) }
        }
        if video, let i = recent.firstIndex(where: {
            $0.key == key && purpose.accepts($0.info) && (!quick || $0.info.hlsURL != nil || $0.info.progressiveURL != nil)
        }) {
            let hit = recent.remove(at: i)
            recent.append(hit)
            return hit.info
        }

        let caller = UUID()
        if active[request] == nil {
            active[request] = Flight(id: UUID(), task: Task { try await load() }, callers: [])
        }
        guard let flight = active[request] else { throw CancellationError() }
        active[request]?.callers.insert(caller)
        let result = await withTaskCancellationHandler {
            await flight.task.result
        } onCancel: {
            Task { await self.leave(request, caller: caller) }
        }
        if active[request]?.id == flight.id {
            active[request] = nil
            if video, case .success(let info) = result, !info.isLive, purpose.accepts(info) {
                let expires = PlaybackExpiry.video(info, now: now)
                if expires > .now {
                    recent.removeAll { $0.key == key }
                    recent.append((key, info, expires))
                    if recent.count > 16 { recent.removeFirst() }
                }
            }
        }
        try Task.checkCancellation()
        return try result.get()
    }
}

nonisolated extension InnerTube {
    @concurrent func playbackStream(videoId: String, purpose: StreamPurpose, quick: Bool = false,
                                    fresh: Bool = false) async throws -> StreamInfo {
        let load: @Sendable () async throws -> StreamInfo = { [self] in
            try await player(videoId: videoId, purpose: purpose, quick: quick, stopOnVerification: purpose != .audio)
        }
        guard !(await IncognitoMode.isOn) else { return try await load() }
        let key = PlaybackResolution.Key(id: videoId, scope: streamScope, account: AccountSession.shared.active?.id, language: language)
        return try await playbackResolution.resolve(key, purpose: purpose, quick: quick, fresh: fresh, load: load)
    }
}
