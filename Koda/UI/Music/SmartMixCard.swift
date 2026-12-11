import SwiftUI

/// "For you now" (لك الآن) at the top of music Home: the smart mix for this time of day, and, when
/// the music stopped within the last few hours, a way to pick up where it left off.
struct SmartMixCard: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(NetworkStatus.self) private var network
    @State private var mix = SmartMix.shared
    @State private var starting = false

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
        let covers = Array((mix.result?.songs ?? []).prefix(3))
        return Button {
            guard !starting else { return }
            starting = true
            Task { _ = await mix.play(); starting = false }
        } label: {
            HStack(spacing: 14) {
                ZStack {
                    if covers.isEmpty {
                        Image(systemName: headline.symbol).font(KodaFont.largeTitle).foregroundStyle(.tint)
                    } else {
                        ForEach(Array(covers.enumerated().reversed()), id: \.element.id) { i, song in
                            Artwork(url: song.artwork, cornerRadius: 10)
                                .frame(width: 58, height: 58)
                                .rotationEffect(.degrees(Double(i) * -7))
                                .offset(x: CGFloat(i) * -6)
                                .shadow(radius: 2, y: 1)
                        }
                    }
                }
                .frame(width: 76, height: 76)
                VStack(alignment: .leading, spacing: 3) {
                    Label("For You Now", systemImage: "sparkles")
                        .font(KodaFont.sans(12, .medium, .caption)).foregroundStyle(.tint)
                    Text(headline.title).font(KodaFont.sans(18, .bold, .body))
                    Text(headline.subtitle).font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Group {
                    if starting || (mix.isBuilding && mix.result == nil) { ProgressView() }
                    else { Image(systemName: "play.fill").font(KodaFont.headline) }
                }
                .frame(width: 44, height: 44)
                .background(.tint.opacity(0.18), in: .circle)
            }
            .padding(12)
            .background(.tint.opacity(0.14), in: .rect(cornerRadius: Radius.large))
            .overlay(RoundedRectangle(cornerRadius: Radius.large).strokeBorder(.tint.opacity(0.25), lineWidth: 1))
            .contentShape(.rect(cornerRadius: Radius.large))
        }
        .buttonStyle(.plain)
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
