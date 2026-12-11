import Foundation

/// The account secrets every linked device holds (pairing.proto, `AccountSecrets`).
nonisolated struct CloudSecrets: Sendable, Equatable {
    var accountId: Data
    var aikSeed: Data
    var axkPrivate: Data
    /// Every ARK, epoch 0 first.
    var epochs: [Data]
    var rxkPublic: Data
    var rskPublic: Data

    static let maxEpochs = 69_632 / 36

    var newestEpoch: UInt64 { UInt64(max(epochs.count - 1, 0)) }
    func ark(_ epoch: UInt64) -> Data? { epoch < UInt64(epochs.count) ? epochs[Int(epoch)] : nil }
    func aikPublic() throws -> Data { try CloudCrypto.publicKey(seed: aikSeed) }

    func encode() -> Data {
        var e = CloudPB.Enc().bytes(1, accountId).bytes(2, aikSeed).bytes(3, axkPrivate)
        for (i, ark) in epochs.enumerated() { e = e.bytes(4, CloudPB.Enc().uint(1, UInt64(i)).bytes(2, ark).finish()) }
        return e.bytes(5, rxkPublic).bytes(6, rskPublic).finish()
    }

    static func decode(_ b: Data) throws -> CloudSecrets {
        let m = try CloudPB.decode(b, [.bytes(1, 16), .bytes(2, 32), .bytes(3, 32), .repeated(4, 64, maxEpochs), .bytes(5, 32), .bytes(6, 32)])
        var epochs: [Data] = []
        for (i, k) in m.all(4).enumerated() {
            let e = try CloudPB.decode(k, [.varint(1), .bytes(2, 32)])
            guard e.u64(1) == UInt64(i) else { throw CloudError.malformed("epochs not in order from 0") }
            epochs.append(try CloudBytes.exact(e.bytes(2), 32, "ark"))
        }
        guard !epochs.isEmpty else { throw CloudError.malformed("no epochs") }
        guard m.bytes(1).count == 16 else { throw CloudError.malformed("account id") }
        let s = CloudSecrets(accountId: m.bytes(1), aikSeed: try CloudBytes.exact(m.bytes(2), 32, "aik seed"),
                             axkPrivate: try CloudBytes.exact(m.bytes(3), 32, "axk"), epochs: epochs,
                             rxkPublic: try CloudBytes.exact(m.bytes(5), 32, "rxk"), rskPublic: try CloudBytes.exact(m.bytes(6), 32, "rsk"))
        _ = try CloudCrypto.checkX25519(s.rxkPublic)
        _ = try CloudCrypto.checkEd25519(s.rskPublic)
        return s
    }
}

/// One feed's place: `{device_id, seq, op_hash}`.
nonisolated struct CloudFeedPoint: Sendable, Equatable {
    var deviceId: Data
    var seq: UInt64
    var opHash: Data

    func encode() -> Data { CloudPB.Enc().bytes(1, deviceId).uint(2, seq).bytes(3, opHash).finish() }

    static func decode(_ b: Data) throws -> CloudFeedPoint {
        let m = try CloudPB.decode(b, [.bytes(1, 16), .varint(2), .bytes(3, 32)])
        return CloudFeedPoint(deviceId: try CloudBytes.id16(m.bytes(1), "id"), seq: m.u64(2), opHash: try CloudBytes.exact(m.bytes(3), 32, "op hash is not 32 bytes"))
    }

    static func list(_ all: [Data], writer: Data?) throws -> [CloudFeedPoint] {
        var seen = Set<Data>()
        return try all.map { b in
            let p = try decode(b)
            guard p.seq != 0, p.deviceId != writer, seen.insert(p.deviceId).inserted else { throw CloudError.malformed("feed point") }
            return p
        }
    }
}

/// What the server delivered an op or snapshot with.
nonisolated struct CloudDelivered: Sendable {
    var deviceId: Data
    var collection: String
    var seq: UInt64
    var epoch: UInt64
}

