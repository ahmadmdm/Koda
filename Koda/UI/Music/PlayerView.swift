import SwiftUI
import AVKit

struct PlayerView: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app
    @Environment(ArtworkTint.self) private var tint
    @Environment(CastManager.self) private var cast
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var layoutDirection
    @AppStorage("playerStyle") private var styleRaw = PlayerStyle.classic.rawValue
    @State private var showQueue = false
    @State private var showLyrics = false
    @State private var showStylePicker = false
    @State private var dragOffset: CGFloat = 0
    @State private var sidePanel = SidePanel.lyrics
    @State private var editorRequest: LayoutEditorRequest?
    @State private var showLayouts = false
    /// This phone's safe area, width over height, which a new layout's square pieces are kept square on.
    @State private var areaAspect = 393.0 / 759.0
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var layouts: PlayerLayoutStore { .shared }

    enum SidePanel: Hashable { case lyrics, queue }

    private var isWide: Bool { UIUserInterfaceIdiom.allowsWideLayout(sizeClass) }

    private var style: PlayerStyle { PlayerStyle(rawValue: styleRaw) ?? .classic }

    var body: some View {
        ZStack {
            if style == .custom {
                customBody
            } else {
                PlayerBackground(style: style)
                VStack(spacing: 0) {
                    header
                    if isWide {
                        wideBody
                    } else {
                        if showLyrics {
                            LyricsPanel().transition(.opacity.combined(with: .scale(scale: 0.96)))
                            PlayerControls(compact: true).padding(.horizontal, 24).padding(.bottom, 8)
                        } else {
                            styleBody.transition(.opacity)
                        }
                        CastingLabel().padding(.bottom, Spacing.xs)
                        bottomBar
                    }
                }
            }
        }
        // On a wide layout lyrics and the queue are always beside the artwork, so the Bento tiles pick the panel instead.
        .onChange(of: showLyrics) { _, on in if on && isWide && style != .custom { sidePanel = .lyrics; showLyrics = false } }
        .onChange(of: showQueue) { _, on in if on && isWide && style != .custom { sidePanel = .queue; showQueue = false } }
        .animation(.smooth, value: cast.isConnected)
        .environment(\.layoutActions, layoutActions)
        .onGeometryChange(for: Double.self) { $0.size.width / max(1, $0.size.height) } action: { areaAspect = $0 }
        .toastOverlay()
        .offset(y: dragOffset)
        .gesture(DragGesture().onChanged { v in if v.translation.height > 0 { dragOffset = v.translation.height } }
            .onEnded { v in
                // Far enough, or flicked down.
                if v.translation.height > 140 || (v.translation.height > 40 && v.velocity.height > 900) { dismiss() }
                withAnimation(.spring) { dragOffset = 0 }
            })
        .animation(.smooth(duration: 0.35), value: showLyrics)
        .animation(.smooth(duration: 0.35), value: styleRaw)
        // While the queue sheet is up it presents the playlist sheet itself.
        .addToPlaylistPresenter(isActive: !showQueue)
        .sheet(isPresented: $showQueue) { QueueView(presentsAddToPlaylist: true).presentationDetents([.medium, .large]).presentationBackground(.thinMaterial) }
        .sheet(isPresented: $showStylePicker) {
            StylePicker(selection: $styleRaw,
                        // After the sheet has gone: a cover cannot be presented while it is still leaving.
                        onCustomize: { Task { try? await Task.sleep(for: .milliseconds(450)); openCustomize() } },
                        onLayouts: { Task { try? await Task.sleep(for: .milliseconds(450)); showLayouts = true } })
                .presentationDetents([.height(500)])
        }
        .fullScreenCover(item: $editorRequest) { request in
            LayoutEditorView(request: request) { saved in useLayout(saved) }
        }
        .fullScreenCover(isPresented: $showLayouts) {
            LayoutGalleryView { chosen in useLayout(chosen) }
        }
        .sheet(isPresented: Bindable(SleepEndTimePresenter.shared).isPresented) { SleepEndTimePicker().presentationDetents([.height(360)]) }
        .alert("Playback", isPresented: Binding(get: { player.errorMessage != nil }, set: { if !$0 { player.errorMessage = nil } })) {
            Button("OK") {}
        } message: { Text(player.errorMessage ?? "") }
    }

    private var layoutActions: LayoutActions {
        LayoutActions(collapse: { dismiss() },
                      openQueue: { showQueue = true },
                      toggleLyrics: { showLyrics.toggle() },
                      openStylePicker: { showStylePicker = true },
                      openCustomize: openCustomize,
                      openLayouts: { showLayouts = true },
                      lyricsShown: showLyrics)
    }

    /// Saved (or chosen) in the editor or the gallery: it becomes the layout in use and the player Custom.
    private func useLayout(_ layout: PlayerLayout) {
        layouts.save(layout)
        layouts.setActive(layout.id)
        styleRaw = PlayerStyle.custom.rawValue
    }

    /// The simple editor: on the layout in use from Custom, or on a new layout started from the player
    /// on screen from any other style.
    private func openCustomize() {
        if style == .custom, let active = layouts.active {
            editorRequest = LayoutEditorRequest(layout: active, isNew: false)
        } else {
            let aspect = areaAspect
            let preset = PlayerLayoutPresets.forStyle(style == .custom ? PlayerStyle.classic.rawValue : styleRaw)
            let name = (style == .custom ? PlayerStyle.classic : style).title
            editorRequest = LayoutEditorRequest(layout: PlayerLayoutPresets.build(preset, name: name, aspect: aspect, mirrored: layoutDirection == .rightToLeft), isNew: true)
        }
    }

    /// The Custom style: the layout in use over its background, with nothing of the built-in chrome. With
    /// nothing saved it draws the Classic preset, so choosing Custom never opens onto an empty screen.
    private var customBody: some View {
        // Read inside the safe area (a reader that ignores it reports no insets), then drawn over the whole screen.
        GeometryReader { safe in
            let insets = AreaInsets(left: safe.safeAreaInsets.leading, top: safe.safeAreaInsets.top,
                                    right: safe.safeAreaInsets.trailing, bottom: safe.safeAreaInsets.bottom)
            let full = CGSize(width: safe.size.width + insets.left + insets.right, height: safe.size.height + insets.top + insets.bottom)
            let areaW = safe.size.width
            let areaH = safe.size.height
            let layout = layouts.active ?? PlayerLayoutPresets.build(.classic, name: PlayerStyle.classic.title,
                                                                    aspect: areaW / max(1, areaH), mirrored: layoutDirection == .rightToLeft)
            ZStack(alignment: .topLeading) {
                LayoutBackgroundView(background: layout.background)
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 0.5) { showLayouts = true }
                    .accessibilityAction(named: Text("Player Layouts")) { showLayouts = true }
                CustomPlayerCanvas(layout: layout, size: full, insets: insets, showsBackground: false)
                if showLyrics {
                    let top = insets.top + 8
                    let bottom = insets.top + LayoutGeometry.controlsTop(layout) * areaH - 8
                    LyricsPanel()
                        .frame(width: max(0, full.width - 24), height: max(160, bottom - top))
                        .background(.ultraThinMaterial, in: .rect(cornerRadius: 28))
                        .overlay(alignment: .topTrailing) {
                            Button { showLyrics = false } label: { Image(systemName: "xmark").font(KodaFont.headline).frame(width: 36, height: 36) }
                                .glassIconButton()
                                .padding(10)
                                .accessibilityLabel("Close")
                        }
                        .offset(x: 12, y: top)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .overlay(alignment: .bottom) { CastingLabel().padding(.bottom, insets.bottom + 2) }
            .frame(width: full.width, height: full.height, alignment: .topLeading)
            .offset(x: -insets.left, y: -insets.top)
        }
    }

    @ViewBuilder private var styleBody: some View {
        switch style {
        case .classic: ClassicStyle(onLongPress: { showStylePicker = true })
        case .hero: HeroStyle(onLongPress: { showStylePicker = true })
        case .editorial: EditorialStyle(onLongPress: { showStylePicker = true })
        case .canvas: CanvasStyle(onLongPress: { showStylePicker = true })
        case .bento: BentoStyle(onLongPress: { showStylePicker = true }, showLyrics: $showLyrics, showQueue: $showQueue)
        case .dial: DialStyle(onLongPress: { showStylePicker = true })
        case .gesture: GestureStyle(onLongPress: { showStylePicker = true })
        case .sticker: StickerStyle(onLongPress: { showStylePicker = true })
        case .morph: MorphStyle(onLongPress: { showStylePicker = true })
        case .custom: EmptyView()
        }
    }

    private var header: some View {
        HStack {
            Button { dismiss() } label: { Image(systemName: "chevron.down").font(KodaFont.headline).frame(width: GlassControl.glassIcon, height: GlassControl.glassIcon) }
                .glassIconButton()
                .accessibilityLabel("Close")
            Spacer()
            PlayingFromLabel()
            Spacer()
            PlayerMenu(onStyle: { showStylePicker = true }, onCustomize: openCustomize, onLayouts: { showLayouts = true })
                .glassIconButton()
                .accessibilityLabel("More")
        }
        .padding(.horizontal, Spacing.l).padding(.top, Spacing.xs)
    }

    /// iPad and other wide windows: the player style on the leading side, lyrics or the queue on the trailing side.
    private var wideBody: some View {
        HStack(spacing: 0) {
            styleBody
                .frame(maxWidth: 560)
                .frame(maxWidth: .infinity)
            VStack(spacing: 12) {
                HStack(spacing: 14) {
                    Picker("Panel", selection: $sidePanel) {
                        Text("Lyrics").tag(SidePanel.lyrics)
                        Text("Up Next").tag(SidePanel.queue)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 320)
                    Spacer()
                    CastingLabel()
                    AirPlayGlassButton()
                    CastGlassButton()
                }
                .padding(.horizontal, Spacing.l)
                Group {
                    switch sidePanel {
                    case .lyrics: LyricsPanel()
                    case .queue: QueueView()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 28))
            }
            .padding(.vertical, 12)
            .padding(.trailing, 20)
            .frame(maxWidth: .infinity)
        }
    }

    private var bottomBar: some View {
        GlassEffectContainer(spacing: 20) {
            HStack(spacing: 18) {
                Button { showLyrics.toggle() } label: {
                    Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: GlassControl.glassIcon, height: GlassControl.glassIcon)
                }
                .glassIconButton()
                .accessibilityLabel("Lyrics")
                .accessibilityAddTraits(showLyrics ? .isSelected : [])
                Spacer()
                HStack(spacing: 12) {
                    AirPlayGlassButton()
                    CastGlassButton()
                }
                Spacer()
                Button { showQueue = true } label: { Image(systemName: "list.bullet").frame(width: GlassControl.glassIcon, height: GlassControl.glassIcon) }
                    .glassIconButton()
                    .accessibilityLabel("Queue")
            }
        }
        .font(KodaFont.title3)
        .sensoryFeedback(.selection, trigger: showLyrics)
        // The same side inset as the header, so the corner buttons line up top and bottom.
        .padding(.horizontal, Spacing.l).padding(.bottom, Spacing.s)
    }
}

