import Foundation

/// The pairing exchange (pairing.md, "The exchange"), both sides, as koda-cloud's
/// `core/src/pairing.rs` and `pairing/session.rs` run it. Each device takes the first message of
/// each step and nothing later; anything out of order ends the attempt.
nonisolated enum CloudPairing {
    static let attemptMs: Int64 = 10 * 60 * 1000
    static let maxBody = 69_632
    static let secretsInfo = "koda-cloud/v1/pair-secrets"

    static func hash(_ x: Data) -> Data { CloudCrypto.sha256(x) }
    static func commitment(_ offer: Data) -> Data { CloudCrypto.hashCtx("koda-cloud/v1/pair-commit", offer) }

    static func transcript(sid: Data, mailbox: Data, commitment: Data, eE: Data, hA: Data, hN: Data) -> Data {
        CloudCrypto.hashCtx("koda-cloud/v1/pair-transcript", sid, mailbox, commitment, eE, hA, hN)
    }

    static func digits(_ t: Data) -> String {
        let d = CloudCrypto.hkdf(t, info: "koda-cloud/v1/pair-digits", count: 8)
        return String(format: "%06llu", CloudBytes.readU64(d, at: 0) % 1_000_000)
    }

    static func pairingKey(shared: Data, transcript: Data) -> Data { CloudCrypto.hkdf(shared, salt: transcript, info: "koda-cloud/v1/pair-key") }

    static func bindingTag(k: Data, mailbox: Data, hN: Data, hA: Data, keys: Data, signature: Data) -> Data {
        CloudCrypto.hmac(k, "koda-cloud/v1/pair-binding", mailbox, hN, hA, hash(keys), hash(signature))
    }

    static func confirm(k: Data, mailbox: Data, hN: Data, hA: Data, linkHash: Data, sealed: Data) -> Data {
        CloudCrypto.hmac(k, "koda-cloud/v1/pair-confirm", mailbox, hN, hA, linkHash, hash(sealed))
    }

    static func finishedTag(k: Data, mailbox: Data, hN: Data, linkHash: Data) -> Data {
        CloudCrypto.hmac(k, "koda-cloud/v1/pair-finished", mailbox, hN, linkHash)
    }

    static func checkTag(_ received: Data, _ expected: Data) throws {
        guard CloudBytes.constantTimeEqual(received, expected) else { throw CloudError.badSignature("tag") }
    }

    static func sealSecrets(eN: Data, mailbox: Data, hN: Data, secrets: Data) throws -> Data {
        try CloudCrypto.hpkeSeal(to: eN, info: secretsInfo, aad: mailbox + hN, plaintext: secrets)
    }

    static func openSecrets(eNPrivate: Data, mailbox: Data, hN: Data, sealed: Data) throws -> Data {
        guard sealed.count >= 48 else { throw CloudError.malformed("sealed secrets too short") }
        do { return try CloudCrypto.hpkeOpen(privateKey: eNPrivate, info: secretsInfo, aad: mailbox + hN, sealed: sealed) }
        catch { throw CloudError.badSignature("sealed secrets do not open") }
    }

    // MARK: Messages

    enum Step: Equatable, Sendable {
        case commitment(Data)
        case keyShare(eE: Data, statement: Data)
        case deviceOffer(Data)
        case deviceBinding(keys: Data, signature: Data, tag: Data)
        case accountSecrets(linkHash: Data, sealed: Data, confirm: Data)
        case finished(Data)

        static func decode(_ body: Data) throws -> Step {
            guard body.count <= maxBody else { throw CloudError.malformed("body too large") }
            let m = try CloudPB.decode(body, [.bytes(1, 1024), .bytes(2, 64), .bytes(3, 1024), .bytes(5, 4096), .bytes(6, maxBody), .bytes(7, 64)])
            let present = [UInt32](arrayLiteral: 1, 2, 3, 5, 6, 7).filter { m.has($0) }
            guard present.count == 1 else { throw CloudError.malformed("not exactly one step") }
            let inner = m.bytes(present[0])
            switch present[0] {
            case 2:
                return .commitment(try CloudBytes.exact(try CloudPB.decode(inner, [.bytes(1, 32)]).bytes(1), 32, "commitment"))
            case 3:
                let s = try CloudPB.decode(inner, [.bytes(1, 32), .bytes(2, 256)])
                let eE = try CloudBytes.exact(s.bytes(1), 32, "e_E")
                _ = try CloudCrypto.checkX25519(eE)
                return .keyShare(eE: eE, statement: s.bytes(2))
            case 1:
                return .deviceOffer(try CloudPB.decode(inner, [.bytes(1, 512)]).bytes(1))
            case 5:
                let s = try CloudPB.decode(inner, [.bytes(1, 2048), .bytes(2, 32)])
                let e = try CloudPB.decode(s.bytes(1), [.bytes(1, 1024), .bytes(2, 64)])
                return .deviceBinding(keys: e.bytes(1), signature: e.bytes(2), tag: try CloudBytes.exact(s.bytes(2), 32, "binding tag"))
            case 6:
                let s = try CloudPB.decode(inner, [.bytes(1, 32), .bytes(2, maxBody), .bytes(3, 32)])
                return .accountSecrets(linkHash: try CloudBytes.exact(s.bytes(1), 32, "link_hash"), sealed: s.bytes(2),
                                       confirm: try CloudBytes.exact(s.bytes(3), 32, "confirm"))
            default:
                return .finished(try CloudBytes.exact(try CloudPB.decode(inner, [.bytes(1, 32)]).bytes(1), 32, "finished tag"))
            }
        }

        func encode() -> Data {
            let (arm, inner): (UInt32, Data)
            switch self {
            case .commitment(let c): (arm, inner) = (2, CloudPB.Enc().bytes(1, c).finish())
            case .keyShare(let e, let s): (arm, inner) = (3, CloudPB.Enc().bytes(1, e).bytes(2, s).finish())
            case .deviceOffer(let o): (arm, inner) = (1, CloudPB.Enc().bytes(1, o).finish())
            case .deviceBinding(let k, let s, let t):
                let entry = CloudPB.Enc().bytes(1, k).bytes(2, s).finish()
                (arm, inner) = (5, CloudPB.Enc().bytes(1, entry).bytes(2, t).finish())
            case .accountSecrets(let l, let s, let c): (arm, inner) = (6, CloudPB.Enc().bytes(1, l).bytes(2, s).bytes(3, c).finish())
            case .finished(let t): (arm, inner) = (7, CloudPB.Enc().bytes(1, t).finish())
            }
            return CloudPB.Enc().bytes(arm, inner).finish()
        }
    }

    struct DeviceOffer: Equatable, Sendable {
        var deviceId: Data, dskPublic: Data, dxkPublic: Data, eN: Data, nonce: Data

        func encode() -> Data { CloudPB.Enc().bytes(1, deviceId).bytes(2, dskPublic).bytes(3, dxkPublic).bytes(4, eN).bytes(5, nonce).finish() }

        static func decode(_ b: Data) throws -> DeviceOffer {
            let m = try CloudPB.decode(b, [.bytes(1, 16), .bytes(2, 32), .bytes(3, 32), .bytes(4, 32), .bytes(5, 32)])
            let o = DeviceOffer(deviceId: try CloudBytes.id16(m.bytes(1), "device id"), dskPublic: try CloudBytes.exact(m.bytes(2), 32, "dsk"),
                                dxkPublic: try CloudBytes.exact(m.bytes(3), 32, "dxk"), eN: try CloudBytes.exact(m.bytes(4), 32, "e_N"),
                                nonce: try CloudBytes.exact(m.bytes(5), 32, "nonce"))
            _ = try CloudCrypto.checkEd25519(o.dskPublic)
            _ = try CloudCrypto.checkX25519(o.dxkPublic)
            _ = try CloudCrypto.checkX25519(o.eN)
            return o
        }
    }

    struct AccountStatement: Equatable, Sendable {
        var accountId: Data, aikPublic: Data, headSeq: UInt64, headHash: Data

        init(accountId: Data, aikPublic: Data, headSeq: UInt64, headHash: Data) {
            self.accountId = accountId; self.aikPublic = aikPublic; self.headSeq = headSeq; self.headHash = headHash
        }

        init(chain: CloudChain) { self.init(accountId: chain.accountId, aikPublic: chain.aik, headSeq: chain.headSeq, headHash: chain.headHash) }

        func encode() -> Data { CloudPB.Enc().bytes(1, accountId).bytes(2, aikPublic).uint(3, headSeq).bytes(4, headHash).finish() }

        static func decode(_ b: Data) throws -> AccountStatement {
            let m = try CloudPB.decode(b, [.bytes(1, 16), .bytes(2, 32), .varint(3), .bytes(4, 32)])
            guard m.bytes(1).count == 16 else { throw CloudError.malformed("account id") }
            let a = AccountStatement(accountId: m.bytes(1), aikPublic: try CloudBytes.exact(m.bytes(2), 32, "aik"), headSeq: m.u64(3),
                                     headHash: try CloudBytes.exact(m.bytes(4), 32, "head hash"))
            _ = try CloudCrypto.checkEd25519(a.aikPublic)
            return a
        }
    }

    /// N's checks of the chain after step 5.
    static func checkJoined(chain: CloudChain, statement a: AccountStatement, linkHash: Data, keys: Data, signature: Data, newestEpoch: UInt64) throws {
        guard chain.accountId == a.accountId else { throw CloudError.conflict("another account") }
        guard let head = chain.link(a.headSeq) else { throw CloudError.conflict("the stated head is not in the chain") }
        guard CloudBytes.constantTimeEqual(head.hash, a.headHash), chain.aikAfter(a.headSeq) == a.aikPublic else {
            throw CloudError.conflict("the chain differs from the statement")
        }
        let seq = a.headSeq + 1
        guard let added = chain.link(seq) else { throw CloudError.conflict("no link after the stated head") }
        guard CloudBytes.constantTimeEqual(added.hash, linkHash), chain.aikSigning(seq) == a.aikPublic else {
            throw CloudError.conflict("the link adding this device is not the one confirmed")
        }
        guard case .addDevice(let device) = added.body else { throw CloudError.conflict("the link after the stated head adds no device") }
        guard device.deviceKeys == keys, device.deviceSignature == signature else { throw CloudError.conflict("the link adds another entry") }
        if chain.device(device.id)?.removedSeq != nil { throw CloudError.conflict("this device was removed") }
        guard chain.epochAt(seq) == newestEpoch else { throw CloudError.conflict("the secrets are not of the chain's epoch") }
    }

    // MARK: The QR code

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// `koda-cloud://pair?v=1&s=<origin>&m=<mailbox id>`.
    static func link(origin: String, mailbox: Data) -> String {
        let s = origin.addingPercentEncoding(withAllowedCharacters: unreserved) ?? origin
        return "koda-cloud://pair?v=1&s=\(s)&m=\(CloudBytes.base32(mailbox))"
    }

    /// Exactly the three parameters, once each.
    static func readLink(_ link: String) throws -> (origin: String, mailbox: Data) {
        guard link.hasPrefix("koda-cloud://pair?") else { throw CloudError.malformed("not a pairing code") }
        let query = link.dropFirst("koda-cloud://pair?".count)
        var v: String?, s: String?, m: String?
        for part in query.split(separator: "&", omittingEmptySubsequences: false) {
            guard let eq = part.firstIndex(of: "=") else { throw CloudError.malformed("pairing code") }
            let key = part[..<eq], value = String(part[part.index(after: eq)...])
            switch key {
            case "v": guard v == nil else { throw CloudError.malformed("pairing code") }; v = value
            case "s": guard s == nil else { throw CloudError.malformed("pairing code") }; s = value
            case "m": guard m == nil else { throw CloudError.malformed("pairing code") }; m = value
            default: throw CloudError.malformed("pairing code")
            }
        }
        guard v == "1" else { throw CloudError.malformed("pairing code version") }
        guard let s, let origin = s.removingPercentEncoding else { throw CloudError.malformed("pairing code") }
        guard let m, let id = CloudBytes.unbase32(m), id.count == 16 else { throw CloudError.malformed("mailbox id") }
        return (try CloudAuth.canonicalOrigin(origin), id)
    }
}

