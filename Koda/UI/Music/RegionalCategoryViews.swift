import SwiftUI

/// A pushed category page. Music Home registers its destination (`regionalCategoryDestination()`).
struct RegionalCategoryRoute: Hashable {
    var category: RegionalCategory
    var region: String
}

extension View {
    func regionalCategoryDestination() -> some View {
        navigationDestination(for: RegionalCategoryRoute.self) { RegionalCategoryView(category: $0.category, region: $0.region) }
    }
}

/// The region's music categories as a row of glass chips (Music Home). The list follows
/// Settings › Region: a Saudi listener sees the Saudi chart, Khaleeji and Shilat first.
struct RegionalCategoryChips: View {
    var region: String

    var body: some View {
        let categories = RegionalCatalog.categories(for: region)
        VStack(alignment: .leading, spacing: Spacing.xs) {
            Text("Categories").font(KodaFont.title3Bold).padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                GlassEffectContainer(spacing: Spacing.xs) {
                    HStack(spacing: Spacing.xs) {
                        ForEach(categories) { category in
                            NavigationLink(value: RegionalCategoryRoute(category: category, region: region)) {
                                Label(category.title, systemImage: category.symbol)
                                    .font(KodaFont.sans(15, .medium, .subheadline))
                                    .labelStyle(.titleAndIcon)
                            }
                            .filterChip(selected: false)
                            .accessibilityHint(Text("Opens songs, playlists and albums"))
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .scrollClipDisabled()
        }
    }
}

/// The region's chart as a shelf on Music Home ("Most played in Saudi Arabia"), from the cache when fresh.
struct RegionalTopShelf: View {
    var region: String
    @Environment(NetworkStatus.self) private var network
    @State private var songs: [Song] = []

    private var category: RegionalCategory? { RegionalCatalog.categories(for: region).first { $0.source == .topSongs } }

    var body: some View {
        Group {
            if let category, !songs.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    NavigationLink(value: RegionalCategoryRoute(category: category, region: region)) {
                        HStack(spacing: Spacing.xxs) {
                            Text(category.title).font(KodaFont.title3Bold)
                            Image(systemName: "chevron.forward").font(KodaFont.sans(13, .bold, .footnote)).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal)
                    .accessibilityHint(Text("Opens songs, playlists and albums"))
                    QuickPicksGrid(songs: Array(songs.prefix(20)))
                }
            } else {
                // A zero-height placeholder, so the task below runs before there is anything to show.
                Color.clear.frame(height: 0).accessibilityHidden(true)
            }
        }
        .task(id: region) {
            guard let category else { songs = []; return }
            let key = RegionalCache.key(category, region: region, language: InnerTube.shared.language)
            songs = RegionalCache.shared.page(key)?.songs ?? []
            guard network.isOnline else { return }
            if let page = try? await RegionalCache.shared.load(category, region: region, language: InnerTube.shared.language),
               !Task.isCancelled {
                songs = page.songs
            }
        }
    }
}

/// One category: its songs (Play, Shuffle) and its playlists, albums, videos and artists.
struct RegionalCategoryView: View {
    var category: RegionalCategory
    var region: String
    @Environment(MusicPlayer.self) private var player
    @Environment(NetworkStatus.self) private var network
    @State private var page: RegionalCategoryPage?
    @State private var error: String?
    @State private var loading = false
    @State private var showAllSongs = false

    private var cacheKey: String { RegionalCache.key(category, region: region, language: InnerTube.shared.language) }

    var body: some View {
        Group {
            if let page {
                content(page)
            } else if loading || (network.isOnline && error == nil) {
                LoadingView()
            } else if let error {
                ErrorView(message: error) { Task { await load(force: true) } }
            } else {
                ContentUnavailableView("Offline", systemImage: "wifi.slash")
            }
        }
        .navigationTitle(category.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: cacheKey) {
            if page == nil { page = RegionalCache.shared.page(cacheKey) }
            await load(force: false)
        }
    }

    private func load(force: Bool) async {
        guard network.isOnline else { return }
        loading = true
        defer { loading = false }
        do {
            let fresh = try await RegionalCache.shared.load(category, region: region, language: InnerTube.shared.language, force: force)
            guard !Task.isCancelled else { return }
            page = fresh
            error = nil
        } catch {
            if !Task.isCancelled, !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }

    private func content(_ page: RegionalCategoryPage) -> some View {
        let songs = page.songs
        let visible = showAllSongs ? songs : Array(songs.prefix(25))
        return List {
            VStack(alignment: .leading, spacing: Spacing.s) {
                Label(category.title, systemImage: category.symbol)
                    .font(KodaFont.title2)
                    .labelStyle(.titleAndIcon)
                OfflineBanner(date: RegionalCache.shared.isFresh(page, ttl: category.timeToLive) ? nil : page.date)
                    .padding(.horizontal, -Spacing.m)
                CollectionActions(songs: songs)
            }
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if songs.isEmpty {
                ContentUnavailableView("No songs in this category right now.", systemImage: "music.note")
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                Section {
                    ForEach(Array(visible.enumerated()), id: \.offset) { i, song in
                        SongRow(song: song, index: i + 1) { player.play(songs, startAt: i) }
                    }
                    if songs.count > visible.count {
                        Button("Show all \(songs.count) songs") { withAnimation { showAllSongs = true } }
                            .font(KodaFont.headline)
                    }
                } header: {
                    Text("Songs").font(KodaFont.title3Bold).foregroundStyle(.primary).textCase(nil)
                }
            }

            ForEach(page.shelves) { shelf in
                ShelfView(shelf: shelf)
                    .listRowInsets(EdgeInsets(top: Spacing.s, leading: 0, bottom: Spacing.s, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .readableContentWidth()
        .refreshable { await load(force: true) }
    }
}
