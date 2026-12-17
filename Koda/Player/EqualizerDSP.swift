import AVFoundation
import AudioToolbox
import Foundation
import MediaToolbox
import Synchronization
import os

/// The equalizer's ten bands: octave-spaced peaking filters, as on a graphic equalizer.
nonisolated enum EqualizerBands {
    static let frequencies: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static var count: Int { frequencies.count }
    /// One octave wide: neighbouring bands meet about 3 dB below their peaks.
    static let q = 1.41
    static let gainRange: ClosedRange<Double> = -12...12
    static let preampRange: ClosedRange<Double> = -12...6

    /// "32", "1k", "16k": the label under each slider.
    static func label(_ frequency: Double) -> String {
        frequency >= 1000 ? "\(Int(frequency / 1000))k" : "\(Int(frequency))"
    }
}

/// A second-order filter's coefficients, normalised so a0 = 1 (RBJ Audio EQ Cookbook).
nonisolated struct BiquadCoefficients: Equatable, Sendable {
    var b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

    static let identity = BiquadCoefficients(b0: 1, b1: 0, b2: 0, a1: 0, a2: 0)

    /// A peaking filter: `gainDb` at `frequency`, back to 0 dB away from it. 0 dB is exactly unity.
    static func peaking(frequency: Double, gainDb: Double, q: Double = EqualizerBands.q, sampleRate: Double) -> BiquadCoefficients {
        guard gainDb != 0, sampleRate > 0 else { return .identity }
        // 16 kHz at a 22.05 kHz stream would be past Nyquist: keep the band just below it.
        let f = min(frequency, sampleRate * 0.45)
        let a = pow(10, gainDb / 40)
        let w0 = 2 * Double.pi * f / sampleRate
        let alpha = sin(w0) / (2 * q)
        let cosw = cos(w0)
        let a0 = 1 + alpha / a
        return BiquadCoefficients(b0: (1 + alpha * a) / a0, b1: -2 * cosw / a0, b2: (1 - alpha * a) / a0,
                                  a1: -2 * cosw / a0, a2: (1 - alpha / a) / a0)
    }

    /// The filter's gain in dB at `frequency`: |H(e^jw)|.
    func magnitudeDb(at frequency: Double, sampleRate: Double) -> Double {
        let w = 2 * Double.pi * frequency / sampleRate
        let c1 = cos(w), s1 = sin(w), c2 = cos(2 * w), s2 = sin(2 * w)
        let nr = b0 + b1 * c1 + b2 * c2, ni = -(b1 * s1 + b2 * s2)
        let dr = 1 + a1 * c1 + a2 * c2, di = -(a1 * s1 + a2 * s2)
        let power = (nr * nr + ni * ni) / max(dr * dr + di * di, .leastNormalMagnitude)
        return 10 * log10(max(power, 1e-20))
    }
}

/// What the whole equalizer does to a frequency: every band plus the preamp, in dB. The screen's
/// curve and the tests use it; the audio runs the same coefficients.
nonisolated enum EqualizerResponse {
    static func db(at frequency: Double, gains: [Double], preamp: Double, sampleRate: Double = 48_000) -> Double {
        var total = preamp
        for (band, gain) in zip(EqualizerBands.frequencies, gains) where gain != 0 {
            total += BiquadCoefficients.peaking(frequency: band, gainDb: gain, sampleRate: sampleRate)
                .magnitudeDb(at: frequency, sampleRate: sampleRate)
        }
        return total
    }

    /// `count` points from 20 Hz to 20 kHz, evenly spaced on a log axis.
    static func curve(gains: [Double], preamp: Double, count: Int = 96) -> [Double] {
        (0..<count).map { i in
            let f = 20 * pow(1000, Double(i) / Double(max(count - 1, 1)))
            return db(at: f, gains: gains, preamp: preamp)
        }
    }
}

