import Foundation
import CoreGraphics
import Observation
import os

// The Custom player style: a screen the listener builds from blocks.
//
// A port of upstream Koda's `data/playerlayout/` (November 2026). Positions and sizes are fractions of
// the player's safe area, so a layout made on one phone lands in the same place on another. Blocks draw
// in list order, last on top. Every raw value below is stored and frozen: renaming one resets that
// choice in every saved layout. Pure and nonisolated so the tests can hold all of it.

// MARK: - Model

/// What fills the screen behind the blocks.
nonisolated enum LayoutBackground: String, CaseIterable, Codable, Sendable {
    /// The soft colour field drawn from the cover that the built-in styles use.
    case ambient
    /// The plain system background.
    case solid
    /// The cover's own tone, deep, as Hero's deck.
    case tonal
    /// The cover itself, filling the screen and fading into the background at its foot.
    case cover
    /// One flat tone of the cover's colour, as Editorial's page.
    case container
    /// The grouped background, as Bento's board.
    case board
    /// Two flat tones meeting on a hard edge, as Sticker's board.
    case split
    /// Canvas's field: the cover itself, lightly blurred.
    case canvas
    /// The cover's colours slowly moving.
    case animated
}

/// The kinds of thing a layout can hold.
nonisolated enum LayoutBlockKind: String, CaseIterable, Codable, Sendable {
    case cover
    /// The song's title, with the artist under it.
    case title
    /// The seek bar, with the times under it.
    case scrubber
    /// Previous, play and next as one group.
    case transport
    /// One button, doing whatever it was set to do.
    case button
    case lyrics
    /// The song that plays next; a tap opens the queue.
    case upNext = "up_next"
    /// A plain coloured shape to group other blocks on.
    case panel
    /// "Playing from" and where the song is from.
    case header
    /// The time read out as text.
    case time
    /// The system volume slider (an iPhone addition: the phone has no other volume on screen).
    case volume

    /// Whether this kind runs to the screen's edge when it touches the edge of the safe area. A cover or
    /// a card can sit under the status bar; a button under the home indicator could not be pressed.
    var bleeds: Bool { self == .cover || self == .panel }
}

/// What a button, or a tap on the cover, does.
nonisolated enum LayoutAction: String, CaseIterable, Codable, Sendable {
    case none
    case playPause = "play_pause"
    case previous, next
    case seekBack = "seek_back"
    case seekForward = "seek_forward"
    case like, shuffle, `repeat`, queue, lyrics
    case sleepTimer = "sleep_timer"
    case radio, options, collapse, download
    case airplay, cast, speed
    case style

    /// The actions a button can be given, in the order the picker shows them.
    static let forButtons: [LayoutAction] = [
        .playPause, .previous, .next, .seekBack, .seekForward,
        .like, .download, .shuffle, .repeat, .queue, .lyrics,
        .sleepTimer, .speed, .radio, .airplay, .cast, .options, .collapse, .style,
    ]

    /// What a tap on the cover can do. A double tap on either side stays the ten-second seek.
    static let forCover: [LayoutAction] = [.none, .playPause, .lyrics, .queue]

    /// The ones that drive playback, so a layout can tell the controls from the rest.
    static let transport: Set<LayoutAction> = [.playPause, .previous, .next, .seekBack, .seekForward]
}

/// How a button is filled.
nonisolated enum ButtonLook: String, CaseIterable, Codable, Sendable { case filled, tonal, outlined, plain }

/// Which of the cover's colours a block takes. Never a literal colour.
nonisolated enum LayoutColor: String, CaseIterable, Codable, Sendable { case primary, secondary, tertiary, neutral }

/// The outline of a cover, a button or a panel. The polygon shapes are drawn as squares centred in the
/// block; the rest follow the block's own size.
nonisolated enum BlockShape: String, CaseIterable, Codable, Sendable {
    case square, rounded, round, cookie, clover, flower, arch
    case softBurst = "soft_burst"
    case gem, sunny

    var isPolygon: Bool { ![.square, .rounded, .round].contains(self) }
}

/// Whose look a block wears: Koda's own blocks, or one of the built-in players' pieces, drawn by the
/// same views that player uses.
nonisolated enum LayoutSkin: String, CaseIterable, Codable, Sendable {
    case koda, classic, gesture, editorial, canvas, bento, sticker, morph, dial, hero

    /// The `PlayerStyle` raw value of the player whose pieces these are.
    var styleRaw: String? { self == .koda ? nil : rawValue }
}

nonisolated enum LayoutTextAlign: String, CaseIterable, Codable, Sendable { case start, center, end }

/// How large the title is drawn; it still shrinks to fit its block.
nonisolated enum LayoutTextSize: String, CaseIterable, Codable, Sendable { case small, medium, large, huge }

