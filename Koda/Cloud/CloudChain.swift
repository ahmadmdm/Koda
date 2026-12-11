import Foundation

/// The signing contexts of signatures.md.
nonisolated enum CloudContext {
    static let chainLink = "koda-cloud/v1/chain-link"
    static let chainLinkHash = "koda-cloud/v1/chain-link-hash"
    static let deviceBinding = "koda-cloud/v1/device-binding"
    static let authSession = "koda-cloud/v1/auth-session"
    static let registration = "koda-cloud/v1/registration"
    static let aikHandover = "koda-cloud/v1/aik-handover"
    static let aikPossession = "koda-cloud/v1/aik-possession"
    static let recoverySession = "koda-cloud/v1/recovery-session"
    static let recoveryReplace = "koda-cloud/v1/recovery-replace"
    static let accountDelete = "koda-cloud/v1/account-delete"
    static let recoveryBundle = "koda-cloud/v1/recovery-bundle"
    static let keyUpdate = "koda-cloud/v1/key-update"
    static let op = "koda-cloud/v1/op"
    static let snapshot = "koda-cloud/v1/snapshot"
    static let selfMessage = "koda-cloud/v1/self"
}

/// auth.md: the server's identity and the session, registration and deletion messages.
nonisolated enum CloudAuth {
    /// The canonical origin of a server URL: lowercase scheme and host, the port only when it isn't
    /// the scheme's default, no path (`client/src/account.rs`, `canonical_origin`).
    static func canonicalOrigin(_ url: String) throws -> String {
        let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sep = url.range(of: "://") else { throw CloudError.malformed("server url") }
        let scheme = url[..<sep.lowerBound].lowercased()
        let rest = url[sep.upperBound...]
        let defaultPort: String
        switch scheme {
        case "https": defaultPort = "443"
        case "http": defaultPort = "80"
        default: throw CloudError.malformed("server url scheme")
        }
        let authority = String(rest.split(whereSeparator: { "/?#".contains($0) }).first ?? "")
        guard !authority.isEmpty, !authority.contains("@") else { throw CloudError.malformed("server url host") }
        let host: String
        let port: Substring?
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { throw CloudError.malformed("server url host") }
            host = "[" + authority[authority.index(after: authority.startIndex)..<close].lowercased() + "]"
            let after = authority[authority.index(after: close)...]
            port = after.hasPrefix(":") ? after.dropFirst() : nil
        } else if let colon = authority.lastIndex(of: ":") {
            host = authority[..<colon].lowercased()
            port = authority[authority.index(after: colon)...]
        } else {
            host = authority.lowercased()
            port = nil
        }
        guard let port else { return "\(scheme)://\(host)" }
        guard !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw CloudError.malformed("server url port") }
        var p = String(port.drop(while: { $0 == "0" }))
        if p.isEmpty { p = "" }
        return p == defaultPort ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(p)"
    }

    static func serverId(_ origin: String) -> Data { CloudCrypto.hashCtx("koda-cloud/v1/server-id", Data(origin.utf8)) }

    static func sessionMessage(sid: Data, accountId: Data, deviceId: Data, nonce: Data) -> Data { sid + accountId + deviceId + nonce }

    static func registrationMessage(sid: Data, genesisHash: Data, recoveryPublic: Data, wrapped: Data) -> Data {
        sid + genesisHash + recoveryPublic + CloudCrypto.sha256(wrapped)
    }
}

/// A device's keys in the chain.
nonisolated struct CloudDevice: Equatable, Sendable {
    var id: Data
    var dsk: Data
    var dxk: Data
    var deviceKeys: Data
    var deviceSignature: Data
}

nonisolated struct CloudDeviceRecord: Equatable, Sendable {
    var device: CloudDevice
    var addedSeq: UInt64
    var removedSeq: UInt64?
    var sealedLabel: Data

    func activeAt(_ seq: UInt64) -> Bool { addedSeq <= seq && (removedSeq.map { $0 > seq } ?? true) }
}

nonisolated enum CloudLinkBody: Equatable, Sendable {
    case genesis(aik: Data, device: CloudDevice)
    case addDevice(CloudDevice)
    case removeDevice(deviceId: Data, newEpoch: UInt64, newAik: Data)
    case rotateEpoch(UInt64)
    case renameDevice(deviceId: Data, sealedLabel: Data)
}

