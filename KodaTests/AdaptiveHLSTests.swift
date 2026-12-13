import Foundation
import Testing
@testable import Koda

/// The HLS stream built from adaptive formats when YouTube's own HLS isn't playable.
/// Fixtures: `player_adaptive_visionos_ar.json` (visionOS `/player` for mPRsO7VWBsI, hl=ar, URLs
/// replaced) and `adaptive_itag140_index.mp4` (bytes 0...3358 of its original-track itag 140:
/// ftyp + moov + sidx).
@Suite struct AdaptiveHLSTests {
    static func formats() throws -> [AdaptiveFormat] {
        InnerTube.parseStream(try Fixture.json("player_adaptive_visionos_ar")).adaptiveFormats
    }

    @Test func parsesAdaptiveFormats() throws {
        let formats = try Self.formats()
        #expect(formats.count == 20)
        let v136 = try #require(formats.first { $0.itag == 136 })
        #expect(v136.mimeType == "video/mp4")
        #expect(v136.codecs == "avc1.4D401F")
        #expect(v136.width == 1280 && v136.height == 720 && v136.fps == 30)
        #expect(v136.bitrate == 1402079 && v136.averageBitrate == 802028)
        #expect(v136.initRange == AdaptiveFormat.ByteRange(start: 0, end: 739))
        #expect(v136.indexRange == AdaptiveFormat.ByteRange(start: 740, end: 5463))
        #expect(v136.contentLength == 216417352)
        #expect(v136.approxDurationMs == 2158699)
        #expect(v136.audioTrack == nil)
        let original = try #require(formats.first { $0.itag == 140 && $0.audioTrack?.isDefault == true })
        #expect(original.audioTrack?.id == "ar.4")
        #expect(original.audioTrack?.language == "ar")
        #expect(original.codecs == "mp4a.40.2")
        let dub = try #require(formats.first { $0.itag == 140 && $0.audioTrack?.isDefault == false })
        #expect(dub.audioTrack?.isAutoDubbed == true)
        #expect(dub.audioTrack?.language == "en-US")
    }

