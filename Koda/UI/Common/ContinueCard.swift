import SwiftUI

/// One shared “continue where you left off” card for the two Home screens: the song in the player,
/// or the video in progress, at its saved position.
struct ContinueCard: View {
    @Environment(AppState.self) private var app
    @Environment(MusicPlayer.self) private var player
    @Environment(VideoPlayerModel.self) private var video
    @Environment(LibraryStore.self) private var library
    @Environment(\.m3) private var m3

    /// The video to offer, chosen by the caller (video Home passes the one from its own snapshot, so the
    /// card neither appears nor disappears while a video opens and minimizes, which moved the whole
    /// page under the viewer). Without one, the latest video in progress while no video is on screen.
    var videoEntry: VideoEntry? = nil

    private var liveVideoEntry: VideoEntry? {
        guard !video.isPresented else { return nil }
        return WatchProgress.continueWatching(library.data.videoHistory.filter { !library.isHidden($0.video) }).first
    }

    var body: some View {
        if app.mode == .video, let entry = videoEntry ?? liveVideoEntry {
            Button { video.open(entry.video) } label: {
                card(artwork: entry.video.thumbnailURL, title: entry.video.title,
                     subtitle: entry.video.channel, progress: WatchProgress.fraction(of: entry) ?? 0,
                     label: "Continue watching", icon: "play.fill")
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
        } else if app.mode == .music, let song = player.current,
                  player.currentTime > 5 || player.isPlaying {
            Button { app.showPlayer = true } label: {
                card(artwork: song.largeArtwork ?? song.artwork, title: song.title, subtitle: song.artist,
                     progress: player.duration > 0 ? min(max(player.currentTime / player.duration, 0), 1) : 0,
                     label: "Continue listening", icon: player.isPlaying ? "waveform" : "play.fill")
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
        }
    }

    private func card(artwork: URL?, title: String, subtitle: String, progress: Double,
                      label: LocalizedStringKey, icon: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: m3 != nil ? M3Shapes.large : Radius.large,
                                     style: m3 != nil ? .circular : .continuous)
        return HStack(spacing: 14) {
            Artwork(url: artwork, cornerRadius: m3 != nil ? M3Shapes.medium : 16)
                .frame(width: 92, height: 92)
            VStack(alignment: .leading, spacing: 5) {
                Label(label, systemImage: icon)
                    .font(m3 != nil ? M3Type.labelMedium.font : KodaFont.sans(12, .medium, .caption))
                    .foregroundStyle(.tint)
                Text(title)
                    .font(m3 != nil ? M3Type.titleMedium.font : KodaFont.sans(16, .bold, .body))
                    .lineLimit(2)
                Text(subtitle)
                    .font(m3 != nil ? M3Type.bodySmall.font : KodaFont.caption)
                    .foregroundStyle(m3.map { AnyShapeStyle($0.onSurfaceVariant) } ?? AnyShapeStyle(.secondary))
                    .lineLimit(1)
                if let m3 {
                    M3WavyProgress(fraction: progress, m3: m3, lineWidth: 4, amplitude: 1.5)
                        .frame(height: 8)
                        .padding(.top, 1)
                } else {
                    GeometryReader { geometry in
                        Capsule().fill(.primary.opacity(0.14))
                            .overlay(alignment: .leading) {
                                Capsule().fill(.tint).frame(width: max(0, geometry.size.width * progress))
                            }
                    }
                    .frame(height: 3)
                    .padding(.top, 3)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(m3 != nil ? 14 : 12)
        .background {
            if let m3 {
                shape.fill(m3.surfaceContainer)
            } else {
                shape.fill(.regularMaterial)
            }
        }
        .overlay {
            shape.strokeBorder(m3?.outlineVariant.opacity(0.7) ?? Color.primary.opacity(0.08))
        }
        .contentShape(shape)
        .accessibilityElement(children: .combine)
    }
}