/// Ops and snapshots (data.md).
nonisolated enum CloudData {
    static let collections = ["history", "likes", "playlists", "subscriptions", "blocklist", "taste", "video_progress",
                              "search_history", "profile", "settings", "inbox", "own_playlists", "keep_offline"]
    static func validCollection(_ c: String) -> Bool { collections.contains(c) }

    static let opSizes = [256, 1024, 4096, 16_384, 65_536]
    static let opOverhead = 1 + 24 + 16
    static let maxSignedOp = 65_536 - opOverhead - 4
    static let segment = 65_536
    static let maxSegments = 1023
    static let maxSignedSnapshot = 131_072
    static let maxSnapshotCiphertext = 64 << 20
    static let maxPoints = 1000

    static func collectionKey(ark: Data, accountId: Data, epoch: UInt64, collection: String) -> Data {
        CloudCrypto.hkdf(ark, salt: accountId + CloudBytes.u64(epoch), info: "koda-cloud/v1/collection-key/" + collection)
    }

    static func opAAD(accountId: Data, deviceId: Data, collection: String, seq: UInt64, epoch: UInt64) -> Data {
        CloudBytes.ctx("koda-cloud/v1/op-envelope") + accountId + deviceId + Data([UInt8(collection.utf8.count)]) + Data(collection.utf8)
            + CloudBytes.u64(seq) + CloudBytes.u64(epoch)
    }

    static func snapshotAAD(accountId: Data, deviceId: Data, collection: String, epoch: UInt64) -> Data {
        CloudBytes.ctx("koda-cloud/v1/snapshot-envelope") + accountId + deviceId + Data([UInt8(collection.utf8.count)]) + Data(collection.utf8)
            + CloudBytes.u64(epoch)
    }

    static func opHash(_ payload: Data) -> Data { CloudCrypto.hashCtx("koda-cloud/v1/op-hash", payload) }
    static func bodyHash(_ body: Data) -> Data { CloudCrypto.hashCtx("koda-cloud/v1/snapshot-body", body) }

    static func signed(_ payload: Data, _ signature: Data) -> Data { CloudPB.Enc().bytes(1, payload).bytes(2, signature).finish() }

    // MARK: Ops

    struct OpPayload: Sendable, Equatable {
        var accountId: Data
        var deviceId: Data
        var collection: String
        var seq: UInt64
        var epoch: UInt64
        var prevHash: Data?
        var chainSeq: UInt64
        var chainHash: Data
        var hlcMs: Int64
        var hlcCount: UInt32
        var seen: [CloudFeedPoint]
        var change: Data

        static let schema: [CloudPB.Field] = [.bytes(1, 16), .bytes(2, 16), .string(3, 32), .varint(4), .varint(5), .bytes(6, 32),
                                              .varint(7), .bytes(8, 32), .varint(9), .uint32(10), .repeated(11, 64, maxPoints), .bytes(12, maxSignedOp)]

        func encode() -> Data {
            var e = CloudPB.Enc().bytes(1, accountId).bytes(2, deviceId).string(3, collection).uint(4, seq).uint(5, epoch)
                .bytes(6, prevHash ?? Data()).uint(7, chainSeq).bytes(8, chainHash).int(9, hlcMs).uint(10, UInt64(hlcCount))
            for p in seen { e = e.bytes(11, p.encode()) }
            return e.bytes(12, change).finish()
        }

        static func decode(_ b: Data) throws -> OpPayload {
            let m = try CloudPB.decode(b, schema)
            let deviceId = try CloudBytes.id16(m.bytes(2), "id")
            let seq = m.u64(4)
            let prev = m.bytes(6)
            let prevHash: Data?
            if seq == 1 && prev.isEmpty { prevHash = nil }
            else if seq > 1 && prev.count == 32 { prevHash = prev }
            else { throw CloudError.malformed("prev_hash does not fit seq") }
            guard m.i64(9) >= 0 else { throw CloudError.malformed("negative clock") }
            guard validCollection(m.string(3)) else { throw CloudError.malformed("unknown collection") }
            return OpPayload(accountId: try CloudBytes.id16(m.bytes(1), "id"), deviceId: deviceId, collection: m.string(3), seq: seq,
                             epoch: m.u64(5), prevHash: prevHash, chainSeq: m.u64(7), chainHash: try CloudBytes.exact(m.bytes(8), 32, "chain_hash"),
                             hlcMs: m.i64(9), hlcCount: m.u32(10), seen: try CloudFeedPoint.list(m.all(11), writer: deviceId), change: m.bytes(12))
        }
    }

    static func sealOp(dskSeed: Data, ck: Data, op: OpPayload, nonce: Data = CloudBytes.random(24)) throws -> Data {
        guard validCollection(op.collection), op.seq != 0, op.seen.count <= maxPoints, (op.seq == 1) == (op.prevHash == nil) else {
            throw CloudError.malformed("op")
        }
        let payload = op.encode()
        let so = signed(payload, try CloudCrypto.sign(seed: dskSeed, context: CloudContext.op, message: payload))
        return try sealSignedOp(ck: ck, aad: opAAD(accountId: op.accountId, deviceId: op.deviceId, collection: op.collection, seq: op.seq, epoch: op.epoch),
                                signedOp: so, nonce: nonce)
    }

    static func sealSignedOp(ck: Data, aad: Data, signedOp: Data, nonce: Data) throws -> Data {
        guard signedOp.count <= maxSignedOp else { throw CloudError.malformed("op too large") }
        let need = opOverhead + 4 + signedOp.count
        let size = opSizes.first { $0 >= need }!
        var padded = Data(count: size - opOverhead)
        padded.replaceSubrange(0..<4, with: CloudBytes.u32(UInt32(signedOp.count)))
        padded.replaceSubrange(4..<(4 + signedOp.count), with: signedOp)
        return Data([1]) + nonce + (try CloudCrypto.xseal(key: ck, nonce: nonce, plaintext: padded, aad: aad))
    }

    /// Steps 1 to 4 of "Receiving an op": the op as written, its payload's exact bytes and signature.
    static func openOp(ark: (UInt64) -> Data?, accountId: Data, delivered d: CloudDelivered, ciphertext: Data) throws -> (OpPayload, Data, Data) {
        let ct = ciphertext.rebased
        guard opSizes.contains(ct.count), ct[0] == 1 else { throw CloudError.refused(step: 1, reason: "size or suite") }
        guard let ark = ark(d.epoch) else { throw CloudError.refused(step: 1, reason: "no ARK for the epoch") }
        let ck = collectionKey(ark: ark, accountId: accountId, epoch: d.epoch, collection: d.collection)
        let aad = opAAD(accountId: accountId, deviceId: d.deviceId, collection: d.collection, seq: d.seq, epoch: d.epoch)
        guard let padded = try? CloudCrypto.xopen(key: ck, nonce: ct[1..<25], sealed: ct[25...], aad: aad).rebased else {
            throw CloudError.refused(step: 2, reason: "does not open")
        }
        let len = Int(CloudBytes.readU32(padded, at: 0))
        guard len <= padded.count - 4 else { throw CloudError.refused(step: 3, reason: "length") }
        guard padded[(4 + len)...].allSatisfy({ $0 == 0 }) else { throw CloudError.refused(step: 3, reason: "padding not zero") }
        guard let so = try? CloudPB.decode(padded[4..<(4 + len)], [.bytes(1, maxSignedOp), .bytes(2, 64)]) else {
            throw CloudError.refused(step: 3, reason: "SignedOp")
        }
        let payload = so.bytes(1)
        guard let op = try? OpPayload.decode(payload) else { throw CloudError.refused(step: 3, reason: "OpPayload") }
        guard op.accountId == accountId, op.deviceId == d.deviceId, op.collection == d.collection, op.seq == d.seq, op.epoch == d.epoch else {
            throw CloudError.refused(step: 4, reason: "fields differ from the envelope's")
        }
        return (op, payload, so.bytes(2))
    }

    /// Step 5: the head the writer named is in the verified chain, the writer active there, and the
    /// epoch the chain's there. Returns the writer's DSK.
    static func chainCheck(_ chain: CloudChain, step: Int, deviceId: Data, chainSeq: UInt64, chainHash: Data, epoch: UInt64) throws -> Data {
        guard let h = chain.link(chainSeq)?.hash, CloudBytes.constantTimeEqual(h, chainHash) else {
            throw CloudError.refused(step: step, reason: "chain head is not in the verified chain")
        }
        guard let dsk = chain.activeDsk(chainSeq, deviceId) else { throw CloudError.refused(step: step, reason: "writer not active at its chain head") }
        guard chain.epochAt(chainSeq) == epoch else { throw CloudError.refused(step: step, reason: "epoch is not the chain's at its head") }
        return dsk
    }

    enum Received: Sendable { case applied(OpPayload, Data), waiting }

    static func receiveOp(ark: (UInt64) -> Data?, accountId: Data, chain: CloudChain, feeds: inout CloudFeeds,
                          delivered d: CloudDelivered, ciphertext: Data) throws -> Received {
        let (op, payload, signature) = try openOp(ark: ark, accountId: accountId, delivered: d, ciphertext: ciphertext)
        let dsk = try chainCheck(chain, step: 5, deviceId: d.deviceId, chainSeq: op.chainSeq, chainHash: op.chainHash, epoch: op.epoch)
        guard CloudCrypto.verify(publicKey: dsk, context: CloudContext.op, message: payload, signature: signature) else {
            throw CloudError.refused(step: 6, reason: "signature")
        }
        let last = feeds.last(d.deviceId, d.collection)
        let lastSeq = last?.seq ?? 0
        if op.seq > lastSeq + 1 { return .waiting }
        let continues: Bool
        if op.seq != lastSeq + 1 { continues = false }
        else {
            switch (op.prevHash, last?.hash) {
            case (nil, nil): continues = true
            case (let p?, let h?): continues = CloudBytes.constantTimeEqual(p, h)
            default: continues = false
            }
        }
        guard continues else { throw CloudError.refused(step: 7, reason: "does not continue its feed") }
        let hash = opHash(payload)
        feeds.set(d.deviceId, d.collection, op.seq, hash)
        return .applied(op, hash)
    }

    // MARK: Snapshots

    struct SnapshotPayload: Sendable, Equatable {
        var accountId: Data
        var deviceId: Data
        var collection: String
        var epoch: UInt64
        var chainSeq: UInt64
        var chainHash: Data
        var hlcMs: Int64
        var hlcCount: UInt32
        var heads: [CloudFeedPoint]
        var bodySize: UInt64
        var bodyHash: Data

        static let schema: [CloudPB.Field] = [.bytes(1, 16), .bytes(2, 16), .string(3, 32), .varint(4), .varint(5), .bytes(6, 32),
                                              .varint(7), .uint32(8), .repeated(9, 64, maxPoints), .varint(10), .bytes(11, 32)]

        func encode() -> Data {
            var e = CloudPB.Enc().bytes(1, accountId).bytes(2, deviceId).string(3, collection).uint(4, epoch).uint(5, chainSeq)
                .bytes(6, chainHash).int(7, hlcMs).uint(8, UInt64(hlcCount))
            for h in heads { e = e.bytes(9, h.encode()) }
            return e.uint(10, bodySize).bytes(11, bodyHash).finish()
        }

        static func decode(_ b: Data) throws -> SnapshotPayload {
            let m = try CloudPB.decode(b, schema)
            guard validCollection(m.string(3)), m.i64(7) >= 0 else { throw CloudError.malformed("snapshot payload") }
            return SnapshotPayload(accountId: try CloudBytes.id16(m.bytes(1), "id"), deviceId: try CloudBytes.id16(m.bytes(2), "id"),
                                   collection: m.string(3), epoch: m.u64(4), chainSeq: m.u64(5), chainHash: try CloudBytes.exact(m.bytes(6), 32, "chain_hash"),
                                   hlcMs: m.i64(7), hlcCount: m.u32(8), heads: try CloudFeedPoint.list(m.all(9), writer: nil),
                                   bodySize: m.u64(10), bodyHash: try CloudBytes.exact(m.bytes(11), 32, "body_hash"))
        }
    }

    static func snapshotPlainSize(_ n: Int) -> Int? {
        if let s = opSizes.first(where: { $0 >= n }) { return s }
        let s = (n + segment - 1) / segment * segment
        return s <= maxSegments * segment ? s : nil
    }

    static func segmentNonce(_ i: Int, last: Bool) -> Data {
        var n = Data(count: 24)
        n.replaceSubrange(15..<23, with: CloudBytes.u64(UInt64(i)))
        n[23] = last ? 1 : 0
        return n
    }

    static func snapshotKey(ck: Data, salt: Data) -> Data { CloudCrypto.hkdf(ck, salt: salt, info: "koda-cloud/v1/snapshot-key") }

    static func sealSnapshot(dskSeed: Data, ck: Data, snapshot: SnapshotPayload, body: Data, salt: Data = CloudBytes.random(32)) throws -> Data {
        guard validCollection(snapshot.collection), snapshot.heads.count <= maxPoints else { throw CloudError.malformed("snapshot") }
        var snap = snapshot
        snap.bodySize = UInt64(body.count)
        snap.bodyHash = bodyHash(body)
        let payload = snap.encode()
        let ss = signed(payload, try CloudCrypto.sign(seed: dskSeed, context: CloudContext.snapshot, message: payload))
        guard ss.count <= maxSignedSnapshot else { throw CloudError.malformed("snapshot header too large") }
        let n = 4 + ss.count + body.count
        guard let size = snapshotPlainSize(n) else { throw CloudError.malformed("snapshot too large") }
        var plain = Data(count: size)
        plain.replaceSubrange(0..<4, with: CloudBytes.u32(UInt32(ss.count)))
        plain.replaceSubrange(4..<(4 + ss.count), with: ss)
        plain.replaceSubrange((4 + ss.count)..<n, with: body)
        let aad = snapshotAAD(accountId: snap.accountId, deviceId: snap.deviceId, collection: snap.collection, epoch: snap.epoch)
        return try sealSegments(ck: ck, salt: salt, aad: aad, plain: plain)
    }

    static func sealSegments(ck: Data, salt: Data, aad: Data, plain: Data) throws -> Data {
        let key = snapshotKey(ck: ck, salt: salt)
        let count = max((plain.count + segment - 1) / segment, 1)
        var out = Data([1]) + salt
        let p = plain.rebased
        for i in 0..<count {
            let chunk = p[(i * segment)..<min((i + 1) * segment, p.count)]
            out += try CloudCrypto.xseal(key: key, nonce: segmentNonce(i, last: i == count - 1), plaintext: chunk, aad: aad)
        }
        return out
    }

    static func receiveSnapshot(ark: (UInt64) -> Data?, accountId: Data, chain: CloudChain, delivered d: CloudDelivered,
                                listedHeads: [(Data, UInt64)], ciphertext: Data) throws -> (SnapshotPayload, Data) {
        let ct = ciphertext.rebased
        let full = segment + 16
        guard ct.count >= 33 + 17, ct.count <= maxSnapshotCiphertext, ct[0] == 1 else { throw CloudError.refused(step: 1, reason: "size or suite") }
        let tail = (ct.count - 33) % full
        if tail != 0 && tail < 17 { throw CloudError.refused(step: 1, reason: "not whole segments") }
        guard let ark = ark(d.epoch) else { throw CloudError.refused(step: 1, reason: "no ARK for the epoch") }
        let ck = collectionKey(ark: ark, accountId: accountId, epoch: d.epoch, collection: d.collection)
        let key = snapshotKey(ck: ck, salt: ct[1..<33])
        let aad = snapshotAAD(accountId: accountId, deviceId: d.deviceId, collection: d.collection, epoch: d.epoch)
        var plain = Data()
        let body = ct[33...].rebased
        let count = (body.count + full - 1) / full
        for i in 0..<count {
            let seg = body[(i * full)..<min((i + 1) * full, body.count)]
            guard let pt = try? CloudCrypto.xopen(key: key, nonce: segmentNonce(i, last: i == count - 1), sealed: seg, aad: aad) else {
                throw CloudError.refused(step: 2, reason: "a segment does not open")
            }
            plain += pt
        }
        guard plain.count >= 4 else { throw CloudError.refused(step: 3, reason: "header length") }
        let len = Int(CloudBytes.readU32(plain, at: 0))
        guard len <= maxSignedSnapshot, len <= plain.count - 4 else { throw CloudError.refused(step: 3, reason: "header length") }
        guard let ss = try? CloudPB.decode(plain[4..<(4 + len)], [.bytes(1, maxSignedSnapshot), .bytes(2, 64)]) else {
            throw CloudError.refused(step: 3, reason: "SignedSnapshot")
        }
        let payload = ss.bytes(1)
        guard let snap = try? SnapshotPayload.decode(payload) else { throw CloudError.refused(step: 3, reason: "SnapshotPayload") }
        let rest = plain[(4 + len)...].rebased
        guard snap.bodySize <= UInt64(rest.count) else { throw CloudError.refused(step: 3, reason: "body size") }
        let size = Int(snap.bodySize)
        guard rest[size...].allSatisfy({ $0 == 0 }) else { throw CloudError.refused(step: 3, reason: "padding not zero") }
        let bodyBytes = rest[0..<size].rebased
        guard CloudBytes.constantTimeEqual(bodyHash(bodyBytes), snap.bodyHash) else { throw CloudError.refused(step: 3, reason: "body hash") }
        guard snap.accountId == accountId, snap.deviceId == d.deviceId, snap.collection == d.collection, snap.epoch == d.epoch else {
            throw CloudError.refused(step: 4, reason: "fields differ from the listing's")
        }
        let same = snap.heads.count == listedHeads.count
            && snap.heads.allSatisfy { h in listedHeads.contains { $0.0 == h.deviceId && $0.1 == h.seq } }
        guard same else { throw CloudError.refused(step: 4, reason: "heads differ from the listing's") }
        let dsk = try chainCheck(chain, step: 4, deviceId: d.deviceId, chainSeq: snap.chainSeq, chainHash: snap.chainHash, epoch: snap.epoch)
        guard CloudCrypto.verify(publicKey: dsk, context: CloudContext.snapshot, message: payload, signature: ss.bytes(2)) else {
            throw CloudError.refused(step: 4, reason: "signature")
        }
        return (snap, bodyBytes)
    }
}