// MARK: Shared pieces

struct PlayerBackground: View {
    var style: PlayerStyle
    /// Draws the ambient field even when the Ambient Background setting is off (a custom layout chose it).
    var forced = false
    @Environment(MusicPlayer.self) private var player
    @Environment(ArtworkTint.self) private var tint
    @AppStorage("ambientBackground") private var ambient = true
    @AppStorage(LivingBackgroundSetting.key) private var living = true
    @Environment(\.playerMiniature) private var miniature

    var body: some View {
        ZStack {
            Color(.systemBackground)
            if living && (ambient || forced) && style != .canvas {
                LivingBackground(miniature: miniature)
            } else if ambient || forced || style == .canvas {
                Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 0)
                    .scaleEffect(style == .canvas ? 1.1 : 1.6)
                    .blur(radius: style == .canvas ? 18 : 70)
                    .opacity(style == .canvas ? 0.9 : 0.55)
                LinearGradient(colors: [(tint.colors.first ?? .accentColor).opacity(0.35), Color(.systemBackground).opacity(style == .canvas ? 0.25 : 0.7)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .ignoresSafeArea()
    }
}

struct ArtworkGestures: ViewModifier {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    func body(content: Content) -> some View {
        content
            .overlay {
                // Back on the left and forward on the right in Arabic too, like the seek bar and the
                // controls under it (and the custom player's cover): in a right-to-left stack the
                // right half rewound.
                HStack(spacing: 0) {
                    Color.clear.contentShape(Rectangle()).onTapGesture(count: 2) { player.skip(by: -10) }
                    Color.clear.contentShape(Rectangle()).onTapGesture(count: 2) { player.skip(by: 10) }
                }
                .environment(\.layoutDirection, .leftToRight)
            }
            .onLongPressGesture(minimumDuration: 0.5) { onLongPress() }
            .accessibilityHint("Double-tap either side to seek. Long-press to change the player style.")
    }
}

struct TitleBlock: View {
    var alignment: HorizontalAlignment = .leading
    var titleFont: Font = KodaFont.title2
    /// Off where Like is a block of its own (the Custom player).
    var showsLike = true
    var showsArtist = true
    @State private var likeTaps = 0
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app

    var body: some View {
        HStack(alignment: .center) {
            VStack(alignment: alignment, spacing: 4) {
                Text(player.current?.title ?? "").font(titleFont).lineLimit(2)
                if showsArtist {
                Button {
                    if let id = player.current?.artistId { app.navigate(.artist(id)) }
                } label: {
                    Text(player.current?.artist ?? "").font(KodaFont.title3).foregroundStyle(.secondary).lineLimit(1)
                }
                .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
            if showsLike, let song = player.current {
                Button { likeTaps += 1; library.toggleLike(song) } label: {
                    Image(systemName: library.isLiked(song) ? "heart.fill" : "heart")
                        .font(KodaFont.title2).foregroundStyle(library.isLiked(song) ? .pink : .primary)
                        .symbolEffect(.bounce, value: library.isLiked(song))
                        .frame(width: GlassControl.glassIcon, height: GlassControl.glassIcon)
                }
                .glassIconButton()
                .sensoryFeedback(.impact(weight: .light), trigger: likeTaps)
                .accessibilityLabel(library.isLiked(song) ? "Remove from Liked" : "Like")
            }
        }
    }
}

struct SeekBar: View {
    var showsTimes = true
    @Environment(MusicPlayer.self) private var player
    @State private var dragging: Double?

    var body: some View {
        let duration = max(player.duration, 1)
        let value = dragging ?? player.currentTime
        VStack(spacing: 6) {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.15))
                    Capsule().fill(.primary).frame(width: max(0, geo.size.width * min(value / duration, 1)))
                }
                .frame(height: dragging == nil ? 6 : 10)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        guard geo.size.width > 0 else { return }
                        dragging = min(max(0, g.location.x / geo.size.width), 1) * duration
                    }
                    .onEnded { _ in if let d = dragging { player.seek(to: d) }; dragging = nil })
                .animation(.spring(duration: 0.25), value: dragging == nil)
            }
            .frame(height: 22)
            if showsTimes {
            HStack {
                Text(value.formattedDuration)
                Spacer()
                Text(verbatim: LocaleDigits.remaining({ let left = max(0, duration - value); return left.isFinite ? Int(left) : 0 }()))
            }
            .font(KodaFont.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .onChange(of: player.current?.id) { _, _ in dragging = nil }
    }
}

struct PlayerControls: View {
    var compact = false
    @Environment(MusicPlayer.self) private var player
    /// Bumped by the listener's own taps, so remote commands and song changes don't buzz the phone.
    @State private var playTaps = 0
    @State private var skipTaps = 0

    var body: some View {
        GlassEffectContainer(spacing: 24) {
            HStack(spacing: 0) {
                Button { player.toggleShuffle() } label: {
                    Image(systemName: "shuffle").foregroundStyle(player.shuffle ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary)).frame(width: 36, height: 44)
                }
                .accessibilityLabel("Shuffle")
                .accessibilityValue(player.shuffle ? Text("On") : Text("Off"))
                Spacer()
                Button { skipTaps += 1; player.previous() } label: { Image(systemName: "backward.fill").font(KodaFont.title2).frame(width: 42, height: 42) }
                    .glassIconButton()
                    .accessibilityLabel("Previous")
                Spacer()
                Button { playTaps += 1; player.togglePlay() } label: {
                    ZStack {
                        if player.isLoading { ProgressView().controlSize(.large).tint(.white) }
                        else {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: compact ? 26 : 32)).contentTransition(.symbolEffect(.replace))
                        }
                    }
                    .frame(width: compact ? 52 : 64, height: compact ? 52 : 64)
                }
                .buttonStyle(.glassProminent).buttonBorderShape(.circle)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
                Spacer()
                Button { skipTaps += 1; player.next() } label: { Image(systemName: "forward.fill").font(KodaFont.title2).frame(width: 42, height: 42) }
                    .glassIconButton()
                    .accessibilityLabel("Next")
                Spacer()
                Button { player.cycleRepeat() } label: {
                    Image(systemName: player.repeatMode.icon).contentTransition(.symbolEffect(.replace)).foregroundStyle(player.repeatMode == .off ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint)).frame(width: 36, height: 44)
                }
                .accessibilityLabel("Repeat")
                .accessibilityValue(repeatValue)
            }
        }
        .buttonStyle(.plain)
        .font(KodaFont.title3)
        .animation(Motion.select, value: player.shuffle)
        .animation(Motion.select, value: player.repeatMode)
        .sensoryFeedback(.impact(weight: .medium), trigger: playTaps)
        .sensoryFeedback(.impact(weight: .light), trigger: skipTaps)
        .sensoryFeedback(.selection, trigger: player.shuffle)
        .sensoryFeedback(.selection, trigger: player.repeatMode)
        .environment(\.layoutDirection, .leftToRight)
    }

    private var repeatValue: Text {
        switch player.repeatMode {
        case .off: Text("Off")
        case .one: Text("Repeat One")
        case .all: Text("Repeat All")
        }
    }
}

