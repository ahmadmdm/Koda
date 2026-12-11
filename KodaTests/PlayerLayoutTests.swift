import Foundation
import Testing
@testable import Koda

@Suite struct PlayerLayoutCodecTests {
    private func sample() -> PlayerLayout {
        var cover = LayoutBlock(kind: .cover, x: 0.1, y: 0.1, width: 0.8, height: 0.4)
        cover.shape = .cookie
        cover.motion = true
        cover.skin = .dial
        var like = LayoutBlock(kind: .button, x: 0.8, y: 0.6, width: 0.12, height: 0.06, action: .like)
        like.look = .outlined
        like.color = .tertiary
        var title = LayoutBlock(kind: .title, x: 0.05, y: 0.55, width: 0.7, height: 0.1)
        title.align = .center
        title.textSize = .huge
        title.showDetail = false
        return PlayerLayout(name: "Mine", background: .animated, blocks: [cover, like, title])
    }

    @Test func roundTripsEveryField() throws {
        let layout = sample()
        let data = PlayerLayoutCodec.encodeAll([layout])
        let decoded = PlayerLayoutCodec.decodeAll(data)
        #expect(decoded == [layout])
        #expect(PlayerLayoutCodec.decodeOne(PlayerLayoutCodec.encodeOne(layout)) == layout)
    }

    @Test func keysAreUpstreamsFrozenNames() throws {
        let json = PlayerLayoutCodec.encodeOne(sample())
        for key in ["\"v\":1", "\"bg\":\"animated\"", "\"kind\":\"cover\"", "\"w\":", "\"h\":", "\"shape\":\"cookie\"", "\"size\":\"huge\"", "\"detail\":false", "\"swipe\":true", "\"skin\":\"dial\""] {
            #expect(json.contains(key), "missing \(key)")
        }
    }

    @Test func readingIsForgiving() {
        let json = """
        [{"id":"a","name":"A","bg":"nonsense","blocks":[
            {"kind":"hologram","x":0.1},
            {"id":"b","kind":"button","x":1.5,"y":-2,"w":0.2,"h":0.1,"action":"teleport","look":"sparkly"},
            {"kind":"title"}
        ]},
        {"name":"no id"},
        "garbage"]
        """
        let layouts = PlayerLayoutCodec.decodeAll(Data(json.utf8))
        #expect(layouts.count == 1)
        let l = layouts[0]
        #expect(l.background == .ambient)
        // The unknown kind is dropped, the rest kept.
        #expect(l.blocks.map(\.kind) == [.button, .title])
        let button = l.blocks[0]
        #expect(button.action == .playPause) // the button's default
        #expect(button.look == .tonal)
        // Pulled back inside the screen.
        #expect(button.x == 0.8)
        #expect(button.y == 0)
        // A block with no id gets one.
        #expect(!l.blocks[1].id.isEmpty)
        #expect(PlayerLayoutCodec.decodeAll(Data("not json".utf8)).isEmpty)
        #expect(PlayerLayoutCodec.decodeOne("") == nil)
    }

    @Test @MainActor func storePersistsAndFallsBack() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "layouts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PlayerLayoutStore(directory: dir)
        #expect(store.active == nil)
        let a = PlayerLayoutPresets.build(.classic, name: "A")
        let b = PlayerLayoutPresets.build(.hero, name: "B")
        store.save(a)
        store.save(b)
        store.setActive(b.id)
        var renamed = a
        renamed.name = "A2"
        store.save(renamed)

        let reopened = PlayerLayoutStore(directory: dir)
        #expect(reopened.layouts.map(\.name) == ["A2", "B"])
        #expect(reopened.active?.id == b.id)
        reopened.delete(b.id)
        #expect(reopened.active?.id == a.id)
        let copy = reopened.duplicate(a.id, name: "copy")
        #expect(copy != nil && copy?.id != a.id)
        #expect(Set(copy!.blocks.map(\.id)).isDisjoint(with: Set(a.blocks.map(\.id))))
    }
}

@Suite struct LayoutSnappingTests {
    private let area = (w: 400.0, h: 800.0)

    @Test func snapsToTheCentreLine() {
        // A 100-wide block whose centre is 3 points right of the middle.
        let r = SnapRect(left: 153, top: 333, right: 253, bottom: 383)
        let result = LayoutSnapping.move(r, others: [], areaWidth: area.w, areaHeight: area.h, threshold: 8)
        #expect(result.rect.centerX == 200)
        #expect(result.guidesX.contains(200))
    }

