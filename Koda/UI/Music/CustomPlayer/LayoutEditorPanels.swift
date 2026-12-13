import SwiftUI

// MARK: - Block settings

/// A block's settings, docked under the player so every choice is seen landing. One page, most wanted
/// first: what it does, its style (the block drawn by each player's own pieces, on this layout's
/// background), then its look, and the switches that mean something for it.
struct BlockSettingsPanel: View {
    var model: LayoutEditorModel
    var block: LayoutBlock

    private var name: String { block.kind == .button ? block.action.title : block.kind.title }

    /// What a block in this skin reads: a player's own pieces keep their player's look.
    private var ownLook: Bool { block.skin == .koda || (block.skin == .bento && block.kind == .button) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Spacing.s) {
                Image(systemName: block.kind == .button ? block.action.icon : block.kind.icon)
                Text(name).font(KodaFont.headline).lineLimit(1)
                Spacer(minLength: 0)
                Button { model.duplicate(block.id) } label: { Image(systemName: "plus.square.on.square").frame(width: 32, height: 32) }
                    .glassIconButton().accessibilityLabel("Duplicate")
                Button { withAnimation(.smooth) { model.remove(block.id) } } label: { Image(systemName: "trash").frame(width: 32, height: 32) }
                    .glassIconButton().accessibilityLabel("Remove")
                Button { withAnimation(.smooth) { model.panel = .none; model.selection = nil } } label: { Image(systemName: "xmark").frame(width: 32, height: 32) }
                    .glassIconButton().accessibilityLabel("Close")
            }
            .padding(.horizontal, Spacing.m).padding(.top, Spacing.s).padding(.bottom, Spacing.xs)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    if block.kind == .button { actionRow(LayoutAction.forButtons, title: "What it does") }
                    if block.kind == .cover { actionRow(LayoutAction.forCover, title: "A tap on it") }
                    skinRow
                    if ownLook { lookRows } else { borrowedLookNote }
                    if block.kind == .title || block.kind == .time { textRows }
                    switches
                    arrangeRow
                }
                .padding(.horizontal, Spacing.m)
                .padding(.bottom, Spacing.m)
            }
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 28, style: .continuous))
        .padding(.horizontal, Spacing.xs)
    }

    private func set(_ change: (inout LayoutBlock) -> Void) {
        var b = block
        change(&b)
        withAnimation(.smooth) { model.update(b) }
    }

    private func section<C: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(KodaFont.sans(13, .bold, .footnote)).foregroundStyle(.secondary)
            content()
        }
    }

    private func actionRow(_ actions: [LayoutAction], title: LocalizedStringKey) -> some View {
        section(title) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.xs) {
                    ForEach(actions, id: \.self) { a in
                        Button { set { $0.action = a } } label: {
                            Label(a.title, systemImage: a.icon).font(KodaFont.sans(13, .bold, .footnote))
                        }
                        .filterChip(selected: block.action == a)
                    }
                }
            }
        }
    }

    /// The block as each player draws it, on this layout's own background.
    private var skinRow: some View {
        let area = model.areaSize
        return section("Style") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.s) {
                    ForEach(LayoutSkin.allCases, id: \.self) { skin in
                        let picked = block.skin == skin
                        Button { set { $0.skin = skin } } label: {
                            VStack(spacing: 4) {
                                BlocksPreview(blocks: [{ var b = block; b.skin = skin; return b }()], area: area,
                                              crop: SnapRect(left: block.x, top: block.y, right: block.right, bottom: block.bottom),
                                              box: CGSize(width: 84, height: 60))
                                    .padding(4)
                                    .background(LayoutBackgroundView(background: model.layout.background).environment(\.playerMiniature, true))
                                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: picked ? 3 : 1))
                                Text(skin.title).font(KodaFont.sans(12, .medium, .caption)).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(skin.title)
                        .accessibilityAddTraits(picked ? .isSelected : [])
                    }
                }
            }
        }
    }

    private var borrowedLookNote: some View {
        HStack {
            Text("Drawn like \(block.skin.title): its player decides its look.")
                .font(KodaFont.footnote).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button("Use A!'s look") { set { $0.skin = .koda } }
                .buttonStyle(.glass)
                .font(KodaFont.sans(13, .bold, .footnote))
        }
    }

    @ViewBuilder private var lookRows: some View {
        if [.button, .transport, .panel].contains(block.kind) {
            section("Look") {
                Picker("Look", selection: Binding(get: { block.look }, set: { v in set { $0.look = v } })) {
                    Text("Filled").tag(ButtonLook.filled)
                    Text("Glass").tag(ButtonLook.tonal)
                    Text("Outlined").tag(ButtonLook.outlined)
                    Text("Plain").tag(ButtonLook.plain)
                }
                .pickerStyle(.segmented)
            }
            section("Colour") {
                HStack(spacing: Spacing.s) {
                    ForEach(LayoutColor.allCases, id: \.self) { c in
                        ColorDot(color: c, picked: block.color == c) { set { $0.color = c } }
                    }
                }
            }
        }
        if [.button, .cover, .panel].contains(block.kind) {
            section("Shape") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Spacing.xs) {
                        ForEach(BlockShape.allCases, id: \.self) { shape in
                            let picked = block.shape == shape
                            Button { set { $0.shape = shape } } label: {
                                shape.shape().fill(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                                    .frame(width: 30, height: 30)
                                    .padding(8)
                                    .background(picked ? AnyShapeStyle(.tint.opacity(0.15)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(shape.title)
                            .accessibilityAddTraits(picked ? .isSelected : [])
                        }
                    }
                }
            }
        }
    }

    private var textRows: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            section("Alignment") {
                Picker("Alignment", selection: Binding(get: { block.align }, set: { v in set { $0.align = v } })) {
                    Image(systemName: "text.alignleft").tag(LayoutTextAlign.start).accessibilityLabel("Start")
                    Image(systemName: "text.aligncenter").tag(LayoutTextAlign.center).accessibilityLabel("Centre")
                    Image(systemName: "text.alignright").tag(LayoutTextAlign.end).accessibilityLabel("End")
                }
                .pickerStyle(.segmented)
            }
            section("Text size") {
                Picker("Text size", selection: Binding(get: { block.textSize }, set: { v in set { $0.textSize = v } })) {
                    Text("Small").tag(LayoutTextSize.small)
                    Text("Medium").tag(LayoutTextSize.medium)
                    Text("Large").tag(LayoutTextSize.large)
                    Text("Huge").tag(LayoutTextSize.huge)
                }
                .pickerStyle(.segmented)
            }
        }
    }

    @ViewBuilder private var switches: some View {
        switch block.kind {
        case .title:
            Toggle("Show the artist", isOn: Binding(get: { block.showDetail }, set: { v in set { $0.showDetail = v } }))
        case .scrubber, .time:
            Toggle("Show the times", isOn: Binding(get: { block.showDetail }, set: { v in set { $0.showDetail = v } }))
        case .cover:
            Toggle("Swipe to change the song", isOn: Binding(get: { block.swipeToSkip }, set: { v in set { $0.swipeToSkip = v } }))
            if block.skin == .koda {
                Toggle("Turn while playing", isOn: Binding(get: { block.motion }, set: { v in set { $0.motion = v } }))
                Toggle("Fade at the foot", isOn: Binding(get: { block.fade }, set: { v in set { $0.fade = v } }))
            }
        default:
            EmptyView()
        }
    }

    private var arrangeRow: some View {
        HStack(spacing: Spacing.s) {
            Button("Bring to Front", systemImage: "square.3.layers.3d.top.filled") { model.commit(model.layout.toFront(block.id)) }
            Button("Send to Back", systemImage: "square.3.layers.3d.bottom.filled") { model.commit(model.layout.toBack(block.id)) }
        }
        .buttonStyle(.glass)
        .font(KodaFont.sans(13, .bold, .footnote))
    }
}