/// The AirPlay route picker in the same round glass as the player's other buttons: the same outer
/// size as a `.glass` circle button with a 44pt glyph frame, and a primary glyph.
struct AirPlayGlassButton: View {
    var body: some View {
        AirPlayButton()
            .frame(width: GlassControl.glassIcon, height: GlassControl.glassIcon)
            .padding(6)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("AirPlay")
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.prioritizesVideoDevices = false
        v.tintColor = .label
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

/// "Playing from" and the album or the queue, over the middle of the player's top bar.
struct PlayingFromLabel: View {
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        VStack(spacing: 0) {
            Text("PLAYING FROM").font(KodaFont.sans(11, .bold, .caption2)).foregroundStyle(.secondary)
            Text(player.current?.album ?? (player.radioEnabled ? String(localized: "Radio") : String(localized: "Queue"))).font(KodaFont.sans(13, .bold, .footnote)).lineLimit(1)
        }
        .padding(.horizontal, Spacing.xs)
        .accessibilityElement(children: .combine)
    }
}

/// The player's menu. The label is the round glass button of the built-in players unless a custom
/// layout's Options button draws its own.
struct PlayerMenu<MenuLabel: View>: View {
    var onStyle: () -> Void
    var onCustomize: () -> Void = {}
    var onLayouts: () -> Void = {}
    @State private var showSource = false
    @State private var showEqualizer = false
    @ViewBuilder var label: () -> MenuLabel
    @Environment(MusicPlayer.self) private var player
    @Environment(AppState.self) private var app
    @Environment(DownloadManager.self) private var downloads

