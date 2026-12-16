import Foundation
import Testing
@testable import Koda

@Suite struct CarPlayUpNextTests {
    typealias Layout = CarPlayUpNextLayout

    @Test func cardsThenNowPlayingThenRows() {
        let plan = Layout.plan(hasCurrent: true, upNextCount: 10, maxItems: 24, maxSections: 10, cardLimit: 6)
        #expect(plan.sections.map(\.header) == [.none, .nowPlaying, .later])
        #expect(plan.sections[0].slots == [.cards(0..<6)])
        #expect(plan.sections[1].slots == [.nowPlaying])
        #expect(plan.sections[2].slots == [.song(6), .song(7), .song(8), .song(9)])
        // Every song once, in queue order.
        #expect(plan.offsets == Array(0..<10))
    }

    @Test func nowPlayingIsMarkedOnceAndOnlyWithASong() {
        let playing = Layout.plan(hasCurrent: true, upNextCount: 3, maxItems: 12, maxSections: 5)
        #expect(playing.sections.flatMap(\.slots).filter { $0 == .nowPlaying }.count == 1)
        let idle = Layout.plan(hasCurrent: false, upNextCount: 3, maxItems: 12, maxSections: 5)
        #expect(!idle.sections.flatMap(\.slots).contains(.nowPlaying))
    }

    @Test func fewSongsAreAllCards() {
        let plan = Layout.plan(hasCurrent: true, upNextCount: 4, maxItems: 12, maxSections: 5, cardLimit: 6)
        #expect(plan.sections.map(\.header) == [.none, .nowPlaying])
        #expect(plan.sections[0].slots == [.cards(0..<4)])
    }

    @Test func emptyQueueOffersARadio() {
        let plan = Layout.plan(hasCurrent: true, upNextCount: 0, maxItems: 12, maxSections: 5)
        #expect(plan.sections.flatMap(\.slots) == [.nowPlaying, .empty])
        let nothing = Layout.plan(hasCurrent: false, upNextCount: 0, maxItems: 12, maxSections: 5)
        #expect(nothing.sections.flatMap(\.slots) == [.empty])
    }

    @Test func longQueueStaysWithinTheItemLimitWithAMoreRow() {
        let plan = Layout.plan(hasCurrent: true, upNextCount: 200, maxItems: 12, maxSections: 5, cardLimit: 6)
        #expect(plan.itemCount == 12)
        let rows = plan.sections.last!.slots
        // 12 items: the card row, Now playing, 9 songs and More.
        #expect(rows.count == 10)
        #expect(rows.first == .song(6))
        #expect(rows.last == .more(remaining: 200 - 6 - 9))
    }

    @Test func pagesWalkTheQueueWithoutGapsOrRepeats() {
        let count = 40
        var seen: [Int] = []
        var page = 0
        while true {
            let plan = Layout.plan(hasCurrent: true, upNextCount: count, page: page, maxItems: 12, maxSections: 5, cardLimit: 6)
            #expect(plan.itemCount <= 12)
            #expect(plan.page == page)
            let rows = plan.sections.last!.slots
            #expect((rows.first == .previous) == (page > 0))
            seen += rows.compactMap { if case .song(let o) = $0 { o } else { nil } }
            guard case .more = rows.last else { break }
            page += 1
        }
        #expect(seen == Array(6..<count))
        #expect(page > 0)
    }

    @Test func aPageBeyondTheQueueIsClamped() {
        // The queue shrank (songs played) while a later page was open.
        let plan = Layout.plan(hasCurrent: true, upNextCount: 8, page: 5, maxItems: 12, maxSections: 5, cardLimit: 6)
        #expect(plan.page == 0)
        #expect(plan.offsets == Array(0..<8))
    }

    @Test func sectionLimitMergesTheTail() {
        let plan = Layout.plan(hasCurrent: true, upNextCount: 10, maxItems: 24, maxSections: 2, cardLimit: 6)
        #expect(plan.sections.count == 2)
        #expect(plan.sections[1].slots.first == .nowPlaying)
        #expect(plan.offsets == Array(0..<10))
    }

    @Test func tinyLimitsNeverOverflow() {
        for items in 1...4 {
            for sections in 1...3 {
                let plan = Layout.plan(hasCurrent: true, upNextCount: 50, page: 3, maxItems: items, maxSections: sections)
                #expect(plan.itemCount <= items)
                #expect(plan.sections.count <= sections)
            }
        }
    }

    @Test func noCardsWhenTheCarAllowsNone() {
        let plan = Layout.plan(hasCurrent: true, upNextCount: 3, maxItems: 12, maxSections: 5, cardLimit: 0)
        #expect(plan.sections.flatMap(\.slots) == [.nowPlaying, .song(0), .song(1), .song(2)])
    }

    @Test func signatureChangesOnlyWithWhatIsShown() {
        let ids = (0..<30).map { "s\($0)" }
        let a = Layout.signature(currentId: "c", playing: true, upNextIds: ids, page: 0, visible: 16)
        var later = ids; later[25] = "radio"
        #expect(a == Layout.signature(currentId: "c", playing: true, upNextIds: later, page: 0, visible: 16))
        var shown = ids; shown[3] = "other"
        #expect(a != Layout.signature(currentId: "c", playing: true, upNextIds: shown, page: 0, visible: 16))
        #expect(a != Layout.signature(currentId: "d", playing: true, upNextIds: ids, page: 0, visible: 16))
        #expect(a != Layout.signature(currentId: "c", playing: true, upNextIds: ids + ["new"], page: 0, visible: 16))
        #expect(a != Layout.signature(currentId: "c", playing: true, upNextIds: ids, page: 1, visible: 16))
    }

    @Test func summaryAndColours() {
        let songs = [Song(id: "a", title: "A", artist: "X", duration: 200), Song(id: "b", title: "B", artist: "Y")]
        #expect(Layout.summary([]) == nil)
        #expect(Layout.summary(songs)?.hasSuffix(LocaleDigits.localize("3:20")) == true)
        #expect(Layout.hueBucket(for: "abc") == Layout.hueBucket(for: "abc"))
        #expect((0..<Layout.bucketCount).contains(Layout.hueBucket(for: "zzzzzzzzzzzzzzzzzzzzzzzz")))
    }

    @Test func aTappedRowPlaysItsOwnCopyOfARepeatedSong() {
        let ids = ["a", "b", "a", "c"]
        #expect(Layout.offset(of: "a", hint: 2, in: ids) == 2)
        // The queue moved since the row was built: the song is found again.
        #expect(Layout.offset(of: "a", hint: 3, in: ids) == 0)
        #expect(Layout.offset(of: "c", hint: 9, in: ids) == 3)
        #expect(Layout.offset(of: "b", hint: nil, in: ids) == 1)
        #expect(Layout.offset(of: "z", hint: 0, in: ids) == nil)
    }
}
