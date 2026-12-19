import SwiftUI
import AVKit
import SafariServices

struct SystemVideoPlayer: UIViewControllerRepresentable {
    var player: AVPlayer
    /// A one-finger, mostly vertical pan down the inline video: its downward distance while it moves,
    /// then its distance and speed when it ends (or cancels, as 0). AVKit's own gestures (tap for the
    /// controls, scrubbing, pinch) run alongside it, and it never starts in fullscreen.
    var onPullDown: ((CGFloat) -> Void)? = nil
    var onPullDownEnded: ((_ distance: CGFloat, _ velocity: CGFloat) -> Void)? = nil

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        let pip = UserDefaults.standard.object(forKey: "pictureInPicture") as? Bool ?? true
        vc.allowsPictureInPicturePlayback = pip
        vc.canStartPictureInPictureAutomaticallyFromInline = pip
        // VideoPlayerModel publishes Now Playing itself, and only while the video owns it.
        vc.updatesNowPlayingInfoCenter = false
        vc.delegate = context.coordinator
        vc.speeds = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2].map { AVPlaybackSpeed(rate: $0, localizedName: $0.speedLabel) }
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.exitsFullScreenWhenPlaybackEnds = true
        // Captions live in the content overlay so they show inline, in fullscreen and on rotation.
        if let overlay = vc.contentOverlayView {
            // Smooth motion's frames sit at the bottom of the overlay, under the captions. Hidden (and
            // drawing nothing) unless it is on and running.
            let smooth = SmoothMotionController(player: player, playerController: vc)
            smooth.view.frame = overlay.bounds
            smooth.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.insertSubview(smooth.view, at: 0)
            context.coordinator.smoothMotion = smooth
            let host = UIHostingController(rootView: CaptionOverlay().environment(VideoPlayerModel.shared))
            host.view.backgroundColor = .clear
            host.view.isUserInteractionEnabled = false
            host.view.translatesAutoresizingMaskIntoConstraints = false
            overlay.addSubview(host.view)
            NSLayoutConstraint.activate([
                host.view.leadingAnchor.constraint(equalTo: overlay.leadingAnchor),
                host.view.trailingAnchor.constraint(equalTo: overlay.trailingAnchor),
                host.view.topAnchor.constraint(equalTo: overlay.topAnchor),
                host.view.bottomAnchor.constraint(equalTo: overlay.bottomAnchor),
            ])
            context.coordinator.host = host
        }
        let pan = UIPanGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.pan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        vc.view.addGestureRecognizer(pan)
        context.coordinator.onPullDown = onPullDown
        context.coordinator.onPullDownEnded = onPullDownEnded
        context.coordinator.watchAppState(vc, player: player)
        return vc
    }
    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        context.coordinator.onPullDown = onPullDown
        context.coordinator.onPullDownEnded = onPullDownEnded
        // Keep the coordinator on the current player, and don't undo the background detach here:
        // SwiftUI can update the view while the app is in the background.
        context.coordinator.watchAppState(vc, player: player)
        if !context.coordinator.isDetached, vc.player !== player { vc.player = player }
        if let smooth = context.coordinator.smoothMotion, smooth.player !== player { smooth.player = player }
        let pip = UserDefaults.standard.object(forKey: "pictureInPicture") as? Bool ?? true
        if vc.allowsPictureInPicturePlayback != pip {
            vc.allowsPictureInPicturePlayback = pip
            vc.canStartPictureInPictureAutomaticallyFromInline = pip
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate, UIGestureRecognizerDelegate {
        var host: UIViewController?
        var smoothMotion: SmoothMotionController?
        var onPullDown: ((CGFloat) -> Void)?
        var onPullDownEnded: ((CGFloat, CGFloat) -> Void)?
        private var isFullScreen = false
        private weak var controller: AVPlayerViewController?
        private var player: AVPlayer?
        /// The player was taken off the controller when the app went to the background.
        private(set) var isDetached = false
        private var observers: [NSObjectProtocol] = []

        /// Back from the background, the picture stayed frozen while the sound went on: the player view
        /// loses its video output when the app leaves (audio keeps playing in the background), and AVKit
        /// doesn't always reconnect it. Detach the player while in the background (unless Picture in
        /// Picture holds it), reattach on return, and seek to the current time so a fresh frame draws.
        ///
        /// This follows the window scene that shows the video, not the app: with CarPlay connected the
        /// app stays in the foreground on the car's screen when the iPhone locks (and on iPad another
        /// window can keep it there), so the app-wide notifications never came and the picture was
        /// black after unlocking.
        func watchAppState(_ vc: AVPlayerViewController, player: AVPlayer) {
            controller = vc
            self.player = player
            guard observers.isEmpty else { return }
            let center = NotificationCenter.default
            // The F key: AVKit has no public call for its full-screen button, so this uses the
            // controller's own (checked before use; nothing happens on a system without it).
            observers.append(center.addObserver(forName: .kodaToggleVideoFullScreen, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let vc = self.controller, vc.viewIfLoaded?.window != nil else { return }
                    let name = self.isFullScreen ? "exitFullScreenAnimated:completionHandler:" : "enterFullScreenAnimated:completionHandler:"
                    let selector = NSSelectorFromString(name)
                    guard vc.responds(to: selector) else { return }
                    typealias Toggle = @convention(c) (AnyObject, Selector, Bool, AnyObject?) -> Void
                    let toggle = unsafeBitCast(vc.method(for: selector), to: Toggle.self)
                    toggle(vc, selector, true, nil)
                }
            })
            observers.append(center.addObserver(forName: UIScene.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] note in
                let scene = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let vc = self.controller, self.isOwnScene(scene),
                          !VideoPlayerModel.shared.isPictureInPictureActive else { return }
                    vc.player = nil
                    self.isDetached = true
                    self.smoothMotion?.setSuspended(true)
                }
            })
            for name in [UIScene.willEnterForegroundNotification, UIScene.didActivateNotification] {
                observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                    let scene = (note.object as AnyObject?).map(ObjectIdentifier.init)
                    MainActor.assumeIsolated {
                        guard let self, self.isOwnScene(scene) else { return }
                        self.reattach()
                    }
                })
            }
        }

        /// The scene a notification is about is the window scene showing this player (or, before the
        /// view is in a window, any window scene, never the CarPlay one).
        @MainActor private func isOwnScene(_ scene: ObjectIdentifier?) -> Bool {
            guard let scene else { return false }
            if let own = controller?.viewIfLoaded?.window?.windowScene { return ObjectIdentifier(own) == scene }
            return UIApplication.shared.connectedScenes.contains { ObjectIdentifier($0) == scene && $0 is UIWindowScene }
        }

        @MainActor private func reattach() {
            // Both foreground notifications arrive on return, and didBecomeActive also follows a
            // Control Center or notification pull-down: reattach and seek once, after a real detach.
            guard isDetached, let vc = controller, let player else { return }
            isDetached = false
            smoothMotion?.setSuspended(false)
            if vc.player !== player { vc.player = player }
            guard let item = player.currentItem, item.status == .readyToPlay else { return }
            let now = player.currentTime()
            guard now.isValid, now.seconds.isFinite else { return }
            let wasPlaying = player.timeControlStatus != .paused
            player.seek(to: now, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                if wasPlaying { Task { @MainActor in if player.rate == 0 { player.play() } } }
            }
        }

        isolated deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        @objc func pan(_ pan: UIPanGestureRecognizer) {
            // Window coordinates: the video itself moves with the finger.
            let space = pan.view?.window
            let distance = max(0, pan.translation(in: space).y)
            switch pan.state {
            case .changed: onPullDown?(distance)
            case .ended: onPullDownEnded?(distance, pan.velocity(in: space).y)
            case .cancelled, .failed: onPullDownEnded?(0, 0)
            default: break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer, onPullDown != nil, !isFullScreen,
                  !VideoPlayerModel.shared.isPictureInPictureActive else { return false }
            let v = pan.velocity(in: pan.view)
            // Down, and clearly more down than sideways, so scrubbing and horizontal swipes stay AVKit's.
            return v.y > 0 && v.y > abs(v.x) * 1.5
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willBeginFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
            isFullScreen = true
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  willEndFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.isFullScreen = false }
        }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) {
            VideoPlayerModel.shared.isPictureInPictureActive = true
        }

        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) {
            VideoPlayerModel.shared.isPictureInPictureActive = false
        }

        /// "Will start" is followed by this instead of "did stop" when the floating window couldn't
        /// open (another app's Picture in Picture, a call). Without it the flag stayed on for good:
        /// the player was never detached in the background again, so the picture came back black
        /// after the next lock and unlock, and the pull-down on the video stopped working.
        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  failedToStartPictureInPictureWithError error: any Error) {
            VideoPlayerModel.shared.isPictureInPictureActive = false
        }

        func playerViewController(_ playerViewController: AVPlayerViewController,
                                  restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            // Back from the floating window: bring the watch page back if it was minimized.
            VideoPlayerModel.shared.isPresented = true
            completionHandler(true)
        }
    }
}