private struct ColorDot: View {
    var color: LayoutColor
    var picked: Bool
    var action: () -> Void
    @Environment(ArtworkTint.self) private var tint

    var body: some View {
        Button(action: action) {
            Circle().fill(LayoutPalette(tint: tint).color(color))
                .frame(width: 30, height: 30)
                .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 2))
                .padding(3)
                .overlay(Circle().strokeBorder(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(colorName)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    private var colorName: String {
        switch color {
        case .primary: String(localized: "Main colour")
        case .secondary: String(localized: "Second colour")
        case .tertiary: String(localized: "Third colour")
        case .neutral: String(localized: "Neutral")
        }
    }
}

// MARK: - Add

/// The pieces, each drawn for real, in three groups. A tap puts a piece in the middle; a hold picks it up
/// and it follows the finger, at the size it will land at, until it is dropped on the player.
struct AddBlockPanel: View {
    var model: LayoutEditorModel
    var onCarry: (LayoutBlockKind, LayoutAction?, CGPoint) -> Void
    var onDrop: (LayoutBlockKind, LayoutAction?, CGPoint) -> Void
    /// The carry ended without a drop: the system cancelled it (the scroll view took the touch, a call).
    var onCancel: () -> Void = {}
    /// True while a piece is carried. A cancelled gesture never calls `onEnded`, and without this the
    /// piece's picture stayed over the editor and the panel stayed faded.
    @GestureState private var carrying = false

    private struct Piece: Hashable {
        var kind: LayoutBlockKind
        var action: LayoutAction?
        var title: String { kind == .button ? (action ?? .playPause).title : kind.title }
    }

    private let essentials: [Piece] = [.cover, .title, .scrubber, .transport, .lyrics, .upNext, .header, .time].map { Piece(kind: $0) }
    private let buttons: [Piece] = LayoutAction.forButtons.map { Piece(kind: .button, action: $0) }
    private let extras: [Piece] = [.panel, .volume].map { Piece(kind: $0) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Add").font(KodaFont.headline)
                Spacer()
                Text("Tap to add, or hold and drag onto the player.").font(KodaFont.caption).foregroundStyle(.secondary)
                Button { withAnimation(.smooth) { model.panel = .none } } label: { Image(systemName: "xmark").frame(width: 32, height: 32) }
                    .glassIconButton().accessibilityLabel("Close")
            }
            .padding(.horizontal, Spacing.m).padding(.top, Spacing.s).padding(.bottom, Spacing.xs)
            ScrollView {
                VStack(alignment: .leading, spacing: Spacing.m) {
                    group("Essentials", essentials)
                    group("Buttons", buttons)
                    group("Extras", extras)
                }
                .padding(.horizontal, Spacing.m).padding(.bottom, Spacing.m)
            }
        }
        .background(.regularMaterial, in: .rect(cornerRadius: 28, style: .continuous))
        .padding(.horizontal, Spacing.xs)
        // After a drop `onDrop` has already put the piece down; after a cancel this takes it away.
        .onChange(of: carrying) { _, isCarrying in if !isCarrying { onCancel() } }
    }