/// The last op applied of every feed: `(device, collection) -> (seq, op hash)`.
nonisolated struct CloudFeeds: Sendable, Codable, Equatable {
    struct Head: Sendable, Codable, Equatable { var device: String; var collection: String; var seq: UInt64; var hash: String }
    private(set) var heads: [String: Head] = [:]

    private static func key(_ d: Data, _ c: String) -> String { CloudBytes.hex(d) + "|" + c }

    func last(_ device: Data, _ collection: String) -> (seq: UInt64, hash: Data)? {
        guard let h = heads[Self.key(device, collection)] else { return nil }
        return (h.seq, CloudBytes.unhex(h.hash) ?? Data())
    }

    mutating func set(_ device: Data, _ collection: String, _ seq: UInt64, _ hash: Data) {
        heads[Self.key(device, collection)] = Head(device: CloudBytes.hex(device), collection: collection, seq: seq, hash: CloudBytes.hex(hash))
    }

    /// Sorted as the Rust client sorts `(device, collection, seq, hash)`.
    var entries: [(device: Data, collection: String, seq: UInt64, hash: Data)] {
        heads.values.sorted { ($0.device, $0.collection) < ($1.device, $1.collection) }
            .map { (CloudBytes.unhex($0.device) ?? Data(), $0.collection, $0.seq, CloudBytes.unhex($0.hash) ?? Data()) }
    }

    mutating func restore(_ collection: String, _ points: [CloudFeedPoint]) {
        for p in points { set(p.deviceId, collection, p.seq, p.opHash) }
    }
}