nonisolated struct CloudLink: Equatable, Sendable {
    var seq: UInt64
    var hash: Data
    var createdMs: Int64
    var body: CloudLinkBody
    var payload: Data
    var signature: Data

    /// `ChainLink{signed_payload, signature}`.
    var encoded: Data { CloudPB.Enc().bytes(1, payload).bytes(2, signature).finish() }
}

/// A device's entry: its keys and its binding signature.
nonisolated struct CloudEntry: Equatable, Sendable {
    var deviceKeys: Data
    var deviceSignature: Data

    var encoded: Data { CloudPB.Enc().bytes(1, deviceKeys).bytes(2, deviceSignature).finish() }

    static func make(accountId: Data, aikPublic: Data, deviceId: Data, dskSeed: Data, dxkPublic: Data, sealedLabel: Data) throws -> CloudEntry {
        let keys = CloudPB.Enc().bytes(1, deviceId).bytes(2, try CloudCrypto.publicKey(seed: dskSeed)).bytes(3, dxkPublic).bytes(4, sealedLabel).finish()
        let sig = try CloudCrypto.sign(seed: dskSeed, context: CloudContext.deviceBinding,
                                       message: CloudChain.bindingMessage(accountId: accountId, aik: aikPublic, deviceKeys: keys))
        let entry = CloudEntry(deviceKeys: keys, deviceSignature: sig)
        _ = try CloudChain.verifyDevice(accountId: accountId, aik: aikPublic, entry: entry.encoded)
        return entry
    }

    static func fromParts(_ keys: Data, _ signature: Data) throws -> CloudEntry {
        _ = try CloudPB.decode(keys, CloudChain.deviceKeysSchema)
        guard signature.count == 64 else { throw CloudError.malformed("device signature size") }
        return CloudEntry(deviceKeys: keys, deviceSignature: signature)
    }
}

