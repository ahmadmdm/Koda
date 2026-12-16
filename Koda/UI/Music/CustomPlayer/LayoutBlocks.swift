import SwiftUI
import MediaPlayer

// The Custom player's blocks, drawn by the same views the built-in players use (`TitleBlock`, `SeekBar`,
// `PlayerControls`, `LyricsPanel`, `Artwork`, `PlayerMenu`), so a control on a custom screen behaves
// exactly as it does on Classic. A block in a player's skin draws that player's version of the piece.

// MARK: - Environment

/// What the blocks ask the player screen to do: the things only the screen around them can open.
struct LayoutActions {
    var collapse: () -> Void = {}
    var openQueue: () -> Void = {}
    var toggleLyrics: () -> Void = {}
    var openStylePicker: () -> Void = {}
    var openCustomize: () -> Void = {}
    var openLayouts: () -> Void = {}
    var lyricsShown = false
}

extension EnvironmentValues {
    @Entry var layoutActions = LayoutActions()
    /// True where a player is drawn as a small picture of itself (editor previews, gallery cards): pieces
    /// leave out their shadows and stop their endless animations there.
    @Entry var playerMiniature = false
}

// MARK: - Names and glyphs

extension LayoutAction {
    var title: String {
        switch self {
        case .none: String(localized: "Nothing")
        case .playPause: String(localized: "Play/Pause")
        case .previous: String(localized: "Previous")
        case .next: String(localized: "Next")
        case .seekBack: String(localized: "Back 10 seconds")
        case .seekForward: String(localized: "Forward 10 seconds")
        case .like: String(localized: "Like")
        case .shuffle: String(localized: "Shuffle")
        case .repeat: String(localized: "Repeat")
        case .queue: String(localized: "Queue")
        case .lyrics: String(localized: "Lyrics")
        case .sleepTimer: String(localized: "Sleep Timer")
        case .radio: String(localized: "Start Radio")
        case .options: String(localized: "More")
        case .collapse: String(localized: "Close")
        case .download: String(localized: "Download")
        case .airplay: String(localized: "AirPlay")
        case .cast: String(localized: "Cast")
        case .speed: String(localized: "Playback Speed")
        case .style: String(localized: "Player Style")
        }
    }

    var icon: String {
        switch self {
        case .none: "hand.tap"
        case .playPause: "playpause.fill"
        case .previous: "backward.fill"
        case .next: "forward.fill"
        case .seekBack: "gobackward.10"
        case .seekForward: "goforward.10"
        case .like: "heart"
        case .shuffle: "shuffle"
        case .repeat: "repeat"
        case .queue: "list.bullet"
        case .lyrics: "quote.bubble"
        case .sleepTimer: "moon.zzz"
        case .radio: "dot.radiowaves.left.and.right"
        case .options: "ellipsis"
        case .collapse: "chevron.down"
        case .download: "arrow.down.circle"
        case .airplay: "airplayaudio"
        case .cast: "tv"
        case .speed: "gauge.with.dots.needle.67percent"
        case .style: "paintbrush"
        }
    }
}

extension LayoutBlockKind {
    var title: String {
        switch self {
        case .cover: String(localized: "Album art")
        case .title: String(localized: "Song info")
        case .scrubber: String(localized: "Seek bar")
        case .transport: String(localized: "Play controls")
        case .button: String(localized: "Button")
        case .lyrics: String(localized: "Lyrics")
        case .upNext: String(localized: "Up next")
        case .panel: String(localized: "Card")
        case .header: String(localized: "Playing from")
        case .time: String(localized: "Time")
        case .volume: String(localized: "Volume")
        }
    }

    var icon: String {
        switch self {
        case .cover: "photo"
        case .title: "textformat"
        case .scrubber: "slider.horizontal.below.rectangle"
        case .transport: "playpause"
        case .button: "circle.circle"
        case .lyrics: "quote.bubble"
        case .upNext: "text.line.first.and.arrowtriangle.forward"
        case .panel: "rectangle.fill"
        case .header: "text.aligncenter"
        case .time: "clock"
        case .volume: "speaker.wave.2"
        }
    }
}

extension LayoutSkin {
    var title: String {
        switch self {
        case .koda: "A!"
        default: PlayerStyle(rawValue: rawValue)?.title ?? rawValue
        }
    }
}

