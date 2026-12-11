import Foundation

/// The collections as collections.md writes them, and how this app's library maps onto them:
/// `likes` (songs, saved albums and playlists, followed artists), `playlists`, `history`,
/// `profile`, `keep_offline` and `inbox`. A change is `{"k": key, "v": item or null}`.
nonisolated enum CloudLibraryMap {
    static let registers = ["likes", "playlists"]
    static let referenceDateSeconds = 978_307_200.0

    static func change(key: String, value: CJ?) -> Data { CJ.object(["k": .string(key), "v": value ?? .null]).data }

    /// `(key, value)` of a register change; nil for one this version can't read.
    static func read(_ change: Data) -> (String, CJ?)? {
        guard case .object(let o)? = CJ.parse(change), let k = o["k"]?.string else { return nil }
        let v = o["v"] ?? .null
        return (k, v.isNull ? nil : v)
    }

    // MARK: Songs

    /// A song as it travels (collections.md, `likes`).
    static func songJSON(_ s: Song) -> CJ {
        var o: [String: CJ] = ["id": .string(s.id), "title": .string(s.title), "artistLine": .string(s.artist), "isVideo": .bool(s.isVideo)]
        o["artists"] = .array(s.artistId.map { [.object(["id": .string($0), "name": .string(s.artist)])] } ?? [])
        if (s.album?.isEmpty == false) || s.albumId != nil {
            var a: [String: CJ] = ["title": .string(s.album ?? "")]
            if let id = s.albumId { a["id"] = .string(id) }
            o["album"] = .object(a)
        }
        if let d = s.duration, d > 0 { o["duration"] = .number(Double(d)) }
        if let t = s.thumbnail, !t.isEmpty { o["artwork"] = .object(["url": .string(t), "width": .number(0), "height": .number(0)]) }
        return .object(o)
    }

    static func song(_ v: CJ?) -> Song? {
        guard let v, let id = v["id"].string, !id.isEmpty else { return nil }
        let artistId = v["artists"].array?.lazy.compactMap { $0["id"].string }.first { !$0.isEmpty }
        let duration = v["duration"].double.map { Int($0.rounded()) }
        return Song(id: id, title: v["title"].string ?? "", artist: v["artistLine"].string ?? "", artistId: artistId,
                    album: v["album"]["title"].string.flatMap { $0.isEmpty ? nil : $0 }, albumId: v["album"]["id"].string.flatMap { $0.isEmpty ? nil : $0 },
                    duration: duration.flatMap { $0 > 0 ? $0 : nil }, thumbnail: v["artwork"]["url"].string.flatMap { $0.isEmpty ? nil : $0 },
                    isVideo: v["isVideo"].bool ?? false)
    }

    /// Songs from this device's files stay here.
    static func travels(_ s: Song) -> Bool { !s.isLocal && !s.id.isEmpty }

    // MARK: Saved albums, playlists and artists

    private static func validId(_ id: String) -> Bool {
        (2...200).contains(id.count) && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "_" || $0 == "-" }
    }

    /// The `likes` key of a saved album, playlist or followed artist: an album saved with a
    /// playlist id (`OLAK5uy_…`) travels as a playlist, a playlist without its `VL`.
    static func savedKey(_ card: MusicCard) -> String? {
        switch card.kind {
        case .album where card.id.hasPrefix("MPRE"):
            return validId(card.id) ? "album:" + card.id : nil
        case .album, .playlist:
            let id = card.id.hasPrefix("VL") ? String(card.id.dropFirst(2)) : card.id
            return validId(id) ? "playlist:" + id : nil
        case .artist:
            return validId(card.id) ? "artist:" + card.id : nil
        default:
            return nil
        }
    }

    static func isSavedKey(_ key: String) -> Bool { key.hasPrefix("album:") || key.hasPrefix("playlist:") }

    /// A saved item as it travels; what this device doesn't hold (an album's artists, kind and
    /// year, the artwork's size) is kept from the last synced item.
    static func savedJSON(_ card: MusicCard, key: String, synced: CJ?) -> CJ {
        var o: [String: CJ] = [:]
        if let t = card.thumbnail, !t.isEmpty {
            o["artwork"] = synced?["artwork"]["url"].string == t ? synced!["artwork"] : .object(["url": .string(t), "width": .number(0), "height": .number(0)])
        }
        if key.hasPrefix("album:") {
            o["id"] = .string(String(key.dropFirst("album:".count)))
            o["title"] = .string(card.title)
            o["artistLine"] = .string(card.subtitle)
            o["artists"] = synced?["artists"].array.map { .array($0) } ?? .array([])
            if let k = synced?["kind"].string { o["kind"] = .string(k) }
            if let y = synced?["year"], !y.isNull { o["year"] = y }
        } else if key.hasPrefix("playlist:") {
            o["id"] = .string(String(key.dropFirst("playlist:".count)))
            o["title"] = .string(card.title)
            if !card.subtitle.isEmpty { o["subtitle"] = .string(card.subtitle) }
        } else {
            o["id"] = .string(String(key.dropFirst("artist:".count)))
            o["name"] = .string(card.title)
            if !card.subtitle.isEmpty { o["subtitle"] = .string(card.subtitle) }
        }
        return .object(o)
    }

    static func card(key: String, value: CJ?) -> MusicCard? {
        guard let v = value, let id = v["id"].string, !id.isEmpty else { return nil }
        let art = v["artwork"]["url"].string.flatMap { $0.isEmpty ? nil : $0 }
        if key == "album:" + id, let title = v["title"].string, id.hasPrefix("MPRE"), validId(id) {
            return MusicCard(kind: .album, id: id, title: title, subtitle: v["artistLine"].string ?? "", thumbnail: art)
        }
        if key == "playlist:" + id, let title = v["title"].string, validId(id) {
            return MusicCard(kind: .playlist, id: "VL" + id, title: title, subtitle: v["subtitle"].string ?? "", thumbnail: art)
        }
        if key == "artist:" + id, let name = v["name"].string, validId(id) {
            return MusicCard(kind: .artist, id: id, title: name, subtitle: v["subtitle"].string ?? "", thumbnail: art)
        }
        return nil
    }

    static let keepItem = CJ.object(["offline": .bool(true)])

    static func keepReadable(_ key: String, _ value: CJ?) -> Bool { isSavedKey(key) && value?["offline"] == .bool(true) }

    // MARK: Own playlists

    static func canonicalUUID(_ id: UUID) -> String { id.uuidString.uppercased() }

    /// A playlist as `playlists` carries it (a whole-playlist register).
    static func playlistJSON(_ p: LocalPlaylist, summary: String?) -> CJ {
        var o: [String: CJ] = ["name": .string(p.name), "created": .number(p.created.timeIntervalSinceReferenceDate),
                               "songs": .array(p.songs.filter(travels).map(songJSON))]
        if let s = summary, !s.isEmpty { o["summary"] = .string(s) }
        return .object(o)
    }

    /// Every register this device writes, as it would write it now.
    static func state(_ data: LibraryData, keptOffline: Set<String>, synced: (String, String) -> CJ?) -> [String: [String: CJ]] {
        var likes: [String: CJ] = [:], keep: [String: CJ] = [:], own: [String: CJ] = [:]
        for l in data.likedSongs where travels(l.song) { likes["song:" + l.song.id] = songJSON(l.song) }
        for c in data.savedCollections + data.followedArtists {
            guard let key = savedKey(c), likes[key] == nil else { continue }
            likes[key] = savedJSON(c, key: key, synced: synced("likes", key))
            if keptOffline.contains(key) && isSavedKey(key) { keep[key] = keepItem }
        }
        for p in data.playlists {
            let key = canonicalUUID(p.id)
            own[key] = playlistJSON(p, summary: synced("playlists", key)?["summary"].string)
        }
        return ["likes": likes, "playlists": own, "keep_offline": keep]
    }

    // MARK: Snapshots

    struct SnapItem: Sendable { var key: String; var value: CJ?; var clock: CloudClock }

    static func snapshot(_ items: [SnapItem]) -> Data {
        let sorted = items.sorted { Array($0.key.utf8).lexicographicallyPrecedes(Array($1.key.utf8)) }
        return CJ.object(["items": .array(sorted.map {
            .object(["k": .string($0.key), "v": $0.value ?? .null,
                     "c": .array([.number(Double($0.clock.ms)), .number(Double($0.clock.count)), .string($0.clock.device)])])
        })]).data
    }

    static func readSnapshot(_ body: Data) -> [SnapItem]? {
        guard let items = CJ.parse(body)?["items"].array else { return nil }
        return items.compactMap { it in
            guard let k = it["k"].string, !k.isEmpty, let c = it["c"].array, c.count == 3, let ms = c[0].int64, let n = c[1].int64,
                  let d = c[2].string else { return nil }
            return SnapItem(key: k, value: it["v"].isNull ? nil : it["v"], clock: CloudClock(ms: ms, count: UInt32(clamping: n), device: d))
        }
    }
}