/// The device chain (chain.md), verified from genesis.
nonisolated struct CloudChain: Sendable {
    static let maxPayload = 8 * 1024
    static let maxLinks: UInt64 = 10_000
    static let deviceKeysSchema: [CloudPB.Field] = [.bytes(1, 16), .bytes(2, 32), .bytes(3, 32), .bytes(4, 512)]
    static let deviceEntrySchema: [CloudPB.Field] = [.bytes(1, 1024), .bytes(2, 64)]
    static let genesisSchema: [CloudPB.Field] = [.bytes(1, 32), .bytes(2, 2048)]
    static let addDeviceSchema: [CloudPB.Field] = [.bytes(1, 2048)]
    static let removeDeviceSchema: [CloudPB.Field] = [.bytes(1, 16), .varint(2), .bytes(3, 32), .bytes(4, 64), .bytes(5, 64)]
    static let rotateEpochSchema: [CloudPB.Field] = [.varint(1)]
    static let renameDeviceSchema: [CloudPB.Field] = [.bytes(1, 16), .bytes(2, 512)]
    static let payloadSchema: [CloudPB.Field] = [.uint32(1), .bytes(2, 16), .varint(3), .bytes(4, 32), .varint(5),
                                                 .bytes(10, 4096), .bytes(11, 4096), .bytes(12, 256), .bytes(13, 32), .bytes(14, 1024)]

    let accountId: Data
    private(set) var links: [CloudLink] = []
    /// `(from seq, AIK)`: the AIK that signs links from that seq on.
    private(set) var aiks: [(UInt64, Data)] = []
    /// `(from seq, epoch)`.
    private(set) var epochs: [(UInt64, UInt64)] = []
    private(set) var devices: [CloudDeviceRecord] = []

    static func linkHash(_ payload: Data) -> Data { CloudCrypto.hashCtx(CloudContext.chainLinkHash, payload) }

    static func bindingMessage(accountId: Data, aik: Data, deviceKeys: Data) -> Data { accountId + aik + deviceKeys }

    static func handoverMessage(accountId: Data, seq: UInt64, prev: Data, old: Data, new: Data) -> Data {
        accountId + CloudBytes.u64(seq) + prev + old + new
    }

    private static func decodePayload(_ payload: Data) throws -> (CloudPB.Msg, UInt32) {
        let m = try CloudPB.decode(payload, payloadSchema)
        let bodies = [UInt32](arrayLiteral: 10, 11, 12, 13, 14).filter { m.has($0) }
        guard bodies.count == 1 else { throw CloudError.malformed("not exactly one body") }
        guard m.u32(1) == 1 else { throw CloudError.malformed("protocol version") }
        guard m.bytes(2).count == 16 else { throw CloudError.malformed("account id size") }
        return (m, bodies[0])
    }

    static func verifyDevice(accountId: Data, aik: Data, entry: Data) throws -> CloudDevice {
        let e = try CloudPB.decode(entry, deviceEntrySchema)
        let raw = e.bytes(1)
        let k = try CloudPB.decode(raw, deviceKeysSchema)
        let id = try CloudBytes.id16(k.bytes(1), "device id")
        let dsk = try CloudBytes.exact(k.bytes(2), 32, "dsk size")
        let dxk = try CloudBytes.exact(k.bytes(3), 32, "dxk size")
        guard (try? CloudCrypto.checkEd25519(dsk)) != nil else { throw CloudError.malformed("dsk") }
        guard (try? CloudCrypto.checkX25519(dxk)) != nil else { throw CloudError.malformed("dxk") }
        guard dsk != aik else { throw CloudError.malformed("dsk equals the aik") }
        guard CloudCrypto.verify(publicKey: dsk, context: CloudContext.deviceBinding,
                                 message: bindingMessage(accountId: accountId, aik: aik, deviceKeys: raw), signature: e.bytes(2)) else {
            throw CloudError.badSignature("device binding")
        }
        return CloudDevice(id: id, dsk: dsk, dxk: dxk, deviceKeys: raw, deviceSignature: e.bytes(2))
    }

    private static func checkEnvelope(_ payload: Data, _ signature: Data) throws {
        guard !payload.isEmpty, payload.count <= maxPayload else { throw CloudError.malformed("payload size") }
        guard signature.count == 64 else { throw CloudError.malformed("signature size") }
    }

    static func genesis(accountId: Data, payload: Data, signature: Data) throws -> CloudChain {
        try checkEnvelope(payload, signature)
        let (m, body) = try decodePayload(payload)
        guard body == 10 else { throw CloudError.malformed("not a genesis link") }
        guard m.u64(3) == 0, m.bytes(4).isEmpty else { throw CloudError.malformed("genesis seq or prev hash") }
        guard m.bytes(2) == accountId else { throw CloudError.malformed("account id") }
        let g = try CloudPB.decode(m.bytes(10), genesisSchema)
        let aik = try CloudBytes.exact(g.bytes(1), 32, "aik size")
        guard (try? CloudCrypto.checkEd25519(aik)) != nil else { throw CloudError.malformed("aik") }
        guard CloudCrypto.verify(publicKey: aik, context: CloudContext.chainLink, message: payload, signature: signature) else {
            throw CloudError.badSignature("genesis signature")
        }
        let device = try verifyDevice(accountId: accountId, aik: aik, entry: g.bytes(2))
        let label = try CloudPB.decode(device.deviceKeys, deviceKeysSchema).bytes(4)
        var c = CloudChain(accountId: Data(accountId))
        c.links = [CloudLink(seq: 0, hash: linkHash(payload), createdMs: m.i64(5), body: .genesis(aik: aik, device: device),
                             payload: Data(payload), signature: Data(signature))]
        c.aiks = [(0, aik)]
        c.epochs = [(0, 0)]
        c.devices = [CloudDeviceRecord(device: device, addedSeq: 0, removedSeq: nil, sealedLabel: label)]
        return c
    }

    private init(accountId: Data) { self.accountId = accountId }

    static func verify(accountId: Data, links: [(Data, Data)]) throws -> CloudChain {
        guard let first = links.first else { throw CloudError.malformed("no genesis") }
        var c = try genesis(accountId: accountId, payload: first.0, signature: first.1)
        for l in links.dropFirst() { try c.append(payload: l.0, signature: l.1) }
        return c
    }

    var headSeq: UInt64 { UInt64(links.count - 1) }
    var headHash: Data { links[links.count - 1].hash }
    var aik: Data { aiks[aiks.count - 1].1 }
    var epoch: UInt64 { epochs[epochs.count - 1].1 }

    func link(_ seq: UInt64) -> CloudLink? { seq < UInt64(links.count) ? links[Int(seq)] : nil }

    func aikSigning(_ seq: UInt64) -> Data? {
        guard seq <= headSeq + 1 else { return nil }
        return aiks.last(where: { $0.0 <= seq })?.1
    }

    func aikAfter(_ seq: UInt64) -> Data? { seq > headSeq ? nil : aikSigning(seq + 1) }

    func epochAt(_ seq: UInt64) -> UInt64? {
        guard seq <= headSeq else { return nil }
        return epochs.last(where: { $0.0 <= seq })?.1
    }

    var activeDevices: [CloudDeviceRecord] { devices.filter { $0.removedSeq == nil } }

    func device(_ id: Data) -> CloudDeviceRecord? { devices.first { $0.device.id == id } }

    /// The DSK of `id` if it is active at `seq`.
    func activeDsk(_ seq: UInt64, _ id: Data) -> Data? {
        guard seq <= headSeq, let d = device(id), d.activeAt(seq) else { return nil }
        return d.device.dsk
    }

    mutating func append(payload: Data, signature: Data) throws {
        let link = try check(payload: payload, signature: signature)
        apply(link)
    }

    func check(payload: Data, signature: Data) throws -> CloudLink {
        try Self.checkEnvelope(payload, signature)
        let aik = self.aik
        guard CloudCrypto.verify(publicKey: aik, context: CloudContext.chainLink, message: payload, signature: signature) else {
            throw CloudError.badSignature("link signature")
        }
        let (m, bodyNum) = try Self.decodePayload(payload)
        guard m.bytes(2) == accountId else { throw CloudError.conflict("account id") }
        let seq = m.u64(3)
        let head = headSeq
        guard seq > head else { throw CloudError.conflict("seq already taken") }
        guard seq == head + 1 else { throw CloudError.conflict("seq gap") }
        guard CloudBytes.constantTimeEqual(m.bytes(4), headHash) else { throw CloudError.conflict("prev hash") }
        if bodyNum != 12 && seq >= Self.maxLinks { throw CloudError.limitReached("chain_links") }
        let epoch = self.epoch
        let body: CloudLinkBody
        switch bodyNum {
        case 10:
            throw CloudError.conflict("second genesis")
        case 11:
            let a = try CloudPB.decode(m.bytes(11), Self.addDeviceSchema)
            let device = try Self.verifyDevice(accountId: accountId, aik: aik, entry: a.bytes(1))
            if devices.contains(where: { $0.device.id == device.id || $0.device.dsk == device.dsk || $0.device.dxk == device.dxk }) {
                throw CloudError.conflict("device id or key used before")
            }
            if aiks.contains(where: { $0.1 == device.dsk }) { throw CloudError.conflict("dsk was an aik of this account") }
            body = .addDevice(device)
        case 12:
            let r = try CloudPB.decode(m.bytes(12), Self.removeDeviceSchema)
            guard r.bytes(1).count == 16 else { throw CloudError.malformed("device id") }
            let deviceId = r.bytes(1)
            guard devices.contains(where: { $0.device.id == deviceId && $0.removedSeq == nil }) else { throw CloudError.conflict("device not active") }
            guard activeDevices.count > 1 else { throw CloudError.conflict("last device") }
            guard r.u64(2) == epoch + 1 else { throw CloudError.conflict("epoch") }
            let newAik = try CloudBytes.exact(r.bytes(3), 32, "new aik size")
            guard (try? CloudCrypto.checkEd25519(newAik)) != nil else { throw CloudError.malformed("new aik") }
            let statement = Self.handoverMessage(accountId: accountId, seq: seq, prev: headHash, old: aik, new: newAik)
            guard CloudCrypto.verify(publicKey: aik, context: CloudContext.aikHandover, message: statement, signature: r.bytes(4)) else {
                throw CloudError.badSignature("aik handover")
            }
            guard CloudCrypto.verify(publicKey: newAik, context: CloudContext.aikPossession, message: statement, signature: r.bytes(5)) else {
                throw CloudError.badSignature("aik possession")
            }
            if aiks.contains(where: { $0.1 == newAik }) { throw CloudError.conflict("aik used before") }
            if devices.contains(where: { $0.device.dsk == newAik }) { throw CloudError.conflict("aik is a device key") }
            body = .removeDevice(deviceId: deviceId, newEpoch: epoch + 1, newAik: newAik)
        case 13:
            let r = try CloudPB.decode(m.bytes(13), Self.rotateEpochSchema)
            guard r.u64(1) == epoch + 1 else { throw CloudError.conflict("epoch") }
            body = .rotateEpoch(epoch + 1)
        default:
            let r = try CloudPB.decode(m.bytes(14), Self.renameDeviceSchema)
            guard r.bytes(1).count == 16 else { throw CloudError.malformed("device id") }
            let deviceId = r.bytes(1)
            guard devices.contains(where: { $0.device.id == deviceId && $0.removedSeq == nil }) else { throw CloudError.conflict("device not active") }
            body = .renameDevice(deviceId: deviceId, sealedLabel: r.bytes(2))
        }
        return CloudLink(seq: seq, hash: Self.linkHash(payload), createdMs: m.i64(5), body: body, payload: Data(payload), signature: Data(signature))
    }

    private mutating func apply(_ link: CloudLink) {
        let seq = link.seq
        switch link.body {
        case .addDevice(let device):
            let label = (try? CloudPB.decode(device.deviceKeys, Self.deviceKeysSchema).bytes(4)) ?? Data()
            devices.append(CloudDeviceRecord(device: device, addedSeq: seq, removedSeq: nil, sealedLabel: label))
        case .removeDevice(let id, let newEpoch, let newAik):
            if let i = devices.firstIndex(where: { $0.device.id == id }) { devices[i].removedSeq = seq }
            epochs.append((seq, newEpoch))
            aiks.append((seq + 1, newAik))
        case .rotateEpoch(let e):
            epochs.append((seq, e))
        case .renameDevice(let id, let label):
            if let i = devices.firstIndex(where: { $0.device.id == id }) { devices[i].sealedLabel = label }
        case .genesis:
            break
        }
        links.append(link)
    }

    // MARK: Writing (chain/write.rs)

    private static func payload(accountId: Data, seq: UInt64, prev: Data, createdMs: Int64, body: UInt32, _ b: Data) -> Data {
        CloudPB.Enc().uint(1, 1).bytes(2, accountId).uint(3, seq).bytes(4, prev).int(5, createdMs).bytes(body, b).finish()
    }

    static func writeGenesis(accountId: Data, aikSeed: Data, first: CloudEntry, createdMs: Int64) throws -> CloudLink {
        let body = CloudPB.Enc().bytes(1, try CloudCrypto.publicKey(seed: aikSeed)).bytes(2, first.encoded).finish()
        let p = payload(accountId: accountId, seq: 0, prev: Data(), createdMs: createdMs, body: 10, body)
        let s = try CloudCrypto.sign(seed: aikSeed, context: CloudContext.chainLink, message: p)
        return try genesis(accountId: accountId, payload: p, signature: s).links[0]
    }

    func writeAddDevice(aikSeed: Data, entry: CloudEntry, createdMs: Int64) throws -> CloudLink {
        try signNext(aikSeed, createdMs, 11, CloudPB.Enc().bytes(1, entry.encoded).finish())
    }

    func writeRename(aikSeed: Data, deviceId: Data, sealedLabel: Data, createdMs: Int64) throws -> CloudLink {
        try signNext(aikSeed, createdMs, 14, CloudPB.Enc().bytes(1, deviceId).bytes(2, sealedLabel).finish())
    }

    func writeRotateEpoch(aikSeed: Data, createdMs: Int64) throws -> CloudLink {
        try signNext(aikSeed, createdMs, 13, CloudPB.Enc().uint(1, epoch + 1).finish())
    }

    func writeRemoveDevice(aikSeed: Data, writer: Data, deviceId: Data, newAikSeed: Data, createdMs: Int64) throws -> CloudLink {
        guard activeDevices.contains(where: { $0.device.id == writer }) else { throw CloudError.conflict("the writing device is not active") }
        guard writer != deviceId else { throw CloudError.conflict("a device cannot remove itself") }
        let seq = headSeq + 1
        let newPublic = try CloudCrypto.publicKey(seed: newAikSeed)
        let statement = Self.handoverMessage(accountId: accountId, seq: seq, prev: headHash, old: aik, new: newPublic)
        let body = CloudPB.Enc().bytes(1, deviceId).uint(2, epoch + 1).bytes(3, newPublic)
            .bytes(4, try CloudCrypto.sign(seed: aikSeed, context: CloudContext.aikHandover, message: statement))
            .bytes(5, try CloudCrypto.sign(seed: newAikSeed, context: CloudContext.aikPossession, message: statement)).finish()
        return try signNext(aikSeed, createdMs, 12, body)
    }

    private func signNext(_ aikSeed: Data, _ createdMs: Int64, _ body: UInt32, _ b: Data) throws -> CloudLink {
        guard try CloudCrypto.publicKey(seed: aikSeed) == aik else { throw CloudError.badKey("not the AIK in force") }
        let p = Self.payload(accountId: accountId, seq: headSeq + 1, prev: headHash, createdMs: createdMs, body: body, b)
        let s = try CloudCrypto.sign(seed: aikSeed, context: CloudContext.chainLink, message: p)
        return try check(payload: p, signature: s)
    }
}

