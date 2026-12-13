import Foundation
import Testing
@testable import Koda

@Suite struct HomeShelfMergeTests {
    private func shelf(_ title: String, _ ids: [String]) -> MusicShelf {
        MusicShelf(title: title, items: ids.map { MusicCard(kind: .song, id: $0, title: $0, subtitle: "") })
    }

    @Test func aPageIsAppendedAfterTheShelvesAlreadyThere() {
        let existing = [shelf("A", ["1"]), shelf("B", ["2"])]
        let merged = MusicShelf.appending([shelf("C", ["3"]), shelf("D", ["4"])], to: existing)
        #expect(merged.map(\.title) == ["A", "B", "C", "D"])
        // The shelves on screen are untouched, in place.
        #expect(Array(merged.prefix(2)) == existing)
    }

    @Test func shelvesAlreadyShownAreNotAddedAgain() {
        let existing = [shelf("A", ["1"]), shelf("B", ["2"])]
        // Same title with other songs, and the very same shelf.
        let merged = MusicShelf.appending([shelf("A", ["9"]), shelf("B", ["2"]), shelf("C", ["3"])], to: existing)
        #expect(merged.map(\.title) == ["A", "B", "C"])
    }

    @Test func repeatsWithinOnePageAreDropped() {
        let merged = MusicShelf.appending([shelf("A", ["1"]), shelf("A", ["1"]), shelf("B", ["2"]), shelf("B", ["5"])], to: [])
        #expect(merged.map(\.title) == ["A", "B"])
        #expect(Set(merged.map(\.id)).count == merged.count)
    }

    @Test func aPageWithNothingNewLeavesTheListAsItWas() {
        let existing = [shelf("A", ["1"])]
        #expect(MusicShelf.appending([shelf("A", ["1"])], to: existing) == existing)
        #expect(MusicShelf.appending([], to: existing) == existing)
    }

    @Test func homeStopsPagingWhenAPageAddsNothingRepeatsItsTokenOrHomeIsFull() {
        #expect(MusicShelf.nextHomeContinuation("b", after: "a", added: 3, total: 10) == "b")
        #expect(MusicShelf.nextHomeContinuation(nil, after: "a", added: 3, total: 10) == nil)
        #expect(MusicShelf.nextHomeContinuation("b", after: "a", added: 0, total: 10) == nil)
        #expect(MusicShelf.nextHomeContinuation("a", after: "a", added: 3, total: 10) == nil)
        #expect(MusicShelf.nextHomeContinuation("b", after: "a", added: 3, total: MusicShelf.homeLimit) == nil)
    }
}