/// One thing on a custom player, and where it is.
///
/// Flat rather than one type per kind: each kind reads the fields that mean something to it and ignores
/// the rest, the editor offers only those, and a saved layout keeps reading after a field is added
/// because every field has a default.
nonisolated struct LayoutBlock: Hashable, Identifiable, Sendable {
    var id: String
    var kind: LayoutBlockKind
    /// Left edge, as a fraction of the safe area's width.
    var x: Double
    /// Top edge, as a fraction of the safe area's height.
    var y: Double
    var width: Double
    var height: Double
    /// A button's job, or what a tap on the cover does.
    var action: LayoutAction
    var look: ButtonLook = .tonal
    var color: LayoutColor = .primary
    var shape: BlockShape
    var align: LayoutTextAlign = .start
    var textSize: LayoutTextSize = .medium
    /// The artist under a title; the times under a seek bar.
    var showDetail = true
    /// A cover that turns while playing.
    var motion = false
    /// A cover that fades into the background at its foot.
    var fade = false
    /// Swiping the cover sideways changes the song.
    var swipeToSkip = true
    var skin: LayoutSkin = .koda

    /// The smallest a block may be made, as a fraction of either side.
    static let minFraction = 0.04

    init(id: String = UUID().uuidString, kind: LayoutBlockKind, x: Double, y: Double, width: Double, height: Double,
         action: LayoutAction? = nil, shape: BlockShape? = nil) {
        self.id = id
        self.kind = kind
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.action = action ?? Self.defaultAction(kind)
        self.shape = shape ?? Self.defaultShape(kind)
    }

    var right: Double { x + width }
    var bottom: Double { y + height }

    static func defaultAction(_ kind: LayoutBlockKind) -> LayoutAction {
        switch kind {
        case .button, .cover: .playPause
        case .upNext: .queue
        default: .none
        }
    }

    static func defaultShape(_ kind: LayoutBlockKind) -> BlockShape {
        kind == .cover || kind == .panel ? .rounded : .round
    }

    /// Kept inside the safe area and no smaller than `minFraction`.
    func clampedToArea() -> LayoutBlock {
        var b = self
        func finite(_ v: Double, _ fallback: Double) -> Double { v.isFinite ? v : fallback }
        b.width = min(max(finite(width, 0.25), Self.minFraction), 1)
        b.height = min(max(finite(height, 0.1), Self.minFraction), 1)
        b.x = min(max(finite(x, 0), 0), 1 - b.width)
        b.y = min(max(finite(y, 0), 0), 1 - b.height)
        return b
    }
}

/// A player screen someone made themselves: a background and a list of blocks, each placed freely.
nonisolated struct PlayerLayout: Hashable, Identifiable, Sendable {
    var id: String
    var name: String
    var background: LayoutBackground = .ambient
    var blocks: [LayoutBlock] = []

    init(id: String = UUID().uuidString, name: String, background: LayoutBackground = .ambient, blocks: [LayoutBlock] = []) {
        self.id = id
        self.name = name
        self.background = background
        self.blocks = blocks
    }

    /// True when something on this screen plays and pauses.
    var canPlayPause: Bool {
        blocks.contains { $0.kind == .transport || (($0.kind == .button || $0.kind == .cover) && $0.action == .playPause) }
    }
}

// MARK: - JSON

// The key names are stored and frozen, like the raw values they carry, and match upstream's. Reading is
// forgiving on purpose: a block of a kind this build does not know is dropped rather than failing the
// layout, a missing or unknown field takes its default, and a position out of range is pulled back inside
// the screen.

extension LayoutBlock: Codable {
    private enum Key: String, CodingKey {
        case id, kind, x, y, w, h, action, look, color, shape, align, size, detail, motion, fade, swipe, skin
    }

    nonisolated init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        guard let kind = LayoutBlockKind(rawValue: (try? c.decode(String.self, forKey: .kind)) ?? "") else {
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "Unknown block kind")
        }
        func string(_ key: Key) -> String {
            if let v = try? c.decodeIfPresent(String.self, forKey: key) { return v }
            return ""
        }
        func number(_ key: Key, _ fallback: Double) -> Double {
            if let v = try? c.decodeIfPresent(Double.self, forKey: key) { return v }
            return fallback
        }
        func flag(_ key: Key, _ fallback: Bool) -> Bool {
            if let v = try? c.decodeIfPresent(Bool.self, forKey: key) { return v }
            return fallback
        }
        let id = string(.id)
        self.init(id: id.isEmpty ? UUID().uuidString : id, kind: kind,
                  x: number(.x, 0), y: number(.y, 0), width: number(.w, 0.25), height: number(.h, 0.1),
                  action: LayoutAction(rawValue: string(.action)), shape: BlockShape(rawValue: string(.shape)))
        let defaults = LayoutBlock(kind: kind, x: 0, y: 0, width: 0, height: 0)
        look = ButtonLook(rawValue: string(.look)) ?? defaults.look
        color = LayoutColor(rawValue: string(.color)) ?? defaults.color
        align = LayoutTextAlign(rawValue: string(.align)) ?? defaults.align
        textSize = LayoutTextSize(rawValue: string(.size)) ?? defaults.textSize
        showDetail = flag(.detail, defaults.showDetail)
        motion = flag(.motion, defaults.motion)
        fade = flag(.fade, defaults.fade)
        swipeToSkip = flag(.swipe, defaults.swipeToSkip)
        skin = LayoutSkin(rawValue: string(.skin)) ?? .koda
        self = clampedToArea()
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(id, forKey: .id)
        try c.encode(kind.rawValue, forKey: .kind)
        try c.encode(x, forKey: .x)
        try c.encode(y, forKey: .y)
        try c.encode(width, forKey: .w)
        try c.encode(height, forKey: .h)
        try c.encode(action.rawValue, forKey: .action)
        try c.encode(look.rawValue, forKey: .look)
        try c.encode(color.rawValue, forKey: .color)
        try c.encode(shape.rawValue, forKey: .shape)
        try c.encode(align.rawValue, forKey: .align)
        try c.encode(textSize.rawValue, forKey: .size)
        try c.encode(showDetail, forKey: .detail)
        try c.encode(motion, forKey: .motion)
        try c.encode(fade, forKey: .fade)
        try c.encode(swipeToSkip, forKey: .swipe)
        try c.encode(skin.rawValue, forKey: .skin)
    }
}

extension PlayerLayout: Codable {
    /// Bumped only if a field changes meaning; new fields need no bump.
    nonisolated static let version = 1

    private enum Key: String, CodingKey { case v, id, name, bg, blocks }

