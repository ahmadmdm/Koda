import Testing
import Foundation
import SwiftUI
@testable import Koda

@Suite("Visual: digits, palette, icons")
struct VisualTests {
    // MARK: Digits

    @Test func arabicLocaleWritesArabicIndicDigits() {
        let ar = Locale(identifier: "ar_SA")
        #expect(LocaleDigits.localize("3:45", locale: ar) == "٣:٤٥")
        #expect(LocaleDigits.duration(267, locale: ar) == "٤:٢٧")
        #expect(LocaleDigits.duration(3723, locale: ar) == "١:٠٢:٠٣")
        #expect(!LocaleDigits.usesWesternDigits(ar))
    }

    @Test func westernNumberingSettingKeepsWesternDigits() {
        // The iPhone's Settings › Numbers: Western, for Arabic.
        let ar = Locale(identifier: "ar_SA@numbers=latn")
        #expect(LocaleDigits.localize("3:45", locale: ar) == "3:45")
        #expect(LocaleDigits.duration(267, locale: ar) == "4:27")
        #expect(LocaleDigits.usesWesternDigits(ar))
    }

    @Test func englishKeepsWesternDigits() {
        let en = Locale(identifier: "en_US")
        #expect(LocaleDigits.duration(267, locale: en) == "4:27")
        #expect(LocaleDigits.duration(3723, locale: en) == "1:02:03")
        #expect(LocaleDigits.duration(-5, locale: en) == "0:00")
        #expect(LocaleDigits.localize("1.2M views", locale: en) == "1.2M views")
    }

    @Test func localizeOnlyChangesDigitsAndTheirSigns() {
        let ar = Locale(identifier: "ar_EG")
        #expect(LocaleDigits.localize("1.2M مشاهدة", locale: ar) == "١٫٢M مشاهدة")
        #expect(LocaleDigits.localize("مشاهدة 1,847,400,794", locale: ar) == "مشاهدة ١٬٨٤٧٬٤٠٠٬٧٩٤")
        // Only a sign between two digits changes: list commas and sentence dots stay.
        #expect(LocaleDigits.localize("نعم, 3 مقاطع.", locale: ar) == "نعم, ٣ مقاطع.")
        #expect(LocaleDigits.localize("2009/10/24", locale: ar) == "٢٠٠٩/١٠/٢٤")
        #expect(LocaleDigits.localize("1,847.5", locale: Locale(identifier: "en_US")) == "1,847.5")
        #expect(LocaleDigits.localize("بلا أرقام", locale: ar) == "بلا أرقام")
        #expect(LocaleDigits.localize("", locale: ar) == "")
    }

    @Test func remainingTimeIsIsolatedLeftToRight() {
        let text = LocaleDigits.remaining(65, locale: Locale(identifier: "ar_SA"))
        #expect(text == "\u{2066}-١:٠٥\u{2069}")
    }

    /// Formatted numbers (Text interpolation, `.formatted()`) and hand-written ones now agree.
    @Test func matchesFoundationNumberFormatting() {
        for id in ["ar_SA", "ar_SA@numbers=latn", "en_US", "fa_IR", "ar_AE"] {
            let locale = Locale(identifier: id)
            #expect(LocaleDigits.localize("12", locale: locale) == 12.formatted(.number.locale(locale)), "\(id)")
        }
    }

    // MARK: Palette

    private func pixels(_ colors: [(UInt8, UInt8, UInt8, Int)]) -> [UInt8] {
        colors.flatMap { c in Array(repeating: [c.0, c.1, c.2, 255], count: c.3).flatMap { $0 } }
    }

    @Test func paletteFindsTheMainColoursBiggestFirst() {
        let px = pixels([(220, 30, 30, 300), (30, 60, 220, 200), (30, 200, 60, 76)])
        let palette = ArtworkTint.palette(rgba: px)
        #expect(palette.count == 3)
        #expect(palette[0].r > 0.8 && palette[0].g < 0.2)   // red, the biggest
        #expect(palette[1].b > 0.8)                          // blue
        #expect(palette[2].g > 0.7)                          // green
    }

    @Test func paletteCapsAtFourAndSkipsTinyAreas() {
        let px = pixels([(220, 30, 30, 100), (30, 60, 220, 100), (30, 200, 60, 100), (230, 200, 20, 100), (200, 30, 200, 100), (20, 200, 200, 3)])
        let palette = ArtworkTint.palette(rgba: px, maxColors: 4)
        #expect(palette.count == 4)
        #expect(!palette.contains { $0.distance(to: PaletteColor(r: 20 / 255, g: 200 / 255, b: 200 / 255)) < 0.1 })
    }

    @Test func plainCoverStillGetsSeveralTones() {
        let palette = ArtworkTint.palette(rgba: pixels([(40, 90, 200, 576)]))
        #expect(palette.count == 3)
        #expect(palette[1].b < palette[0].b && palette[2].b >= palette[0].b)
    }

    @Test func emptyOrTransparentImageGivesNoPalette() {
        #expect(ArtworkTint.palette(rgba: []).isEmpty)
        #expect(ArtworkTint.palette(rgba: [UInt8](repeating: 0, count: 64)).isEmpty)
    }

    @Test func backgroundTonesFollowTheColourScheme() {
        let red = PaletteColor(r: 0.9, g: 0.1, b: 0.1)
        #expect(red.forBackground(dark: true).hsb.b <= 0.45)
        #expect(red.forBackground(dark: false).hsb.b >= 0.75)
        let mid = red.mixed(with: PaletteColor(r: 0.1, g: 0.1, b: 0.9), by: 0.5)
        #expect(abs(mid.r - 0.5) < 0.001 && abs(mid.b - 0.5) < 0.001)
    }

    @Test func meshFrameFadesBetweenSongs() {
        let a = [PaletteColor(r: 1, g: 0, b: 0)], b = [PaletteColor(r: 0, g: 0, b: 1)]
        let frame = LivingMeshFrame(from: a, to: b, changedAt: .now, dark: true, base: .black)
        #expect(frame.colors(progress: 0) == Array(repeating: a[0].forBackground(dark: true), count: 9))
        #expect(frame.colors(progress: 1) == Array(repeating: b[0].forBackground(dark: true), count: 9))
        #expect(LivingMeshFrame.points(at: 1234).count == 9)
        #expect(LivingMeshFrame.points(at: 1234).allSatisfy { $0.x >= 0 && $0.x <= 1 && $0.y >= 0 && $0.y <= 1 })
    }

    // MARK: Icons

    @Test func iconPickerHidesWithoutAlternateIcons() {
        #expect(AppIconChoice.available(info: [:], supportsAlternateIcons: true).isEmpty)
        let info: [String: Any] = ["CFBundleIcons": ["CFBundlePrimaryIcon": [:], "CFBundleAlternateIcons": ["AppIcon-Gold": [:], "AppIcon-Dark": [:]]]]
        #expect(AppIconChoice.available(info: info, supportsAlternateIcons: false).isEmpty)
        #expect(AppIconChoice.available(info: info, supportsAlternateIcons: true) == [.standard, .gold, .dark])
        #expect(AppIconChoice(iconName: nil) == .standard)
        #expect(AppIconChoice(iconName: "AppIcon-Vivid") == .vivid)
        #expect(AppIconChoice(iconName: "Unknown") == .standard)
    }
}
