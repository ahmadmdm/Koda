import AVFoundation
import SwiftUI

/// The "Lossless" / "Hi-Res" pill (upstream `LosslessPill.kt`): shown for a song playing from a
/// lossless server, kept on this device, or downloaded lossless. Nothing for a YouTube stream.
struct LosslessPill: View {
    let songId: String
    var hiRes = false

    static func isLossless(_ songId: String) -> Bool {
        LosslessStreamSource.shared.origin(for: songId) != nil || LosslessDownloads.isLossless(songId)
    }

    var body: some View {
        if Self.isLossless(songId) {
            Label(hiRes ? "Hi-Res" : "Lossless", systemImage: "waveform")
                .font(KodaFont.sans(11, .bold, .caption2))
                .labelStyle(.titleAndIcon)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.tint.opacity(0.18), in: .capsule)
                .foregroundStyle(.tint)
                .accessibilityLabel(hiRes ? Text("Hi-Res") : Text("Lossless"))
        }
    }
}

/// What is known about one song's audio, and the frequency check (upstream `AudioQualitySheet.kt`).
///
/// A file on this device - a download, a song the lossless cache kept, an imported file - is decoded
/// whole and checked: where the sound stops, how sharply, whether the top end flickers, and how many
/// bits carry sound. A song still streaming from a server is checked once its copy is kept. A
/// YouTube stream is compressed by definition.
struct LosslessQualityView: View {
    let song: Song
    @State private var file: URL?
    @State private var codec: String?
    @State private var format: (rate: Int, bits: Int?, channels: Int)?
    @State private var reading: SpectrumReading?
    @State private var scanning = false
    @State private var progress = 0.0

    private var origin: LosslessOriginInfo? { LosslessStreamSource.shared.origin(for: song.id) }

    var body: some View {
        Form {
            Section {
                LabeledContent("Source", value: sourceLine)
                if let codec { LabeledContent("Codec", value: codec) }
                if let format {
                    LabeledContent("Sample rate", value: LosslessAudioInfo.formatKhz(format.rate))
                    if let bits = format.bits {
                        if let used = reading?.usedBits, used < bits {
                            LabeledContent("Bit depth", value: String(localized: "\(bits)-bit (\(used) used)"))
                        } else {
                            LabeledContent("Bit depth", value: String(localized: "\(bits)-bit"))
                        }
                    }
                    LabeledContent("Channels", value: format.channels == 1 ? String(localized: "Mono") : format.channels == 2 ? String(localized: "Stereo") : String(localized: "\(format.channels) channels"))
                }
            } header: { Text(song.title) }

            Section {
                verdictView
                if let reading { SpectrumChart(levels: reading.levelsDb, sampleRate: reading.sampleRate).frame(height: 120) }
                if let reading { evidenceLines(reading) }
            } header: { Text("Frequency check") } footer: {
                Text("Files on this device are checked whole, including how many bits carry sound. The check looks at where the sound stops, how sharply, and whether the highest notes cut out, which is how lossy and upsampled files give themselves away.")
            }
        }
        .navigationTitle("Audio quality")
        .m3ListBackground()
        .task { await load() }
    }

    private var sourceLine: String {
        if song.isLocal { return String(localized: "File on this device") }
        if LosslessDownloads.isLossless(song.id) { return String(localized: "Lossless download") }
        if DownloadManager.shared.localURL(for: song.id) != nil { return String(localized: "Download") }
        guard let origin else { return String(localized: "YouTube") }
        switch (origin.origin, origin.serverName) {
        case (.server, let name?): return String(localized: "From \(name)")
        case (.server, nil): return String(localized: "From your lossless server")
        case (.kept, let name?): return String(localized: "Kept on this device from \(name)")
        case (.kept, nil): return String(localized: "Kept on this device from your server")
        }
    }

    /// The file to check, if this song has one on the device.
    private func localFile() -> URL? {
        if song.isLocal { return LocalMusicLibrary.fileURL(for: song.id) }
        if let download = DownloadManager.shared.localURL(for: song.id) { return download }
        for quality in LosslessQuality.allCases {
            if let kept = LosslessKeptCache.shared.file(for: song.id, quality: quality) { return kept }
        }
        return nil
    }

    private func load() async {
        guard let file = localFile() else { return }
        self.file = file
        if let audio = try? AVAudioFile(forReading: file) {
            let description = audio.fileFormat.streamDescription.pointee
            codec = switch description.mFormatID {
            case kAudioFormatFLAC: "FLAC"
            case kAudioFormatAppleLossless: "ALAC"
            case kAudioFormatLinearPCM: "PCM"
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2: "AAC"
            case kAudioFormatOpus: "Opus"
            default: nil
            }
            let flacInfo = file.pathExtension.lowercased() == "flac" ? LosslessAudioFiles.readFlacInfo(file) : nil
            let lossless = FileQualityAnalyzer.isLossless(audio.fileFormat)
            format = (Int(audio.fileFormat.sampleRate), lossless ? (flacInfo?.bitsPerSample ?? Self.bits(description)) : nil,
                      Int(audio.fileFormat.channelCount))
        }
        scanning = true
        reading = await FileQualityAnalyzer.analyze(file) { value in Task { @MainActor in progress = value } }
        scanning = false
    }