    nonisolated init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        let id = (try? c.decode(String.self, forKey: .id)) ?? ""
        guard !id.isEmpty else {
            throw DecodingError.dataCorruptedError(forKey: .id, in: c, debugDescription: "A layout needs an id")
        }
        var blocks: [LayoutBlock] = []
        if let list = try? c.decodeIfPresent([LenientBlock].self, forKey: .blocks) {
            for item in list { if let b = item.block { blocks.append(b) } }
        }
        var name = ""
        if let n = try? c.decodeIfPresent(String.self, forKey: .name) { name = n }
        var background = LayoutBackground.ambient
        if let raw = try? c.decodeIfPresent(String.self, forKey: .bg), let bg = LayoutBackground(rawValue: raw) { background = bg }
        self.init(id: id, name: name, background: background, blocks: blocks)
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(Self.version, forKey: .v)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(background.rawValue, forKey: .bg)
        try c.encode(blocks, forKey: .blocks)
    }
}

/// Decodes one block on its own so an unreadable block costs only that block.
nonisolated struct LenientBlock: Decodable {
    var block: LayoutBlock?
    init(from decoder: Decoder) throws { block = try? LayoutBlock(from: decoder) }
}

nonisolated enum PlayerLayoutCodec {
    static func encodeAll(_ layouts: [PlayerLayout]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(layouts)) ?? Data("[]".utf8)
    }

    /// Every layout that can be read; one that cannot is skipped, never thrown.
    static func decodeAll(_ data: Data?) -> [PlayerLayout] {
        guard let data, !data.isEmpty else { return [] }
        guard let decoded = try? JSONDecoder().decode([OptionalLayout].self, from: data) else { return [] }
        var out: [PlayerLayout] = []
        for item in decoded { if let l = item.value { out.append(l) } }
        return out
    }

    /// One layout as a JSON string, to copy and share.
    static func encodeOne(_ layout: PlayerLayout) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(layout)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    static func decodeOne(_ string: String?) -> PlayerLayout? {
        guard let data = string?.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8), !data.isEmpty else { return nil }
        return try? JSONDecoder().decode(PlayerLayout.self, from: data)
    }

    /// A layout pasted from the clipboard, ready to add: see `PlayerLayout.pastedCopy`. Text far
    /// larger than any layout (a whole document copied by mistake) isn't decoded at all.
    static func decodePasted(_ string: String?, newId: () -> String = { UUID().uuidString }) -> PlayerLayout? {
        guard let string, string.utf8.count <= maxPastedBytes else { return nil }
        return decodeOne(string)?.pastedCopy(newId: newId)
    }

    /// A layout of `PlayerLayout.maxBlocks` blocks is about 20 KB of JSON.
    static let maxPastedBytes = 512 * 1024

    private struct OptionalLayout: Decodable {
        var value: PlayerLayout?
        init(from decoder: Decoder) throws { value = try? PlayerLayout(from: decoder) }
    }
}

// MARK: - Geometry

/// A rectangle in the editor's own points, for the snapping maths.
nonisolated struct SnapRect: Hashable, Sendable {
    var left: Double, top: Double, right: Double, bottom: Double
    var width: Double { right - left }
    var height: Double { bottom - top }
    var centerX: Double { (left + right) / 2 }
    var centerY: Double { (top + bottom) / 2 }
    func offset(_ dx: Double, _ dy: Double) -> SnapRect { SnapRect(left: left + dx, top: top + dy, right: right + dx, bottom: bottom + dy) }
    var cgRect: CGRect { CGRect(x: left, y: top, width: width, height: height) }
}

/// The bars around the safe area: status bar on top, home indicator below.
nonisolated struct AreaInsets: Hashable, Sendable {
    var left: Double = 0, top: Double = 0, right: Double = 0, bottom: Double = 0
}

/// Where blocks land on a real screen. A cover or card touching an edge of the safe area runs on to the
/// screen's edge underneath the bar.
nonisolated enum LayoutGeometry {
    /// Within this of an edge counts as touching it.
    static let edge = 0.002

    /// The block's rectangle in the whole screen's points.
    static func bounds(_ block: LayoutBlock, width: Double, height: Double, insets: AreaInsets) -> SnapRect {
        let areaWidth = max(0, width - insets.left - insets.right)
        let areaHeight = max(0, height - insets.top - insets.bottom)
        var r = SnapRect(left: insets.left + block.x * areaWidth, top: insets.top + block.y * areaHeight,
                         right: insets.left + block.right * areaWidth, bottom: insets.top + block.bottom * areaHeight)
        if block.kind.bleeds {
            if block.x <= edge { r.left = 0 }
            if block.y <= edge { r.top = 0 }
            if block.right >= 1 - edge { r.right = width }
            if block.bottom >= 1 - edge { r.bottom = height }
        }
        return r
    }

    /// The block in the safe area's own points, ignoring any bleed: what the editor moves.
    static func areaRect(_ block: LayoutBlock, areaWidth: Double, areaHeight: Double) -> SnapRect {
        SnapRect(left: block.x * areaWidth, top: block.y * areaHeight, right: block.right * areaWidth, bottom: block.bottom * areaHeight)
    }

    /// A rectangle in the safe area's points, written back onto the block as fractions.
    static func withAreaRect(_ block: LayoutBlock, _ rect: SnapRect, areaWidth: Double, areaHeight: Double) -> LayoutBlock {
        guard areaWidth > 0, areaHeight > 0 else { return block }
        var b = block
        b.x = rect.left / areaWidth
        b.y = rect.top / areaHeight
        b.width = rect.width / areaWidth
        b.height = rect.height / areaHeight
        return b.clampedToArea()
    }

    /// Where the playback controls begin, as a fraction of the safe area: lyrics opened from a button
    /// fill the screen above it, so the controls stay where they are and reachable.
    static func controlsTop(_ layout: PlayerLayout) -> Double {
        layout.blocks
            .filter { $0.y >= 0.35 && ($0.kind == .scrubber || $0.kind == .transport || ($0.kind == .button && LayoutAction.transport.contains($0.action))) }
            .map(\.y).min() ?? 1
    }
}

