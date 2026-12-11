import Foundation
import Observation
import os

/// One pairing attempt (pairing.md), from either side, as Koda for Android's `CloudPairing.kt`
/// drives it: this device adding a new one (it opens a mailbox and shows its code and QR code), or
/// this device joining an account by scanning that QR code or typing the code. The person compares
/// six digits on both screens; every check is in `CloudPairingCore`.
@MainActor
@Observable
final class CloudPairingSession {
    enum Role { case addDevice, join }

    enum Phase: Equatable {
        case starting
        /// Show this code here; the other device scans `link` as a QR code, or types `code`.
        case showingCode(code: String, link: String)
        /// Both screens show these digits; the person says whether they match.
        case comparing(String)
        /// Confirmed here; waiting for the other device.
        case waiting(String)
        case finishing
        case done
        case failed(String)
    }

    let role: Role
    private(set) var phase: Phase = .starting

    @ObservationIgnored private var newDevice: CloudNewDevice?
    @ObservationIgnored private var existing: CloudExistingDevice?
    @ObservationIgnored private var joining: CloudAccount?
    @ObservationIgnored private var keys: (deviceId: Data, dsk: Data, dxk: Data)?
    @ObservationIgnored private var http: CloudHTTP?
    @ObservationIgnored private var mailboxURL = ""
    @ObservationIgnored private var token = ""
    @ObservationIgnored private var seen: UInt64 = 0
    @ObservationIgnored private var loop: Task<Void, Never>?

    init(role: Role) { self.role = role }

    var isFinished: Bool { if case .done = phase { return true }; if case .failed = phase { return true }; return false }

    private var cloud: KodaCloud { .shared }

    // MARK: Starting

    /// Adds a new device to this device's account.
    func startAddingDevice() {
        loop = Task {
            do {
                guard let a = cloud.account else { throw CloudError.malformed(String(localized: "This device isn't in a Koda Cloud account.")) }
                let http = CloudHTTP(origin: a.origin)
                self.http = http
                // The chain must be the newest this device can see before it states its head.
                let t = try await cloud.session()
                try await cloud.fetchChain(a, token: t)
                guard let chain = a.chain, let secrets = a.secrets else { throw CloudError.malformed("no account secrets") }
                let opened = try CloudReply(try await http.send("POST", "/v1/pairing"))
                let mailbox = try CloudBytes.exact(opened.bytes(1), 16, "mailbox id")
                mailboxURL = CloudBytes.base32(mailbox)
                token = opened.string(2)
                existing = try CloudExistingDevice.start(sid: a.sid, mailbox: mailbox, chain: chain, secrets: secrets, nowMs: KodaCloud.nowMs)
                phase = .showingCode(code: opened.string(3).uppercased(), link: CloudPairing.link(origin: a.origin, mailbox: mailbox))
                try await readMessages()
            } catch { fail(error) }
        }
    }

    /// Joins the account whose device shows `code`, on `server`.
    func startJoining(code: String, server: String) {
        let cleaned = code.lowercased().filter { $0.isLetter || $0.isNumber }
        join(origin: { try KodaCloud.origin(server) }, code: cleaned, scanned: nil)
    }

    /// Joins the account whose device showed the QR code `link`: it names the server and the mailbox.
    func startJoining(link: String) {
        do {
            let read = try CloudPairing.readLink(link.trimmingCharacters(in: .whitespacesAndNewlines))
            join(origin: { read.origin }, code: nil, scanned: read.mailbox)
        } catch {
            phase = .failed(String(localized: "That isn't a Koda Cloud pairing code."))
        }
    }

