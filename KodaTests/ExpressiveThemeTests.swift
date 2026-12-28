import SwiftUI
import Testing
import UIKit
@testable import Koda

/// The Material 3 Expressive identity: complete tonal roles from every palette seed, readable
/// contrast in both schemes, fixed and inverse roles, AMOLED surfaces, shapes, type scale and
/// the motion physics.
@Suite struct ExpressiveThemeTests {
    private func rgb(_ color: Color) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        return (r, g, b)
    }

    private func luminance(_ color: Color) -> CGFloat {
        let c = rgb(color)
        func channel(_ v: CGFloat) -> CGFloat { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
    }

    private func contrast(_ a: Color, _ b: Color) -> CGFloat {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private let seeds: [(r: Double, g: Double, b: Double)] = [
        (0.40, 0.31, 0.64), (0.11, 0.55, 0.36), (0.82, 0.36, 0.15), (0.12, 0.47, 0.80),
        (0.78, 0.16, 0.23), (0.80, 0.27, 0.52), (0.66, 0.47, 0.0), (0.25, 0.27, 0.55),
        (0.0, 0.0, 0.0), (1.0, 1.0, 1.0), (0.5, 0.5, 0.5),
    ]

    @Test func visualStyleIdsAreStable() {
        #expect(VisualStyle.standard.rawValue == "standard")
        #expect(VisualStyle.expressive.rawValue == "expressive")
        #expect(VisualStyle.allCases.map(\.id) == ["standard", "expressive"])
        #expect(VisualStyle.storageKey == "visualStyle")
        #expect(M3Scheme.amoledKey == "m3Amoled")
    }

    @MainActor @Test func paletteSeedsFollowTheLightAndDarkAccents() {
        #expect(Palette.violet.seed(dark: false).r != Palette.violet.seed(dark: true).r)
        let emeraldLight = Palette.emerald.seed(dark: false)
        let emeraldDark = Palette.emerald.seed(dark: true)
        #expect(emeraldLight.r == emeraldDark.r && emeraldLight.g == emeraldDark.g && emeraldLight.b == emeraldDark.b)
        for palette in Palette.allCases {
            for dark in [false, true] {
                let seed = palette.seed(dark: dark)
                #expect((0...1).contains(seed.r) && (0...1).contains(seed.g) && (0...1).contains(seed.b))
            }
        }
    }

    @Test func schemeIsLightInLightModeAndDarkInDarkMode() {
        let seed = (r: 0.40, g: 0.31, b: 0.64) // violet
        let light = M3Scheme(seed: seed, dark: false)
        let dark = M3Scheme(seed: seed, dark: true)
        #expect(!light.dark && dark.dark)
        #expect(luminance(light.background) > 0.7)
        #expect(luminance(dark.background) < 0.03)
        #expect(luminance(light.primary) < luminance(dark.primary))
        #expect(light.primaryContainer != light.primary)
        #expect(dark.primaryContainer != dark.primary)
        // The three key families stay distinct hues/chromas, not one accent repeated.
        #expect(light.primary != light.secondary)
        #expect(light.secondary != light.tertiary)
        #expect(light.tertiary != light.error)
    }

    @Test func textRolesMeetReadableContrastForEveryPalette() {
        for seed in seeds {
            for dark in [false, true] {
                let s = M3Scheme(seed: seed, dark: dark)
                let pairs: [(String, Color, Color)] = [
                    ("onPrimary/primary", s.onPrimary, s.primary),
                    ("onPrimaryContainer/primaryContainer", s.onPrimaryContainer, s.primaryContainer),
                    ("onSecondary/secondary", s.onSecondary, s.secondary),
                    ("onSecondaryContainer/secondaryContainer", s.onSecondaryContainer, s.secondaryContainer),
                    ("onTertiary/tertiary", s.onTertiary, s.tertiary),
                    ("onTertiaryContainer/tertiaryContainer", s.onTertiaryContainer, s.tertiaryContainer),
                    ("onError/error", s.onError, s.error),
                    ("onErrorContainer/errorContainer", s.onErrorContainer, s.errorContainer),
                    ("onSurface/surface", s.onSurface, s.surface),
                    ("onBackground/background", s.onBackground, s.background),
                    ("onSurface/surfaceContainer", s.onSurface, s.surfaceContainer),
                    ("onSurface/surfaceContainerHigh", s.onSurface, s.surfaceContainerHigh),
                    ("onSurfaceVariant/surfaceVariant", s.onSurfaceVariant, s.surfaceVariant),
                    ("onSurfaceVariant/surface", s.onSurfaceVariant, s.surface),
                    ("onSurfaceVariant/surfaceContainer", s.onSurfaceVariant, s.surfaceContainer),
                    ("inverseOnSurface/inverseSurface", s.inverseOnSurface, s.inverseSurface),
                    ("onPrimaryFixed/primaryFixed", s.onPrimaryFixed, s.primaryFixed),
                    ("onPrimaryFixedVariant/primaryFixed", s.onPrimaryFixedVariant, s.primaryFixed),
                    ("onSecondaryFixed/secondaryFixed", s.onSecondaryFixed, s.secondaryFixed),
                    ("onSecondaryFixedVariant/secondaryFixed", s.onSecondaryFixedVariant, s.secondaryFixed),
                    ("onTertiaryFixed/tertiaryFixed", s.onTertiaryFixed, s.tertiaryFixed),
                    ("onTertiaryFixedVariant/tertiaryFixed", s.onTertiaryFixedVariant, s.tertiaryFixed),
                ]
                for (name, foreground, background) in pairs {
                    #expect(contrast(foreground, background) >= 4.5, "\(name) \(dark ? "dark" : "light") seed \(seed)")
                }
            }
        }
    }

    @Test func surfacesAreTonalAndLayeredInBothSchemes() {
        let seed = (r: 0.40, g: 0.31, b: 0.64)
        let light = M3Scheme(seed: seed, dark: false)
        let dark = M3Scheme(seed: seed, dark: true)

        // The page and the cards are different tonal steps in both modes: cards read as raised.
        #expect(light.background != light.surfaceContainer)
        #expect(dark.background != dark.surfaceContainer)
        #expect(luminance(light.surfaceContainer) > luminance(light.background))
        #expect(luminance(dark.surfaceContainer) > luminance(dark.background))

        // Container hierarchy: brightest to deepest in light, deepest to brightest in dark.
        #expect(luminance(light.surfaceContainerLowest) > luminance(light.surfaceContainerHighest))
        #expect(luminance(dark.surfaceContainerLowest) < luminance(dark.surfaceContainerHighest))

        // A tonal derivative is a different shade, not the same colour twice.
        #expect(light.surfaceContainerLowest != light.surfaceContainerHighest)
        #expect(light.outline != light.outlineVariant)
        #expect(light.surfaceDim != light.surfaceBright)
    }

    @Test func fixedRolesStayTheSameWhileInverseRolesFlip() {
        let seed = (r: 0.82, g: 0.36, b: 0.15)
        let light = M3Scheme(seed: seed, dark: false)
        let dark = M3Scheme(seed: seed, dark: true)
        #expect(light.primaryFixed == dark.primaryFixed)
        #expect(light.primaryFixedDim == dark.primaryFixedDim)
        #expect(light.onPrimaryFixed == dark.onPrimaryFixed)
        #expect(light.onPrimaryFixedVariant == dark.onPrimaryFixedVariant)
        #expect(light.secondaryFixed == dark.secondaryFixed)
        #expect(light.tertiaryFixed == dark.tertiaryFixed)

        // Inverse roles put light text on a dark surface in light mode, and vice versa.
        #expect(luminance(light.inverseOnSurface) > luminance(light.inverseSurface))
        #expect(luminance(dark.inverseOnSurface) < luminance(dark.inverseSurface))
        #expect(light.inversePrimary != light.primary)
        #expect(dark.inversePrimary != dark.primary)
        #expect(luminance(light.scrim) < 0.01)
    }

    @Test func amoledTurnsDarkSurfacesPureBlack() {
        let seed = (r: 0.40, g: 0.31, b: 0.64)
        let dark = M3Scheme(seed: seed, dark: true, amoled: true)
        let standardDark = M3Scheme(seed: seed, dark: true, amoled: false)
        #expect(dark.amoled)
        #expect(!standardDark.amoled)
        #expect(dark.background != standardDark.background)

        let background = rgb(dark.background)
        #expect(background.r == 0 && background.g == 0 && background.b == 0)
        let surface = rgb(dark.surface)
        #expect(surface.r == 0 && surface.g == 0 && surface.b == 0)

        // Android's AMOLED ladder: 0A, 10, 18, 20 (sRGB 10, 16, 24, 32).
        #expect(abs(Double(rgb(dark.surfaceContainerLow).r) * 255 - 10) < 1.5)
        #expect(abs(Double(rgb(dark.surfaceContainer).r) * 255 - 16) < 1.5)
        #expect(abs(Double(rgb(dark.surfaceContainerHigh).r) * 255 - 24) < 1.5)
        #expect(abs(Double(rgb(dark.surfaceContainerHighest).r) * 255 - 32) < 1.5)

        // Light mode never goes AMOLED, even when the setting is on for later.
        let light = M3Scheme(seed: seed, dark: false, amoled: true)
        #expect(!light.amoled)
        #expect(luminance(light.background) > 0.7)
        #expect(contrast(dark.onSurface, dark.surfaceContainer) >= 4.5)
    }

    @Test func shapesMatchAndroidExpressiveShapes() {
        #expect(M3Shapes.extraSmall == 8)
        #expect(M3Shapes.small == 12)
        #expect(M3Shapes.medium == 20)
        #expect(M3Shapes.large == 28)
        #expect(M3Shapes.extraLarge == 36)
        #expect(M3ShapeKind.capsule.restCornerRadius > M3ShapeKind.capsule.pressedCornerRadius)
        #expect(M3ShapeKind.circle.restCornerRadius > M3ShapeKind.circle.pressedCornerRadius)
        #expect(M3ShapeKind.rounded(28).restCornerRadius == 28)
        #expect(M3ShapeKind.rounded(28).pressedCornerRadius < 28)
    }

    @Test func typeScaleCoversAllFifteenMaterialRoles() {
        #expect(M3Type.all.count == 15)
        let sizes = M3Type.all.map(\.size)
        #expect(sizes == [57, 45, 36, 32, 28, 24, 22, 16, 14, 16, 14, 12, 14, 12, 11])
        #expect(M3Type.displayLarge.size > M3Type.headlineLarge.size)
        #expect(M3Type.headlineLarge.size > M3Type.titleLarge.size)
        #expect(M3Type.titleLarge.size > M3Type.bodyLarge.size)
        #expect(M3Type.bodyLarge.size > M3Type.labelLarge.size)
        for role in M3Type.all {
            #expect(role.lineHeight >= role.size, "line height for \(role.size)")
            #expect(role.lineSpacing >= 0)
            #expect(role.tracking >= -0.25 && role.tracking <= 0.6)
        }
        #expect(M3Type.labelLarge.weight == .semibold)
        #expect(M3Type.titleMedium.weight == .semibold)
        #expect(M3Type.bodyLarge.weight == .regular)
    }

    @MainActor @Test func schemeCacheReusesByQuantizedSeedAndMode() {
        let cache = M3SchemeCache(limit: 4)
        let a = cache.scheme(seed: (0.4001, 0.3101, 0.6401), dark: true)
        let b = cache.scheme(seed: (0.4002, 0.3102, 0.6402), dark: true)
        #expect(a == b)
        #expect(cache.cachedCount == 1)

        let light = cache.scheme(seed: (0.4001, 0.3101, 0.6401), dark: false)
        let amoled = cache.scheme(seed: (0.4001, 0.3101, 0.6401), dark: true, amoled: true)
        #expect(a != light)
        #expect(a != amoled)
        #expect(cache.cachedCount == 3)

        _ = cache.scheme(seed: (0.1, 0.2, 0.3), dark: true)
        #expect(cache.cachedCount == 4)
        _ = cache.scheme(seed: (0.4, 0.5, 0.6), dark: true)
        #expect(cache.cachedCount == 4)
        cache.removeAll()
        #expect(cache.cachedCount == 0)
    }

    @Test func motionSpringsFollowComposeExpressivePhysics() {
        #expect(abs(M3Motion.fastSpatialSpec.dampingRatio - 0.6) < 0.01)
        #expect(abs(M3Motion.defaultSpatialSpec.dampingRatio - 0.6) < 0.01)
        #expect(abs(M3Motion.slowSpatialSpec.dampingRatio - 0.6) < 0.01)
        #expect(abs(M3Motion.fastEffectsSpec.dampingRatio - 1.0) < 0.01)
        #expect(abs(M3Motion.defaultEffectsSpec.dampingRatio - 1.0) < 0.01)
        #expect(abs(M3Motion.slowEffectsSpec.dampingRatio - 1.0) < 0.01)
        #expect(M3Motion.fastSpatialSpec.stiffness == 800)
        #expect(M3Motion.defaultSpatialSpec.stiffness == 380)
        #expect(M3Motion.slowSpatialSpec.stiffness == 200)
        #expect(M3Motion.fastEffectsSpec.stiffness == 3800)
        #expect(M3Motion.defaultEffectsSpec.stiffness == 1600)
        #expect(M3Motion.slowEffectsSpec.stiffness == 800)
    }
}