    var body: some View {
        Menu {
            if let song = player.current {
                Button("Add to Playlist…", systemImage: "text.badge.plus") { app.addToPlaylist = [song] }
                DontPlayAgainButton(song: song)
                // An imported file has nothing to download, no radio and no YouTube link (as in `SongMenuItems`).
                if !song.isLocal, !downloads.isDownloaded(song.id) {
                    Button("Download", systemImage: "arrow.down.circle") { downloads.download([song]) }
                }
                if !song.isLocal {
                    Button("Start Radio", systemImage: "dot.radiowaves.left.and.right") { player.startRadio(from: song) }
                }
                if let id = song.artistId { Button("Go to Artist", systemImage: "music.microphone") { app.navigate(.artist(id)) } }
                if let id = song.albumId { Button("Go to Album", systemImage: "square.stack") { app.navigate(.album(id)) } }
                if !song.isLocal { SongShareMenu(song: song) }
            }
            Divider()
            Button("Playback source", systemImage: "network") { showSource = true }
            Button("Equalizer", systemImage: "slider.horizontal.3") { showEqualizer = true }
            Menu("Playback Speed", systemImage: "gauge.with.dots.needle.67percent") {
                Picker("Speed", selection: Binding(get: { player.rate }, set: { player.rate = $0 })) {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0] as [Float], id: \.self) { Text($0.speedLabel).tag($0) }
                }
            }
            Menu("Sleep Timer", systemImage: player.sleepTimerEnd != nil || player.sleepAtEndOfTrack ? "moon.zzz.fill" : "moon.zzz") {
                SleepTimerItems()
            }
            Button("Player Style…", systemImage: "paintbrush") { onStyle() }
            Button("Customize Player…", systemImage: "square.on.square.dashed") { onCustomize() }
            Button("Player Layouts…", systemImage: "rectangle.stack") { onLayouts() }
        } label: {
            label()
        }
        .sheet(isPresented: $showSource) { PlaybackSourceSheet(mode: .music) }
        .sheet(isPresented: $showEqualizer) {
            NavigationStack {
                EqualizerView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showEqualizer = false }
                        }
                    }
            }
        }
    }
}

