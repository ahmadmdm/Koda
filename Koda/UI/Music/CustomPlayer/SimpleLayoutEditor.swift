import SwiftUI

/// The simple editor: the player with its parts outlined (top bar, album art, song info, seek bar,
/// controls, extra buttons). A tap on a part shows it as each of the nine players draws it on this phone,
/// and a pick swaps the part whole, fitted into the room the old part had (`LayoutParts.withPart`).
struct SimpleLayoutEditor: View {
    @Bindable var model: LayoutEditorModel
    @Environment(\.layoutDirection) private var direction

    private var parts: [LayoutPart: [LayoutBlock]] { LayoutParts.parts(of: model.layout.blocks) }

    var body: some View {
        VStack(spacing: Spacing.s) {
            EditorCanvasFrame(model: model, layout: model.layout) { scale in
                outlines(scale: scale)
            }
            .gesture(DragGesture(minimumDistance: 40).onEnded { v in
                guard abs(v.translation.width) > abs(v.translation.height) * 2 else { return }
                model.cycleBackground(by: v.translation.width < 0 ? 1 : -1)
            })
            partChips
            if model.panel == .background {
                BackgroundPanel(model: model).transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let part = model.part {
                choices(for: part).transition(.move(edge: .bottom).combined(with: .opacity))
            } else {
                Text("Tap a part of the player to swap it for another player's.")
                    .font(KodaFont.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                    .frame(height: 44)
            }
        }
        .animation(.smooth, value: model.part)
        .animation(.smooth, value: model.panel)
    }

    // MARK: Outlines

    private func outlines(scale: CGFloat) -> some View {
        let area = model.areaSize
        return ZStack(alignment: .topLeading) {
            Color.clear.contentShape(Rectangle())
                .onTapGesture { model.part = nil }
            ForEach(LayoutPart.allCases.filter { parts[$0] != nil }, id: \.self) { part in
                let b = LayoutParts.bounds(of: parts[part] ?? [])
                let picked = model.part == part
                RoundedRectangle(cornerRadius: 14 / scale * 0.5 + 6, style: .continuous)
                    .strokeBorder(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary.opacity(0.45)),
                                  style: StrokeStyle(lineWidth: (picked ? 3 : 1.5) / scale, dash: picked ? [] : [6 / scale, 4 / scale]))
                    .background(picked ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 12))
                    .contentShape(Rectangle())
                    .frame(width: b.width * area.width + 8, height: b.height * area.height + 8)
                    .offset(x: model.insets.left + b.left * area.width - 4, y: model.insets.top + b.top * area.height - 4)
                    .onTapGesture { model.part = picked ? nil : part; model.panel = .none }
                    .accessibilityElement()
                    .accessibilityLabel(part.title)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAddTraits(picked ? .isSelected : [])
            }
        }
        .frame(width: model.screen.width, height: model.screen.height, alignment: .topLeading)
    }

    // MARK: Parts

    private var partChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.xs) {
                ForEach(LayoutPart.allCases.filter { parts[$0] != nil }, id: \.self) { part in
                    Button {
                        model.part = model.part == part ? nil : part
                        model.panel = .none
                    } label: {
                        Label(part.title, systemImage: part.icon).font(KodaFont.sans(14, .bold, .subheadline))
                    }
                    .filterChip(selected: model.part == part)
                }
            }
            .padding(.horizontal, Spacing.m)
        }
        .frame(height: 44)
    }

    /// The part as each player draws it on this phone.
    private func choices(for part: LayoutPart) -> some View {
        let mine = parts[part] ?? []
        let mySkin = LayoutParts.skin(of: mine)
        let area = model.areaSize
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.s) {
                ForEach(LayoutPreset.players) { preset in
                    let source = PlayerLayoutPresets.build(preset, name: preset.title, aspect: model.aspect, mirrored: direction == .rightToLeft).blocks
                    if let theirs = LayoutParts.parts(of: source)[part] {
                        let current = mySkin?.styleRaw == preset.styleRaw
                        Button {
                            if let swapped = LayoutParts.withPart(from: source, part: part, in: model.layout, aspect: model.aspect) {
                                withAnimation(.smooth) { model.commit(swapped) }
                            }
                        } label: {
                            VStack(spacing: 6) {
                                BlocksPreview(blocks: theirs, area: area, crop: LayoutParts.bounds(of: theirs), box: CGSize(width: 132, height: 92))
                                    .padding(6)
                                    .background { LayoutBackgroundView(background: model.layout.background).environment(\.playerMiniature, true) }
                                    .clipShape(.rect(cornerRadius: 16, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .strokeBorder(current ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: current ? 3 : 1))
                                Text(preset.title).font(KodaFont.sans(13, .medium, .footnote)).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("\(part.title), \(preset.title)"))
                        .accessibilityAddTraits(current ? .isSelected : [])
                    }
                }
            }
            .padding(.horizontal, Spacing.m)
        }
        .frame(height: 140)
    }
}

/// The backgrounds, each drawn for real; a sideways swipe on the player's empty space pages through them.
struct BackgroundPanel: View {
    var model: LayoutEditorModel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Spacing.s) {
                ForEach(LayoutBackground.allCases, id: \.self) { bg in
                    let picked = model.layout.background == bg
                    Button { withAnimation(.smooth) { model.setBackground(bg) } } label: {
                        VStack(spacing: 6) {
                            LayoutBackgroundView(background: bg)
                                .environment(\.playerMiniature, true)
                                .frame(width: 64, height: 110)
                                .clipShape(.rect(cornerRadius: 14, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: picked ? 3 : 1))
                            Text(bg.title).font(KodaFont.sans(12, .medium, .caption)).lineLimit(1)
                        }
                        .frame(width: 76)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(bg.title)
                    .accessibilityAddTraits(picked ? .isSelected : [])
                }
            }
            .padding(.horizontal, Spacing.m)
        }
        .frame(height: 140)
    }
}
