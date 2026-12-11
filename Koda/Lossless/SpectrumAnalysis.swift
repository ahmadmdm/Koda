import Accelerate
import Foundation

/// What the quality check concluded about a song's audio (port of upstream `SpectrumAnalysis.kt`).
///
/// The check is the one people run in Spek or Audacity to catch a fake: every encoding leaves a
/// ceiling in the spectrum. A lossy encoder (AAC, MP3, Opus) throws away everything above roughly
/// 16-20 kHz, so a "lossless" file made from one stops dead there. A CD master holds up to 22.05 kHz
/// and no further, so a "hi-res" file resampled from one has nothing above about 22 kHz.
nonisolated enum QualityVerdict: String, Sendable {
    /// Not enough has been heard yet to say.
    case listening
    /// Sound above 24 kHz in a hi-res file that moves with the music.
    case genuineHiRes
    /// A hi-res file with nothing but noise above ~22 kHz: a CD master at a higher rate.
    case upsampledCD
    /// The full CD band in a CD-rate lossless file, with no sign of a lossy encoder.
    case losslessCD
    /// A lossless container whose sound carries a lossy encoder's marks.
    case lossySource
    /// A lossy stream, honestly so (YouTube's AAC or Opus).
    case lossyStream
    /// The music itself gives too little to tell.
    case inconclusive
}

nonisolated enum VerdictConfidence: Sendable { case likely, certain }

nonisolated struct QualityAssessment: Equatable, Sendable {
    let verdict: QualityVerdict
    let confidence: VerdictConfidence?
}

/// Everything the measurement found; nil where the audio could not answer that question.
nonisolated struct QualityEvidence: Equatable, Sendable {
    /// Highest frequency still carrying sound in the averaged spectrum.
    var cutoffHz: Int?
    /// dB lost across the ceiling: a lossy encoder's low-pass is a wall of 25 dB or more.
    var wallDb: Float?
    /// Of the loud moments, the share whose top band went empty (lossy encoders flicker).
    var dropoutShare: Float?
    /// Correlation between the level above 24 kHz and the music's level. Hi-res rates only.
    var ultrasonicFollow: Float?
    /// Whether the music has enough treble (10-15 kHz) to judge at all.
    var enoughTreble: Bool
}

/// What a whole-file check measured.
nonisolated struct SpectrumReading: Sendable {
    let sampleRate: Int
    let levelsDb: [Float]
    let seconds: Float
    let evidence: QualityEvidence
    let usedBits: Int?
    let assessment: QualityAssessment
}