extension LayoutBackground {
    var title: String {
        switch self {
        case .ambient: String(localized: "Ambient")
        case .solid: String(localized: "Plain")
        case .tonal: String(localized: "Deep tone")
        case .cover: String(localized: "Album art")
        case .container: String(localized: "Flat tone")
        case .board: String(localized: "Board")
        case .split: String(localized: "Two tones")
        case .canvas: String(localized: "Canvas")
        case .animated: String(localized: "Moving colours")
        }
    }
}

// MARK: - Colours and shapes

/// A layout's colour families, taken from the cover.
struct LayoutPalette {
    var tint: ArtworkTint
    func color(_ c: LayoutColor) -> Color {
        let colors = tint.colors
        switch c {
        case .primary: return colors.first ?? .accentColor
        case .secondary: return colors.count > 1 ? colors[1] : (colors.first ?? .accentColor).opacity(0.7)
        case .tertiary: return colors.count > 2 ? colors[2] : (colors.last ?? .accentColor).opacity(0.5)
        case .neutral: return .primary
        }
    }
}

/// A shape with soft lobes round its edge, drawn as a square centred in its rectangle.
nonisolated struct BlockLobedShape: Shape {
    var lobes: Int
    var depth: Double
    var rotation: Double = 0

    var animatableData: Double {
        get { rotation }
        set { rotation = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let radius = side / 2
        var p = Path()
        let steps = 240
        for i in 0...steps {
            let t = Double(i) / Double(steps) * 2 * .pi
            let r = radius * (1 - depth * (1 - cos(Double(lobes) * (t + rotation))) / 2)
            let pt = CGPoint(x: c.x + r * cos(t), y: c.y + r * sin(t))
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// A rounded polygon (the gem), drawn as a square centred in its rectangle.
nonisolated struct GemShape: Shape {
    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let square = CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side)
        var p = Path()
        p.move(to: CGPoint(x: square.midX, y: square.minY))
        p.addLine(to: CGPoint(x: square.maxX, y: square.minY + side * 0.38))
        p.addLine(to: CGPoint(x: square.midX, y: square.maxY))
        p.addLine(to: CGPoint(x: square.minX, y: square.minY + side * 0.38))
        p.closeSubpath()
        return p.strokedPath(StrokeStyle(lineWidth: side * 0.06, lineJoin: .round)).union(p)
    }
}

/// A rectangle with a round top, like a window arch.
nonisolated struct ArchShape: Shape {
    func path(in rect: CGRect) -> Path {
        let r = rect.width / 2
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addArc(center: CGPoint(x: rect.midX, y: rect.minY + r), radius: r, startAngle: .degrees(180), endAngle: .degrees(0), clockwise: false)
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

extension BlockShape {
    var title: String {
        switch self {
        case .square: String(localized: "Square")
        case .rounded: String(localized: "Rounded")
        case .round: String(localized: "Round")
        case .cookie: String(localized: "Cookie")
        case .clover: String(localized: "Clover")
        case .flower: String(localized: "Flower")
        case .arch: String(localized: "Arch")
        case .softBurst: String(localized: "Burst")
        case .gem: String(localized: "Gem")
        case .sunny: String(localized: "Sunny")
        }
    }

    func shape(rotation: Double = 0) -> AnyShape {
        switch self {
        case .square: AnyShape(Rectangle())
        case .rounded: AnyShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        case .round: AnyShape(Capsule())
        case .cookie: AnyShape(BlockLobedShape(lobes: 12, depth: 0.09, rotation: rotation))
        case .clover: AnyShape(BlockLobedShape(lobes: 4, depth: 0.32, rotation: rotation))
        case .flower: AnyShape(BlockLobedShape(lobes: 8, depth: 0.2, rotation: rotation))
        case .arch: AnyShape(ArchShape())
        case .softBurst: AnyShape(BlockLobedShape(lobes: 10, depth: 0.12, rotation: rotation))
        case .gem: AnyShape(GemShape())
        case .sunny: AnyShape(BlockLobedShape(lobes: 16, depth: 0.06, rotation: rotation))
        }
    }
}

// MARK: - Background

struct LayoutBackgroundView: View {
    var background: LayoutBackground
    @Environment(MusicPlayer.self) private var player
    @Environment(ArtworkTint.self) private var tint
    @Environment(\.playerMiniature) private var miniature
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accent: Color { tint.colors.first ?? .accentColor }

    var body: some View {
        ZStack {
            Color(.systemBackground)
            switch background {
            case .ambient: PlayerBackground(style: .classic, forced: true)
            case .canvas: PlayerBackground(style: .canvas)
            case .solid: EmptyView()
            case .tonal:
                LinearGradient(colors: [accent.opacity(0.75), accent.opacity(0.45)], startPoint: .top, endPoint: .bottom)
            case .container:
                accent.opacity(0.28)
            case .board:
                Color(.secondarySystemBackground)
            case .split:
                VStack(spacing: 0) {
                    accent.opacity(0.45)
                    Color(.systemBackground)
                }
            case .cover:
                GeometryReader { geo in
                    Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 0)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .mask(LinearGradient(stops: [.init(color: .black, location: 0.45), .init(color: .clear, location: 0.9)], startPoint: .top, endPoint: .bottom))
                }
            case .animated:
                if miniature || reduceMotion {
                    mesh(at: 0)
                } else {
                    TimelineView(.animation(minimumInterval: 1 / 30, paused: !player.isPlaying)) { context in
                        mesh(at: context.date.timeIntervalSinceReferenceDate)
                    }
                }
            }
        }
        .ignoresSafeArea()
    }

    private func mesh(at t: Double) -> some View {
        let c = tint.colors.isEmpty ? [Color.accentColor] : tint.colors
        func col(_ i: Int) -> Color { c[i % c.count] }
        let s = Float(sin(t * 0.5) * 0.18), k = Float(cos(t * 0.37) * 0.18)
        return MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5 + k], [0.5 + s, 0.5 - k], [1, 0.5 + s],
            [0, 1], [0.5, 1], [1, 1],
        ], colors: [
            col(0), col(1), col(2),
            col(1).opacity(0.8), col(0).opacity(0.7), col(2).opacity(0.8),
            Color(.systemBackground), col(1).opacity(0.5), Color(.systemBackground),
        ])
        .opacity(0.85)
    }
}