// MARK: - Snapping

nonisolated struct SnapResult: Hashable, Sendable {
    var rect: SnapRect
    /// Vertical guide lines, as x positions.
    var guidesX: [Double]
    /// Horizontal guide lines, as y positions.
    var guidesY: [Double]
}

/// Which edges a resize handle moves.
nonisolated struct SnapEdges: Hashable, Sendable {
    var left = false, top = false, right = false, bottom = false
}

/// Free placement that still lines things up, on a grid and on each other.
///
/// A block being moved is pulled onto the area's edges, its centre lines and the lines of an 8-column /
/// 16-row grid, and onto the edges and centres of the other blocks, whenever one of its own is within
/// `threshold`; resizing pulls only the edges that are moving. Each axis takes the nearest line it can
/// reach, so a block snaps on both at once. Pure and in points, so the pull is the same distance under the
/// finger at any zoom.
nonisolated enum LayoutSnapping {
    static let gridColumns = 8
    static let gridRows = 16

    static func move(_ proposed: SnapRect, others: [SnapRect], areaWidth: Double, areaHeight: Double, threshold: Double) -> SnapResult {
        let lx = linesX(others, areaWidth)
        let ly = linesY(others, areaHeight)
        let dx = nearestShift([proposed.left, proposed.centerX, proposed.right], lx, threshold)
        let dy = nearestShift([proposed.top, proposed.centerY, proposed.bottom], ly, threshold)
        let moved = proposed.offset(dx ?? 0, dy ?? 0)
        // Inside the area, whatever the finger did; clamping can only move it onto an area edge, itself a line.
        let clamped = moved.offset(
            moved.left < 0 ? -moved.left : (moved.right > areaWidth ? areaWidth - moved.right : 0),
            moved.top < 0 ? -moved.top : (moved.bottom > areaHeight ? areaHeight - moved.bottom : 0))
        return SnapResult(rect: clamped,
                          guidesX: touching([clamped.left, clamped.centerX, clamped.right], lx),
                          guidesY: touching([clamped.top, clamped.centerY, clamped.bottom], ly))
    }

    static func resize(_ proposed: SnapRect, edges: SnapEdges, others: [SnapRect], areaWidth: Double, areaHeight: Double,
                       threshold: Double, minSize: Double) -> SnapResult {
        let lx = linesX(others, areaWidth)
        let ly = linesY(others, areaHeight)
        func snap(_ v: Double, _ lines: [Double]) -> Double { v + (nearestShift([v], lines, threshold) ?? 0) }
        var left = edges.left ? max(0, snap(proposed.left, lx)) : proposed.left
        var right = edges.right ? min(areaWidth, snap(proposed.right, lx)) : proposed.right
        var top = edges.top ? max(0, snap(proposed.top, ly)) : proposed.top
        var bottom = edges.bottom ? min(areaHeight, snap(proposed.bottom, ly)) : proposed.bottom
        // Never smaller than the minimum: the moving edge gives way, never the one held still.
        if right - left < minSize { if edges.left { left = right - minSize } else { right = left + minSize } }
        if bottom - top < minSize { if edges.top { top = bottom - minSize } else { bottom = top + minSize } }
        let rect = SnapRect(left: left, top: top, right: right, bottom: bottom)
        let movingX = [edges.left ? left : nil, edges.right ? right : nil].compactMap { $0 }
        let movingY = [edges.top ? top : nil, edges.bottom ? bottom : nil].compactMap { $0 }
        return SnapResult(rect: rect, guidesX: touching(movingX, lx), guidesY: touching(movingY, ly))
    }

    static func linesX(_ others: [SnapRect], _ areaWidth: Double) -> [Double] {
        (0...gridColumns).map { Double($0) * areaWidth / Double(gridColumns) } + others.flatMap { [$0.left, $0.centerX, $0.right] }
    }

    static func linesY(_ others: [SnapRect], _ areaHeight: Double) -> [Double] {
        (0...gridRows).map { Double($0) * areaHeight / Double(gridRows) } + others.flatMap { [$0.top, $0.centerY, $0.bottom] }
    }

    /// The smallest shift putting any of `edges` on any of `lines`, if one is within reach.
    static func nearestShift(_ edges: [Double], _ lines: [Double], _ threshold: Double) -> Double? {
        var best: Double?
        for e in edges {
            for line in lines {
                let shift = line - e
                if abs(shift) <= threshold, best == nil || abs(shift) < abs(best!) { best = shift }
            }
        }
        return best
    }

    private static func touching(_ edges: [Double], _ lines: [Double]) -> [Double] {
        var seen: [Double] = []
        for line in lines where edges.contains(where: { abs($0 - line) < 0.5 }) && !seen.contains(where: { abs($0 - line) < 0.01 }) {
            seen.append(line)
        }
        return seen
    }
}

// MARK: - Editing

extension PlayerLayout {
    nonisolated func with(_ block: LayoutBlock) -> PlayerLayout {
        var l = self
        l.blocks = blocks.map { $0.id == block.id ? block : $0 }
        return l
    }

    /// Adds `block` on top of everything else.
    nonisolated func plus(_ block: LayoutBlock) -> PlayerLayout {
        var l = self
        l.blocks.append(block)
        return l
    }

    nonisolated func minus(_ id: String) -> PlayerLayout {
        var l = self
        l.blocks.removeAll { $0.id == id }
        return l
    }

    /// A copy of the block just above it in the stack, nudged down and across so it is visibly a second
    /// one. Returns the layout and the copy's id.
    nonisolated func duplicating(_ id: String, nudge: Double = 0.04) -> (PlayerLayout, String)? {
        guard let index = blocks.firstIndex(where: { $0.id == id }) else { return nil }
        var twin = blocks[index]
        twin.id = UUID().uuidString
        twin.x += nudge
        // The safe area is about twice as tall as it is wide, so half the nudge down is about the same distance.
        twin.y += nudge / 2
        twin = twin.clampedToArea()
        var l = self
        l.blocks.insert(twin, at: index + 1)
        return (l, twin.id)
    }