/// Subtitles drawn over the video, in the style of the system captions.
struct CaptionOverlay: View {
    @Environment(VideoPlayerModel.self) private var model
    @AppStorage("captionScale") private var scale: Double = 1
    @AppStorage("captionBackground") private var background = true

    var body: some View {
        GeometryReader { geo in
            VStack {
                Spacer()
                if let text = model.currentCaption {
                    Text(text)
                        .font(KodaFont.sans(max(13, geo.size.width / 34) * scale, .bold, .body))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .shadow(color: .black, radius: background ? 0 : 3)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(background ? AnyShapeStyle(.black.opacity(0.62)) : AnyShapeStyle(.clear), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.bottom, geo.size.height * 0.08)
                        .padding(.horizontal, 24)
                        .transition(.opacity)
                        .id(text)
                }
            }
            .frame(maxWidth: .infinity)
            .animation(.easeOut(duration: 0.12), value: model.currentCaption)
        }
    }
}

/// Audio-language and subtitle choices for the playing video.
struct TrackMenus: View {
    @Environment(VideoPlayerModel.self) private var model
    @AppStorage("captionScale") private var scale: Double = 1
    @AppStorage("captionBackground") private var background = true

    var body: some View {
        if model.audioTracks.count > 1 {
            Menu {
                Picker("Audio track", selection: Binding(get: { model.selectedAudio }, set: { if let t = $0 { model.selectAudio(t) } })) {
                    ForEach(model.audioTracks) { t in
                        Text(t.isOriginal ? String(localized: "\(t.name) (Original)") : t.isDubbed ? String(localized: "\(t.name) (Dubbed)") : t.name).tag(Optional(t))
                    }
                }
            } label: {
                Image(systemName: model.selectedAudio?.isOriginal == false ? "waveform.badge.mic" : "waveform").frame(width: 40, height: 40)
            }
            .glassIconButton()
            .accessibilityLabel("Audio track")
        }
        if !model.captionTracks.isEmpty {
            Menu {
                Picker("Subtitles", selection: Binding(get: { model.selectedCaption }, set: { model.selectCaption($0) })) {
                    Text("Off").tag(CaptionTrack?.none)
                    ForEach(model.captionTracks) { t in
                        Text(t.isAutoGenerated ? String(localized: "\(t.name) (auto-generated)") : t.name).tag(Optional(t))
                    }
                }
                Section("Subtitle style") {
                    Picker("Size", selection: $scale) {
                        Text("Small").tag(0.8); Text("Medium").tag(1.0); Text("Large").tag(1.3); Text("Extra large").tag(1.6)
                    }
                    Toggle("Background", isOn: $background)
                }
            } label: {
                Image(systemName: model.selectedCaption == nil ? "captions.bubble" : "captions.bubble.fill").frame(width: 40, height: 40)
            }
            .glassIconButton()
            .accessibilityLabel("Subtitles")
        }
    }
}

