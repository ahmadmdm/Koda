import AVFoundation
import Foundation
import Observation
import UIKit
import os

/// Playing across devices (live.md, Koda for Android's `cloud/CloudLive.kt`): a WebSocket kept
/// open while the profile has an account and Koda is on screen or playing. It says what plays here,
/// shows who's on and what they play, carries out commands from the account's other devices,
/// sends commands and items to them, and hands the queue over ("Play here").
@MainActor
@Observable
final class CloudLive {
    static let shared = CloudLive()
    static let commandHoldMs: Int64 = 10_000

    enum Status: Equatable { case off, connecting, connected, superseded }

    struct Peer: Identifiable, Equatable {
        var id: String
        var presence: CloudLiveCore.Presence?
        var presenceAt: Date?

        /// Shown as idle when it sent no presence for 90 seconds.
        var isPlaying: Bool {
            guard let p = presence, p.playing, p.mode != .idle, let at = presenceAt else { return false }
            return Date().timeIntervalSince(at) < 90
        }
    }

    struct Pending: Equatable { var id: Int; var action: CloudLiveCore.Action; var positionMs: Int64 }

    /// An item another device sent here to open, waiting for the person.
    struct Sent: Identifiable, Equatable { var id = UUID(); var item: CloudLiveCore.Item; var from: String? }

    private(set) var status: Status = .off
    private(set) var peers: [String: Peer] = [:]
    private(set) var pending: [String: Pending] = [:]
    private(set) var takingFrom: String?
    private(set) var failure: String?
    var sent: [Sent] = []

    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var run = 0
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var heartbeat: Task<Void, Never>?
    @ObservationIgnored private var renewal: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var commandIds = 0
    @ObservationIgnored private var asked: (nonce: Data, from: String)?
    @ObservationIgnored private var handing: (nonce: Data, to: String)?
    @ObservationIgnored private var occurrences: [String] = []
    @ObservationIgnored private var occurrenceSongs: [String] = []
    @ObservationIgnored private var lastPublished = Date.distantPast
    @ObservationIgnored private var publishTask: Task<Void, Never>?
    @ObservationIgnored private let urlSession = URLSession(configuration: .ephemeral)

    private var cloud: KodaCloud { .shared }
    private var player: MusicPlayer { .shared }

    func start() {
        guard !started else { return }
        started = true
        observePlayer()
        reconsider()
    }

    // MARK: The connection

    private var shouldConnect: Bool {
        cloud.hasAccount && !cloud.isRemoved && status != .superseded
            && (UIApplication.shared.applicationState != .background || player.isPlaying)
    }

    /// Connects or disconnects as the account, the screen and playback say.
    func reconsider() {
        guard started else { return }
        if shouldConnect { if loop == nil { connect() } } else { stop() }
    }

    func stop() {
        run += 1
        loop?.cancel(); loop = nil
        heartbeat?.cancel(); heartbeat = nil
        renewal?.cancel(); renewal = nil
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        if status != .superseded { status = .off }
        peers = [:]
    }

    /// After `superseded`, only when the person asks.
    func reconnect() {
        status = .off
        reconsider()
    }

