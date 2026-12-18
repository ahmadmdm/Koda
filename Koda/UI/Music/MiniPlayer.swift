import AVFoundation
import SwiftUI

/// The Liquid Glass bottom accessory above the tab bar, Apple Music style.
struct MiniPlayer: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(CastManager.self) private var cast
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @State private var playTaps = 0

    var body: some View {
        HStack(spacing: 10) {
            Artwork(url: player.current?.artwork, cornerRadius: Radius.small)
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 0) {
                Text(player.current?.title ?? String(localized: "Not Playing")).font(KodaFont.sans(15, .bold, .subheadline)).lineLimit(1)
                if placement != .inline {
                    if cast.isCastingMusic, let name = cast.deviceName {
                        Label(name, systemImage: "tv").font(KodaFont.caption).foregroundStyle(.tint).lineLimit(1)
                            .accessibilityLabel(Text("Casting to \(name)"))
                    } else {
                        Text(player.current?.artist ?? "").font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 4)
            IncognitoBadge(compact: true)
            if player.isLoading {
                ProgressView().controlSize(.small).frame(width: 32)
            } else {
                Button { playTaps += 1; player.togglePlay() } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(KodaFont.title3)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 32, height: 32)
                        .miniPlayerHitArea()
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            }
            if placement != .inline {
                Button { playTaps += 1; player.next() } label: { Image(systemName: "forward.fill").font(KodaFont.title3).frame(width: 32, height: 32).miniPlayerHitArea() }
                    .accessibilityLabel("Next")
            }
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .light), trigger: playTaps)
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if placement != .inline {
                MiniProgress { (player.currentTime, player.duration) }
                    .padding(.horizontal, 18)
            }
        }
        .contentShape(Rectangle())
    }
}

struct VideoMiniPlayer: View {
    @Environment(VideoPlayerModel.self) private var video
    @StoredVideoTheme private var theme
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        HStack(spacing: 10) {
            Artwork(url: video.current?.thumbnailURL, cornerRadius: Radius.small, placeholderIcon: "play.rectangle")
                .frame(width: 52, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(video.nowPlayingTitle)
                    .font(theme.isClassic ? .system(.subheadline, weight: .semibold) : KodaFont.sans(15, .bold, .subheadline))
                    .lineLimit(1)
                if placement != .inline, !video.nowPlayingChannel.isEmpty {
                    Text(video.nowPlayingChannel).font(theme.isClassic ? .caption : KodaFont.caption)
                        .foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button { video.togglePlay() } label: {
                Image(systemName: video.isPlaying ? "pause.fill" : "play.fill").font(KodaFont.title3)
                    .contentTransition(.symbolEffect(.replace)).frame(width: 32, height: 32)
                    .miniPlayerHitArea()
            }
            .accessibilityLabel(video.isPlaying ? "Pause" : "Play")
            Button { video.close() } label: { Image(systemName: "xmark").font(KodaFont.sans(17, .bold, .body)).frame(width: 32, height: 32).miniPlayerHitArea() }
                .accessibilityLabel("Close")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .frame(maxHeight: .infinity)
        .overlay(alignment: .bottom) {
            if placement != .inline, video.current?.isLive != true {
                MiniProgress(color: theme.isClassic ? ClassicPalette.red : nil) { (video.elapsed, video.duration) }
                    .padding(.horizontal, 18)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { video.isPresented = true }
    }
}

/// Isolate clock updates from artwork, labels and controls. Video time comes from AVPlayer.
private struct MiniProgress: View {
    var color: Color? = nil
    let timing: () -> (Double, Double)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let (elapsed, total) = timing()
            if total.isFinite, total > 0, elapsed.isFinite {
                let fraction = min(max(elapsed / total, 0), 1)
                GeometryReader { g in
                    Capsule().fill(.secondary.opacity(0.2))
                        .overlay(alignment: .leading) {
                            Capsule().fill(color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.tint))
                                .frame(width: g.size.width * fraction)
                        }
                }
                .frame(height: 2)
                .environment(\.layoutDirection, .leftToRight)
                .animation(reduceMotion ? nil : .linear(duration: 0.25), value: fraction)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private extension View {
    /// Grows a 32pt glyph's tap target to 44pt without moving or resizing what is drawn.
    func miniPlayerHitArea() -> some View {
        contentShape(Rectangle().inset(by: -6))
    }
}