// MARK: - Canvas

/// A layout drawn at a given screen size: the background, then each block where its fractions put it.
/// Positions are absolute (left to right), so a layout looks the same in the editor and the player and
/// a drag moves the way the finger does; the text inside each block follows the language.
struct CustomPlayerCanvas: View {
    var layout: PlayerLayout
    var size: CGSize
    var insets: AreaInsets
    var showsBackground = true
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        ZStack(alignment: .topLeading) {
            if showsBackground {
                LayoutBackgroundView(background: layout.background)
                    .frame(width: size.width, height: size.height)
            }
            ForEach(layout.blocks) { block in
                let r = LayoutGeometry.bounds(block, width: size.width, height: size.height, insets: insets)
                LayoutBlockView(block: block)
                    .environment(\.layoutDirection, direction)
                    .frame(width: max(1, r.width), height: max(1, r.height))
                    .offset(x: r.left, y: r.top)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .environment(\.layoutDirection, .leftToRight)
    }
}

// MARK: - Blocks

struct LayoutBlockView: View {
    var block: LayoutBlock

    var body: some View {
        Group {
            switch block.kind {
            case .cover: LayoutCoverView(block: block)
            case .title: LayoutTitleView(block: block)
            case .scrubber:
                SeekBar(showsTimes: block.showDetail)
                    .padding(.horizontal, block.skin == .bento ? 14 : 0)
            case .transport: LayoutTransportView(block: block)
            case .button: LayoutButtonView(block: block)
            case .lyrics: LyricsPanel().clipShape(.rect(cornerRadius: 24))
            case .upNext: LayoutUpNextView(block: block)
            case .panel: LayoutPanelView(block: block)
            case .header: PlayingFromLabel()
            case .time: LayoutTimeView(block: block)
            case .volume: VolumeSlider().padding(.horizontal, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .modifier(BentoTile(on: block.skin == .bento && ![.cover, .button, .panel].contains(block.kind)))
    }
}

/// Bento's glass tile around a piece.
private struct BentoTile: ViewModifier {
    var on: Bool
    func body(content: Content) -> some View {
        if on {
            content.padding(4).glassEffect(.regular, in: .rect(cornerRadius: 26))
        } else {
            content
        }
    }
}

struct LayoutCoverView: View {
    var block: LayoutBlock
    @Environment(MusicPlayer.self) private var player
    @Environment(\.layoutActions) private var actions
    @Environment(\.playerMiniature) private var miniature

    private var url: URL? { player.current?.largeArtwork ?? player.current?.artwork }

    var body: some View {
        art
            .modifier(CoverGestures(block: block))
    }

    @ViewBuilder private var art: some View {
        switch block.skin {
        case .classic:
            Artwork(url: url, cornerRadius: 20)
                .aspectRatio(1, contentMode: .fit)
                .shadow(color: .black.opacity(miniature ? 0 : 0.35), radius: 24, y: 12)
                .scaleEffect(player.isPlaying ? 1 : 0.88)
                .animation(.spring(duration: 0.5, bounce: 0.3), value: player.isPlaying)
        case .hero:
            Artwork(url: url, cornerRadius: 0)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0.6), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
        case .editorial:
            Artwork(url: url, cornerRadius: 4).aspectRatio(1, contentMode: .fit)
        case .canvas:
            Artwork(url: url, cornerRadius: 28).aspectRatio(1, contentMode: .fit)
        case .bento:
            Artwork(url: url, cornerRadius: 26).aspectRatio(1, contentMode: .fit)
        case .dial:
            DialDisc()
        case .gesture:
            GestureCardArtwork(swipes: false)
        case .sticker:
            StickerArtwork()
        case .morph:
            MorphArtwork()
        default:
            KodaCover(block: block, url: url)
        }
    }
}

/// The cover in Koda's own look: any shape, turning while it plays, fading at its foot.
private struct KodaCover: View {
    var block: LayoutBlock
    var url: URL?
    @Environment(MusicPlayer.self) private var player
    @Environment(\.playerMiniature) private var miniature

    var body: some View {
        if block.motion && !miniature {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !player.isPlaying)) { context in
                cover(turn: player.isPlaying ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 360) * 0.35 : 0)
            }
        } else {
            cover(turn: 0)
        }
    }

