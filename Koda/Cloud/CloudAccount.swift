import Foundation

/// One device's Koda Cloud account, as koda-cloud's `client/src/account.rs` keeps it: its keys and
/// the account secrets (the keys file, kept in the Keychain), and the verified chain, feeds, waiting
/// ops and clock (the state file, nothing secret). It makes and checks every body it sends and
/// receives; `KodaCloud` does the networking.
nonisolated final class CloudAccount: @unchecked Sendable {
    static let clockLeewayMs: Int64 = 5 * 60 * 1000
    static let pushBytes = 900 * 1024
    static let pushOps = 500
    static let ackHeads = 2000
    static let maxKeptUpdates = 4000
    static let snapshotOps: UInt64 = 1000
    static let snapshotAgeMs: Int64 = 7 * 24 * 60 * 60 * 1000
    static let snapshotPart = 1 << 20

    // MARK: Keys (secret)

    struct Keys: Codable {
        var origin: String
        var accountId: String
        var deviceId: String
        var dskSeed: String
        var dxkPrivate: String
        var secrets: String?
    }

    // MARK: State (not secret)

    struct Pending: Codable { var collection: String; var seq: UInt64; var epoch: UInt64; var ciphertext: Data }
    struct Pulled: Codable { var deviceId: String; var collection: String; var seq: UInt64; var epoch: UInt64; var ciphertext: Data }
    struct Since: Codable { var ops: UInt64; var firstMs: Int64 }

    struct State: Codable {
        var chain: [[Data]] = []
        var feeds = CloudFeeds()
        var own: [String: CloudFeeds.Head] = [:]
        var pending: [Pending] = []
        var pulled: [Pulled] = []
        var acked: [String: UInt64] = [:]
        var clockMs: Int64 = 0
        var clockCount: UInt32 = 0
        var seenMs: Int64 = 0
        var cursor = ""
        var keyUpdates: [[String: Data]] = []
        var keyUpdatesAfter: UInt64 = 0
        var sinceSnapshot: [String: Since] = [:]
        var selfCounter: UInt64 = 0
        var selfSeen: [String: UInt64] = [:]
        var probe = false
        var lastPush = 0
    }

    let origin: String
    let sid: Data
    let accountId: Data
    let deviceId: Data
    let dskSeed: Data
    let dxkPrivate: Data
    private(set) var secrets: CloudSecrets?
    private(set) var chain: CloudChain?
    private(set) var state = State()
    var serverOffsetMs: Int64 = 0

    /// A link this device wrote, and the secrets it moves to, until the server has it.
    private var staged: (link: CloudLink, secrets: CloudSecrets?)?
    private var outgoing: (collection: String, ciphertext: Data)?
    private var incoming: (deviceId: Data, collection: String, epoch: UInt64, heads: [(Data, UInt64)], size: UInt64, parts: UInt32, data: Data)?
    private var replacing: CloudSecrets?

    init(origin: String, accountId: Data, deviceId: Data, dskSeed: Data, dxkPrivate: Data) {
        self.origin = origin
        self.sid = CloudAuth.serverId(origin)
        self.accountId = accountId
        self.deviceId = deviceId
        self.dskSeed = dskSeed
        self.dxkPrivate = dxkPrivate
    }

    var deviceHex: String { CloudBytes.hex(deviceId) }

    // MARK: Files

    var keys: Keys {
        Keys(origin: origin, accountId: CloudBytes.hex(accountId), deviceId: CloudBytes.hex(deviceId), dskSeed: CloudBytes.hex(dskSeed),
             dxkPrivate: CloudBytes.hex(dxkPrivate), secrets: secrets.map { CloudBytes.hex($0.encode()) })
    }

    func stateData() throws -> Data {
        var s = state
        s.chain = chain?.links.map { [$0.payload, $0.signature] } ?? []
        return try JSONEncoder().encode(s)
    }

    static func load(keys: Keys, state data: Data?) throws -> CloudAccount {
        guard let account = CloudBytes.unhex(keys.accountId), let device = CloudBytes.unhex(keys.deviceId),
              let dsk = CloudBytes.unhex(keys.dskSeed), let dxk = CloudBytes.unhex(keys.dxkPrivate) else { throw CloudError.malformed("keys file") }
        let a = CloudAccount(origin: keys.origin, accountId: account, deviceId: device, dskSeed: dsk, dxkPrivate: dxk)
        if let s = keys.secrets.flatMap(CloudBytes.unhex) { a.secrets = try CloudSecrets.decode(s) }
        if let data {
            let s = try JSONDecoder().decode(State.self, from: data)
            a.state = s
            if !s.chain.isEmpty {
                a.chain = try CloudChain.verify(accountId: account, links: s.chain.compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil })
            }
        }
        return a
    }

    // MARK: Making an account

    struct Created { var account: CloudAccount; var words: String; var body: Data }

    static func create(origin: String, name: String?, platform: String, nowMs: Int64) throws -> Created {
        let origin = try CloudAuth.canonicalOrigin(origin)
        let accountId = CloudBytes.random(16), deviceId = CloudBytes.random(16)
        let dsk = CloudCrypto.newSigningSeed(), dxk = CloudBytes.random(32), aik = CloudCrypto.newSigningSeed()
        let rk = CloudBytes.random(32)
        let rskPublic = try CloudCrypto.publicKey(seed: CloudRecovery.signingSeed(rk))
        let secrets = CloudSecrets(accountId: accountId, aikSeed: aik, axkPrivate: CloudBytes.random(32), epochs: [CloudBytes.random(32)],
                                   rxkPublic: try CloudCrypto.x25519Public(privateKey: CloudRecovery.sealingKey(rk)), rskPublic: rskPublic)
        let label = try name.map { try CloudLabel.seal(ark: secrets.epochs[0], accountId: accountId, epoch: 0, deviceId: deviceId, name: $0, platform: platform) } ?? Data()
        let entry = try CloudEntry.make(accountId: accountId, aikPublic: try CloudCrypto.publicKey(seed: aik), deviceId: deviceId, dskSeed: dsk,
                                        dxkPublic: try CloudCrypto.x25519Public(privateKey: dxk), sealedLabel: label)
        let g = try CloudChain.writeGenesis(accountId: accountId, aikSeed: aik, first: entry, createdMs: nowMs)
        let chain = try CloudChain.genesis(accountId: accountId, payload: g.payload, signature: g.signature)
        let wrapped = try CloudRecovery.sealBundle(chain: chain, secrets: secrets)
        let sid = CloudAuth.serverId(origin)
        let registration = try CloudCrypto.sign(seed: aik, context: CloudContext.registration,
                                                message: CloudAuth.registrationMessage(sid: sid, genesisHash: g.hash, recoveryPublic: rskPublic, wrapped: wrapped))
        let body = CloudPB.Enc().bytes(1, accountId).bytes(2, g.encoded).bytes(3, rskPublic).bytes(4, wrapped).bytes(6, registration).finish()
        let a = CloudAccount(origin: origin, accountId: accountId, deviceId: deviceId, dskSeed: dsk, dxkPrivate: dxk)
        a.secrets = secrets
        a.chain = chain
        return Created(account: a, words: CloudRecovery.words(rk), body: body)
    }

    func install(_ s: CloudSecrets) { secrets = s }
    func setChain(_ c: CloudChain) { chain = c }

    // MARK: Signing in

    var challengeBody: Data { CloudPB.Enc().bytes(1, deviceId).finish() }

    func sessionBody(challenge: Data) throws -> Data {
        let r = try CloudReply(challenge)
        let nonce = try CloudBytes.exact(r.bytes(1), 32, "nonce")
        guard r.bytes(3) == sid else { throw CloudError.conflict("the challenge is for another server") }
        let sig = try CloudCrypto.sign(seed: dskSeed, context: CloudContext.authSession,
                                       message: CloudAuth.sessionMessage(sid: sid, accountId: accountId, deviceId: deviceId, nonce: nonce))
        return CloudPB.Enc().bytes(1, deviceId).bytes(2, nonce).bytes(3, sig).finish()
    }

    static func readSession(_ body: Data) throws -> (token: String, expiresMs: Int64) {
        let r = try CloudReply(body)
        guard !r.string(1).isEmpty else { throw CloudError.malformed("no token") }
        return (r.string(1), r.i64(2))
    }

    // MARK: The chain and key updates

    var chainAfter: UInt64? { chain?.headSeq }

    /// Takes a page of `GET /v1/chain`; true when another page waits.
    func takeChainPage(_ body: Data) throws -> Bool {
        let r = try CloudReply(body)
        for l in r.all(1) {
            let link = try CloudReply(l)
            let (p, s) = (link.bytes(1), link.bytes(2))
            if var c = chain {
                let seq = (try? CloudReply(p).u64(3)) ?? 0
                if seq <= c.headSeq, c.link(seq)?.payload == p { continue }
                try c.append(payload: p, signature: s)
                chain = c
            } else {
                chain = try CloudChain.genesis(accountId: accountId, payload: p, signature: s)
            }
        }
        return r.u64(2) != 0
    }

    var keyUpdatesAfter: UInt64 { state.keyUpdatesAfter }

    func takeKeyUpdatesPage(_ body: Data) throws -> Bool {
        let r = try CloudReply(body)
        for u in r.all(1) {
            let x = try CloudReply(u)
            let seq = x.u64(1), sealed = x.bytes(2)
            guard !sealed.isEmpty, sealed.count <= CloudKeyUpdates.maxSealed else { throw CloudError.malformed("key update size") }
            if state.keyUpdates.contains(where: { $0["seq"].map { CloudBytes.readU64($0, at: 0) } == seq }) { continue }
            guard state.keyUpdates.count < Self.maxKeptUpdates else { throw CloudError.limitReached("key updates waiting") }
            state.keyUpdates.append(["seq": CloudBytes.u64(seq), "sealed": sealed])
            state.keyUpdatesAfter = max(state.keyUpdatesAfter, seq)
        }
        return r.u64(2) != 0
    }

    var fetchedKeyUpdates: [(UInt64, Data)] {
        state.keyUpdates.compactMap { u in
            guard let s = u["seq"], s.count == 8, let sealed = u["sealed"] else { return nil }
            return (CloudBytes.readU64(s, at: 0), sealed)
        }
    }

    enum KeyState: String { case current, missing, none }

    var keyState: KeyState {
        guard let s = secrets, let c = chain else { return .none }
        return s.newestEpoch == c.epoch && (try? s.aikPublic()) == c.aik ? .current : .missing
    }

    func applyKeyUpdates() throws -> KeyState {
        guard var s = secrets, let c = chain else { return .none }
        switch try CloudKeyUpdates.apply(secrets: &s, chain: c, deviceId: deviceId, dxkPrivate: dxkPrivate, updates: fetchedKeyUpdates) {
        case .current:
            secrets = s
            state.keyUpdates.removeAll { u in (u["seq"].map { CloudBytes.readU64($0, at: 0) } ?? 0) <= c.headSeq }
            return .current
        case .missing:
            return .missing
        }
    }

    private func current() throws -> (CloudChain, CloudSecrets) {
        guard let c = chain else { throw CloudError.malformed("no chain") }
        guard let s = secrets else { throw CloudError.malformed("no account secrets") }
        guard keyState == .current else { throw CloudError.conflict("take the key updates first") }
        return (c, s)
    }

    func ark(_ epoch: UInt64) -> Data? { secrets?.ark(epoch) }

    // MARK: Devices

    struct DeviceInfo: Identifiable, Equatable, Sendable {
        var id: String
        var name: String?
        var platform: String?
        var addedSeq: UInt64
        var addedMs: Int64
        var active: Bool
        var thisDevice: Bool
    }

    var devices: [DeviceInfo] {
        guard let c = chain else { return [] }
        return c.devices.map { d in
            let label = try? CloudLabel.open(ark: { self.ark($0) }, accountId: accountId, deviceId: d.device.id, sealed: d.sealedLabel)
            return DeviceInfo(id: CloudBytes.hex(d.device.id), name: label?.name, platform: label?.platform, addedSeq: d.addedSeq,
                              addedMs: c.link(d.addedSeq)?.createdMs ?? 0, active: d.removedSeq == nil, thisDevice: d.device.id == deviceId)
        }
    }

    // MARK: Changing the chain

    private func stage(_ link: CloudLink, signerSeed: Data, newAik: Bool) throws -> Data {
        let (c, s) = try current()
        let ark = CloudBytes.random(32)
        let updates = try CloudKeyUpdates.seal(chain: c, link: link, ark: ark, signerSeed: signerSeed)
        var next = s
        next.epochs.append(ark)
        if newAik { next.aikSeed = signerSeed }
        var after = c
        try after.append(payload: link.payload, signature: link.signature)
        let bundle = try CloudRecovery.sealBundle(chain: after, secrets: next)
        var body = CloudPB.Enc().bytes(1, link.encoded).bytes(2, bundle)
        for u in updates { body = body.bytes(3, CloudPB.Enc().bytes(1, u.deviceId).bytes(2, u.sealed).finish()) }
        staged = (link, next)
        return body.finish()
    }

    func removeDeviceBody(_ id: Data, nowMs: Int64) throws -> Data {
        let (c, s) = try current()
        let newAik = CloudCrypto.newSigningSeed()
        let link = try c.writeRemoveDevice(aikSeed: s.aikSeed, writer: deviceId, deviceId: id, newAikSeed: newAik, createdMs: nowMs)
        return try stage(link, signerSeed: newAik, newAik: true)
    }

    func rotateEpochBody(nowMs: Int64) throws -> Data {
        let (c, s) = try current()
        let link = try c.writeRotateEpoch(aikSeed: s.aikSeed, createdMs: nowMs)
        return try stage(link, signerSeed: s.aikSeed, newAik: false)
    }

    func renameBody(deviceId id: Data, name: String, platform: String, nowMs: Int64) throws -> Data {
        let (c, s) = try current()
        guard let ark = s.ark(c.epoch) else { throw CloudError.malformed("no key for the current epoch") }
        let sealed = try CloudLabel.seal(ark: ark, accountId: accountId, epoch: c.epoch, deviceId: id, name: name, platform: platform)
        let link = try c.writeRename(aikSeed: s.aikSeed, deviceId: id, sealedLabel: sealed, createdMs: nowMs)
        staged = (link, nil)
        return CloudPB.Enc().bytes(1, link.encoded).finish()
    }

    /// The server stored the staged link.
    func chainWritten() throws {
        guard let st = staged else { throw CloudError.malformed("no link is staged") }
        staged = nil
        guard var c = chain else { throw CloudError.malformed("no chain") }
        if let l = c.link(st.link.seq) {
            guard l.hash == st.link.hash else { throw CloudError.conflict("another link took the staged one's place") }
        } else {
            try c.append(payload: st.link.payload, signature: st.link.signature)
            chain = c
        }
        if let next = st.secrets, next.newestEpoch > (secrets?.newestEpoch ?? 0) { secrets = next }
    }

    func chainRefused() { staged = nil }

    /// Appends a link this device's pairing wrote (the `add_device` E appended).
    func takeLink(_ link: CloudLink) throws {
        guard var c = chain else { throw CloudError.malformed("no chain") }
        if c.link(link.seq)?.hash == link.hash { return }
        try c.append(payload: link.payload, signature: link.signature)
        chain = c
    }

    // MARK: Recovery words and deleting

    func replaceRecoveryBody() throws -> (words: String, body: Data) {
        let (c, s) = try current()
        let rk = CloudBytes.random(32)
        var next = s
        next.rxkPublic = try CloudCrypto.x25519Public(privateKey: CloudRecovery.sealingKey(rk))
        next.rskPublic = try CloudCrypto.publicKey(seed: CloudRecovery.signingSeed(rk))
        let bundle = try CloudRecovery.sealBundle(chain: c, secrets: next)
        let sig = try CloudCrypto.sign(seed: s.aikSeed, context: CloudContext.recoveryReplace,
                                       message: sid + accountId + s.rskPublic + next.rskPublic + CloudCrypto.sha256(bundle))
        replacing = next
        let body = CloudPB.Enc().bytes(1, s.rskPublic).bytes(2, next.rskPublic).bytes(3, bundle).bytes(4, sig).finish()
        return (CloudRecovery.words(rk), body)
    }

    func recoveryReplaced() { if let r = replacing { secrets = r; replacing = nil } }

    func deleteBody(challenge: Data) throws -> Data {
        let r = try CloudReply(challenge)
        let nonce = try CloudBytes.exact(r.bytes(1), 32, "nonce")
        guard r.bytes(3) == sid else { throw CloudError.conflict("the challenge is for another server") }
        let sig = try CloudCrypto.sign(seed: dskSeed, context: CloudContext.accountDelete, message: sid + accountId + deviceId + nonce)
        return CloudPB.Enc().bytes(1, nonce).bytes(2, sig).finish()
    }

    // MARK: Writing

    private func tick(_ nowMs: Int64) -> (Int64, UInt32) {
        let ms = max(nowMs, state.clockMs, state.seenMs)
        let count: UInt32 = ms == state.clockMs ? state.clockCount &+ 1 : 0
        state.clockMs = ms
        state.clockCount = count
        return (ms, count)
    }

    /// Writes one change as an op of this device's feed; its clock.
    @discardableResult
    func write(collection: String, change: Data, nowMs: Int64) throws -> CloudClock {
        guard CloudData.validCollection(collection) else { throw CloudError.malformed("collection") }
        guard let s = secrets else { throw CloudError.malformed("no account secrets") }
        guard let c = chain else { throw CloudError.malformed("no chain") }
        let epoch = c.epoch
        guard let ark = s.ark(epoch) else { throw CloudError.malformed("no key for the current epoch") }
        let ck = CloudData.collectionKey(ark: ark, accountId: accountId, epoch: epoch, collection: collection)
        let own = state.own[collection]
        let lastSeq = own?.seq ?? 0
        let seen = state.feeds.entries.filter { $0.collection == collection && $0.device != deviceId }.prefix(1000)
            .map { CloudFeedPoint(deviceId: $0.device, seq: $0.seq, opHash: $0.hash) }
        let (ms, count) = tick(nowMs)
        let op = CloudData.OpPayload(accountId: accountId, deviceId: deviceId, collection: collection, seq: lastSeq + 1, epoch: epoch,
                                     prevHash: lastSeq > 0 ? CloudBytes.unhex(own?.hash ?? "") : nil, chainSeq: c.headSeq, chainHash: c.headHash,
                                     hlcMs: ms, hlcCount: count, seen: Array(seen), change: change)
        let ct = try CloudData.sealOp(dskSeed: dskSeed, ck: ck, op: op)
        state.own[collection] = CloudFeeds.Head(device: deviceHex, collection: collection, seq: op.seq, hash: CloudBytes.hex(CloudData.opHash(op.encode())))
        state.pending.append(Pending(collection: collection, seq: op.seq, epoch: epoch, ciphertext: ct))
        countOp(collection, nowMs)
        return CloudClock(ms: ms, count: count, device: deviceHex)
    }

    /// The body of `POST /v1/sync/push` and how many ops it carries, or nil.
    func pushBody() -> (Data, Int)? {
        let limit = state.probe ? 1 : Self.pushOps
        var e = CloudPB.Enc()
        var n = 0, size = 0
        for p in state.pending {
            if n == limit || (n > 0 && size + p.ciphertext.count > Self.pushBytes) { break }
            size += p.ciphertext.count + 32
            e = e.bytes(1, CloudPB.Enc().string(1, p.collection).uint(2, p.seq).uint(3, p.epoch).bytes(4, p.ciphertext).finish())
            n += 1
        }
        state.lastPush = n
        return n > 0 ? (e.finish(), n) : nil
    }

    func pushed(_ count: Int) { state.pending.removeFirst(min(count, state.pending.count)) }
    var pendingCount: Int { state.pending.count }

    /// After `stale_epoch` (keys.md): true when the waiting ops were written again under the new
    /// epoch, false when the next pushes go one op at a time to find the first not stored.
    func pushStale() throws -> Bool {
        if state.probe || state.lastPush <= 1 {
            if state.pending.first?.epoch == chain?.epoch { throw CloudError.conflict("fetch the chain and the key updates first") }
            try reseal()
            state.probe = false
            return true
        }
        state.probe = true
        return false
    }

    private func reseal() throws {
        let (c, s) = try current()
        let epoch = c.epoch
        guard let ark = s.ark(epoch) else { throw CloudError.malformed("no key for the current epoch") }
        var rewritten: [String: Data] = [:]
        var out: [Pending] = []
        for p in state.pending {
            if p.epoch == epoch && rewritten[p.collection] == nil { out.append(p); continue }
            var (old, _, _) = try CloudData.openOp(ark: { s.ark($0) }, accountId: accountId,
                                                   delivered: CloudDelivered(deviceId: deviceId, collection: p.collection, seq: p.seq, epoch: p.epoch), ciphertext: p.ciphertext)
            old.epoch = epoch
            old.chainSeq = c.headSeq
            old.chainHash = c.headHash
            if let h = rewritten[p.collection] { old.prevHash = h }
            let ck = CloudData.collectionKey(ark: ark, accountId: accountId, epoch: epoch, collection: p.collection)
            let ct = try CloudData.sealOp(dskSeed: dskSeed, ck: ck, op: old)
            rewritten[p.collection] = CloudData.opHash(old.encode())
            out.append(Pending(collection: p.collection, seq: p.seq, epoch: epoch, ciphertext: ct))
        }
        for (coll, h) in rewritten { state.own[coll]?.hash = CloudBytes.hex(h) }
        state.pending = out
    }

    // MARK: Pulling

    var cursor: String { state.cursor }

    struct Pulls {
        var changes: [CloudChange] = []
        var hasMore = false
        var needChain = false
        var refused = 0
    }

    func takePull(_ body: Data, nowMs: Int64) throws -> Pulls {
        let r = try CloudReply(body)
        for o in r.all(1) {
            let x = try CloudReply(o)
            state.pulled.append(Pulled(deviceId: CloudBytes.hex(x.bytes(1)), collection: x.string(2), seq: x.u64(3), epoch: x.u64(4), ciphertext: x.bytes(5)))
        }
        if !r.string(2).isEmpty { state.cursor = r.string(2) }
        var out = retry(nowMs: nowMs)
        out.hasMore = r.u64(3) != 0
        return out
    }

    /// Applies what was pulled and can be applied now: ops in feed order, waiting ones kept.
    func retry(nowMs: Int64) -> Pulls {
        var out = Pulls()
        guard let s = secrets, let c = chain else { out.needChain = chain == nil; return out }
        var counted: [String] = []
        while true {
            var progressed = false
            var keep: [Pulled] = []
            for p in state.pulled {
                guard let device = CloudBytes.unhex(p.deviceId), device.count == 16 else { out.refused += 1; continue }
                if let last = state.feeds.last(device, p.collection), last.seq >= p.seq { continue }
                let d = CloudDelivered(deviceId: device, collection: p.collection, seq: p.seq, epoch: p.epoch)
                do {
                    switch try CloudData.receiveOp(ark: { s.ark($0) }, accountId: accountId, chain: c, feeds: &state.feeds, delivered: d, ciphertext: p.ciphertext) {
                    case .applied(let op, _):
                        progressed = true
                        counted.append(op.collection)
                        state.seenMs = max(state.seenMs, min(op.hlcMs, nowMs + Self.clockLeewayMs))
                        out.changes.append(CloudChange(collection: op.collection, clock: CloudClock(ms: op.hlcMs, count: op.hlcCount, device: p.deviceId), change: op.change))
                    case .waiting:
                        keep.append(p)
                    }
                } catch CloudError.refused(let step, let reason) {
                    if step == 5 { out.needChain = true; keep.append(p) }
                    else if step == 1 && reason.contains("ARK") { keep.append(p) }
                    else { out.refused += 1 }
                } catch {
                    out.refused += 1
                }
            }
            state.pulled = keep
            if !progressed { break }
        }
        for coll in counted { countOp(coll, nowMs) }
        return out
    }

    func ackBody() -> Data? {
        var e = CloudPB.Enc()
        var n = 0
        for f in state.feeds.entries {
            if let a = state.acked[CloudBytes.hex(f.device) + "|" + f.collection], a >= f.seq { continue }
            if n == Self.ackHeads { break }
            e = e.bytes(1, CloudPB.Enc().bytes(1, f.device).string(2, f.collection).uint(3, f.seq).finish())
            n += 1
        }
        return n > 0 ? e.finish() : nil
    }

    func acked() { for f in state.feeds.entries { state.acked[CloudBytes.hex(f.device) + "|" + f.collection] = f.seq } }

    // MARK: Snapshots

    private func countOp(_ collection: String, _ nowMs: Int64) {
        var s = state.sinceSnapshot[collection] ?? Since(ops: 0, firstMs: nowMs)
        s.ops += 1
        state.sinceSnapshot[collection] = s
    }

    func snapshotDue(nowMs: Int64) -> [String] {
        state.sinceSnapshot.filter { $0.value.ops >= Self.snapshotOps || ($0.value.ops > 0 && nowMs - $0.value.firstMs >= Self.snapshotAgeMs) }
            .map(\.key).sorted()
    }

    /// The body of `POST /v1/sync/snapshots`; the ciphertext waits for its parts.
    func snapshotBody(collection: String, body: Data, nowMs: Int64) throws -> (Data, Int) {
        guard CloudData.validCollection(collection) else { throw CloudError.malformed("collection") }
        guard !state.pending.contains(where: { $0.collection == collection }) else { throw CloudError.conflict("push the collection's waiting ops first") }
        var heads = state.feeds.entries.filter { $0.collection == collection && $0.device != deviceId }
            .map { CloudFeedPoint(deviceId: $0.device, seq: $0.seq, opHash: $0.hash) }
        if let own = state.own[collection], let h = CloudBytes.unhex(own.hash) { heads.append(CloudFeedPoint(deviceId: deviceId, seq: own.seq, opHash: h)) }
        guard !heads.isEmpty else { throw CloudError.conflict("nothing to snapshot") }
        guard heads.count <= CloudData.maxPoints else { throw CloudError.limitReached("snapshot heads") }
        let (c, s) = try current()
        guard let ark = s.ark(c.epoch) else { throw CloudError.malformed("no key for the current epoch") }
        let ck = CloudData.collectionKey(ark: ark, accountId: accountId, epoch: c.epoch, collection: collection)
        let (ms, count) = tick(nowMs)
        let snap = CloudData.SnapshotPayload(accountId: accountId, deviceId: deviceId, collection: collection, epoch: c.epoch, chainSeq: c.headSeq,
                                             chainHash: c.headHash, hlcMs: ms, hlcCount: count, heads: heads, bodySize: 0, bodyHash: Data(count: 32))
        let ct = try CloudData.sealSnapshot(dskSeed: dskSeed, ck: ck, snapshot: snap, body: body)
        let parts = (ct.count + Self.snapshotPart - 1) / Self.snapshotPart
        var e = CloudPB.Enc().string(1, collection).uint(2, c.epoch)
        for h in heads { e = e.bytes(3, CloudPB.Enc().bytes(1, h.deviceId).string(2, collection).uint(3, h.seq).finish()) }
        outgoing = (collection, ct)
        return (e.uint(4, UInt64(ct.count)).uint(5, UInt64(parts)).finish(), parts)
    }

    func snapshotPart(_ n: Int) throws -> Data {
        guard let o = outgoing, n >= 1 else { throw CloudError.malformed("part") }
        let start = (n - 1) * Self.snapshotPart
        guard start < o.ciphertext.count else { throw CloudError.malformed("part") }
        let part = o.ciphertext.rebased[start..<min(start + Self.snapshotPart, o.ciphertext.count)]
        return CloudPB.Enc().bytes(1, part).finish()
    }

    func snapshotUploaded() { if let o = outgoing { state.sinceSnapshot[o.collection] = nil; outgoing = nil } }

    /// The current snapshot of `collection` from a listing, unless this device already applied ops
    /// of another device's feed of it.
    func snapshotPick(list: Data, collection: String) throws -> (id: Data, parts: Int)? {
        if state.feeds.entries.contains(where: { $0.collection == collection && $0.device != deviceId }) { return nil }
        let r = try CloudReply(list)
        for raw in r.all(1) {
            let s = try CloudReply(raw)
            guard s.string(3) == collection else { continue }
            let id = try CloudBytes.exact(s.bytes(1), 16, "snapshot id")
            let heads = try s.all(5).map { h -> (Data, UInt64) in
                let x = try CloudReply(h)
                return (try CloudBytes.exact(x.bytes(1), 16, "device id"), x.u64(3))
            }
            let size = s.u64(6), parts = s.u64(7)
            guard size > 0, size <= UInt64(CloudData.maxSnapshotCiphertext), parts > 0, parts <= 64 else { throw CloudError.malformed("snapshot listing") }
            incoming = (try CloudBytes.exact(s.bytes(2), 16, "device id"), collection, s.u64(4), heads, size, UInt32(parts), Data())
            return (id, Int(parts))
        }
        return nil
    }

    func snapshotTakePart(_ n: Int, body: Data) throws {
        guard var i = incoming else { throw CloudError.malformed("no snapshot is being restored") }
        let done = (i.data.count + Self.snapshotPart - 1) / Self.snapshotPart
        guard n == done + 1, n <= Int(i.parts) else { throw CloudError.malformed("snapshot part out of order") }
        let data = try CloudReply(body).bytes(1)
        guard !data.isEmpty, data.count <= Self.snapshotPart, UInt64(i.data.count + data.count) <= i.size else { throw CloudError.malformed("snapshot part size") }
        i.data += data
        incoming = i
    }

    func snapshotRestore() throws -> (collection: String, body: Data) {
        guard let i = incoming else { throw CloudError.malformed("no snapshot is being restored") }
        incoming = nil
        guard UInt64(i.data.count) == i.size else { throw CloudError.malformed("snapshot parts missing") }
        guard let s = secrets, let c = chain else { throw CloudError.malformed("no account secrets") }
        let (snap, body) = try CloudData.receiveSnapshot(ark: { s.ark($0) }, accountId: accountId, chain: c,
                                                         delivered: CloudDelivered(deviceId: i.deviceId, collection: i.collection, seq: 0, epoch: i.epoch),
                                                         listedHeads: i.heads, ciphertext: i.data)
        state.feeds.restore(i.collection, snap.heads)
        return (i.collection, body)
    }

    static func snapshotCreatedId(_ body: Data) throws -> (id: String, expiresMs: Int64) {
        let r = try CloudReply(body)
        return (CloudBytes.base32(try CloudBytes.exact(r.bytes(1), 16, "snapshot id")), r.i64(2))
    }

    // MARK: Live

    func serverNow(_ nowMs: Int64) -> Int64 { nowMs + serverOffsetMs }

    func sealSelf(_ body: CloudLiveCore.Body, nowMs: Int64) throws -> Data {
        let (c, s) = try current()
        guard let ark = s.ark(c.epoch) else { throw CloudError.malformed("no key for the epoch") }
        let pk = CloudLiveCore.presenceKey(ark: ark, accountId: accountId, epoch: c.epoch)
        let counter = CloudLiveCore.nextCounter(last: state.selfCounter, unixMs: nowMs)
        let msg = CloudLiveCore.SelfPayload(accountId: accountId, deviceId: deviceId, epoch: c.epoch, chainSeq: c.headSeq, chainHash: c.headHash,
                                            counter: counter, sentMs: max(serverNow(nowMs), 0), body: body)
        let ct = try CloudLiveCore.sealSelf(dskSeed: dskSeed, pk: pk, message: msg)
        state.selfCounter = counter
        return ct
    }

    func openSelf(from: Data, ciphertext: Data, nowMs: Int64) throws -> CloudLiveCore.SelfPayload {
        let (c, s) = try current()
        let key = CloudBytes.hex(from)
        let r = CloudLiveCore.Receiver(me: deviceId, head: c.headSeq, lastCounter: state.selfSeen[key] ?? 0, nowServerMs: serverNow(nowMs))
        let msg = try CloudLiveCore.receiveSelf(ark: { s.ark($0) }, accountId: accountId, chain: c, receiver: r, from: from, ciphertext: ciphertext)
        if state.selfSeen.count < 1000 || state.selfSeen[key] != nil { state.selfSeen[key] = msg.counter }
        return msg
    }
}

