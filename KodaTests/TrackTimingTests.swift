import Foundation
import Testing
@testable import Koda

/// The end-of-song decisions: a song must end at its real length, never at a list's rounded or
/// borrowed one, and never at AVFoundation's doubled length for YouTube's fragmented m4a.
@Suite struct TrackTimingTests {
    // dQw4w9WgXcQ as measured: 213.04 s of audio, mvhd/sidx 213.09 s, AVPlayerItem.duration 426.13 s.
    private let real = 213.0895

    @Test func youTubeFileEndsAtItsHeaderLengthNotAtTheDoubledAssetLength() {
        let t = TrackTiming(listed: 213, stream: 213, container: real, asset: 426.131, assetTrusted: false)
        #expect(t.exact == real)
        #expect(abs(t.display - real) < 0.001)
        let limit = try! #require(t.endLimit)
        #expect(limit > real && limit < real + 1)
    }

    @Test func aShortListLengthNeverCutsTheSong() {
        // The list says 3:20, the audio (a lossless master, another upload) runs 3:31.
        let t = TrackTiming(listed: 200, stream: nil, container: 211.4, asset: nil)
        #expect(t.endLimit! > 211.4)
        #expect(t.display == 211.4)
        // The old rule ended it at listed + 1 = 201 s.
        #expect(t.endLimit! > 201 + 10)
    }

    @Test func aTrustedAssetLengthWinsOverTheList() {
        // Lossless HLS from the local playlist server: AVPlayer reports the master's real length.
        let t = TrackTiming(listed: 200, stream: 201, container: nil, asset: 236.5, assetTrusted: true)
        #expect(t.display == 236.5)
        #expect(t.endLimit! >= 236.5)
        #expect(t.crossfadeStart(fade: 4) == 232.5)
    }

    @Test func untrustedAssetIsIgnored() {
        // Streaming before the header is read: only the stated lengths, and the longest of them.
        let t = TrackTiming(listed: 204, stream: 206, container: nil, asset: 412, assetTrusted: false)
        #expect(t.exact == nil)
        #expect(t.display == 206)
        #expect(t.endLimit == 207.5)
    }

    @Test func noLengthAtAllMeansNoEndOfTheMakersOwn() {
        let t = TrackTiming(listed: nil, stream: nil, container: nil, asset: 400, assetTrusted: false)
        #expect(t.endLimit == nil)
        #expect(t.display == 0)
        #expect(t.crossfadeStart(fade: 4) == nil)
    }

    @Test func crossfadeOnlyFromAnExactLength() {
        let listedOnly = TrackTiming(listed: 200, stream: 200)
        #expect(listedOnly.crossfadeStart(fade: 4) == nil)
        let exact = TrackTiming(listed: 200, stream: 200, container: 203.7)
        #expect(abs(exact.crossfadeStart(fade: 4)! - 199.7) < 0.001)
        // Crossfade off, or a song too short to overlap.
        #expect(exact.crossfadeStart(fade: 0) == nil)
        #expect(TrackTiming(container: 5).crossfadeStart(fade: 4) == nil)
    }

    @Test func crossfadeFollowsThePlaybackSpeed() {
        // At 1.5×, 4 s of fade use 6 s of the song.
        let t = TrackTiming(container: 200)
        #expect(t.crossfadeStart(fade: 4 * 1.5) == 194)
    }

    @Test func prematureEndIsRecognised() {
        let t = TrackTiming(listed: 240, container: 241.2)
        #expect(t.isPrematureEnd(at: 120))
        #expect(!t.isPrematureEnd(at: 241.1))
        #expect(!t.isPrematureEnd(at: 238))
        // Without an exact length, nothing is called premature.
        #expect(!TrackTiming(listed: 240).isPrematureEnd(at: 10))
        #expect(!t.isPrematureEnd(at: .nan))
    }

    @Test func invalidValuesAreIgnored() {
        #expect(TrackTiming.valid(.nan) == nil)
        #expect(TrackTiming.valid(.infinity) == nil)
        #expect(TrackTiming.valid(0) == nil)
        #expect(TrackTiming.valid(-3) == nil)
        #expect(TrackTiming(listed: 0, stream: .nan, container: nil).display == 0)
    }
}

