import Foundation

/// An explicit YouTube challenge ends anonymous resolution, including background probes.
nonisolated struct PlaybackVerification: LocalizedError, Sendable {
    let reason: String
    /// Only an explicit challenge in the current response qualifies.
    var isBotCheck = false
    /// Whether the refusal is about the identity presented rather than the video itself:
    /// `LOGIN_REQUIRED` (YouTube's bot check in every language, and what a token-less or refused
    /// `/player` answers) or a bot-check message under another status. Worth one replacement of
    /// the visitorData before giving up.
    var refusesIdentity = false

    var errorDescription: String? { reason }

    /// An answer with status OK but no `streamingData`: Koda for Android's `readPlayerAnswer`
    /// reads that as the same identity refusal a token-less `/player` gets.
    static var identityRefused: PlaybackVerification {
        PlaybackVerification(reason: String(localized: "YouTube requires verification to play this video."),
                             isBotCheck: false, refusesIdentity: true)
    }

    static func challenge(_ response: J) -> PlaybackVerification? {
        let status = response.path("playabilityStatus.status").string ?? ""
        guard !status.isEmpty, status != "OK" else { return nil }
        let reason = InnerTube.refusal(response, status: status)
        let normalized = reason.lowercased().replacingOccurrences(of: "’", with: "'")
        let bot = normalized.contains("not a bot") || normalized.contains("روبوت")
        guard bot || status == "LOGIN_REQUIRED" || status == "AGE_CHECK_REQUIRED" else { return nil }
        return PlaybackVerification(reason: bot || reason == status
            ? String(localized: "YouTube requires verification to play this video.")
            : reason,
            isBotCheck: bot,
            refusesIdentity: bot || status == "LOGIN_REQUIRED")
    }

}

nonisolated extension InnerTube {
    @TaskLocal static var playbackAccount: UUID?

    static func shouldTryAccount(after error: Error) -> Bool {
        if error is PlaybackVerification { return true }
        if case InnerTubeError.noStream = error { return true }
        return false
    }

    /// Only the watch page can ask for account playback. Never send credentials to
    /// native clients, previews, download workers, or the stream host.
    @concurrent func watchStream(videoId: String, purpose: StreamPurpose, fresh: Bool = false) async throws -> StreamInfo {
        let scope = streamScope
        let account = AccountSession.shared.active
        do {
            return try await playbackStream(videoId: videoId, purpose: purpose, fresh: fresh)
        } catch let challenge where Self.shouldTryAccount(after: challenge) {
            try Task.checkCancellation()
            guard let account, !account.expired, !(await IncognitoMode.isOn),
                  streamScope == scope, AccountSession.shared.active?.id == account.id else { throw challenge }
            let response: J
            do {
                response = try await Self.$playbackAccount.withValue(account.id) {
                    try await web("player", ["videoId": videoId])
                }
            } catch {
                try Task.checkCancellation()
                if (error as? URLError)?.code == .cancelled { throw error }
                guard streamScope == scope, AccountSession.shared.active?.id == account.id,
                      !(await IncognitoMode.isOn) else { throw challenge }
                if AccountSession.shared.active?.expired == true {
                    throw PlaybackVerification(reason: String(localized: "Session expired. Sign in again."))
                }
                guard challenge is PlaybackVerification else { throw error }
                throw PlaybackVerification(reason: String(localized: "Could not reach the YouTube player with this account."))
            }
            try Task.checkCancellation()
            guard streamScope == scope, AccountSession.shared.active?.id == account.id,
                  !(await IncognitoMode.isOn) else { throw challenge }
            let info = try Self.accountStream(response, videoId: videoId, purpose: purpose)
            BotCheckVerdict.clearOnSuccess()
            return info
        }
    }

    /// The latest response supersedes the guest challenge. An accepted WEB
    /// response may only offer formats that the native player cannot use.
    static func accountStream(_ response: J, videoId: String, purpose: StreamPurpose) throws -> StreamInfo {
        if let info = verifiedStream(response, videoId: videoId, purpose: purpose) { return info }
        if let challenge = PlaybackVerification.challenge(response) { throw challenge }
        let status = response.path("playabilityStatus.status").string ?? ""
        if !status.isEmpty, status != "OK" {
            let reason = refusal(response, status: status)
            if RemovedVideo.matches(reason) { throw RemovedVideo() }
            if reason != status { throw PlaybackVerification(reason: reason) }
        }
        throw InnerTubeError.noStream
    }

    static func verifiedStream(_ response: J, videoId: String, purpose: StreamPurpose) -> StreamInfo? {
        guard response.path("playabilityStatus.status").string == "OK",
              response.path("videoDetails.videoId").string == videoId else { return nil }
        let info = parseStream(response)
        return purpose.accepts(info) ? info : nil
    }
}
