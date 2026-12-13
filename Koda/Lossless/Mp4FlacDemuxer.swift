import AVFoundation
import Foundation

/// Lifts FLAC out of an MP4 - fragmented (a joined DASH download) or not - without the platform's
/// help (port of upstream `Mp4FlacDemuxer.kt`).
///
/// The `fLaC` sample entry carries a `dfLa` box holding the native FLAC metadata blocks, and each
/// sample is one whole FLAC frame with its own sync code (xiph `isoflac.txt`). So a native FLAC
/// stream is `fLaC`, those blocks, then every `mdat` payload in file order: bit for bit what the
/// server sent. A file with more than one track is refused rather than guessed at.
nonisolated enum Mp4FlacDemuxer {
    enum Probe: Equatable {
        /// FLAC, with its metadata blocks (STREAMINFO first) as `dfLa` carries them.
        case flac(metadataBlocks: Data)
        /// ALAC: lossless, kept in its MP4.
        case alac
        /// Anything else, by its sample entry type ("mp4a", "Opus"...).
        case other(String)
    }

    static let streamInfoLength = 34
    private static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]

    struct Box {
        let type: String
        let payloadStart: UInt64
        let end: UInt64
    }

    /// Reads the sample entry of the file's audio track.
    static func probe(_ file: URL) throws -> Probe {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        guard let moov = try children(handle, from: 0, to: length).first(where: { $0.type == "moov" }) else {
            throw LosslessError.malformed("No moov box")
        }
        let traks = try children(handle, of: moov).filter { $0.type == "trak" }
        guard traks.count == 1 else { throw LosslessError.malformed("Expected one track, found \(traks.count)") }
        guard let stsd = try find(handle, from: traks[0], path: ["mdia", "minf", "stbl", "stsd"]) else {
            throw LosslessError.malformed("No stsd box")
        }
        // stsd: version/flags (4) + entry count (4), then the sample entries.
        guard let entry = try box(handle, at: stsd.payloadStart + 8, limit: stsd.end) else { throw LosslessError.malformed("Empty stsd") }
        switch entry.type {
        case "fLaC":
            // AudioSampleEntry: 6 reserved + 2 data reference + 8 reserved + channels, sample size,
            // pre-defined, reserved, rate = 28.
            guard let dfla = try children(handle, from: entry.payloadStart + 28, to: entry.end).first(where: { $0.type == "dfLa" }) else {
                throw LosslessError.malformed("fLaC without dfLa")
            }
            // dfLa is a full box: version and flags first.
            let count = Int(dfla.end - dfla.payloadStart) - 4
            guard count >= 4 + streamInfoLength else { throw LosslessError.malformed("dfLa too short") }
            try handle.seek(toOffset: dfla.payloadStart + 4)
            let blocks = try handle.read(upToCount: count) ?? Data()
            guard blocks.count == count, blocks[0] & 0x7F == 0 else { throw LosslessError.malformed("First block is not STREAMINFO") }
            return .flac(metadataBlocks: blocks)
        case "alac": return .alac
        default: return .other(entry.type)
        }
    }

    /// Writes `source`'s FLAC as a native FLAC stream to `target`. Throws when the media is not
    /// FLAC frames.
    static func writeFlac(_ source: URL, metadataBlocks: Data, to target: URL) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let length = try input.seekToEnd()
        let mdats = try children(input, from: 0, to: length).filter { $0.type == "mdat" && $0.end > $0.payloadStart }
        guard let first = mdats.first else { throw LosslessError.malformed("No media") }
        try input.seek(toOffset: first.payloadStart)
        let sync = try input.read(upToCount: 2) ?? Data()
        guard sync.count == 2, sync[sync.startIndex] == 0xFF, sync[sync.startIndex + 1] & 0xFE == 0xF8 else {
            throw LosslessError.malformed("Media is not FLAC frames")
        }
        FileManager.default.createFile(atPath: target.path, contents: nil)
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        try output.write(contentsOf: Data("fLaC".utf8))
        try output.write(contentsOf: markLastBlock(metadataBlocks))
        for mdat in mdats {
            try input.seek(toOffset: mdat.payloadStart)
            var remaining = mdat.end - mdat.payloadStart
            while remaining > 0 {
                let chunk = try input.read(upToCount: Int(min(remaining, 1 << 20))) ?? Data()
                guard !chunk.isEmpty else { throw LosslessError.malformed("Media ends early") }
                try output.write(contentsOf: chunk)
                remaining -= UInt64(chunk.count)
            }
        }
    }

    /// STREAMINFO's 34 bytes, from metadata blocks as `.flac` holds them.
    static func streamInfo(_ blocks: Data) -> Data { Data(blocks.dropFirst(4).prefix(streamInfoLength)) }

    /// The blocks with only the final one flagged last; anything after it is dropped.
    static func markLastBlock(_ blocks: Data) -> Data {
        var copy = [UInt8](blocks)
        var offset = 0
        while offset + 4 <= copy.count {
            let length = Int(copy[offset + 1]) << 16 | Int(copy[offset + 2]) << 8 | Int(copy[offset + 3])
            let next = offset + 4 + length
            let last = next >= copy.count
            copy[offset] = (copy[offset] & 0x7F) | (last ? 0x80 : 0)
            if last { return Data(copy.prefix(min(next, copy.count))) }
            offset = next
        }
        return Data(copy)
    }

    // MARK: Boxes

    private static func children(_ handle: FileHandle, of parent: Box) throws -> [Box] {
        try children(handle, from: parent.payloadStart, to: parent.end)
    }

    private static func children(_ handle: FileHandle, from start: UInt64, to end: UInt64) throws -> [Box] {
        var boxes: [Box] = []
        var position = start
        while position + 8 <= end, let box = try box(handle, at: position, limit: end) {
            boxes.append(box)
            if box.end <= position { break }
            position = box.end
        }
        return boxes
    }

    /// The box starting at `position`, its size clamped to `limit`.
    private static func box(_ handle: FileHandle, at position: UInt64, limit: UInt64) throws -> Box? {
        guard position + 8 <= limit else { return nil }
        try handle.seek(toOffset: position)
        guard let head = try handle.read(upToCount: 16), head.count >= 8 else { return nil }
        let bytes = [UInt8](head)
        let size32 = UInt64(bytes[0]) << 24 | UInt64(bytes[1]) << 16 | UInt64(bytes[2]) << 8 | UInt64(bytes[3])
        let type = String(decoding: bytes[4..<8], as: UTF8.self)
        var header: UInt64 = 8
        let size: UInt64
        switch size32 {
        case 0: size = limit - position                        // to the end of the parent
        case 1:
            guard bytes.count >= 16 else { return nil }
            header = 16
            size = bytes[8..<16].reduce(0) { $0 << 8 | UInt64($1) }  // 64-bit size follows
        default: size = size32
        }
        guard size >= header else { return nil }
        // The server's file is not trusted: a 64-bit size near UInt64.max would overflow `position +
        // size`, and a 16-byte header past the parent's end would put the payload after the box's
        // end (`end - payloadStart` then underflows). Both trap; clamp, or there is no box.
        let end = size > limit - position ? limit : position + size
        guard position + header <= end else { return nil }
        return Box(type: type, payloadStart: position + header, end: end)
    }

    private static func find(_ handle: FileHandle, from: Box, path: [String]) throws -> Box? {
        var current = from
        for (index, name) in path.enumerated() {
            if index > 0, !containers.contains(current.type) { return nil }
            guard let next = try children(handle, of: current).first(where: { $0.type == name }) else { return nil }
            current = next
        }
        return current
    }
}