/// Averages a song's spectrum and keeps a coarse per-moment record of it (500 Hz bands, one row per
/// window, capped at `maxRows`; when full, every other row is dropped and the stride doubles, so a
/// long file is sampled evenly). Fed one mono window of `fftSize` samples at a time.
nonisolated final class SpectrumAccumulator {
    static let fftSize = 4096
    static let bandHz = 500
    static let maxRows = 2048

    let sampleRate: Int
    let bandCount: Int
    private let bins = fftSize / 2
    private let binHz: Double
    private let bandOfBin: [Int]
    private let binsInBand: [Int]
    private let hann: [Float]
    private let setup: FFTSetup
    private var power: [Double]
    private var bandPower: [Double]
    private var rows: [Float]
    private var rowCount = 0
    private var stride = 1
    private(set) var windows = 0

    init(sampleRate: Int) {
        self.sampleRate = sampleRate
        binHz = Double(sampleRate) / 2 / Double(Self.fftSize / 2)
        bandCount = max(1, Int((Double(sampleRate) / 2 / Double(Self.bandHz)).rounded(.up)))
        let bins = Self.fftSize / 2
        let binHz = self.binHz, bandCount = self.bandCount
        bandOfBin = (0..<bins).map { min(Int(Double($0) * binHz / Double(Self.bandHz)), bandCount - 1) }
        var counts = [Int](repeating: 0, count: bandCount)
        for band in bandOfBin { counts[band] += 1 }
        binsInBand = counts
        hann = (0..<Self.fftSize).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(Self.fftSize - 1))) }
        setup = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2))!
        power = [Double](repeating: 0, count: bins)
        bandPower = [Double](repeating: 0, count: bandCount)
        rows = [Float](repeating: 0, count: Self.maxRows * bandCount)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    /// Audio measured so far, in seconds.
    var seconds: Float { sampleRate > 0 ? Float(windows) * Float(Self.fftSize) / Float(sampleRate) : 0 }

    func add(_ window: [Float]) {
        precondition(window.count == Self.fftSize)
        var windowed = [Float](repeating: 0, count: Self.fftSize)
        vDSP_vmul(window, 1, hann, 1, &windowed, 1, vDSP_Length(Self.fftSize))
        var real = [Float](repeating: 0, count: bins)
        var imag = [Float](repeating: 0, count: bins)
        real.withUnsafeMutableBufferPointer { rp in
            imag.withUnsafeMutableBufferPointer { ip in
                var split = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                windowed.withUnsafeBufferPointer { wp in
                    wp.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: bins) {
                        vDSP_ctoz($0, 2, &split, 1, vDSP_Length(bins))
                    }
                }
                vDSP_fft_zrip(setup, &split, 1, 12, FFTDirection(FFT_FORWARD))
            }
        }
        // Bin 0's imaginary slot holds Nyquist in the packed format; it is left out.
        imag[0] = 0
        for i in 0..<bandCount { bandPower[i] = 0 }
        for bin in 0..<bins {
            let p = Double(real[bin]) * Double(real[bin]) + Double(imag[bin]) * Double(imag[bin])
            power[bin] += p
            bandPower[bandOfBin[bin]] += p
        }
        if windows % stride == 0 {
            if rowCount == Self.maxRows {
                // Keep rows 0, 2, 4...: they are the windows a doubled stride would have kept.
                for row in 0..<(Self.maxRows / 2) {
                    for band in 0..<bandCount { rows[row * bandCount + band] = rows[row * 2 * bandCount + band] }
                }
                rowCount = Self.maxRows / 2
                stride *= 2
            }
            if windows % stride == 0 {
                let base = rowCount * bandCount
                for band in 0..<bandCount {
                    rows[base + band] = SpectrumAnalysis.toDb(bandPower[band] / Double(max(1, binsInBand[band])))
                }
                rowCount += 1
            }
        }
        windows += 1
    }

    /// Averaged level per FFT bin, 0 Hz to Nyquist.
    func levelsDb() -> [Float] {
        let n = Double(max(1, windows))
        return power.map { SpectrumAnalysis.toDb($0 / n) }
    }

    func evidence(_ levels: [Float]? = nil) -> QualityEvidence {
        guard windows > 0 else { return QualityEvidence(enoughTreble: false) }
        let levels = levels ?? levelsDb()
        let floor = SpectrumAnalysis.floorDb(levels, sampleRate: sampleRate)
        let cutoff = SpectrumAnalysis.cutoffHz(levels, sampleRate: sampleRate)
        let nyquist = sampleRate / 2
        let treble = nyquist > 15_000 && (SpectrumAnalysis.meanDb(levels, sampleRate: sampleRate, from: 10_000, to: 15_000).map { $0 - floor >= 12 } ?? false)
        return QualityEvidence(
            cutoffHz: cutoff,
            wallDb: cutoff.flatMap { SpectrumAnalysis.wallDb(levels, sampleRate: sampleRate, cutoffHz: $0) },
            dropoutShare: cutoff.flatMap { dropoutShare(cutoffHz: $0, floor: floor) },
            ultrasonicFollow: nyquist > 26_000 ? ultrasonicFollow(floor: floor) : nil,
            enoughTreble: treble
        )
    }

    private func bandRange(_ fromHz: Int, _ toHz: Int) -> ClosedRange<Int>? {
        let first = max(0, Int((Double(fromHz) / Double(Self.bandHz)).rounded(.up)))
        let last = min(toHz / Self.bandHz - 1, bandCount - 1)
        return first <= last ? first...last : nil
    }

    private func rowMean(_ row: Int, _ bands: ClosedRange<Int>) -> Float {
        var sum: Float = 0
        for band in bands { sum += rows[row * bandCount + band] }
        return sum / Float(bands.count)
    }

    private func dropoutShare(cutoffHz: Int, floor: Float) -> Float? {
        guard cutoffHz >= 8_000, let top = bandRange(cutoffHz - 2_000, cutoffHz - 250),
              let reference = bandRange(cutoffHz - 6_000, cutoffHz - 3_000) else { return nil }
        var counted = 0, holes = 0
        for row in 0..<rowCount where rowMean(row, reference) >= floor + 20 {
            counted += 1
            if rowMean(row, top) < floor + 3 { holes += 1 }
        }
        return counted >= 16 ? Float(holes) / Float(counted) : nil
    }

    private func ultrasonicFollow(floor: Float) -> Float? {
        guard let ultra = bandRange(24_000, min(Int(Double(sampleRate / 2) * 0.9), 44_000)),
              let music = bandRange(1_000, 12_000) else { return nil }
        var us: [Float] = [], ms: [Float] = []
        for row in 0..<rowCount {
            let m = rowMean(row, music)
            // Digital silence pins both bands to the same bottom and would read as agreement.
            if m < floor + 3 { continue }
            ms.append(m)
            us.append(rowMean(row, ultra))
        }
        guard ms.count >= 24 else { return nil }
        return SpectrumAnalysis.correlation(us, ms)
    }
}

