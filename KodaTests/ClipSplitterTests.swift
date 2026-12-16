import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import Koda

@Suite struct ClipPlanTests {
    @Test func remainderBecomesTheLastPart() {
        let parts = ClipPlan.parts(duration: 150, partLength: 60)
        #expect(parts.count == 3)
        #expect(parts.map(\.start) == [0, 60, 120])
        #expect(parts.map(\.duration) == [60, 60, 30])
        #expect(parts.map(\.number) == [1, 2, 3])
    }

    @Test func exactMultiplesHaveNoExtraPart() {
        #expect(ClipPlan.count(duration: 120, partLength: 60) == 2)
        #expect(ClipPlan.count(duration: 120.000_000_1, partLength: 60) == 2)
        #expect(ClipPlan.count(duration: 300, partLength: 15) == 20)
        #expect(ClipPlan.parts(duration: 120, partLength: 60).last?.duration == 60)
    }

    @Test func shortVideosMakeOnePart() {
        let parts = ClipPlan.parts(duration: 42, partLength: 60)
        #expect(parts == [ClipPlan.Part(number: 1, start: 0, duration: 42)])
        #expect(ClipPlan.parts(duration: 0.2, partLength: 60).count == 1)
    }

    @Test func slivers() {
        // 0.3 s left over: no blank part of its own.
        #expect(ClipPlan.count(duration: 180.3, partLength: 60) == 3)
        #expect(ClipPlan.count(duration: 180.6, partLength: 60) == 4)
    }

    @Test func invalidInput() {
        #expect(ClipPlan.parts(duration: 0, partLength: 60).isEmpty)
        #expect(ClipPlan.parts(duration: -5, partLength: 60).isEmpty)
        #expect(ClipPlan.parts(duration: 100, partLength: 0).isEmpty)
        #expect(ClipPlan.parts(duration: .nan, partLength: 60).isEmpty)
        #expect(ClipPlan.parts(duration: 100, partLength: 60, startingAt: 100).isEmpty)
    }

    @Test func startFrom() {
        let parts = ClipPlan.parts(duration: 150, partLength: 60, startingAt: 20)
        #expect(parts.map(\.start) == [20, 80, 140])
        #expect(parts.map(\.duration) == [60, 60, 10])
        #expect(ClipPlan.parts(duration: 150, partLength: 60, startingAt: -3).first?.start == 0)
    }

    @Test func rangesEndAtTheAssetsEnd() {
        let total = CMTime(value: 150_020, timescale: 1000)
        let parts = ClipPlan.parts(duration: total.seconds, partLength: 60)
        let last = ClipPlan.timeRange(of: parts[2], isLast: true, assetDuration: total)
        #expect(last.end == total)
        let first = ClipPlan.timeRange(of: parts[0], isLast: false, assetDuration: total)
        #expect(first.start.seconds == 0 && first.duration.seconds == 60)
    }

    @Test func fileNames() {
        let name = ClipSplitter.partFileName(title: "a/b: \"c\"?", number: 1, count: 5)
        #expect(name.hasSuffix(".mp4"))
        #expect(!name.contains("/") && !name.contains(":") && !name.contains("?"))
        let long = ClipSplitter.partFileName(title: String(repeating: "x", count: 300), number: 12, count: 12)
        #expect(long.contains("12"))
        // Western digits in every language (no ١٢), zero-padded so part 2 sorts before part 10.
        let second = ClipSplitter.partFileName(title: "Talk", number: 2, count: 12)
        let tenth = ClipSplitter.partFileName(title: "Talk", number: 10, count: 12)
        #expect(second.contains("02") && second.contains("12"))
        #expect(second < tenth)
        #expect(!(second + tenth).unicodeScalars.contains { (0x0660...0x0669).contains($0.value) || (0x06F0...0x06F9).contains($0.value) })
        #expect(ClipStore.sanitize("...", fallback: "Video") == "Video")
    }
}