    /// Moves a block to the top of the stack.
    nonisolated func toFront(_ id: String) -> PlayerLayout {
        guard let moving = blocks.first(where: { $0.id == id }) else { return self }
        var l = self
        l.blocks = blocks.filter { $0.id != id } + [moving]
        return l
    }

    /// Moves a block to the bottom of the stack.
    nonisolated func toBack(_ id: String) -> PlayerLayout {
        guard let moving = blocks.first(where: { $0.id == id }) else { return self }
        var l = self
        l.blocks = [moving] + blocks.filter { $0.id != id }
        return l
    }

    /// The skin most of the layout wears, which new pieces take.
    nonisolated var commonSkin: LayoutSkin {
        let counts = Dictionary(grouping: blocks, by: \.skin).mapValues(\.count)
        return counts.max { $0.value < $1.value || ($0.value == $1.value && $0.key.rawValue > $1.key.rawValue) }?.key ?? .koda
    }

    /// The most blocks a pasted layout keeps; the built-in players use about a dozen. Every block is a
    /// live view on the player, and a pasted list has no limit of its own.
    nonisolated static let maxBlocks = 60

    /// This layout as pasted from JSON (copied on this iPhone or another, or written by hand): a new
    /// id, and a new id for every block. The editor finds a block by its id, so blocks sharing one
    /// (with each other, or with a layout already here that the JSON was copied from) moved, changed
    /// and deleted together. Keeps the first `maxBlocks` blocks, the ones drawn underneath.
    nonisolated func pastedCopy(newId: () -> String = { UUID().uuidString }) -> PlayerLayout {
        var copy = self
        copy.id = newId()
        copy.blocks = blocks.prefix(Self.maxBlocks).map { block in
            var b = block
            b.id = newId()
            return b
        }
        return copy
    }
}

/// Undo and redo for the editor: whole layouts, which are small values, so a step is one copy. One entry
/// per finished gesture or choice, never per frame of a drag.
nonisolated struct LayoutHistory: Sendable {
    private(set) var undoStack: [PlayerLayout] = []
    private(set) var redoStack: [PlayerLayout] = []
    var limit = 60

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    /// Remembers `before` as the step to go back to; a new edit forgets what was undone.
    mutating func record(_ before: PlayerLayout) {
        undoStack.append(before)
        if undoStack.count > limit { undoStack.removeFirst(undoStack.count - limit) }
        redoStack.removeAll()
    }

    mutating func undo(_ current: PlayerLayout) -> PlayerLayout? {
        guard let previous = undoStack.popLast() else { return nil }
        redoStack.append(current)
        return previous
    }

    mutating func redo(_ current: PlayerLayout) -> PlayerLayout? {
        guard let next = redoStack.popLast() else { return nil }
        undoStack.append(current)
        return next
    }
}

// MARK: - Parts (the simple editor)

/// The parts the simple editor swaps whole: what a listener would call one thing on the player, whatever
/// number of blocks it takes to draw it. In order, top of the screen down.
nonisolated enum LayoutPart: String, CaseIterable, Sendable {
    /// Collapse, the "Playing from" header, and the buttons that share their row.
    case topBar
    case art
    /// Title and artist, with the buttons beside them (Like).
    case info
    /// The seek bar and its time read-out.
    case seek
    /// Play, previous and next, and the toggles that share their rows.
    case controls
    /// Everything else: up next, loose buttons, the volume.
    case extras
}

