import AVFoundation
import Foundation

/// The quality check for a song whose file is on the device: a lossless download, a song kept by
/// the lossless cache, or an imported FLAC/ALAC/WAV (port of upstream `FileQualityAnalyzer.kt`).
///
/// It decodes the whole file with `AVAudioFile` (Core Audio reads FLAC, ALAC and PCM natively on
/// iOS) into float PCM, in which a 24-bit sample is exact, so it can also count the bits the
/// recording really uses. Results for the last few files are remembered in memory.
nonisolated enum FileQualityAnalyzer {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var remembered: [String: SpectrumReading] = [:]
    nonisolated(unsafe) private static var order: [String] = []

    static func rememberedReading(for file: URL) -> SpectrumReading? { lock.withLock { remembered[file.path] } }

    /// Whether the file's codec is a lossless one.
    static func isLossless(_ format: AVAudioFormat) -> Bool {
        let id = format.streamDescription.pointee.mFormatID
        return id == kAudioFormatFLAC || id == kAudioFormatAppleLossless || id == kAudioFormatLinearPCM
    }

    /// Decodes `file` whole and measures it. `progress` gets 0...1 as it goes. Nil when the file
    /// could not be opened or decoded.
    @concurrent static func analyze(_ file: URL, progress: @Sendable @escaping (Double) -> Void = { _ in }) async -> SpectrumReading? {
        if let known = rememberedReading(for: file) { return known }
        guard let audio = try? AVAudioFile(forReading: file) else { return nil }
        let reading = measure(audio, progress: progress)
        if let reading {
            lock.withLock {
                remembered[file.path] = reading
                order.append(file.path)
                if order.count > 16 { remembered[order.removeFirst()] = nil }
            }
        }
        return reading
    }

    /// The measurement itself, over any file `AVAudioFile` opens.
    static func measure(_ audio: AVAudioFile, progress: (Double) -> Void = { _ in }) -> SpectrumReading? {
        let format = audio.processingFormat
        let rate = Int(format.sampleRate)
        let channels = Int(format.channelCount)
        guard rate > 0, channels > 0, format.commonFormat == .pcmFormatFloat32,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else { return nil }
        let accumulator = SpectrumAccumulator(sampleRate: rate)
        var meter = BitDepthMeter()
        var window = [Float](repeating: 0, count: SpectrumAccumulator.fftSize)
        var filled = 0
        // A FLAC lifted out of a DASH download can say 0 samples in STREAMINFO ("unknown"), so
        // AVAudioFile reports length 0: read until the end instead of up to the length.
        let total = audio.length
        while true {
            if Task.isCancelled { return nil }
            do { try audio.read(into: buffer) } catch { break }
            let frames = Int(buffer.frameLength)
            if frames == 0 { break }
            guard let data = buffer.floatChannelData else { return nil }
            let interleaved = format.isInterleaved
            for c in 0..<(interleaved ? 1 : channels) {
                meter.add(UnsafeBufferPointer(start: data[c], count: interleaved ? frames * channels : frames))
            }
            for frame in 0..<frames {
                var sum: Float = 0
                if interleaved {
                    for c in 0..<channels { sum += data[0][frame * channels + c] }
                } else {
                    for c in 0..<channels { sum += data[c][frame] }
                }
                window[filled] = sum / Float(channels)
                filled += 1
                if filled == window.count {
                    accumulator.add(window)
                    filled = 0
                }
            }
            if total > 0 { progress(min(1, Double(audio.framePosition) / Double(total))) }
        }
        guard accumulator.windows > 0 else { return nil }
        let levels = accumulator.levelsDb()
        let evidence = accumulator.evidence(levels)
        return SpectrumReading(
            sampleRate: rate, levelsDb: levels, seconds: accumulator.seconds, evidence: evidence,
            usedBits: meter.usedBits(),
            assessment: SpectrumAnalysis.assess(lossless: isLossless(audio.fileFormat), sampleRate: rate, evidence: evidence,
                                                seconds: accumulator.seconds, minSeconds: 0)
        )
    }
}
