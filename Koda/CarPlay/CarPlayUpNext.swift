import Foundation

/// The shape of CarPlay's Up Next screen, worked out from counts alone so it can be tested without
/// a car: the next few songs as large cards, the song playing, then the rest of the queue as rows,
/// a page at a time, all within the car's item and section limits.
///
/// Offsets are positions in `MusicPlayer.upNext` (0 is the song that plays next).
nonisolated enum CarPlayUpNextLayout {
    enum Slot: Equatable {
        /// One row of large artwork cards for these songs.
        case cards(Range<Int>)
        /// The song playing.
        case nowPlaying
        /// One song row.
        case song(Int)
        /// Back to the previous page of rows.
        case previous
        /// On to the next page; `remaining` songs follow the rows shown.
        case more(remaining: Int)
        /// Nothing follows the song playing: offers a radio.
        case empty
    }

    enum Header: Equatable { case none, nowPlaying, later }

    struct Section: Equatable {
        var header: Header
        var slots: [Slot]
    }

    struct Plan: Equatable {
        var sections: [Section]
        /// The page shown, after clamping (the queue may have shrunk since the page was picked).
        var page: Int
        var itemCount: Int { sections.reduce(0) { $0 + $1.slots.count } }
        /// Every song offset shown, cards first, in order.
        var offsets: [Int] {
            sections.flatMap(\.slots).flatMap { slot -> [Int] in
                switch slot {
                case .cards(let range): Array(range)
                case .song(let offset): [offset]
                default: []
                }
            }
        }
    }

    /// - Parameters:
    ///   - hasCurrent: whether a song is playing (or paused).
    ///   - upNextCount: how many songs follow it.
    ///   - page: the page of rows asked for; 0 is the first.
    ///   - maxItems, maxSections: `CPListTemplate.maximumItemCount` and `maximumSectionCount`.
    ///   - cardLimit: how many songs the card row shows at most.
    static func plan(hasCurrent: Bool, upNextCount: Int, page: Int = 0,
                     maxItems: Int, maxSections: Int, cardLimit: Int = 6) -> Plan {
        let count = max(0, upNextCount)
        let maxItems = max(1, maxItems)
        var sections: [Section] = []

        guard count > 0 else {
            if hasCurrent { sections.append(Section(header: .nowPlaying, slots: [.nowPlaying])) }
            sections.append(Section(header: .none, slots: [.empty]))
            return Plan(sections: fit(sections, maxItems: maxItems, maxSections: maxSections), page: 0)
        }

        let cards = min(count, max(0, cardLimit))
        let fixed = (cards > 0 ? 1 : 0) + (hasCurrent ? 1 : 0)
        /// Rows a page can hold, including its Previous and More rows.
        func capacity(_ p: Int) -> Int { maxItems - fixed - (p > 0 ? 1 : 0) }

        // Walk the pages up to the one asked for; stop early where the queue ends.
        var start = cards
        var shown = 0
        while shown < page {
            let cap = capacity(shown)
            // A page needs room for at least one song beside its More row to lead anywhere.
            guard cap >= 2, count - start > cap else { break }
            start += cap - 1
            shown += 1
        }

        var rows: [Slot] = []
        if shown > 0 { rows.append(.previous) }
        let remaining = count - start
        let cap = max(0, capacity(shown))
        if remaining <= cap || cap < 2 {
            rows += (start..<(start + min(remaining, cap))).map(Slot.song)
        } else {
            rows += (start..<(start + cap - 1)).map(Slot.song)
            rows.append(.more(remaining: remaining - (cap - 1)))
        }

        if cards > 0 { sections.append(Section(header: .none, slots: [.cards(0..<cards)])) }
        if hasCurrent { sections.append(Section(header: .nowPlaying, slots: [.nowPlaying])) }
        if !rows.isEmpty { sections.append(Section(header: .later, slots: rows)) }
        return Plan(sections: fit(sections, maxItems: maxItems, maxSections: maxSections), page: shown)
    }

    /// Within the car's limits: sections past the last allowed join it, and items past the budget
    /// are dropped (a More row is kept in place of the last song when it fits).
    private static func fit(_ sections: [Section], maxItems: Int, maxSections: Int) -> [Section] {
        let maxSections = max(1, maxSections)
        var merged = Array(sections.prefix(maxSections))
        for extra in sections.dropFirst(maxSections) { merged[merged.count - 1].slots += extra.slots }
        var budget = maxItems
        var out: [Section] = []
        for var section in merged {
            guard budget > 0 else { break }
            section.slots = Array(section.slots.prefix(budget))
            budget -= section.slots.count
            if !section.slots.isEmpty { out.append(section) }
        }
        return out
    }

    /// Where in `upNextIds` the tapped song is: the row's own offset while that slot still holds the
    /// song (a song queued twice plays the copy that was tapped), else the song's first place now.
    static func offset(of id: String, hint: Int?, in upNextIds: [String]) -> Int? {
        if let hint, upNextIds.indices.contains(hint), upNextIds[hint] == id { return hint }
        return upNextIds.firstIndex(of: id)
    }

    /// What decides the screen's contents: it is rebuilt only when this changes.
    static func signature(currentId: String?, playing: Bool, upNextIds: [String], page: Int, visible: Int) -> String {
        "\(currentId ?? "")|\(playing)|\(page)|\(upNextIds.count)|" + upNextIds.prefix(visible).joined(separator: ",")
    }
}