/// Counts which of a 24-bit grid's bits the decoded samples actually use, from float PCM (where a
/// 24-bit value is exact). A 16-bit recording padded to 24 leaves the bottom eight bits zero.
nonisolated struct BitDepthMeter {
    private var used: Int32 = 0
    private var offGrid = false
    private var seen = 0

    mutating func add(_ samples: UnsafeBufferPointer<Float>) {
        guard !offGrid else { return }
        for sample in samples {
            // Scaling by a power of two is exact in floating point.
            let scaled = sample * 8_388_608
            guard scaled.isFinite, abs(scaled) <= 2.0e9 else { offGrid = true; return }
            let whole = Int32(scaled)
            if Float(whole) != scaled { offGrid = true; return }
            used |= whole
        }
        seen += samples.count
    }

    /// Bits in use, 1..24; nil for silence, or samples finer than 24 bits.
    func usedBits() -> Int? {
        guard !offGrid, used != 0, seen > 0 else { return nil }
        return 24 - used.trailingZeroBitCount
    }
}

/// Pure arithmetic behind the quality check, pinned by unit tests.
nonisolated enum SpectrumAnalysis {
    /// Seconds of playback averaged before a verdict is offered.
    static let secondsForVerdict: Float = 8
    /// Above this the treble counts as the CD band reached.
    static let cdBandHz = 19_500
    /// A wall this steep, below this, is a lossy encoder's low-pass rather than a CD's.
    static let lossyWallBelowHz = 20_600
    /// Above this a hi-res file has shown sound a CD cannot hold.
    static let hiResEvidenceHz = 24_000
    /// A drop across the ceiling at least this steep is a filter, not the music.
    static let steepWallDb: Float = 25
    /// Below this a lossy claim is not made at all.
    static let lossyFloorHz = 10_000
    /// How far above the noise floor a frequency must stand to count as sound.
    static let presenceDb: Float = 15

    /// Power per bin to decibels, never minus infinity.
    static func toDb(_ power: Double) -> Float { Float(10 * log10(max(power, 1e-20))) }

    /// Levels averaged over a centred span of about 200 Hz.
    private static func smoothed(_ levels: [Float], binHz: Double) -> [Float] {
        let n = levels.count
        let half = max(1, Int(100 / binHz))
        var prefix = [Double](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + Double(levels[i]) }
        return (0..<n).map { i in
            let from = max(0, i - half), to = min(n, i + half + 1)
            return Float((prefix[to] - prefix[from]) / Double(to - from))
        }
    }

    /// The noise floor: the 1st percentile of the smoothed spectrum above 1 kHz.
    static func floorDb(_ levels: [Float], sampleRate: Int) -> Float {
        let n = levels.count
        guard n > 0, sampleRate > 0 else { return -200 }
        let binHz = Double(sampleRate) / 2 / Double(n)
        let from = min(max(0, Int(1_000 / binHz)), n - 1)
        let sorted = smoothed(levels, binHz: binHz)[from...].sorted()
        return sorted[min(Int(Double(sorted.count) * 0.01), sorted.count - 1)]
    }

    /// The highest frequency, in Hz, that still carries sound, or nil for a spectrum all floor.
    static func cutoffHz(_ levels: [Float], sampleRate: Int) -> Int? {
        let n = levels.count
        guard n >= 16, sampleRate > 0 else { return nil }
        let binHz = Double(sampleRate) / 2 / Double(n)
        let from = min(max(0, Int(1_000 / binHz)), n - 1)
        let floor = floorDb(levels, sampleRate: sampleRate)
        let smooth = smoothed(levels, binHz: binHz)
        for i in stride(from: n - 1, through: from, by: -1) where smooth[i] > floor + presenceDb {
            return Int(Double(i + 1) * binHz)
        }
        return nil
    }

    /// Mean level between two frequencies, or nil for an empty range.
    static func meanDb(_ levels: [Float], sampleRate: Int, from fromHz: Int, to toHz: Int) -> Float? {
        let n = levels.count
        guard n > 0, sampleRate > 0 else { return nil }
        let binHz = Double(sampleRate) / 2 / Double(n)
        let from = min(max(0, Int(Double(fromHz) / binHz)), n)
        let to = min(max(0, Int(Double(toHz) / binHz)), n)
        guard to - from >= 3 else { return nil }
        return Float(levels[from..<to].reduce(0.0) { $0 + Double($1) } / Double(to - from))
    }

    static func wallDb(_ levels: [Float], sampleRate: Int, cutoffHz: Int) -> Float? {
        guard let below = meanDb(levels, sampleRate: sampleRate, from: cutoffHz - 1_500, to: cutoffHz - 300),
              let above = meanDb(levels, sampleRate: sampleRate, from: cutoffHz + 300, to: cutoffHz + 1_500) else { return nil }
        return below - above
    }

    /// Pearson correlation of two equal-length series, or nil when either is flat.
    static func correlation(_ a: [Float], _ b: [Float]) -> Float? {
        let n = min(a.count, b.count)
        guard n >= 2 else { return nil }
        let meanA = a.prefix(n).reduce(0.0) { $0 + Double($1) } / Double(n)
        let meanB = b.prefix(n).reduce(0.0) { $0 + Double($1) } / Double(n)
        var cov = 0.0, varA = 0.0, varB = 0.0
        for i in 0..<n {
            let da = Double(a[i]) - meanA, db = Double(b[i]) - meanB
            cov += da * db; varA += da * da; varB += db * db
        }
        guard varA >= 1e-9, varB >= 1e-9 else { return nil }
        return Float(cov / (varA * varB).squareRoot())
    }

    /// The verdict for what `evidence` shows of a track decoded at `sampleRate`, `lossless` saying
    /// whether its codec is a lossless one. Two signs of the same thing make a verdict certain.
    static func assess(lossless: Bool, sampleRate: Int, evidence: QualityEvidence?, seconds: Float,
                       minSeconds: Float = secondsForVerdict) -> QualityAssessment {
        guard lossless else { return QualityAssessment(verdict: .lossyStream, confidence: .certain) }
        guard let evidence, seconds >= minSeconds else { return QualityAssessment(verdict: .listening, confidence: nil) }
        guard let cutoff = evidence.cutoffHz else { return QualityAssessment(verdict: .inconclusive, confidence: nil) }
        let dropouts = evidence.dropoutShare ?? 0

        // The marks a lossy encoder leaves: a wall below a CD's own filter, and a top end that keeps
        // cutting out.
        let wall = (evidence.wallDb ?? 0) >= steepWallDb && cutoff < lossyWallBelowHz
        let flicker = dropouts >= (cutoff < cdBandHz ? 0.2 : 0.35)
        let lossySigns = (wall ? 1 : 0) + (flicker ? 1 : 0)
        if lossySigns > 0, cutoff >= lossyFloorHz {
            return QualityAssessment(verdict: .lossySource, confidence: lossySigns == 2 ? .certain : .likely)
        }
        // A gentle fade below the CD band with nothing flickering is the recording, not the encoding.
        if cutoff < cdBandHz { return QualityAssessment(verdict: .inconclusive, confidence: nil) }

        if sampleRate > 48_000 {
            if cutoff <= hiResEvidenceHz {
                return QualityAssessment(verdict: .upsampledCD, confidence: cutoff <= 22_500 ? .certain : .likely)
            }
            switch evidence.ultrasonicFollow {
            case nil: return QualityAssessment(verdict: .genuineHiRes, confidence: .likely)
            case let f? where f >= 0.5: return QualityAssessment(verdict: .genuineHiRes, confidence: .certain)
            case let f? where f >= 0.25: return QualityAssessment(verdict: .genuineHiRes, confidence: .likely)
            // Something is up there, but it ignores the music: hiss.
            default: return QualityAssessment(verdict: .upsampledCD, confidence: .likely)
            }
        }
        let clean = dropouts < 0.05 && evidence.enoughTreble
        return QualityAssessment(verdict: .losslessCD, confidence: clean ? .certain : .likely)
    }

    /// Levels folded into `bands` equal-width bands for drawing, each the loudest bin it covers.
    static func bands(_ levels: [Float], count bands: Int) -> [Float] {
        guard !levels.isEmpty, bands > 0 else { return [] }
        var out = [Float](repeating: -.infinity, count: bands)
        for i in levels.indices {
            let band = min(max(0, i * bands / levels.count), bands - 1)
            out[band] = max(out[band], levels[i])
        }
        return out
    }
}