/// What a step asks the app to do.
nonisolated enum CloudPairOutput: Sendable {
    case post(seq: UInt32, body: Data)
    case showDigits(String)
    case append(CloudLink)
    case fetchChain(accountId: Data)
    case install(CloudSecrets)
    case done
}

/// The new device N.
nonisolated struct CloudNewDevice: Sendable {
    private enum State: Sendable {
        case awaitKeyShare(eN: Data)
        case awaitConfirm(eN: Data, a: CloudPairing.AccountStatement, hA: Data, k: Data)
        case awaitSecrets(eN: Data, a: CloudPairing.AccountStatement, hA: Data, k: Data, entry: CloudEntry)
        case awaitChain(a: CloudPairing.AccountStatement, k: Data, entry: CloudEntry, linkHash: Data, secrets: CloudSecrets)
        case awaitInstall(k: Data, linkHash: Data)
        case finished(body: Data)
    }

    let sid: Data, mailbox: Data, deadline: Int64
    let offer: CloudPairing.DeviceOffer
    let mN: Data, hN: Data, c: Data
    private var state: State?

    static func start(sid: Data, mailbox: Data, deviceId: Data, dskPublic: Data, dxkPublic: Data, nowMs: Int64,
                      eNPrivate: Data = CloudBytes.random(32), nonce: Data = CloudBytes.random(32)) throws -> (CloudNewDevice, [CloudPairOutput]) {
        let mN = CloudPairing.DeviceOffer(deviceId: deviceId, dskPublic: dskPublic, dxkPublic: dxkPublic,
                                         eN: try CloudCrypto.x25519Public(privateKey: eNPrivate), nonce: nonce).encode()
        let offer = try CloudPairing.DeviceOffer.decode(mN)
        let c = CloudPairing.commitment(mN)
        let n = CloudNewDevice(sid: sid, mailbox: mailbox, deadline: nowMs + CloudPairing.attemptMs, offer: offer, mN: mN,
                               hN: CloudPairing.hash(mN), c: c, state: .awaitKeyShare(eN: eNPrivate))
        return (n, [.post(seq: 1, body: CloudPairing.Step.commitment(c).encode())])
    }

    private mutating func take(_ now: Int64) throws -> State {
        guard let s = state else { throw CloudError.ended("the attempt has ended") }
        state = nil
        guard now < deadline else { throw CloudError.ended("the attempt has expired") }
        return s
    }

    private static let outOfOrder = CloudError.ended("a message or action out of order")

    mutating func receive(_ body: Data, nowMs: Int64) throws -> [CloudPairOutput] {
        let s = try take(nowMs)
        switch (s, try CloudPairing.Step.decode(body)) {
        case (.awaitKeyShare(let eN), .keyShare(let eE, let statement)):
            let a = try CloudPairing.AccountStatement.decode(statement)
            let hA = CloudPairing.hash(statement)
            let t = CloudPairing.transcript(sid: sid, mailbox: mailbox, commitment: c, eE: eE, hA: hA, hN: hN)
            let shared = try CloudCrypto.x25519(privateKey: eN, publicKey: eE)
            state = .awaitConfirm(eN: eN, a: a, hA: hA, k: CloudPairing.pairingKey(shared: shared, transcript: t))
            return [.post(seq: 2, body: CloudPairing.Step.deviceOffer(mN).encode()), .showDigits(CloudPairing.digits(t))]
        case (.awaitSecrets(let eN, let a, let hA, let k, let entry), .accountSecrets(let linkHash, let sealed, let tag)):
            try CloudPairing.checkTag(tag, CloudPairing.confirm(k: k, mailbox: mailbox, hN: hN, hA: hA, linkHash: linkHash, sealed: sealed))
            let opened = try CloudPairing.openSecrets(eNPrivate: eN, mailbox: mailbox, hN: hN, sealed: sealed)
            let secrets = try CloudSecrets.decode(opened)
            guard secrets.accountId == a.accountId else { throw CloudError.conflict("secrets of another account") }
            guard try secrets.aikPublic() == a.aikPublic else { throw CloudError.conflict("secrets of another aik") }
            state = .awaitChain(a: a, k: k, entry: entry, linkHash: linkHash, secrets: secrets)
            return [.fetchChain(accountId: a.accountId)]
        default:
            throw Self.outOfOrder
        }
    }

    /// The person confirmed the digits here: post the binding.
    mutating func confirm(dskSeed: Data, nowMs: Int64) throws -> [CloudPairOutput] {
        guard case .awaitConfirm(let eN, let a, let hA, let k) = try take(nowMs) else { throw Self.outOfOrder }
        guard try CloudCrypto.publicKey(seed: dskSeed) == offer.dskPublic else { throw CloudError.badKey("not the dsk in the offer") }
        let entry = try CloudEntry.make(accountId: a.accountId, aikPublic: a.aikPublic, deviceId: offer.deviceId, dskSeed: dskSeed,
                                        dxkPublic: offer.dxkPublic, sealedLabel: Data())
        let tag = CloudPairing.bindingTag(k: k, mailbox: mailbox, hN: hN, hA: hA, keys: entry.deviceKeys, signature: entry.deviceSignature)
        state = .awaitSecrets(eN: eN, a: a, hA: hA, k: k, entry: entry)
        return [.post(seq: 3, body: CloudPairing.Step.deviceBinding(keys: entry.deviceKeys, signature: entry.deviceSignature, tag: tag).encode())]
    }

    /// The chain is fetched and the key updates with it: check the link adding this device.
    mutating func chainFetched(chain: CloudChain, dxkPrivate: Data, updates: [(UInt64, Data)], nowMs: Int64) throws -> [CloudPairOutput] {
        guard case .awaitChain(let a, let k, let entry, let linkHash, var secrets) = try take(nowMs) else { throw Self.outOfOrder }
        try CloudPairing.checkJoined(chain: chain, statement: a, linkHash: linkHash, keys: entry.deviceKeys, signature: entry.deviceSignature,
                                     newestEpoch: secrets.newestEpoch)
        guard try CloudCrypto.x25519Public(privateKey: dxkPrivate) == offer.dxkPublic else { throw CloudError.badKey("not this device's DXK") }
        guard try CloudKeyUpdates.apply(secrets: &secrets, chain: chain, deviceId: offer.deviceId, dxkPrivate: dxkPrivate, updates: updates) == .current else {
            throw CloudError.conflict("a key update of the account is missing")
        }
        state = .awaitInstall(k: k, linkHash: linkHash)
        return [.install(secrets)]
    }

    mutating func installed(nowMs: Int64) throws -> [CloudPairOutput] {
        guard case .awaitInstall(let k, let linkHash) = try take(nowMs) else { throw Self.outOfOrder }
        let body = CloudPairing.Step.finished(CloudPairing.finishedTag(k: k, mailbox: mailbox, hN: hN, linkHash: linkHash)).encode()
        state = .finished(body: body)
        return [.post(seq: 4, body: body)]
    }

    func finishedPost(nowMs: Int64) -> CloudPairOutput? {
        if case .finished(let body)? = state, nowMs < deadline { return .post(seq: 4, body: body) }
        return nil
    }

    mutating func cancel() { state = nil }
    var isEnded: Bool { state == nil }
}

