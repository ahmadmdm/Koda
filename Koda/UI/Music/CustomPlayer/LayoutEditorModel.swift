import SwiftUI

/// What the editor was opened on.
struct LayoutEditorRequest: Identifiable {
    let id = UUID()
    var layout: PlayerLayout
    /// A layout not saved yet, which takes the name of the player it started from until it is renamed.
    var isNew: Bool
}

/// The editor's state: the draft, its undo history, what is picked and which panel is docked.
@MainActor
@Observable
final class LayoutEditorModel {
    enum Mode { case simple, advanced }
    enum Panel: Equatable { case none, settings, add, background }

    var layout: PlayerLayout
    /// As the editor was opened, for Reset.
    let original: PlayerLayout
    let isNew: Bool
    var renamed = false
    private(set) var history = LayoutHistory()

    var mode = Mode.simple
    /// The draft as it was handed to Advanced, which its Cancel goes back to.
    var advancedEntry: PlayerLayout?
    var selection: String?
    var panel = Panel.none
    var part: LayoutPart?

    /// The real player's screen and safe area, which the canvas is drawn at.
    var screen = CGSize(width: 393, height: 852)
    var insets = AreaInsets(top: 59, bottom: 34)

    init(request: LayoutEditorRequest) {
        layout = request.layout
        original = request.layout
        isNew = request.isNew
    }

    var areaSize: CGSize {
        CGSize(width: max(1, screen.width - insets.left - insets.right), height: max(1, screen.height - insets.top - insets.bottom))
    }

    var aspect: Double { areaSize.width / areaSize.height }

    var selectedBlock: LayoutBlock? { layout.blocks.first { $0.id == selection } }

    var canUndo: Bool { history.canUndo }
    var canRedo: Bool { history.canRedo }

    /// One undo step.
    func commit(_ new: PlayerLayout) {
        guard new != layout else { return }
        history.record(layout)
        layout = new
    }

    func undo() {
        if let previous = history.undo(layout) { layout = previous; dropStaleSelection() }
    }

    func redo() {
        if let next = history.redo(layout) { layout = next; dropStaleSelection() }
    }

    /// Back to the layout as the editor was opened, as one step that can itself be undone.
    func reset() {
        commit(original)
        dropStaleSelection()
    }

    private func dropStaleSelection() {
        if let s = selection, !layout.blocks.contains(where: { $0.id == s }) {
            selection = nil
            if panel == .settings { panel = .none }
        }
    }

    func update(_ block: LayoutBlock) { commit(layout.with(block)) }

    func remove(_ id: String) {
        commit(layout.minus(id))
        if selection == id { selection = nil; if panel == .settings { panel = .none } }
    }

    func duplicate(_ id: String) {
        if let (l, twin) = layout.duplicating(id) { commit(l); selection = twin }
    }

    func rename(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var l = layout
        l.name = trimmed
        commit(l)
        renamed = true
    }

    func setBackground(_ background: LayoutBackground) {
        var l = layout
        l.background = background
        commit(l)
    }

    /// The next or previous background, for a sideways swipe across empty space.
    func cycleBackground(by step: Int) {
        let all = LayoutBackground.allCases
        let i = all.firstIndex(of: layout.background) ?? 0
        setBackground(all[(i + step + all.count) % all.count])
    }

    /// Replaces everything with a preset's blocks and background, keeping the layout's id (and its name
    /// once renamed).
    func start(from preset: LayoutPreset, mirrored: Bool) {
        let built = PlayerLayoutPresets.build(preset, name: preset.title, aspect: aspect, mirrored: mirrored)
        var l = layout
        l.blocks = built.blocks
        l.background = built.background
        if isNew && !renamed { l.name = preset.title }
        commit(l)
        selection = nil
        part = nil
        if panel == .settings { panel = .none }
    }

    /// A new piece, centred on `center` (in fractions of the safe area) or in the middle. It wears the
    /// look most of the layout already wears.
    @discardableResult
    func add(_ kind: LayoutBlockKind, action: LayoutAction? = nil, center: CGPoint? = nil) -> LayoutBlock {
        let block = newBlock(kind, action: action, center: center ?? CGPoint(x: 0.5, y: 0.5), skin: layout.commonSkin)
        commit(layout.plus(block))
        selection = block.id
        return block
    }

    /// The size a piece arrives at, in points; square pieces stay square on this phone.
    static func defaultSize(_ kind: LayoutBlockKind) -> CGSize {
        switch kind {
        case .cover: CGSize(width: 220, height: 220)
        case .title: CGSize(width: 300, height: 68)
        case .scrubber: CGSize(width: 300, height: 50)
        case .transport: CGSize(width: 312, height: 88)
        case .button: CGSize(width: 56, height: 56)
        case .lyrics: CGSize(width: 320, height: 300)
        case .upNext: CGSize(width: 200, height: 72)
        case .panel: CGSize(width: 220, height: 140)
        case .header: CGSize(width: 200, height: 48)
        case .time: CGSize(width: 180, height: 36)
        case .volume: CGSize(width: 300, height: 40)
        }
    }