/// Which part each block belongs to, and how one player's version of a part is fitted into another layout.
nonisolated enum LayoutParts {
    private static let joinable: [LayoutPart] = [.topBar, .controls, .info, .seek]

    private static func core(_ block: LayoutBlock) -> LayoutPart? {
        switch block.kind {
        case .cover: .art
        case .title: .info
        case .scrubber, .time: .seek
        case .transport: .controls
        case .header: .topBar
        case .upNext, .volume: .extras
        case .button:
            if LayoutAction.transport.contains(block.action) { .controls }
            else if block.action == .collapse { .topBar }
            else { nil }
        case .panel, .lyrics: nil
        }
    }

    /// Every block that is in a part, by part. A button that is none of those joins the part whose row it
    /// sits in; panels and lyrics belong to no part.
    static func parts(of blocks: [LayoutBlock]) -> [LayoutPart: [LayoutBlock]] {
        var result: [LayoutPart: [LayoutBlock]] = [:]
        var loose: [LayoutBlock] = []
        for block in blocks {
            if let part = core(block) { result[part, default: []].append(block) }
            else if block.kind == .button { loose.append(block) }
        }
        // Spans from the core pieces only, so one loose button cannot widen a part enough to pull in another.
        let spans: [(LayoutPart, Double, Double)] = joinable.compactMap { part in
            guard let members = result[part], !members.isEmpty else { return nil }
            return (part, members.map(\.y).min()!, members.map(\.bottom).max()!)
        }
        for button in loose {
            let middle = button.y + button.height / 2
            var home = LayoutPart.extras
            var best = Double.infinity
            for (part, top, bottom) in spans where middle >= top && middle <= bottom {
                let distance = abs((top + bottom) / 2 - middle)
                if distance < best { best = distance; home = part }
            }
            result[home, default: []].append(button)
        }
        return result
    }

    /// The rectangle around `blocks`, in fractions of the safe area.
    static func bounds(of blocks: [LayoutBlock]) -> SnapRect {
        SnapRect(left: blocks.map(\.x).min() ?? 0, top: blocks.map(\.y).min() ?? 0,
                 right: blocks.map(\.right).max() ?? 0, bottom: blocks.map(\.bottom).max() ?? 0)
    }

    /// The skin most of a part wears: whose version of it this is.
    static func skin(of blocks: [LayoutBlock]) -> LayoutSkin? {
        Dictionary(grouping: blocks, by: \.skin).max { $0.value.count < $1.value.count }?.key
    }

    private static let epsilon = 0.004

    /// `layout` with its `part` replaced by `source`'s, or nil when either has none of it.
    ///
    /// The new part keeps `source`'s own arrangement and proportions, at its own size where it fits and
    /// smaller where it does not, centred on where the old part was. It may grow into empty room above and
    /// below, but never past the nearest piece of another part, so nothing ends up on top of something
    /// else. Worked in points of an area one unit tall and `aspect` (width over height) wide, because a
    /// fraction of the width and a fraction of the height are not the same length.
    static func withPart(from source: [LayoutBlock], part: LayoutPart, in layout: PlayerLayout, aspect: Double,
                         newId: () -> String = { UUID().uuidString }) -> PlayerLayout? {
        guard let mine = parts(of: layout.blocks)[part], let theirs = parts(of: source)[part], aspect > 0 else { return nil }
        let mineIds = Set(mine.map(\.id))
        let r0 = bounds(of: mine), f0 = bounds(of: theirs)
        let region = SnapRect(left: r0.left * aspect, top: r0.top, right: r0.right * aspect, bottom: r0.bottom)
        let from = SnapRect(left: f0.left * aspect, top: f0.top, right: f0.right * aspect, bottom: f0.bottom)
        guard from.width > 0, from.height > 0 else { return nil }

        var ceiling = 0.0, floor = 1.0
        for other in layout.blocks where !mineIds.contains(other.id) && other.kind != .panel {
            let left = other.x * aspect, right = other.right * aspect
            if right <= region.left || left >= region.right { continue }
            if other.bottom <= region.top + epsilon { ceiling = max(ceiling, other.bottom) }
            else if other.y >= region.bottom - epsilon { floor = min(floor, other.y) }
        }
        ceiling = min(ceiling, region.top)
        floor = max(floor, region.bottom)
        let band = floor - ceiling

        var scale = min(1, region.width / from.width)
        if from.height * scale > band { scale = band / from.height }
        let width = from.width * scale, height = from.height * scale
        let left = min(max(region.centerX - width / 2, 0), max(aspect - width, 0))
        let top = min(max(region.centerY - height / 2, ceiling), max(floor - height, ceiling))

        let placed = theirs.map { block -> LayoutBlock in
            var b = block
            b.id = newId()
            b.x = (left + (block.x * aspect - from.left) * scale) / aspect
            b.y = top + (block.y - from.top) * scale
            b.width = block.width * scale
            b.height = block.height * scale
            return b.clampedToArea()
        }
        let at = layout.blocks.firstIndex { mineIds.contains($0.id) } ?? 0
        let kept = layout.blocks.filter { !mineIds.contains($0.id) }
        let insertAt = layout.blocks.prefix(at).filter { !mineIds.contains($0.id) }.count
        var l = layout
        l.blocks = Array(kept.prefix(insertAt)) + placed + Array(kept.dropFirst(insertAt))
        return l
    }
}

// MARK: - Presets

/// Layouts to start from: one for each built-in style, then two that are not a style. Each is built from
/// the blocks anyone can place, in that player's skin, so a preset is that player taken apart.
nonisolated enum LayoutPreset: String, CaseIterable, Identifiable, Sendable {
    case classic, gesture, editorial, canvas, bento, sticker, morph, dial, hero, lyrics, blank
    var id: String { rawValue }

    /// The `PlayerStyle` raw value of the built-in player this is, if any.
    var styleRaw: String? { self == .lyrics || self == .blank ? nil : rawValue }

    /// The built-in players, which the simple editor offers parts from.
    static let players: [LayoutPreset] = [.classic, .gesture, .editorial, .canvas, .bento, .sticker, .morph, .dial, .hero]
}

