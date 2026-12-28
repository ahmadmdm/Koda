import SwiftUI
import Testing
@testable import Koda

/// The perceptual colour engine behind the Material 3 Expressive theme: OKLCH round-trips,
/// gamut mapping, CIE L* tone conversion and tonal palette families.
@Suite struct MaterialColorTests {
    @Test func oklchRoundTripsSrgbColours() {
        let samples: [(Double, Double, Double)] = [
            (0.40, 0.31, 0.64), (0.11, 0.55, 0.36), (0.82, 0.36, 0.15),
            (0.12, 0.47, 0.80), (0.5, 0.5, 0.5), (0, 0, 0), (1, 1, 1),
        ]
        for sample in samples {
            let back = OKLCH(r: sample.0, g: sample.1, b: sample.2).srgb()
            #expect(abs(back.r - sample.0) < 0.002, "red for \(sample)")
            #expect(abs(back.g - sample.1) < 0.002, "green for \(sample)")
            #expect(abs(back.b - sample.2) < 0.002, "blue for \(sample)")
        }
    }

    @Test func gamutMappingKeepsEveryChannelInRange() {
        for step in 0..<24 {
            let hue = Double(step) * .pi / 12
            for lightness in [0.05, 0.25, 0.45, 0.65, 0.85, 0.98] {
                let mapped = OKLCH(l: lightness, c: 0.5, h: hue).srgb()
                #expect((0...1).contains(mapped.r))
                #expect((0...1).contains(mapped.g))
                #expect((0...1).contains(mapped.b))
            }
        }
        // Extreme lightness is always in gamut.
        let black = OKLCH(l: 0, c: 0.4, h: 1).srgb()
        let white = OKLCH(l: 1, c: 0.4, h: 1).srgb()
        #expect(black.r < 0.01 && white.r > 0.99)
    }

    @Test func toneConvertsCieLightnessNotLinearValue() {
        // Material tones are CIE L*: 0 is black, 100 is white, 50 is mid-gray (~48% sRGB).
        #expect(MaterialTonalPalette.luminance(tone: 0) == 0)
        #expect(abs(MaterialTonalPalette.luminance(tone: 100) - 1) < 1e-9)
        #expect(abs(MaterialTonalPalette.luminance(tone: 50) - 0.184) < 0.005)
        #expect(MaterialTonalPalette.oklabLightness(tone: 0) == 0)
        #expect(abs(MaterialTonalPalette.oklabLightness(tone: 100) - 1) < 1e-9)

        let neutral = MaterialTonalPalette(hue: 0, chroma: 0)
        let mid = neutral.rgb(tone: 50)
        #expect(mid.r > 0.40 && mid.r < 0.55)
        #expect(abs(mid.r - mid.g) < 1e-6 && abs(mid.g - mid.b) < 1e-6)
        let dark = neutral.rgb(tone: 6)
        #expect(dark.r > 0.06 && dark.r < 0.12) // deep surface, not pitch black
        let light = neutral.rgb(tone: 98)
        #expect(light.r > 0.94)
    }

    @Test func tonalPalettesSeparateKeyColoursAndTints() {
        let violet = MaterialPalettes(seed: (0.40, 0.31, 0.64))
        #expect(violet.primary.chroma > violet.secondary.chroma)
        #expect(violet.secondary.chroma > violet.neutral.chroma)
        #expect(violet.neutralVariant.chroma >= violet.neutral.chroma)
        #expect(violet.primary.hue != violet.tertiary.hue)
        #expect(violet.error.chroma > 0.15)

        for seed in [(0.0, 0.0, 0.0), (1.0, 1.0, 1.0)] {
            let mono = MaterialPalettes(seed: seed)
            #expect(mono.primary.chroma < 0.03)
            #expect(mono.neutral.chroma < 0.005)
        }
    }

    @Test func mixingIsLinearAndBounded() {
        let a = Color(red: 0.1, green: 0.2, blue: 0.3)
        let b = Color(red: 0.8, green: 0.6, blue: 0.4)
        let start = M3Scheme.mix(a, b, 0)
        let end = M3Scheme.mix(a, b, 1)
        let mid = M3Scheme.mix(a, b, 0.5)
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var mr: CGFloat = 0, mg: CGFloat = 0, mb: CGFloat = 0, ma: CGFloat = 0
        var er: CGFloat = 0, eg: CGFloat = 0, eb: CGFloat = 0, ea: CGFloat = 0
        UIColor(start).getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        UIColor(mid).getRed(&mr, green: &mg, blue: &mb, alpha: &ma)
        UIColor(end).getRed(&er, green: &eg, blue: &eb, alpha: &ea)
        #expect(abs(Double(ar) - 0.1) < 0.005)
        #expect(abs(Double(er) - 0.8) < 0.005)
        // Linear-light mixing sits above the naive sRGB midpoint for the dark channel.
        #expect(mr > 0.44 && mr < 0.60)
    }
}
