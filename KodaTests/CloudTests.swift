import Foundation
import Testing
@testable import Koda

/// koda-cloud's test vectors (`spec/vectors/v1`, copied into Fixtures/CloudVectors): every client
/// must produce and accept the same bytes as the server and as Koda for Android's client.
private enum V {
    static func load(_ name: String) throws -> [String: Any] {
        let d = try Fixture.data("cloud_" + name)
        return try #require(try JSONSerialization.jsonObject(with: d) as? [String: Any])
    }
}

private extension Dictionary where Key == String, Value == Any {
    func h(_ k: String) -> Data { CloudBytes.unhex(self[k] as? String ?? "") ?? Data() }
    func s(_ k: String) -> String { self[k] as? String ?? "" }
    func i(_ k: String) -> Int { (self[k] as? NSNumber)?.intValue ?? 0 }
    func o(_ k: String) -> [String: Any] { self[k] as? [String: Any] ?? [:] }
    func a(_ k: String) -> [[String: Any]] { self[k] as? [[String: Any]] ?? [] }
}

private func chain(_ links: [[String: Any]], account: Data) throws -> CloudChain {
    try CloudChain.verify(accountId: account, links: links.map { ($0.h("signed_payload"), $0.h("signature")) })
}

@Suite("Koda Cloud protocol vectors")
struct CloudProtocolVectorTests {
    @Test func signaturesAndSessions() throws {
        let v = try V.load("auth_session")
        #expect(try CloudAuth.canonicalOrigin(v.s("origin")) == v.s("origin"))
        #expect(CloudAuth.serverId(v.s("origin")) == v.h("server_id"))
        let msg = CloudAuth.sessionMessage(sid: v.h("server_id"), accountId: v.h("account_id"), deviceId: v.h("device_id"), nonce: v.h("nonce"))
        #expect(CloudBytes.ctx(v.s("context")) + msg == v.h("signed_message"))
        #expect(try CloudCrypto.publicKey(seed: v.h("dsk_seed")) == v.h("dsk_public"))
        #expect(CloudCrypto.verify(publicKey: v.h("dsk_public"), context: v.s("context"), message: msg, signature: v.h("signature")))
        // Our own signature verifies under the same key.
        let ours = try CloudCrypto.sign(seed: v.h("dsk_seed"), context: v.s("context"), message: msg)
        #expect(CloudCrypto.verify(publicKey: v.h("dsk_public"), context: v.s("context"), message: msg, signature: ours))
        #expect(!CloudCrypto.verify(publicKey: v.h("dsk_public"), context: CloudContext.op, message: msg, signature: v.h("signature")))
        // Tokens: base64url of 32 bytes, hashed as bytes.
        let token = try #require(Data(base64Encoded: v.s("token_text").replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="))
        #expect(CloudBytes.base64url(token) == v.s("token_text"))
        #expect(CloudCrypto.sha256(token) == v.h("token_sha256"))
        let r = v.o("registration")
        let reg = CloudAuth.registrationMessage(sid: v.h("server_id"), genesisHash: r.h("genesis_link_hash"), recoveryPublic: r.h("recovery_public_key"), wrapped: r.h("wrapped_recovery_bundle"))
        #expect(CloudBytes.ctx(r.s("context")) + reg == r.h("signed_message"))
        #expect(CloudCrypto.verify(publicKey: r.h("aik_public"), context: r.s("context"), message: reg, signature: r.h("signature")))
        for name in ["recovery", "replace_recovery_key", "delete_account"] {
            let x = v.o(name)
            let signed = x.h("signed_message")
            let ctx = CloudBytes.ctx(x.s("context"))
            #expect(signed.prefix(ctx.count) == ctx)
            #expect(CloudCrypto.verify(publicKey: x.h("signer_public"), context: x.s("context"), message: signed.dropFirst(ctx.count).rebased, signature: x.h("signature")), "\(name)")
        }
    }

    @Test func originsAreCanonical() throws {
        #expect(try CloudAuth.canonicalOrigin("HTTPS://Cloud.Example.org/path?q") == "https://cloud.example.org")
        #expect(try CloudAuth.canonicalOrigin("https://cloud.example.org:443") == "https://cloud.example.org")
        #expect(try CloudAuth.canonicalOrigin("https://cloud.example.org:8443/") == "https://cloud.example.org:8443")
        #expect(try CloudAuth.canonicalOrigin("http://[2001:DB8::1]:80") == "http://[2001:db8::1]")
        #expect(throws: CloudError.self) { try CloudAuth.canonicalOrigin("ftp://x") }
        #expect(throws: CloudError.self) { try CloudAuth.canonicalOrigin("https://user@x") }
    }