extension PlayerMenu where MenuLabel == AnyView {
    init(onStyle: @escaping () -> Void, onCustomize: @escaping () -> Void = {}, onLayouts: @escaping () -> Void = {}) {
        self.onStyle = onStyle
        self.onCustomize = onCustomize
        self.onLayouts = onLayouts
        self.label = {
            AnyView(Image(systemName: "ellipsis").font(KodaFont.headline).frame(width: GlassControl.glassIcon, height: GlassControl.glassIcon))
        }
    }
}

/// The sleep timer's choices, in the player's menu and behind a custom layout's Sleep Timer button.
struct SleepTimerItems: View {
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        ForEach([5, 15, 30, 45, 60, 90], id: \.self) { m in Button("\(m) minutes") { player.setSleepTimer(minutes: m) } }
        Button("End of track") { player.sleepAtEnd() }
        Button("At a Time…", systemImage: "clock") { SleepEndTimePresenter.shared.isPresented = true }
        if let end = player.sleepTimerEnd {
            Text("Stops at \(end.formatted(date: .omitted, time: .shortened))")
        }
        if player.sleepTimerEnd != nil || player.sleepAtEndOfTrack { Button("Turn Off", role: .destructive) { player.setSleepTimer(minutes: nil) } }
    }
}

/// Opens "At a Time…" from a menu, whose own views go away with it: the player screen hosts the sheet.
@MainActor @Observable
final class SleepEndTimePresenter {
    static let shared = SleepEndTimePresenter()
    var isPresented = false
}

