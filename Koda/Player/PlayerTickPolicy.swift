import Foundation

/// How often the music player reads its position, and where it must look exactly.
///
/// With the app on screen the position is read four times a second (the progress bar, lyrics).
/// In the background or with the screen locked nothing shows it: Lock Screen, Control Center and
/// CarPlay count the elapsed time on themselves from `MPNowPlayingInfo`'s elapsed time and rate,
/// so once a second is enough for the play record and the saved position. What needs exact timing
/// — the crossfade's start and the end of a song that plays on in silence — gets a boundary time
/// observer at those moments instead of being polled.
nonisolated enum PlayerTickPolicy {
    static let visibleInterval: Double = 0.25
    static let hiddenInterval: Double = 1

    static func interval(uiVisible: Bool) -> Double { uiVisible ? visibleInterval : hiddenInterval }

    /// The longest step between two reads still counted as listened time: a seek jumps further.
    /// At one read a second and 2× speed a plain step is 2 s of the song, which a fixed 2 s limit
    /// dropped.
    static func maxListenStep(interval: Double, rate: Float) -> Double {
        max(2, interval * Double(max(rate, 1)) + 1)
    }

    /// The song times at which the player must look exactly, still ahead of `position`, in order:
    /// none while the UI polls fast enough by itself.
    static func boundaryTimes(uiVisible: Bool, crossfadeStart: Double?, endLimit: Double?, position: Double) -> [Double] {
        guard !uiVisible else { return [] }
        let times = [crossfadeStart, endLimit].compactMap { $0 }.filter { $0.isFinite && $0 > position }
        return Array(Set(times)).sorted()
    }
}