nonisolated enum PlayerLayoutPresets {
    // Drawn on a 360 x 720 safe area and stored as fractions of it. Covers and polygon shapes draw as
    // squares inside their blocks, so they stay round where a square was meant.
    static let refW = 360.0
    static let refH = 720.0

    /// The preset for a built-in style, for "start from this player".
    static func forStyle(_ styleRaw: String) -> LayoutPreset {
        LayoutPreset.players.first { $0.styleRaw == styleRaw } ?? .classic
    }

    /// A fresh layout from `preset`, with new ids, called `name`. `aspect` is this phone's safe area width
    /// over height: square pieces are kept square on it. `mirrored` lays it out right to left, keeping
    /// Previous to the left of Next as media controls are.
    static func build(_ preset: LayoutPreset, name: String, aspect: Double = refW / refH, mirrored: Bool = false) -> PlayerLayout {
        var blocks = rawBlocks(preset)
        blocks = blocks.map { squared($0, aspect: aspect) }
        if mirrored { blocks = mirror(blocks) }
        return PlayerLayout(name: name, background: background(for: preset), blocks: blocks)
    }

    /// Each player's own ground.
    static func background(for preset: LayoutPreset) -> LayoutBackground {
        switch preset {
        case .hero: .tonal
        case .canvas: .canvas
        case .editorial: .container
        case .bento: .board
        case .sticker: .split
        case .morph: .animated
        default: .ambient
        }
    }

    /// Mirrored left to right, except that the pairs that mean a direction on a timeline (previous and
    /// next, back and forward) trade places so they still read left to right.
    static func mirror(_ blocks: [LayoutBlock]) -> [LayoutBlock] {
        var out = blocks.map { b -> LayoutBlock in
            var m = b
            // Only positions mirror: text inside a block follows the language by itself.
            m.x = 1 - b.x - b.width
            return m
        }
        for (a, z) in [(LayoutAction.previous, LayoutAction.next), (.seekBack, .seekForward)] {
            guard let i = out.firstIndex(where: { $0.kind == .button && $0.action == a }),
                  let j = out.firstIndex(where: { $0.kind == .button && $0.action == z }) else { continue }
            out[i].action = z
            out[j].action = a
        }
        return out
    }

    /// A cover or a polygon drawn square on the reference area kept square on this phone's area, centred
    /// where it was.
    private static func squared(_ b: LayoutBlock, aspect: Double) -> LayoutBlock {
        let refAspect = refW / refH
        guard abs(aspect - refAspect) > 0.001, abs(b.width * refW - b.height * refH) < 1 else { return b }
        // Same width in points; the height follows this phone's aspect.
        var s = b
        let side = b.width * refW
        s.height = side / refW * aspect
        s.y = b.y + (b.height - s.height) / 2
        return s.clampedToArea()
    }

    private static func block(_ kind: LayoutBlockKind, _ x: Double, _ y: Double, _ w: Double, _ h: Double,
                              _ skin: LayoutSkin, _ configure: (inout LayoutBlock) -> Void = { _ in }) -> LayoutBlock {
        var b = LayoutBlock(kind: kind, x: x / refW, y: y / refH, width: w / refW, height: h / refH)
        b.skin = skin
        configure(&b)
        return b.clampedToArea()
    }

    private static func button(_ action: LayoutAction, _ x: Double, _ y: Double, _ w: Double = 52, _ h: Double = 52,
                               _ skin: LayoutSkin, look: ButtonLook = .tonal, color: LayoutColor = .neutral,
                               shape: BlockShape = .round) -> LayoutBlock {
        block(.button, x, y, w, h, skin) { $0.action = action; $0.look = look; $0.color = color; $0.shape = shape }
    }

    /// Collapse, "Playing from" and the menu, as the built-in players' header.
    private static func topBar(_ skin: LayoutSkin) -> [LayoutBlock] {
        [button(.collapse, 16, 4, 52, 52, skin),
         block(.header, 76, 4, 208, 52, skin),
         button(.options, 292, 4, 52, 52, skin)]
    }

    /// Lyrics, AirPlay, Cast and the queue, as the built-in players' bottom bar.
    private static func bottomBar(_ skin: LayoutSkin, y: Double = 664) -> [LayoutBlock] {
        [button(.lyrics, 24, y, 52, 52, skin),
         button(.airplay, 120, y, 52, 52, skin),
         button(.cast, 188, y, 52, 52, skin),
         button(.queue, 284, y, 52, 52, skin)]
    }

    private static func rawBlocks(_ preset: LayoutPreset) -> [LayoutBlock] {
        switch preset {
        case .classic:
            let s = LayoutSkin.classic
            return topBar(s) + [
                block(.cover, 28, 72, 304, 304, s),
                block(.title, 28, 396, 244, 68, s),
                button(.like, 284, 404, 52, 52, s),
                block(.scrubber, 28, 474, 304, 50, s),
                block(.transport, 24, 536, 312, 88, s),
            ] + bottomBar(s)
        case .gesture:
            let s = LayoutSkin.gesture
            return topBar(s) + [
                block(.cover, 24, 72, 312, 340, s) { $0.action = .none },
                block(.title, 24, 428, 312, 72, s) { $0.align = .center },
                block(.scrubber, 28, 510, 304, 50, s),
                block(.transport, 24, 570, 312, 88, s),
            ] + bottomBar(s)
        case .editorial:
            let s = LayoutSkin.editorial
            return topBar(s) + [
                block(.title, 26, 64, 308, 200, s) { $0.textSize = .huge },
                block(.cover, 26, 276, 150, 150, s) { $0.shape = .square },
                block(.panel, 26, 444, 308, 3, s) { $0.color = .neutral; $0.shape = .square },
                block(.scrubber, 26, 476, 308, 50, s),
                block(.transport, 24, 540, 312, 88, s),
            ] + bottomBar(s)
        case .canvas:
            let s = LayoutSkin.canvas
            return topBar(s) + [
                block(.panel, 14, 388, 332, 268, s),
                block(.title, 36, 408, 236, 68, s),
                button(.like, 280, 416, 52, 52, s),
                block(.scrubber, 36, 484, 288, 50, s),
                block(.transport, 30, 548, 300, 88, s),
            ] + bottomBar(s)
        case .bento:
            let s = LayoutSkin.bento
            return topBar(s) + [
                block(.cover, 16, 68, 210, 210, s),
                block(.upNext, 234, 68, 110, 101, s),
                button(.lyrics, 234, 177, 110, 101, s, shape: .rounded),
                block(.title, 16, 290, 328, 96, s),
                block(.scrubber, 16, 396, 328, 76, s),
                block(.transport, 16, 482, 328, 96, s),
                button(.like, 16, 590, 104, 64, s, shape: .rounded),
                button(.shuffle, 128, 590, 104, 64, s, shape: .rounded),
                button(.repeat, 240, 590, 104, 64, s, shape: .rounded),
                button(.airplay, 120, 664, 52, 52, s),
                button(.cast, 188, 664, 52, 52, s),
                button(.queue, 284, 664, 52, 52, s),
            ]
        case .sticker:
            let s = LayoutSkin.sticker
            return topBar(s) + [
                block(.cover, 44, 80, 272, 272, s),
                block(.title, 24, 372, 312, 96, s) { $0.align = .center; $0.textSize = .large },
                block(.scrubber, 28, 480, 304, 50, s),
                block(.transport, 24, 544, 312, 96, s),
            ] + bottomBar(s)
        case .morph:
            let s = LayoutSkin.morph
            return topBar(s) + [
                block(.cover, 50, 92, 260, 260, s) { $0.shape = .softBurst; $0.motion = true },
                block(.title, 24, 384, 312, 76, s) { $0.align = .center },
                block(.scrubber, 40, 476, 280, 50, s),
                block(.transport, 24, 544, 312, 96, s),
            ] + bottomBar(s)
        case .dial:
            let s = LayoutSkin.dial
            return topBar(s) + [
                block(.cover, 54, 72, 252, 252, s) { $0.shape = .round; $0.motion = true },
                block(.title, 24, 348, 312, 76, s) { $0.align = .center },
                block(.time, 28, 436, 304, 32, s),
                block(.transport, 24, 484, 312, 88, s),
            ] + bottomBar(s, y: 600)
        case .hero:
            let s = LayoutSkin.hero
            return [
                block(.cover, 0, 0, 360, 420, s) { $0.shape = .square; $0.fade = true },
                button(.collapse, 16, 4, 52, 52, s),
                button(.options, 292, 4, 52, 52, s),
                block(.title, 24, 400, 248, 84, s) { $0.textSize = .large },
                button(.like, 284, 416, 52, 52, s),
                block(.scrubber, 24, 492, 312, 50, s),
                block(.transport, 24, 552, 312, 88, s),
            ] + bottomBar(s)
        case .lyrics:
            let s = LayoutSkin.koda
            return topBar(s) + [
                block(.cover, 20, 64, 64, 64, s) { $0.swipeToSkip = false; $0.action = .none },
                block(.title, 96, 64, 244, 64, s) { $0.textSize = .small },
                block(.lyrics, 0, 140, 360, 380, s),
                block(.scrubber, 24, 532, 312, 50, s),
                block(.transport, 24, 592, 312, 88, s),
            ]
        case .blank:
            return topBar(.koda) + [block(.transport, 24, 592, 312, 88, .koda)]
        }
    }
}