    private func connect() {
        run += 1
        let mine = run
        loop = Task { [weak self] in
            var backoff: Double = 1
            while !Task.isCancelled {
                guard let self, mine == self.run, self.shouldConnect else { return }
                let began = Date()
                let wait = await self.connectOnce(mine)
                if Task.isCancelled || mine != self.run || self.status == .superseded { return }
                if Date().timeIntervalSince(began) > 60 { backoff = 1 }
                let delay = max(wait ?? 0, backoff * Double.random(in: 0.5...1.5))
                backoff = min(backoff * 2, 60)
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// One connection, until it ends; how long to wait before the next, if the server said.
    private func connectOnce(_ mine: Int) async -> Double? {
        guard let a = cloud.account, let url = URL(string: a.origin.replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://") + "/v1/live") else { return nil }
        status = .connecting
        let token: String
        do { token = try await cloud.session() } catch { status = .off; return nil }
        let ws = urlSession.webSocketTask(with: url)
        ws.maximumMessageSize = 65_536
        socket = ws
        ws.resume()
        do {
            try await ws.send(.data(CloudLiveCore.hello(token: token)))
            while mine == run {
                let message = try await ws.receive()
                guard case .data(let data) = message else { continue }
                if let wait = handle(data, account: a) { ws.cancel(with: .normalClosure, reason: nil); return wait }
            }
        } catch {
            cloudLog.info("Koda Cloud's live connection closed")
        }
        if socket === ws { socket = nil }
        status = status == .superseded ? .superseded : .off
        peers = [:]
        heartbeat?.cancel()
        return nil
    }

    /// Reads one frame; a delay to reconnect after when the connection is to end.
    private func handle(_ data: Data, account a: CloudAccount) -> Double? {
        guard let frame = try? CloudLiveCore.readFrame(data) else { return nil }
        let now = KodaCloud.nowMs
        switch frame {
        case .welcome(_, let serverMs, let expires, let online):
            a.serverOffsetMs = serverMs - now
            status = .connected
            setOnline(online)
            scheduleRenewal(expires)
            startHeartbeat()
            sendClock()
            publishSoon(0.2)
            cloud.syncSoon(0.5)
        case .peers(let online):
            setOnline(online)
            publishSoon(0.2)
        case .clock(let t0, let t1, let t2):
            a.serverOffsetMs = CloudLiveCore.clockOffset(t0: t0, t1: t1, t2: t2, t3: now).offset
        case .syncHint:
            cloud.syncSoon(0.3)
        case .chainHint:
            cloud.syncSoon(0.3)
        case .selfMessage(let from, let ct):
            do {
                let msg = try a.openSelf(from: from, ciphertext: ct, nowMs: now)
                // Kept before a command is carried out, so a restart can't carry it out twice.
                cloud.save()
                received(msg.body, from: CloudBytes.hex(from))
            } catch CloudError.refused(5, _) {
                cloud.syncSoon(0.3)
            } catch {}
        case .error(let code, let retry):
            if code == "rate_limited" || code == "maintenance" { return Double(retry) / 1000 }
        case .bye(let reason):
            switch reason {
            case "superseded": status = .superseded; return 0
            case "session_expired": cloud.dropSession(); return 0
            case "device_removed": cloud.syncNow(); return 60
            default: return 30
            }
        case .unknown:
            break
        }
        return nil
    }

    private func setOnline(_ ids: [Data]) {
        let online = Set(ids.map(CloudBytes.hex))
        var next: [String: Peer] = [:]
        for id in online { next[id] = peers[id] ?? Peer(id: id) }
        peers = next
    }

    private func scheduleRenewal(_ expiresMs: Int64) {
        renewal?.cancel()
        let wait = max(Double(expiresMs - KodaCloud.nowMs - 5 * 60_000) / 1000, 30)
        renewal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self, !Task.isCancelled, let ws = self.socket else { return }
            self.cloud.dropSession()
            if let t = try? await self.cloud.session() { try? await ws.send(.data(CloudLiveCore.hello(token: t))) }
        }
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self, let ws = self.socket else { return }
                ws.sendPing { _ in }
                ticks += 1
                if self.player.isPlaying { self.publishSoon(0) }
                if ticks % 20 == 0 { self.sendClock() }
            }
        }
    }

    private func sendClock() {
        guard let ws = socket else { return }
        ws.send(.data(CloudLiveCore.clock(nowMs: KodaCloud.nowMs))) { _ in }
    }

    private func send(_ body: CloudLiveCore.Body, to: [String] = []) async throws {
        guard let a = cloud.account, let ws = socket, status == .connected else { throw CloudError.ended("not connected") }
        let ct = try a.sealSelf(body, nowMs: KodaCloud.nowMs)
        cloud.save()
        try await ws.send(.data(try CloudLiveCore.selfFrame(to: to.compactMap(CloudBytes.unhex), ciphertext: ct)))
    }

    // MARK: What plays here

    private func observePlayer() {
        withObservationTracking {
            _ = player.currentId
            _ = player.isPlaying
            _ = player.queue.count
            _ = player.rate
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observePlayer()
                self.reconsider()
                self.publishSoon(0.4)
            }
        }
    }

