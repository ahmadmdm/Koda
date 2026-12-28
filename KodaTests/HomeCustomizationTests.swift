import Foundation
import Testing
@testable import Koda

/// Home section customization: defaults, persistence, unknown or newly added entries, and the
/// rule that Video Home always keeps one topic.
@Suite struct HomeCustomizationTests {
    private func defaults() -> (UserDefaults, String) {
        let name = "HomeCustomizationTests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @MainActor @Test func startsWithEverythingVisibleInTheScreensOwnOrder() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let custom = HomeCustomization(defaults: store)
        #expect(custom.musicOrder == MusicHomeSection.allCases)
        #expect(custom.visibleMusicSections == MusicHomeSection.allCases)
        #expect(custom.isMusicDefault)
        #expect(custom.topicOrder == VideoTopic.all.map(\.key))
        #expect(custom.visibleTopics.map(\.key) == VideoTopic.all.map(\.key))
        #expect(custom.isTopicsDefault)
    }

    @MainActor @Test func hidingAndReorderingMusicSectionsPersists() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let custom = HomeCustomization(defaults: store)
        custom.setMusicHidden(.spin, true)
        custom.setMusicHidden(.speedDial, true)
        let first = custom.musicOrder[0]
        custom.moveMusic(from: IndexSet(integer: 0), to: 3)
        #expect(custom.musicOrder[2] == first)
        #expect(custom.visibleMusicSections == custom.musicOrder.filter { $0 != .spin && $0 != .speedDial })

        let reloaded = HomeCustomization(defaults: store)
        #expect(reloaded.musicOrder == custom.musicOrder)
        #expect(reloaded.hiddenMusic == [.spin, .speedDial])
        #expect(!reloaded.isMusicDefault)
        reloaded.setMusicHidden(.spin, false)
        #expect(reloaded.visibleMusicSections.contains(.spin))
        reloaded.resetMusic()
        #expect(reloaded.isMusicDefault)
        #expect(HomeCustomization(defaults: store).isMusicDefault)
    }

    @MainActor @Test func storedOrderMissingNewSectionsAppendsThemOnce() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        // An older install that only knew one section, with a raw value that is no longer a section.
        store.set(["spin", "gone", "spin"], forKey: "homeMusicSectionOrder")
        store.set(["spin", "gone"], forKey: "homeMusicSectionHidden")
        let custom = HomeCustomization(defaults: store)
        #expect(custom.musicOrder.first == .spin)
        #expect(Set(custom.musicOrder) == Set(MusicHomeSection.allCases))
        #expect(custom.musicOrder.count == MusicHomeSection.allCases.count)
        #expect(custom.hiddenMusic == [.spin])
    }

    @MainActor @Test func topicOrderPersistsAndUnknownKeysAreDropped() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        store.set(["Hype", "gone", "Hype"], forKey: "homeVideoTopicOrder")
        let custom = HomeCustomization(defaults: store)
        #expect(custom.topicOrder.first == "Hype")
        #expect(Set(custom.topicOrder) == Set(VideoTopic.all.map(\.key)))
        #expect(custom.topicOrder.count == VideoTopic.all.count)
        #expect(!custom.isTopicsDefault)
    }

    @MainActor @Test func theLastVisibleTopicCannotBeHiddenAndTheListIsNeverEmpty() {
        let (store, name) = defaults()
        defer { store.removePersistentDomain(forName: name) }
        let custom = HomeCustomization(defaults: store)
        for topic in VideoTopic.all.dropLast() { custom.setTopicHidden(topic.key, true) }
        let last = VideoTopic.all.last!
        #expect(custom.visibleTopics.map(\.key) == [last.key])
        #expect(!custom.canHideTopic(last.key))
        custom.setTopicHidden(last.key, true)
        #expect(custom.visibleTopics.map(\.key) == [last.key])

        // Even a damaged store hiding every topic falls back to the first one.
        store.set(VideoTopic.all.map(\.key), forKey: "homeVideoTopicsHidden")
        let damaged = HomeCustomization(defaults: store)
        #expect(damaged.visibleTopics.map(\.key) == [VideoTopic.all[0].key])

        custom.resetTopics()
        #expect(custom.isTopicsDefault)
        #expect(custom.visibleTopics.count == VideoTopic.all.count)
    }
}