    @Test func snapsToAnotherBlocksEdge() {
        let other = SnapRect(left: 37, top: 500, right: 137, bottom: 560)
        let r = SnapRect(left: 41, top: 611, right: 81, bottom: 651)
        let result = LayoutSnapping.move(r, others: [other], areaWidth: area.w, areaHeight: area.h, threshold: 8)
        #expect(result.rect.left == 37)
        #expect(result.guidesX.contains(37))
    }

    @Test func snapsToTheGrid() {
        // Grid rows are 800 / 16 = 50 apart; a top at 147 is pulled to 150.
        let r = SnapRect(left: 13, top: 147, right: 33, bottom: 167)
        let result = LayoutSnapping.move(r, others: [], areaWidth: area.w, areaHeight: area.h, threshold: 8)
        #expect(result.rect.top == 150)
        #expect(result.guidesY.contains(150))
    }

    @Test func leavesAlonePastTheThreshold() {
        let r = SnapRect(left: 17, top: 117, right: 39, bottom: 139)
        let result = LayoutSnapping.move(r, others: [], areaWidth: area.w, areaHeight: area.h, threshold: 2)
        #expect(result.rect == r)
        #expect(result.guidesX.isEmpty && result.guidesY.isEmpty)
    }

    @Test func staysInsideTheArea() {
        let r = SnapRect(left: -60, top: 780, right: 40, bottom: 840)
        let result = LayoutSnapping.move(r, others: [], areaWidth: area.w, areaHeight: area.h, threshold: 1)
        #expect(result.rect.left == 0)
        #expect(result.rect.bottom == 800)
    }

    @Test func resizeMovesOnlyItsEdgesAndKeepsAMinimum() {
        let r = SnapRect(left: 100, top: 100, right: 197, bottom: 200)
        let result = LayoutSnapping.resize(r, edges: SnapEdges(right: true), others: [], areaWidth: area.w, areaHeight: area.h, threshold: 8, minSize: 20)
        #expect(result.rect.right == 200)
        #expect(result.rect.left == 100 && result.rect.top == 100 && result.rect.bottom == 200)
        let tiny = SnapRect(left: 100, top: 100, right: 90, bottom: 200)
        let clamped = LayoutSnapping.resize(tiny, edges: SnapEdges(right: true), others: [], areaWidth: area.w, areaHeight: area.h, threshold: 0, minSize: 20)
        #expect(clamped.rect.left == 100 && clamped.rect.right == 120)
    }

    @Test func geometryBleedsCoversToTheEdge() {
        let cover = LayoutBlock(kind: .cover, x: 0, y: 0, width: 1, height: 0.5)
        let r = LayoutGeometry.bounds(cover, width: 400, height: 900, insets: AreaInsets(top: 60, bottom: 40))
        #expect(r.top == 0 && r.left == 0 && r.right == 400)
        let button = LayoutBlock(kind: .button, x: 0, y: 0, width: 0.1, height: 0.05)
        #expect(LayoutGeometry.bounds(button, width: 400, height: 900, insets: AreaInsets(top: 60, bottom: 40)).top == 60)
    }
}

@Suite struct LayoutPresetTests {
    @Test(arguments: LayoutPreset.allCases)
    func everyPresetIsAPlayableLayoutInsideTheScreen(preset: LayoutPreset) {
        for mirrored in [false, true] {
            let layout = PlayerLayoutPresets.build(preset, name: preset.rawValue, aspect: 393.0 / 759.0, mirrored: mirrored)
            #expect(!layout.blocks.isEmpty)
            #expect(layout.canPlayPause, "\(preset) cannot play or pause")
            #expect(Set(layout.blocks.map(\.id)).count == layout.blocks.count)
            for b in layout.blocks {
                #expect(b.x >= 0 && b.y >= 0 && b.right <= 1.0001 && b.bottom <= 1.0001, "\(preset) \(b.kind) is off the screen")
            }
            #expect(layout.background == PlayerLayoutPresets.background(for: preset))
            // A layout started from a player wears that player's pieces.
            if let style = preset.styleRaw {
                #expect(layout.blocks.allSatisfy { $0.skin.rawValue == style })
                #expect(PlayerLayoutPresets.forStyle(style) == preset)
            }
            // A round-trip through JSON changes nothing.
            #expect(PlayerLayoutCodec.decodeOne(PlayerLayoutCodec.encodeOne(layout)) == layout)
        }
    }