    private func cover(turn: Double) -> some View {
        Artwork(url: url, cornerRadius: 0)
            .clipShape(block.shape.shape(rotation: block.shape.isPolygon ? turn : 0))
            .rotationEffect(.radians(block.shape.isPolygon ? 0 : turn))
            .mask {
                if block.fade {
                    LinearGradient(stops: [.init(color: .black, location: 0.6), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                } else {
                    Rectangle()
                }
            }
    }
}

/// A tap on the cover does the block's job, a double tap on either side seeks ten seconds, and a
/// sideways swipe changes the song.
private struct CoverGestures: ViewModifier {
    var block: LayoutBlock
    @Environment(MusicPlayer.self) private var player
    @Environment(\.layoutActions) private var actions

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .overlay {
                HStack(spacing: 0) {
                    side(-10)
                    side(10)
                }
                .environment(\.layoutDirection, .leftToRight)
            }
            .gesture(DragGesture(minimumDistance: 30).onEnded { v in
                guard block.swipeToSkip, abs(v.translation.width) > 60, abs(v.translation.width) > abs(v.translation.height) else { return }
                if v.translation.width < 0 { player.next() } else { player.previous() }
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Album art")
            .accessibilityHint("Double-tap either side to seek. Long-press to change the player style.")
            .accessibilityAction { perform(block.action) }
    }

    private func side(_ seconds: Double) -> some View {
        Color.clear.contentShape(Rectangle())
            .onTapGesture(count: 2) { player.skip(by: seconds) }
            .onTapGesture { perform(block.action) }
    }

    private func perform(_ action: LayoutAction) {
        switch action {
        case .playPause: player.togglePlay()
        case .lyrics: actions.toggleLyrics()
        case .queue: actions.openQueue()
        default: break
        }
    }
}

struct LayoutTitleView: View {
    var block: LayoutBlock
    @Environment(MusicPlayer.self) private var player

    private var alignment: HorizontalAlignment {
        switch block.align {
        case .start: .leading
        case .center: .center
        case .end: .trailing
        }
    }

    private var size: CGFloat {
        switch block.textSize {
        case .small: 18
        case .medium: 22
        case .large: 30
        case .huge: 44
        }
    }

    var body: some View {
        Group {
            switch block.skin {
            case .editorial:
                VStack(alignment: alignment, spacing: 6) {
                    Text(player.current?.title ?? "")
                        .font(KodaFont.display(size * 1.25, .black, .largeTitle))
                        .lineLimit(3).minimumScaleFactor(0.4)
                    if block.showDetail {
                        HStack(spacing: 6) {
                            Text("BY").font(KodaFont.sans(12, .bold, .caption)).foregroundStyle(.secondary).kerning(2)
                            Text(player.current?.artist ?? "").font(KodaFont.display(20, .medium, .title3)).lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
            case .hero:
                TitleBlock(alignment: alignment, titleFont: KodaFont.display(size + 6, .black, .largeTitle), showsLike: false, showsArtist: block.showDetail)
            case .sticker:
                VStack(alignment: alignment, spacing: 4) {
                    Text(player.current?.title ?? "")
                        .font(.system(size: size + 4, weight: .black, design: .rounded))
                        .lineLimit(2).minimumScaleFactor(0.5)
                    if block.showDetail {
                        Text(player.current?.artist ?? "").font(.system(.title3, design: .rounded, weight: .semibold)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .multilineTextAlignment(block.align == .center ? .center : .leading)
                .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
            default:
                TitleBlock(alignment: alignment, titleFont: KodaFont.display(size, .bold, .title2), showsLike: false, showsArtist: block.showDetail)
            }
        }
        .multilineTextAlignment(block.align == .center ? .center : (block.align == .end ? .trailing : .leading))
        .padding(.horizontal, block.skin == .bento ? 12 : 0)
        .minimumScaleFactor(0.6)
    }
}

struct LayoutTransportView: View {
    var block: LayoutBlock
    @Environment(MusicPlayer.self) private var player
    @Environment(ArtworkTint.self) private var tint

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 76
            Group {
                switch block.skin {
                case .gesture, .morph:
                    SoloTransport(height: geo.size.height)
                case .sticker:
                    StickerTransport(height: geo.size.height)
                case .koda:
                    kodaRow(height: geo.size.height)
                default:
                    PlayerControls(compact: compact || block.skin == .bento)
                        .padding(.horizontal, block.skin == .bento ? 14 : 0)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    /// Previous, play and next as buttons in the block's own look and colour.
    private func kodaRow(height: CGFloat) -> some View {
        let side = min(height * 0.62, 64)
        let main = min(height, 96)
        return HStack {
            Spacer(minLength: 0)
            LayoutButtonView(block: twin(.previous)).frame(width: side, height: side)
            Spacer(minLength: 0)
            LayoutButtonView(block: twin(.playPause, main: true)).frame(width: main, height: main)
            Spacer(minLength: 0)
            LayoutButtonView(block: twin(.next)).frame(width: side, height: side)
            Spacer(minLength: 0)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func twin(_ action: LayoutAction, main: Bool = false) -> LayoutBlock {
        var b = block
        b.kind = .button
        b.action = action
        b.skin = .koda
        if !main && b.look == .filled { b.look = .tonal }
        return b
    }
}

/// Previous, a big play and next: Gesture's and Morph's controls.
struct SoloTransport: View {
    var height: CGFloat
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        let main = min(max(height - 8, 52), 88)
        HStack {
            Spacer(minLength: 0)
            Button { player.previous() } label: { Image(systemName: "backward.fill").font(KodaFont.title2).frame(width: 44, height: 44) }
                .glassIconButton()
                .accessibilityLabel("Previous")
            Spacer(minLength: 0)
            Button { player.togglePlay() } label: {
                ZStack {
                    if player.isLoading { ProgressView().controlSize(.large).tint(.white) }
                    else {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: main * 0.4)).contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: main, height: main)
            }
            .buttonStyle(.glassProminent).buttonBorderShape(.circle)
            .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            Spacer(minLength: 0)
            Button { player.next() } label: { Image(systemName: "forward.fill").font(KodaFont.title2).frame(width: 44, height: 44) }
                .glassIconButton()
                .accessibilityLabel("Next")
            Spacer(minLength: 0)
        }
        .environment(\.layoutDirection, .leftToRight)
    }
}

/// Sticker's chunky, toy-like controls: filled cookies in the cover's colour.
struct StickerTransport: View {
    var height: CGFloat
    @Environment(MusicPlayer.self) private var player
    @Environment(ArtworkTint.self) private var tint

    var body: some View {
        let accent = tint.colors.first ?? .accentColor
        let main = min(max(height - 4, 52), 96)
        let side = main * 0.66
        HStack {
            Spacer(minLength: 0)
            chunk("backward.fill", side, accent.opacity(0.35), "Previous") { player.previous() }
            Spacer(minLength: 0)
            chunk(player.isPlaying ? "pause.fill" : "play.fill", main, accent, player.isPlaying ? "Pause" : "Play") { player.togglePlay() }
            Spacer(minLength: 0)
            chunk("forward.fill", side, accent.opacity(0.35), "Next") { player.next() }
            Spacer(minLength: 0)
        }
        .environment(\.layoutDirection, .leftToRight)
    }

    private func chunk(_ icon: String, _ size: CGFloat, _ fill: Color, _ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * 0.36, weight: .black))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size, height: size)
                .background(fill, in: BlockLobedShape(lobes: 12, depth: 0.09))
                .overlay(BlockLobedShape(lobes: 12, depth: 0.09).stroke(.white, lineWidth: 3))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct LayoutButtonView: View {
    var block: LayoutBlock
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(DownloadManager.self) private var downloads
    @Environment(ArtworkTint.self) private var tint
    @Environment(\.layoutActions) private var actions

    private var palette: LayoutPalette { LayoutPalette(tint: tint) }

    var body: some View {
        GeometryReader { geo in
            content(size: geo.size)
                .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    @ViewBuilder private func content(size: CGSize) -> some View {
        switch block.action {
        case .options:
            PlayerMenu(onStyle: actions.openStylePicker, onCustomize: actions.openCustomize, onLayouts: actions.openLayouts) {
                chrome(glyph(size: size), size: size)
            }
            .accessibilityLabel("More")
        case .sleepTimer:
            Menu { SleepTimerItems() } label: { chrome(glyph(size: size), size: size) }
                .accessibilityLabel(block.action.title)
        case .speed:
            Menu {
                Picker("Speed", selection: Binding(get: { player.rate }, set: { player.rate = $0 })) {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0] as [Float], id: \.self) { Text($0.speedLabel).tag($0) }
                }
            } label: { chrome(glyph(size: size), size: size) }
                .accessibilityLabel(block.action.title)
        case .airplay:
            chrome(AirPlayButton().frame(width: min(size.width, 44), height: min(size.height, 44)), size: size)
                .accessibilityLabel("AirPlay")
        case .cast:
            chrome(CastButton().frame(width: min(size.width, 44) * 0.6, height: min(size.height, 44) * 0.6), size: size)
                .accessibilityLabel("Cast")
        default:
            Button { perform() } label: { chrome(glyph(size: size), size: size) }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityTitle)
                .accessibilityValue(accessibilityValue)
        }
    }

    private var accessibilityTitle: String {
        switch block.action {
        case .playPause: player.isPlaying ? String(localized: "Pause") : String(localized: "Play")
        case .like: (player.current.map { library.isLiked($0) } ?? false) ? String(localized: "Remove from Liked") : String(localized: "Like")
        default: block.action.title
        }
    }

    private var accessibilityValue: Text {
        switch block.action {
        case .shuffle: player.shuffle ? Text("On") : Text("Off")
        case .repeat: player.repeatMode == .off ? Text("Off") : (player.repeatMode == .one ? Text("Repeat One") : Text("Repeat All"))
        default: Text("")
        }
    }

    /// The glyph the button shows now, following the player's state.
    private var icon: String {
        switch block.action {
        case .playPause: player.isPlaying ? "pause.fill" : "play.fill"
        case .like: (player.current.map { library.isLiked($0) } ?? false) ? "heart.fill" : "heart"
        case .repeat: player.repeatMode.icon
        case .lyrics: actions.lyricsShown ? "quote.bubble.fill" : "quote.bubble"
        case .sleepTimer: player.sleepTimerEnd != nil || player.sleepAtEndOfTrack ? "moon.zzz.fill" : "moon.zzz"
        case .download: (player.current.map { downloads.isDownloaded($0.id) } ?? false) ? "arrow.down.circle.fill" : "arrow.down.circle"
        default: block.action.icon
        }
    }

    /// On, for the toggles that light up.
    private var isOn: Bool {
        switch block.action {
        case .shuffle: player.shuffle
        case .repeat: player.repeatMode != .off
        case .like: player.current.map { library.isLiked($0) } ?? false
        case .lyrics: actions.lyricsShown
        default: false
        }
    }

    private var tileLabel: Bool { block.skin == .bento && block.width * 360 > 90 && block.height * 720 > 56 }

    @ViewBuilder private func glyph(size: CGSize) -> some View {
        let side = min(size.width, size.height)
        if tileLabel {
            VStack(alignment: .leading, spacing: 4) {
                Image(systemName: icon).font(KodaFont.title3)
                Text(block.action.title).font(KodaFont.sans(15, .bold, .subheadline)).lineLimit(2).minimumScaleFactor(0.7)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else if block.action == .playPause && player.isLoading {
            ProgressView().tint(block.look == .filled ? .white : .primary)
        } else {
            Image(systemName: icon)
                .font(.system(size: max(12, min(side * 0.42, 44)), weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .symbolEffect(.bounce, value: block.action == .like ? isOn : false)
        }
    }

    @ViewBuilder private func chrome(_ content: some View, size: CGSize) -> some View {
        let color = palette.color(block.color)
        let shape = block.skin == .bento ? AnyShape(RoundedRectangle(cornerRadius: 26, style: .continuous)) : block.shape.shape()
        let look = block.skin == .koda || block.skin == .bento ? block.look : .tonal
        let highlight: Color = block.action == .like && isOn ? .pink : (isOn ? .accentColor : .primary)
        Group {
            switch look {
            case .filled:
                content.foregroundStyle(block.color == .neutral ? Color(.systemBackground) : .white)
                    .frame(width: size.width, height: size.height)
                    .glassEffect(.regular.tint(color).interactive(), in: shape)
            case .tonal:
                content.foregroundStyle(highlight)
                    .frame(width: size.width, height: size.height)
                    .glassEffect(.regular.interactive(), in: shape)
            case .outlined:
                content.foregroundStyle(isOn ? highlight : color)
                    .frame(width: size.width, height: size.height)
                    .overlay(shape.stroke(color.opacity(0.6), lineWidth: 1.5))
            case .plain:
                content.foregroundStyle(isOn ? highlight : color)
                    .frame(width: size.width, height: size.height)
            }
        }
        .contentShape(shape)
    }

    private func perform() {
        switch block.action {
        case .none: break
        case .playPause: player.togglePlay()
        case .previous: player.previous()
        case .next: player.next()
        case .seekBack: player.skip(by: -10)
        case .seekForward: player.skip(by: 10)
        case .like: if let s = player.current { library.toggleLike(s) }
        case .shuffle: player.toggleShuffle()
        case .repeat: player.cycleRepeat()
        case .queue: actions.openQueue()
        case .lyrics: actions.toggleLyrics()
        case .radio: if let s = player.current, !s.isLocal { player.startRadio(from: s) }
        case .collapse: actions.collapse()
        case .download: if let s = player.current, !s.isLocal, !downloads.isDownloaded(s.id) { downloads.download([s]) }
        case .style: actions.openStylePicker()
        case .options, .sleepTimer, .speed, .airplay, .cast: break
        }
    }
}

struct LayoutUpNextView: View {
    var block: LayoutBlock
    @Environment(MusicPlayer.self) private var player
    @Environment(\.layoutActions) private var actions

    var body: some View {
        Button { actions.openQueue() } label: {
            VStack(alignment: .leading, spacing: 4) {
                Label("Up next", systemImage: "list.bullet").font(KodaFont.sans(12, .bold, .caption)).foregroundStyle(.secondary)
                Text(player.upNext.first?.title ?? String(localized: "Radio")).font(KodaFont.sans(15, .bold, .subheadline)).lineLimit(2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .modifier(GlassUnlessBento(on: block.skin != .bento))
    }
}

private struct GlassUnlessBento: ViewModifier {
    var on: Bool
    func body(content: Content) -> some View {
        if on { content.glassEffect(.regular, in: .rect(cornerRadius: 22)) } else { content }
    }
}

struct LayoutPanelView: View {
    var block: LayoutBlock
    @Environment(ArtworkTint.self) private var tint

    var body: some View {
        let color = LayoutPalette(tint: tint).color(block.color)
        switch block.skin {
        case .canvas, .bento:
            Color.clear.glassEffect(.regular, in: .rect(cornerRadius: block.skin == .canvas ? 34 : 26))
        case .editorial:
            // Editorial's rule: a hairline across its block, however tall the block is.
            Rectangle().fill(.primary).frame(height: 2).frame(maxHeight: .infinity)
        default:
            let shape = block.shape.shape()
            switch block.look {
            case .filled: shape.fill(color.opacity(0.9))
            case .tonal: Color.clear.glassEffect(.regular, in: shape)
            case .outlined: shape.stroke(color.opacity(0.7), lineWidth: 2)
            case .plain: shape.fill(color.opacity(0.18))
            }
        }
    }
}

struct LayoutTimeView: View {
    var block: LayoutBlock
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        if block.skin == .dial {
            DialTimes()
        } else {
            HStack {
                Text(player.currentTime.formattedDuration)
                if block.showDetail {
                    Text("/").foregroundStyle(.tertiary)
                    Text(player.duration.formattedDuration).foregroundStyle(.secondary)
                }
            }
            .font(KodaFont.sans(block.textSize == .huge ? 40 : (block.textSize == .large ? 28 : 17), .bold, .body).monospacedDigit())
            .minimumScaleFactor(0.5)
            .environment(\.layoutDirection, .leftToRight)
            .frame(maxWidth: .infinity, alignment: block.align == .center ? .center : (block.align == .end ? .trailing : .leading))
        }
    }
}

/// The system volume slider, which also offers the output route.
struct VolumeSlider: UIViewRepresentable {
    func makeUIView(context: Context) -> MPVolumeView {
        let v = MPVolumeView(frame: .zero)
        v.tintColor = .label
        return v
    }
    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

// MARK: - Players' own pieces

/// Dial's record: the progress ring round a turning disc with a hole in its middle.
struct DialDisc: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(\.playerMiniature) private var miniature

    var body: some View {
        ZStack {
            Circle().stroke(.primary.opacity(0.12), lineWidth: 8)
            DialProgress()
            if miniature {
                disc(angle: 0)
            } else {
                TimelineView(.animation(paused: !player.isPlaying)) { context in
                    disc(angle: player.isPlaying ? context.date.timeIntervalSinceReferenceDate * 20 : 0)
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
    }

    private func disc(angle: Double) -> some View {
        Artwork(url: player.current?.artwork, cornerRadius: 1000)
            .overlay(Circle().fill(Color(.systemBackground)).frame(width: 36, height: 36))
            .rotationEffect(.degrees(angle))
            .padding(18)
    }
}

/// Gesture's card: the cover on a stack of cards, dragged sideways to change the song.
struct GestureCardArtwork: View {
    var swipes = true
    @Environment(MusicPlayer.self) private var player
    @Environment(\.playerMiniature) private var miniature
    @State private var drag: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack {
                ForEach([2, 1], id: \.self) { i in
                    RoundedRectangle(cornerRadius: 32, style: .continuous)
                        .fill(.primary.opacity(0.06 * Double(3 - i)))
                        .scaleEffect(1 - 0.06 * Double(i))
                        .offset(y: 14 * Double(i))
                }
                Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 32)
                    .shadow(color: .black.opacity(miniature ? 0 : 0.3), radius: 18, y: 10)
                    .offset(x: drag)
                    .rotationEffect(.degrees(Double(drag / max(w, 1)) * 12), anchor: .bottom)
                    .gesture(swipes ? DragGesture(minimumDistance: 12)
                        .onChanged { drag = $0.translation.width }
                        .onEnded { v in
                            let far = abs(v.translation.width) > w * 0.3 || abs(v.predictedEndTranslation.width) > w * 0.8
                            if far {
                                let forward = v.translation.width < 0
                                withAnimation(.easeIn(duration: 0.18)) { drag = forward ? -w * 1.3 : w * 1.3 }
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(180))
                                    if forward { player.next() } else { player.previous() }
                                    drag = forward ? w * 0.6 : -w * 0.6
                                    withAnimation(.spring(duration: 0.35, bounce: 0.25)) { drag = 0 }
                                }
                            } else {
                                withAnimation(.spring(duration: 0.35, bounce: 0.3)) { drag = 0 }
                            }
                        } : nil)
            }
            .padding(.bottom, 28)
            .frame(width: geo.size.width, height: geo.size.height)
            // The drag's translation is in screen points, but an offset is mirrored right to left:
            // in Arabic the card slid away from the finger and flew out the wrong side.
            .environment(\.layoutDirection, .leftToRight)
        }
        .accessibilityHint(swipes ? Text("Swipe the card to change the song.") : Text(""))
    }
}

/// Sticker's die-cut cover: a white border, a slight tilt, a drop shadow.
struct StickerArtwork: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(\.playerMiniature) private var miniature

    var body: some View {
        Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 18)
            .aspectRatio(1, contentMode: .fit)
            .padding(8)
            .background(.white, in: .rect(cornerRadius: 24, style: .continuous))
            .shadow(color: .black.opacity(miniature ? 0 : 0.28), radius: 10, x: 4, y: 8)
            .rotationEffect(.degrees(player.isPlaying ? -4 : 3))
            .animation(.spring(duration: 0.6, bounce: 0.45), value: player.isPlaying)
            .padding(10)
    }
}

/// Morph's cover: a soft burst that slowly turns while the song plays.
struct MorphArtwork: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(\.playerMiniature) private var miniature
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if miniature || reduceMotion {
            shaped(0)
        } else {
            TimelineView(.animation(minimumInterval: 1 / 30, paused: !player.isPlaying)) { context in
                shaped(context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3600) * 0.25)
            }
        }
    }

    private func shaped(_ turn: Double) -> some View {
        Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 0)
            .aspectRatio(1, contentMode: .fit)
            .clipShape(BlockLobedShape(lobes: 10, depth: player.isPlaying ? 0.12 : 0.05, rotation: turn))
            .scaleEffect(player.isPlaying ? 1 : 0.9)
            .animation(.spring(duration: 0.6, bounce: 0.3), value: player.isPlaying)
    }
}
