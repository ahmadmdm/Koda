import Foundation
import os

/// An HLS stream built on the iPhone from a video's adaptive formats, for when YouTube's own HLS
/// can't play: a fresh upload whose H.264 variants and audio renditions still answer HTTP 404.
///
/// visionOS resolves `adaptiveFormats` with plain URLs that googlevideo serves whole (by `Range`),
/// unlike the progressive MP4 and the IOS client's formats, which stop after the first ~2 MB. Each
/// of those files is a fragmented MP4: `initRange` is its `ftyp`+`moov`, `indexRange` its `sidx`,
/// whose references are the byte ranges and durations of its fragments. That is exactly an fMP4
/// HLS media playlist: `EXT-X-MAP` over the init section and one `EXT-X-BYTERANGE` per fragment.
///
/// The playlists are served by a loopback `CastProxyServer`, and every segment URI goes back
/// through it too, so googlevideo gets the visionOS User-Agent the URL is bound to (picked from its
/// `c=`) along with AVPlayer's `Range`.
nonisolated enum AdaptiveHLS {
    /// One fragment of a format: its byte range in the file and its length in seconds.
    struct Segment: Equatable, Sendable {
        var offset: Int64
        var size: Int64
        var duration: Double
    }

    /// The fragments a `sidx` box lists.
    struct SegmentIndex: Equatable, Sendable {
        var timescale: UInt32
        var segments: [Segment]
        var totalDuration: Double { segments.reduce(0) { $0 + $1.duration } }
    }

    enum Failure: Error, Equatable {
        case noSidx, malformed, hierarchical, noFormats, fetch(Int)
    }

    /// The tallest H.264 rung offered: AVPlayer plays H.264 everywhere, and YouTube's H.264 stops at 1080p.
    static let maxHeight = 1080

    // MARK: Choosing formats

    /// Only use direct Google media URLs. WEB tracks also need a successful range probe.
    static func isWholeFileURL(_ url: URL) -> Bool {
        guard MediaNetwork.isYouTube(url),
              let client = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "c" })?.value else { return false }
        return client == "VISIONOS" || client == "WEB"
    }

    /// The H.264 MP4 video ladder (144p to 1080p, one per height and frame rate, lowest first) and one
    /// AAC audio file per audio track (itag 140, else another MP4 AAC), the original track first.
    /// Only formats with an init and index range, served whole, are usable.
    static func choose(_ formats: [AdaptiveFormat]) -> (video: [AdaptiveFormat], audio: [AdaptiveFormat]) {
        let usable = formats.filter { $0.initRange != nil && $0.indexRange != nil && isWholeFileURL($0.url) && $0.mimeType.hasSuffix("/mp4") }
        var ladder: [String: AdaptiveFormat] = [:]
        for f in usable where f.isVideo && f.codecs.hasPrefix("avc1") {
            guard let h = f.height, h >= 144, h <= maxHeight else { continue }
            let key = "\(h)@\(f.fps ?? 30)"
            if let other = ladder[key], other.bitrate >= f.bitrate { continue }
            ladder[key] = f
        }
        let video = ladder.values.sorted { ($0.height ?? 0, $0.fps ?? 0) < ($1.height ?? 0, $1.fps ?? 0) }

        var byTrack: [String: AdaptiveFormat] = [:]
        var trackOrder: [String] = []
        for f in usable where f.isAudio && f.codecs.hasPrefix("mp4a") {
            let key = f.audioTrack?.id ?? ""
            if let other = byTrack[key] {
                // itag 140 (AAC-LC 128k) over 139 (HE-AAC 48k); else the higher bitrate.
                let better = (f.itag == 140) != (other.itag == 140) ? f.itag == 140 : f.bitrate > other.bitrate
                if better { byTrack[key] = f }
            } else {
                byTrack[key] = f
                trackOrder.append(key)
            }
        }
        let audio = trackOrder.compactMap { byTrack[$0] }.enumerated().sorted { a, b in
            let da = a.element.audioTrack?.isDefault ?? true, db = b.element.audioTrack?.isDefault ?? true
            return da != db ? da : a.offset < b.offset
        }.map(\.element)
        return (video, audio)
    }

    // MARK: sidx

    /// Reads the `sidx` box out of the start of a file (`data` begins at byte 0 of the file). The
    /// first fragment starts `first_offset` bytes after the end of the `sidx` box.
    static func parseSidx(_ data: Data) throws -> SegmentIndex {
        let bytes = [UInt8](data)
        func u32(_ i: Int) -> UInt64 { (0..<4).reduce(0) { $0 << 8 | UInt64(bytes[i + $1]) } }
        func u64(_ i: Int) -> UInt64 { u32(i) << 32 | u32(i + 4) }
        func u16(_ i: Int) -> Int { Int(bytes[i]) << 8 | Int(bytes[i + 1]) }
        var offset = 0
        while offset + 8 <= bytes.count {
            // Sizes and offsets come off the network: a value past Int64 must fail, not trap.
            var size = Int(u32(offset))
            let type = String(decoding: bytes[(offset + 4)..<(offset + 8)], as: UTF8.self)
            var header = 8
            if size == 1 {
                guard offset + 16 <= bytes.count else { throw Failure.malformed }
                guard let large = Int(exactly: u64(offset + 8)) else { throw Failure.malformed }
                size = large
                header = 16
            } else if size == 0 {
                size = bytes.count - offset
            }
            guard size >= header else { throw Failure.malformed }
            // A box running past the bytes read: no sidx within them (or a cut-off one).
            guard size <= bytes.count - offset else {
                if type == "sidx" { throw Failure.malformed }
                break
            }
            guard type == "sidx" else { offset += size; continue }
            let end = offset + size
            guard end <= bytes.count else { throw Failure.malformed }
            var p = offset + header
            guard p + 12 <= end else { throw Failure.malformed }
            let version = bytes[p]
            p += 4 // version + flags
            p += 4 // reference_ID
            let timescale = UInt32(u32(p)); p += 4
            let firstOffset: UInt64
            if version == 0 {
                guard p + 8 <= end else { throw Failure.malformed }
                firstOffset = u32(p + 4); p += 8
            } else {
                guard p + 16 <= end else { throw Failure.malformed }
                firstOffset = u64(p + 8); p += 16
            }
            guard p + 4 <= end, timescale > 0 else { throw Failure.malformed }
            let count = u16(p + 2); p += 4
            guard p + count * 12 <= end else { throw Failure.malformed }
            guard let first = Int64(exactly: firstOffset) else { throw Failure.malformed }
            var (position, overflow) = Int64(end).addingReportingOverflow(first)
            guard !overflow else { throw Failure.malformed }
            var segments: [Segment] = []
            segments.reserveCapacity(count)
            for i in 0..<count {
                let e = p + i * 12
                let word = u32(e)
                // A reference to another sidx (type 1) isn't how YouTube indexes its files.
                guard word & 0x8000_0000 == 0 else { throw Failure.hierarchical }
                let size = Int64(word & 0x7FFF_FFFF)
                segments.append(Segment(offset: position, size: size, duration: Double(u32(e + 4)) / Double(timescale)))
                (position, overflow) = position.addingReportingOverflow(size)
                guard !overflow else { throw Failure.malformed }
            }
            guard !segments.isEmpty else { throw Failure.malformed }
            return SegmentIndex(timescale: timescale, segments: segments)
        }
        throw Failure.noSidx
    }

    // MARK: Playlists

    /// A VOD fMP4 media playlist: the init section and every fragment as byte ranges of one URI.
    static func mediaPlaylist(uri: String, initLength: Int64, index: SegmentIndex) -> String {
        let target = Int((index.segments.map(\.duration).max() ?? 1).rounded(.up))
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:\(max(1, target))", "#EXT-X-MEDIA-SEQUENCE:0",
                     "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-INDEPENDENT-SEGMENTS",
                     "#EXT-X-MAP:URI=\"\(uri)\",BYTERANGE=\"\(initLength)@0\""]
        lines.reserveCapacity(lines.count + index.segments.count * 3 + 1)
        for s in index.segments {
            lines.append(String(format: "#EXTINF:%.5f,", s.duration))
            lines.append("#EXT-X-BYTERANGE:\(s.size)@\(s.offset)")
            lines.append(uri)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// The rendition NAME YouTube's own HLS uses (`<language> - original`, `- dubbed-auto`), which
    /// the watch page's audio menu reads to mark the original and the dubs.
    static func renditionName(_ format: AdaptiveFormat, index: Int) -> String {
        guard let track = format.audioTrack else { return "Audio \(index + 1)" }
        let base = track.displayName.isEmpty ? track.language : track.displayName
        let suffix = track.isDefault ? "original" : (track.isAutoDubbed ? "dubbed-auto" : "dubbed")
        return "\(base) - \(suffix)".replacingOccurrences(of: "\"", with: "'")
    }

    /// The master: one AUDIO group with a rendition per audio track (the original the default) and
    /// one variant per video format.
    static func masterPlaylist(videos: [(format: AdaptiveFormat, uri: String)], audios: [(format: AdaptiveFormat, uri: String)]) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-INDEPENDENT-SEGMENTS"]
        var names = Set<String>()
        for (i, audio) in audios.enumerated() {
            var name = renditionName(audio.format, index: i)
            while !names.insert(name).inserted { name += " \(i + 1)" }
            var attrs = ["TYPE=AUDIO", "GROUP-ID=\"audio\"", "NAME=\"\(name)\""]
            if let language = audio.format.audioTrack?.language, !language.isEmpty { attrs.append("LANGUAGE=\"\(language)\"") }
            attrs.append(i == 0 ? "DEFAULT=YES" : "DEFAULT=NO")
            attrs.append("AUTOSELECT=YES")
            attrs.append("CHANNELS=\"2\"")
            attrs.append("URI=\"\(audio.uri)\"")
            lines.append("#EXT-X-MEDIA:" + attrs.joined(separator: ","))
        }
        let audioCodec = audios.first?.format.codecs ?? "mp4a.40.2"
        let audioPeak = audios.map(\.format.bitrate).max() ?? 0
        let audioAverage = audios.map { $0.format.averageBitrate ?? $0.format.bitrate }.max() ?? 0
        for video in videos {
            let f = video.format
            var attrs = ["BANDWIDTH=\(f.bitrate + audioPeak)"]
            if let average = f.averageBitrate { attrs.append("AVERAGE-BANDWIDTH=\(average + audioAverage)") }
            attrs.append("CODECS=\"\(f.codecs),\(audioCodec)\"")
            if let w = f.width, let h = f.height { attrs.append("RESOLUTION=\(w)x\(h)") }
            if let fps = f.fps { attrs.append("FRAME-RATE=\(String(format: "%.3f", Double(fps)))") }
            if !audios.isEmpty { attrs.append("AUDIO=\"audio\"") }
            lines.append("#EXT-X-STREAM-INF:" + attrs.joined(separator: ","))
            lines.append(video.uri)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Building

    /// The first bytes of a format up to the end of its `sidx`, fetched with the User-Agent its URL is bound to.
    static func fetchIndex(_ format: AdaptiveFormat, session: URLSession = MediaNetwork.session) async throws -> SegmentIndex {
        guard let index = format.indexRange else { throw Failure.noSidx }
        if InnerTube.userAgent(for: format.url) == InnerTube.browserUA {
            guard let length = format.contentLength, length > index.end else { throw Failure.noSidx }
            let last = length - 1
            var probe = URLRequest(url: format.url, timeoutInterval: 6)
            probe.setValue(InnerTube.browserUA, forHTTPHeaderField: "User-Agent")
            probe.setValue("bytes=\(last)-\(last)", forHTTPHeaderField: "Range")
            let (bytes, response) = try await session.bytes(for: probe)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(last)-\(last)/\(length)" else {
                throw Failure.noSidx
            }
        }
        var request = URLRequest(url: format.url, timeoutInterval: 10)
        request.setValue(InnerTube.userAgent(for: format.url), forHTTPHeaderField: "User-Agent")
        request.setValue("bytes=0-\(index.end)", forHTTPHeaderField: "Range")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 206 else { throw Failure.fetch(status) }
        return try parseSidx(data)
    }

    /// Builds the stream from `formats` and publishes its playlists on `proxy` (listening on
    /// 127.0.0.1:`port`). Returns the master's URL. The indexes are fetched in parallel; a format
    /// whose index can't be read is left out, and without a video and an audio format it throws.
    static func publish(_ formats: [AdaptiveFormat], on proxy: CastProxyServer, port: UInt16,
                        session: URLSession = MediaNetwork.session) async throws -> URL {
        let (videos, audios) = choose(formats)
        guard !videos.isEmpty, !audios.isEmpty else { throw Failure.noFormats }
        let all = videos + audios
        let indexes = await withTaskGroup(of: (Int, SegmentIndex?).self) { group in
            for (i, f) in all.enumerated() {
                group.addTask { (i, try? await fetchIndex(f, session: session)) }
            }
            var result: [Int: SegmentIndex] = [:]
            for await (i, index) in group { if let index { result[i] = index } }
            return result
        }
        func published(_ i: Int) -> (format: AdaptiveFormat, uri: String)? {
            let f = all[i]
            // `initRange` comes off the network: `end + 1` must not overflow.
            guard let index = indexes[i], let initRange = f.initRange, initRange.end < Int64.max else { return nil }
            let segmentURI = proxy.proxyURL(f.url, resource: .segment, host: "127.0.0.1", port: port).absoluteString
            let text = mediaPlaylist(uri: segmentURI, initLength: initRange.end + 1, index: index)
            return (f, proxy.publishPlaylist(text, host: "127.0.0.1", port: port).absoluteString)
        }
        let videoPlaylists = videos.indices.compactMap { published($0) }
        let audioPlaylists = audios.indices.compactMap { published(videos.count + $0) }
        guard !videoPlaylists.isEmpty, !audioPlaylists.isEmpty else { throw Failure.noFormats }
        let master = masterPlaylist(videos: videoPlaylists, audios: audioPlaylists)
        playbackLog.info("adaptive HLS: \(videoPlaylists.count) video, \(audioPlaylists.count) audio")
        return proxy.publishPlaylist(master, host: "127.0.0.1", port: port)
    }
}