    @Test func everyBuiltInStyleHasAPreset() {
        for raw in ["classic", "hero", "editorial", "canvas", "bento", "dial", "gesture", "sticker", "morph"] {
            #expect(PlayerLayoutPresets.forStyle(raw).styleRaw == raw)
        }
        #expect(PlayerLayoutPresets.forStyle("custom") == .classic)
    }

    @Test func mirroringKeepsPreviousLeftOfNext() {
        let layout = PlayerLayoutPresets.build(.hero, name: "h", mirrored: true)
        let collapse = layout.blocks.first { $0.action == .collapse && $0.kind == .button }!
        #expect(collapse.x > 0.5) // the close button moves to the right, as the header does in Arabic
    }

    @Test func coversStaySquareOnATallerPhone() {
        let aspect = 393.0 / 759.0
        let layout = PlayerLayoutPresets.build(.classic, name: "c", aspect: aspect)
        let cover = layout.blocks.first { $0.kind == .cover }!
        let wPoints = cover.width * 393, hPoints = cover.height * 759
        #expect(abs(wPoints - hPoints) < 1)
    }
}

@Suite struct LayoutEditingTests {
    @Test func historyUndoesAndRedoesWholeSteps() {
        var history = LayoutHistory(limit: 2)
        let a = PlayerLayout(name: "a"), b = PlayerLayout(name: "b"), c = PlayerLayout(name: "c"), d = PlayerLayout(name: "d")
        history.record(a); history.record(b); history.record(c)
        #expect(history.undo(d)?.name == "c")
        #expect(history.undo(c)?.name == "b")
        #expect(history.undo(b) == nil) // only two kept
        #expect(history.redo(b)?.name == "c")
    }

    @Test func duplicateAndRestack() {
        let x = LayoutBlock(kind: .title, x: 0.9, y: 0.9, width: 0.1, height: 0.1)
        let y = LayoutBlock(kind: .cover, x: 0, y: 0, width: 0.5, height: 0.3)
        let layout = PlayerLayout(name: "l", blocks: [x, y])
        let (dup, twin) = layout.duplicating(x.id)!
        #expect(dup.blocks.count == 3 && dup.blocks[1].id == twin)
        #expect(dup.blocks[1].right <= 1 && dup.blocks[1].bottom <= 1)
        #expect(layout.toFront(x.id).blocks.last?.id == x.id)
        #expect(layout.toBack(y.id).blocks.first?.id == y.id)
        #expect(layout.minus(x.id).blocks.map(\.id) == [y.id])
    }

    @Test func swappingAPartKeepsTheRestAndOverlapsNothing() {
        let aspect = 393.0 / 759.0
        let classic = PlayerLayoutPresets.build(.classic, name: "c", aspect: aspect)
        for preset in LayoutPreset.players {
            let source = PlayerLayoutPresets.build(preset, name: "s", aspect: aspect).blocks
            for part in LayoutPart.allCases {
                guard let swapped = LayoutParts.withPart(from: source, part: part, in: classic, aspect: aspect) else { continue }
                let before = LayoutParts.parts(of: classic.blocks)
                let after = LayoutParts.parts(of: swapped.blocks)
                // The other parts are untouched.
                for other in LayoutPart.allCases where other != part && other != .extras {
                    #expect(after[other]?.map(\.id) == before[other]?.map(\.id), "\(preset) \(part) moved \(other)")
                }
                // The new part is the source's skin and stays inside the screen.
                let placed = swapped.blocks.filter { !Set(classic.blocks.map(\.id)).contains($0.id) }
                #expect(!placed.isEmpty)
                #expect(placed.allSatisfy { $0.skin.rawValue == preset.rawValue })
                #expect(placed.allSatisfy { $0.x >= 0 && $0.right <= 1.0001 && $0.y >= 0 && $0.bottom <= 1.0001 })
            }
        }
    }

    @Test func aLooseButtonJoinsTheRowItSitsIn() {
        let hero = PlayerLayoutPresets.build(.hero, name: "h")
        let parts = LayoutParts.parts(of: hero.blocks)
        #expect(parts[.info]?.contains { $0.action == .like } == true)
        #expect(parts[.topBar]?.contains { $0.action == .options } == true)
    }
}