    @Test func chainLinks() throws {
        let v = try V.load("chain_links")
        let account = v.h("account_id")
        let valid = v.a("valid")
        var c = try CloudChain.genesis(accountId: account, payload: valid[0].h("signed_payload"), signature: valid[0].h("signature"))
        #expect(c.headHash == valid[0].h("link_hash"))
        var heads: [Int: CloudChain] = [0: c]
        for l in valid.dropFirst() {
            try c.append(payload: l.h("signed_payload"), signature: l.h("signature"))
            #expect(c.headHash == l.h("link_hash"), "\(l.s("name"))")
            heads[l.i("seq")] = c
        }
        // The removal at seq 4 hands the account to the next AIK.
        #expect(c.aik == v.a("aiks")[1].h("public"))
        #expect(c.epoch == 2)
        for bad in v.a("invalid") where (bad["server_only"] as? Bool) != true {
            let after = bad.i("after_seq")
            if after == -1 {
                #expect(throws: CloudError.self, "\(bad.s("name"))") {
                    try CloudChain.genesis(accountId: account, payload: bad.h("signed_payload"), signature: bad.h("signature"))
                }
            } else {
                let base = try #require(heads[after])
                #expect(throws: CloudError.self, "\(bad.s("name"))") { try base.check(payload: bad.h("signed_payload"), signature: bad.h("signature")) }
            }
        }
    }

    @Test func pointChecks() {
        // The eight small-order points include the identity (01 00..) and its negation.
        var identity = Data(count: 32); identity[0] = 1
        #expect(!CloudEd25519.isValidPublicKey(identity))
        #expect(!CloudEd25519.isValidPublicKey(Data(count: 32)))
        // y = p is not canonical.
        var p = Data(repeating: 0xff, count: 32); p[0] = 0xed; p[31] = 0x7f
        #expect(!CloudEd25519.isValidPublicKey(p))
        #expect(throws: CloudError.self) { try CloudCrypto.checkX25519(Data(count: 32)) }
        #expect(throws: CloudError.self) { try CloudCrypto.checkX25519(Data(repeating: 0xff, count: 32)) }
    }

    @Test func labels() throws {
        let v = try V.load("labels")
        let ark = v.h("ark"), account = v.h("account_id"), device = v.h("device_id")
        #expect(CloudLabel.labelKey(ark: ark, accountId: account, epoch: 0) == v.h("label_key"))
        let sealed = try CloudLabel.seal(ark: ark, accountId: account, epoch: 0, deviceId: device, name: v.s("name"), platform: v.s("platform"), nonce: v.h("nonce"))
        #expect(sealed == v.h("sealed_label"))
        let opened = try CloudLabel.open(ark: { $0 == 0 ? ark : nil }, accountId: account, deviceId: device, sealed: sealed)
        #expect(opened?.name == v.s("name"))
        #expect(opened?.platform == "ios")
        for bad in v.a("rejects") {
            #expect(throws: CloudError.self, "\(bad.s("name"))") {
                try CloudLabel.open(ark: { $0 == 0 ? ark : nil }, accountId: account, deviceId: device, sealed: bad.h("sealed_label"))
            }
        }
    }

    @Test func opsAndSnapshot() throws {
        let v = try V.load("data")
        let p = try V.load("pairing")
        let account = v.h("account_id"), ark = v.h("ark")
        let c = try chain(p.a("chain"), account: account)
        let ck = CloudData.collectionKey(ark: ark, accountId: account, epoch: 0, collection: "likes")
        #expect(ck == v.h("collection_key"))
        let seeds = ["existing": p.o("existing_device").h("dsk_seed"), "new": p.o("new_device").h("dsk_seed")]
        var feeds = CloudFeeds()
        for op in v.a("ops") {
            let payload = try CloudData.OpPayload.decode(op.h("payload"))
            #expect(payload.encode() == op.h("payload"))
            #expect(CloudData.opHash(op.h("payload")) == op.h("op_hash"))
            #expect(CloudData.opAAD(accountId: account, deviceId: op.h("device_id"), collection: "likes", seq: UInt64(op.i("seq")), epoch: 0) == op.h("aad"))
            // The envelope around the vector's signed op is byte for byte the vector's ciphertext.
            let sealed = try CloudData.sealSignedOp(ck: ck, aad: op.h("aad"), signedOp: op.h("signed_op"), nonce: op.h("nonce"))
            #expect(sealed == op.h("ciphertext"))
            // And an op we sign ourselves opens on the other side.
            let ours = try CloudData.sealOp(dskSeed: try #require(seeds[op.s("writer")]), ck: ck, op: payload)
            let (back, _, _) = try CloudData.openOp(ark: { _ in ark }, accountId: account,
                                                     delivered: CloudDelivered(deviceId: op.h("device_id"), collection: "likes", seq: UInt64(op.i("seq")), epoch: 0), ciphertext: ours)
            #expect(back == payload)
            let r = try CloudData.receiveOp(ark: { $0 == 0 ? ark : nil }, accountId: account, chain: c, feeds: &feeds,
                                            delivered: CloudDelivered(deviceId: op.h("device_id"), collection: "likes", seq: UInt64(op.i("seq")), epoch: 0),
                                            ciphertext: op.h("ciphertext"))
            guard case .applied(let applied, let hash) = r else { Issue.record("op waited"); continue }
            #expect(applied == payload)
            #expect(hash == op.h("op_hash"))
        }
        // The snapshot: key, segments, and the receive checks with the listed heads.
        let s = v.o("snapshot")
        #expect(CloudData.snapshotKey(ck: ck, salt: s.h("salt")) == s.h("snapshot_key"))
        let ct = s.h("ciphertext")
        let heads: [(Data, UInt64)] = [(v.o("devices").h("existing"), 1), (v.o("devices").h("new"), 2)]
        let (snap, body) = try CloudData.receiveSnapshot(ark: { $0 == 0 ? ark : nil }, accountId: account, chain: c,
                                                         delivered: CloudDelivered(deviceId: s.h("device_id"), collection: "likes", seq: 0, epoch: 0),
                                                         listedHeads: heads, ciphertext: ct)
        #expect(body == s.h("body"))
        #expect(snap.encode() == s.h("payload"))
        // Our own sealing of the same plaintext, with the same salt, is the vector's ciphertext.
        var plain = Data(count: s.i("plain_size"))
        let ss = s.h("signed_snapshot")
        plain.replaceSubrange(0..<4, with: CloudBytes.u32(UInt32(ss.count)))
        plain.replaceSubrange(4..<(4 + ss.count), with: ss)
        plain.replaceSubrange((4 + ss.count)..<(4 + ss.count + body.count), with: body)
        #expect(try CloudData.sealSegments(ck: ck, salt: s.h("salt"), aad: s.h("aad"), plain: plain) == ct)
        let mine = try CloudData.sealSnapshot(dskSeed: try #require(seeds["new"]), ck: ck, snapshot: snap, body: body)
        let (again, againBody) = try CloudData.receiveSnapshot(ark: { _ in ark }, accountId: account, chain: c,
                                                               delivered: CloudDelivered(deviceId: s.h("device_id"), collection: "likes", seq: 0, epoch: 0),
                                                               listedHeads: heads, ciphertext: mine)
        #expect(again == snap)
        #expect(againBody == body)

        // Rejects, each at its step, after the earlier ops of the same feed.
        let ops = v.a("ops")
        for bad in v.a("rejects") {
            if bad.s("kind") == "op" {
                var f = CloudFeeds()
                for op in ops where op.h("device_id") == bad.h("device_id") && op.i("seq") < bad.i("seq") {
                    _ = try CloudData.receiveOp(ark: { $0 == 0 ? ark : nil }, accountId: account, chain: c, feeds: &f,
                                                delivered: CloudDelivered(deviceId: op.h("device_id"), collection: "likes", seq: UInt64(op.i("seq")), epoch: 0),
                                                ciphertext: op.h("ciphertext"))
                }
                do {
                    _ = try CloudData.receiveOp(ark: { $0 == 0 ? ark : nil }, accountId: account, chain: c, feeds: &f,
                                                delivered: CloudDelivered(deviceId: bad.h("device_id"), collection: "likes", seq: UInt64(bad.i("seq")), epoch: UInt64(bad.i("epoch"))),
                                                ciphertext: bad.h("ciphertext"))
                    Issue.record("\(bad.s("name")) accepted")
                } catch CloudError.refused(let step, _) {
                    #expect(step == bad.i("step"), "\(bad.s("name"))")
                }
            } else {
                var joined = Data()
                for r in bad["ranges"] as? [[Int]] ?? [] { joined += ct.rebased[r[0]..<r[1]] }
                do {
                    _ = try CloudData.receiveSnapshot(ark: { $0 == 0 ? ark : nil }, accountId: account, chain: c,
                                                      delivered: CloudDelivered(deviceId: bad.h("device_id"), collection: "likes", seq: 0, epoch: UInt64(bad.i("epoch"))),
                                                      listedHeads: heads, ciphertext: joined)
                    Issue.record("\(bad.s("name")) accepted")
                } catch CloudError.refused(let step, _) {
                    #expect(step == bad.i("step"), "\(bad.s("name"))")
                }
            }
        }
    }

    @Test func keyUpdates() throws {
        let v = try V.load("keys")
        let account = v.h("account_id")
        let full = try chain(v.a("chain"), account: account)
        let arks = (v["arks"] as? [String] ?? []).compactMap(CloudBytes.unhex)
        let devices = v.o("devices")
        for u in v.a("updates") {
            let d = devices.o(u.s("recipient"))
            let seq = UInt64(u.i("seq"))
            // Opening gives exactly the signed update.
            let signed = try CloudCrypto.hpkeOpen(privateKey: d.h("dxk_private"), info: CloudKeyUpdates.info,
                                                  aad: CloudKeyUpdates.aad(accountId: account, seq: seq, deviceId: d.h("device_id")), sealed: u.h("sealed"))
            #expect(signed == u.h("signed_key_update"))
            let opened = try CloudKeyUpdates.open(chain: full, deviceId: d.h("device_id"), dxkPrivate: d.h("dxk_private"), seq: seq, sealed: u.h("sealed"),
                                                  newestEpoch: UInt64(u.i("epoch") - 1))
            #expect(opened.ark == arks[u.i("epoch")])
            #expect(opened.epoch == UInt64(u.i("epoch")))
            #expect((opened.aikSeed != nil) == (seq == 4))
        }
        for bad in v.a("rejects") {
            let d = devices.o(bad.s("recipient"))
            let seq = UInt64(bad.i("seq"))
            let newest: UInt64 = seq == 2 ? 0 : 1
            do {
                _ = try CloudKeyUpdates.open(chain: full, deviceId: d.h("device_id"), dxkPrivate: d.h("dxk_private"), seq: seq, sealed: bad.h("sealed"), newestEpoch: newest)
                Issue.record("\(bad.s("name")) accepted")
            } catch CloudError.refused(let step, _) {
                #expect(step == bad.i("step"), "\(bad.s("name"))")
            }
        }
        // Our sealing opens with our opener: the existing device's rotation, as at seq 2.
        let pairing = try V.load("pairing")
        let base = try chain(Array(v.a("chain").prefix(2)), account: account)
        let aikSeed = pairing.h("aik_seed")
        let link = try base.writeRotateEpoch(aikSeed: aikSeed, createdMs: 5)
        let ark = CloudBytes.random(32)
        let sealed = try CloudKeyUpdates.seal(chain: base, link: link, ark: ark, signerSeed: aikSeed)
        var after = base
        try after.append(payload: link.payload, signature: link.signature)
        #expect(sealed.count == 2)
        for s in sealed {
            let who = s.deviceId == devices.o("new").h("device_id") ? devices.o("new") : devices.o("existing")
            let u = try CloudKeyUpdates.open(chain: after, deviceId: s.deviceId, dxkPrivate: who.h("dxk_private"), seq: link.seq, sealed: s.sealed, newestEpoch: 0)
            #expect(u.ark == ark)
        }
    }

    @Test func recovery() throws {
        let v = try V.load("recovery")
        for w in v.a("words") {
            let rk = w.h("recovery_key")
            #expect(CloudRecovery.words(rk) == w.s("words"))
            #expect(try CloudRecovery.key(fromWords: w.s("words").uppercased()) == rk)
            #expect(CloudRecovery.signingSeed(rk) == w.h("rsk_seed"))
            #expect(try CloudCrypto.publicKey(seed: w.h("rsk_seed")) == w.h("rsk_public"))
            #expect(CloudRecovery.sealingKey(rk) == w.h("rxk_private"))
            #expect(try CloudCrypto.x25519Public(privateKey: w.h("rxk_private")) == w.h("rxk_public"))
        }
        for bad in v.a("bad_words") { #expect(throws: CloudError.self) { try CloudRecovery.key(fromWords: bad.s("words")) } }
        let account = v.h("account_id")
        let c = try chain(v.a("chain"), account: account)
        let rxk = try #require(v.a("words").last).h("rxk_private")
        let opened = try CloudRecovery.openBundle(rxk: rxk, accountId: account, wrapped: v.h("wrapped_recovery_bundle"))
        try opened.check(c)
        #expect(opened.secrets.encode() == v.h("account_secrets"))
        #expect(opened.contents == v.h("bundle_contents"))
        for bad in v.a("rejects") {
            #expect(throws: CloudError.self, "\(bad.s("name"))") {
                try CloudRecovery.openBundle(rxk: rxk, accountId: account, wrapped: bad.h("wrapped_recovery_bundle")).check(c)
            }
        }
        // Our own bundle opens and checks.
        let mine = try CloudRecovery.sealBundle(chain: c, secrets: opened.secrets)
        try CloudRecovery.openBundle(rxk: rxk, accountId: account, wrapped: mine).check(c)
    }

    @Test func pairingVectors() throws {
        let v = try V.load("pairing")
        let sid = v.h("server_id"), mb = v.h("mailbox_id"), account = v.h("account_id")
        #expect(CloudAuth.serverId(v.s("origin")) == sid)
        #expect(CloudPairing.link(origin: v.s("origin"), mailbox: mb) == v.s("qr"))
        let read = try CloudPairing.readLink(v.s("qr"))
        #expect(read.origin == v.s("origin"))
        #expect(read.mailbox == mb)
        #expect(CloudBytes.base32(mb) == v.s("mailbox_id_text"))
        #expect(throws: CloudError.self) { try CloudPairing.readLink(v.s("qr") + "&x=1") }
        #expect(throws: CloudError.self) { try CloudPairing.readLink(v.s("qr").replacingOccurrences(of: "v=1", with: "v=2")) }
        #expect(throws: CloudError.self) { try CloudPairing.readLink(v.s("qr") + "&m=aaaa") }

        let nd = v.o("new_device"), ed = v.o("existing_device")
        let steps = v.a("steps").map { $0.h("body") }
        // N, from the vector's inputs.
        var (n, out) = try CloudNewDevice.start(sid: sid, mailbox: mb, deviceId: nd.h("device_id"), dskPublic: nd.h("dsk_public"),
                                                dxkPublic: nd.h("dxk_public"), nowMs: 1000, eNPrivate: v.h("e_n_private"), nonce: v.h("offer_nonce"))
        #expect(n.mN == v.h("device_offer"))
        #expect(n.c == v.h("commitment"))
        guard case .post(1, let first) = out[0] else { Issue.record("no commitment"); return }
        #expect(first == steps[0])
        out = try n.receive(steps[1], nowMs: 1001)
        guard case .post(2, let offerBody) = out[0], case .showDigits(let digits) = out[1] else { Issue.record("no offer"); return }
        #expect(offerBody == steps[2])
        #expect(digits == v.s("digits"))
        let t = CloudPairing.transcript(sid: sid, mailbox: mb, commitment: v.h("commitment"), eE: v.h("e_e_public"), hA: v.h("account_statement_hash"), hN: v.h("device_offer_hash"))
        #expect(t == v.h("transcript_hash"))
        #expect(try CloudCrypto.x25519(privateKey: v.h("e_n_private"), publicKey: v.h("e_e_public")) == v.h("x25519_shared"))
        let k = CloudPairing.pairingKey(shared: v.h("x25519_shared"), transcript: t)
        #expect(k == v.h("pairing_key"))
        #expect(CloudPairing.bindingTag(k: k, mailbox: mb, hN: v.h("device_offer_hash"), hA: v.h("account_statement_hash"),
                                        keys: v.h("device_keys"), signature: v.h("device_signature")) == v.h("binding_tag"))
        #expect(try CloudPairing.openSecrets(eNPrivate: v.h("e_n_private"), mailbox: mb, hN: v.h("device_offer_hash"), sealed: v.h("sealed_secrets")) == v.h("account_secrets"))
        #expect(CloudPairing.finishedTag(k: k, mailbox: mb, hN: v.h("device_offer_hash"), linkHash: v.a("chain")[1].h("link_hash")) == v.h("finished_tag"))

        // E, fed the vector's bodies from N.
        let genesis = try chain(Array(v.a("chain").prefix(1)), account: account)
        let secrets = try CloudSecrets.decode(v.h("account_secrets"))
        var e = try CloudExistingDevice.start(sid: sid, mailbox: mb, chain: genesis, secrets: secrets, nowMs: 1000, eEPrivate: v.h("e_e_private"))
        #expect(e.statement == v.h("account_statement"))
        out = try e.receive(steps[0], nowMs: 1001)
        guard case .post(1, let share) = out[0] else { Issue.record("no key share"); return }
        #expect(share == steps[1])
        out = try e.receive(steps[2], nowMs: 1002)
        guard case .showDigits(let eDigits) = out[0] else { Issue.record("no digits"); return }
        #expect(eDigits == v.s("digits"))
        out = try e.receive(steps[3], nowMs: 1003)
        #expect(out.isEmpty)
        out = try e.confirm(nowMs: 1004)
        guard case .append(let link) = out[0] else { Issue.record("no append"); return }
        // Signatures may be randomized; what the AIK signed is the vector's link at the same time.
        let created = try CloudPB.decode(v.a("chain")[1].h("signed_payload"), CloudChain.payloadSchema).i64(5)
        var e2 = try CloudExistingDevice.start(sid: sid, mailbox: mb, chain: genesis, secrets: secrets, nowMs: created - 10, eEPrivate: v.h("e_e_private"))
        _ = try e2.receive(steps[0], nowMs: created - 9); _ = try e2.receive(steps[2], nowMs: created - 8); _ = try e2.confirm(nowMs: created - 7)
        guard case .append(let sameTime) = try e2.receive(steps[3], nowMs: created).first else { Issue.record("no append"); return }
        #expect(sameTime.payload == v.a("chain")[1].h("signed_payload"))
        #expect(sameTime.hash == v.a("chain")[1].h("link_hash"))
        #expect(link.seq == 1)
        // Rejects, each at its step.
        for bad in v.a("rejects") {
            let order = ["commitment", "key_share", "device_offer", "device_binding", "account_secrets", "finished"]
            let at = try #require(order.firstIndex(of: bad.s("step")))
            var threw = false
            if ["key_share", "account_secrets"].contains(bad.s("step")) {
                var (nn, _) = try CloudNewDevice.start(sid: sid, mailbox: mb, deviceId: nd.h("device_id"), dskPublic: nd.h("dsk_public"),
                                                       dxkPublic: nd.h("dxk_public"), nowMs: 0, eNPrivate: v.h("e_n_private"), nonce: v.h("offer_nonce"))
                _ = try nn.receive(steps[1], nowMs: 1)
                _ = try nn.confirm(dskSeed: nd.h("dsk_seed"), nowMs: 2)
                do { _ = try nn.receive(bad.h("body"), nowMs: 3) } catch { threw = true }
            } else {
                var ee = try CloudExistingDevice.start(sid: sid, mailbox: mb, chain: genesis, secrets: secrets, nowMs: 0, eEPrivate: v.h("e_e_private"))
                do {
                    for i in [0, 2, 3, 5] where i < at { _ = try ee.receive(steps[i], nowMs: 1) }
                    if at == 5 { _ = try ee.confirm(nowMs: 2); _ = try ee.appended(nowMs: 3) }
                    _ = try ee.receive(bad.h("body"), nowMs: 4)
                } catch { threw = true }
            }
            #expect(threw, "\(bad.s("name"))")
        }
        _ = ed
    }

    /// Both sides run by this client: N joins E's account, and E's secrets open on N.
    @Test func pairingEndToEnd() throws {
        let v = try V.load("pairing")
        let sid = v.h("server_id"), mb = CloudBytes.random(16), account = v.h("account_id")
        let genesis = try chain(Array(v.a("chain").prefix(1)), account: account)
        let secrets = try CloudSecrets.decode(v.h("account_secrets"))
        let dsk = CloudCrypto.newSigningSeed(), dxk = CloudBytes.random(32), nId = CloudBytes.random(16)
        var e = try CloudExistingDevice.start(sid: sid, mailbox: mb, chain: genesis, secrets: secrets, nowMs: 0)
        var (n, out) = try CloudNewDevice.start(sid: sid, mailbox: mb, deviceId: nId, dskPublic: try CloudCrypto.publicKey(seed: dsk),
                                                dxkPublic: try CloudCrypto.x25519Public(privateKey: dxk), nowMs: 0)
        func body(_ o: [CloudPairOutput]) -> Data? { for x in o { if case .post(_, let b) = x { return b } }; return nil }
        var toN = try e.receive(try #require(body(out)), nowMs: 1)
        out = try n.receive(try #require(body(toN)), nowMs: 2)
        let toE = try e.receive(try #require(body(out)), nowMs: 3)
        guard case .showDigits(let dE) = toE[0], case .showDigits(let dN) = out[1] else { Issue.record("digits"); return }
        #expect(dE == dN)
        out = try n.confirm(dskSeed: dsk, nowMs: 4)
        _ = try e.confirm(nowMs: 5)
        toN = try e.receive(try #require(body(out)), nowMs: 6)
        guard case .append(let link) = toN[0] else { Issue.record("append"); return }
        var joined = genesis
        try joined.append(payload: link.payload, signature: link.signature)
        toN = try e.appended(nowMs: 7)
        out = try n.receive(try #require(body(toN)), nowMs: 8)
        guard case .fetchChain(let id) = out[0] else { Issue.record("fetch"); return }
        #expect(id == account)
        out = try n.chainFetched(chain: joined, dxkPrivate: dxk, updates: [], nowMs: 9)
        guard case .install(let got) = out[0] else { Issue.record("install"); return }
        #expect(got == secrets)
        out = try n.installed(nowMs: 10)
        let done = try e.receive(try #require(body(out)), nowMs: 11)
        guard case .done = done[0] else { Issue.record("done"); return }
        #expect(e.isDone)
        #expect(joined.device(nId) != nil)
    }

    @Test func liveMessages() throws {
        let v = try V.load("live")
        let p = try V.load("pairing")
        let account = v.h("account_id"), ark = v.h("ark")
        let c = try chain(p.a("chain"), account: account)
        #expect(CloudLiveCore.presenceKey(ark: ark, accountId: account, epoch: 0) == v.h("presence_key"))
        for cs in (v.o("next_counter")["cases"] as? [[NSNumber]] ?? []) {
            #expect(CloudLiveCore.nextCounter(last: cs[0].uint64Value, unixMs: cs[1].int64Value) == cs[2].uint64Value)
        }
        let seeds = [CloudBytes.hex(p.o("existing_device").h("device_id")): p.o("existing_device").h("dsk_seed"),
                     CloudBytes.hex(p.o("new_device").h("device_id")): p.o("new_device").h("dsk_seed")]
        let pk = v.h("presence_key")
        for m in v.a("messages") {
            let payload = try CloudLiveCore.SelfPayload.decode(m.h("payload"))
            #expect(payload.encode() == m.h("payload"), "\(m.s("name"))")
            #expect(CloudLiveCore.selfAAD(accountId: account, from: m.h("from"), epoch: 0) == m.h("aad"))
            let r = CloudLiveCore.Receiver(me: m.h("me"), head: c.headSeq, lastCounter: 0, nowServerMs: Int64(m.i("now_ms")))
            let got = try CloudLiveCore.receiveSelf(ark: { $0 == 0 ? ark : nil }, accountId: account, chain: c, receiver: r, from: m.h("from"), ciphertext: m.h("ciphertext"))
            #expect(got == payload, "\(m.s("name"))")
            // Refused again once its counter is stored.
            let again = CloudLiveCore.Receiver(me: m.h("me"), head: c.headSeq, lastCounter: got.counter, nowServerMs: Int64(m.i("now_ms")))
            #expect(throws: CloudError.self) {
                try CloudLiveCore.receiveSelf(ark: { _ in ark }, accountId: account, chain: c, receiver: again, from: m.h("from"), ciphertext: m.h("ciphertext"))
            }
            // Our own sealing opens.
            let mine = try CloudLiveCore.sealSelf(dskSeed: try #require(seeds[CloudBytes.hex(m.h("from"))]), pk: pk, message: payload)
            #expect(try CloudLiveCore.receiveSelf(ark: { _ in ark }, accountId: account, chain: c, receiver: r, from: m.h("from"), ciphertext: mine) == payload)
        }
        for bad in v.a("rejects") {
            let r = CloudLiveCore.Receiver(me: bad.h("me"), head: c.headSeq, lastCounter: UInt64((bad["last_counter"] as? NSNumber)?.uint64Value ?? 0),
                                           nowServerMs: Int64(bad.i("now_ms")))
            do {
                _ = try CloudLiveCore.receiveSelf(ark: { $0 == 0 ? ark : nil }, accountId: account, chain: c, receiver: r, from: bad.h("from"), ciphertext: bad.h("ciphertext"))
                Issue.record("\(bad.s("name")) accepted")
            } catch CloudError.refused(let step, _) {
                #expect(step == bad.i("step"), "\(bad.s("name"))")
            }
        }
    }

    @Test func strictDecoding() {
        let schema: [CloudPB.Field] = [.bytes(1, 4), .varint(2), .uint32(3), .boolean(4), .repeated(5, 8, 2), .string(6, 8)]
        let refusals: [[UInt8]] = [[0x38, 0x01], [0x10, 0x01, 0x10, 0x02], [0x08, 0x01], [0x10, 0x81, 0x00], [0x90, 0x00, 0x01],
                                   [0x0a, 0x81, 0x00], [0x0a, 0x05, 1, 2, 3, 4, 5], [0x0a, 0x03, 1], [0x18, 0x80, 0x80, 0x80, 0x80, 0x10],
                                   [0x20, 0x02], [0x2a, 0x00, 0x2a, 0x00, 0x2a, 0x00], [0x32, 0x01, 0xff],
                                   [0x10, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02]]
        for r in refusals { #expect(throws: CloudError.self) { try CloudPB.decode(Data(r), schema) } }
        let ok = CloudPB.Enc().bytes(1, Data("ab".utf8)).uint(2, 300).uint(3, 7).uint(4, 1).bytes(5, Data("x".utf8)).bytes(5, Data("y".utf8)).string(6, "hi").finish()
        let m = try? CloudPB.decode(ok, schema)
        #expect(m?.u64(2) == 300)
        #expect(m?.all(5).count == 2)
        #expect(m?.string(6) == "hi")
    }
}

/// Merge rules: koda-cloud's `core/src/playlists.rs` tests, and collections.md for registers and
/// history, so this device and Koda for Android hold the same items after the same changes.
@Suite("Koda Cloud merge rules")
struct CloudMergeTests {
    static let P = "0B9D3C1A-7E2F-4A5B-9C8D-1E2F3A4B5C6D"

    static func song(_ id: String) -> CJ { .object(["id": .string(id), "title": .string("Song \(id)")]) }

    static func draft(_ name: String, _ songs: [String]) -> CloudPlaylists.Draft {
        CloudPlaylists.Draft(createdMs: 1000, name: name, summary: nil, offline: false, songs: songs.map(song))
    }

    /// One device: its copy, its clock, and every change it wrote.
    struct Device {
        var p = CloudPlaylists()
        let id: String
        var ms: Int64 = 0
        var log: [(Data, CloudClock)] = []

        init(_ n: UInt8) { id = CloudBytes.hex(Data(repeating: n, count: 16)) }

        mutating func write(_ items: [CloudPlaylists.Item]) {
            for c in try! CloudPlaylists.changes(items) {
                ms += 1
                let clock = CloudClock(ms: ms, count: 0, device: id)
                _ = try! p.apply(collection: CloudPlaylists.own, change: c, clock: clock)
                log.append((c, clock))
            }
        }

        mutating func edit(_ name: String, _ songs: [String]) { write(try! p.edit(P, draft: CloudMergeTests.draft(name, songs))) }

        mutating func take(_ other: Device) {
            for (c, clock) in other.log {
                _ = try! p.apply(collection: CloudPlaylists.own, change: c, clock: clock)
                ms = max(ms, clock.ms)
            }
        }

        var songs: [String] { p.get(P)?.songs.compactMap(CloudPlaylists.songId) ?? [] }
    }

    @Test func editsReadBack() throws {
        var d = Device(1)
        d.edit("Mix", ["a", "b", "c"]); #expect(d.songs == ["a", "b", "c"])
        d.edit("Mix", ["c", "a", "x", "b"]); #expect(d.songs == ["c", "a", "x", "b"])
        d.edit("Mix", ["a", "a", "b"]); #expect(d.songs == ["a", "a", "b"])
        d.edit("Mix", ["a", "b", "a"]); #expect(d.songs == ["a", "b", "a"])
        #expect(try d.p.edit(Self.P, draft: Self.draft("Mix", ["a", "b", "a"])).isEmpty)
        var with = Self.draft("Mix", ["a"])
        with.summary = "Late nights"
        with.offline = true
        d.write(try d.p.edit(Self.P, draft: with))
        let p = try #require(d.p.get(Self.P))
        #expect(p.summary == "Late nights" && p.offline && p.createdMs == 1000)
        d.write(try d.p.edit(Self.P, draft: nil))
        #expect(d.p.get(Self.P) == nil)
        #expect(d.p.list().isEmpty)
    }

    @Test func songsAddedAtOnePointDoNotInterleave() {
        var a = Device(1), b = Device(2)
        a.edit("Mix", ["x", "y"]); b.take(a)
        a.edit("Mix", ["x", "a1", "a2", "a3", "y"])
        b.edit("Mix", ["x", "b1", "b2", "b3", "y"])
        a.take(b); b.take(a)
        let got = a.songs
        #expect(got == b.songs)
        #expect(got.count == 8 && got.first == "x" && got.last == "y")
        let joined = got.joined(separator: ",")
        #expect(joined.contains("a1,a2,a3") && joined.contains("b1,b2,b3"))
    }

    @Test func aSongMovedOnTwoDevicesIsThereOnce() {
        var a = Device(1), b = Device(2)
        a.edit("Mix", ["a", "b", "c", "d"]); b.take(a)
        a.edit("Mix", ["b", "c", "d", "a"])
        b.edit("Mix", ["b", "a", "c", "d"])
        a.take(b); b.take(a)
        #expect(a.songs == b.songs)
        #expect(a.songs.count == 4 && a.songs.filter { $0 == "a" }.count == 1)
    }

    @Test func aRenameAndAReorderBothSurvive() {
        var a = Device(1), b = Device(2)
        a.edit("Mix", ["a", "b", "c"]); b.take(a)
        a.edit("Night mix", ["a", "b", "c"])
        b.edit("Mix", ["c", "b", "a"])
        a.take(b); b.take(a)
        for d in [a, b] {
            #expect(d.p.get(Self.P)?.name == "Night mix")
            #expect(d.songs == ["c", "b", "a"])
        }
    }

    @Test func aRemovalAndAnAddBothSurvive() {
        var a = Device(1), b = Device(2)
        a.edit("Mix", ["a", "b", "c", "d"]); b.take(a)
        a.edit("Mix", ["a", "c", "d"])
        b.edit("Mix", ["a", "b", "c", "d", "e"])
        a.take(b); b.take(a)
        #expect(a.songs == ["a", "c", "d", "e"])
        #expect(b.songs == a.songs)
    }

    @Test func devicesConvergeWhateverTheOrder() {
        var a = Device(1), b = Device(2), c = Device(3)
        a.edit("Mix", ["a", "b", "c"]); b.take(a); c.take(a)
        a.edit("A", ["c", "a", "b", "x"])
        b.edit("B", ["a", "y", "c"])
        c.edit("C", ["b", "z", "a", "c", "w"])
        let all = a.log + b.log + c.log
        var want: CloudPlaylists.Playlist?
        for seed in 0..<12 {
            var g = SystemRandomNumberGenerator()
            var order = all
            if seed > 0 { order.shuffle(using: &g) }
            var fresh = CloudPlaylists()
            for (ch, clock) in order { _ = try? fresh.apply(collection: CloudPlaylists.own, change: ch, clock: clock) }
            let got = fresh.get(Self.P)
            if let w = want { #expect(got == w, "order \(seed)") } else { want = got }
        }
        #expect(want?.name == "C")
    }

    @Test func convertingGivesTheSameItemsOnEveryDevice() throws {
        let legacy = CJ.object(["k": .string(Self.P), "v": .object([
            "name": .string("Old mix"), "summary": .string("From before"), "created": .number(786_000_000.5),
            "songs": .array([Self.song("a"), Self.song("b"), .object(["title": .string("no id")]), Self.song("a")]),
        ])]).data
        let clock = CloudClock(ms: 5, count: 0, device: CloudBytes.hex(Data(repeating: 9, count: 16)))
        var a = Device(1), b = Device(2)
        #expect(try a.p.apply(collection: CloudPlaylists.legacy, change: legacy, clock: clock) == [Self.P])
        #expect(try b.p.apply(collection: CloudPlaylists.legacy, change: legacy, clock: clock) == [Self.P])
        let ca = a.p.conversions(), cb = b.p.conversions()
        #expect(ca.count == 1)
        #expect(ca[0].1 == cb[0].1)
        a.write(ca[0].1); b.write(cb[0].1)
        a.take(b); b.take(a)
        for d in [a, b] {
            let p = try #require(d.p.get(Self.P))
            #expect(d.songs == ["a", "b", "a"])
            #expect(p.name == "Old mix" && p.summary == "From before")
            #expect(p.createdMs == 1_764_307_200_500)
            #expect(d.p.conversions().isEmpty)
        }
        let h = CloudCrypto.sha256(Data("koda-cloud/v1/playlist-convert".utf8) + Data([0]) + Data(Self.P.utf8) + Data([0]) + Data("a".utf8) + Data([0, 0, 0, 0, 1]))
        #expect(CloudPlaylists.convertedId(Self.P, "a", 1) == CloudBytes.hex(h.prefix(8)))
    }

    @Test func aLateConversionNeverUndoesAnEdit() throws {
        let legacy = CJ.object(["k": .string(Self.P), "v": .object(["name": .string("Old"), "songs": .array([Self.song("a")])])]).data
        var a = Device(1)
        _ = try a.p.apply(collection: CloudPlaylists.legacy, change: legacy, clock: CloudClock(ms: 1, count: 0, device: a.id))
        a.edit("New", ["a", "b"])
        // Another device converts much later, with a newer clock: its converted items lose.
        var b = Device(2)
        _ = try b.p.apply(collection: CloudPlaylists.legacy, change: legacy, clock: CloudClock(ms: 1, count: 0, device: a.id))
        let conv = b.p.conversions()[0].1
        b.ms = 1_000_000
        b.write(conv)
        a.take(b)
        #expect(a.p.get(Self.P)?.name == "New")
        #expect(a.songs == ["a", "b"])
    }

    @Test func snapshotsAndSavedCopiesReadTheSame() throws {
        var d = Device(1)
        d.edit("Mix", ["a", "b", "a"])
        let loaded = try CloudPlaylists.load(d.p.save())
        #expect(loaded.get(Self.P) == d.p.get(Self.P))
        var restored = CloudPlaylists()
        _ = try restored.applySnapshot(collection: CloudPlaylists.own, body: try d.p.snapshot(collection: CloudPlaylists.own))
        #expect(restored.get(Self.P) == d.p.get(Self.P))
        for (c, clock) in d.log { #expect(try restored.apply(collection: CloudPlaylists.own, change: c, clock: clock).isEmpty) }
    }

    @Test func changesThatCannotBeReadAreLeftAlone() throws {
        var d = Device(1)
        let clock = CloudClock(ms: 100, count: 0, device: d.id)
        for bad in ["[]", "\"x\"", "[{\"k\":\"\(Self.P)/name\",\"v\":{}},{\"k\":\"\(Self.P)/name\",\"v\":{}}]", "[{\"v\":1}]"] {
            #expect(try d.p.apply(collection: CloudPlaylists.own, change: Data(bad.utf8), clock: clock).isEmpty)
        }
        // `playlists` takes one object, never an array.
        #expect(try d.p.apply(collection: CloudPlaylists.legacy, change: Data("[{\"k\":\"\(Self.P)\",\"v\":{\"name\":\"x\"}}]".utf8), clock: clock).isEmpty)
    }

    // MARK: History

    @Test func historyMergesInAnyOrder() {
        let song = CloudLibraryMap.songJSON(Song(id: "v1", title: "One", artist: "A"))
        let later = CloudLibraryMap.songJSON(Song(id: "v1", title: "One (remaster)", artist: "A"))
        let k = CloudHistory.playKey("v1", 1000)
        let c1 = CloudClock(ms: 1, count: 0, device: "aa"), c2 = CloudClock(ms: 2, count: 0, device: "bb")
        let changes: [(String, CJ, CloudClock)] = [
            (k, CloudHistory.playItem(song, 1000, 30_000), c1),
            (k, CloudHistory.playItem(later, 1000, 10_000), c2),
            (CloudHistory.playKey("v2", 5000), CloudHistory.playItem(CloudLibraryMap.songJSON(Song(id: "v2", title: "Two", artist: "B")), 5000, nil), c1),
            (CloudHistory.clearKey(4000, 6000, nil), CloudHistory.clearItem(4000, 6000, nil), c2),
        ]
        var results: [String] = []
        for order in [[0, 1, 2, 3], [3, 2, 1, 0], [1, 3, 0, 2]] {
            var h = CloudHistory()
            for i in order { _ = h.apply(changes[i].0, changes[i].1, changes[i].2) }
            let p = h.plays[k]
            #expect(p?.heardMs == 30_000)
            #expect(CJ.parse(p?.song ?? "")?["title"].string == "One (remaster)")
            #expect(h.isShown("v1", 1000))
            #expect(!h.isShown("v2", 5000))
            results.append(CloudLibraryMap.snapshot(h.snapshotItems()).base64EncodedString())
        }
        #expect(Set(results).count == 1)
        // Items whose key and item disagree are left alone.
        var h = CloudHistory()
        #expect(h.apply(CloudHistory.playKey("v1", 1000), CloudHistory.playItem(song, 999, nil), c1) == nil)
        #expect(h.apply("clear:9:1", CloudHistory.clearItem(9, 1, nil), c1) == nil)
        #expect(h.apply("play:v1:01", CloudHistory.playItem(song, 1, nil), c1) == nil)
    }

    @Test func unsentPlaysWaitWhileTheNewestMayStillPlay() {
        let s = Song(id: "v1", title: "One", artist: "A")
        let now: Int64 = 10_000_000
        let records = [PlayRecord(song: s, date: Date(timeIntervalSince1970: 1000), seconds: 60),
                       PlayRecord(song: s, date: Date(timeIntervalSince1970: Double(now - 60_000) / 1000), seconds: 20)]
        let h = CloudHistory()
        let out = h.unsent(records, nowMs: now)
        #expect(out.map(\.0) == [CloudHistory.playKey("v1", 1_000_000)])
        #expect(out[0].1["heard_ms"].int64 == 60_000)
    }

    // MARK: Registers and how songs travel

    @Test func clocksOrderAsOpsDo() {
        let a = CloudClock(ms: 5, count: 1, device: "aa"), b = CloudClock(ms: 5, count: 1, device: "ab"), c = CloudClock(ms: 5, count: 2, device: "00")
        #expect(a < b && b < c)
        var m = CloudMirror()
        m.set("likes", "song:x", b, .object(["id": .string("x")]))
        #expect(m.clock("likes", "song:x") == b)
        m.set("likes", "song:x", c, nil)
        #expect(m.value("likes", "song:x") == nil)
        #expect(m.snapshotItems("likes").count == 1)
    }

    @Test func songsTravelAsKodaForAndroidWritesThem() throws {
        // As Koda for Android's CloudLibrary.songJson writes a song.
        let android = #"{"album":{"id":"MPREb_1","title":"Album"},"artistLine":"Artist","artists":[{"id":"UC1","name":"Artist"}],"artwork":{"height":0,"url":"https://i.ytimg.com/x.jpg","width":0},"duration":215.5,"id":"dQw4w9WgXcQ","isVideo":false,"title":"Song","year":2009}"#
        let s = try #require(CloudLibraryMap.song(CJ.parse(android)))
        #expect(s.id == "dQw4w9WgXcQ" && s.title == "Song" && s.artist == "Artist" && s.artistId == "UC1")
        #expect(s.album == "Album" && s.albumId == "MPREb_1" && s.duration == 216 && s.thumbnail == "https://i.ytimg.com/x.jpg")
        let back = CloudLibraryMap.songJSON(s)
        #expect(back["id"].string == s.id && back["artistLine"].string == "Artist" && back["album"]["id"].string == "MPREb_1")
        #expect(back["artists"].array?.first?["id"].string == "UC1")
        // The change envelope.
        let change = CloudLibraryMap.change(key: "song:" + s.id, value: back)
        let (k, v) = try #require(CloudLibraryMap.read(change))
        #expect(k == "song:dQw4w9WgXcQ" && v == back)
        #expect(CloudLibraryMap.read(Data(#"{"k":"song:x","v":null}"#.utf8))?.1 == nil)
    }

    @Test func savedItemsUseAndroidsKeys() {
        let album = MusicCard(kind: .album, id: "MPREb_abc", title: "A", subtitle: "B")
        let olak = MusicCard(kind: .album, id: "OLAK5uy_xyz", title: "A", subtitle: "B")
        let list = MusicCard(kind: .playlist, id: "VLPLabc", title: "L", subtitle: "S")
        let artist = MusicCard(kind: .artist, id: "UCabc", title: "Ar", subtitle: "")
        #expect(CloudLibraryMap.savedKey(album) == "album:MPREb_abc")
        #expect(CloudLibraryMap.savedKey(olak) == "playlist:OLAK5uy_xyz")
        #expect(CloudLibraryMap.savedKey(list) == "playlist:PLabc")
        #expect(CloudLibraryMap.savedKey(artist) == "artist:UCabc")
        let synced = CJ.parse(#"{"id":"MPREb_abc","title":"A","artistLine":"B","artists":[{"id":"UCx","name":"B"}],"kind":"album","year":2020}"#)
        let json = CloudLibraryMap.savedJSON(album, key: "album:MPREb_abc", synced: synced)
        #expect(json["artists"].array?.count == 1 && json["kind"].string == "album" && json["year"].int64 == 2020)
        let card = CloudLibraryMap.card(key: "playlist:PLabc", value: CloudLibraryMap.savedJSON(list, key: "playlist:PLabc", synced: nil))
        #expect(card?.id == "VLPLabc" && card?.kind == .playlist)
        #expect(CloudLibraryMap.card(key: "album:MPREb_other", value: json) == nil)
        #expect(CloudLibraryMap.keepReadable("album:MPREb_abc", CloudLibraryMap.keepItem))
        #expect(!CloudLibraryMap.keepReadable("song:x", CloudLibraryMap.keepItem))
    }

    @Test func registerSnapshotsAreInKeyOrder() throws {
        let items = [CloudLibraryMap.SnapItem(key: "song:b", value: nil, clock: CloudClock(ms: 2, count: 0, device: "aa")),
                     CloudLibraryMap.SnapItem(key: "album:a", value: .object(["id": .string("a")]), clock: CloudClock(ms: 1, count: 3, device: "bb"))]
        let body = CloudLibraryMap.snapshot(items)
        #expect(String(decoding: body, as: UTF8.self) == #"{"items":[{"c":[1,3,"bb"],"k":"album:a","v":{"id":"a"}},{"c":[2,0,"aa"],"k":"song:b","v":null}]}"#)
        let back = try #require(CloudLibraryMap.readSnapshot(body))
        #expect(back.map(\.key) == ["album:a", "song:b"])
        #expect(back[1].value == nil && back[0].clock.count == 3)
    }
}

/// Two accounts of this client against a pretend server: what one writes the other reads, through
/// pairing, a saved and reloaded state, and an epoch rotation with its key updates.
@Suite("Koda Cloud accounts end to end")
struct CloudAccountTests {
    /// Turns a push body into another device's pull page, as the server would.
    static func pullPage(from writer: CloudAccount, push: Data, cursor: String) throws -> Data {
        var page = CloudPB.Enc()
        for raw in try CloudReply(push).all(1) {
            let op = try CloudReply(raw)
            page = page.bytes(1, CloudPB.Enc().bytes(1, writer.deviceId).string(2, op.string(1)).uint(3, op.u64(2)).uint(4, op.u64(3))
                .bytes(5, op.bytes(4)).finish())
        }
        return page.string(2, cursor).finish()
    }

    static func chainPage(_ chain: CloudChain) -> Data {
        var e = CloudPB.Enc()
        for l in chain.links { e = e.bytes(1, l.encoded) }
        return e.finish()
    }

    @Test func writesReachTheOtherDevice() throws {
        let created = try CloudAccount.create(origin: "https://cloud.example.org", name: "iPhone", platform: "ios", nowMs: 1_000)
        let a = created.account
        #expect(created.words.split(separator: " ").count == 24)
        #expect(a.devices.first?.name == "iPhone")
        // B joins through the pairing exchange.
        let mb = CloudBytes.random(16)
        let dsk = CloudCrypto.newSigningSeed(), dxk = CloudBytes.random(32), bId = CloudBytes.random(16)
        var e = try CloudExistingDevice.start(sid: a.sid, mailbox: mb, chain: try #require(a.chain), secrets: try #require(a.secrets), nowMs: 2_000)
        var (n, out) = try CloudNewDevice.start(sid: a.sid, mailbox: mb, deviceId: bId, dskPublic: try CloudCrypto.publicKey(seed: dsk),
                                                dxkPublic: try CloudCrypto.x25519Public(privateKey: dxk), nowMs: 2_000)
        func body(_ o: [CloudPairOutput]) -> Data? { for x in o { if case .post(_, let b) = x { return b } }; return nil }
        var toN = try e.receive(try #require(body(out)), nowMs: 2_001)
        out = try n.receive(try #require(body(toN)), nowMs: 2_002)
        _ = try e.receive(try #require(body(out)), nowMs: 2_003)
        out = try n.confirm(dskSeed: dsk, nowMs: 2_004)
        _ = try e.confirm(nowMs: 2_005)
        toN = try e.receive(try #require(body(out)), nowMs: 2_006)
        guard case .append(let link) = toN[0] else { Issue.record("append"); return }
        try a.takeLink(link)
        toN = try e.appended(nowMs: 2_007)
        _ = try n.receive(try #require(body(toN)), nowMs: 2_008)
        let b = CloudAccount(origin: a.origin, accountId: a.accountId, deviceId: bId, dskSeed: dsk, dxkPrivate: dxk)
        #expect(try !b.takeChainPage(Self.chainPage(try #require(a.chain))))
        out = try n.chainFetched(chain: try #require(b.chain), dxkPrivate: dxk, updates: [], nowMs: 2_009)
        guard case .install(let secrets) = out[0] else { Issue.record("install"); return }
        b.install(secrets)
        #expect(b.keyState == .current)

        // A likes a song; B pulls it.
        let like = CloudLibraryMap.change(key: "song:abc", value: CloudLibraryMap.songJSON(Song(id: "abc", title: "T", artist: "Ar")))
        let clock = try a.write(collection: "likes", change: like, nowMs: 3_000)
        #expect(clock.ms == 3_000 && clock.device == a.deviceHex)
        let (push, count) = try #require(a.pushBody())
        #expect(count == 1)
        a.pushed(count)
        let pulled = try b.takePull(try Self.pullPage(from: a, push: push, cursor: "1"), nowMs: 3_100)
        #expect(pulled.changes.count == 1 && pulled.refused == 0)
        #expect(pulled.changes.first?.change == like)
        #expect(b.cursor == "1")
        // The same page again applies nothing.
        #expect(try b.takePull(try Self.pullPage(from: a, push: push, cursor: "1"), nowMs: 3_200).changes.isEmpty)
        #expect(b.ackBody() != nil)
        b.acked()
        #expect(b.ackBody() == nil)

        // B's state survives saving and loading.
        let reloaded = try CloudAccount.load(keys: b.keys, state: try b.stateData())
        #expect(reloaded.chain?.headHash == b.chain?.headHash)
        #expect(reloaded.cursor == "1")
        #expect(reloaded.keyState == .current)

        // A rotates the epoch; B takes its key update and reads ops under the new epoch.
        let append = try a.rotateEpochBody(nowMs: 4_000)
        let req = try CloudReply(append)
        let linkBytes = try CloudReply(req.bytes(1))
        #expect(req.all(3).count == 2)
        try a.chainWritten()
        #expect(a.chain?.epoch == 1 && a.secrets?.newestEpoch == 1)
        #expect(try !b.takeChainPage(CloudPB.Enc().bytes(1, CloudPB.Enc().bytes(1, linkBytes.bytes(1)).bytes(2, linkBytes.bytes(2)).finish()).finish()))
        #expect(b.keyState == .missing)
        var updates = CloudPB.Enc()
        for u in req.all(3) {
            let x = try CloudReply(u)
            if x.bytes(1) == b.deviceId { updates = updates.bytes(1, CloudPB.Enc().uint(1, a.chain!.headSeq).bytes(2, x.bytes(2)).finish()) }
        }
        #expect(try !b.takeKeyUpdatesPage(updates.finish()))
        #expect(try b.applyKeyUpdates() == .current)
        try a.write(collection: "likes", change: CloudLibraryMap.change(key: "song:abc", value: nil), nowMs: 5_000)
        let (push2, _) = try #require(a.pushBody())
        let second = try b.takePull(try Self.pullPage(from: a, push: push2, cursor: "2"), nowMs: 5_100)
        #expect(second.changes.count == 1)
        #expect(CloudLibraryMap.read(second.changes[0].change)?.1 == nil)

        // Self messages between them under the new epoch.
        let ct = try a.sealSelf(.presence(CloudLiveCore.Presence(mode: .music, item: nil, positionMs: 1, atServerMs: 5_000, playing: true,
                                                                 ratePermille: 1000, queueLength: 0, volumePercent: 50)), nowMs: 5_000)
        let msg = try b.openSelf(from: a.deviceId, ciphertext: ct, nowMs: 5_000)
        guard case .presence(let p) = msg.body else { Issue.record("presence"); return }
        #expect(p.volumePercent == 50)
        #expect(throws: CloudError.self) { try b.openSelf(from: a.deviceId, ciphertext: ct, nowMs: 5_000) }

        // A snapshot B writes restores on a third reader.
        let (made, parts) = try b.snapshotBody(collection: "likes", body: CloudLibraryMap.snapshot([]), nowMs: 6_000)
        #expect(parts == 1)
        let created2 = try CloudReply(made)
        #expect(created2.string(1) == "likes")
        let part = try b.snapshotPart(1)
        let listing = CloudPB.Enc().bytes(1, CloudPB.Enc().bytes(1, CloudBytes.random(16)).bytes(2, b.deviceId).string(3, "likes").uint(4, 1)
            .bytes(5, created2.all(3)[0]).uint(6, created2.u64(4)).uint(7, 1).finish()).finish()
        let c = CloudAccount(origin: a.origin, accountId: a.accountId, deviceId: a.deviceId, dskSeed: a.dskSeed, dxkPrivate: a.dxkPrivate)
        c.install(try #require(a.secrets)); c.setChain(try #require(a.chain))
        let pick = try #require(try c.snapshotPick(list: listing, collection: "likes"))
        #expect(pick.parts == 1)
        try c.snapshotTakePart(1, body: part)
        let restored = try c.snapshotRestore()
        #expect(restored.collection == "likes")
    }

    @Test func pairingLinksAndCodes() throws {
        let link = CloudPairing.link(origin: "https://koda-cloud.ivorisnoob.lol", mailbox: Data(repeating: 7, count: 16))
        #expect(link.hasPrefix("koda-cloud://pair?v=1&s=https%3A%2F%2Fkoda-cloud.ivorisnoob.lol&m="))
        let read = try CloudPairing.readLink(link)
        #expect(read.origin == "https://koda-cloud.ivorisnoob.lol" && read.mailbox == Data(repeating: 7, count: 16))
        #expect(CloudQRScanner.accept(" " + link + "\n") == link)
        #expect(CloudQRScanner.accept("https://example.com") == nil)
        #expect(CloudQRCodeView.image(link) != nil)
        #expect(throws: CloudError.self) { try CloudPairing.readLink("koda-cloud://pair?v=1&s=x&s=y&m=aa") }
        #expect(throws: CloudError.self) { try CloudPairing.readLink(link.uppercased()) }
        #expect(try KodaCloud.origin("koda-cloud.ivorisnoob.lol") == "https://koda-cloud.ivorisnoob.lol")
        #expect(throws: CloudError.self) { try KodaCloud.origin("http://example.com") }
    }
}
