import SwiftUI
import UIKit

/// A pure-Swift perceptual colour model for the Material 3 Expressive palette: tones are OKLab
/// lightness (0–100), hues and chroma are OKLCH, and every colour is gamut-mapped into sRGB by
/// binary-searching the largest chroma that fits. Material's own HCT is a CAM16 variant of the
/// same idea; OKLCH gives the same tonal contract (fixed tones, seed hue, role chroma) with no
/// dependency and colours that stay in gamut on every device.
nonisolated struct OKLCH: Equatable, Sendable {
    var l: Double
    var c: Double
    var h: Double

    init(l: Double, c: Double, h: Double) {
        self.l = l
        self.c = c
        self.h = h
    }

    init(r: Double, g: Double, b: Double) {
        let lr = OKLCH.linear(r), lg = OKLCH.linear(g), lb = OKLCH.linear(b)
        let l = cbrt(0.4122214708 * lr + 0.5363325363 * lg + 0.0514459929 * lb)
        let m = cbrt(0.2119034982 * lr + 0.6806995451 * lg + 0.1073969566 * lb)
        let s = cbrt(0.0883024619 * lr + 0.2817188376 * lg + 0.6299787005 * lb)
        let L = 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s
        let a = 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s
        let bb = 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
        self.l = L
        self.c = hypot(a, bb)
        self.h = atan2(bb, a)
    }

    /// Linear-light channels of the closest in-gamut colour at this lightness and hue, holding the
    /// requested chroma when it fits and the largest that does otherwise.
    func rgb() -> (r: Double, g: Double, b: Double) {
        let lightness = max(0, min(1, l))
        let hue = h
        let chroma = max(0, c)
        func raw(_ c: Double) -> (Double, Double, Double) {
            let a = c * cos(hue), b = c * sin(hue)
            let l_ = lightness + 0.3963377774 * a + 0.2158037573 * b
            let m_ = lightness - 0.1055613458 * a - 0.0638541728 * b
            let s_ = lightness - 0.0894841775 * a - 1.2914855480 * b
            let l = l_ * l_ * l_, m = m_ * m_ * m_, s = s_ * s_ * s_
            return (4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                    -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                    -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
        }
        func inGamut(_ channels: (Double, Double, Double)) -> Bool {
            let ε = 0.0005
            return channels.0 >= -ε && channels.0 <= 1 + ε && channels.1 >= -ε && channels.1 <= 1 + ε
                && channels.2 >= -ε && channels.2 <= 1 + ε
        }
        var channels = raw(chroma)
        if !inGamut(channels) {
            var low = 0.0, high = chroma
            for _ in 0..<22 {
                let mid = (low + high) / 2
                if inGamut(raw(mid)) { low = mid } else { high = mid }
            }
            channels = raw(low)
        }
        return (max(0, min(1, channels.0)), max(0, min(1, channels.1)), max(0, min(1, channels.2)))
    }

    // MARK: sRGB transfer

    private static func linear(_ channel: Double) -> Double {
        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
    }

    private static func gamma(_ channel: Double) -> Double {
        channel <= 0.0031308 ? 12.92 * channel : 1.055 * pow(channel, 1 / 2.4) - 0.055
    }

    /// The sRGB components (0–1) of the gamut-mapped colour.
    func srgb() -> (r: Double, g: Double, b: Double) {
        let linear = rgb()
        return (Self.gamma(linear.r), Self.gamma(linear.g), Self.gamma(linear.b))
    }

    var color: Color {
        let c = srgb()
        return Color(UIColor(red: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: 1))
    }
}

/// One Material tonal palette: a fixed hue and chroma with a colour at any tone 0–100.
///
/// Material tones are CIE L* (perceptual lightness), not linear luminance or OKLab's own L. A tone
/// of 12 is a dark page, 24 a raised dark card, 90 a light font on dark and 94–98 pale light
/// surfaces; converting L* to Y gives the OKLab lightness that produces those sRGB values.
nonisolated struct MaterialTonalPalette: Sendable {
    var hue: Double
    var chroma: Double

    /// CIE L* (0–100) to a Y (0–1) value.
    static func luminance(tone: Double) -> Double {
        let lstar = max(0, min(100, tone))
        return lstar > 8 ? pow((lstar + 16) / 116, 3) : lstar / 903.3
    }

    /// CIE L* (0–100) to OKLab lightness.
    static func oklabLightness(tone: Double) -> Double {
        cbrt(luminance(tone: tone))
    }

    func color(tone: Double) -> Color {
        OKLCH(l: Self.oklabLightness(tone: tone), c: chroma, h: hue).color
    }

    func rgb(tone: Double) -> (r: Double, g: Double, b: Double) {
        OKLCH(l: Self.oklabLightness(tone: tone), c: chroma, h: hue).srgb()
    }
}

/// Material 3's key-colour families derived from the app's accent seed, as `SchemeExpressive`
/// does: a primary palette, a quieter secondary, a tertiary at a neighbouring hue, tinted
/// neutrals for every surface, and the fixed error palette.
nonisolated struct MaterialPalettes: Sendable {
    var primary, secondary, tertiary, neutral, neutralVariant, error: MaterialTonalPalette

    init(seed: (r: Double, g: Double, b: Double)) {
        let source = OKLCH(r: seed.r, g: seed.g, b: seed.b)
        // A Black/White seed carries no hue: keep accents neutral instead of inventing a colour.
        let monochrome = source.c < 0.025

        primary = MaterialTonalPalette(hue: source.h, chroma: monochrome ? min(source.c, 0.012) : max(0.09, min(0.22, source.c * 1.12)))
        secondary = MaterialTonalPalette(hue: source.h, chroma: monochrome ? min(source.c, 0.008) : max(0.04, min(0.095, source.c * 0.42)))
        tertiary = MaterialTonalPalette(hue: source.h + .pi / 3, chroma: monochrome ? min(source.c, 0.01) : max(0.07, min(0.14, source.c * 0.62)))
        neutral = MaterialTonalPalette(hue: source.h, chroma: min(0.012, source.c * 0.10))
        neutralVariant = MaterialTonalPalette(hue: source.h, chroma: min(0.028, source.c * 0.20))
        error = MaterialTonalPalette(hue: 0.50, chroma: 0.19)
    }
}
