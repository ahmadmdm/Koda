import SwiftUI

/// Advanced mode: the player in edit mode, like a home screen. Every block carries a remove badge; a tap
/// picks it and docks its settings under the player; a drag moves it, snapping to the grid, the centre
/// lines and the other blocks with a small haptic as it catches a line; the handles of the picked block
/// resize it. A hold offers Duplicate, Bring to Front, Send to Back and Remove. A sideways swipe on empty
/// space changes the background.
struct AdvancedLayoutEditor: View {
    @Bindable var model: LayoutEditorModel

    /// The block being moved or resized, where it is now, and the lines it has caught.
    @State private var live: (id: String, rect: SnapRect)?
    @State private var startRect: SnapRect?
    /// True while a move or resize is under the finger. A gesture the system cancels (the hold menu
    /// opening after a small slip, a call, the app leaving) never calls `onEnded`; this resetting
    /// is what notices, so the block isn't left shown where it was never saved and the next drag
    /// doesn't start from this one's rectangle.
    @GestureState private var dragging = false
    @Environment(\.layoutDirection) private var direction
    @State private var guides = SnapGuides()
    /// A piece from the Add gallery being carried over the player, in the editor's own points.
    @State private var carried: (kind: LayoutBlockKind, action: LayoutAction?, point: CGPoint)?
    /// The room the player is drawn in, and the editor itself, in the editor's root points.
    @State private var canvasRoom: CGRect = .zero
    @State private var ownFrame: CGRect = .zero

    /// The scale the player is drawn at, as `EditorCanvasFrame` works it out.
    private var canvasScale: CGFloat {
        min(canvasRoom.width / max(1, model.screen.width), canvasRoom.height / max(1, model.screen.height)) * 0.98
    }

    /// Where the player is drawn, in the editor's root points (no block is picked while carrying, so it
    /// has not slid up).
    private var canvasFrame: CGRect {
        let s = canvasScale
        let w = model.screen.width * s, h = model.screen.height * s
        return CGRect(x: canvasRoom.midX - w / 2, y: canvasRoom.midY - h / 2, width: w, height: h)
    }

    private var area: CGSize { model.areaSize }

    /// The layout with the block under the finger where the finger has it.
    private var shown: PlayerLayout {
        guard let live, let block = model.layout.blocks.first(where: { $0.id == live.id }) else { return model.layout }
        return model.layout.with(LayoutGeometry.withAreaRect(block, live.rect, areaWidth: area.width, areaHeight: area.height))
    }

    private var dockHeight: CGFloat { model.panel == .none ? 0 : 300 }

