import SwiftUI

/// Every saved layout as a live card playing the song, the way a lock screen is chosen. Swipe between
/// cards, tap one to use it, Customize to change it, rename, duplicate, copy or delete it from its menu,
/// or make a new one from the last card. Leaving the editor from here comes back here.
struct LayoutGalleryView: View {
    var onUse: (PlayerLayout) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var direction
    @Environment(\.displayScale) private var displayScale
    @State private var focused: String?
    @State private var editing: LayoutEditorRequest?
    @State private var startingNew = false
    @State private var renaming: PlayerLayout?
    @State private var newName = ""
    @State private var deleting: PlayerLayout?
    @State private var screen = CGSize(width: 393, height: 852)
    @State private var insets = AreaInsets(top: 59, bottom: 34)
    @State private var pasteFailed = false
    private var store: PlayerLayoutStore { .shared }

    private static let newCard = "new"

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let cardWidth = min(geo.size.width * 0.66, (geo.size.height - 150) * screen.width / screen.height)
                VStack(spacing: Spacing.m) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: Spacing.l) {
                            ForEach(store.layouts) { layout in card(layout, width: cardWidth).id(layout.id) }
                            newLayoutCard(width: cardWidth).id(Self.newCard)
                        }
                        .scrollTargetLayout()
                        .padding(.horizontal, (geo.size.width - cardWidth) / 2)
                    }
                    .scrollTargetBehavior(.viewAligned)
                    .scrollPosition(id: $focused, anchor: .center)
                    actions
                }
                .frame(maxHeight: .infinity)
            }
            .background {
                LayoutBackgroundView(background: .ambient).environment(\.playerMiniature, true)
            }
            .navigationTitle("Player Layouts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Paste Layout", systemImage: "doc.on.clipboard") { paste() }
                }
            }
        }
        .background {
            GeometryReader { geo in
                Color.clear.onAppear {
                    screen = CGSize(width: geo.size.width + geo.safeAreaInsets.leading + geo.safeAreaInsets.trailing, height: geo.size.height + geo.safeAreaInsets.top + geo.safeAreaInsets.bottom)
                    insets = AreaInsets(left: geo.safeAreaInsets.leading, top: geo.safeAreaInsets.top,
                                        right: geo.safeAreaInsets.trailing, bottom: geo.safeAreaInsets.bottom)
                }
            }
        }
        .onAppear { focused = store.active?.id ?? store.layouts.first?.id ?? Self.newCard }
        .fullScreenCover(item: $editing) { request in
            LayoutEditorView(request: request) { saved in
                onUse(saved)
                focused = saved.id
            }
        }
        .sheet(isPresented: $startingNew) {
            StartFromSheet(model: LayoutEditorModel(request: LayoutEditorRequest(layout: PlayerLayout(name: ""), isNew: true)).sized(screen, insets),
                           current: nil) { preset in
                let aspect = (screen.width - insets.left - insets.right) / max(1, screen.height - insets.top - insets.bottom)
                let layout = PlayerLayoutPresets.build(preset, name: preset.title, aspect: aspect, mirrored: direction == .rightToLeft)
                Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    editing = LayoutEditorRequest(layout: layout, isNew: true)
                }
            }
        }
        .alert("Rename Layout", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Cancel", role: .cancel) {}
            Button("Rename") {
                let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if var l = renaming, !trimmed.isEmpty { l.name = trimmed; store.save(l) }
            }
        }
        .alert("Delete this layout?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { layout in
            Button("Delete", role: .destructive) { store.delete(layout.id) }
            Button("Cancel", role: .cancel) {}
        } message: { layout in
            Text("\(layout.name) will be removed from this iPhone.")
        }
        .alert("Nothing to paste", isPresented: $pasteFailed) {
            Button("OK") {}
        } message: {
            Text("Copy a layout first: Copy Layout in a layout's menu puts it on the clipboard.")
        }
    }

    private var focusedLayout: PlayerLayout? { store.layouts.first { $0.id == focused } }

    private func card(_ layout: PlayerLayout, width: CGFloat) -> some View {
        let active = store.active?.id == layout.id
        return VStack(spacing: Spacing.s) {
            Button {
                onUse(layout)
                dismiss()
            } label: {
                LayoutMiniature(layout: layout, screen: screen, insets: insets, width: width)
                    .overlay(RoundedRectangle(cornerRadius: 44 * width / screen.width + 6, style: .continuous)
                        .strokeBorder(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.quaternary), lineWidth: active ? 3 : 1))
                    .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(layout.name))
            .accessibilityHint("Uses this layout.")
            .accessibilityAddTraits(active ? .isSelected : [])
            HStack(spacing: 6) {
                if active { Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint) }
                Text(layout.name).font(KodaFont.headline).lineLimit(1)
            }
        }
        .scrollTransition { content, phase in
            content.scaleEffect(phase.isIdentity ? 1 : 0.9).opacity(phase.isIdentity ? 1 : 0.6)
        }
    }

    private func newLayoutCard(width: CGFloat) -> some View {
        VStack(spacing: Spacing.s) {
            Button { startingNew = true } label: {
                RoundedRectangle(cornerRadius: 44 * width / screen.width + 6, style: .continuous)
                    .strokeBorder(.secondary, style: StrokeStyle(lineWidth: 2, dash: [8, 6]))
                    .overlay {
                        VStack(spacing: Spacing.s) {
                            Image(systemName: "plus").font(.system(size: 40, weight: .semibold))
                            Text("New Layout").font(KodaFont.headline)
                        }
                        .foregroundStyle(.secondary)
                    }
                    .frame(width: width, height: width * screen.height / screen.width)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("New Layout")
            Text(" ").font(KodaFont.headline)
        }
        .scrollTransition { content, phase in
            content.scaleEffect(phase.isIdentity ? 1 : 0.9).opacity(phase.isIdentity ? 1 : 0.6)
        }
    }

    @ViewBuilder private var actions: some View {
        if let layout = focusedLayout {
            HStack(spacing: Spacing.s) {
                Button("Customize", systemImage: "slider.horizontal.3") { editing = LayoutEditorRequest(layout: layout, isNew: false) }
                    .buttonStyle(.glassProminent)
                Menu {
                    Button("Rename", systemImage: "pencil") { newName = layout.name; renaming = layout }
                    Button("Duplicate", systemImage: "plus.square.on.square") {
                        if let copy = store.duplicate(layout.id, name: String(localized: "\(layout.name) copy")) { focused = copy.id }
                    }
                    Button("Copy Layout", systemImage: "doc.on.doc") { UIPasteboard.general.string = PlayerLayoutCodec.encodeOne(layout) }
                    Divider()
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = layout }
                } label: {
                    Image(systemName: "ellipsis").frame(width: 36, height: 36)
                }
                .glassIconButton()
                .accessibilityLabel("More")
            }
            .font(KodaFont.headline)
            .frame(height: 56)
        } else {
            Color.clear.frame(height: 56)
        }
    }

    /// A layout copied as JSON (from this iPhone or another), added under a new id.
    private func paste() {
        guard var layout = PlayerLayoutCodec.decodeOne(UIPasteboard.general.string) else { pasteFailed = true; return }
        layout.id = UUID().uuidString
        if layout.name.isEmpty { layout.name = String(localized: "Custom") }
        store.save(layout)
        focused = layout.id
    }
}

extension LayoutEditorModel {
    /// The model with the real screen's size, for drawing pictures of layouts outside the editor.
    func sized(_ screen: CGSize, _ insets: AreaInsets) -> LayoutEditorModel {
        self.screen = screen
        self.insets = insets
        return self
    }
}
