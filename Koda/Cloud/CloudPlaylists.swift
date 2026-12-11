import Foundation

/// `own_playlists`, merged field by field and song by song, and the `playlists` registers it
/// converts from: koda-cloud's `core/src/playlists.rs` (collections.md, "own_playlists"), ported
/// line for line so this device and Koda for Android hold the same items after the same changes.
nonisolated struct CloudPlaylists: Sendable {
    static let own = "own_playlists"
    static let legacy = "playlists"
    static let maxChange = 48 * 1024
    static let maxSongs = 20_000
    static let maxRegisters = 1_000_000
    static let maxKey = 128
    static let referenceDateS = 978_307_200.0
    private static let root = ""

    struct Item: Equatable, Sendable { var key: String; var value: CJ?; var converted = false }

    /// An item written by converting loses to any edit, whatever their clocks.
    struct Rank: Comparable, Sendable {
        var edited: Bool
        var clock: CloudClock
        static func < (a: Rank, b: Rank) -> Bool { (a.edited ? 1 : 0, a.clock) < (b.edited ? 1 : 0, b.clock) }
        static func == (a: Rank, b: Rank) -> Bool { a.edited == b.edited && a.clock == b.clock }
    }

    struct Register: Sendable { var item: CJ?; var rank: Rank }

    struct Registers: Sendable {
        var map: [String: Register] = [:]

        mutating func set(_ key: String, _ item: CJ?, _ rank: Rank) throws -> Bool {
            if let r = map[key] {
                if r.rank >= rank { return false }
                map[key] = Register(item: item, rank: rank)
                return true
            }
            guard map.count < CloudPlaylists.maxRegisters else { throw CloudError.limitReached("playlist registers") }
            map[key] = Register(item: item, rank: rank)
            return true
        }

        /// Keys under `prefix`, in key order, with the prefix taken off.
        func under(_ prefix: String) -> [(String, Register)] {
            map.filter { $0.key.hasPrefix(prefix) }.sorted { Self.less($0.key, $1.key) }.map { (String($0.key.dropFirst(prefix.count)), $0.value) }
        }

        static func less(_ a: String, _ b: String) -> Bool { Array(a.utf8).lexicographicallyPrecedes(Array(b.utf8)) }

        var body: CJ {
            .object(["items": .array(map.keys.sorted(by: Self.less).map { k in
                let r = map[k]!
                var o: [String: CJ] = ["k": .string(k), "v": r.item ?? .null,
                                       "c": .array([.number(Double(r.rank.clock.ms)), .number(Double(r.rank.clock.count)), .string(r.rank.clock.device)])]
                if !r.rank.edited { o["converted"] = .bool(true) }
                return .object(o)
            })])
        }

        mutating func takeBody(_ body: CJ) throws -> [String] {
            guard let items = body["items"].array else { throw CloudError.malformed("snapshot body") }
            var changed: [String] = []
            for it in items {
                guard let k = it["k"].string, let c = it["c"].array, c.count == 3, let ms = c[0].int64,
                      let count = c[1].int64, count >= 0, count <= Int64(UInt32.max), let device = c[2].string,
                      device.count == 32, CloudBytes.unhex(device) != nil else { continue }
                if k.utf8.count > CloudPlaylists.maxKey { continue }
                let item: CJ? = it["v"].isNull ? nil : it["v"]
                let rank = Rank(edited: it["converted"] != .bool(true), clock: CloudClock(ms: ms, count: UInt32(count), device: device.lowercased()))
                if try set(k, item, rank) { changed.append(k) }
            }
            return changed
        }
    }

    struct Playlist: Equatable, Sendable {
        var id: String
        var createdMs: Int64
        var name: String
        var summary: String?
        var offline: Bool
        var songs: [CJ]
    }

    struct Draft: Equatable, Sendable {
        var createdMs: Int64
        var name: String
        var summary: String?
        var offline: Bool
        var songs: [CJ]
    }

    var ownRegs = Registers()
    var legacyRegs = Registers()

    private func regs(_ c: String) -> Registers? { c == Self.own ? ownRegs : c == Self.legacy ? legacyRegs : nil }

    /// Applies one pulled change; the ids of the playlists it changed.
    mutating func apply(collection: String, change: Data, clock: CloudClock) throws -> [String] {
        guard collection == Self.own || collection == Self.legacy else { return [] }
        guard let items = Self.items(of: change, arrays: collection == Self.own) else { return [] }
        var changed: [String] = []
        for it in items {
            let rank = Rank(edited: !it.converted, clock: clock)
            let did = collection == Self.own ? try ownRegs.set(it.key, it.value, rank) : try legacyRegs.set(it.key, it.value, rank)
            if did { changed.append(it.key) }
        }
        return Self.playlistIds(changed)
    }

    func snapshot(collection: String) throws -> Data {
        guard let r = regs(collection) else { throw CloudError.malformed("not a playlist collection") }
        return r.body.data
    }

    mutating func applySnapshot(collection: String, body: Data) throws -> [String] {
        guard let b = CJ.parse(body) else { throw CloudError.malformed("snapshot body") }
        if collection == Self.own { return Self.playlistIds(try ownRegs.takeBody(b)) }
        if collection == Self.legacy { return Self.playlistIds(try legacyRegs.takeBody(b)) }
        throw CloudError.malformed("not a playlist collection")
    }

    func save() -> Data { CJ.object([Self.own: ownRegs.body, Self.legacy: legacyRegs.body]).data }

    static func load(_ data: Data) throws -> CloudPlaylists {
        guard let v = CJ.parse(data) else { throw CloudError.malformed("saved playlists") }
        var p = CloudPlaylists()
        _ = try p.ownRegs.takeBody(v[own])
        _ = try p.legacyRegs.takeBody(v[legacy])
        return p
    }

    func list() -> [Playlist] {
        ownRegs.map.keys.filter { $0.hasSuffix("/created") }.map { String($0.dropLast("/created".count)) }
            .filter(Self.validUUID).sorted(by: Registers.less).compactMap(get)
    }

    func get(_ id: String) -> Playlist? {
        let r = Self.read(ownRegs, id)
        guard let created = r.createdMs else { return nil }
        return Playlist(id: id, createdMs: created, name: r.name ?? "", summary: r.summary, offline: r.offline, songs: r.entries.map(\.song))
    }

    /// Every playlist still only in `playlists`, as the items converting it writes.
    func conversions() -> [(String, [Item])] {
        legacyRegs.map.keys.sorted(by: Registers.less).filter { Self.validUUID($0) && !hasOwn($0) }
            .compactMap { k in legacyRegs.map[k]?.item.flatMap { Self.conversion(k, $0) }.map { (k, $0) } }
    }

    private func hasOwn(_ id: String) -> Bool { ownRegs.map.keys.contains { $0.hasPrefix(id + "/") } }

    /// The items that turn what this device holds of playlist `id` into `draft` (nil: deleted).
    func edit(_ id: String, draft: Draft?) throws -> [Item] {
        guard Self.validUUID(id) else { throw CloudError.malformed("a playlist id is an uppercase UUID") }
        if let d = draft {
            guard d.songs.count <= Self.maxSongs else { throw CloudError.limitReached("songs in a playlist") }
            guard d.songs.allSatisfy({ Self.songId($0) != nil }) else { throw CloudError.malformed("a song without an id") }
        }
        let prefix = id + "/"
        var scratch = Registers()
        for (k, r) in ownRegs.map where k.hasPrefix(prefix) { scratch.map[k] = r }
        var out: [Item] = []
        if scratch.map.isEmpty, let conv = legacyRegs.map[id]?.item.flatMap({ Self.conversion(id, $0) }) {
            let top = Rank(edited: true, clock: CloudClock(ms: .max, count: .max, device: String(repeating: "f", count: 32)))
            for it in conv { _ = try scratch.set(it.key, it.value, top) }
            out = conv
        }
        let cur = Self.read(scratch, id)
        guard let d = draft else {
            if cur.createdMs != nil { out.append(Item(key: prefix + "created", value: nil)) }
            return out
        }
        if cur.createdMs == nil { out.append(Item(key: prefix + "created", value: .object(["created_ms": .number(Double(d.createdMs))]))) }
        if cur.name != d.name { out.append(Item(key: prefix + "name", value: .object(["name": .string(d.name)]))) }
        let summary = d.summary.flatMap { $0.isEmpty ? nil : $0 }
        if cur.summary != summary { out.append(Item(key: prefix + "summary", value: summary.map { .object(["summary": .string($0)]) })) }
        if cur.offline != d.offline { out.append(Item(key: prefix + "offline", value: .object(["offline": .bool(d.offline)]))) }
        out += Self.songChanges(id, cur, d.songs)
        return Self.lastOfEachKey(out)
    }

    static func lastOfEachKey(_ items: [Item]) -> [Item] {
        var seen = Set<String>()
        return items.reversed().filter { seen.insert($0.key).inserted }.reversed()
    }

    private static func songChanges(_ id: String, _ cur: Read, _ songs: [CJ]) -> [Item] {
        let old = cur.entries
        var tree = cur.tree
        var seen: [String: Int] = [:]
        var oldAt: [String: Int] = [:]
        for (i, e) in old.enumerated() {
            let vid = songId(e.song) ?? ""
            let k = seen[vid, default: 0]
            oldAt[vid + "\u{0}" + String(k)] = i
            seen[vid] = k + 1
        }
        seen = [:]
        let matched: [Int?] = songs.map { s in
            let vid = songId(s) ?? ""
            let k = seen[vid, default: 0]
            seen[vid] = k + 1
            return oldAt[vid + "\u{0}" + String(k)]
        }
        let keep = longestIncreasing(matched.compactMap { $0 })
        var used = Set(tree.places.keys)
        used.formUnion(old.map(\.id))
        var out: [Item] = []
        var prev = root
        for (song, m) in zip(songs, matched) {
            if let oi = m, keep.contains(oi) {
                prev = old[oi].place
                continue
            }
            let (parent, side) = tree.after(prev)
            let place = fresh(&used)
            tree.add(place, parent: parent, side: side)
            out.append(Item(key: "\(id)/n/\(place)", value: placeItem(parent, side)))
            let entry = m.map { old[$0].id } ?? fresh(&used)
            out.append(Item(key: "\(id)/e/\(entry)", value: .object(["song": song, "n": .string(place)])))
            prev = place
        }
        let movedOrKept = Set(matched.compactMap { $0 })
        for (i, e) in old.enumerated() where !movedOrKept.contains(i) {
            out.append(Item(key: "\(id)/e/\(e.id)", value: nil))
        }
        return out
    }

    /// The values of the longest strictly increasing subsequence.
    static func longestIncreasing(_ seq: [Int]) -> Set<Int> {
        var tails: [Int] = []
        var prev = [Int?](repeating: nil, count: seq.count)
        for (i, x) in seq.enumerated() {
            var lo = 0, hi = tails.count
            while lo < hi { let mid = (lo + hi) / 2; if seq[tails[mid]] < x { lo = mid + 1 } else { hi = mid } }
            if lo > 0 { prev[i] = tails[lo - 1] }
            if lo == tails.count { tails.append(i) } else { tails[lo] = i }
        }
        var out = Set<Int>()
        var at = tails.last
        while let i = at { out.insert(seq[i]); at = prev[i] }
        return out
    }

    private static func fresh(_ used: inout Set<String>) -> String {
        while true {
            let id = CloudBytes.hex(CloudBytes.random(8))
            if used.insert(id).inserted { return id }
        }
    }

    private static func placeItem(_ parent: String, _ side: Side) -> CJ {
        parent == root ? .object(["s": .string(side.rawValue)]) : .object(["p": .string(parent), "s": .string(side.rawValue)])
    }

    static func conversion(_ id: String, _ item: CJ) -> [Item]? {
        guard let name = item["name"].string else { return nil }
        var createdMs: Int64 = 0
        if let c = item["created"].double {
            let ms = ((c + referenceDateS) * 1000).rounded()
            if ms.isFinite, ms >= 0, ms < 9.0e15 { createdMs = Int64(ms) }
        }
        var out = [Item(key: "\(id)/created", value: .object(["created_ms": .number(Double(createdMs))])),
                   Item(key: "\(id)/name", value: .object(["name": .string(name)]))]
        if let s = item["summary"].string, !s.isEmpty { out.append(Item(key: "\(id)/summary", value: .object(["summary": .string(s)]))) }
        var counts: [String: UInt32] = [:]
        var prev: String?
        for song in item["songs"].array ?? [] {
            guard let vid = songId(song) else { continue }
            let k = counts[vid, default: 0]
            let place = convertedId(id, vid, k)
            counts[vid] = k + 1
            out.append(Item(key: "\(id)/n/\(place)", value: placeItem(prev ?? root, .right)))
            out.append(Item(key: "\(id)/e/\(place)", value: .object(["song": song, "n": .string(place)])))
            prev = place
        }
        for i in out.indices { out[i].converted = true }
        return out
    }

    static func convertedId(_ id: String, _ vid: String, _ k: UInt32) -> String {
        CloudBytes.hex(CloudCrypto.hashCtx("koda-cloud/v1/playlist-convert", Data(id.utf8) + Data([0]) + Data(vid.utf8) + Data([0]) + CloudBytes.u32(k)).prefix(8))
    }

    /// The ops' changes: arrays of `{"k","v"}` objects, each at most 48 KB.
    static func changes(_ items: [Item]) throws -> [Data] {
        var out: [Data] = []
        var cur = Data()
        for it in items {
            var o: [String: CJ] = ["k": .string(it.key), "v": it.value ?? .null]
            if it.converted { o["converted"] = .bool(true) }
            let one = CJ.object(o).data
            if one.count + 2 > maxChange { throw CloudError.limitReached("a song too large for an op") }
            if !cur.isEmpty && cur.count + one.count + 2 > maxChange {
                cur.append(UInt8(ascii: "]"))
                out.append(cur)
                cur = Data()
            }
            cur.append(UInt8(ascii: cur.isEmpty ? "[" : ","))
            cur.append(one)
        }
        if !cur.isEmpty { cur.append(UInt8(ascii: "]")); out.append(cur) }
        return out
    }

    static func items(of change: Data, arrays: Bool) -> [Item]? {
        guard let v = CJ.parse(change) else { return nil }
        let list: [CJ]
        switch v {
        case .array(let a) where arrays && !a.isEmpty: list = a
        case .object: list = [v]
        default: return nil
        }
        var keys = Set<String>()
        var out: [Item] = []
        for it in list {
            guard case .object(let o) = it, case .string(let k)? = o["k"] else { return nil }
            if k.utf8.count > maxKey || !keys.insert(k).inserted { return nil }
            let value: CJ? = (o["v"] == nil || o["v"] == .null) ? nil : o["v"]
            out.append(Item(key: k, value: value, converted: o["converted"] == .bool(true)))
        }
        return out
    }

    static func playlistIds(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.map { String($0.split(separator: "/", omittingEmptySubsequences: false).first ?? "") }
            .filter { validUUID($0) && seen.insert($0).inserted }
    }

    static func songId(_ song: CJ) -> String? {
        guard case .object(let o) = song, let id = o["id"]?.string, !id.isEmpty else { return nil }
        return id
    }

    static func validUUID(_ s: String) -> Bool {
        let b = Array(s.utf8)
        guard b.count == 36 else { return false }
        for (i, c) in b.enumerated() {
            switch i {
            case 8, 13, 18, 23: if c != UInt8(ascii: "-") { return false }
            default: if !((48...57).contains(c) || (65...70).contains(c)) { return false }
            }
        }
        return true
    }

    static func validId(_ s: String) -> Bool {
        s.utf8.count == 16 && s.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // MARK: The tree of places

    enum Side: String, Sendable { case left = "l", right = "r" }

    struct Tree: Sendable {
        var places: [String: (String, Side)] = [:]
        var kids: [String: ([String], [String])] = [:]

        mutating func add(_ id: String, parent: String, side: Side) {
            var k = kids[parent] ?? ([], [])
            func insert(_ list: inout [String]) {
                var lo = 0, hi = list.count
                while lo < hi { let mid = (lo + hi) / 2; if Registers.less(list[mid], id) { lo = mid + 1 } else { hi = mid } }
                list.insert(id, at: lo)
            }
            if side == .left { insert(&k.0) } else { insert(&k.1) }
            kids[parent] = k
            places[id] = (parent, side)
        }

        /// In order: for each place, its left children, the place, its right children.
        func order() -> [String] {
            enum Step { case enter(String), emit(String) }
            var out: [String] = []
            var stack: [Step] = [.enter(CloudPlaylists.root)]
            var visited = 0
            while let step = stack.popLast() {
                switch step {
                case .emit(let p): if p != CloudPlaylists.root { out.append(p) }
                case .enter(let p):
                    visited += 1
                    if visited > places.count + 1 { continue }
                    let (left, right) = kids[p] ?? ([], [])
                    stack.append(contentsOf: right.reversed().map { .enter($0) })
                    stack.append(.emit(p))
                    stack.append(contentsOf: left.reversed().map { .enter($0) })
                }
            }
            return out
        }

        /// Where a place added right after `after` hangs.
        func after(_ after: String) -> (String, Side) {
            guard let first = kids[after]?.1.first else { return (after, .right) }
            var c = first
            for _ in 0...places.count {
                if let l = kids[c]?.0.first { c = l } else { break }
            }
            return (c, .left)
        }
    }

    struct Entry: Sendable { var id: String; var place: String; var song: CJ }

    struct Read: Sendable {
        var createdMs: Int64?
        var name: String?
        var summary: String?
        var offline = false
        var entries: [Entry] = []
        var tree = Tree()
    }

    static func read(_ regs: Registers, _ id: String) -> Read {
        var r = Read()
        var entries: [Entry] = []
        for (rest, reg) in regs.under(id + "/") {
            guard let item = reg.item else { continue }
            switch rest {
            case "created": r.createdMs = item["created_ms"].int64
            case "name": r.name = item["name"].string
            case "summary": r.summary = item["summary"].string.flatMap { $0.isEmpty ? nil : $0 }
            case "offline": r.offline = item["offline"].bool ?? false
            default:
                if rest.hasPrefix("n/"), case let place = String(rest.dropFirst(2)), validId(place) {
                    guard let side = Side(rawValue: item["s"].string ?? "") else { continue }
                    let parent: String
                    switch item["p"] {
                    case .null: parent = root
                    case .string(let p) where validId(p): parent = p
                    default: continue
                    }
                    r.tree.add(place, parent: parent, side: side)
                } else if rest.hasPrefix("e/"), case let entry = String(rest.dropFirst(2)), validId(entry) {
                    guard let place = item["n"].string, validId(place), songId(item["song"]) != nil else { continue }
                    entries.append(Entry(id: entry, place: place, song: item["song"]))
                }
            }
        }
        var at: [String: [Entry]] = [:]
        for e in entries { at[e.place, default: []].append(e) }
        for p in r.tree.order() { if let list = at.removeValue(forKey: p) { r.entries += list } }
        return r
    }
}