/// The last synced value and clock of each register key, per collection.
nonisolated struct CloudMirror: Codable, Sendable {
    var values: [String: String] = [:]
    var clocks: [String: CloudClock] = [:]

    private static func id(_ c: String, _ k: String) -> String { c + "|" + k }

    func values(_ collection: String) -> [String: CJ] {
        let prefix = collection + "|"
        var out: [String: CJ] = [:]
        for (k, v) in values where k.hasPrefix(prefix) { if let j = CJ.parse(v) { out[String(k.dropFirst(prefix.count))] = j } }
        return out
    }

    func value(_ c: String, _ k: String) -> CJ? { values[Self.id(c, k)].flatMap(CJ.parse) }
    func clock(_ c: String, _ k: String) -> CloudClock? { clocks[Self.id(c, k)] }

    mutating func set(_ c: String, _ k: String, _ clock: CloudClock, _ value: CJ?) {
        let id = Self.id(c, k)
        clocks[id] = clock
        values[id] = value?.text
    }

    func snapshotItems(_ collection: String) -> [CloudLibraryMap.SnapItem] {
        let prefix = collection + "|"
        return clocks.filter { $0.key.hasPrefix(prefix) }.map { k, c in
            CloudLibraryMap.SnapItem(key: String(k.dropFirst(prefix.count)), value: values[k].flatMap(CJ.parse), clock: c)
        }
    }
}

