import Foundation
import Testing
import AVFoundation
@testable import Koda

@MainActor
@Suite struct EqualizerTests {
    @Test func presetsAndCustomSurviveRelaunch() throws {
        let suite = "EqualizerTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let target = EqualizerTarget()
        let store = EqualizerStore(defaults: defaults, target: target)
        var changes: [Bool] = []
        store.activationChanged = { changes.append($0) }
        store.select(.bassBoost)
        let bass = store.gains
        let preamp = store.preamp
        store.setGain(3.5, band: 4)
        #expect(store.preset == .custom && store.gains[0] == bass[0] && store.preamp == preamp)
        #expect(target.gain(4) == 3.5)
        store.setPreamp(-2)
        store.select(.flat)
        #expect(target.gain(4) == 0 && target.preamp == 0)
        #expect(changes == [true, false])
        let restored = EqualizerStore(defaults: defaults, target: target)
        restored.select(.custom)
        #expect(restored.gains[4] == 3.5 && restored.preamp == -2)
        restored.reset()
        #expect(EqualizerSettings.load(from: defaults) == EqualizerSettings())
    }

    @Test func responseAndRange() {
        let dirty = EqualizerSettings(preset: .custom, customGains: [99, -99, .nan], customPreamp: 10)
        let settings = dirty.sanitized()
        #expect(settings.gains == [12, -12, 0, 0, 0, 0, 0, 0, 0, 0])
        #expect(settings.preamp == 6)
        for preset in EqualizerPreset.allCases {
            let settings = EqualizerSettings(preset: preset)
            let curve = EqualizerResponse.curve(gains: settings.gains, preamp: settings.preamp)
            #expect(curve.count == 96 && curve.allSatisfy(\.isFinite))
            if !settings.isActive { #expect(curve.allSatisfy { $0 == 0 }) }
        }
    }

    @Test func kernelTracksPlottedGainAndKeepsChannelsSeparate() throws {
        let target = EqualizerTarget()
        var gains = Array(repeating: 0.0, count: 10)
        gains[5] = 6
        target.set(gains: gains, preamp: -3)
        let kernel = EqualizerKernel(sampleRate: 48_000, target: target, rampIn: false)
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        let data = try #require(buffer.floatChannelData)
        for i in 0..<4800 {
            data[0][i] = Float(0.1 * sin(2 * .pi * Double(i) / 48))
            data[1][i] = 0
        }
        kernel.process(buffer.mutableAudioBufferList, frames: 4800)
        let peak = (2400..<4800).map { abs(data[0][$0]) }.max() ?? 0
        let predicted = EqualizerResponse.db(at: 1000, gains: gains, preamp: -3)
        #expect(abs(20 * log10(Double(peak) / 0.1) - predicted) < 0.01)
        #expect((0..<4800).allSatisfy { data[1][$0] == 0 })
    }
}