@Suite(.serialized) struct ClipSplitterExportTests {
    /// Splits a generated 25-second H.264 + AAC video into 10-second parts and checks each one (short,
    /// so generating the source doesn't dominate the suite's run time).
    @Test(.timeLimit(.minutes(3))) func splitsARealVideo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ClipTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mp4")
        let clock = ContinuousClock.now
        try await TestVideo.write(to: source, seconds: 25)
        print("clip test: wrote source in \(ContinuousClock.now - clock)")

        let duration = try await AVURLAsset(url: source).load(.duration).seconds
        #expect(abs(duration - 25) < 0.5)
        let plan = ClipPlan.parts(duration: duration, partLength: 10)
        #expect(plan.count == 3)
        let names = plan.map { ClipSplitter.partFileName(title: "Test Video", number: $0.number, count: plan.count) }
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let parts = try await ClipSplitter.exportParts(of: source, plan: plan, names: names, into: out) { _, _ in }

        print("clip test: split in \(ContinuousClock.now - clock)")
        #expect(parts.count == 3)
        let expected = [10.0, 10, 5]
        for (part, want) in zip(parts, expected) {
            let asset = AVURLAsset(url: out.appendingPathComponent(part.fileName))
            let length = try await asset.load(.duration).seconds
            let video = try await asset.loadTracks(withMediaType: .video)
            let audio = try await asset.loadTracks(withMediaType: .audio)
            print("clip part \(part.number): \(part.fileName) \(String(format: "%.3f", length)) s, video \(video.count), audio \(audio.count), \(part.bytes) bytes")
            #expect(abs(length - want) < 1.0, "part \(part.number) is \(length) s")
            #expect(video.count == 1)
            #expect(audio.count == 1)
            #expect(part.bytes > 0)
            if let track = video.first {
                let formats = try await track.load(.formatDescriptions)
                let codec = formats.first.map { CMFormatDescriptionGetMediaSubType($0) }
                #expect(codec == kCMVideoCodecType_H264 || codec == kCMVideoCodecType_HEVC)
            }
        }
        // No partial files left behind.
        let left = try FileManager.default.contentsOfDirectory(atPath: out.path)
        #expect(left.count == 3)
        #expect(!left.contains { $0.hasPrefix(".") })
    }
}

/// A small H.264 + AAC test video: a moving gradient and a tone.
enum TestVideo {
    static func write(to url: URL, seconds: Int, fps: Int32 = 10) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let width = 160, height = 96
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: Int(fps) * 2],
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        let sampleRate = 44_100.0
        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64_000,
        ])
        audioInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)
        writer.add(audioInput)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)

        var asbd = AudioStreamBasicDescription(mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1,
                                               mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                       extensions: nil, formatDescriptionOut: &format)
        // A tenth of a second of sound with each frame: the writer interleaves within half a second and
        // stops taking one input while the other lags behind.
        let chunk = Int(sampleRate) / Int(fps)
        func waitFor(_ input: AVAssetWriterInput) async throws {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        for i in 0..<(seconds * Int(fps)) {
            try await waitFor(videoInput)
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            guard let buffer else { throw CocoaError(.fileWriteUnknown) }
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            for y in 0..<height {
                for x in 0..<width {
                    let p = base + y * stride + x * 4
                    p[0] = UInt8((x + i) & 255); p[1] = UInt8((y * 2 + i) & 255); p[2] = UInt8((i * 3) & 255); p[3] = 255
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: fps))

            try await waitFor(audioInput)
            var samples = [Int16](repeating: 0, count: chunk)
            for n in 0..<chunk {
                samples[n] = Int16(sin(Double(i * chunk + n) * 2 * .pi * 440 / sampleRate) * 8000)
            }
            let data = samples.withUnsafeBytes { Data($0) }
            var block: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count, blockAllocator: nil,
                                               customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block)
            data.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: data.count) }
            var sample: CMSampleBuffer?
            CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!,
                                                                 sampleCount: chunk, presentationTimeStamp: CMTime(value: CMTimeValue(i * chunk), timescale: CMTimeScale(sampleRate)),
                                                                 packetDescriptions: nil, sampleBufferOut: &sample)
            audioInput.append(sample!)
        }
        videoInput.markAsFinished()
        audioInput.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
