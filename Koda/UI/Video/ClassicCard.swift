import SwiftUI
import AVFoundation

struct ClassicCard<Actions: View>: View {
    let video: Video
    let queue: [Video]
    @ViewBuilder var actions: () -> Actions
    @Environment(VideoPlayerModel.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var type
    @State private var commenting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ClassicCover(video: video, preview: queue.first?.id == video.id && !video.isLive) {
                player.open(video, queue: queue)
            }
            VStack(alignment: .leading, spacing: 7) {
                Button { player.open(video, queue: queue) } label: {
                    Text(video.title).font(.system(.body, weight: .semibold)).lineSpacing(2)
                        .multilineTextAlignment(.leading).lineLimit(type.isAccessibilitySize ? 4 : 2)
                        .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 4) { channel.frame(minWidth: 135); Spacer(minLength: 0); buttons }
                    VStack(alignment: .leading, spacing: 4) { channel; buttons }
                }
            }
            .padding(.horizontal, 16).padding(.top, 13).padding(.bottom, 14)
            .background {
                ZStack {
                    (scheme == .dark ? Color(white: 0.13) : Color(white: 0.96))
                    Artwork(url: video.thumbnailURL, cornerRadius: 0).blur(radius: 38).opacity(0.09)
                }.clipped()
            }
            .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: 13, bottomTrailingRadius: 13))
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $commenting) { ClassicComments(videoID: video.id) }
    }

    private var channel: some View {
        Button {
            if let id = video.channelId, !id.isEmpty { app.navigate(.channel(id)) }
            else { player.open(video, queue: queue) }
        } label: {
            HStack(spacing: 8) {
                Artwork(url: video.channelAvatar.flatMap(URL.init(string:)), cornerRadius: 18, placeholderIcon: "person.fill")
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(video.channel).font(.subheadline).lineLimit(1)
                    VideoMetadataLine(video: video).font(.caption)
                }.foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
        }
    }

    private var buttons: some View {
        let liked = library.isVideoLiked(video.id)
        let saved = library.isInWatchLater(video.id)
        return HStack(spacing: 0) {
            Button { library.toggleVideoLike(video) } label: {
                icon(liked ? "hand.thumbsup.fill" : "hand.thumbsup", active: liked)
            }.accessibilityLabel("Like").accessibilityAddTraits(liked ? .isSelected : [])
            Button { commenting = true } label: { icon("text.bubble") }.accessibilityLabel("Comments")
            Button { library.toggleWatchLater(video) } label: {
                icon(saved ? "bookmark.fill" : "bookmark", active: saved)
            }.accessibilityLabel(saved ? "Remove from Watch Later" : "Watch Later").accessibilityAddTraits(saved ? .isSelected : [])
            Menu { actions() } label: { icon("ellipsis") }.accessibilityLabel("More")
        }
    }

    private func icon(_ name: String, active: Bool = false) -> some View {
        Image(systemName: name).font(.system(size: 18, weight: .medium))
            .foregroundStyle(active ? ClassicPalette.red : Color.primary)
            .frame(width: 40, height: 44).contentShape(Rectangle())
    }
}

private struct ClassicComments: View {
    let videoID: String
    @State private var details: WatchDetails?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        Group {
            if let details {
                if let token = details.commentsToken { CommentsView(token: token, count: details.commentCount) }
                else { ContentUnavailableView("Comments unavailable", systemImage: "text.bubble") }
            } else if let error {
                ErrorView(message: error) { self.error = nil; retry += 1 }
            } else { ProgressView() }
        }
        .task(id: retry) {
            do { details = try await VideoAPI.watch(videoID) }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .presentationDragIndicator(.visible)
    }
}