@Suite struct MP4DurationTests {
    private func box(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        be32(UInt32(8 + payload.count)) + Array(type.utf8) + payload
    }

    private func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xff), UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }

    private func mvhd(scale: UInt32, length: UInt32) -> [UInt8] {
        // version 0, flags, creation, modification, timescale, duration, then the rest.
        box("mvhd", [0, 0, 0, 0] + be32(0) + be32(0) + be32(scale) + be32(length) + Array(repeating: 0, count: 80))
    }

    private func sidx(scale: UInt32, earliest: UInt32, durations: [UInt32]) -> [UInt8] {
        var payload: [UInt8] = [0, 0, 0, 0] + be32(1) + be32(scale) + be32(earliest) + be32(0) + [0, 0]
        payload += [UInt8(durations.count >> 8), UInt8(durations.count & 0xff)]
        for d in durations { payload += be32(4096) + be32(d) + be32(0x9000_0000) }
        return box("sidx", payload)
    }

    @Test func readsYouTubesDashHeader() {
        // The layout of a cached YouTube m4a: ftyp "dash", moov with mvex, then sidx.
        let ftyp = box("ftyp", Array("dash".utf8) + be32(0) + Array("iso6mp41".utf8))
        let moov = box("moov", mvhd(scale: 44100, length: 9_397_248) + box("mvex", box("trex", Array(repeating: 0, count: 24))))
        let index = sidx(scale: 44100, earliest: 0, durations: [4_697_088, 4_700_160])
        let info = MP4Duration.parse(Data(ftyp + moov + index + box("moof", [0, 0, 0, 0])))
        #expect(info?.fragmented == true)
        #expect(abs((info?.duration ?? 0) - 213.0895) < 0.001)
    }

    @Test func fallsBackToTheMovieHeader() {
        let ftyp = box("ftyp", Array("M4A ".utf8) + be32(0))
        let moov = box("moov", mvhd(scale: 1000, length: 187_500))
        let info = MP4Duration.parse(Data(ftyp + moov))
        #expect(info == MP4Duration.Info(duration: 187.5, fragmented: false))
    }

    @Test func aBogusEarliestTimeDoesNotTrap() {
        // A version-1 sidx whose earliest_presentation_time is near 2^64: adding a fragment overflows.
        var payload: [UInt8] = [1, 0, 0, 0] + be32(1) + be32(1000)
        payload += [UInt8](repeating: 0xFF, count: 8) + [UInt8](repeating: 0, count: 8) + [0, 0, 0, 1]
        payload += be32(4096) + be32(5000) + be32(0x9000_0000)
        let ftyp = box("ftyp", Array("dash".utf8) + be32(0))
        let moov = box("moov", mvhd(scale: 1000, length: 187_500))
        let info = MP4Duration.parse(Data(ftyp + moov + box("sidx", payload)))
        // The sidx is ignored; the movie header's length stands.
        #expect(info?.duration == 187.5)
    }

    @Test func notAnMP4() {
        #expect(MP4Duration.parse(Data("ID3\u{3}\u{0}".utf8)) == nil)
        #expect(MP4Duration.parse(Data()) == nil)
        // A truncated header doesn't crash.
        let ftyp = box("ftyp", Array("dash".utf8) + be32(0))
        let cut = Array((ftyp + box("moov", mvhd(scale: 44100, length: 100))).prefix(30))
        #expect(MP4Duration.parse(Data(cut))?.fragmented == true)
    }

    @Test func aHugeBoxSizeDoesNotOverflow() {
        // A 64-bit box size near UInt64.max (garbage or a hostile stream) used to overflow `offset + size`.
        let ftyp = box("ftyp", Array("dash".utf8) + be32(0))
        let huge = be32(1) + Array("mdat".utf8) + [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xF0] + Array(repeating: 0, count: 32)
        #expect(MP4Duration.parse(Data(ftyp + huge))?.fragmented == true)
        let hugeMoov = be32(1) + Array("moov".utf8) + [0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] + mvhd(scale: 1000, length: 5000)
        #expect(MP4Duration.parse(Data(ftyp + hugeMoov))?.duration == 5)
    }
}