    private func join(origin: @escaping () throws -> String, code: String?, scanned: Data?) {
        loop = Task {
            do {
                cloud.openActiveProfile()
                guard !cloud.hasAccount else { throw CloudError.malformed(String(localized: "This profile already has a Koda Cloud account.")) }
                let o = try origin()
                let http = CloudHTTP(origin: o)
                self.http = http
                token = CloudBytes.base64url(CloudBytes.random(32))
                var body = CloudPB.Enc()
                if let code { body = body.string(1, code) } else if let scanned { body = body.bytes(2, scanned) }
                let joined = try CloudReply(try await http.send("POST", "/v1/pairing/join", body: body.string(3, token).finish()))
                let mailbox = try CloudBytes.exact(joined.bytes(1), 16, "mailbox id")
                // A QR code's mailbox must be the one joined.
                if let scanned, scanned != mailbox { throw CloudError.conflict(String(localized: "The server joined a different pairing. Start again.")) }
                mailboxURL = CloudBytes.base32(mailbox)
                let k = (CloudBytes.random(16), CloudCrypto.newSigningSeed(), CloudBytes.random(32))
                keys = k
                let (n, out) = try CloudNewDevice.start(sid: CloudAuth.serverId(o), mailbox: mailbox, deviceId: k.0,
                                                        dskPublic: try CloudCrypto.publicKey(seed: k.1), dxkPublic: try CloudCrypto.x25519Public(privateKey: k.2),
                                                        nowMs: KodaCloud.nowMs)
                newDevice = n
                try await handle(out)
                try await readMessages()
            } catch { fail(error) }
        }
    }

    // MARK: The person

    /// The digits match: go on.
    func confirm() {
        guard case .comparing(let digits) = phase else { return }
        phase = .waiting(digits)
        Task {
            do {
                if var n = newDevice, let k = keys {
                    let out = try n.confirm(dskSeed: k.dsk, nowMs: KodaCloud.nowMs)
                    newDevice = n
                    try await handle(out)
                } else if var e = existing {
                    let out = try e.confirm(nowMs: KodaCloud.nowMs)
                    existing = e
                    try await handle(out)
                }
            } catch { fail(error) }
        }
    }

    /// The digits don't match, or the person gave up.
    func cancel() {
        loop?.cancel()
        newDevice?.cancel()
        existing?.cancel()
        if !isFinished { phase = .failed(String(localized: "Pairing was cancelled.")) }
        closeMailbox()
    }

    // MARK: Messages

    private func readMessages() async throws {
        guard let http else { return }
        let deadline = Date().addingTimeInterval(10 * 60)
        while !Task.isCancelled, !isFinished, Date() < deadline {
            let page = try CloudReply(try await http.send("GET", "/v1/pairing/\(mailboxURL)/messages?after=\(seen)", token: token))
            for raw in page.all(1) {
                let m = try CloudReply(raw)
                seen = max(seen, m.u64(1))
                let body = m.bytes(2)
                guard !body.isEmpty else { continue }
                let out: [CloudPairOutput]
                if var n = newDevice { out = try n.receive(body, nowMs: KodaCloud.nowMs); newDevice = n }
                else if var e = existing { out = try e.receive(body, nowMs: KodaCloud.nowMs); existing = e }
                else { continue }
                try await handle(out)
                if isFinished { return }
            }
        }
        if !isFinished && !Task.isCancelled { throw CloudError.ended(String(localized: "The code expired. Start again with a new one.")) }
    }