/// Classic's "Continue watching" shelf: the same flat, system-font, red-progress language as the
/// Classic cards, in a horizontal row so the video grid below starts on the same page.
struct ClassicContinueRow: View {
    let entries: [VideoEntry]
    @Environment(VideoPlayerModel.self) private var player

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Continue watching").font(.system(.title3, weight: .bold)).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(entries) { entry in
                        Button { player.open(entry.video) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Artwork(url: entry.video.thumbnailURL, cornerRadius: 8, placeholderIcon: "play.rectangle")
                                    .frame(width: 220, height: 124)
                                    .overlay(alignment: .bottom) {
                                        if let fraction = WatchProgress.fraction(of: entry) {
                                            GeometryReader { geo in
                                                ZStack(alignment: .leading) {
                                                    Rectangle().fill(.white.opacity(0.35))
                                                    Rectangle().fill(ClassicPalette.red).frame(width: geo.size.width * fraction)
                                                }
                                            }
                                            .frame(height: 3)
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                Text(entry.video.title).font(.system(.subheadline, weight: .semibold))
                                    .lineLimit(2).multilineTextAlignment(.leading)
                                Text(entry.video.channel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                            .frame(width: 220, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

/// Only the fully visible lead card previews. Stop immediately on handoff to either player.
private struct ClassicCover: View {
    let video: Video
    let preview: Bool
    let open: () -> Void
    @Environment(NetworkStatus.self) private var network
    @Environment(VideoPlayerModel.self) private var full
    @Environment(MusicPlayer.self) private var music
    @Environment(AppState.self) private var app
    @Environment(LibraryStore.self) private var library
    @Environment(\.scenePhase) private var scene
    @AppStorage("classicWiFiPreviews") private var autoplay = true
    @State private var visible = false
    @State private var previewPlayer: AVPlayer?
    @State private var muted = true
    @Environment(\.accessibilityReduceMotion) private var reducedMotion
    @State private var captions = true
    @State private var caption = ""
    @State private var cues = [CaptionCue]()
    @State private var previewTrack: URL?
    @State private var elapsed = 0.0
    @State private var duration = 0.0

    private var active: Bool {
        preview && visible && autoplay && !network.isConstrained && !ProcessInfo.processInfo.isLowPowerModeEnabled && scene == .active && network.isWiFi && !network.isExpensive &&
        !full.isPresented && full.current == nil && !music.isPlaying && app.shorts == nil &&
        (app.tab == .home || app.tab == .subscriptions) && app.mode == .video && !reducedMotion
    }

    var body: some View {
        Button(action: open) {
            Artwork(url: video.thumbnailURL, cornerRadius: 0, placeholderIcon: "play.rectangle")
                .aspectRatio(16 / 9, contentMode: .fit)
                .overlay {
                    if let previewPlayer {
                        ShortVideoSurface(player: previewPlayer, fill: false).background(.black)
                    }
                }
                .overlay(alignment: .bottomTrailing) { badge.padding(8) }
                .overlay(alignment: .bottom) {
                    if let fraction = progress {
                        ProgressView(value: fraction).tint(ClassicPalette.red).frame(height: 3)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if VideoDownloadManager.shared.isDownloaded(video.id) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(.white).shadow(radius: 2).padding(8)
                    }
                }
                .overlay(alignment: .bottom) {
                    if captions && !caption.isEmpty {
                        Text(verbatim: caption).font(.subheadline.bold()).foregroundStyle(.white).lineLimit(2)
                            .padding(4).background(.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 4)).padding(.horizontal, 54).padding(.bottom, 24)
                    }
                }
                .clipped()
        }
        .accessibilityLabel(Text(video.title))
        .overlay(alignment: .topTrailing) {
            if let previewPlayer {
                VStack(spacing: 0) {
                    Button { muted.toggle(); previewPlayer.isMuted = muted } label: {
                        control(muted ? "speaker.slash" : "speaker.wave.2")
                    }.accessibilityLabel(muted ? "Unmute" : "Mute")
                    if !cues.isEmpty {
                        Button { captions.toggle() } label: { control(captions ? "captions.bubble.fill" : "captions.bubble") }
                            .accessibilityLabel("Captions").accessibilityAddTraits(captions ? .isSelected : [])
                    }
                }.padding(4)
            }
        }
        .onScrollVisibilityChange(threshold: 0.82) { visible = $0 }
        .task(id: active ? video.id : nil) {
            guard active else { return }
            await playPreview()
        }
        .task(id: previewTrack) {
            cues = []
            guard let url = previewTrack, MediaNetwork.isYouTube(url),
                  let data = try? await MediaNetwork.session.data(from: url).0,
                  let text = String(data: data, encoding: .utf8) else { return }
            let parsed = await Task.detached { VideoPlayerModel.parseVTT(text) }.value
            guard !Task.isCancelled && previewTrack == url else { return }
            cues = parsed
        }
        .onDisappear { previewPlayer?.pause() }
    }

    private var progress: Double? {
        if previewPlayer != nil && duration > 0 { return min(1, max(0, elapsed / duration)) }
        return library.data.videoHistory.first { $0.id == video.id }.flatMap(WatchProgress.fraction)
    }

    private var badge: some View {
        HStack(spacing: 4) {
            if video.isLive { Label("LIVE", systemImage: "dot.radiowaves.left.and.right") }
            else {
                if VideoFeedStore.shared.topic.key == "Music" && app.tab == .home { Image(systemName: "music.note") }
                if previewPlayer != nil && duration > 0 {
                    let left = Int(max(0, duration - elapsed))
                    Text(verbatim: LocaleDigits.localize(left >= 3600 ? String(format: "%d:%02d:%02d", left / 3600, left / 60 % 60, left % 60) : String(format: "%d:%02d", left / 60, left % 60)))
                } else if let d = video.durationText { Text(verbatim: LocaleDigits.localize(d)) }
            }
        }.font(.subheadline.weight(.semibold)).foregroundStyle(.white)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(video.isLive ? ClassicPalette.red : Color.black.opacity(0.76), in: Capsule())
        .opacity(video.isLive || video.durationText != nil || duration > 0 ? 1 : 0)
    }

    private func control(_ name: String) -> some View {
        Image(systemName: name).font(.headline).foregroundStyle(.white).frame(width: 36, height: 36)
            .background(.black.opacity(0.6), in: Circle()).frame(width: 44, height: 44).contentShape(Circle())
    }

    private func playPreview() async {
        do {
            try await Task.sleep(for: .milliseconds(1100))
            let info = try await InnerTube.shared.playbackStream(videoId: video.id, purpose: .video, quick: true)
            guard active, !Task.isCancelled, let url = info.hlsURL ?? info.progressiveURL, MediaNetwork.isYouTube(url) else { return }
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": InnerTube.userAgent(for: url)]])
            let item = AVPlayerItem(asset: asset)
            item.preferredMaximumResolution = CGSize(width: 854, height: 480)
            item.preferredForwardBufferDuration = 3
            let p = AVPlayer(playerItem: item)
            p.isMuted = true
            p.play()
            defer {
                p.pause()
                if previewPlayer === p { previewPlayer = nil; elapsed = 0; caption = ""; previewTrack = nil; duration = 0 }
            }
            let lang = InnerTube.shared.language
            let track = info.captions.first { $0.language.hasPrefix(lang) } ?? info.captions.first
            for _ in 0..<180 {
                try await Task.sleep(for: .milliseconds(250))
                guard active, item.status != .failed else { break }
                let t = p.currentTime().seconds
                guard t.isFinite, t > 0 else { continue }
                if previewPlayer !== p {
                    previewPlayer = p; muted = true; duration = info.duration.isFinite ? info.duration : 0
                    previewTrack = track?.url
                }
                elapsed = t
                caption = cues.last { t >= $0.start && t < $0.end }?.text ?? ""
                if t >= 30 || (duration > 0 && t >= duration - 0.3) { break }
            }
        } catch is RemovedVideo {
            if !Task.isCancelled, !IncognitoMode.isOn { RemovedVideoStore.shared.remember(video.id) }
        } catch { /* A preview failure leaves the regular playable thumbnail in place. */ }
    }
}