private struct YouTubeWatchPage: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct WatchView: View {
    @Binding var pendingVideoSearch: String?
    @StoredVideoTheme private var theme
    @Environment(VideoPlayerModel.self) private var model
    @Environment(LibraryStore.self) private var library
    @AppStorage(HideShorts.key) private var hideShorts = false
    @Environment(AppState.self) private var app
    @Environment(CastManager.self) private var cast
    @State private var showComments = false
    @State private var verificationSignIn = false
    @State private var showOfficialPlayer = false
    @State private var showSource = false
    @State private var showTranscript = false
    @State private var showDescription = false
    @State private var showChat = false
    @State private var sidePanel = SidePanel.related
    @State private var width: CGFloat = 0
    /// How far the page is pulled down by a drag on the video or the top bar (see `pullEnded`).
    @State private var pull: CGFloat = 0
    /// True while the top bar is being dragged. A drag the system cancels (a call, Control Center,
    /// a sheet taking the touch) never calls `onEnded`, and the page stayed pulled down and shrunk;
    /// this resetting is what notices.
    @GestureState private var draggingBar = false
    /// A top-bar drag moved the page and `onEnded` hasn't settled it yet.
    @State private var barPulling = false
    @Environment(\.horizontalSizeClass) private var sizeClass

    enum SidePanel: Hashable { case related, comments }

    /// Side by side (video and details on the leading side, related or comments on the trailing side)
    /// when the window is wide enough: iPad landscape and large windows. iPhone keeps the stacked page.
    private var isWide: Bool { UIUserInterfaceIdiom.allowsWideLayout(sizeClass) && width >= 960 }

