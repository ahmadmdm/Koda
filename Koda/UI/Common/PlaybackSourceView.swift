import AVFoundation
import SwiftUI

/// Describes the active AVPlayer asset. Keep the signed URL, file path and private
/// server name out of the view hierarchy and out of screenshots.
nonisolated enum PlaybackSource: Equatable {
    case direct(String), local, localRelay, custom, casting, unknown

    static func identify(_ url: URL?, mode: AppMode, casting: Bool, lossless: Bool = false) -> Self {
        if casting { return .casting }
        guard let url else { return .unknown }
        if url.isFileURL { return .local }
        if MediaNetwork.isYouTube(url), let host = url.host {
            return .direct(host.lowercased())
        }
        if mode == .music, lossless { return .custom }
        if mode == .video, url.host == "127.0.0.1" { return .localRelay }
        return .unknown
    }

    /// The CDN may have selected a different host after the initial URL was opened.
    @MainActor func usingAccessLog(of item: AVPlayerItem?) -> Self {
        guard case .direct = self, let uri = item?.accessLog()?.events.last?.uri,
              let observed = URL(string: uri) else { return self }
        guard MediaNetwork.isYouTube(observed), let host = observed.host else { return .unknown }
        return .direct(host.lowercased())
    }

    var label: LocalizedStringKey {
        switch self {
        case .direct: "Direct from YouTube"
        case .local: "On this device"
        case .localRelay: "YouTube via this device"
        case .custom: "Custom lossless source"
        case .casting: "Playing on another device"
        case .unknown: "Source unavailable"
        }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .direct: "The player opens the media URL supplied by YouTube."
        case .local: "The player is reading a downloaded, imported or cached file."
        case .localRelay: "This device fetches the segments from YouTube and prepares them for playback locally."
        case .custom: "This track uses the lossless service selected in Settings."
        case .casting: "The receiving device manages playback. Its media address is unavailable here."
        case .unknown: "The source will appear when the player opens the media."
        }
    }

    var symbol: String {
        switch self {
        case .direct: "network"
        case .local: "internaldrive.fill"
        case .localRelay: "arrow.triangle.2.circlepath"
        case .custom: "waveform"
        case .casting: "tv"
        case .unknown: "questionmark.circle"
        }
    }
}

struct PlaybackSourceSheet: View {
    let mode: AppMode
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // AVPlayer.currentItem isn't observable by SwiftUI. Refresh only while presented.
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                switch mode {
                case .music:
                    let player = MusicPlayer.shared
                    let song = player.current
                    let lossless = song.map { LosslessStreamSource.shared.origin(for: $0.id) != nil } ?? false
                    PlaybackSourceView(mode: mode, title: song?.title ?? "",
                        source: .identify(player.currentAssetURL, mode: mode, casting: player.isCastingMusic, lossless: lossless)
                            .usingAccessLog(of: player.player.currentItem))
                case .video:
                    let video = VideoPlayerModel.shared
                    let url = (video.player.currentItem?.asset as? AVURLAsset)?.url
                    PlaybackSourceView(mode: mode, title: video.nowPlayingTitle,
                        source: .identify(video.isLoading ? nil : url, mode: mode, casting: video.isCasting)
                            .usingAccessLog(of: video.player.currentItem))
                }
            }
            .navigationTitle("Playback source")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .presentationDetents([.height(470), .large])
        .presentationDragIndicator(.visible)
    }
}

struct PlaybackSourceView: View {
    let mode: AppMode
    let title: String
    let source: PlaybackSource
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    Label(mode.title, systemImage: mode.icon)
                        .font(KodaFont.headline).foregroundStyle(.mint)
                    Spacer(minLength: 8)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(source.label).font(KodaFont.title2)
                        if !title.isEmpty {
                            Text(verbatim: title).font(KodaFont.subheadline).lineLimit(2).foregroundStyle(.white.opacity(0.86))
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(20)
                .frame(maxWidth: .infinity, minHeight: 154, alignment: .leading)
                .background(alignment: .topTrailing) {
                    Image(systemName: source.symbol)
                        .font(.system(size: 100, weight: .light)).foregroundStyle(.mint.opacity(0.26))
                        .offset(x: 12, y: -14).accessibilityHidden(true)
                }
                .background(LinearGradient(colors: [Color(red: 0.06, green: 0.11, blue: 0.22),
                    Color(red: 0.04, green: 0.32, blue: 0.35)], startPoint: .bottomLeading, endPoint: .topTrailing))
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                .accessibilityElement(children: .combine)

                VStack(alignment: .leading, spacing: 9) {
                    if case .direct(let host) = source {
                        Label("Media host", systemImage: "globe").font(KodaFont.subheadline).foregroundStyle(.primary.opacity(0.75))
                        Text(verbatim: host).font(.system(.subheadline, design: .monospaced, weight: .semibold))
                            .environment(\.layoutDirection, .leftToRight)
                    }
                    Text(source.detail).font(KodaFont.subheadline).fixedSize(horizontal: false, vertical: true)
                    Divider().padding(.vertical, 4)
                    Label {
                        Text("App updates use a separate connection.").font(KodaFont.footnote)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "arrow.down.app").foregroundStyle(scheme == .dark ? Color.mint : Color.teal)
                    }
                    .foregroundStyle(.primary.opacity(0.75))
                }
                .padding(.horizontal, 6)
            }
            .padding(20)
        }
        .scrollBounceBehavior(.basedOnSize)
    }
}
