import Foundation

/// The arithmetic of Smooth motion, kept free of AVFoundation so it can be tested.
///
/// All times are item times in seconds (the video's own timeline, what `AVPlayerItemVideoOutput`
/// stamps on each decoded frame). The display asks, once per screen refresh, "what does the
/// picture look like at item time t?", where t is the item time at the moment the refresh reaches
/// the glass: the two decoded frames around t are A and B, and the answer is the frame drawn at
/// phase (t - A) / (B - A) between them.
///
/// Port of the timing half of Koda for Android's `FrameInterpolation.kt` (its `OutputClock`): the
/// in-between frames sit on a fixed grid of phases per source pair, so every pair is drawn the same
/// way and the motion is even; a refresh shows the grid phase nearest to its own.
nonisolated enum SmoothMotionTiming {
    /// The indices of the decoded frames that bracket `t`: the last frame at or before it and the one
    /// after. Nil when `t` is before the first frame or at or after the last one (no later frame yet).
    /// `times` must be in increasing order.
    static func bracket(_ times: [Double], at t: Double) -> (a: Int, b: Int)? {
        guard times.count >= 2, t >= times[0] else { return nil }
        // Binary search for the last time <= t.
        var lo = 0, hi = times.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if times[mid] <= t { lo = mid } else { hi = mid - 1 }
        }
        guard lo + 1 < times.count else { return nil }
        return (lo, lo + 1)
    }

    /// Where `t` falls between frame times `a` and `b`, from 0 (at A) to 1 (at B), clamped.
    static func factor(a: Double, b: Double, t: Double) -> Double {
        guard b > a else { return 0 }
        return min(1, max(0, (t - a) / (b - a)))
    }

    /// The item time that will be on screen at host time `targetHost`, from one reading of the
    /// player's clock (`anchorItem` at `anchorHost`) and its rate. `latency` is how long after the
    /// target refresh the frame really appears (the display layer's own delay), in host seconds:
    /// the frame drawn now has to be the one for that later moment, or the picture trails the sound.
    static func itemTime(atHost targetHost: Double, anchorHost: Double, anchorItem: Double,
                         rate: Double, latency: Double = 0) -> Double {
        anchorItem + (targetHost + latency - anchorHost) * rate
    }

    /// The source frame rate from decoded frame times: the median spacing, so one dropped or late
    /// frame doesn't change it. Nil until there are four frames.
    static func frameRate(_ times: [Double]) -> Double? {
        guard times.count >= 4 else { return nil }
        let deltas = zip(times.dropFirst(), times).map { $0 - $1 }.filter { $0 > 0.001 && $0 < 0.5 }.sorted()
        guard !deltas.isEmpty else { return nil }
        return 1 / deltas[deltas.count / 2]
    }

    /// How many steps each source interval is split into, so every refresh lands on a step: the
    /// refreshes fall on multiples of 1 / ratio of a source frame, so for a ratio p / q the steps are
    /// p (30 into 120 is 4; 24 into 60 is 5 / 2, so fifths, alternately two and three refreshes a
    /// frame; 25 into 60 is 12 / 5). Within 1.5%, as Android's clock snaps (23.976 into 120 is 5).
    /// 1 means nothing to draw in between.
    static func phaseSteps(sourceFPS: Double, displayFPS: Double, rate: Double = 1) -> Int {
        let effective = sourceFPS * max(abs(rate), 0.01)
        guard effective > 0, displayFPS > 0 else { return 1 }
        let ratio = displayFPS / effective
        guard ratio >= 1.5 else { return 1 }
        for p in max(2, Int((ratio * 0.985).rounded(.up)))...16 {
            let q = Double(p) / ratio
            if q.rounded() >= 1, abs(q - q.rounded()) < 0.015 * q { return p }
        }
        return min(Int(ratio.rounded(.up)) * 2, 16)
    }

    /// The in-between phases to draw for every source pair: k / steps for k in 1 ..< steps.
    static func phases(steps: Int) -> [Double] {
        guard steps >= 2 else { return [] }
        return (1..<steps).map { Double($0) / Double(steps) }
    }

    /// The grid phases the screen's refreshes will land on between frames `a` and `b`, given the item
    /// time of the next refresh and the item time between refreshes. Only these are worth drawing:
    /// at 24 fps on 60 Hz that's two or three per pair, not the whole grid.
    static func tickPhases(a: Double, b: Double, nextTick: Double, tickStep: Double, grid: [Double]) -> [Double] {
        guard b > a, tickStep > 0, !grid.isEmpty else { return [] }
        var t = nextTick
        if t < a { t += ((a - t) / tickStep).rounded(.up) * tickStep }
        var out: [Double] = []
        var guardCount = 0
        while t < b, guardCount < 64 {
            let f = (t - a) / (b - a)
            let nearest = nearestPhase(f, available: grid)
            if nearest > 0, nearest < 1, !out.contains(nearest) { out.append(nearest) }
            t += tickStep
            guardCount += 1
        }
        return out.sorted()
    }

    /// Snap phases to a processor that only draws on a binary grid (Apple's low-latency frame
    /// interpolation draws at j / 2^n for `numberOfInterpolatedFrames` n). Returns the n to configure
    /// and the snapped, de-duplicated phases.
    static func binaryGrid(for phases: [Double], maxFrames: Int = 3) -> (frames: Int, phases: [Double]) {
        guard !phases.isEmpty else { return (1, []) }
        // The finest step needed: the smallest gap between neighbours, or to the ends.
        let points = [0] + phases.sorted() + [1]
        let gap = zip(points.dropFirst(), points).map { $0 - $1 }.min() ?? 0.5
        var n = 1
        while n < maxFrames, 1 / pow(2, Double(n)) > gap * 1.01 { n += 1 }
        let grid = pow(2, Double(n))
        var snapped: [Double] = []
        for p in phases {
            let j = min(grid - 1, max(1, (p * grid).rounded()))
            let s = j / grid
            if !snapped.contains(s) { snapped.append(s) }
        }
        return (n, snapped.sorted())
    }

    /// Which drawn phase shows at `factor`: the nearest of 0 (frame A), the in-between phases that
    /// are ready, and 1 (frame B). A refresh never shows a frame further from its moment than that.
    static func nearestPhase(_ factor: Double, available: [Double]) -> Double {
        var best = 0.0
        for p in [1.0] + available where abs(p - factor) < abs(best - factor) { best = p }
        return best
    }

    /// The time jumped (a seek, a new item, a loop): frames held from before are no use.
    static func isDiscontinuity(previous: Double?, now: Double, frameInterval: Double) -> Bool {
        guard let previous else { return false }
        return now < previous - max(frameInterval, 0.05) || now > previous + 1
    }
}