    /// ALAC keeps its source bit depth in the format flags.
    private static func bits(_ description: AudioStreamBasicDescription) -> Int? {
        if description.mBitsPerChannel > 0 { return Int(description.mBitsPerChannel) }
        if description.mFormatID == kAudioFormatAppleLossless {
            switch description.mFormatFlags {
            case kAppleLosslessFormatFlag_16BitSourceData: return 16
            case kAppleLosslessFormatFlag_20BitSourceData: return 20
            case kAppleLosslessFormatFlag_24BitSourceData: return 24
            case kAppleLosslessFormatFlag_32BitSourceData: return 32
            default: return nil
            }
        }
        return nil
    }

    @ViewBuilder private var verdictView: some View {
        if scanning {
            VStack(alignment: .leading, spacing: 6) {
                Text("Checking the whole file…").font(KodaFont.sans(16, .semibold, .headline))
                ProgressView(value: progress)
            }
        } else if let reading {
            verdict(reading.assessment)
        } else if file == nil, origin != nil {
            verdictText("Not kept on this device yet", "The check reads the whole file. Songs playing from your server are kept on this iPhone as they play; check again in a minute.")
        } else if file == nil {
            verdict(QualityAssessment(verdict: .lossyStream, confidence: .certain))
        } else {
            verdictText("Can't tell from this song", "This file couldn't be decoded for the check.")
        }
    }

    private func verdict(_ assessment: QualityAssessment) -> some View {
        let confidence: LocalizedStringKey? = switch assessment.confidence {
        case .certain?: "Clear"
        case .likely?: "Likely"
        case nil: nil
        }
        return VStack(alignment: .leading, spacing: 4) {
            switch assessment.verdict {
            case .genuineHiRes: verdictText("Genuine hi-res", "There's sound above 24 kHz that moves with the music, which a CD can't hold. This is a real high-resolution recording.")
            case .losslessCD: verdictText("Full CD quality", "The sound reaches the top of the CD range with nothing cut off, as lossless audio should.")
            case .upsampledCD: verdictText("Probably upsampled", "The file is hi-res, but there's no real sound past where a CD stops. It was most likely made from a CD-quality master, so it sounds like CD quality.")
            case .lossySource: verdictText("Made from a lossy file", "The sound carries the marks AAC or MP3 encoders leave. The file is lossless, but what's in it isn't.")
            case .lossyStream: verdictText("Compressed stream", "This is YouTube's compressed audio. Turn on lossless streaming in Settings to hear it from a lossless server.")
            case .inconclusive, .listening: verdictText("Can't tell from this song", "There's very little treble in the music, which is common in older or quiet recordings. Try a brighter song.")
            }
            if let confidence { Text(confidence).font(KodaFont.footnote).foregroundStyle(.secondary) }
        }
    }

    private func verdictText(_ title: LocalizedStringKey, _ body: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(KodaFont.sans(16, .semibold, .headline))
            Text(body).font(KodaFont.footnote).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func evidenceLines(_ reading: SpectrumReading) -> some View {
        let e = reading.evidence
        if let cutoff = e.cutoffHz {
            let khz = LosslessAudioInfo.formatKhz(cutoff / 100 * 100)
            if cutoff >= reading.sampleRate / 2 - 600 {
                Text("The sound reaches the top of the range")
            } else if let wall = e.wallDb, wall >= SpectrumAnalysis.steepWallDb {
                Text(cutoff < SpectrumAnalysis.lossyWallBelowHz ? "The sound stops sharply at \(khz), where lossy encoders cut" : "The sound stops sharply at \(khz), the CD-quality limit")
            } else {
                Text("The sound fades out gently by \(khz)")
            }
        }
        if let dropouts = e.dropoutShare {
            if dropouts >= 0.2 { Text("The highest notes keep cutting out (\(Int(dropouts * 100))% of the time)") }
            else { Text("The highest notes stay steady") }
        }
        if let follow = e.ultrasonicFollow {
            Text(follow >= 0.25 ? "Sound above 24 kHz moves with the music" : "Above 24 kHz there's only steady noise")
        }
        if let used = reading.usedBits, let bits = format?.bits {
            if used >= bits { Text("All \(bits) bits carry sound") }
            else { Text("Only \(used) of \(bits) bits carry sound, so it's a \(used)-bit recording padded out") }
        }
        Text("The whole song was checked").foregroundStyle(.secondary)
    }
}

/// The averaged spectrum, low to high frequencies, with the CD limit marked.
struct SpectrumChart: View {
    let levels: [Float]
    let sampleRate: Int

    var body: some View {
        Canvas { context, size in
            let bands = SpectrumAnalysis.bands(levels, count: 96)
            guard let top = bands.max(), top.isFinite else { return }
            let bottom = top - 100
            let width = size.width / CGFloat(bands.count)
            for (i, level) in bands.enumerated() where level.isFinite {
                let height = CGFloat(max(0, min(1, (level - bottom) / (top - bottom)))) * size.height
                let rect = CGRect(x: CGFloat(i) * width, y: size.height - height, width: max(1, width - 1), height: height)
                context.fill(Path(rect), with: .color(.accentColor.opacity(0.8)))
            }
            // 22.05 kHz: where a CD stops.
            let nyquist = Double(sampleRate) / 2
            if nyquist > 22_050 {
                let x = size.width * CGFloat(22_050 / nyquist)
                context.stroke(Path { $0.move(to: CGPoint(x: x, y: 0)); $0.addLine(to: CGPoint(x: x, y: size.height)) },
                               with: .color(.secondary), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityLabel(Text("Spectrum of the song, from low to high frequencies"))
    }
}
