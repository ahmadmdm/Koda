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

extension VideoThemeTests {
    @Test func publicationIsIndependentOfLongTitlesAndChannels() {
        let long = String(repeating: "عنوان طويل ", count: 30)
        var video = Video(id: "T0nHvXBpN1A", title: long, channel: long, views: "1M views", published: " قبل ساعتين ")
        #expect(video.publicationLabel() == "قبل ساعتين")
        video.published = "  "
        #expect(video.publicationLabel() == nil)
        let now = Date()
        video.publishedDate = now.addingTimeInterval(-7200)
        #expect(video.publicationLabel(now: now, locale: Locale(identifier: "en_US")) == LocaleDigits.localize("2 hours ago"))
        #expect(video.publicationLabel(now: now, locale: Locale(identifier: "ar_SA"))?.contains("ساعتين") == true)
        video.isLive = true
        #expect(video.publicationLabel(now: now) == nil)
    }
}

extension VideoThemeTests {
    @Test func ageSurvivesMissingOrCombinedViewCount() {
        let card = VideoAPI.parseVideoRenderer(J(["videoId": "a", "videoInfo": ["simpleText": "١٠ مشاهدات • قبل ساعة"]]))
        #expect(card?.published == "قبل ساعة")
        #expect(card?.views == "١٠ مشاهدات")
        let single = VideoAPI.parseVideoRenderer(J(["videoId": "b", "metadataText": ["simpleText": "2 hours ago"]]))
        #expect(single?.published == "2 hours ago")
        #expect(single?.views == nil)
    }
}