/// Key updates (keys.md).
nonisolated enum CloudKeyUpdates {
    static let info = "koda-cloud/v1/key-update"
    static let maxSealed = 512

    static func aad(accountId: Data, seq: UInt64, deviceId: Data) -> Data { accountId + CloudBytes.u64(seq) + deviceId }

    private static func movesTo(_ l: CloudLink) -> (UInt64, Data?)? {
        switch l.body {
        case .removeDevice(_, let e, let aik): (e, aik)
        case .rotateEpoch(let e): (e, nil)
        default: nil
        }
    }

    /// One update per device active after `link`, sealed to its DXK and signed by the AIK in force
    /// after it.
    static func seal(chain: CloudChain, link: CloudLink, ark: Data, signerSeed: Data) throws -> [(deviceId: Data, sealed: Data)] {
        guard let (epoch, newAik) = movesTo(link) else { throw CloudError.conflict("the link changes no secrets") }
        var after = chain
        try after.append(payload: link.payload, signature: link.signature)
        guard try CloudCrypto.publicKey(seed: signerSeed) == after.aik else { throw CloudError.badKey("not the AIK in force after the link") }
        let aikSeed = newAik != nil ? signerSeed : Data()
        return try after.activeDevices.map { d in
            let contents = CloudPB.Enc().bytes(1, chain.accountId).uint(2, link.seq).bytes(3, link.hash).bytes(4, d.device.id)
                .uint(5, epoch).bytes(6, ark).bytes(7, aikSeed).finish()
            let sig = try CloudCrypto.sign(seed: signerSeed, context: CloudContext.keyUpdate, message: contents)
            let signed = CloudPB.Enc().bytes(1, contents).bytes(2, sig).finish()
            let sealed = try CloudCrypto.hpkeSeal(to: d.device.dxk, info: info, aad: aad(accountId: chain.accountId, seq: link.seq, deviceId: d.device.id), plaintext: signed)
            guard sealed.count <= maxSealed else { throw CloudError.malformed("key update too large") }
            return (d.device.id, sealed)
        }
    }

    static func open(chain: CloudChain, deviceId: Data, dxkPrivate: Data, seq: UInt64, sealed: Data, newestEpoch: UInt64) throws -> (epoch: UInt64, ark: Data, aikSeed: Data?) {
        let accountId = chain.accountId
        guard sealed.count >= 48, sealed.count <= maxSealed else { throw CloudError.refused(step: 1, reason: "size") }
        guard let signed = try? CloudCrypto.hpkeOpen(privateKey: dxkPrivate, info: info, aad: aad(accountId: accountId, seq: seq, deviceId: deviceId), sealed: sealed) else {
            throw CloudError.refused(step: 1, reason: "does not open")
        }
        guard let s = try? CloudPB.decode(signed, [.bytes(1, 256), .bytes(2, 64)]) else { throw CloudError.refused(step: 2, reason: "SignedKeyUpdate") }
        let contents = s.bytes(1)
        guard let c = try? CloudPB.decode(contents, [.bytes(1, 16), .varint(2), .bytes(3, 32), .bytes(4, 16), .varint(5), .bytes(6, 32), .bytes(7, 32)]) else {
            throw CloudError.refused(step: 2, reason: "KeyUpdateContents")
        }
        guard c.bytes(1) == accountId, c.u64(2) == seq, c.bytes(4) == deviceId else { throw CloudError.refused(step: 3, reason: "not for this device and link") }
        guard let link = chain.link(seq) else { throw CloudError.refused(step: 3, reason: "no link at seq") }
        guard let (epoch, newAik) = movesTo(link) else { throw CloudError.refused(step: 3, reason: "the link changes no secrets") }
        guard CloudBytes.constantTimeEqual(c.bytes(3), link.hash) else { throw CloudError.refused(step: 3, reason: "another link") }
        guard let signer = chain.aikAfter(seq) else { throw CloudError.conflict("no AIK after the link") }
        guard CloudCrypto.verify(publicKey: signer, context: CloudContext.keyUpdate, message: contents, signature: s.bytes(2)) else {
            throw CloudError.refused(step: 4, reason: "signature")
        }
        guard c.u64(5) == epoch, epoch == newestEpoch + 1 else { throw CloudError.refused(step: 5, reason: "epoch") }
        guard c.bytes(6).count == 32 else { throw CloudError.refused(step: 5, reason: "ark size") }
        var aikSeed: Data?
        if let newAik {
            guard c.bytes(7).count == 32 else { throw CloudError.refused(step: 5, reason: "a removal without its AIK") }
            guard (try? CloudCrypto.publicKey(seed: c.bytes(7))) == newAik else { throw CloudError.refused(step: 5, reason: "aik seed is not the new AIK's") }
            aikSeed = c.bytes(7)
        } else if !c.bytes(7).isEmpty {
            throw CloudError.refused(step: 5, reason: "a rotation carries no AIK")
        }
        return (epoch, c.bytes(6), aikSeed)
    }

    enum Applied: Equatable, Sendable { case current, missing(UInt64) }

    static func apply(secrets: inout CloudSecrets, chain: CloudChain, deviceId: Data, dxkPrivate: Data, updates: [(UInt64, Data)]) throws -> Applied {
        for link in chain.links {
            guard let (epoch, _) = movesTo(link) else { continue }
            if epoch <= secrets.newestEpoch { continue }
            guard let sealed = updates.first(where: { $0.0 == link.seq })?.1 else { return .missing(link.seq) }
            let u = try open(chain: chain, deviceId: deviceId, dxkPrivate: dxkPrivate, seq: link.seq, sealed: sealed, newestEpoch: secrets.newestEpoch)
            secrets.epochs.append(u.ark)
            if let seed = u.aikSeed { secrets.aikSeed = seed }
        }
        guard secrets.newestEpoch == chain.epoch, try secrets.aikPublic() == chain.aik else { throw CloudError.conflict("the secrets are not the chain's") }
        return .current
    }
}

