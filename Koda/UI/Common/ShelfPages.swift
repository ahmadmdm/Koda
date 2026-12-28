import SwiftUI

/// A Home shelf opened as its own page: every card in one grid, with Play all / Shuffle for shelves
/// made of songs. The data is the shelf as it was on Home, so the page opens instantly and works
/// offline for cached shelves.
struct MusicShelfPageView: View {
    let shelf: MusicShelf
    @Environment(MusicPlayer.self) private var player

    private var songs: [Song] { shelf.items.compactMap(\.song) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !songs.isEmpty {
                    HStack(spacing: 10) {
                        Button { player.play(songs, startAt: 0, radio: songs.count <= 1) } label: {
                            Label("Play all", systemImage: "play.fill")
                        }
                        .prominentButton()
                        Button { player.play(songs, shuffled: true, radio: songs.count <= 1) } label: {
                            Label("Shuffle", systemImage: "shuffle")
                        }
                        .tonalButton()
                        Spacer(minLength: 0)
                    }
                    .font(KodaFont.headline)
                    .padding(.horizontal)
                }
                // A long row of songs keeps the compact list Home uses; anything else is a card grid.
                if shelf.items.allSatisfy({ $0.kind == .song }), shelf.items.count > 6 {
                    QuickPicksGrid(songs: songs)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 190), spacing: 16, alignment: .top)],
                              alignment: .leading, spacing: 20) {
                        ForEach(shelf.items) { card in
                            CardLink(card: card, context: shelf.items, width: 170)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle(Text(verbatim: shelf.title))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A video shelf opened as its own page: the videos in the theme's own grid (Classic's edge-to-edge
/// cards included), plus any playlists the shelf carried.
struct VideoShelfPageView: View {
    @StoredVideoTheme private var theme
    let shelf: VideoShelf

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                if !shelf.videos.isEmpty {
                    VideoGrid(videos: shelf.videos, spacing: 20)
                }
                if !shelf.playlists.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 210, maximum: 320), spacing: 14, alignment: .top)],
                              alignment: .leading, spacing: 18) {
                        ForEach(shelf.playlists) { playlist in
                            VideoPlaylistCard(playlist: playlist)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .videoPageBackground(theme)
        .videoThemeRoot(theme)
        .navigationTitle(Text(verbatim: shelf.title ?? String(localized: "Videos")))
        .navigationBarTitleDisplayMode(.inline)
    }
}
