import SwiftUI

/// The custom player's editor. It opens simple: the player with its parts outlined, and each part swapped
/// whole for another player's version of it, so nothing can be left out of reach. Free placement is
/// Advanced, one button away: the player in edit mode, like a home screen.
struct LayoutEditorView: View {
    var onSave: (PlayerLayout) -> Void
    @State private var model: LayoutEditorModel
    @State private var renaming = false
    @State private var newName = ""
    @State private var showTemplates = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var direction

    init(request: LayoutEditorRequest, onSave: @escaping (PlayerLayout) -> Void) {
        self.onSave = onSave
        _model = State(initialValue: LayoutEditorModel(request: request))
    }

    var body: some View {
        ZStack {
            Color(.systemGroupedBackground).ignoresSafeArea()
            VStack(spacing: 0) {
                topBar.zIndex(1)
                Group {
                    switch model.mode {
                    case .simple: SimpleLayoutEditor(model: model)
                    case .advanced: AdvancedLayoutEditor(model: model)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                bottomBar.zIndex(1)
            }
        }
        .coordinateSpace(.named(EditorSpace.root))
        // The whole screen and its bars, which the real player is drawn at.
        .background {
            GeometryReader { geo in
                Color.clear.onAppear {
                    model.screen = CGSize(width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing, height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
                    model.insets = AreaInsets(left: geo.safeAreaInsets.leading, top: geo.safeAreaInsets.top,
                                              right: geo.safeAreaInsets.trailing, bottom: geo.safeAreaInsets.bottom)
                }
            }
        }
        .sheet(isPresented: $showTemplates) {
            StartFromSheet(model: model, current: LayoutParts.skin(of: model.layout.blocks)?.styleRaw) { preset in
                model.start(from: preset, mirrored: direction == .rightToLeft)
            }
            .presentationDetents([.large])
        }
        .alert("Rename Layout", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") { model.rename(newName) }
        }
        .sensoryFeedback(.selection, trigger: model.selection)
    }

    // MARK: Bars

    private var topBar: some View {
        HStack(spacing: Spacing.s) {
            Button(model.mode == .advanced ? "Back" : "Cancel", systemImage: model.mode == .advanced ? "chevron.backward" : "xmark") {
                if model.mode == .advanced {
                    // Advanced's Cancel goes back to the simple editor with the draft as it was handed over.
                    if let entry = model.advancedEntry { model.commit(entry) }
                    model.selection = nil
                    model.panel = .none
                    withAnimation(.smooth) { model.mode = .simple }
                } else {
                    dismiss()
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            undoButtons
            Spacer(minLength: 0)
            Button {
                newName = model.layout.name
                renaming = true
            } label: {
                HStack(spacing: 4) {
                    Text(model.layout.name.isEmpty ? String(localized: "Custom") : model.layout.name)
                        .font(KodaFont.headline).lineLimit(1)
                    Image(systemName: "pencil").font(KodaFont.footnote).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Rename Layout"))
            .accessibilityValue(Text(model.layout.name))
            Spacer(minLength: 0)
            Button("Done") {
                if model.mode == .advanced {
                    model.selection = nil
                    model.panel = .none
                }
                onSave(model.layout)
                dismiss()
            }
            .buttonStyle(.glassProminent)
            .font(KodaFont.headline)
        }
        .padding(.horizontal, Spacing.m)
        .padding(.vertical, Spacing.xs)
    }

    private var bottomBar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: Spacing.xs) {
                tool("Templates", "square.grid.2x2") { showTemplates = true }
                tool("Background", "paintpalette") { withAnimation(.smooth) { model.panel = model.panel == .background ? .none : .background } }
                if model.mode == .advanced {
                    tool("Add", "plus") { withAnimation(.smooth) { model.panel = model.panel == .add ? .none : .add; model.selection = nil } }
                } else {
                    tool("Advanced", "slider.horizontal.3") {
                        model.advancedEntry = model.layout
                        model.part = nil
                        model.panel = .none
                        withAnimation(.smooth) { model.mode = .advanced }
                    }
                }
                Menu {
                    Button("Reset", systemImage: "arrow.counterclockwise", role: .destructive) { model.reset() }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 36, height: 36)
                }
                .glassIconButton()
                .accessibilityLabel("More")
            }
        }
        .font(KodaFont.headline)
        .padding(.horizontal, Spacing.s)
        .padding(.vertical, Spacing.xs)
    }

    private var undoButtons: some View {
        HStack(spacing: 4) {
            Button { model.undo() } label: { Image(systemName: "arrow.uturn.backward").frame(width: 30, height: 30) }
                .glassIconButton()
                .disabled(!model.canUndo)
                .accessibilityLabel("Undo")
            Button { model.redo() } label: { Image(systemName: "arrow.uturn.forward").frame(width: 30, height: 30) }
                .glassIconButton()
                .disabled(!model.canRedo)
                .accessibilityLabel("Redo")
        }
        .font(KodaFont.sans(15, .bold, .subheadline))
    }

    private func tool(_ title: LocalizedStringKey, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(KodaFont.headline)
                Text(title).font(KodaFont.sans(11, .bold, .caption2)).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 40)
        }
        .buttonStyle(.glass)
        .tint(.primary)
    }
}

// MARK: - Shared canvas frame

/// The player drawn at the real screen's size and scaled into the room the editor has for it, with an
/// optional layer of editing over it in the canvas's own points.
struct EditorCanvasFrame<Overlay: View>: View {
    var model: LayoutEditorModel
    var layout: PlayerLayout
    /// How much of the bottom a docked panel covers, so the player slides up for the picked block.
    var dockHeight: CGFloat = 0
    @ViewBuilder var overlay: (_ scale: CGFloat) -> Overlay

    var body: some View {
        GeometryReader { geo in
            let screen = model.screen
            let s = min(geo.size.width / screen.width, geo.size.height / screen.height) * 0.98
            let shift = slide(scale: s, room: geo.size.height)
            ZStack(alignment: .topLeading) {
                CustomPlayerCanvas(layout: layout, size: screen, insets: model.insets)
                    .allowsHitTesting(false)
                // Left to right like the canvas under it, whose blocks sit at absolute positions: in
                // Arabic a leading-aligned layer mirrors every offset, so outlines and handles landed
                // on the other side from their blocks and a drag moved the block away from its handle.
                overlay(s)
                    .environment(\.layoutDirection, .leftToRight)
            }
            .frame(width: screen.width, height: screen.height, alignment: .topLeading)
            .coordinateSpace(.named(EditorSpace.canvas))
            .clipShape(.rect(cornerRadius: 48, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 48, style: .continuous).strokeBorder(.quaternary, lineWidth: 2 / s))
            .scaleEffect(s)
            .frame(width: screen.width * s, height: screen.height * s)
            .offset(y: -shift)
            .frame(width: geo.size.width, height: geo.size.height)
            .animation(.smooth, value: shift)
        }
    }

    /// Just far enough up for the picked block to sit clear of the docked panel.
    private func slide(scale: CGFloat, room: CGFloat) -> CGFloat {
        guard dockHeight > 0, let block = model.selectedBlock else { return 0 }
        let r = LayoutGeometry.bounds(block, width: model.screen.width, height: model.screen.height, insets: model.insets)
        let top = (room - model.screen.height * scale) / 2
        let blockBottom = top + r.bottom * scale
        let limit = room - dockHeight - 12
        return max(0, min(blockBottom - limit, top + r.top * scale - 8))
    }
}

nonisolated enum EditorSpace {
    static let canvas = "layoutCanvas"
    static let root = "layoutEditorRoot"
}