    var body: some View {
        VStack(spacing: 0) {
            if model.removedTitle == nil {
                topBar
            } else {
                HStack {
                    Spacer()
                    Button { model.close() } label: {
                        Image(systemName: "xmark").frame(width: 40, height: 40)
                    }
                    .glassIconButton()
                    .accessibilityLabel("Close")
                }.padding(.horizontal)
            }
            if let title = model.removedTitle {
                ContentUnavailableView {
                    Label("Video removed", systemImage: "video.slash")
                } description: {
                    Text("The uploader removed this video.")
                    if !title.isEmpty { Text(title).lineLimit(3) }
                } actions: {
                    Button {
                        pendingVideoSearch = title
                        model.close()
                    } label: {
                        Label("Search YouTube", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    if !model.userQueue.isEmpty {
                        Button("Play next") { model.playNext() }
                    }
                }
            } else if isWide {
                HStack(alignment: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        videoSurface
                            .clipShape(RoundedRectangle(cornerRadius: 18))
                            .padding(.horizontal)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                details
                                if !model.chapters.isEmpty { chapters }
                            }
                            .padding()
                        }
                    }
                    .frame(maxWidth: .infinity)
                    sideColumn
                        .frame(width: min(420, width * 0.36))
                        .overlay { chatPanel }
                }
            } else {
                videoSurface
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        details
                        if !model.chapters.isEmpty { chapters }
                        upNextAndRelated
                    }
                    .padding()
                }
                .readableContentWidth(820)
                .overlay { chatPanel }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .background(theme.isClassic ? ClassicPalette.background : Color(.systemBackground))
        // Follows the finger, shrinking and fading a little, like a sheet pulled down.
        .clipShape(RoundedRectangle(cornerRadius: pull > 0 ? 36 : 0, style: .continuous))
        .scaleEffect(1 - min(pull / 1500, 0.1), anchor: .top)
        .offset(y: pull)
        .opacity(1 - min(pull / 1000, 0.3))
        .onAppear { pull = 0 }
        .onChange(of: draggingBar) { _, dragging in
            guard !dragging else { return }
            // Checked a moment later, whichever SwiftUI reports first: after `onEnded` the page has
            // already sprung back or gone; after a cancel it springs back here.
            Task { @MainActor in
                guard barPulling else { return }
                barPulling = false
                pullEnded(0, velocity: 0)
            }
        }
        .sheet(isPresented: $showComments) {
            if let token = model.details?.commentsToken { CommentsView(token: token, count: model.details?.commentCount) }
        }
        .sheet(isPresented: $showDescription) { descriptionSheet }
        .sheet(isPresented: $showSource) { PlaybackSourceSheet(mode: .video) }
        .sheet(isPresented: $showTranscript) { TranscriptView() }
        .sheet(isPresented: Binding(get: { PictureAdjustState.shared.isPresented }, set: { PictureAdjustState.shared.isPresented = $0 })) {
            PictureAdjustSheet()
        }
        .onChange(of: model.current?.id) {
            // A new video: its chat isn't the old one's, and its comments start on Related.
            sidePanel = .related
            showChat = false
        }
        .onChange(of: model.details?.commentsToken) { _, token in
            // The sheet stays up across a video change; without a token it would be blank.
            if token == nil { showComments = false }
        }
        .toastOverlay()
        .videoThemeRoot(theme)
    }

    /// Live chat covers the area under the player, or the side column on wide windows.
    @ViewBuilder private var chatPanel: some View {
        if showChat, let chat = model.details?.liveChat {
            LiveChatPanel(source: chat) { showChat = false }
        }
    }

    private var topBar: some View {
        @Bindable var model = model
        // Six round buttons: explicit tight spacing so the bar fits an iPhone's width.
        return HStack(spacing: sizeClass == .regular ? 8 : 4) {
            Button { model.isPresented = false } label: { Image(systemName: "chevron.down").font(theme.font.headline).frame(width: 40, height: 40) }
                .glassIconButton()
                .accessibilityLabel("Minimize")
            Spacer()
            TrackMenus()
            if sizeClass == .regular {
                PictureMenu()
                CastButton()
                    .frame(width: 40, height: 40)
                    .padding(6)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .accessibilityLabel("Cast")
            }
            Menu {
                Picker("Quality", selection: $model.quality) { ForEach(VideoQualityCap.allCases) { Text($0.title).tag($0) } }
                SmoothMotionMenuToggle()
                Section {
                    Button("Playback source", systemImage: "network") { showSource = true }
                    Button("Search transcript", systemImage: "text.magnifyingglass") { showTranscript = true }
                }
                if sizeClass != .regular {
                    PictureMenu(submenu: true)
                    // No room for a seventh button on an iPhone: Cast is in this menu.
                    Section { CastMenuItems() }
                }
            } label: {
                // iPad shows the quality name; iPhone an icon, with Picture inside this menu.
                if sizeClass == .regular {
                    Label(model.quality.title, systemImage: "slider.horizontal.3").font(theme.font.sans(15, .bold, .subheadline)).lineLimit(1).fixedSize()
                } else {
                    // Tinted while casting, so the state shows without opening the menu.
                    Image(systemName: cast.isConnected ? "tv" : "slider.horizontal.3").font(theme.font.headline).frame(width: 40, height: 40)
                        .foregroundStyle(cast.isConnected ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                }
            }
            .buttonStyle(.glass)
            .buttonBorderShape(sizeClass == .regular ? .capsule : .circle)
            .tint(.primary)
            .accessibilityLabel(Text("Quality"))
            Button { model.close() } label: { Image(systemName: "xmark").font(theme.font.headline).frame(width: 40, height: 40) }
                .glassIconButton()
                .accessibilityLabel("Close")
        }
        .padding(.horizontal, sizeClass == .regular ? 16 : 10).padding(.bottom, 8)
        .contentShape(Rectangle())
        // Pulling the bar down minimizes too; taps still reach its buttons.
        .gesture(DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($draggingBar) { _, dragging, _ in dragging = true }
            .onChanged { v in
                guard pull > 0 || (v.translation.height > 0 && v.translation.height > abs(v.translation.width) * 1.5) else { return }
                if !barPulling { barPulling = true }
                pull = max(0, v.translation.height)
            }
            .onEnded { v in
                guard barPulling else { return }
                barPulling = false
                pullEnded(max(0, v.translation.height), velocity: v.velocity.height)
            })
    }

    /// Past a third of the way, or flicked down, the page minimizes to the mini player (as the chevron
    /// does; playback carries on). Otherwise it springs back.
    private func pullEnded(_ distance: CGFloat, velocity: CGFloat) {
        if distance > 140 || (distance > 40 && velocity > 900) {
            model.isPresented = false
        } else {
            withAnimation(.spring(duration: 0.35, bounce: 0.2)) { pull = 0 }
        }
    }

    private var videoSurface: some View {
        ZStack {
            Color.black
            SystemVideoPlayer(player: model.player,
                              onPullDown: { pull = $0 },
                              onPullDownEnded: { pullEnded($0, velocity: $1) })
                .pictureFilter()
            if model.isCasting { CastingVideoOverlay() }
            if model.isLoading { ProgressView().tint(.white).controlSize(.large) }
            if let e = model.errorMessage {
                VStack(spacing: 10) {
                    if !model.requiresVerification {
                        Image(systemName: "exclamationmark.triangle.fill").font(theme.font.largeTitle)
                    }
                    Text(e).multilineTextAlignment(.center).font(theme.font.callout)
                    if let video = model.current {
                        HStack {
                            if model.requiresVerification, let url = PlaybackVerification.watchURL(video.id) {
                                Button("YouTube player") { showOfficialPlayer = true }
                                    .buttonStyle(.glassProminent).tint(.red)
                                    .fullScreenCover(isPresented: $showOfficialPlayer) {
                                        YouTubeWatchPage(url: url).ignoresSafeArea()
                                    }
                                Menu {
                                    if !IncognitoMode.isOn {
                                        Button(AccountModel.shared.active == nil ? LocalizedStringKey("Sign in") : LocalizedStringKey("Sign in again")) {
                                            verificationSignIn = true
                                        }
                                    }
                                    Link("Open in YouTube", destination: url)
                                } label: {
                                    Image(systemName: "ellipsis").frame(width: 24, height: 24)
                                }.buttonStyle(.glass).accessibilityLabel("More")
                            }
                            Button("Retry") { model.retry() }.buttonStyle(.glass)
                        }
                    }
                }.foregroundStyle(.white).padding()
                .fullScreenCover(isPresented: $verificationSignIn) {
                    GoogleSignInView { success in
                        verificationSignIn = false
                        if success && model.requiresVerification { model.retry() }
                    }
                }
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .overlay(alignment: .bottomLeading) {
            if let notice = model.skippedNotice {
                Label(notice, systemImage: "forward.end.fill").font(theme.font.sans(12, .bold, .caption))
                    .padding(.horizontal, 10).padding(.vertical, 6).glassEffect(.regular, in: .capsule).padding(10)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut, value: model.skippedNotice)
    }

    @ViewBuilder private var upNextAndRelated: some View {
        if !model.userQueue.isEmpty { VideoQueueSection() }
        if let next = model.autoNext {
            HStack {
                Text("Up next").font(theme.font.headline)
                Spacer()
                Button { model.playNext() } label: { Label("Play", systemImage: "forward.fill") }.buttonStyle(.glass).tint(.primary).controlSize(.small)
            }
            VideoCard(video: next, compact: true)
        }
        // Filtered once, not again for every card.
        let visible = library.filtered(model.details?.related ?? []).withoutShorts(hideShorts)
        if !visible.isEmpty {
            Text("Related").font(theme.font.headline)
            ForEach(visible.filter { $0.id != model.autoNext?.id }) { v in
                VideoCard(video: v, compact: true, queue: visible)
            }
        }
    }

    /// The trailing column of the wide layout.
    private var sideColumn: some View {
        VStack(spacing: 10) {
            if model.details?.commentsToken != nil {
                Picker("Panel", selection: $sidePanel) {
                    Text("Related").tag(SidePanel.related)
                    Text("Comments").tag(SidePanel.comments)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
            }
            if sidePanel == .comments, let token = model.details?.commentsToken {
                CommentsView(token: token, count: model.details?.commentCount)
                    .id(token)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) { upNextAndRelated }
                        .padding(.horizontal)
                        .padding(.bottom)
                }
            }
        }
        .padding(.trailing, 4)
    }

    @ViewBuilder private var details: some View {
        if theme.isClassic { classicInfo } else { info }
    }

    /// Classic's watch-page details: title and meta line, the channel row with a red subscribe pill, a
    /// row of flat action pills, a grey description box and a comments card.
    private var classicInfo: some View {
        let d = model.details
        let video = model.current
        let meta = LocaleDigits.localize([d?.views, d?.date].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  "))
        return VStack(alignment: .leading, spacing: 14) {
            Button { showDescription = true } label: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(d?.title ?? video?.title ?? "").font(.system(.title3, weight: .bold))
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 6) {
                        if !meta.isEmpty { Text(meta).foregroundStyle(.secondary) }
                        Text("more…").fontWeight(.medium)
                    }
                    .font(.caption).lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let channel = d?.channel {
                HStack(spacing: 12) {
                    Button { if !channel.id.isEmpty { app.navigate(.channel(channel.id)) } } label: {
                        HStack(spacing: 12) {
                            Artwork(url: channel.avatar.flatMap(URL.init(string:)), cornerRadius: 18, placeholderIcon: "person.fill").frame(width: 36, height: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(channel.name).font(.system(.subheadline, weight: .semibold)).lineLimit(1)
                                if let s = channel.subscribers { Text(LocaleDigits.localize(s)).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 8)
                    let subscribed = library.isSubscribed(channel.id)
                    Button { library.toggleSubscription(channel) } label: {
                        if subscribed { Label("Subscribed", systemImage: "bell") } else { Text("Subscribe") }
                    }
                    .buttonStyle(ClassicPillStyle(prominent: !subscribed))
                }
            }
            if let video {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        likePill(video, likes: d?.likes)
                        ShareLink(item: URL(string: "https://youtu.be/\(video.id)")!) { Label("Share", systemImage: "arrowshape.turn.up.right") }
                        if !video.isLive && d?.liveChat?.isReplay != false {
                            VideoDownloadButton(video: d.map { var v = video; v.title = $0.title; v.channel = $0.channel.name; v.channelId = $0.channel.id; return v } ?? video)
                        }
                        Button { library.toggleWatchLater(video) } label: {
                            Label("Save", systemImage: library.isInWatchLater(video.id) ? "bookmark.fill" : "bookmark")
                        }
                        if let chat = d?.liveChat {
                            Button { showChat.toggle() } label: {
                                Label(chat.isReplay ? "Chat replay" : "Live chat", systemImage: showChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                            }
                        }
                        Button {
                            MusicPlayer.shared.play([video.asSong], radio: true)
                            model.close()
                        } label: { Label("Listen", systemImage: "headphones") }
                    }
                    .buttonStyle(ClassicPillStyle())
                    .tint(.primary)
                }
                // Scroll to the screen edges instead of clipping at the page's 16pt margin.
                .contentMargins(.horizontal, Spacing.m, for: .scrollContent)
                .padding(.horizontal, -Spacing.m)
            }
            Button { showDescription = true } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if !meta.isEmpty { Text(meta).font(.system(.footnote, weight: .semibold)) }
                    let description = d?.description ?? ""
                    if !description.isEmpty {
                        Text(description).font(.footnote).lineLimit(2).multilineTextAlignment(.leading)
                    }
                    Text("more…").font(.system(.footnote, weight: .semibold))
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(ClassicPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let token = d?.commentsToken {
                Button { if isWide { sidePanel = .comments } else { showComments = true } } label: {
                    CommentsPreviewCard(token: token, count: d?.commentCount)
                }
                .buttonStyle(.plain)
            }
        }
    }

    /// Like with its count, and beside it "Not interested" (the app has no dislike), in one split pill.
    private func likePill(_ video: Video, likes: String?) -> some View {
        let liked = library.isVideoLiked(video.id)
        let hidden = library.data.hiddenVideos.contains(video.id)
        return HStack(spacing: 0) {
            Button { library.toggleVideoLike(video) } label: {
                Label(likes.map { LocaleDigits.localize($0) } ?? String(localized: "Like"), systemImage: liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                    .padding(.leading, 14).padding(.trailing, 12).frame(minHeight: 36).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Like"))
            .accessibilityValue(Text(likes ?? ""))
            Divider().frame(height: 20)
            Button {
                if hidden {
                    library.data.hiddenVideos.removeAll { $0 == video.id }
                } else {
                    library.data.hiddenVideos.append(video.id)
                    if liked { library.toggleVideoLike(video) }
                    app.showToast("Hidden")
                }
            } label: {
                Image(systemName: hidden ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                    .padding(.leading, 12).padding(.trailing, 14).frame(minHeight: 36).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Not Interested"))
        }
        .buttonStyle(.plain)
        .labelStyle(ClassicPillLabel())
        .font(.system(.subheadline, weight: .medium))
        .background(ClassicPalette.surface, in: Capsule())
    }

    private var info: some View {
        let d = model.details
        let video = model.current
        return VStack(alignment: .leading, spacing: 12) {
            Text(d?.title ?? video?.title ?? "").font(theme.font.title3Bold)
            Button { showDescription = true } label: {
                Text(LocaleDigits.localize([d?.views, d?.date].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " • ")) + "  " + String(localized: "more…"))
                    .font(theme.font.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            if let channel = d?.channel {
                HStack(spacing: 10) {
                    Button { if !channel.id.isEmpty { app.navigate(.channel(channel.id)) } } label: {
                        HStack(spacing: 10) {
                            Artwork(url: channel.avatar.flatMap(URL.init(string:)), cornerRadius: 20, placeholderIcon: "person.fill").frame(width: 40, height: 40)
                            VStack(alignment: .leading) {
                                Text(channel.name).font(theme.font.sans(15, .bold, .subheadline))
                                if let s = channel.subscribers { Text(LocaleDigits.localize(s)).font(theme.font.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer()
                    Button(library.isSubscribed(channel.id) ? "Subscribed" : "Subscribe") { library.toggleSubscription(channel) }
                        .buttonStyle(library.isSubscribed(channel.id) ? AnyPrimitiveButtonStyle(.glass) : AnyPrimitiveButtonStyle(.glassProminent))
                }
            }
            if let video {
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            Button { library.toggleVideoLike(video) } label: {
                                Label(d?.likes.map { LocaleDigits.localize($0) } ?? String(localized: "Like"), systemImage: library.isVideoLiked(video.id) ? "hand.thumbsup.fill" : "hand.thumbsup")
                            }
                            Button { library.toggleWatchLater(video) } label: {
                                Label("Save", systemImage: library.isInWatchLater(video.id) ? "bookmark.fill" : "bookmark")
                            }
                            if !video.isLive && d?.liveChat?.isReplay != false {
                                VideoDownloadButton(video: d.map { var v = video; v.title = $0.title; v.channel = $0.channel.name; v.channelId = $0.channel.id; return v } ?? video)
                            }
                            if let chat = d?.liveChat {
                                Button { showChat.toggle() } label: {
                                    Label(chat.isReplay ? "Chat replay" : "Live chat", systemImage: showChat ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
                                }
                            }
                            if d?.commentsToken != nil {
                                Button { if isWide { sidePanel = .comments } else { showComments = true } } label: { Label(d?.commentCount.map { String(localized: "Comments \($0)") } ?? String(localized: "Comments"), systemImage: "text.bubble") }
                            }
                            Button {
                                MusicPlayer.shared.play([video.asSong], radio: true)
                                model.close()
                            } label: { Label("Listen", systemImage: "headphones") }
                            ShareLink(item: URL(string: "https://youtu.be/\(video.id)")!) { Label("Share", systemImage: "square.and.arrow.up") }
                        }
                        .buttonStyle(.glass)
                        .tint(.primary)
                        .font(theme.font.subheadline)
                    }
                }
                // Scroll to the screen edges instead of clipping at the page's 16pt margin.
                .contentMargins(.horizontal, Spacing.m, for: .scrollContent)
                .padding(.horizontal, -Spacing.m)
            }
        }
    }

    private var chapters: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Chapters").font(theme.font.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(model.chapters) { c in
                        Button { model.seek(to: c.time) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(Int(c.time).formattedDuration).font(theme.font.caption.monospacedDigit()).foregroundStyle(.tint)
                                Text(c.title).font(theme.font.sans(12, .medium, .caption)).lineLimit(2).frame(width: 130, alignment: .leading)
                            }
                            .padding(10)
                            .chapterBackground(classic: theme.isClassic)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private var descriptionSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(model.details?.title ?? "").font(theme.font.title3Bold)
                    Text(LocaleDigits.localize([model.details?.views, model.details?.date].compactMap { $0 }.joined(separator: " • "))).font(theme.font.caption).foregroundStyle(.secondary)
                    LinkedText(text: model.details?.description ?? "") { model.seek(to: $0); showDescription = false }
                }
                .padding()
            }
            .navigationTitle("Description").navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}

/// Text with tappable links and timestamps.
struct LinkedText: View {
    @Environment(\.videoTheme) private var theme
    var text: String
    var onTimestamp: (Double) -> Void

    var body: some View {
        Text(attributed)
            .font(theme.font.callout)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                if url.scheme == "koda-seek", let t = Double(url.host ?? "") { onTimestamp(t); return .handled }
                return .systemAction
            })
    }

    // Built once: creating a detector and a regex for every comment on every render is costly.
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let timestampRegex = try? NSRegularExpression(pattern: #"\b(?:\d{1,2}:)?\d{1,2}:\d{2}\b"#)

    private var attributed: AttributedString {
        var result = AttributedString(text)
        let ns = text as NSString
        if let detector = Self.linkDetector {
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                if let r = Range(m.range, in: result), let url = m.url { result[r].link = url; result[r].foregroundColor = .accentColor }
            }
        }
        guard let regex = Self.timestampRegex else { return result }
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if let r = Range(m.range, in: result), let secs = ns.substring(with: m.range).durationSeconds {
                result[r].link = URL(string: "koda-seek://\(secs)")
                result[r].foregroundColor = .accentColor
            }
        }
        return result
    }
}

struct CommentsView: View {
    @StoredVideoTheme private var theme
    var token: String
    var count: String?
    var endpoint = "next"
    @Environment(VideoPlayerModel.self) private var model
    @State private var comments: [Comment] = []
    @State private var next: String?
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                ForEach(comments) { c in
                    HStack(alignment: .top, spacing: 10) {
                        Artwork(url: c.avatar.flatMap(URL.init(string:)), cornerRadius: 16, placeholderIcon: "person.fill").frame(width: 32, height: 32)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(c.author) • \(c.published)").font(theme.font.caption).foregroundStyle(.secondary)
                            LinkedText(text: c.text) { model.seek(to: $0) }
                            HStack(spacing: 14) {
                                if let l = c.likes, !l.isEmpty { Label(l, systemImage: "hand.thumbsup").font(theme.font.caption) }
                                if let r = c.replyCount, !r.isEmpty, r != "0" { Label(r, systemImage: "arrowshape.turn.up.left").font(theme.font.caption) }
                            }
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                if let next, !comments.isEmpty { ProgressView().frame(maxWidth: .infinity).task(id: next) { await more() } }
                if let error { Text(error).foregroundStyle(.secondary) }
            }
            .listStyle(.plain)
            .overlay { if loading && comments.isEmpty { LoadingView() } }
            .navigationTitle(count.map { Text("Comments \($0)") } ?? Text("Comments"))
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        // Keyed by the token: the sheet stays up when the next video starts, and must not keep the
        // old video's comments.
        .task(id: token) {
            comments = []; next = nil; error = nil; loading = true
            do {
                let (c, n) = try await VideoAPI.comments(token: token, endpoint: endpoint)
                comments = c; next = n
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    private func more() async {
        guard let token = next else { return }
        do {
            let (c, n) = try await VideoAPI.comments(token: token, endpoint: endpoint)
            // Another video's comments, or this page already handled: drop it.
            guard next == token else { return }
            let ids = Set(comments.map(\.id))
            let fresh = c.filter { !ids.contains($0.id) }
            comments += fresh
            // A page that adds nothing new would only bring the same spinner back.
            next = n == token || fresh.isEmpty ? nil : n
        } catch {
            // Scrolling the spinner away cancels the request; it should load again when it's back.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            next = nil
        }
    }
}

extension Notification.Name {
    /// Posted by the F keyboard shortcut; the watch page's player enters or leaves full screen.
    static let kodaToggleVideoFullScreen = Notification.Name("koda.toggleVideoFullScreen")
}

/// The first comment under a video, in a grey box that opens the comments (Classic's watch page).
struct CommentsPreviewCard: View {
    var token: String
    var count: String?
    @State private var first: Comment?
    @State private var loadedToken: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Comments").font(.system(.subheadline, weight: .semibold))
                if let count { Text(count).font(.subheadline).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Artwork(url: first?.avatar.flatMap(URL.init(string:)), cornerRadius: 12, placeholderIcon: "person.fill")
                    .frame(width: 24, height: 24)
                // One line always, so the card keeps its height when the comment arrives.
                Text(first?.text ?? " ").font(.footnote).lineLimit(1).multilineTextAlignment(.leading)
                    .redacted(reason: first == nil ? .placeholder : [])
                Spacer(minLength: 0)
            }
        }
        .padding(12)
        .background(ClassicPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .task(id: token) {
            guard loadedToken != token else { return }
            first = nil
            guard let (comments, _) = try? await VideoAPI.comments(token: token, endpoint: "next"), !Task.isCancelled else { return }
            first = comments.first
            loadedToken = token
        }
    }
}

private extension View {
    /// A chapter tile: glass in the default theme, a flat grey box in Classic.
    @ViewBuilder func chapterBackground(classic: Bool) -> some View {
        if classic {
            background(ClassicPalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            glassEffect(.regular.interactive(), in: .rect(cornerRadius: 14))
        }
    }
}
