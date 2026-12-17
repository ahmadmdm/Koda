import Foundation
import Observation
import SwiftUI

/// The equalizer's presets. Flat is the default and means no processing at all (no tap).
nonisolated enum EqualizerPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case flat, bassBoost, vocal, car, night, treble, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .flat: String(localized: "Flat")
        case .bassBoost: String(localized: "Bass boost")
        case .vocal: String(localized: "Vocal boost")
        case .car: String(localized: "Car")
        case .night: String(localized: "Quiet / Night")
        case .treble: String(localized: "Treble boost")
        case .custom: String(localized: "Custom")
        }
    }

    /// Band gains in dB (32 Hz … 16 kHz) and a preamp that keeps the loudest band from clipping.
    /// nil for Custom, whose values are the listener's.
    var definition: (gains: [Double], preamp: Double)? {
        switch self {
        case .flat: (Array(repeating: 0, count: 10), 0)
        case .bassBoost: ([6, 5.5, 4.5, 2.5, 0.5, 0, 0, 0, 0, 0], -6)
        case .vocal: ([-2, -2, -1, 0, 2, 3.5, 4, 3, 1, 0], -4)
        case .car: ([4, 3.5, 2, 0, -1, 0, 1, 2.5, 3, 2.5], -4.5)
        // Gentle loudness: at low volume the ear loses the lows and highs first.
        case .night: ([3, 2.5, 1.5, 0, 0, 0, 0, 0.5, 1.5, 2], -3)
        case .treble: ([0, 0, 0, 0, 0, 0.5, 2, 4, 5.5, 6], -6)
        case .custom: nil
        }
    }
}

/// What is saved: the preset, and the Custom curve (kept while another preset is chosen).
nonisolated struct EqualizerSettings: Codable, Equatable, Sendable {
    var preset: EqualizerPreset = .flat
    var customGains: [Double] = Array(repeating: 0, count: 10)
    var customPreamp: Double = 0

    static let key = "equalizer"

    var gains: [Double] { preset.definition?.gains ?? customGains }
    var preamp: Double { preset.definition?.preamp ?? customPreamp }

    /// False when nothing would change the sound: Flat, or Custom left at zero. Then no tap is installed.
    var isActive: Bool { preamp != 0 || gains.contains { $0 != 0 } }

    /// Saved values from an older or damaged copy are brought back in range.
    func sanitized() -> EqualizerSettings {
        var copy = self
        var gains = customGains.prefix(EqualizerBands.count).map { $0.isFinite ? min(max($0, EqualizerBands.gainRange.lowerBound), EqualizerBands.gainRange.upperBound) : 0 }
        gains += Array(repeating: 0, count: EqualizerBands.count - gains.count)
        copy.customGains = gains
        copy.customPreamp = customPreamp.isFinite ? min(max(customPreamp, EqualizerBands.preampRange.lowerBound), EqualizerBands.preampRange.upperBound) : 0
        return copy
    }

    static func load(from defaults: UserDefaults) -> EqualizerSettings {
        guard let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(EqualizerSettings.self, from: data) else { return EqualizerSettings() }
        return saved.sanitized()
    }

    func save(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }
}

/// The equalizer's settings for the app: saved, handed to the audio thread, and announced to the
/// player when the equalizer turns on or off (it then adds or removes the taps).
@MainActor
@Observable
final class EqualizerStore {
    static let shared = EqualizerStore()

    private(set) var settings: EqualizerSettings
    /// The song playing can't be equalized (an HLS stream: lossless streaming, a live stream).
    var currentStreamUnsupported = false
    /// Called with `isActive` when it changes.
    @ObservationIgnored var activationChanged: ((Bool) -> Void)?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let target: EqualizerTarget

    init(defaults: UserDefaults = .standard, target: EqualizerTarget = .shared) {
        self.defaults = defaults
        self.target = target
        settings = EqualizerSettings.load(from: defaults)
        publish()
    }

    var preset: EqualizerPreset { settings.preset }
    var gains: [Double] { settings.gains }
    var preamp: Double { settings.preamp }
    var isActive: Bool { settings.isActive }

    func select(_ preset: EqualizerPreset) {
        update { $0.preset = preset }
    }

    /// Moving a band starts Custom from the curve that was showing.
    func setGain(_ gain: Double, band: Int) {
        guard EqualizerBands.frequencies.indices.contains(band) else { return }
        update { settings in
            settings.customGains = settings.gains
            settings.customPreamp = settings.preamp
            settings.preset = .custom
            settings.customGains[band] = min(max(gain, EqualizerBands.gainRange.lowerBound), EqualizerBands.gainRange.upperBound)
        }
    }

    func setPreamp(_ preamp: Double) {
        update { settings in
            settings.customGains = settings.gains
            settings.preset = .custom
            settings.customPreamp = min(max(preamp, EqualizerBands.preampRange.lowerBound), EqualizerBands.preampRange.upperBound)
        }
    }

    /// Back to Flat, with the Custom curve cleared.
    func reset() {
        update { $0 = EqualizerSettings() }
    }

    private func update(_ change: (inout EqualizerSettings) -> Void) {
        let wasActive = isActive
        var next = settings
        change(&next)
        next = next.sanitized()
        guard next != settings else { return }
        settings = next
        settings.save(to: defaults)
        publish()
        if wasActive != isActive { activationChanged?(isActive) }
    }

    private func publish() {
        // Off is published as zeros: taps still running glide to unity before they are removed.
        target.set(gains: isActive ? gains : Array(repeating: 0, count: EqualizerBands.count), preamp: isActive ? preamp : 0)
    }
}