/// A device's name and platform, sealed under `LK(e)` (chain.md, "Labels").
nonisolated enum CloudLabel {
    static let plain = 192
    static let sealedSize = 1 + 8 + 24 + plain + 16

    static func labelKey(ark: Data, accountId: Data, epoch: UInt64) -> Data {
        CloudCrypto.hkdf(ark, salt: accountId + CloudBytes.u64(epoch), info: "koda-cloud/v1/label-key")
    }

    static func aad(accountId: Data, deviceId: Data) -> Data { CloudBytes.ctx("koda-cloud/v1/device-label") + accountId + deviceId }

    private static func check(_ name: String, _ platform: String) throws {
        let n = name.utf8.count
        guard n >= 1, n <= 64, platform.utf8.count <= 32 else { throw CloudError.malformed("label name or platform") }
    }

    static func seal(ark: Data, accountId: Data, epoch: UInt64, deviceId: Data, name: String, platform: String,
                     nonce: Data = CloudBytes.random(24)) throws -> Data {
        try check(name, platform)
        let body = CloudPB.Enc().string(1, name).string(2, platform).finish()
        var plainText = Data(count: plain)
        plainText[0] = UInt8(body.count)
        plainText.replaceSubrange(1..<(1 + body.count), with: body)
        let ct = try CloudCrypto.xseal(key: labelKey(ark: ark, accountId: accountId, epoch: epoch), nonce: nonce,
                                       plaintext: plainText, aad: aad(accountId: accountId, deviceId: deviceId))
        return Data([1]) + CloudBytes.u64(epoch) + nonce + ct
    }

    /// The label, nil for an empty one; a label that fails a check throws, and the device is shown
    /// without a name.
    static func open(ark: (UInt64) -> Data?, accountId: Data, deviceId: Data, sealed: Data) throws -> (name: String, platform: String)? {
        let s = sealed.rebased
        if s.isEmpty { return nil }
        guard s.count == sealedSize, s[0] == 1 else { throw CloudError.malformed("label size or suite") }
        let epoch = CloudBytes.readU64(s, at: 1)
        guard let k = ark(epoch) else { throw CloudError.malformed("no ARK for the label's epoch") }
        let p = try CloudCrypto.xopen(key: labelKey(ark: k, accountId: accountId, epoch: epoch), nonce: s[9..<33],
                                      sealed: s[33...], aad: aad(accountId: accountId, deviceId: deviceId)).rebased
        let n = Int(p[0])
        guard 1 + n <= p.count, p[(1 + n)...].allSatisfy({ $0 == 0 }) else { throw CloudError.malformed("label length or padding") }
        let m = try CloudPB.decode(p[1..<(1 + n)], [.string(1, 64), .string(2, 32)])
        try check(m.string(1), m.string(2))
        return (m.string(1), m.string(2))
    }
}
