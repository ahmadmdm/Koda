import Foundation

/// Self messages and frames of the live connection (live.md, `core/src/live.rs`,
/// `client/src/live.rs`).
nonisolated enum CloudLiveCore {
    static let selfSizes = [256, 1024, 4096, 16_384, 49_152]
    static let overhead = 1 + 8 + 24 + 16
    static let maxSignedSelf = 49_152 - overhead - 4
    static let windowMs: Int64 = 60_000
    static let maxQueue = 1000
    static let maxItem = 8192

    static func presenceKey(ark: Data, accountId: Data, epoch: UInt64) -> Data {
        CloudCrypto.hkdf(ark, salt: accountId + CloudBytes.u64(epoch), info: "koda-cloud/v1/presence-key")
    }

    static func selfAAD(accountId: Data, from: Data, epoch: UInt64) -> Data {
        CloudBytes.ctx("koda-cloud/v1/self-envelope") + accountId + from + CloudBytes.u64(epoch)
    }

    static func nextCounter(last: UInt64, unixMs: Int64) -> UInt64 {
        let floor = UInt64(max(unixMs, 0)).multipliedReportingOverflow(by: 1000)
        let f = floor.overflow ? UInt64.max : floor.partialValue
        let next = last == UInt64.max ? last : last + 1
        return max(next, f)
    }

    enum ItemKind: UInt64, Sendable { case song = 1, video, album, playlist, artist
        var playable: Bool { self == .song || self == .video }
        var name: String { ["song", "video", "album", "playlist", "artist"][Int(rawValue) - 1] }
        init?(name: String) { guard let i = ["song", "video", "album", "playlist", "artist"].firstIndex(of: name) else { return nil }; self.init(rawValue: UInt64(i + 1)) }
    }
    enum PlayMode: UInt64, Sendable { case idle = 1, music, video }
    enum Repeat: UInt64, Sendable { case off = 1, all, one }
    enum Action: UInt64, Sendable, CaseIterable {
        case play = 1, pause, next, previous, seek, setVolume, like, queueAdd, queueMove, queueRemove, playItem, openItem
        var name: String {
            ["play", "pause", "next", "previous", "seek", "set_volume", "like", "queue_add", "queue_move", "queue_remove", "play_item", "open_item"][Int(rawValue) - 1]
        }
        init?(name: String) { guard let a = Action.allCases.first(where: { $0.name == name }) else { return nil }; self = a }
    }

    struct Item: Equatable, Sendable, Codable {
        var kind: UInt64
        var youtubeId: String
        var title: String
        var artist: String
        var artworkURL: String
        var durationMs: Int64

        var itemKind: ItemKind? { ItemKind(rawValue: kind) }

        static let schema: [CloudPB.Field] = [.varint(1), .string(2, 64), .string(3, 1024), .string(4, 1024), .string(5, 2048), .varint(6)]

        func encode() -> Data {
            CloudPB.Enc().uint(1, kind).string(2, youtubeId).string(3, title).string(4, artist).string(5, artworkURL).int(6, durationMs).finish()
        }

        static func decode(_ b: Data) throws -> Item {
            let m = try CloudPB.decode(b, schema)
            guard !m.string(2).isEmpty else { throw CloudError.malformed("item without an id") }
            guard ItemKind(rawValue: m.u64(1)) != nil else { throw CloudError.malformed("unknown ItemKind") }
            guard m.i64(6) >= 0 else { throw CloudError.malformed("negative duration") }
            return Item(kind: m.u64(1), youtubeId: m.string(2), title: m.string(3), artist: m.string(4), artworkURL: m.string(5), durationMs: m.i64(6))
        }

        static func optional(_ b: Data) throws -> Item? { b.isEmpty ? nil : try decode(b) }

        /// The JSON `inbox` and the client write (`client/src/live.rs`, `item_json`).
        var json: [String: Any] {
            ["kind": itemKind?.name ?? "song", "youtube_id": youtubeId, "title": title, "artist": artist, "artwork_url": artworkURL, "duration_ms": durationMs]
        }

        static func from(json o: [String: Any]) -> Item? {
            guard let kind = (o["kind"] as? String).flatMap(ItemKind.init(name:)),
                  let id = o["youtube_id"] as? String, !id.isEmpty else { return nil }
            return Item(kind: kind.rawValue, youtubeId: id, title: o["title"] as? String ?? "", artist: o["artist"] as? String ?? "",
                        artworkURL: o["artwork_url"] as? String ?? "", durationMs: (o["duration_ms"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    private static func playable(_ i: Item?) throws -> Item? {
        if let i, i.itemKind?.playable != true { throw CloudError.malformed("an item that does not play") }
        return i
    }

    private static func nonNegative(_ v: Int64, _ what: String) throws -> Int64 {
        guard v >= 0 else { throw CloudError.malformed(what) }
        return v
    }

    private static func opt16(_ b: Data, _ what: String) throws -> Data? {
        if b.isEmpty { return nil }
        guard b.count == 16 else { throw CloudError.malformed(what) }
        return b
    }

    private static func id16(_ b: Data, _ what: String) throws -> Data {
        guard b.count == 16 else { throw CloudError.malformed(what) }
        return b
    }

    struct Presence: Equatable, Sendable {
        var mode: PlayMode
        var item: Item?
        var positionMs: Int64
        var atServerMs: Int64
        var playing: Bool
        var ratePermille: UInt32
        var queueLength: UInt32
        var volumePercent: UInt32

        func encode() -> Data {
            CloudPB.Enc().uint(1, mode.rawValue).bytes(2, item?.encode() ?? Data()).int(3, positionMs).int(4, atServerMs).bool(5, playing)
                .uint(6, UInt64(ratePermille)).uint(7, UInt64(queueLength)).uint(8, UInt64(volumePercent)).finish()
        }

        static func decode(_ b: Data) throws -> Presence {
            let m = try CloudPB.decode(b, [.varint(1), .bytes(2, maxItem), .varint(3), .varint(4), .boolean(5), .uint32(6), .uint32(7), .uint32(8)])
            guard m.u32(8) <= 100 else { throw CloudError.malformed("volume above 100") }
            guard let mode = PlayMode(rawValue: m.u64(1)) else { throw CloudError.malformed("unknown PlayMode") }
            return Presence(mode: mode, item: try playable(try Item.optional(m.bytes(2))), positionMs: try nonNegative(m.i64(3), "negative position"),
                            atServerMs: try nonNegative(m.i64(4), "negative time"), playing: m.u64(5) == 1, ratePermille: m.u32(6),
                            queueLength: m.u32(7), volumePercent: m.u32(8))
        }
    }

    struct QueueEntry: Equatable, Sendable {
        var occurrenceId: Data
        var kind: UInt64
        var youtubeId: String
        var handQueued: Bool

        func encode() -> Data { CloudPB.Enc().bytes(1, occurrenceId).uint(2, kind).string(3, youtubeId).bool(4, handQueued).finish() }

        static func decode(_ b: Data) throws -> QueueEntry {
            let m = try CloudPB.decode(b, [.bytes(1, 16), .varint(2), .string(3, 64), .boolean(4)])
            guard !m.string(3).isEmpty else { throw CloudError.malformed("queue entry without an id") }
            guard let k = ItemKind(rawValue: m.u64(2)) else { throw CloudError.malformed("unknown ItemKind") }
            guard k.playable else { throw CloudError.malformed("a queue entry that does not play") }
            return QueueEntry(occurrenceId: try id16(m.bytes(1), "occurrence id"), kind: k.rawValue, youtubeId: m.string(3), handQueued: m.u64(4) == 1)
        }
    }

    struct HandoffState: Equatable, Sendable {
        var nonce: Data
        var targetDeviceId: Data
        var queue: [QueueEntry]
        var currentOccurrenceId: Data?
        var current: Item?
        var positionMs: Int64
        var atServerMs: Int64
        var playing: Bool
        var ratePermille: UInt32
        var shuffle: Bool
        var unshuffledOrder: [Data]
        var repeatMode: Repeat
        var radioSeed: String

        func encode() -> Data {
            var e = CloudPB.Enc().bytes(1, nonce).bytes(2, targetDeviceId)
            for q in queue { e = e.bytes(3, q.encode()) }
            e = e.bytes(4, currentOccurrenceId ?? Data()).bytes(5, current?.encode() ?? Data()).int(6, positionMs).int(7, atServerMs)
                .bool(8, playing).uint(9, UInt64(ratePermille)).bool(10, shuffle)
            for o in unshuffledOrder { e = e.bytes(11, o) }
            return e.uint(12, repeatMode.rawValue).string(13, radioSeed).finish()
        }

        static func decode(_ b: Data) throws -> HandoffState {
            let m = try CloudPB.decode(b, [.bytes(1, 16), .bytes(2, 16), .repeated(3, 128, maxQueue), .bytes(4, 16), .bytes(5, maxItem), .varint(6),
                                           .varint(7), .boolean(8), .uint32(9), .boolean(10), .repeated(11, 16, maxQueue), .varint(12), .string(13, 256)])
            guard let r = Repeat(rawValue: m.u64(12)) else { throw CloudError.malformed("unknown RepeatMode") }
            return HandoffState(nonce: try id16(m.bytes(1), "nonce"), targetDeviceId: try id16(m.bytes(2), "target"),
                                queue: try m.all(3).map(QueueEntry.decode), currentOccurrenceId: try opt16(m.bytes(4), "current occurrence id"),
                                current: try playable(try Item.optional(m.bytes(5))), positionMs: try nonNegative(m.i64(6), "negative position"),
                                atServerMs: try nonNegative(m.i64(7), "negative time"), playing: m.u64(8) == 1, ratePermille: m.u32(9),
                                shuffle: m.u64(10) == 1, unshuffledOrder: try m.all(11).map { try id16($0, "occurrence id") }, repeatMode: r,
                                radioSeed: m.string(13))
        }
    }

    struct Command: Equatable, Sendable {
        var targetDeviceId: Data
        var action: Action
        var positionMs: Int64 = 0
        var volumePercent: UInt32 = 0
        var item: Item?
        var occurrenceId: Data?
        var toIndex: UInt32 = 0
        var playNext = false

        func encode() -> Data {
            CloudPB.Enc().bytes(1, targetDeviceId).uint(2, action.rawValue).int(3, positionMs).uint(4, UInt64(volumePercent))
                .bytes(5, item?.encode() ?? Data()).bytes(6, occurrenceId ?? Data()).uint(7, UInt64(toIndex)).bool(8, playNext).finish()
        }

        static func decode(_ b: Data) throws -> Command {
            let m = try CloudPB.decode(b, [.bytes(1, 16), .varint(2), .varint(3), .uint32(4), .bytes(5, maxItem), .bytes(6, 16), .uint32(7), .boolean(8)])
            guard let action = Action(rawValue: m.u64(2)) else { throw CloudError.malformed("unknown Action") }
            let c = Command(targetDeviceId: try id16(m.bytes(1), "target"), action: action, positionMs: try nonNegative(m.i64(3), "negative position"),
                            volumePercent: m.u32(4), item: try Item.optional(m.bytes(5)), occurrenceId: try opt16(m.bytes(6), "occurrence id"),
                            toIndex: m.u32(7), playNext: m.u64(8) == 1)
            try c.check()
            return c
        }

        func check() throws {
            let ok: Bool
            switch action {
            case .setVolume: ok = volumePercent <= 100
            case .like, .queueAdd: ok = item?.itemKind?.playable == true
            case .playItem, .openItem: ok = item != nil
            case .queueMove, .queueRemove: ok = occurrenceId != nil
            case .play, .pause, .next, .previous, .seek: ok = true
            }
            guard ok else { throw CloudError.malformed("command lacks what its action needs") }
        }
    }

    struct HandoffPlay: Equatable, Sendable {
        var nonce: Data, targetDeviceId: Data, startedMs: Int64, heardMs: Int64, scrobbled: Bool

        func encode() -> Data { CloudPB.Enc().bytes(1, nonce).bytes(2, targetDeviceId).int(3, startedMs).int(4, heardMs).bool(5, scrobbled).finish() }

        static func decode(_ b: Data) throws -> HandoffPlay {
            let m = try CloudPB.decode(b, [.bytes(1, 16), .bytes(2, 16), .varint(3), .varint(4), .boolean(5)])
            return HandoffPlay(nonce: try id16(m.bytes(1), "nonce"), targetDeviceId: try id16(m.bytes(2), "target"),
                               startedMs: try nonNegative(m.i64(3), "negative time"), heardMs: try nonNegative(m.i64(4), "negative heard time"), scrobbled: m.u64(5) == 1)
        }
    }

    enum Body: Equatable, Sendable {
        case presence(Presence)
        case handoffRequest(nonce: Data, source: Data)
        case handoffState(HandoffState)
        case handoffDone(nonce: Data, source: Data)
        case command(Command)
        case handoffPlay(HandoffPlay)

        var addressee: Data? {
            switch self {
            case .presence: nil
            case .handoffRequest(_, let s), .handoffDone(_, let s): s
            case .handoffState(let s): s.targetDeviceId
            case .command(let c): c.targetDeviceId
            case .handoffPlay(let p): p.targetDeviceId
            }
        }

        var field: (UInt32, Data) {
            switch self {
            case .presence(let p): (10, p.encode())
            case .handoffRequest(let n, let s): (11, CloudPB.Enc().bytes(1, n).bytes(2, s).finish())
            case .handoffState(let s): (12, s.encode())
            case .handoffDone(let n, let s): (13, CloudPB.Enc().bytes(1, n).bytes(2, s).finish())
            case .command(let c): (14, c.encode())
            case .handoffPlay(let p): (15, p.encode())
            }
        }

        static func decode(_ m: CloudPB.Msg) throws -> Body {
            let set = (UInt32(10)...15).filter { m.has($0) }
            guard set.count == 1 else { throw CloudError.malformed("not exactly one body") }
            let b = m.bytes(set[0])
            func pair() throws -> (Data, Data) {
                let p = try CloudPB.decode(b, [.bytes(1, 16), .bytes(2, 16)])
                return (try id16(p.bytes(1), "nonce"), try id16(p.bytes(2), "source"))
            }
            switch set[0] {
            case 10: return .presence(try Presence.decode(b))
            case 11: let (n, s) = try pair(); return .handoffRequest(nonce: n, source: s)
            case 12: return .handoffState(try HandoffState.decode(b))
            case 13: let (n, s) = try pair(); return .handoffDone(nonce: n, source: s)
            case 14: return .command(try Command.decode(b))
            default: return .handoffPlay(try HandoffPlay.decode(b))
            }
        }
    }

    struct SelfPayload: Equatable, Sendable {
        var accountId: Data
        var deviceId: Data
        var epoch: UInt64
        var chainSeq: UInt64
        var chainHash: Data
        var counter: UInt64
        var sentMs: Int64
        var body: Body

        static let schema: [CloudPB.Field] = [.bytes(1, 16), .bytes(2, 16), .varint(3), .varint(4), .bytes(5, 32), .varint(6), .varint(7),
                                              .bytes(10, maxSignedSelf), .bytes(11, maxSignedSelf), .bytes(12, maxSignedSelf),
                                              .bytes(13, maxSignedSelf), .bytes(14, maxSignedSelf), .bytes(15, maxSignedSelf)]

        func encode() -> Data {
            let (n, body) = self.body.field
            return CloudPB.Enc().bytes(1, accountId).bytes(2, deviceId).uint(3, epoch).uint(4, chainSeq).bytes(5, chainHash)
                .uint(6, counter).int(7, sentMs).bytes(n, body).finish()
        }

        static func decode(_ b: Data) throws -> SelfPayload {
            let m = try CloudPB.decode(b, schema)
            guard m.u64(6) != 0 else { throw CloudError.malformed("counter 0") }
            return SelfPayload(accountId: try id16(m.bytes(1), "account id"), deviceId: try id16(m.bytes(2), "device id"), epoch: m.u64(3),
                               chainSeq: m.u64(4), chainHash: try CloudBytes.exact(m.bytes(5), 32, "chain_hash is not 32 bytes"),
                               counter: m.u64(6), sentMs: try nonNegative(m.i64(7), "negative time"), body: try Body.decode(m))
        }
    }

    static func sealSelf(dskSeed: Data, pk: Data, message: SelfPayload, nonce: Data = CloudBytes.random(24)) throws -> Data {
        let payload = message.encode()
        guard try SelfPayload.decode(payload) == message else { throw CloudError.malformed("self message") }
        let signed = CloudPB.Enc().bytes(1, payload).bytes(2, try CloudCrypto.sign(seed: dskSeed, context: CloudContext.selfMessage, message: payload)).finish()
        guard signed.count <= maxSignedSelf else { throw CloudError.limitReached("self message too large") }
        let need = overhead + 4 + signed.count
        let size = selfSizes.first { $0 >= need }!
        var padded = Data(count: size - overhead)
        padded.replaceSubrange(0..<4, with: CloudBytes.u32(UInt32(signed.count)))
        padded.replaceSubrange(4..<(4 + signed.count), with: signed)
        let aad = selfAAD(accountId: message.accountId, from: message.deviceId, epoch: message.epoch)
        return Data([1]) + CloudBytes.u64(message.epoch) + nonce + (try CloudCrypto.xseal(key: pk, nonce: nonce, plaintext: padded, aad: aad))
    }

    struct Receiver: Sendable { var me: Data; var head: UInt64; var lastCounter: UInt64; var nowServerMs: Int64 }

    static func receiveSelf(ark: (UInt64) -> Data?, accountId: Data, chain: CloudChain, receiver r: Receiver, from: Data, ciphertext: Data) throws -> SelfPayload {
        let ct = ciphertext.rebased
        guard selfSizes.contains(ct.count), ct[0] == 1 else { throw CloudError.refused(step: 1, reason: "size or suite") }
        let epoch = CloudBytes.readU64(ct, at: 1)
        guard chain.epochAt(r.head) == epoch else { throw CloudError.refused(step: 1, reason: "not the current epoch") }
        guard let ark = ark(epoch) else { throw CloudError.refused(step: 1, reason: "no ARK for the epoch") }
        let pk = presenceKey(ark: ark, accountId: accountId, epoch: epoch)
        guard let padded = try? CloudCrypto.xopen(key: pk, nonce: ct[9..<33], sealed: ct[33...], aad: selfAAD(accountId: accountId, from: from, epoch: epoch)).rebased else {
            throw CloudError.refused(step: 2, reason: "does not open")
        }
        let len = Int(CloudBytes.readU32(padded, at: 0))
        guard len <= padded.count - 4 else { throw CloudError.refused(step: 3, reason: "length") }
        guard padded[(4 + len)...].allSatisfy({ $0 == 0 }) else { throw CloudError.refused(step: 3, reason: "padding not zero") }
        guard let signed = try? CloudPB.decode(padded[4..<(4 + len)], [.bytes(1, maxSignedSelf), .bytes(2, 64)]) else {
            throw CloudError.refused(step: 3, reason: "SignedSelf")
        }
        let payload = signed.bytes(1)
        guard let msg = try? SelfPayload.decode(payload) else { throw CloudError.refused(step: 3, reason: "SelfPayload") }
        guard msg.accountId == accountId, msg.deviceId == from, msg.epoch == epoch else { throw CloudError.refused(step: 4, reason: "fields differ from the envelope's") }
        guard msg.chainSeq <= r.head else { throw CloudError.refused(step: 5, reason: "chain behind") }
        guard let h = chain.link(msg.chainSeq)?.hash, CloudBytes.constantTimeEqual(h, msg.chainHash) else {
            throw CloudError.refused(step: 5, reason: "chain head is not in the verified chain")
        }
        guard let dsk = chain.activeDsk(r.head, from) else { throw CloudError.refused(step: 5, reason: "sender not active") }
        guard CloudCrypto.verify(publicKey: dsk, context: CloudContext.selfMessage, message: payload, signature: signed.bytes(2)) else {
            throw CloudError.refused(step: 5, reason: "signature")
        }
        guard msg.counter > r.lastCounter else { throw CloudError.refused(step: 6, reason: "counter not above the last") }
        guard abs(msg.sentMs - r.nowServerMs) <= windowMs else { throw CloudError.refused(step: 6, reason: "outside the 60 s window") }
        if let to = msg.body.addressee, to != r.me { throw CloudError.refused(step: 7, reason: "for another device") }
        return msg
    }

    // MARK: Frames

    enum FrameType: UInt64 { case hello = 1, clock, syncHint, selfFrame, mls, chainHint, bye, error, welcome, peers }

    static func frame(_ t: FrameType, _ body: Data) -> Data { CloudPB.Enc().uint(1, t.rawValue).bytes(2, body).finish() }

    static func hello(token: String) -> Data { frame(.hello, CloudPB.Enc().string(1, token).uint(2, 1).finish()) }
    static func clock(nowMs: Int64) -> Data { frame(.clock, CloudPB.Enc().int(1, nowMs).finish()) }

    static func selfFrame(to: [Data], ciphertext: Data) throws -> Data {
        guard to.count <= 64 else { throw CloudError.malformed("more than 64 recipients") }
        var e = CloudPB.Enc()
        for t in to { e = e.bytes(1, t) }
        return frame(.selfFrame, e.bytes(2, ciphertext).finish())
    }

    enum Frame: Equatable, Sendable {
        case welcome(deviceId: Data, serverMs: Int64, sessionExpiresMs: Int64, online: [Data])
        case peers([Data])
        case clock(t0: Int64, t1: Int64, t2: Int64)
        case syncHint
        case chainHint(UInt64)
        case selfMessage(from: Data, ciphertext: Data)
        case error(code: String, retryAfterMs: UInt64)
        case bye(String)
        case unknown(UInt64)
    }

    static func readFrame(_ b: Data) throws -> Frame {
        let f = try CloudReply(b)
        let body = try CloudReply(f.bytes(2))
        func ids(_ all: [Data]) throws -> [Data] { try all.map { try id16($0, "device id") } }
        switch f.u64(1) {
        case FrameType.welcome.rawValue:
            return .welcome(deviceId: try id16(body.bytes(1), "device id"), serverMs: body.i64(2), sessionExpiresMs: body.i64(3), online: try ids(body.all(4)))
        case FrameType.peers.rawValue: return .peers(try ids(body.all(1)))
        case FrameType.clock.rawValue: return .clock(t0: body.i64(1), t1: body.i64(2), t2: body.i64(3))
        case FrameType.syncHint.rawValue: return .syncHint
        case FrameType.chainHint.rawValue: return .chainHint(body.u64(1))
        case FrameType.selfFrame.rawValue: return .selfMessage(from: try id16(body.bytes(3), "sender"), ciphertext: body.bytes(2))
        case FrameType.error.rawValue:
            let e = try CloudReply(body.bytes(1))
            return .error(code: e.string(1), retryAfterMs: e.u64(2))
        case FrameType.bye.rawValue: return .bye(body.string(1))
        case let t: return .unknown(t)
        }
    }

    static func clockOffset(t0: Int64, t1: Int64, t2: Int64, t3: Int64) -> (offset: Int64, rtt: Int64) {
        ((t1 - t0 + (t2 - t3)) / 2, max((t3 - t0) - (t2 - t1), 0))
    }
}
