import CoreVideo
import Foundation
import Testing
@testable import Koda

/// Smooth motion: the timing rules (which frames bracket a refresh, the phase, the clock) and an
/// interpolator run on two synthetic frames.
@Suite nonisolated struct SmoothMotionTests {
    // MARK: Bracketing

    @Test func bracketFindsTheFramesAroundATime() {
        let times: [Double] = [0, 1.0 / 24, 2.0 / 24, 3.0 / 24]
        #expect(SmoothMotionTiming.bracket(times, at: 0.05)! == (1, 2))
        // Exactly on a frame: that frame is A.
        #expect(SmoothMotionTiming.bracket(times, at: 2.0 / 24)! == (2, 3))
        #expect(SmoothMotionTiming.bracket(times, at: 0)! == (0, 1))
    }

    @Test func noBracketBeforeTheFirstOrFromTheLastFrame() {
        let times = [1.0, 1.04, 1.08]
        #expect(SmoothMotionTiming.bracket(times, at: 0.9) == nil)
        #expect(SmoothMotionTiming.bracket(times, at: 1.08) == nil)
        #expect(SmoothMotionTiming.bracket(times, at: 1.2) == nil)
        #expect(SmoothMotionTiming.bracket([1.0], at: 1.0) == nil)
    }

    @Test func factorIsThePlaceBetweenTheTwoFrames() {
        #expect(SmoothMotionTiming.factor(a: 1, b: 2, t: 1.25) == 0.25)
        #expect(SmoothMotionTiming.factor(a: 1, b: 2, t: 0.5) == 0)
        #expect(SmoothMotionTiming.factor(a: 1, b: 2, t: 3) == 1)
        #expect(SmoothMotionTiming.factor(a: 2, b: 2, t: 2) == 0)
    }

    // MARK: The clock (A/V sync)

    @Test func itemTimeFollowsThePlayerClockToTheRefresh() {
        // Player at 10 s at host 100 s; the refresh lands 8.3 ms later.
        let t = SmoothMotionTiming.itemTime(atHost: 100.0083, anchorHost: 100, anchorItem: 10, rate: 1)
        #expect(abs(t - 10.0083) < 1e-9)
        // At 2x the video moves twice as far in the same wait.
        let fast = SmoothMotionTiming.itemTime(atHost: 100.01, anchorHost: 100, anchorItem: 10, rate: 2)
        #expect(abs(fast - 10.02) < 1e-9)
        // Paused: the picture stays where the sound is.
        #expect(SmoothMotionTiming.itemTime(atHost: 105, anchorHost: 100, anchorItem: 10, rate: 0) == 10)
        // Display latency moves the frame chosen later, so it's on time when it appears.
        let late = SmoothMotionTiming.itemTime(atHost: 100, anchorHost: 100, anchorItem: 10, rate: 1, latency: 0.016)
        #expect(abs(late - 10.016) < 1e-9)
    }

    @Test func seeksAndLoopsAreDiscontinuities() {
        #expect(!SmoothMotionTiming.isDiscontinuity(previous: nil, now: 5, frameInterval: 1 / 30))
        #expect(!SmoothMotionTiming.isDiscontinuity(previous: 5, now: 5.0083, frameInterval: 1 / 30))
        #expect(SmoothMotionTiming.isDiscontinuity(previous: 5, now: 2, frameInterval: 1 / 30))
        #expect(SmoothMotionTiming.isDiscontinuity(previous: 5, now: 7, frameInterval: 1 / 30))
    }

    // MARK: Rates and phases

    @Test func frameRateIsTheMedianSpacing() {
        let t24 = (0..<10).map { Double($0) / 24 }
        #expect(abs(SmoothMotionTiming.frameRate(t24)! - 24) < 0.01)
        // One dropped frame doesn't change it.
        var dropped = (0..<10).map { Double($0) / 30 }
        dropped.remove(at: 5)
        #expect(abs(SmoothMotionTiming.frameRate(dropped)! - 30) < 0.01)
        #expect(SmoothMotionTiming.frameRate([0, 0.04, 0.08]) == nil)
    }

    @Test func phaseStepsSplitEachSourceIntervalByTheScreen() {
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 24, displayFPS: 120) == 5)
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 30, displayFPS: 120) == 4)
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 30, displayFPS: 60) == 2)
        // 24 into 60 is 2.5 refreshes a frame: they land on fifths.
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 24, displayFPS: 60) == 5)
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 25, displayFPS: 60) == 12)
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 23.976, displayFPS: 120) == 5)
        // Already as fast as the screen.
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 60, displayFPS: 60) == 1)
        #expect(SmoothMotionTiming.phaseSteps(sourceFPS: 30, displayFPS: 60, rate: 2) == 1)
        #expect(SmoothMotionTiming.phases(steps: 4) == [0.25, 0.5, 0.75])
        #expect(SmoothMotionTiming.phases(steps: 1).isEmpty)
    }

    @Test func binaryGridSnapsToTheLowLatencyProcessor() {
        let g4 = SmoothMotionTiming.binaryGrid(for: [0.25, 0.5, 0.75])
        #expect(g4.frames == 2 && g4.phases == [0.25, 0.5, 0.75])
        let g2 = SmoothMotionTiming.binaryGrid(for: [0.5])
        #expect(g2.frames == 1 && g2.phases == [0.5])
        // Fifths (24 into 120) on eighths: four distinct frames, each within 1/16 of its moment.
        let g5 = SmoothMotionTiming.binaryGrid(for: [0.2, 0.4, 0.6, 0.8])
        #expect(g5.frames == 3)
        #expect(g5.phases.count == 4)
        for (want, got) in zip([0.2, 0.4, 0.6, 0.8], g5.phases) { #expect(abs(want - got) <= 1 / 16 + 1e-9) }
    }

    @Test func eachRefreshShowsTheNearestDrawnPhase() {
        #expect(SmoothMotionTiming.nearestPhase(0.27, available: [0.25, 0.5, 0.75]) == 0.25)
        #expect(SmoothMotionTiming.nearestPhase(0.9, available: [0.25, 0.5, 0.75]) == 1)
        #expect(SmoothMotionTiming.nearestPhase(0.05, available: [0.25, 0.5, 0.75]) == 0)
        // Nothing drawn yet: the nearer real frame.
        #expect(SmoothMotionTiming.nearestPhase(0.4, available: []) == 0)
        #expect(SmoothMotionTiming.nearestPhase(0.6, available: []) == 1)
    }

    @Test func onlyThePhasesTheRefreshesHitAreDrawn() {
        // 24 fps on 60 Hz, refreshes every 1/60 s starting at the pair's start: 0, 0.4, 0.8.
        let grid = SmoothMotionTiming.phases(steps: 5)
        let p = SmoothMotionTiming.tickPhases(a: 1, b: 1 + 1.0 / 24, nextTick: 1, tickStep: 1.0 / 60, grid: grid)
        #expect(p.count == 2)
        #expect(abs(p[0] - 0.4) < 1e-9 && abs(p[1] - 0.8) < 1e-9)
        // A next refresh before the pair: stepped forward into it (0.2, 0.6).
        let q = SmoothMotionTiming.tickPhases(a: 1, b: 1 + 1.0 / 24, nextTick: 1 - 0.2 / 24 - 2.0 / 60, tickStep: 1.0 / 60, grid: grid)
        #expect(q.count == 2)
        #expect(abs(q[0] - 0.2) < 1e-9 && abs(q[1] - 0.6) < 1e-9)
        // 30 on 120: all three in-between steps.
        #expect(SmoothMotionTiming.tickPhases(a: 0, b: 1.0 / 30, nextTick: 0.001, tickStep: 1.0 / 120,
                                              grid: SmoothMotionTiming.phases(steps: 4)) == [0.25, 0.5, 0.75])
    }

    /// 24 fps on a 120 Hz screen: every refresh across a second shows a different picture, and they
    /// step evenly (each 1/5 of a source frame on from the last).
    @Test func twentyFourOnOneTwentyMovesEveryRefresh() {
        let source = (0..<30).map { Double($0) / 24 }
        let phases = SmoothMotionTiming.phases(steps: SmoothMotionTiming.phaseSteps(sourceFPS: 24, displayFPS: 120))
        var positions: [Double] = []
        for k in 0..<100 {
            let t = 0.003 + Double(k) / 120
            guard let (a, b) = SmoothMotionTiming.bracket(source, at: t) else { continue }
            let f = SmoothMotionTiming.factor(a: source[a], b: source[b], t: t)
            positions.append(Double(a) + SmoothMotionTiming.nearestPhase(f, available: phases))
        }
        let steps = zip(positions.dropFirst(), positions).map { $0 - $1 }
        #expect(steps.allSatisfy { abs($0 - 0.2) < 1e-6 })
    }

    // MARK: When it runs

    @Test func gateRunsOnlyForSlowSourcesAndPausesWhenItShould() {
        func state(fps: Double?, enabled: Bool = true, lowPower: Bool = false, thermal: ProcessInfo.ThermalState = .nominal,
                   elsewhere: Bool = false, rate: Double = 1) -> SmoothMotionState {
            SmoothMotionGate.state(enabled: enabled, supported: true, lowPower: lowPower, thermal: thermal,
                                   elsewhere: elsewhere, rate: rate, sourceFPS: fps, displayFPS: 120)
        }
        #expect(state(fps: 24) == .active(sourceFPS: 24, displayFPS: 120))
        #expect(state(fps: 30) == .active(sourceFPS: 30, displayFPS: 120))
        #expect(state(fps: 60) == .notNeeded(fps: 60))
        #expect(state(fps: nil) == .measuring)
        #expect(state(fps: 24, enabled: false) == .off)
        #expect(state(fps: 24, lowPower: true) == .lowPower)
        #expect(state(fps: 24, thermal: .fair) == .active(sourceFPS: 24, displayFPS: 120))
        #expect(state(fps: 24, thermal: .serious) == .hot)
        #expect(state(fps: 24, thermal: .critical) == .hot)
        #expect(state(fps: 24, elsewhere: true) == .elsewhere)
        #expect(state(fps: 24, rate: 0) == .paused)
        #expect(SmoothMotionGate.state(enabled: true, supported: false, lowPower: false, thermal: .nominal,
                                       elsewhere: false, rate: 1, sourceFPS: 24, displayFPS: 120) == .unsupported)
    }

    // MARK: The interpolator on two synthetic frames

    private func frame(value: UInt8, width: Int = 64, height: Int = 36) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                                    kCVPixelBufferMetalCompatibilityKey as String: true]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &buffer)
        let b = try #require(buffer)
        CVPixelBufferLockBaseAddress(b, [])
        let base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            let row = base + y * CVPixelBufferGetBytesPerRow(b)
            for x in 0..<width {
                row[x * 4] = value; row[x * 4 + 1] = value; row[x * 4 + 2] = value; row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(b, [])
        return b
    }

    private func meanGreen(_ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        let base = CVPixelBufferGetBaseAddress(b)!.assumingMemoryBound(to: UInt8.self)
        var sum = 0
        for y in 0..<h { for x in 0..<w { sum += Int(base[y * CVPixelBufferGetBytesPerRow(b) + x * 4 + 1]) } }
        return Double(sum) / Double(w * h)
    }

    /// The Simulator has no VideoToolbox frame processor, so this runs the GPU cross-fade that
    /// stands in for it: black to white, the middle frame is mid grey and the quarter a quarter.
    @Test func interpolatorDrawsTheMiddleFrame() async throws {
        let engine = BlendMotionEngine()
        let black = try frame(value: 0), white = try frame(value: 240)
        let out = try await engine.interpolate(black, white, phases: [0.25, 0.5, 0.75])
        #expect(out.count == 3)
        #expect(CVPixelBufferGetWidth(out[1]) == 64 && CVPixelBufferGetHeight(out[1]) == 36)
        let means = out.map(meanGreen)
        #expect(abs(means[0] - 60) < 4)
        #expect(abs(means[1] - 120) < 4)
        #expect(abs(means[2] - 180) < 4)
    }

    @Test func engineIsAvailable() {
        #expect(SmoothMotionEngines.isSupported)
        #expect(SmoothMotionEngines.make() != nil)
    }
}