    private func publishSoon(_ delay: Double) {
        guard status == .connected else { return }
        publishTask?.cancel()
        publishTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            try? await self.send(.presence(self.presence()))
        }
    }

    static func item(_ s: Song) -> CloudLiveCore.Item {
        CloudLiveCore.Item(kind: (s.isVideo ? CloudLiveCore.ItemKind.video : .song).rawValue, youtubeId: s.id, title: s.title, artist: s.artist,
                           artworkURL: s.thumbnail ?? "", durationMs: Int64(s.duration ?? 0) * 1000)
    }

    static func song(_ i: CloudLiveCore.Item?) -> Song? {
        guard let i, i.itemKind?.playable == true else { return nil }
        return Song(id: i.youtubeId, title: i.title, artist: i.artist, duration: i.durationMs > 0 ? Int(i.durationMs / 1000) : nil,
                    thumbnail: i.artworkURL.isEmpty ? nil : i.artworkURL, isVideo: i.itemKind == .video)
    }

    private func presence() -> CloudLiveCore.Presence {
        let now = KodaCloud.nowMs
        let server = cloud.account?.serverNow(now) ?? now
        let volume = UInt32(min(max(AVAudioSession.sharedInstance().outputVolume * 100, 0), 100).rounded())
        // A file on this device shows as idle: no other device can play it.
        guard let s = player.current, CloudLibraryMap.travels(s), !IncognitoMode.isOn else {
            return CloudLiveCore.Presence(mode: .idle, item: nil, positionMs: 0, atServerMs: server, playing: false, ratePermille: 1000,
                                          queueLength: 0, volumePercent: volume)
        }
        return CloudLiveCore.Presence(mode: .music, item: Self.item(s), positionMs: Int64(max(player.currentTime, 0) * 1000), atServerMs: server,
                                      playing: player.isPlaying, ratePermille: UInt32((player.rate * 1000).rounded()),
                                      queueLength: UInt32(player.upNext.count), volumePercent: volume)
    }

    /// Ids for the queue's entries, so the same song twice stays two entries.
    private func occurrenceIds() -> [String] {
        let ids = player.queue.map(\.id)
        if ids != occurrenceSongs {
            var pool: [String: [String]] = [:]
            for (i, s) in occurrenceSongs.enumerated() where i < occurrences.count { pool[s, default: []].append(occurrences[i]) }
            occurrences = ids.map { id in
                if var list = pool[id], !list.isEmpty { let o = list.removeFirst(); pool[id] = list; return o }
                return CloudBytes.hex(CloudBytes.random(16))
            }
            occurrenceSongs = ids
        }
        return occurrences
    }

    // MARK: Received

    private func received(_ body: CloudLiveCore.Body, from: String) {
        switch body {
        case .presence(let p):
            var peer = peers[from] ?? Peer(id: from)
            peer.presence = p
            peer.presenceAt = Date()
            peers[from] = peer
            pending[from] = nil
        case .command(let c):
            carryOut(c, from: from)
            publishSoon(0.3)
        case .handoffRequest(let nonce, _):
            Task { await handOver(nonce: nonce, to: from) }
        case .handoffPlay:
            // The play carries on here under its own record; this player keeps one play per listen.
            break
        case .handoffState(let s):
            Task { await takeOver(s, from: from) }
        case .handoffDone(let nonce, _):
            if handing?.nonce == nonce { handing = nil; player.pause() }
        }
    }

    private func carryOut(_ c: CloudLiveCore.Command, from: String) {
        switch c.action {
        case .play: player.play()
        case .pause: player.pause()
        case .next: player.next()
        case .previous: player.previous()
        case .seek: player.seek(to: Double(c.positionMs) / 1000)
        case .setVolume: break // iOS lets only the person set the system volume.
        case .like:
            if let s = Self.song(c.item), !cloud.isLikedHere(s.id) { LibraryStore.shared.toggleLike(s) }
        case .queueAdd:
            guard let s = Self.song(c.item) else { return }
            if player.current == nil { player.play([s]) } else if c.playNext { player.playNext([s]) } else { player.addToQueue([s]) }
        case .queueMove:
            guard let o = c.occurrenceId.map(CloudBytes.hex), let from = occurrenceIds().firstIndex(of: o), from > player.index else { return }
            let upcomingFrom = from - player.index - 1
            let to = min(Int(c.toIndex), max(player.upNext.count - 1, 0))
            if upcomingFrom != to {
                player.move(from: IndexSet(integer: player.index + 1 + upcomingFrom), to: player.index + 1 + (to > upcomingFrom ? to + 1 : to))
            }
        case .queueRemove:
            guard let o = c.occurrenceId.map(CloudBytes.hex), let i = occurrenceIds().firstIndex(of: o), i > player.index else { return }
            player.removeFromUpNext(at: IndexSet(integer: i - player.index - 1))
        case .playItem, .openItem:
            if let item = c.item { carryOutSent(c.action.name, item, from: cloud.devices.first { $0.id == from }?.name) }
        }
    }

    /// A `play_item` or `open_item`, as a command or from the inbox.
    func carryOutSent(_ action: String, _ item: CloudLiveCore.Item, from: String?) {
        Task {
            if action == "play_item", await playSent(item) { return }
            sent.append(Sent(item: item, from: from))
        }
    }

    private func playSent(_ item: CloudLiveCore.Item) async -> Bool {
        if let s = Self.song(item) { player.play([s]); return true }
        let songs = await songs(of: item)
        guard !songs.isEmpty else { return false }
        player.play(songs)
        return true
    }

    func songs(of item: CloudLiveCore.Item) async -> [Song] {
        do {
            switch item.itemKind {
            case .album: return try await MusicAPI.collection(item.youtubeId).songs.filter(CloudLibraryMap.travels)
            case .playlist: return try await MusicAPI.collection("VL" + item.youtubeId).songs.filter(CloudLibraryMap.travels)
            case .artist: return try await MusicAPI.artist(item.youtubeId).topSongs.filter(CloudLibraryMap.travels)
            default: return []
            }
        } catch { return [] }
    }

    // MARK: Controlling another device

    /// A command held up to 10 seconds while the connection comes back; pending until that
    /// device's next presence says what it did, else rolled back with "Couldn't reach".
    func command(_ action: CloudLiveCore.Action, peer: String, positionMs: Int64 = 0) {
        commandIds += 1
        let id = commandIds
        pending[peer] = Pending(id: id, action: action, positionMs: positionMs)
        failure = nil
        Task {
            let deadline = Date().addingTimeInterval(Double(Self.commandHoldMs) / 1000)
            var sentOK = false
            while Date() < deadline && !sentOK {
                if status == .connected, peers[peer] != nil, let target = CloudBytes.unhex(peer) {
                    do {
                        try await send(.command(CloudLiveCore.Command(targetDeviceId: target, action: action, positionMs: positionMs)), to: [peer])
                        sentOK = true
                    } catch {}
                }
                if !sentOK { try? await Task.sleep(for: .milliseconds(500)) }
            }
            if sentOK {
                let heardBy = Date().addingTimeInterval(Double(Self.commandHoldMs) / 1000)
                while Date() < heardBy, pending[peer]?.id == id { try? await Task.sleep(for: .milliseconds(250)) }
            }
            if pending[peer]?.id == id {
                pending[peer] = nil
                failure = String(localized: "Couldn't reach \(name(of: peer)).")
            }
        }
    }

    func name(of id: String) -> String { cloud.devices.first { $0.id == id }?.name ?? String(localized: "another device") }

    enum SendOutcome { case sent, queued, unreachable }

    /// Sends an item to play or open there: a command to a device on now, the inbox otherwise.
    func send(_ item: CloudLiveCore.Item, to device: String, play: Bool) async -> SendOutcome {
        let action: CloudLiveCore.Action = play ? .playItem : .openItem
        if status == .connected, peers[device] != nil, let target = CloudBytes.unhex(device) {
            if (try? await send(.command(CloudLiveCore.Command(targetDeviceId: target, action: action, item: item)), to: [device])) != nil { return .sent }
        }
        return await cloud.sendToInbox(to: device, action: action.name, item: item) ? .queued : .unreachable
    }

    // MARK: Handoff

    /// Brings that device's queue here, from the same moment; it pauses once this one plays.
    func playHere(_ peer: String) {
        guard let source = CloudBytes.unhex(peer) else { return }
        let nonce = CloudBytes.random(16)
        asked = (nonce, peer)
        takingFrom = peer
        failure = nil
        Task {
            do { try await send(.handoffRequest(nonce: nonce, source: source), to: [peer]) }
            catch { asked = nil; takingFrom = nil; failure = String(localized: "Couldn't reach \(name(of: peer))."); return }
            try? await Task.sleep(for: .seconds(10))
            if asked?.nonce == nonce { asked = nil; takingFrom = nil; failure = String(localized: "Couldn't reach \(name(of: peer)).") }
        }
    }

    private func handOver(nonce: Data, to: String) async {
        guard let current = player.current, CloudLibraryMap.travels(current), let target = CloudBytes.unhex(to) else { return }
        let ids = occurrenceIds()
        var window = 600
        while window >= 25 {
            let start = max(player.index - min(50, window / 10), 0)
            let end = min(player.queue.count, start + window)
            var queue: [CloudLiveCore.QueueEntry] = []
            var currentWire: Data?
            for i in start..<end where CloudLibraryMap.travels(player.queue[i]) {
                let s = player.queue[i]
                let wire = CloudBytes.unhex(ids[i]) ?? CloudBytes.random(16)
                if i == player.index { currentWire = wire }
                queue.append(CloudLiveCore.QueueEntry(occurrenceId: wire, kind: (s.isVideo ? CloudLiveCore.ItemKind.video : .song).rawValue, youtubeId: s.id, handQueued: false))
            }
            let now = KodaCloud.nowMs
            let state = CloudLiveCore.HandoffState(
                nonce: nonce, targetDeviceId: target, queue: queue, currentOccurrenceId: currentWire, current: Self.item(current),
                positionMs: Int64(max(player.currentTime, 0) * 1000), atServerMs: cloud.account?.serverNow(now) ?? now, playing: player.isPlaying,
                ratePermille: UInt32((player.rate * 1000).rounded()), shuffle: false, unshuffledOrder: [],
                repeatMode: player.repeatMode == .all ? .all : player.repeatMode == .one ? .one : .off, radioSeed: "")
            do {
                try await send(.handoffState(state), to: [to])
                handing = (nonce, to)
                Task { try? await Task.sleep(for: .seconds(10)); if self.handing?.nonce == nonce { self.handing = nil } }
                return
            } catch CloudError.limitReached {
                window /= 2
            } catch {
                return
            }
        }
    }

    private func takeOver(_ s: CloudLiveCore.HandoffState, from: String) async {
        guard let asked, asked.nonce == s.nonce, asked.from == from else { return }
        self.asked = nil
        defer { takingFrom = nil }
        guard let current = Self.song(s.current) else { failure = String(localized: "Nothing is playing there."); return }
        let ids = s.queue.map(\.youtubeId)
        var known: [String: Song] = [:]
        for x in player.queue + LibraryStore.shared.data.likedSongs.map(\.song) { known[x.id] = x }
        known[current.id] = current
        let missing = Array(Set(ids.filter { known[$0] == nil }))
        if !missing.isEmpty, let root = try? await InnerTube.shared.music("music/get_queue", ["videoIds": missing]) {
            for x in root.findAll("playlistPanelVideoRenderer").compactMap(MusicAPI.parsePanelItem) { known[x.id] = x }
        }
        let songs = s.queue.compactMap { known[$0.youtubeId] }
        let start = s.currentOccurrenceId.flatMap { c in s.queue.firstIndex { $0.occurrenceId == c } }
            .flatMap { i in songs.firstIndex { $0.id == s.queue[i].youtubeId } } ?? 0
        let list = songs.isEmpty ? [current] : songs
        player.play(list, startAt: min(start, list.count - 1))
        let elapsed = s.playing ? Double((cloud.account?.serverNow(KodaCloud.nowMs) ?? 0) - s.atServerMs) * Double(s.ratePermille) / 1_000_000 : 0
        let at = Double(s.positionMs) / 1000 + max(elapsed, 0)
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            self.player.seek(to: at)
            if !s.playing { self.player.pause() }
            if let source = CloudBytes.unhex(from) { try? await self.send(.handoffDone(nonce: s.nonce, source: source), to: [from]) }
        }
    }

    func clearFailure() { failure = nil }
}

extension KodaCloud {
    func isLikedHere(_ id: String) -> Bool { LibraryStore.shared.data.likedSongs.contains { $0.song.id == id } }
}