    @Test func adaptiveFormatWithoutURLIsSkipped() {
        let j = J(data: Data(#"{"streamingData":{"adaptiveFormats":[{"itag":136,"signatureCipher":"s=x"},{"itag":140,"url":"https://a.googlevideo.com/videoplayback?c=VISIONOS","mimeType":"audio/mp4; codecs=\"mp4a.40.2\""}]}}"#.utf8))
        let formats = InnerTube.parseStream(j).adaptiveFormats
        #expect(formats.map(\.itag) == [140])
    }

    @Test func choosesH264LadderAndOriginalAudioFirst() throws {
        let (video, audio) = AdaptiveHLS.choose(try Self.formats())
        #expect(video.map(\.itag) == [160, 133, 134, 135, 136])
        #expect(video.allSatisfy { $0.codecs.hasPrefix("avc1") })
        // One AAC-LC file per track, the original ("العربية: أصلي") before the auto dub.
        #expect(audio.map(\.itag) == [140, 140])
        #expect(audio.first?.audioTrack?.isDefault == true)
        #expect(audio.first?.audioTrack?.id == "ar.4")
        #expect(audio.last?.audioTrack?.isAutoDubbed == true)
    }

    @Test func skipsFormatsNotServedWhole() throws {
        let formats = try Self.formats().map { f -> AdaptiveFormat in
            var f = f
            f.url = URL(string: f.url.absoluteString.replacingOccurrences(of: "c=VISIONOS", with: "c=IOS"))!
            return f
        }
        let (video, audio) = AdaptiveHLS.choose(formats)
        #expect(video.isEmpty && audio.isEmpty)
    }

    @Test func parsesRealSidx() throws {
        let data = try Fixture.data("adaptive_itag140_index", extension: "mp4")
        #expect(data.count == 3359)
        let index = try AdaptiveHLS.parseSidx(data)
        #expect(index.timescale == 44100)
        #expect(index.segments.count == 217)
        // The first fragment follows the sidx (which ends at indexRange.end 3358).
        #expect(index.segments.first?.offset == 3359)
        // The fragments run to the end of the file, back to back.
        for (a, b) in zip(index.segments, index.segments.dropFirst()) { #expect(a.offset + a.size == b.offset) }
        let last = try #require(index.segments.last)
        #expect(last.offset + last.size == 34938110)
        #expect(abs(index.totalDuration - 2158.759) < 0.01)
        #expect((index.segments.map(\.duration).max() ?? 0) < 10.01)
    }

    @Test func sidxErrors() {
        #expect(throws: AdaptiveHLS.Failure.noSidx) { try AdaptiveHLS.parseSidx(Data([0, 0, 0, 8, 0x66, 0x74, 0x79, 0x70])) }
        // A sidx cut short.
        #expect(throws: AdaptiveHLS.Failure.malformed) { try AdaptiveHLS.parseSidx(Data([0, 0, 0, 40, 0x73, 0x69, 0x64, 0x78, 0, 0, 0, 0])) }
    }

    @Test func sidxVersion1AndFirstOffset() throws {
        // A version-1 sidx with first_offset 100 and two references.
        var box: [UInt8] = [1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0x03, 0xE8] // version 1, ref id 1, timescale 1000
        box += [UInt8](repeating: 0, count: 8)                          // earliest_presentation_time
        box += [0, 0, 0, 0, 0, 0, 0, 100]                               // first_offset
        box += [0, 0, 0, 2]                                             // reserved, reference_count 2
        box += [0, 0, 0x10, 0, 0, 0, 0x13, 0x88, 0x90, 0, 0, 0]         // 4096 bytes, 5000 ticks
        box += [0, 0, 0x20, 0, 0, 0, 0x0F, 0xA0, 0x90, 0, 0, 0]         // 8192 bytes, 4000 ticks
        let size = UInt32(box.count + 8)
        let ftyp: [UInt8] = [0, 0, 0, 16, 0x66, 0x74, 0x79, 0x70, 0x64, 0x61, 0x73, 0x68, 0, 0, 0, 0]
        let data = Data(ftyp + withUnsafeBytes(of: size.bigEndian, Array.init) + Array("sidx".utf8) + box)
        let index = try AdaptiveHLS.parseSidx(data)
        let start = Int64(data.count) + 100
        #expect(index.segments == [
            AdaptiveHLS.Segment(offset: start, size: 4096, duration: 5),
            AdaptiveHLS.Segment(offset: start + 4096, size: 8192, duration: 4),
        ])
    }

    @Test func sidxWithHugeValuesFailsInsteadOfTrapping() {
        // A 64-bit box size past Int64 (size field 1, then the large size).
        let hugeBox: [UInt8] = [0, 0, 0, 1] + Array("free".utf8) + [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xF0]
        #expect(throws: AdaptiveHLS.Failure.malformed) { try AdaptiveHLS.parseSidx(Data(hugeBox)) }
        // A box larger than the bytes read, ahead of any sidx: no sidx here, and no overflow.
        let longBox: [UInt8] = [0, 0, 0, 1] + Array("mdat".utf8) + [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xF0]
        #expect(throws: AdaptiveHLS.Failure.noSidx) { try AdaptiveHLS.parseSidx(Data(longBox)) }
        // A version-1 sidx whose first_offset doesn't fit an Int64.
        var box: [UInt8] = [1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0x03, 0xE8]
        box += [UInt8](repeating: 0, count: 8)
        box += [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
        box += [0, 0, 0, 1]
        box += [0, 0, 0x10, 0, 0, 0, 0x13, 0x88, 0x90, 0, 0, 0]
        let size = UInt32(box.count + 8)
        let data = Data(withUnsafeBytes(of: size.bigEndian, Array.init) + Array("sidx".utf8) + box)
        #expect(throws: AdaptiveHLS.Failure.malformed) { try AdaptiveHLS.parseSidx(data) }
        // first_offset just under Int64.max: the fragment positions would overflow.
        box.replaceSubrange(20..<28, with: [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
        let near = Data(withUnsafeBytes(of: size.bigEndian, Array.init) + Array("sidx".utf8) + box)
        #expect(throws: AdaptiveHLS.Failure.malformed) { try AdaptiveHLS.parseSidx(near) }
    }

    @Test func mediaPlaylist() throws {
        let index = AdaptiveHLS.SegmentIndex(timescale: 1000, segments: [
            .init(offset: 3359, size: 1000, duration: 9.98),
            .init(offset: 4359, size: 500, duration: 4.5),
        ])
        let text = AdaptiveHLS.mediaPlaylist(uri: "http://127.0.0.1:9/t/s/abc", initLength: 723, index: index)
        #expect(text == """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:10
        #EXT-X-MEDIA-SEQUENCE:0
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXT-X-INDEPENDENT-SEGMENTS
        #EXT-X-MAP:URI="http://127.0.0.1:9/t/s/abc",BYTERANGE="723@0"
        #EXTINF:9.98000,
        #EXT-X-BYTERANGE:1000@3359
        http://127.0.0.1:9/t/s/abc
        #EXTINF:4.50000,
        #EXT-X-BYTERANGE:500@4359
        http://127.0.0.1:9/t/s/abc
        #EXT-X-ENDLIST

        """)
    }

    @Test func masterPlaylist() throws {
        let (video, audio) = AdaptiveHLS.choose(try Self.formats())
        let text = AdaptiveHLS.masterPlaylist(
            videos: video.map { ($0, "v\($0.itag).m3u8") },
            audios: audio.enumerated().map { ($0.element, "a\($0.offset).m3u8") })
        let lines = text.components(separatedBy: "\n")
        let media = lines.filter { $0.hasPrefix("#EXT-X-MEDIA:") }
        #expect(media.count == 2)
        #expect(media[0].contains(#"NAME="العربية: أصلي - original""#))
        #expect(media[0].contains(#"LANGUAGE="ar""#) && media[0].contains("DEFAULT=YES") && media[0].contains(#"URI="a0.m3u8""#))
        #expect(media[1].contains("dubbed-auto") && media[1].contains("DEFAULT=NO") && media[1].contains(#"LANGUAGE="en-US""#))
        let variants = lines.filter { $0.hasPrefix("#EXT-X-STREAM-INF:") }
        #expect(variants.count == 5)
        let top = try #require(variants.last)
        #expect(top.contains("BANDWIDTH=\(1402079 + 132275)"))
        #expect(top.contains(#"CODECS="avc1.4D401F,mp4a.40.2""#))
        #expect(top.contains("RESOLUTION=1280x720"))
        #expect(top.contains("FRAME-RATE=30.000"))
        #expect(top.contains(#"AUDIO="audio""#))
        #expect(lines[lines.firstIndex(of: top)! + 1] == "v136.m3u8")
    }
}
