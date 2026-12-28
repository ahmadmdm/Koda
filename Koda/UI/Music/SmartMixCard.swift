import SwiftUI

/// "For you now" (لك الآن) at the top of music Home: the smart mix for this time of day, and, when
/// the music stopped within the last few hours, a way to pick up where it left off.
struct SmartMixCard: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(NetworkStatus.self) private var network
    @State private var mix = SmartMix.shared
    @State private var starting = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction
    @ScaledMetric(relativeTo: .title2) private var cardHeight: CGFloat = 118

    /// How recent a stop still offers "pick up where you left off".
    static let resumeWindow: TimeInterval = 4 * 3600

    var body: some View {
        if mix.isAvailable {
            VStack(alignment: .leading, spacing: 10) {
                mixButton
                if let resume = resumeSong { resumeButton(resume) }
            }
            .padding(.horizontal)
            .task(id: network.isOnline) {
                // Built ahead, so the covers show and a tap starts at once; reused for 20 minutes.
                _ = await mix.build()
            }
        }
    }

    private var mixButton: some View {
        let headline = SmartMix.headline()
        let daypart = ListeningMoment(date: .now).daypart
        let covers = Array((mix.result?.songs ?? []).prefix(3))
        let shape = RoundedRectangle(cornerRadius: Radius.xLarge, style: .continuous)
        return Button {
            guard !starting else { return }
            starting = true
            Task { _ = await mix.play(); starting = false }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Label("For You Now", systemImage: "sparkles")
                    .font(KodaFont.sans(12, .bold, .caption))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .adaptiveGlass(in: .capsule, mediaOverlay: true, tint: .black.opacity(0.15))
                Spacer(minLength: Spacing.s)
                Text(headline.title)
                    .font(KodaFont.display(26, .black, .title2))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                Text(headline.subtitle)
                    .font(KodaFont.sans(13, .medium, .footnote))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
                    .padding(.trailing, covers.isEmpty ? 64 : 150)
            }
            .frame(maxWidth: .infinity, minHeight: cardHeight, alignment: .leading)
            .padding(Spacing.m)
            .background {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.25), Color(white: 0.12)], startPoint: .top, endPoint: .bottom)
                    // The picture's calm half is on its left: flipped in Arabic, where the text starts on the right.
                    ArtImage(name: AppArt.daypart(daypart), mirrored: direction == .rightToLeft)
                    CategoryArtScrim(edge: .leading, strength: 1)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                HStack(spacing: Spacing.s) {
                    // The mix's first covers, small, beside the play button once it is built.
                    HStack(spacing: -10) { ForEach(Array(covers.enumerated()), id: \.element.id) { i, song in
                        Artwork(url: song.artwork, cornerRadius: 8)
                            .frame(width: 34, height: 34)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(.white.opacity(0.35), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.3), radius: 4, y: 2)
                            .zIndex(Double(covers.count - i))
                    } }
                    Group {
                        if starting || (mix.isBuilding && mix.result == nil) { ProgressView().tint(.white) }
                        else { Image(systemName: "play.fill").font(.system(size: 20, weight: .bold)).foregroundStyle(.white) }
                    }
                    .frame(width: 50, height: 50)
                    .adaptiveGlass(in: .circle, interactive: true, mediaOverlay: true, tint: .black.opacity(0.1))
                }
                .padding(Spacing.m)
                .accessibilityHidden(true)
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.14 : 0.25), lineWidth: 0.75))
            .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.18), radius: 14, y: 7)
            .contentShape(shape)
        }
        .buttonStyle(CategoryCardButtonStyle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Plays a mix made from what you listen to at this time"))
    }

    /// The song to resume, when the music stopped in the last few hours and `ContinueCard` (which
    /// covers a restored song part-way through) isn't already offering it.
    private var resumeSong: Song? {
        guard !player.isPlaying, !(player.current != nil && player.currentTime > 5),
              let last = library.data.plays.last, Date.now.timeIntervalSince(last.date) < Self.resumeWindow else { return nil }
        return player.current ?? last.song
    }

    private func resumeButton(_ song: Song) -> some View {
        Button {
            if player.current != nil { player.play() } else { player.play([song], radio: !song.isLocal) }
        } label: {
            HStack(spacing: 10) {
                Artwork(url: song.artwork, cornerRadius: 8).frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Pick Up Where You Left Off").font(KodaFont.sans(12, .medium, .caption)).foregroundStyle(.tint)
                    Text(song.title).font(KodaFont.subheadline).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "play.circle.fill").font(KodaFont.title3Bold).foregroundStyle(.tint)
            }
            .padding(10)
            .background(.regularMaterial, in: .rect(cornerRadius: Radius.large))
            .contentShape(.rect(cornerRadius: Radius.large))
        }
        .buttonStyle(.plain)
    }
}