/// The settings the audio thread follows: written on the main thread, read lock-free by every tap.
/// Each value is its own atomic (a Float's bits); a moment of one band ahead of another is harmless,
/// as the taps glide towards whatever they read.
nonisolated final class EqualizerTarget: Sendable {
    static let shared = EqualizerTarget()

    private let bands: InlineArray<10, Atomic<UInt32>> = InlineArray { _ in Atomic(0) }
    private let preampBits = Atomic<UInt32>(0)

    func set(gains: [Double], preamp: Double) {
        for i in 0..<min(gains.count, 10) {
            bands[i].store(Float(gains[i]).bitPattern, ordering: .relaxed)
        }
        preampBits.store(Float(preamp).bitPattern, ordering: .releasing)
    }

    func gain(_ band: Int) -> Double { Double(Float(bitPattern: bands[band].load(ordering: .relaxed))) }
    var preamp: Double { Double(Float(bitPattern: preampBits.load(ordering: .acquiring))) }
}

/// One tap's filters: per-channel state, the gains it is gliding through, and their coefficients.
/// Everything is allocated up front; `process` allocates nothing, takes no lock and calls no
/// Objective-C, so it is safe on the real-time audio thread.
nonisolated final class EqualizerKernel {
    static let bandCount = 10
    static let maxChannels = 8

    let sampleRate: Double
    private let target: EqualizerTarget
    private let coefficients: UnsafeMutablePointer<Double>   // bandCount × 5
    private let state: UnsafeMutablePointer<Double>          // maxChannels × bandCount × 2
    private let gains: UnsafeMutablePointer<Double>          // bandCount, in dB, where the glide is
    private var preampGain: Double                           // linear
    /// Glide time constant: fast enough to feel live, slow enough that nothing clicks.
    private let smoothing = 0.04

    /// `rampIn`: start from flat and glide to the settings (the equalizer was just turned on while
    /// a song plays); otherwise start at the settings (a new song).
    init(sampleRate: Double, target: EqualizerTarget = .shared, rampIn: Bool) {
        self.sampleRate = sampleRate
        self.target = target
        coefficients = .allocate(capacity: Self.bandCount * 5)
        state = .allocate(capacity: Self.maxChannels * Self.bandCount * 2)
        state.initialize(repeating: 0, count: Self.maxChannels * Self.bandCount * 2)
        gains = .allocate(capacity: Self.bandCount)
        preampGain = rampIn ? 1 : pow(10, target.preamp / 20)
        for band in 0..<Self.bandCount {
            gains[band] = rampIn ? 0 : target.gain(band)
            store(band)
        }
    }

    deinit {
        coefficients.deallocate()
        state.deallocate()
        gains.deallocate()
    }

    private func store(_ band: Int) {
        let c = BiquadCoefficients.peaking(frequency: EqualizerBands.frequencies[band], gainDb: gains[band], sampleRate: sampleRate)
        let p = coefficients + band * 5
        p[0] = c.b0; p[1] = c.b1; p[2] = c.b2; p[3] = c.a1; p[4] = c.a2
    }

    /// Filters `frames` frames of 32-bit float audio in place (interleaved or not).
    func process(_ bufferList: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard frames > 0 else { return }
        // Glide this block's gains towards the target; coefficients change only between blocks,
        // in steps small enough not to be heard.
        let k = 1 - exp(-Double(frames) / (sampleRate * smoothing))
        for band in 0..<Self.bandCount {
            let goal = target.gain(band)
            var now = gains[band]
            guard now != goal else { continue }
            now += (goal - now) * k
            if abs(goal - now) < 0.01 { now = goal }
            gains[band] = now
            store(band)
        }
        let preampGoal = pow(10, target.preamp / 20)
        let preampStart = preampGain
        var preampEnd = preampStart + (preampGoal - preampStart) * k
        if abs(preampGoal - preampEnd) < 0.0005 { preampEnd = preampGoal }
        preampGain = preampEnd

        var channel = 0
        for buffer in UnsafeMutableAudioBufferListPointer(bufferList) {
            let stride = Int(buffer.mNumberChannels)
            guard stride > 0, let data = buffer.mData?.assumingMemoryBound(to: Float.self),
                  Int(buffer.mDataByteSize) >= frames * stride * MemoryLayout<Float>.size else {
                channel += Int(buffer.mNumberChannels)
                continue
            }
            for offset in 0..<stride where channel + offset < Self.maxChannels {
                run(data + offset, stride: stride, frames: frames, channel: channel + offset,
                    preampStart: preampStart, preampEnd: preampEnd)
            }
            channel += stride
        }
    }

    private func run(_ samples: UnsafeMutablePointer<Float>, stride: Int, frames: Int, channel: Int,
                     preampStart: Double, preampEnd: Double) {
        // The preamp, ramped across the block, first.
        let step = (preampEnd - preampStart) / Double(frames)
        if preampStart != 1 || preampEnd != 1 {
            var g = preampStart
            for i in 0..<frames {
                g += step
                samples[i * stride] = Float(Double(samples[i * stride]) * g)
            }
        }
        // Then each band in turn (transposed direct form II, in Double).
        for band in 0..<Self.bandCount {
            let c = coefficients + band * 5
            let b0 = c[0], b1 = c[1], b2 = c[2], a1 = c[3], a2 = c[4]
            let z = state + (channel * Self.bandCount + band) * 2
            var z1 = z[0], z2 = z[1]
            if b0 == 1, b1 == 0, b2 == 0, a1 == 0, a2 == 0, z1 == 0, z2 == 0 { continue }
            for i in 0..<frames {
                let x = Double(samples[i * stride])
                let y = b0 * x + z1
                z1 = b1 * x - a1 * y + z2
                z2 = b2 * x - a2 * y
                samples[i * stride] = Float(y)
            }
            // Leftover state far below hearing is dropped, so flat bands stop costing anything.
            if abs(z1) < 1e-15 { z1 = 0 }
            if abs(z2) < 1e-15 { z2 = 0 }
            z[0] = z1; z[1] = z2
        }
    }
}