/// Sleep Timer › At a Time…: the music stops the next time the clock shows the chosen time.
struct SleepEndTimePicker: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(\.dismiss) private var dismiss
    @State private var time = Date().addingTimeInterval(3600)

    var body: some View {
        NavigationStack {
            VStack(spacing: Spacing.m) {
                DatePicker("Stop playing at", selection: $time, displayedComponents: .hourAndMinute)
                    .datePickerStyle(.wheel)
                    .labelsHidden()
                let end = SleepTimerMath.nextEnd(hour: hour, minute: minute, after: Date())
                Text("Music stops \(end.formatted(.relative(presentation: .named)))")
                    .font(KodaFont.footnote).foregroundStyle(.secondary)
            }
            .padding()
            .navigationTitle("Stop playing at")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Set", systemImage: "checkmark") {
                        player.setSleepTimer(atHour: hour, minute: minute)
                        dismiss()
                    }
                }
            }
        }
    }

    private var hour: Int { Calendar.current.component(.hour, from: time) }
    private var minute: Int { Calendar.current.component(.minute, from: time) }
}

struct StylePicker: View {
    @Binding var selection: String
    var onCustomize: () -> Void = {}
    var onLayouts: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text("Player Style").font(KodaFont.title2)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Spacing.s), count: 3), spacing: Spacing.s) {
                ForEach(PlayerStyle.allCases) { s in
                    let selected = selection == s.rawValue
                    Button { selection = s.rawValue; dismiss() } label: {
                        VStack(spacing: Spacing.xs) {
                            Image(systemName: s.icon).font(KodaFont.title).frame(height: 32)
                            Text(s.title).font(KodaFont.sans(15, .medium, .subheadline)).lineLimit(1).minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity, minHeight: 76)
                        .foregroundStyle(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                        .contentShape(.rect(cornerRadius: Radius.large))
                    }
                    .buttonStyle(.plain)
                    .background(selected ? AnyShapeStyle(.tint.opacity(0.18)) : AnyShapeStyle(.primary.opacity(0.06)), in: .rect(cornerRadius: Radius.large))
                    .overlay(RoundedRectangle(cornerRadius: Radius.large).strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            HStack(spacing: Spacing.s) {
                Button("Customize…", systemImage: "square.on.square.dashed") { dismiss(); onCustomize() }
                    .buttonStyle(.glassProminent)
                Button("Layouts", systemImage: "rectangle.stack") { dismiss(); onLayouts() }
                    .buttonStyle(.glass)
            }
            .font(KodaFont.headline)
        }
        .padding(Spacing.xl)
    }
}

// MARK: Styles

struct ClassicStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 8)
            Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 20)
                .aspectRatio(1, contentMode: .fit)
                .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
                .scaleEffect(player.isPlaying ? 1 : 0.88)
                .animation(.spring(duration: 0.5, bounce: 0.3), value: player.isPlaying)
                .modifier(ArtworkGestures(onLongPress: onLongPress))
                .padding(.horizontal, 28)
            Spacer(minLength: 8)
            VStack(spacing: 18) {
                TitleBlock()
                SeekBar()
                PlayerControls()
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 16)
        }
    }
}