/// An op's clock, ordered `(hlc_ms, hlc_count, device_id)` as data.md orders ops.
nonisolated struct CloudClock: Codable, Comparable, Hashable, Sendable {
    var ms: Int64
    var count: UInt32
    var device: String

    static func < (a: CloudClock, b: CloudClock) -> Bool {
        (a.ms, a.count, a.device) < (b.ms, b.count, b.device)
    }
}

/// A change another device made, verified and in feed order.
nonisolated struct CloudChange: Sendable {
    var collection: String
    var clock: CloudClock
    var change: Data
}

/// What `GET /v1/account` says (`read_usage`).
nonisolated struct CloudPlan: Codable, Equatable, Sendable {
    var plan: String
    var deviceLimit: UInt64
    var restoreDays: UInt64
    var syncBytesLimit: UInt64
    var blobBytesLimit: UInt64
    var devices: UInt64
    var syncBytes: UInt64
    var blobBytes: UInt64
    var readOnly: Bool
    /// Every active device and when it last signed in (0: never).
    var seen: [String: Int64]

    static func read(_ body: Data) throws -> CloudPlan {
        let r = try CloudReply(body)
        let limits = try CloudReply(r.bytes(3)), usage = try CloudReply(r.bytes(4))
        let sightings = r.all(8)
        guard sightings.count <= 1000 else { throw CloudError.malformed("too many devices") }
        var seen: [String: Int64] = [:]
        for s in sightings {
            let x = try CloudReply(s)
            seen[CloudBytes.hex(try CloudBytes.exact(x.bytes(1), 16, "device id"))] = max(x.i64(2), 0)
        }
        return CloudPlan(plan: r.string(2), deviceLimit: limits.u64(1), restoreDays: limits.u64(2), syncBytesLimit: limits.u64(8),
                         blobBytesLimit: limits.u64(3), devices: usage.u64(1), syncBytes: usage.u64(3), blobBytes: usage.u64(2),
                         readOnly: r.u64(7) != 0, seen: seen)
    }
}