/// Sample rate, bit depth and channels of a lossless file, as its own header says.
nonisolated struct LosslessAudioInfo: Equatable, Sendable, Codable {
    var sampleRate: Int
    var bitsPerSample: Int
    var channels: Int
    var isHiRes: Bool { bitsPerSample > 16 || sampleRate > 48_000 }

    /// "24-bit · 96 kHz".
    var detail: String { "\(bitsPerSample)-bit · \(Self.formatKhz(sampleRate))" }

    /// 44100 -> "44.1 kHz", 96000 -> "96 kHz".
    static func formatKhz(_ rate: Int) -> String {
        rate % 1000 == 0 ? "\(rate / 1000) kHz" : String(format: "%.1f kHz", Double(rate) / 1000)
    }
}

/// A finished lossless download: the file, its extension (`flac` or `m4a`), and what it holds.
nonisolated struct LosslessAudioFile: Sendable {
    let url: URL
    let fileExtension: String
    let info: LosslessAudioInfo?
}

/// Turns what the server sent into a file other players can open (port of `LosslessAudioFile.kt`).
///
/// FLAC in an MP4 (a joined DASH download) is lifted out into a real FLAC stream. Anything that
/// cannot be remuxed but is still lossless - ALAC, or an MP4 the demuxer does not follow - is kept
/// as the MP4 it came in, under `.m4a`. Only a lossy track is refused.
nonisolated enum LosslessAudioFiles {
    static func finish(_ source: URL, in directory: URL) throws -> LosslessAudioFile {
        let magic = (try? FileHandle(forReadingFrom: source)).flatMap { handle in
            defer { try? handle.close() }
            return try? handle.read(upToCount: 12)
        } ?? Data()
        if magic.prefix(4) == Data("fLaC".utf8) {
            let named = try renamed(source, in: directory, ext: "flac")
            return LosslessAudioFile(url: named, fileExtension: "flac", info: readFlacInfo(named))
        }
        let probe: Mp4FlacDemuxer.Probe
        do { probe = try Mp4FlacDemuxer.probe(source) } catch {
            return LosslessAudioFile(url: try renamed(source, in: directory, ext: "m4a"), fileExtension: "m4a", info: nil)
        }
        switch probe {
        case .flac(let blocks):
            let info = parseStreamInfo(Mp4FlacDemuxer.streamInfo(blocks))
            let target = directory.appendingPathComponent("koda_lossless_\(UUID().uuidString).flac")
            do {
                try Mp4FlacDemuxer.writeFlac(source, metadataBlocks: blocks, to: target)
                repairStreamInfo(target)
                try? FileManager.default.removeItem(at: source)
                return LosslessAudioFile(url: target, fileExtension: "flac", info: info)
            } catch {
                try? FileManager.default.removeItem(at: target)
                return LosslessAudioFile(url: try renamed(source, in: directory, ext: "m4a"), fileExtension: "m4a", info: info)
            }
        case .alac:
            return LosslessAudioFile(url: try renamed(source, in: directory, ext: "m4a"), fileExtension: "m4a", info: nil)
        case .other(let entry):
            throw LosslessError.lossy(entry)
        }
    }

    private static func renamed(_ source: URL, in directory: URL, ext: String) throws -> URL {
        if source.pathExtension == ext { return source }
        let named = directory.appendingPathComponent("koda_lossless_\(UUID().uuidString).\(ext)")
        try FileManager.default.moveItem(at: source, to: named)
        return named
    }

    /// A fragmented MP4's `dfLa` (as AVAssetWriter and DASH packagers write it) can carry a frame
    /// size range of 0xFFFFFF..0 and 0 samples. AVPlayer won't play such a FLAC from a local file
    /// (it reads ready, then never advances; verified on the iOS 26 simulator), though it plays it
    /// over HTTP. The frame sizes are set to 0 ("unknown", always valid) and the samples counted by
    /// decoding; the audio is untouched.
    static func repairStreamInfo(_ file: URL) {
        guard let handle = try? FileHandle(forUpdating: file) else { return }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 26), header.count == 26, header.prefix(4) == Data("fLaC".utf8) else { return }
        let b = [UInt8](header)
        // STREAMINFO bytes 4-9 (file 12-17): minimum and maximum frame size, 24 bits each.
        try? handle.seek(toOffset: 12)
        try? handle.write(contentsOf: Data(repeating: 0, count: 6))
        // STREAMINFO starts at 8; its total-samples field is the low 4 bits of byte 13 and bytes 14-17.
        let existing = UInt64(b[21] & 0x0F) << 32 | UInt64(b[22]) << 24 | UInt64(b[23]) << 16 | UInt64(b[24]) << 8 | UInt64(b[25])
        guard existing == 0, let audio = try? AVAudioFile(forReading: file),
              let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1 << 16) else { return }
        var total: UInt64 = 0
        while (try? audio.read(into: buffer)) != nil, buffer.frameLength > 0 { total += UInt64(buffer.frameLength) }
        guard total > 0, total < 1 << 36 else { return }
        let patch: [UInt8] = [(b[21] & 0xF0) | UInt8(total >> 32), UInt8(total >> 24 & 0xFF), UInt8(total >> 16 & 0xFF),
                              UInt8(total >> 8 & 0xFF), UInt8(total & 0xFF)]
        try? handle.seek(toOffset: 21)
        try? handle.write(contentsOf: Data(patch))
    }

    static func readFlacInfo(_ file: URL) -> LosslessAudioInfo? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8 + Mp4FlacDemuxer.streamInfoLength),
              header.count == 8 + Mp4FlacDemuxer.streamInfoLength,
              header.prefix(4) == Data("fLaC".utf8), header[header.startIndex + 4] & 0x7F == 0 else { return nil }
        return parseStreamInfo(Data(header.dropFirst(8)))
    }

    static func parseStreamInfo(_ info: Data) -> LosslessAudioInfo? {
        let b = [UInt8](info)
        guard b.count >= 14 else { return nil }
        let sampleRate = Int(b[10]) << 12 | Int(b[11]) << 4 | Int(b[12]) >> 4
        let channels = (Int(b[12]) >> 1 & 0x07) + 1
        let bits = ((Int(b[12]) & 0x01) << 4 | Int(b[13]) >> 4) + 1
        return sampleRate > 0 ? LosslessAudioInfo(sampleRate: sampleRate, bitsPerSample: bits, channels: channels) : nil
    }
}
