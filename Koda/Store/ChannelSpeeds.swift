import AVFoundation
import Foundation

/// The playback speed the viewer chose for each channel (a lecture channel at 1.5×, say), used again
/// the next time a video from that channel opens. Kept in UserDefaults, on the device only.
nonisolated struct ChannelSpeeds: Sendable {
    static let defaultsKey = "channelSpeeds"
    static let maximumChannels = 300

    var speeds: [String: Float] = [:]
    /// Channels in the order they were last set, oldest first, to forget the oldest past the cap.
    var order: [String] = []

    /// The speed to open a channel's video at: its remembered speed, or normal speed if the previous
    /// video ran at a remembered speed this channel doesn't share; nil leaves the player as it is.
    func rateOnOpen(channelId: String?, currentRate: Float, previousChannelId: String?) -> Float? {
        if let channelId, let saved = speeds[channelId] { return saved == currentRate ? nil : saved }
        if let previousChannelId, speeds[previousChannelId] != nil, currentRate != 1 { return 1 }
        return nil
    }

    /// Remembers the rate the viewer picked: 1× forgets the channel, 0 (paused) is not a choice.
    mutating func remember(_ rate: Float, for channelId: String?) {
        guard let channelId, !channelId.isEmpty, rate > 0, rate.isFinite else { return }
        order.removeAll { $0 == channelId }
        if abs(rate - 1) < 0.01 { speeds[channelId] = nil; return }
        let rounded = (rate * 100).rounded() / 100
        guard (0.25...4).contains(rounded) else { return }
        speeds[channelId] = rounded
        order.append(channelId)
        while order.count > Self.maximumChannels { speeds[order.removeFirst()] = nil }
    }

    static func load(_ defaults: UserDefaults = .standard) -> ChannelSpeeds {
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(Stored.self, from: data) else { return ChannelSpeeds() }
        return ChannelSpeeds(speeds: decoded.speeds, order: decoded.order.filter { decoded.speeds[$0] != nil })
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(Stored(speeds: speeds, order: order)) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    private struct Stored: Codable { var speeds: [String: Float]; var order: [String] }
}

/// The two hooks VideoPlayerModel calls: when a video opens, and when the rate changes.
extension VideoPlayerModel {
    /// The channel whose speed is in effect, to tell a remembered speed from a picked one.
    private static var speedChannel: String?

    /// Call right after `current` changes to a new video.
    func applyChannelSpeed() {
        let store = ChannelSpeeds.load()
        let channel = current?.channelId
        if let rate = store.rateOnOpen(channelId: channel, currentRate: player.defaultRate, previousChannelId: Self.speedChannel) {
            setRate(rate)
        }
        Self.speedChannel = channel
    }

    /// Call when the player's rate changes: a rate the viewer picked while the video plays is kept
    /// for its channel.
    func rememberChannelSpeed() {
        let rate = player.rate
        guard rate > 0, let channel = current?.channelId, channel == Self.speedChannel || Self.speedChannel == nil else { return }
        var store = ChannelSpeeds.load()
        guard store.speeds[channel] != rate, !(store.speeds[channel] == nil && abs(rate - 1) < 0.01) else { return }
        store.remember(rate, for: channel)
        store.save()
    }
}
