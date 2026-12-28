import Foundation
import Observation
import SwiftUI

/// The Music Home blocks a viewer can hide or reorder. Raw values are stored in UserDefaults, so
/// renaming a title never loses a saved order.
nonisolated enum MusicHomeSection: String, CaseIterable, Identifiable, Codable, Sendable {
    case speedDial, spin, quickPicks, becauseYouLike, listenAgain

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .speedDial: "Speed dial"
        case .spin: "Spin"
        case .quickPicks: "Quick picks"
        case .becauseYouLike: "Because you like"
        case .listenAgain: "Listen again"
        }
    }
}

/// Hides and reorders the Home sections per mode, stored in UserDefaults and shared by the Home
/// screens, Classic's topic strip and Settings. Defaults are everything visible in each screen's
/// own order; a stored order missing a newly added section appends it, so an update never hides
/// new content.
@MainActor
@Observable
final class HomeCustomization {
    static let shared = HomeCustomization()

    @ObservationIgnored private let defaults: UserDefaults

    private enum Key {
        static let musicOrder = "homeMusicSectionOrder"
        static let musicHidden = "homeMusicSectionHidden"
        static let topicOrder = "homeVideoTopicOrder"
        static let topicsHidden = "homeVideoTopicsHidden"
    }

    private(set) var musicOrder: [MusicHomeSection]
    private(set) var hiddenMusic: Set<MusicHomeSection>
    private(set) var topicOrder: [String]
    private(set) var hiddenTopics: Set<String>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let storedSections = (defaults.array(forKey: Key.musicOrder) as? [String] ?? [])
            .compactMap(MusicHomeSection.init(rawValue:))
        var sections: [MusicHomeSection] = []
        for section in storedSections where !sections.contains(section) { sections.append(section) }
        for section in MusicHomeSection.allCases where !sections.contains(section) { sections.append(section) }
        musicOrder = sections
        hiddenMusic = Set((defaults.array(forKey: Key.musicHidden) as? [String] ?? [])
            .compactMap(MusicHomeSection.init(rawValue:)))

        let keys = VideoTopic.all.map(\.key)
        let storedTopics = (defaults.array(forKey: Key.topicOrder) as? [String] ?? []).filter(keys.contains)
        var topics: [String] = []
        for key in storedTopics where !topics.contains(key) { topics.append(key) }
        for key in keys where !topics.contains(key) { topics.append(key) }
        topicOrder = topics
        hiddenTopics = Set(defaults.array(forKey: Key.topicsHidden) as? [String] ?? []).intersection(keys)
    }

    // MARK: Music Home

    /// Music Home blocks in the viewer's order, hidden ones left out. Hiding every section is
    /// allowed: the fixed top of the page (categories, cards, YouTube's shelves) stays.
    var visibleMusicSections: [MusicHomeSection] {
        musicOrder.filter { !hiddenMusic.contains($0) }
    }

    func setMusicHidden(_ section: MusicHomeSection, _ hidden: Bool) {
        if hidden { hiddenMusic.insert(section) } else { hiddenMusic.remove(section) }
        defaults.set(hiddenMusic.map(\.rawValue), forKey: Key.musicHidden)
    }

    func moveMusic(from source: IndexSet, to destination: Int) {
        musicOrder.move(fromOffsets: source, toOffset: destination)
        defaults.set(musicOrder.map(\.rawValue), forKey: Key.musicOrder)
    }

    var isMusicDefault: Bool {
        musicOrder == MusicHomeSection.allCases && hiddenMusic.isEmpty
    }

    func resetMusic() {
        musicOrder = MusicHomeSection.allCases
        hiddenMusic = []
        defaults.removeObject(forKey: Key.musicOrder)
        defaults.removeObject(forKey: Key.musicHidden)
    }

    // MARK: Video Home

    /// Video topics in the viewer's order, hidden ones left out. Never empty: the page has to keep
    /// at least one topic to show, and the last visible one cannot be switched off.
    var visibleTopics: [VideoTopic] {
        let byKey = Dictionary(uniqueKeysWithValues: VideoTopic.all.map { ($0.key, $0) })
        let visible = topicOrder.filter { !hiddenTopics.contains($0) }.compactMap { byKey[$0] }
        return visible.isEmpty ? Array(VideoTopic.all.prefix(1)) : visible
    }

    /// Whether hiding `key` would leave Video Home with no topic at all.
    func canHideTopic(_ key: String) -> Bool {
        !hiddenTopics.contains(key) ? visibleTopics.contains(where: { $0.key != key }) : true
    }

    func setTopicHidden(_ key: String, _ hidden: Bool) {
        if hidden {
            guard canHideTopic(key) else { return }
            hiddenTopics.insert(key)
        } else {
            hiddenTopics.remove(key)
        }
        defaults.set(Array(hiddenTopics), forKey: Key.topicsHidden)
    }

    func moveTopics(from source: IndexSet, to destination: Int) {
        topicOrder.move(fromOffsets: source, toOffset: destination)
        defaults.set(topicOrder, forKey: Key.topicOrder)
    }

    var isTopicsDefault: Bool {
        topicOrder == VideoTopic.all.map(\.key) && hiddenTopics.isEmpty
    }

    func resetTopics() {
        topicOrder = VideoTopic.all.map(\.key)
        hiddenTopics = []
        defaults.removeObject(forKey: Key.topicOrder)
        defaults.removeObject(forKey: Key.topicsHidden)
    }
}