    func newBlock(_ kind: LayoutBlockKind, action: LayoutAction? = nil, center: CGPoint, skin: LayoutSkin) -> LayoutBlock {
        let size = Self.defaultSize(kind)
        let w = min(1, size.width / areaSize.width), h = min(1, size.height / areaSize.height)
        var b = LayoutBlock(kind: kind, x: center.x - w / 2, y: center.y - h / 2, width: w, height: h, action: action)
        // A button keeps its plain look unless the layout is Koda's own.
        b.skin = kind == .button && skin != .bento ? .koda : skin
        if kind == .button { b.look = .tonal; b.color = .neutral }
        return b.clampedToArea()
    }
}

extension LayoutPreset {
    var title: String {
        switch self {
        case .lyrics: String(localized: "Lyrics")
        case .blank: String(localized: "Blank")
        default: PlayerStyle(rawValue: rawValue)?.title ?? rawValue
        }
    }
}

extension LayoutPart {
    var title: String {
        switch self {
        case .topBar: String(localized: "Top bar")
        case .art: String(localized: "Album art")
        case .info: String(localized: "Song info")
        case .seek: String(localized: "Seek bar")
        case .controls: String(localized: "Controls")
        case .extras: String(localized: "Extra buttons")
        }
    }

    var icon: String {
        switch self {
        case .topBar: "menubar.rectangle"
        case .art: "photo"
        case .info: "textformat"
        case .seek: "slider.horizontal.below.rectangle"
        case .controls: "playpause"
        case .extras: "circle.grid.2x1"
        }
    }
}

// MARK: - Pictures of layouts

/// A whole layout drawn small: the player as a picture of itself, for cards and the "start from" grid.
struct LayoutMiniature: View {
    var layout: PlayerLayout
    var screen: CGSize
    var insets: AreaInsets
    var width: CGFloat

    var body: some View {
        let s = width / max(1, screen.width)
        CustomPlayerCanvas(layout: layout, size: screen, insets: insets)
            .scaleEffect(s)
            .frame(width: screen.width * s, height: screen.height * s)
            .clipShape(.rect(cornerRadius: 44 * s + 6, style: .continuous))
            .allowsHitTesting(false)
            .environment(\.playerMiniature, true)
            .accessibilityHidden(true)
    }
}

/// Some blocks drawn small, cropped to `crop` (fractions of the safe area) and fitted into `box`.
struct BlocksPreview: View {
    var blocks: [LayoutBlock]
    var area: CGSize
    var crop: SnapRect
    var box: CGSize
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let cw = max(1, crop.width * area.width), ch = max(1, crop.height * area.height)
        let s = min(box.width / cw, box.height / ch, 1)
        ZStack(alignment: .topLeading) {
            ForEach(blocks) { b in
                LayoutBlockView(block: b)
                    .environment(\.layoutDirection, direction)
                    .frame(width: b.width * area.width, height: b.height * area.height)
                    .offset(x: (b.x - crop.left) * area.width, y: (b.y - crop.top) * area.height)
            }
        }
        .frame(width: cw, height: ch, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
        .scaleEffect(s)
        .frame(width: cw * s, height: ch * s)
        .frame(width: box.width, height: box.height)
        .allowsHitTesting(false)
        .environment(\.playerMiniature, true)
        .accessibilityHidden(true)
    }
}

/// The "start from" grid: every player and the two that are not, each drawn as itself.
struct StartFromSheet: View {
    var model: LayoutEditorModel
    var current: String?
    var onPick: (LayoutPreset) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.m), count: 3), spacing: Spacing.m) {
                    ForEach(LayoutPreset.allCases) { preset in
                        let built = PlayerLayoutPresets.build(preset, name: preset.title, aspect: model.aspect, mirrored: direction == .rightToLeft)
                        Button { onPick(preset); dismiss() } label: {
                            VStack(spacing: Spacing.xs) {
                                LayoutMiniature(layout: built, screen: model.screen, insets: model.insets, width: 104)
                                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(preset.styleRaw == current ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: preset.styleRaw == current ? 3 : 1))
                                Text(preset.title).font(KodaFont.sans(14, .medium, .subheadline)).lineLimit(1)
                            }
                            // The pictures don't take touches themselves.
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(preset.title)
                        .accessibilityAddTraits(preset.styleRaw == current ? .isSelected : [])
                    }
                }
                .padding()
            }
            .navigationTitle("Start From")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } } }
        }
    }
}
