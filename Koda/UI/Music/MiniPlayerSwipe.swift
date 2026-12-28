import CoreGraphics

/// The maths behind swiping the music mini player to change song, kept free of SwiftUI so it can be tested.
///
/// Everything here works in physical screen points (x grows to the right), whatever the language.
/// "Next" is a drag toward the leading edge, the way Apple Music's mini player does it: in English
/// you push the song away to the left and the next one comes in from the right; in Arabic the queue
/// reads right to left, so the next song waits on the left and you drag to the right to pull it in.
nonisolated enum MiniPlayerSwipe {
    enum Axis: Equatable { case horizontal, vertical }
    enum Step: Equatable { case next, previous }

    /// How far the finger travels before the gesture picks an axis.
    static let slop: CGFloat = 10
    /// The share of the mini player's width past which letting go changes the song.
    static let commitFraction: CGFloat = 0.35
    /// A flick at least this fast (points per second) changes the song after a short drag.
    static let flickVelocity: CGFloat = 450
    /// The shortest drag a flick counts from, so a tap that slides a little doesn't skip.
    static let flickMinimum: CGFloat = 24

    /// The dominant axis of a drag once it has moved past the slop; nil before that. A diagonal
    /// counts as vertical, so swiping down to close keeps working when the thumb drifts sideways.
    static func axis(for translation: CGSize) -> Axis? {
        let dx = abs(translation.width), dy = abs(translation.height)
        guard max(dx, dy) >= slop else { return nil }
        return dx > dy ? .horizontal : .vertical
    }

    /// The song a horizontal drag of `dx` points moves toward (nil for no movement).
    static func step(for dx: CGFloat, rightToLeft: Bool) -> Step? {
        guard dx != 0 else { return nil }
        // Toward the leading edge (left in English, right in Arabic) is next.
        let towardLeading = rightToLeft ? dx > 0 : dx < 0
        return towardLeading ? .next : .previous
    }

    /// The physical side (+1 right, -1 left) where the neighbouring song in `step` waits.
    static func side(of step: Step, rightToLeft: Bool) -> CGFloat {
        let nextSide: CGFloat = rightToLeft ? -1 : 1
        return step == .next ? nextSide : -nextSide
    }

    /// Where the content is drawn for a finger at `dx`: one to one toward a song that exists,
    /// and with growing resistance toward one that doesn't (nothing before the first song).
    static func offset(for dx: CGFloat, rightToLeft: Bool, canNext: Bool, canPrevious: Bool) -> CGFloat {
        guard let step = step(for: dx, rightToLeft: rightToLeft) else { return 0 }
        let allowed = step == .next ? canNext : canPrevious
        if allowed { return dx }
        // Rubber band: about a third of the distance, never more than 30 points.
        let resisted = 30 * (1 - 1 / (abs(dx) / 90 + 1))
        return dx < 0 ? -resisted : resisted
    }

    /// The song to change to when the finger lifts at `dx` moving at `velocity` (points per second),
    /// or nil to spring back. `width` is the width of the sliding content.
    static func commit(dx: CGFloat, velocity: CGFloat, width: CGFloat, rightToLeft: Bool,
                       canNext: Bool, canPrevious: Bool) -> Step? {
        guard let step = step(for: dx, rightToLeft: rightToLeft) else { return nil }
        guard step == .next ? canNext : canPrevious else { return nil }
        let far = abs(dx) >= max(1, width) * commitFraction
        // A flick counts only in the direction of the drag; flicking back toward the start cancels.
        let flick = abs(dx) >= flickMinimum && abs(velocity) >= flickVelocity && (velocity < 0) == (dx < 0)
        let flickBack = abs(velocity) >= flickVelocity && (velocity < 0) != (dx < 0)
        return (far && !flickBack) || flick ? step : nil
    }
}