struct HeroStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 0)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .mask(LinearGradient(stops: [.init(color: .black, location: 0.6), .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
                    .modifier(ArtworkGestures(onLongPress: onLongPress))
            }
            .ignoresSafeArea(edges: .horizontal)
            VStack(spacing: 18) {
                TitleBlock(titleFont: KodaFont.display(34, .black, .largeTitle))
                SeekBar()
                PlayerControls()
            }
            .padding(.horizontal, 24).padding(.bottom, 16)
        }
    }
}

struct EditorialStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(player.current?.title ?? "")
                .font(KodaFont.display(54, .black, .largeTitle))
                .lineLimit(3).minimumScaleFactor(0.5)
                // Laid out before the artwork row, so a long title shrinks to fit instead of being cut off
                // when the row below gets taller (the serif artist line is taller than the old italic one).
                .layoutPriority(1)
                .padding(.top, 20)
            HStack(alignment: .bottom, spacing: 16) {
                Artwork(url: player.current?.artwork, cornerRadius: 4)
                    .frame(width: 150, height: 150)
                    .modifier(ArtworkGestures(onLongPress: onLongPress))
                VStack(alignment: .leading, spacing: 6) {
                    Text("BY").font(KodaFont.sans(12, .bold, .caption)).foregroundStyle(.secondary).kerning(2)
                    Text(player.current?.artist ?? "").font(KodaFont.display(22, .medium, .title2)).lineLimit(2)
                    if let album = player.current?.album {
                        Text(album.uppercased()).font(KodaFont.sans(12, .bold, .caption)).foregroundStyle(.secondary).kerning(1.5).lineLimit(1)
                    }
                }
            }
            Rectangle().fill(.primary).frame(height: 2)
            Spacer()
            SeekBar()
            PlayerControls()
                .padding(.bottom, 16)
        }
        .padding(.horizontal, 26)
    }
}

struct CanvasStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        VStack {
            Spacer()
                .contentShape(Rectangle())
                .modifier(ArtworkGestures(onLongPress: onLongPress))
            VStack(spacing: 18) {
                TitleBlock()
                SeekBar()
                PlayerControls()
            }
            .padding(22)
            .glassEffect(.regular, in: .rect(cornerRadius: 34))
            .padding(.horizontal, 14).padding(.bottom, 12)
        }
    }
}

struct BentoStyle: View {
    var onLongPress: () -> Void
    @Binding var showLyrics: Bool
    @Binding var showQueue: Bool
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Artwork(url: player.current?.largeArtwork ?? player.current?.artwork, cornerRadius: 26)
                    .aspectRatio(1, contentMode: .fit)
                    .modifier(ArtworkGestures(onLongPress: onLongPress))
                VStack(spacing: 12) {
                    tile {
                        Button { showQueue = true } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("Up next", systemImage: "list.bullet").font(KodaFont.sans(12, .bold, .caption)).foregroundStyle(.secondary)
                                Text(player.upNext.first?.title ?? String(localized: "Radio")).font(KodaFont.sans(15, .bold, .subheadline)).lineLimit(2)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }.buttonStyle(.plain)
                    }
                    tile {
                        Button { showLyrics = true } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("Lyrics", systemImage: "quote.bubble").font(KodaFont.sans(12, .bold, .caption)).foregroundStyle(.secondary)
                                Text("Tap to sing along").font(KodaFont.sans(15, .bold, .subheadline))
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        }.buttonStyle(.plain)
                    }
                }
                .frame(width: 130)
            }
            tile { TitleBlock() }.frame(height: 100)
            tile { SeekBar() }.frame(height: 76)
            tile { PlayerControls(compact: true) }.frame(height: 100)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func tile<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        content().padding(14).frame(maxWidth: .infinity, maxHeight: .infinity)
            .glassEffect(.regular, in: .rect(cornerRadius: 26))
    }
}

