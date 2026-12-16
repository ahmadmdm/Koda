import Foundation
import SwiftUI
import Testing
@testable import Koda

@Suite struct VideoThemeTests {
    @Test func storedValuesMapToThemes() {
        #expect(VideoTheme(stored: nil) == .standard)
        #expect(VideoTheme(stored: "default") == .standard)
        #expect(VideoTheme(stored: "classic") == .classic)
        // An unknown or old value falls back to the default instead of failing.
        #expect(VideoTheme(stored: "neon") == .standard)
        #expect(VideoTheme(stored: "") == .standard)
    }

    @Test func rawValuesAndKeyAreStable() {
        // These are written to UserDefaults: changing them would reset every user's choice.
        #expect(VideoTheme.storageKey == "videoTheme")
        #expect(VideoTheme.standard.rawValue == "default")
        #expect(VideoTheme.classic.rawValue == "classic")
        #expect(VideoTheme.allCases == [.standard, .classic])
        #expect(VideoTheme.classic.isClassic && !VideoTheme.standard.isClassic)
    }

    @Test func readsTheChoiceFromDefaults() throws {
        let name = "VideoThemeTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(VideoTheme.current(in: defaults) == .standard)
        defaults.set(VideoTheme.classic.rawValue, forKey: VideoTheme.storageKey)
        #expect(VideoTheme.current(in: defaults) == .classic)
        defaults.set("garbage", forKey: VideoTheme.storageKey)
        #expect(VideoTheme.current(in: defaults) == .standard)
    }

    @Test func environmentDefaultsToTheStandardTheme() {
        var env = EnvironmentValues()
        #expect(env.videoTheme == .standard)
        env.videoTheme = .classic
        #expect(env.videoTheme == .classic)
    }

    @Test @MainActor func fontsFollowTheTheme() {
        #expect(VideoTheme.classic.font.classic)
        #expect(!VideoTheme.standard.font.classic)
        #expect(VideoTheme.standard.font.caption == KodaFont.caption)
        #expect(VideoTheme.classic.font.caption == Font.system(.caption))
    }

    @Test func classicMetaLineJoinsWithMiddleDots() {
        #expect(VideoTheme.classicMetaLine(channel: "قناة", views: "١٠ ألف مشاهدة", published: "قبل يومين")
                == "قناة · ١٠ ألف مشاهدة · قبل يومين")
        #expect(VideoTheme.classicMetaLine(channel: "Chan", views: nil, published: "") == "Chan")
        #expect(VideoTheme.classicMetaLine(channel: "", views: "5 views", published: nil) == LocaleDigits.localize("5 views"))
    }
}