/// The existing device E.
nonisolated struct CloudExistingDevice: Sendable {
    private enum State: Sendable {
        case awaitCommitment(eE: Data)
        case awaitOffer(eE: Data, c: Data)
        case awaitBinding(offer: CloudPairing.DeviceOffer, hN: Data, k: Data, confirmed: Bool, entry: CloudEntry?)
        case awaitAppend(offer: CloudPairing.DeviceOffer, hN: Data, k: Data, linkHash: Data)
        case awaitFinished(hN: Data, k: Data, linkHash: Data)
        case done
    }

    let sid: Data, mailbox: Data, deadline: Int64
    let chain: CloudChain
    private var secrets: CloudSecrets?
    let statement: Data, hA: Data, eEPublic: Data
    private(set) var unconfirmed: Data?
    private var state: State?

    static func start(sid: Data, mailbox: Data, chain: CloudChain, secrets: CloudSecrets, nowMs: Int64,
                      eEPrivate: Data = CloudBytes.random(32)) throws -> CloudExistingDevice {
        guard secrets.accountId == chain.accountId, try secrets.aikPublic() == chain.aik, secrets.newestEpoch == chain.epoch else {
            throw CloudError.conflict("the secrets are not of this chain's head")
        }
        let statement = CloudPairing.AccountStatement(chain: chain).encode()
        return CloudExistingDevice(sid: sid, mailbox: mailbox, deadline: nowMs + CloudPairing.attemptMs, chain: chain, secrets: secrets,
                                   statement: statement, hA: CloudPairing.hash(statement), eEPublic: try CloudCrypto.x25519Public(privateKey: eEPrivate),
                                   unconfirmed: nil, state: .awaitCommitment(eE: eEPrivate))
    }

    private mutating func take(_ now: Int64) throws -> State {
        guard let s = state else { throw CloudError.ended("the attempt has ended") }
        state = nil
        guard now < deadline else { throw CloudError.ended("the attempt has expired") }
        return s
    }

    private static let outOfOrder = CloudError.ended("a message or action out of order")

    mutating func receive(_ body: Data, nowMs: Int64) throws -> [CloudPairOutput] {
        let s = try take(nowMs)
        switch (s, try CloudPairing.Step.decode(body)) {
        case (.awaitCommitment(let eE), .commitment(let c)):
            state = .awaitOffer(eE: eE, c: c)
            return [.post(seq: 1, body: CloudPairing.Step.keyShare(eE: eEPublic, statement: statement).encode())]
        case (.awaitOffer(let eE, let c), .deviceOffer(let mN)):
            guard CloudBytes.constantTimeEqual(c, CloudPairing.commitment(mN)) else { throw CloudError.badSignature("offer does not match the commitment") }
            let offer = try CloudPairing.DeviceOffer.decode(mN)
            let hN = CloudPairing.hash(mN)
            let t = CloudPairing.transcript(sid: sid, mailbox: mailbox, commitment: c, eE: eEPublic, hA: hA, hN: hN)
            let shared = try CloudCrypto.x25519(privateKey: eE, publicKey: offer.eN)
            state = .awaitBinding(offer: offer, hN: hN, k: CloudPairing.pairingKey(shared: shared, transcript: t), confirmed: false, entry: nil)
            return [.showDigits(CloudPairing.digits(t))]
        case (.awaitBinding(let offer, let hN, let k, let confirmed, nil), .deviceBinding(let keys, let signature, let tag)):
            try CloudPairing.checkTag(tag, CloudPairing.bindingTag(k: k, mailbox: mailbox, hN: hN, hA: hA, keys: keys, signature: signature))
            let expected = CloudPB.Enc().bytes(1, offer.deviceId).bytes(2, offer.dskPublic).bytes(3, offer.dxkPublic).finish()
            guard keys == expected else { throw CloudError.conflict("the entry is not the offer's keys") }
            let entry = try CloudEntry.fromParts(keys, signature)
            if confirmed { return try add(offer: offer, hN: hN, k: k, entry: entry, nowMs: nowMs) }
            state = .awaitBinding(offer: offer, hN: hN, k: k, confirmed: false, entry: entry)
            return []
        case (.awaitFinished(let hN, let k, let linkHash), .finished(let tag)):
            try CloudPairing.checkTag(tag, CloudPairing.finishedTag(k: k, mailbox: mailbox, hN: hN, linkHash: linkHash))
            unconfirmed = nil
            state = .done
            return [.done]
        default:
            throw Self.outOfOrder
        }
    }

    mutating func confirm(nowMs: Int64) throws -> [CloudPairOutput] {
        guard case .awaitBinding(let offer, let hN, let k, false, let entry) = try take(nowMs) else { throw Self.outOfOrder }
        if let entry { return try add(offer: offer, hN: hN, k: k, entry: entry, nowMs: nowMs) }
        state = .awaitBinding(offer: offer, hN: hN, k: k, confirmed: true, entry: nil)
        return []
    }

    private mutating func add(offer: CloudPairing.DeviceOffer, hN: Data, k: Data, entry: CloudEntry, nowMs: Int64) throws -> [CloudPairOutput] {
        guard let secrets else { throw Self.outOfOrder }
        let link = try chain.writeAddDevice(aikSeed: secrets.aikSeed, entry: entry, createdMs: nowMs)
        state = .awaitAppend(offer: offer, hN: hN, k: k, linkHash: link.hash)
        return [.append(link)]
    }

    mutating func appended(nowMs: Int64) throws -> [CloudPairOutput] {
        guard case .awaitAppend(let offer, let hN, let k, let linkHash) = try take(nowMs) else { throw Self.outOfOrder }
        unconfirmed = offer.deviceId
        guard let s = secrets else { throw Self.outOfOrder }
        secrets = nil
        let sealed = try CloudPairing.sealSecrets(eN: offer.eN, mailbox: mailbox, hN: hN, secrets: s.encode())
        let tag = CloudPairing.confirm(k: k, mailbox: mailbox, hN: hN, hA: hA, linkHash: linkHash, sealed: sealed)
        state = .awaitFinished(hN: hN, k: k, linkHash: linkHash)
        return [.post(seq: 2, body: CloudPairing.Step.accountSecrets(linkHash: linkHash, sealed: sealed, confirm: tag).encode())]
    }

    mutating func cancel() { state = nil }
    var isDone: Bool { if case .done? = state { return true }; return false }
}
