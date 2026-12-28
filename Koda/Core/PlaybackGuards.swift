import Foundation
import Synchronization

/// Whether YouTube's bot check recently refused a stream in a way no fresh identity could fix: a
/// just-minted visitorData was refused as well, or NewPipe (which mints its own visitorData for
/// every client) was refused too. That is a verdict on the address, not on one token.
///
/// Ported from Koda for Android (`BotCheckVerdict`): the verdict changes only the automatic work
/// that would repeat the refusal (preview probes, silent retries). A request the viewer makes
/// still goes out, and may replace the token within `ReplacementBudget`.
nonisolated enum BotCheckVerdict {
    static let hold: TimeInterval = 3 * 60
    private static let refusedAt = Mutex<Date?>(nil)

    static func isActive(now: Date = .now) -> Bool {
        guard let at = refusedAt.withLock({ $0 }) else { return false }
        let age = now.timeIntervalSince(at)
        return age >= 0 && age < hold
    }

    /// Starts the hold. One already running is not extended: what the viewer asks for still goes
    /// out during it, and restarting the clock on each refusal would keep automatic recovery off
    /// for as long as they keep trying.
    static func note(videoId: String, now: Date = .now) {
        if isActive(now: now) { return }
        refusedAt.withLock { $0 = now }
        AppLog.event(.player, "bot check refused \(videoId) with a fresh identity; holding automatic retries for \(Int(hold))s")
    }

    /// A stream resolved, so the address is being served again.
    static func clearOnSuccess() {
        let had = refusedAt.withLock { at -> Bool in
            let was = at != nil
            at = nil
            return was
        }
        if had { AppLog.event(.player, "stream resolved; bot-check verdict cleared") }
    }

    /// The identity or the network changed, so the verdict describes neither.
    static func reset() { refusedAt.withLock { $0 = nil } }
}

/// How many fresh visitorData tokens may be minted for refusals within a window.
///
/// A brand-new anonymous visitor every few seconds from one address is exactly the pattern
/// YouTube's bot check is built to catch, so replacing more often than a real refusal streak makes
/// the refusals worse. Past the budget the caller keeps the token it has. Ported from Koda for
/// Android (`ReplacementBudget`).
nonisolated final class ReplacementBudget: Sendable {
    private let max: Int
    private let window: TimeInterval
    private let times = Mutex<[Date]>([])

    init(max: Int = 4, window: TimeInterval = 10 * 60) {
        self.max = max
        self.window = window
    }

    func allows(now: Date = .now) -> Bool {
        times.withLock { entries in
            prune(&entries, now: now)
            return entries.count < max
        }
    }

    func record(now: Date = .now) {
        times.withLock { entries in
            prune(&entries, now: now)
            entries.append(now)
        }
    }

    /// A new network: the verdicts the old address earned do not apply to it.
    func reset() { times.withLock { $0 = [] } }

    private func prune(_ entries: inout [Date], now: Date) {
        let window = self.window
        entries.removeAll { date in
            let age = now.timeIntervalSince(date)
            return age < 0 || age >= window
        }
    }
}

nonisolated enum ConnectionNetwork: Equatable, Sendable { case wifi, mobile }
nonisolated enum ConnectionRefusal: Equatable, Sendable { case botCheck }

/// Advice for a refusal that nothing inside the app can fix, as Koda for Android's
/// `ConnectionRefusal` does: by the time one reaches the screen a fresh visitorData was already
/// tried, so what fixes it is a different address — which is the viewer's to get.
nonisolated struct ConnectionAdvice: Equatable, Sendable {
    var refusal: ConnectionRefusal
    var network: ConnectionNetwork

    /// Nil when offline (changing network is the wrong advice) or when the failure is about the
    /// video (private, age-restricted) rather than the connection.
    static func forPlayback(isBotCheck: Bool, verdictActive: Bool, isOnline: Bool, isWiFi: Bool) -> ConnectionAdvice? {
        guard isOnline, isBotCheck || verdictActive else { return nil }
        return ConnectionAdvice(refusal: .botCheck, network: isWiFi ? .wifi : .mobile)
    }
}