/// `history`: a grow-only map of plays keyed `play:<song id>:<at>`, `heard_ms` merged as the
/// maximum, and clears over ranges of time (collections.md, "history").
nonisolated struct CloudHistory: Codable, Sendable {
    struct Play: Codable, Sendable { var song: String; var songId: String; var at: Int64; var heardMs: Int64?; var clock: CloudClock }
    struct Clear: Codable, Sendable {
        var from: Int64; var to: Int64; var song: String?; var clock: CloudClock
        func covers(_ songId: String, _ at: Int64) -> Bool { at >= from && at <= to && (song == nil || song == songId) }
    }
    enum Applied { case nothing, newPlay(Play), newClear(Clear) }

    var plays: [String: Play] = [:]
    var clears: [String: Clear] = [:]

    func isShown(_ songId: String, _ at: Int64) -> Bool { !clears.values.contains { $0.covers(songId, at) } }

    static func decimal(_ s: Substring) -> Int64? {
        guard !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }), s.count == 1 || s.first != "0" else { return nil }
        return Int64(s)
    }

    static func playKey(_ songId: String, _ at: Int64) -> String { "play:\(songId):\(at)" }
    static func clearKey(_ from: Int64, _ to: Int64, _ song: String?) -> String { song.map { "clear:\(from):\(to):\($0)" } ?? "clear:\(from):\(to)" }

    static func playItem(_ song: CJ, _ at: Int64, _ heardMs: Int64?) -> CJ {
        var o: [String: CJ] = ["at": .number(Double(at)), "song": song]
        if let h = heardMs { o["heard_ms"] = .number(Double(h)) }
        return .object(o)
    }

    static func clearItem(_ from: Int64, _ to: Int64, _ song: String?) -> CJ {
        var o: [String: CJ] = ["from": .number(Double(from)), "to": .number(Double(to))]
        if let s = song { o["song"] = .string(s) }
        return .object(o)
    }

    mutating func apply(_ key: String, _ value: CJ?, _ clock: CloudClock) -> Applied? {
        guard let o = value, case .object = o else { return nil }
        if key.hasPrefix("play:") { return applyPlay(key, o, clock) }
        if key.hasPrefix("clear:") { return applyClear(key, o, clock) }
        return nil
    }

    private mutating func applyPlay(_ key: String, _ o: CJ, _ clock: CloudClock) -> Applied? {
        let rest = key.dropFirst("play:".count)
        guard let colon = rest.lastIndex(of: ":"), colon > rest.startIndex else { return nil }
        let songId = String(rest[..<colon])
        guard let at = Self.decimal(rest[rest.index(after: colon)...]) else { return nil }
        let song = o["song"]
        guard case .object = song, song["id"].string == songId, o["at"].int64 == at else { return nil }
        var heard: Int64?
        if !o["heard_ms"].isNull {
            guard let h = o["heard_ms"].int64, h >= 0 else { return nil }
            heard = h
        }
        if var kept = plays[key] {
            let newer = clock > kept.clock
            if let h = heard { kept.heardMs = max(kept.heardMs ?? 0, h) }
            if newer { kept.song = song.text; kept.clock = clock }
            plays[key] = kept
            return .nothing
        }
        let play = Play(song: song.text, songId: songId, at: at, heardMs: heard, clock: clock)
        plays[key] = play
        return isShown(songId, at) ? .newPlay(play) : .nothing
    }

    private mutating func applyClear(_ key: String, _ o: CJ, _ clock: CloudClock) -> Applied? {
        let parts = key.dropFirst("clear:".count).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count >= 2, let from = Self.decimal(parts[0]), let to = Self.decimal(parts[1]) else { return nil }
        guard from <= to, o["from"].int64 == from, o["to"].int64 == to else { return nil }
        let song = parts.count > 2 ? String(parts[2]) : nil
        if song?.isEmpty == true { return nil }
        let itemSong: String?
        switch o["song"] {
        case .null: itemSong = nil
        case .string(let s): itemSong = s
        default: return nil
        }
        guard itemSong == song else { return nil }
        if var kept = clears[key] {
            if clock > kept.clock { kept.clock = clock; clears[key] = kept }
            return .nothing
        }
        let clear = Clear(from: from, to: to, song: song, clock: clock)
        clears[key] = clear
        return .newClear(clear)
    }

    func snapshotItems() -> [CloudLibraryMap.SnapItem] {
        plays.map { k, p in CloudLibraryMap.SnapItem(key: k, value: Self.playItem(CJ.parse(p.song) ?? .null, p.at, p.heardMs), clock: p.clock) }
            + clears.map { k, c in CloudLibraryMap.SnapItem(key: k, value: Self.clearItem(c.from, c.to, c.song), clock: c.clock) }
    }

    /// This device's plays the account doesn't have yet, or whose heard time grew by more than
    /// 5 seconds. The newest play waits while it may still be playing (10 minutes).
    func unsent(_ records: [PlayRecord], nowMs: Int64) -> [(String, CJ)] {
        var out: [(String, CJ)] = []
        let lastIndex = records.indices.last
        for (i, r) in records.enumerated() where CloudLibraryMap.travels(r.song) {
            let at = Self.ms(r.date)
            let key = Self.playKey(r.song.id, at)
            let heard = Int64((r.seconds * 1000).rounded())
            if let kept = plays[key] {
                if heard <= (kept.heardMs ?? 0) + 5000 { continue }
            } else if i == lastIndex && nowMs - at < 600_000 {
                continue
            }
            out.append((key, Self.playItem(CloudLibraryMap.songJSON(r.song), at, heard)))
        }
        return out
    }

    static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
}