struct DialStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        VStack(spacing: 22) {
            Spacer(minLength: 0)
            ZStack {
                Circle().stroke(.primary.opacity(0.12), lineWidth: 8)
                DialProgress()
                TimelineView(.animation(paused: !player.isPlaying)) { context in
                    Artwork(url: player.current?.artwork, cornerRadius: 1000)
                        .overlay(Circle().fill(Color(.systemBackground)).frame(width: 36, height: 36))
                        .rotationEffect(.degrees(player.isPlaying ? context.date.timeIntervalSinceReferenceDate * 20 : 0))
                        .padding(18)
                }
                .modifier(ArtworkGestures(onLongPress: onLongPress))
            }
            .aspectRatio(1, contentMode: .fit)
            .padding(.horizontal, 36)
            Spacer(minLength: 0)
            TitleBlock(alignment: .center)
            DialTimes()
            PlayerControls().padding(.bottom, 16)
        }
        .padding(.horizontal, 26)
    }
}

/// The dial's ring and times read the play position on their own, so the rest of the Dial style
/// (the spinning artwork, the title, the controls) doesn't redraw four times a second.
struct DialProgress: View {
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        Circle().trim(from: 0, to: player.duration > 0 ? player.currentTime / player.duration : 0)
            .stroke(.tint, style: StrokeStyle(lineWidth: 8, lineCap: .round))
            .rotationEffect(.degrees(-90))
            .animation(.linear(duration: 0.25), value: player.currentTime)
    }
}

struct DialTimes: View {
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        HStack {
            Text(player.currentTime.formattedDuration)
            Spacer()
            Text(player.duration.formattedDuration)
        }
        .font(KodaFont.callout.monospacedDigit()).foregroundStyle(.secondary)
    }
}

// MARK: Gesture, Sticker, Morph

/// A big card to swipe through the queue, and little else in the way of it.
struct GestureStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 4)
            GestureCardArtwork()
                .onLongPressGesture(minimumDuration: 0.5) { onLongPress() }
                .padding(.horizontal, 24)
            TitleBlock(alignment: .center, showsLike: false)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            SeekBar().padding(.horizontal, 28)
            SoloTransport(height: 80).frame(height: 84).padding(.horizontal, 24).padding(.bottom, 12)
        }
    }
}

/// A die-cut cover, a big rounded title and toy-like controls.
struct StickerStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        VStack(spacing: 18) {
            Spacer(minLength: 4)
            StickerArtwork()
                .modifier(ArtworkGestures(onLongPress: onLongPress))
                .padding(.horizontal, 40)
            LayoutTitleView(block: { var b = LayoutBlock(kind: .title, x: 0, y: 0, width: 1, height: 0.1); b.skin = .sticker; b.align = .center; b.textSize = .large; return b }())
                .padding(.horizontal, 24)
            SeekBar().padding(.horizontal, 28)
            StickerTransport(height: 92).frame(height: 96).padding(.horizontal, 24).padding(.bottom, 12)
        }
    }
}

/// A living shape that turns while the song plays.
struct MorphStyle: View {
    var onLongPress: () -> Void
    @Environment(MusicPlayer.self) private var player
    var body: some View {
        VStack(spacing: 20) {
            Spacer(minLength: 4)
            MorphArtwork()
                .modifier(ArtworkGestures(onLongPress: onLongPress))
                .padding(.horizontal, 44)
            Spacer(minLength: 4)
            TitleBlock(alignment: .center)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            SeekBar().padding(.horizontal, 36)
            SoloTransport(height: 88).frame(height: 92).padding(.horizontal, 24).padding(.bottom, 12)
        }
    }
}