/// The MTAudioProcessingTap that runs an `EqualizerKernel` on an AVPlayerItem's audio track.
nonisolated enum EqualizerTap {
    /// What the tap's storage points at: made with the tap, freed when it is finalised.
    private final class Context {
        let rampIn: Bool
        var kernel: EqualizerKernel?
        init(rampIn: Bool) { self.rampIn = rampIn }
    }

    /// An audio mix that equalizes `track`, or nil when the tap can't be made.
    static func audioMix(for track: AVAssetTrack, rampIn: Bool) -> AVAudioMix? {
        guard let tap = make(rampIn: rampIn) else { return nil }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    static func make(rampIn: Bool) -> MTAudioProcessingTap? {
        let context = Unmanaged.passRetained(Context(rampIn: rampIn)).toOpaque()
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: context,
            init: { _, clientInfo, storageOut in
                storageOut.pointee = clientInfo
            },
            finalize: { tap in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let context = Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                let asbd = format.pointee
                // Taps are handed 32-bit float PCM; anything else passes through untouched.
                guard asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                      asbd.mBitsPerChannel == 32, asbd.mSampleRate > 0 else {
                    playbackLog.error("eq: tap format not float32 (\(asbd.mFormatID), \(asbd.mBitsPerChannel) bits): bypassed")
                    context.kernel = nil
                    return
                }
                context.kernel = EqualizerKernel(sampleRate: asbd.mSampleRate, rampIn: context.rampIn)
                playbackLog.info("eq: tap prepared \(Int(asbd.mSampleRate)) Hz, \(asbd.mChannelsPerFrame) ch")
            },
            unprepare: { tap in
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().kernel = nil
            },
            process: { tap, numberFrames, _, bufferList, numberFramesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferList, flagsOut, nil, numberFramesOut) == noErr else { return }
                // No retain/release here: the context outlives every process call.
                Unmanaged<Context>.fromOpaque(MTAudioProcessingTapGetStorage(tap))._withUnsafeGuaranteedRef { context in
                    context.kernel?.process(bufferList, frames: Int(numberFramesOut.pointee))
                }
            }
        )
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            playbackLog.error("eq: tap create failed \(status)")
            // `init` never ran, so `finalize` won't either.
            if tap == nil { Unmanaged<Context>.fromOpaque(context).release() }
            return nil
        }
        return tap
    }
}