// MARK: - Store

/// The custom player layouts on this device, and which one the Custom style draws. Kept as JSON in
/// Application Support (`PlayerLayouts/layouts.json`), device-wide like the rest of the player's look.
@MainActor
@Observable
final class PlayerLayoutStore {
    static let shared = PlayerLayoutStore()

    private(set) var layouts: [PlayerLayout] = []
    /// The layout the Custom style draws; nil until one is chosen.
    private(set) var activeId: String?

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let log = Logger(subsystem: "Koda", category: "PlayerLayouts")
    /// The file is there but couldn't be read (locked: launched before the first unlock after a
    /// reboot). Writing would replace every saved layout with the few in memory; they are added to
    /// the file's once it has been read (`retryLockedLoad`).
    @ObservationIgnored private(set) var isWaitingForFile = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private struct Saved: Codable {
        var active: String?
        var layouts: [PlayerLayout]
    }

    init(directory: URL? = nil) {
        let dir = directory ?? URL.applicationSupportDirectory.appending(path: "PlayerLayouts", directoryHint: .isDirectory)
        file = dir.appending(path: "layouts.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        switch ProtectedFile.read(file) {
        case .missing: break
        case .locked: isWaitingForFile = true
        case .data(let data): (activeId, layouts) = Self.decode(data)
        }
        observers = ProtectedDataRetry.observe { [weak self] in self?.retryLockedLoad() }
    }

    private static func decode(_ data: Data) -> (active: String?, layouts: [PlayerLayout]) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, []) }
        var layouts: [PlayerLayout] = []
        if let list = object["layouts"], let listData = try? JSONSerialization.data(withJSONObject: list) {
            layouts = PlayerLayoutCodec.decodeAll(listData)
        }
        return (object["active"] as? String, layouts)
    }

    /// Reads the file that was locked at launch. Layouts made meanwhile are kept, after the saved ones.
    func retryLockedLoad() {
        guard isWaitingForFile else { return }
        let read = ProtectedFile.read(file)
        guard read != .locked else { return }
        isWaitingForFile = false
        guard case .data(let data) = read else { write(); return }
        let saved = Self.decode(data)
        let savedIds = Set(saved.layouts.map(\.id))
        let made = layouts.filter { !savedIds.contains($0.id) }
        layouts = saved.layouts + made
        if activeId == nil || !layouts.contains(where: { $0.id == activeId }) { activeId = saved.active }
        if !made.isEmpty || activeId != saved.active { write() }
    }

    /// The layout the Custom style draws, or nil when none has been made.
    var active: PlayerLayout? { layouts.first { $0.id == activeId } ?? layouts.first }

    /// Adds the layout, or replaces the one with its id where it stands in the list.
    func save(_ layout: PlayerLayout) {
        if let i = layouts.firstIndex(where: { $0.id == layout.id }) { layouts[i] = layout } else { layouts.append(layout) }
        write()
    }

    /// Removes a layout. The active one falls back to the first that is left.
    func delete(_ id: String) {
        layouts.removeAll { $0.id == id }
        if activeId == id { activeId = layouts.first?.id }
        write()
    }

    func setActive(_ id: String?) {
        activeId = id
        write()
    }

    /// A copy under a new id, just after the original.
    @discardableResult
    func duplicate(_ id: String, name: String) -> PlayerLayout? {
        guard let i = layouts.firstIndex(where: { $0.id == id }) else { return nil }
        var copy = layouts[i]
        copy.id = UUID().uuidString
        copy.name = name
        copy.blocks = copy.blocks.map { var b = $0; b.id = UUID().uuidString; return b }
        layouts.insert(copy, at: i + 1)
        write()
        return copy
    }

    private func write() {
        guard !isWaitingForFile else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(Saved(active: activeId, layouts: layouts))
            try data.write(to: file, options: .atomic)
        } catch {
            log.error("Could not save player layouts: \(error.localizedDescription, privacy: .public)")
        }
    }
}