    var body: some View {
        ZStack(alignment: .bottom) {
            EditorCanvasFrame(model: model, layout: shown, dockHeight: dockHeight) { scale in
                editLayer(scale: scale)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(EditorSpace.root)) } action: { canvasRoom = $0 }
            if !model.layout.canPlayPause && model.panel == .none {
                noPlayButtonHint.padding(.bottom, Spacing.s)
            }
            dock
        }
        .overlay(alignment: .topLeading) { carriedGhost }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(EditorSpace.root)) } action: { ownFrame = $0 }
        .sensoryFeedback(.alignment, trigger: guides) { old, new in !new.isEmpty && new != old }
        // After `onEnded` this finds nothing left to land; after a cancel it lands the block where it is shown.
        .onChange(of: dragging) { _, isDragging in if !isDragging { finishLive() } }
    }

    // MARK: Editing layer

    private func editLayer(scale: CGFloat) -> some View {
        let insets = model.insets
        return ZStack(alignment: .topLeading) {
            // Empty space: a tap closes the panel, a sideways swipe changes the background.
            Color.clear.contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(.smooth) { model.selection = nil; if model.panel == .settings { model.panel = .none } }
                }
                .gesture(DragGesture(minimumDistance: 30).onEnded { v in
                    guard abs(v.translation.width) > abs(v.translation.height) * 2 else { return }
                    withAnimation(.smooth) { model.cycleBackground(by: v.translation.width < 0 ? 1 : -1) }
                })
            ForEach(shown.blocks) { block in
                let r = LayoutGeometry.areaRect(block, areaWidth: area.width, areaHeight: area.height)
                // Placed left to right over its block (this layer is); its badge and menu follow the language.
                blockHandle(block, rect: r, scale: scale)
                    .environment(\.layoutDirection, direction)
                    .frame(width: r.width, height: r.height)
                    .offset(x: insets.left + r.left, y: insets.top + r.top)
            }
            guideLines(scale: scale)
            if let block = shown.blocks.first(where: { $0.id == model.selection }) {
                let r = LayoutGeometry.areaRect(block, areaWidth: area.width, areaHeight: area.height)
                resizeHandles(block, rect: r, scale: scale)
                    .offset(x: insets.left + r.left, y: insets.top + r.top)
            }
        }
        .frame(width: model.screen.width, height: model.screen.height, alignment: .topLeading)
    }

    private func blockHandle(_ block: LayoutBlock, rect: SnapRect, scale: CGFloat) -> some View {
        let picked = model.selection == block.id
        let moving = live?.id == block.id
        return RoundedRectangle(cornerRadius: 10 / scale, style: .continuous)
            .strokeBorder(picked ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary.opacity(0.35)),
                          style: StrokeStyle(lineWidth: (picked ? 2.5 : 1) / scale, dash: picked ? [] : [5 / scale, 4 / scale]))
            .background(moving ? AnyShapeStyle(.tint.opacity(0.12)) : AnyShapeStyle(.clear))
            .contentShape(Rectangle())
            .scaleEffect(moving ? 1.03 : 1)
            .overlay(alignment: .topLeading) {
                Button {
                    withAnimation(.smooth) { model.remove(block.id) }
                } label: {
                    Image(systemName: "minus").font(.system(size: 11 / scale, weight: .black))
                        .foregroundStyle(.white)
                        .frame(width: 22 / scale, height: 22 / scale)
                        .background(.red, in: .circle)
                        .frame(width: 34 / scale, height: 34 / scale)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .offset(x: -14 / scale, y: -14 / scale)
                .opacity(moving ? 0 : 1)
                .accessibilityLabel(Text("Remove \(block.kind == .button ? block.action.title : block.kind.title)"))
            }
            .onTapGesture {
                withAnimation(.smooth) {
                    model.selection = block.id
                    model.panel = .settings
                }
            }
            .gesture(DragGesture(minimumDistance: 3, coordinateSpace: .named(EditorSpace.canvas))
                .updating($dragging) { _, isDragging, _ in isDragging = true }
                .onChanged { v in
                    let start = startRect ?? rect
                    if startRect == nil { startRect = rect; model.selection = block.id }
                    let others = model.layout.blocks.filter { $0.id != block.id }
                        .map { LayoutGeometry.areaRect($0, areaWidth: area.width, areaHeight: area.height) }
                    let result = LayoutSnapping.move(start.offset(v.translation.width, v.translation.height), others: others,
                                                     areaWidth: area.width, areaHeight: area.height, threshold: 8 / scale)
                    live = (block.id, result.rect)
                    guides = SnapGuides(x: result.guidesX, y: result.guidesY)
                }
                .onEnded { _ in finishLive() })
            .contextMenu {
                Button("Change", systemImage: "slider.horizontal.3") { model.selection = block.id; model.panel = .settings }
                Button("Duplicate", systemImage: "plus.square.on.square") { model.duplicate(block.id) }
                Button("Bring to Front", systemImage: "square.3.layers.3d.top.filled") { model.commit(model.layout.toFront(block.id)) }
                Button("Send to Back", systemImage: "square.3.layers.3d.bottom.filled") { model.commit(model.layout.toBack(block.id)) }
                Button("Remove", systemImage: "trash", role: .destructive) { model.remove(block.id) }
            }
            .accessibilityElement()
            .accessibilityLabel(block.kind == .button ? block.action.title : block.kind.title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(picked ? .isSelected : [])
            .accessibilityHint("Double-tap to change it. Drag to move it.")
            .accessibilityActions {
                Button("Duplicate") { model.duplicate(block.id) }
                Button("Bring to Front") { model.commit(model.layout.toFront(block.id)) }
                Button("Send to Back") { model.commit(model.layout.toBack(block.id)) }
                Button("Remove") { model.remove(block.id) }
            }
    }

    /// Corner and side handles that move only their own edges.
    private func resizeHandles(_ block: LayoutBlock, rect: SnapRect, scale: CGFloat) -> some View {
        let size = 26 / scale
        let handles: [(SnapEdges, CGPoint)] = [
            (SnapEdges(left: true, top: true), CGPoint(x: 0, y: 0)),
            (SnapEdges(top: true, right: true), CGPoint(x: rect.width, y: 0)),
            (SnapEdges(left: true, bottom: true), CGPoint(x: 0, y: rect.height)),
            (SnapEdges(right: true, bottom: true), CGPoint(x: rect.width, y: rect.height)),
            (SnapEdges(left: true), CGPoint(x: 0, y: rect.height / 2)),
            (SnapEdges(right: true), CGPoint(x: rect.width, y: rect.height / 2)),
            (SnapEdges(top: true), CGPoint(x: rect.width / 2, y: 0)),
            (SnapEdges(bottom: true), CGPoint(x: rect.width / 2, y: rect.height)),
        ]
        return ZStack(alignment: .topLeading) {
            ForEach(handles.indices, id: \.self) { i in
                let (edges, at) = handles[i]
                Circle()
                    .fill(.white)
                    .overlay(Circle().strokeBorder(.tint, lineWidth: 2 / scale))
                    .frame(width: 14 / scale, height: 14 / scale)
                    .frame(width: size, height: size)
                    .contentShape(Rectangle())
                    .offset(x: at.x - size / 2, y: at.y - size / 2)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named(EditorSpace.canvas))
                        .updating($dragging) { _, isDragging, _ in isDragging = true }
                        .onChanged { v in
                            let start = startRect ?? rect
                            if startRect == nil { startRect = rect }
                            var p = start
                            if edges.left { p.left += v.translation.width }
                            if edges.right { p.right += v.translation.width }
                            if edges.top { p.top += v.translation.height }
                            if edges.bottom { p.bottom += v.translation.height }
                            let others = model.layout.blocks.filter { $0.id != block.id }
                                .map { LayoutGeometry.areaRect($0, areaWidth: area.width, areaHeight: area.height) }
                            let minSize = LayoutBlock.minFraction * min(area.width, area.height)
                            let result = LayoutSnapping.resize(p, edges: edges, others: others, areaWidth: area.width,
                                                               areaHeight: area.height, threshold: 8 / scale, minSize: minSize)
                            live = (block.id, result.rect)
                            guides = SnapGuides(x: result.guidesX, y: result.guidesY)
                        }
                        .onEnded { _ in finishLive() })
                    .accessibilityHidden(true)
            }
        }
    }

    /// The gesture is over: the block lands where it is shown, as one undo step.
    private func finishLive() {
        if let live, let block = model.layout.blocks.first(where: { $0.id == live.id }) {
            model.update(LayoutGeometry.withAreaRect(block, live.rect, areaWidth: area.width, areaHeight: area.height))
        }
        live = nil
        startRect = nil
        withAnimation(.easeOut(duration: 0.3)) { guides = SnapGuides() }
    }

    private func guideLines(scale: CGFloat) -> some View {
        let insets = model.insets
        return ZStack(alignment: .topLeading) {
            ForEach(guides.x, id: \.self) { x in
                Rectangle().fill(Color.pink).frame(width: 1.5 / scale, height: area.height)
                    .offset(x: insets.left + x, y: insets.top)
            }
            ForEach(guides.y, id: \.self) { y in
                Rectangle().fill(Color.pink).frame(width: area.width, height: 1.5 / scale)
                    .offset(x: insets.left, y: insets.top + y)
            }
        }
        .allowsHitTesting(false)
        .transition(.opacity)
    }

    // MARK: Dock

    @ViewBuilder private var dock: some View {
        switch model.panel {
        case .settings:
            if let block = model.selectedBlock {
                BlockSettingsPanel(model: model, block: block)
                    .frame(height: dockHeight)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        case .add:
            AddBlockPanel(model: model, onCarry: carry, onDrop: drop, onCancel: { carried = nil })
                .frame(height: dockHeight)
                .opacity(carried == nil ? 1 : 0.15)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        case .background:
            BackgroundPanel(model: model)
                .padding(.vertical, Spacing.s)
                .background(.regularMaterial, in: .rect(cornerRadius: 28))
                .padding(.horizontal, Spacing.xs)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        case .none:
            EmptyView()
        }
    }

    private var noPlayButtonHint: some View {
        HStack(spacing: Spacing.s) {
            Image(systemName: "exclamationmark.circle")
            Text("Nothing on this screen plays or pauses.").font(KodaFont.footnote)
            Button("Add Play") { withAnimation(.smooth) { _ = model.add(.button, action: .playPause, center: CGPoint(x: 0.5, y: 0.85)) } }
                .buttonStyle(.glassProminent)
                .font(KodaFont.sans(13, .bold, .footnote))
        }
        .padding(.horizontal, Spacing.m).padding(.vertical, Spacing.xs)
        .glassEffect(.regular, in: .capsule)
    }

    // MARK: Carrying a piece in

    private func carry(_ kind: LayoutBlockKind, _ action: LayoutAction?, _ point: CGPoint) {
        carried = (kind, action, point)
    }

    /// Dropped onto the player: it lands centred under the finger. Anywhere else it is put back.
    private func drop(_ kind: LayoutBlockKind, _ action: LayoutAction?, _ point: CGPoint) {
        carried = nil
        guard canvasFrame.contains(point), canvasScale > 0 else { return }
        let local = CGPoint(x: (point.x - canvasFrame.minX) / canvasScale, y: (point.y - canvasFrame.minY) / canvasScale)
        let center = CGPoint(x: (local.x - model.insets.left) / area.width, y: (local.y - model.insets.top) / area.height)
        withAnimation(.spring(duration: 0.35, bounce: 0.3)) {
            model.add(kind, action: action, center: center)
            model.panel = .settings
        }
    }

    @ViewBuilder private var carriedGhost: some View {
        if let carried {
            let size = LayoutEditorModel.defaultSize(carried.kind)
            let s = canvasScale
            let sample = model.newBlock(carried.kind, action: carried.action, center: CGPoint(x: 0.5, y: 0.5), skin: model.layout.commonSkin)
            LayoutBlockView(block: sample)
                .environment(\.layoutDirection, direction)
                .frame(width: size.width, height: size.height)
                .scaleEffect(s)
                .frame(width: size.width * s, height: size.height * s)
                .opacity(0.85)
                .shadow(radius: 12)
                .allowsHitTesting(false)
                .environment(\.playerMiniature, true)
                .position(x: carried.point.x - ownFrame.minX, y: carried.point.y - ownFrame.minY)
                // The finger's point is in screen points; a right-to-left position would mirror it.
                .environment(\.layoutDirection, .leftToRight)
        }
    }
}

/// The lines a moving block has caught, for drawing and for the haptic.
struct SnapGuides: Equatable {
    var x: [Double] = []
    var y: [Double] = []
    var isEmpty: Bool { x.isEmpty && y.isEmpty }
}