    private func group(_ title: LocalizedStringKey, _ pieces: [Piece]) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text(title).font(KodaFont.sans(13, .bold, .footnote)).foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Spacing.s) {
                    ForEach(pieces, id: \.self) { tile($0) }
                }
            }
        }
    }

    private func tile(_ piece: Piece) -> some View {
        let sample = model.newBlock(piece.kind, action: piece.action, center: CGPoint(x: 0.5, y: 0.5), skin: model.layout.commonSkin)
        let crop = SnapRect(left: sample.x, top: sample.y, right: sample.right, bottom: sample.bottom)
        return VStack(spacing: 4) {
            BlocksPreview(blocks: [sample], area: model.areaSize, crop: crop, box: CGSize(width: 76, height: 52))
                .padding(4)
                .background(.primary.opacity(0.06), in: .rect(cornerRadius: 12, style: .continuous))
            Text(piece.title).font(KodaFont.sans(12, .medium, .caption)).lineLimit(1).frame(width: 84)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.spring(duration: 0.35, bounce: 0.3)) {
                model.add(piece.kind, action: piece.action)
                model.panel = .settings
            }
        }
        .gesture(LongPressGesture(minimumDuration: 0.25)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named(EditorSpace.root)))
            .updating($carrying) { value, isCarrying, _ in
                if case .second(true, _?) = value { isCarrying = true }
            }
            .onChanged { value in
                if case .second(true, let drag?) = value { onCarry(piece.kind, piece.action, drag.location) }
            }
            .onEnded { value in
                if case .second(true, let drag?) = value { onDrop(piece.kind, piece.action, drag.location) }
            })
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Add \(piece.title)"))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            model.add(piece.kind, action: piece.action)
            model.panel = .settings
        }
    }
}