/// Recovery words and the bundle (recovery.md).
nonisolated enum CloudRecovery {
    static let bundleInfo = "koda-cloud/v1/recovery-bundle"
    static let maxWrapped = 64 * 1024

    static func words(_ rk: Data) -> String {
        let list = CloudWordList.words
        var bits = [UInt8](rk) + [CloudCrypto.sha256(rk)[0]]
        var out: [String] = []
        for i in 0..<24 {
            var index = 0
            for b in 0..<11 {
                let bit = i * 11 + b
                index = (index << 1) | Int((bits[bit / 8] >> UInt8(7 - bit % 8)) & 1)
            }
            out.append(list[index])
        }
        bits = []
        return out.joined(separator: " ")
    }

    static func key(fromWords words: String) throws -> Data {
        let list = CloudWordList.words
        let given = words.split(whereSeparator: { $0.isWhitespace }).map { $0.lowercased() }
        guard given.count == 24 else { throw CloudError.malformed("not 24 words") }
        var bits = [UInt8](repeating: 0, count: 33)
        for (i, w) in given.enumerated() {
            guard let index = CloudWordList.index[w] else { throw CloudError.malformed("not a recovery word") }
            _ = list
            for b in 0..<11 where (index >> (10 - b)) & 1 == 1 {
                let bit = i * 11 + b
                bits[bit / 8] |= 1 << UInt8(7 - bit % 8)
            }
        }
        let key = Data(bits[0..<32])
        guard CloudCrypto.sha256(key)[0] == bits[32] else { throw CloudError.malformed("recovery words checksum") }
        return key
    }

    static func signingSeed(_ rk: Data) -> Data { CloudCrypto.hkdf(rk, info: "koda-cloud/v1/recovery-signing-key") }
    static func sealingKey(_ rk: Data) -> Data { CloudCrypto.hkdf(rk, info: "koda-cloud/v1/recovery-sealing-key") }

    static func sealBundle(chain: CloudChain, secrets: CloudSecrets) throws -> Data {
        guard secrets.accountId == chain.accountId, try secrets.aikPublic() == chain.aik else { throw CloudError.conflict("the secrets are not of this chain's head") }
        let contents = CloudPB.Enc().bytes(1, secrets.accountId).uint(2, chain.headSeq).bytes(3, chain.headHash).bytes(4, secrets.encode()).finish()
        let sig = try CloudCrypto.sign(seed: secrets.aikSeed, context: CloudContext.recoveryBundle, message: contents)
        let bundle = CloudPB.Enc().bytes(1, contents).bytes(2, sig).finish()
        let out = try CloudCrypto.hpkeSeal(to: secrets.rxkPublic, info: bundleInfo, aad: secrets.accountId, plaintext: bundle)
        guard out.count <= maxWrapped else { throw CloudError.malformed("bundle too large") }
        return out
    }

    struct Opened: Sendable {
        var headSeq: UInt64
        var headHash: Data
        var secrets: CloudSecrets
        var contents: Data
        var signature: Data

        /// The bundle is trusted only through the chain.
        func check(_ chain: CloudChain) throws {
            let aik = try secrets.aikPublic()
            guard aik == chain.aik else { throw CloudError.conflict("the bundle's aik is not the one in force") }
            guard CloudCrypto.verify(publicKey: aik, context: CloudContext.recoveryBundle, message: contents, signature: signature) else {
                throw CloudError.badSignature("bundle signature")
            }
            guard let l = chain.link(headSeq), CloudBytes.constantTimeEqual(l.hash, headHash) else { throw CloudError.conflict("the bundle's head is not in the chain") }
        }
    }

    static func openBundle(rxk: Data, accountId: Data, wrapped: Data) throws -> Opened {
        guard wrapped.count >= 48, wrapped.count <= maxWrapped else { throw CloudError.malformed("wrapped bundle size") }
        guard let bundle = try? CloudCrypto.hpkeOpen(privateKey: rxk, info: bundleInfo, aad: accountId, sealed: wrapped) else {
            throw CloudError.badSignature("bundle does not open")
        }
        let b = try CloudPB.decode(bundle, [.bytes(1, maxWrapped), .bytes(2, 64)])
        let c = try CloudPB.decode(b.bytes(1), [.bytes(1, 16), .varint(2), .bytes(3, 32), .bytes(4, maxWrapped)])
        guard c.bytes(1) == accountId else { throw CloudError.conflict("bundle of another account") }
        let secrets = try CloudSecrets.decode(c.bytes(4))
        guard secrets.accountId == accountId else { throw CloudError.conflict("secrets of another account") }
        return Opened(headSeq: c.u64(2), headHash: try CloudBytes.exact(c.bytes(3), 32, "head hash"), secrets: secrets, contents: b.bytes(1), signature: b.bytes(2))
    }
}