    /// Does what the exchange asks: post, show the digits, append the link, install the account.
    private func handle(_ outputs: [CloudPairOutput]) async throws {
        guard let http else { return }
        for o in outputs {
            switch o {
            case .post(let seq, let body):
                let post = CloudPB.Enc().uint(1, UInt64(seq)).bytes(2, body).finish()
                _ = try await http.send("PUT", "/v1/pairing/\(mailboxURL)/messages", body: post, token: token)
            case .showDigits(let d):
                if case .waiting = phase {} else { phase = .comparing(d) }
            case .append(let link):
                phase = .finishing
                do {
                    _ = try await http.send("POST", "/v1/chain", body: CloudPB.Enc().bytes(1, link.encoded).finish(), token: try await cloud.session())
                } catch let f as CloudHTTP.Failure where f.code == "chain_conflict" {
                    existing?.cancel()
                    throw CloudError.conflict(String(localized: "The account changed while pairing. Start again."))
                }
                try cloud.pairingAppended(link)
                guard var e = existing else { return }
                let out = try e.appended(nowMs: KodaCloud.nowMs)
                existing = e
                try await handle(out)
            case .fetchChain(let accountId):
                phase = .finishing
                guard let k = keys else { return }
                let a = CloudAccount(origin: http.origin, accountId: accountId, deviceId: k.deviceId, dskSeed: k.dsk, dxkPrivate: k.dxk)
                joining = a
                // The chain and the key updates after the link adding this device (keys.md).
                let t = try await cloud.session(for: a)
                while true {
                    let path = a.chainAfter.map { "/v1/chain?after=\($0)" } ?? "/v1/chain"
                    if try !a.takeChainPage(try await http.send("GET", path, token: t)) { break }
                }
                while true {
                    if try !a.takeKeyUpdatesPage(try await http.send("GET", "/v1/key-updates?after=\(a.keyUpdatesAfter)", token: t)) { break }
                }
                guard var n = newDevice, let chain = a.chain else { return }
                let out = try n.chainFetched(chain: chain, dxkPrivate: k.dxk, updates: a.fetchedKeyUpdates, nowMs: KodaCloud.nowMs)
                newDevice = n
                try await handle(out)
            case .install(let secrets):
                // The account is this device's now: keep it before saying so.
                guard let a = joining else { return }
                a.install(secrets)
                _ = try a.applyKeyUpdates()
                cloud.adoptPaired(a)
                guard var n = newDevice else { return }
                let out = try n.installed(nowMs: KodaCloud.nowMs)
                newDevice = n
                try await handle(out)
                phase = .done
                // Holding the account's keys now, it can seal its own name into the chain.
                Task { await cloud.nameThisDevice(); cloud.syncSoonFromPairing() }
                // Post step 6 again a few times, until E closes the mailbox.
                Task { await repostFinished() }
            case .done:
                phase = .done
                cloud.refreshInfo()
                cloud.syncSoonFromPairing()
                closeMailbox()
            }
        }
    }

    private func repostFinished() async {
        for _ in 0..<5 {
            try? await Task.sleep(for: .seconds(4))
            guard let http, let n = newDevice, case .post(let seq, let body)? = n.finishedPost(nowMs: KodaCloud.nowMs) else { return }
            let post = CloudPB.Enc().uint(1, UInt64(seq)).bytes(2, body).finish()
            do { _ = try await http.send("PUT", "/v1/pairing/\(mailboxURL)/messages", body: post, token: token) } catch { return }
        }
    }

    private func fail(_ error: Error) {
        if error is CancellationError || isFinished { return }
        cloudLog.warning("Koda Cloud pairing failed")
        let reason: String
        switch error {
        case let f as CloudHTTP.Failure: reason = f.friendly
        case let e as CloudError:
            switch e {
            case .badSignature, .refused: reason = String(localized: "The other device's answer didn't check out. Start again.")
            default: reason = KodaCloud.describe(e)
            }
        default: reason = String(localized: "Pairing stopped unexpectedly.")
        }
        phase = .failed(reason)
        if role == .addDevice, existing?.unconfirmed != nil { cloud.refreshInfo() }
        newDevice?.cancel()
        existing?.cancel()
        closeMailbox()
    }

    private func closeMailbox() {
        guard let http, !mailboxURL.isEmpty else { return }
        let path = "/v1/pairing/\(mailboxURL)", t = token
        mailboxURL = ""
        Task { _ = try? await http.send("DELETE", path, token: t) }
    }

    /// The sheet went away: stop reading the mailbox, and give up if it wasn't finished.
    func dispose() {
        if !isFinished { cancel() }
        loop?.cancel()
    }
}