/// Why Smooth motion is or isn't drawing in-between frames right now.
nonisolated enum SmoothMotionState: Equatable, Sendable {
    case off
    case unsupported
    case lowPower
    case hot
    /// Picture in Picture, AirPlay or Cast holds the video, or the page is in the background.
    case elsewhere
    case paused
    case measuring
    /// The source is already smooth enough (above 30 fps, or sped up past what the screen shows).
    case notNeeded(fps: Int)
    /// The processor fell behind or failed on this video; off until the next one.
    case cannotKeepUp
    case active(sourceFPS: Int, displayFPS: Int)

    var isActive: Bool { if case .active = self { true } else { false } }
}

/// The rules for when Smooth motion runs, from Koda for Android's `FrameInterpolationControl`:
/// off unless chosen, paused on battery saver (Low Power Mode) or when the phone is hot (thermal
/// state serious or worse; Android pauses at "moderate", which on iOS is the ordinary warm state
/// after a few minutes of video), and only for sources of 30 fps or less.
nonisolated enum SmoothMotionGate {
    static let maxSourceFPS = 31.0

    static func state(enabled: Bool, supported: Bool, lowPower: Bool, thermal: ProcessInfo.ThermalState,
                      elsewhere: Bool, rate: Double, sourceFPS: Double?, displayFPS: Double) -> SmoothMotionState {
        guard enabled else { return .off }
        guard supported else { return .unsupported }
        if lowPower { return .lowPower }
        if thermal == .serious || thermal == .critical { return .hot }
        if elsewhere { return .elsewhere }
        guard let sourceFPS else { return .measuring }
        if sourceFPS > maxSourceFPS { return .notNeeded(fps: Int(sourceFPS.rounded())) }
        if rate == 0 { return .paused }
        if SmoothMotionTiming.phaseSteps(sourceFPS: sourceFPS, displayFPS: displayFPS, rate: rate) < 2 {
            return .notNeeded(fps: Int((sourceFPS * abs(rate)).rounded()))
        }
        return .active(sourceFPS: Int(sourceFPS.rounded()), displayFPS: Int(displayFPS.rounded()))
    }
}
