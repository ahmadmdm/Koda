import SwiftUI

struct ModeSwitcher: View {
    @Environment(AppState.self) private var app
    var body: some View {
        @Bindable var app = app
        Picker("Mode", selection: $app.mode) {
            ForEach(AppMode.allCases) { Label($0.title, systemImage: $0.icon).tag($0) }
        }
        .pickerStyle(.segmented)
        .frame(width: 190)
    }
}

/// Which Home load may still put what it fetched on screen and in the saved Home: the newest one,
/// and only while the account (with the content language and region) it started for is the one
/// shown. A retry or a reconnect reload runs outside the view's task, so switching accounts doesn't
/// cancel it: it would show one account's Home, and save it, under another.
nonisolated struct HomeLoadGate: Equatable, Sendable {
    struct Ticket: Equatable, Sendable {
        let number: Int
        /// The cache key (account, language, region) the load started for.
        let key: String
    }

    private(set) var latest = 0

    mutating func begin(for key: String) -> Ticket {
        latest += 1
        return Ticket(number: latest, key: key)
    }

    func accepts(_ ticket: Ticket, currentKey: String) -> Bool {
        ticket.number == latest && ticket.key == currentKey
    }
}

struct MusicHomeView: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var account
    @Environment(OfflineStore.self) private var offline
    @Environment(NetworkStatus.self) private var network
    @AppStorage("homeLayout") private var layout = "mix"
    /// Settings › Region: the category cards and the chart shelf follow it.
    @AppStorage("contentRegion") private var region = Locale.current.region?.identifier ?? "US"
    @State private var shelves: [MusicShelf] = []
    @State private var continuation: String?
    @State private var quickPicks: [Song] = []
    @State private var tasteShelf: MusicShelf?
    @State private var error: String?
    @State private var loading = false
    @State private var spinning = false
    @State private var spinTask: Task<Void, Never>?
    @State private var loadStamp: LoadStamp?
    @State private var cachedAt: Date?
    @State private var footerVisible = false
    @State private var loads = HomeLoadGate()

    /// "Quick picks" in the app's supported languages, for filtering YouTube's own shelf.
    private static let quickPicksTitles: Set<String> = Set(["en", "ar"].map {
        String(localized: "Quick picks", locale: Locale(identifier: $0))
    })

    var body: some View {
        ScrollView {
            // A plain VStack, not a lazy one: Home is a couple of dozen sections of very different
            // heights (category cards, the mix, grids, shelves). A LazyVStack estimates the ones it
            // hasn't laid out and corrects the estimate as they come and go, so the content height
            // kept changing under the finger and the page jumped back. Each shelf's own row is still lazy.
            VStack(alignment: .leading, spacing: 28) {
                UpdateBanner()
                Text(greeting).font(KodaFont.largeTitle).padding(.horizontal).padding(.top, 4)
                RegionalCategoryCards(region: region)
                OfflineBanner(date: cachedAt)
                SmartMixCard()
                ContinueCard()

                if layout == "spotlight", let hero = (quickPicks.first ?? library.recentSongs.first) {
                    spotlight(hero)
                }

                let dial = library.topSongs(limit: 9).map(\.song)
                if dial.count >= 3 { speedDial(dial) }

                spinCard

                if !quickPicks.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Quick picks").font(KodaFont.title3Bold).padding(.horizontal)
                        QuickPicksGrid(songs: quickPicks)
                    }
                }

                RegionalTopShelf(region: region)

                if let tasteShelf { ShelfView(shelf: tasteShelf) }

                let recent = library.recentSongs.prefix(15)
                if !recent.isEmpty {
                    ShelfView(shelf: MusicShelf(title: String(localized: "Listen again"), items: recent.map {
                        MusicCard(kind: .song, id: $0.id, title: $0.title, subtitle: $0.artist, thumbnail: $0.thumbnail, song: $0)
                    }))
                }

                // YouTube Music's own "Quick picks" shelf repeats the one above. Its title follows
                // the content language, which is not always the app language.
                ForEach(shelves.filter { quickPicks.isEmpty || !Self.quickPicksTitles.contains($0.title) }) { ShelfView(shelf: $0) }

                if loading && shelves.isEmpty { HomeShelvesSkeleton() }
                else if !network.isOnline, shelves.isEmpty {
                    IllustratedEmptyState(image: AppArt.emptyOffline, title: "No saved Home yet",
                                          message: "Open Home once while online and it will be here next time.")
                }
                else if let error, shelves.isEmpty { ErrorView(message: error) { Task { await load() } } }
                else if let continuation {
                    // In a plain VStack every row "appears" at once: the next page loads when this
                    // footer is actually scrolled to, and again while it stays in view.
                    ProgressView().frame(maxWidth: .infinity).padding()
                        .onScrollVisibilityChange(threshold: 0.05) { footerVisible = $0 }
                        .onDisappear { footerVisible = false }
                        .task(id: "\(continuation)|\(footerVisible)") { if footerVisible { await loadMore() } }
                }
            }
            .padding(.bottom, 24)
        }
        .navigationTitle("Home")
        .toolbarTitleDisplayMode(.inline)
        .regionalCategoryDestination()
        .toolbar {
            ToolbarItem(placement: .principal) { ModeSwitcher() }
            if IncognitoMode.shared.enabled { ToolbarItem(placement: .topBarLeading) { IncognitoBadge() } }
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink(value: Route.recap) { Image(systemName: "chart.bar.xaxis") }
                    .accessibilityLabel("Recap")
            }
        }
        .refreshable { await load(reshuffle: true) }
        .task(id: account.active?.id) {
            // Coming back to Home (a pop, a tab switch) keeps what it showed for a while instead of
            // fetching Home, a radio and a search again; pull to refresh still reloads.
            let key = account.active?.id.uuidString ?? ""
            // Show the last Home immediately, even with no connection.
            if shelves.isEmpty, let snapshot = offline.musicHome(key: cacheKey) {
                // De-duplicated like a load: a repeated id in the ForEach mixes up rows.
                shelves = MusicShelf.appending(snapshot.home.shelves, to: [])
                continuation = snapshot.home.continuation
                quickPicks = snapshot.quickPicks
                tasteShelf = snapshot.tasteShelf
                cachedAt = offline.musicHomeDate(key: cacheKey) ?? snapshot.date
            }
            guard network.isOnline else { loading = false; return }
            guard loadStamp?.isFresh(for: key) != true else { return }
            // Another account's Home must not stay on screen while this one loads.
            if let loadedKey = loadStamp?.key, loadedKey != key {
                shelves = []
                continuation = nil
                quickPicks = []
                tasteShelf = nil
                error = nil
                cachedAt = nil
            }
            await load()
            if !Task.isCancelled, error == nil { loadStamp = LoadStamp(key: key) }
        }
        .onDisappear { spinTask?.cancel() }
        .onChange(of: network.isOnline) { _, online in
            if online, cachedAt != nil || error != nil { Task { await load(force: true) } }
        }
    }

    /// Cache key: account, content language and region all change what Home shows.
    private var cacheKey: String { Self.cacheKey(accountId: account.active?.id.uuidString) }

    /// The saved Home's key, shared with the background refresh so both write the same snapshot.
    static func cacheKey(accountId: String?, language: String = InnerTube.shared.language,
                         region: String = InnerTube.shared.region) -> String {
        "\(accountId ?? "guest")|\(language)|\(region)"
    }

    /// Home as `load` saves it, fetched with no view (the background refresh): Home, then Quick
    /// picks from `seed`'s radio (else from Home's first song). "Because you like" is kept from the
    /// last snapshot: it comes from a search, which a signed-in account would add to its history.
    static func prefetchSnapshot(seed: Song?, previous: MusicHomeSnapshot?) async throws -> MusicHomeSnapshot {
        async let homeTask = MusicAPI.home()
        var picks: [Song] = []
        if let seed {
            picks = (try? await MusicAPI.radio(for: seed.id))?.filter { $0.id != seed.id }.prefix(20).map { $0 } ?? []
        }
        let home = try await homeTask
        try Task.checkCancellation()
        if picks.isEmpty, let firstSong = home.shelves.flatMap(\.items).compactMap(\.song).first {
            picks = (try? await MusicAPI.radio(for: firstSong.id))?.prefix(20).map { $0 } ?? []
        }
        return MusicHomeSnapshot(home: home, quickPicks: picks.isEmpty ? previous?.quickPicks ?? [] : picks,
                                 tasteShelf: previous?.tasteShelf, date: .now)
    }

    private var greeting: String {
        let h = Calendar.current.component(.hour, from: .now)
        return h < 12 ? String(localized: "Good morning") : h < 18 ? String(localized: "Good afternoon") : String(localized: "Good evening")
    }

    /// `reshuffle` (pull to refresh) also picks another artist for "Because you like"; otherwise the
    /// shelf on screen stays, so a load that lands while the page is scrolled doesn't swap it.
    private func load(force: Bool = false, reshuffle: Bool = false) async {
        guard network.isOnline else { return }
        let ticket = loads.begin(for: cacheKey)
        /// Still the newest load, for the account on screen: otherwise what it fetched is dropped.
        func stillCurrent() -> Bool { !Task.isCancelled && loads.accepts(ticket, currentKey: cacheKey) }
        loading = true
        error = nil
        // An older load ending mustn't take the spinner away from the newer one still running.
        defer { if loads.latest == ticket.number { loading = false } }
        async let homeTask = MusicAPI.home()
        if let seed = library.recentSongs.first ?? library.data.likedSongs.first?.song {
            let picks = (try? await MusicAPI.radio(for: seed.id))?.filter { $0.id != seed.id }.prefix(20).map { $0 } ?? []
            if stillCurrent() { quickPicks = picks }
        }
        if reshuffle || tasteShelf == nil, let artist = library.data.tasteArtists.randomElement(),
           let (cards, _) = try? await MusicAPI.search(artist, filter: .songs), stillCurrent() {
            tasteShelf = MusicShelf(title: String(localized: "Because you like \(artist)"), items: Array(cards.prefix(12)))
        }
        do {
            let home = try await homeTask
            guard stillCurrent() else { return }
            shelves = MusicShelf.appending(home.shelves, to: [])
            continuation = home.continuation
            error = nil
            if quickPicks.isEmpty, let firstSong = home.shelves.flatMap(\.items).compactMap(\.song).first {
                let picks = (try? await MusicAPI.radio(for: firstSong.id))?.prefix(20).map { $0 } ?? []
                if stillCurrent() { quickPicks = picks }
            }
            if stillCurrent() {
                // Under the account it was fetched as, never the one active by now.
                offline.saveMusicHome(MusicHomeSnapshot(home: home, quickPicks: quickPicks, tasteShelf: tasteShelf, date: .now),
                                      key: ticket.key)
                cachedAt = nil
            }
        } catch {
            // A tab switch cancels the request: that is not an error to show on the Home screen.
            if stillCurrent(), !(error is CancellationError) { self.error = error.localizedDescription }
        }
    }

    private func loadMore() async {
        guard let token = continuation else { return }
        let key = cacheKey
        let page = try? await MusicAPI.home(continuation: token)
        // A pull to refresh meanwhile replaced the shelves and the token: this page is for the old ones.
        // So is one fetched before an account switch.
        guard !Task.isCancelled, continuation == token, cacheKey == key else { return }
        if let more = page {
            let merged = MusicShelf.appending(more.shelves, to: shelves)
            let added = merged.count - shelves.count
            // Append only: the shelves already on screen keep their identity (and their place).
            if added > 0 { shelves = merged }
            // A page that adds nothing new would only bring the same spinner back.
            continuation = MusicShelf.nextHomeContinuation(more.continuation, after: token, added: added, total: merged.count)
        } else { continuation = nil }
    }

    private func spotlight(_ song: Song) -> some View {
        Button { player.play([song], radio: true) } label: {
            ZStack(alignment: .bottomLeading) {
                Artwork(url: song.largeArtwork ?? song.artwork, cornerRadius: Radius.xLarge).frame(height: 240)
                LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
                    .clipShape(RoundedRectangle(cornerRadius: Radius.xLarge, style: .continuous))
                VStack(alignment: .leading) {
                    Text("SPOTLIGHT").font(KodaFont.sans(12, .bold, .caption)).kerning(2)
                    Text(song.title).font(KodaFont.title).lineLimit(2)
                    Text(song.artist).font(KodaFont.headline).opacity(0.8)
                }
                .foregroundStyle(.white).padding(20)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
    }

    private func speedDial(_ songs: [Song]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Speed dial", systemImage: "bolt.fill").font(KodaFont.title3Bold).padding(.horizontal)
            // Three columns on iPhone; as many as fit on iPad.
            LazyVGrid(columns: UIDevice.current.userInterfaceIdiom == .pad
                      ? [GridItem(.adaptive(minimum: 110, maximum: 180), spacing: 10)]
                      : Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                      alignment: .leading, spacing: 10) {
                ForEach(Array(songs.enumerated()), id: \.element.id) { i, song in
                    Button { player.play(songs, startAt: i) } label: {
                        Artwork(url: song.artwork, cornerRadius: 14)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(alignment: .bottomLeading) {
                                Text(song.title).font(KodaFont.sans(11, .bold, .caption2)).lineLimit(1)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .glassEffect(.regular, in: .capsule)
                                    .padding(6)
                            }
                    }
                    .buttonStyle(.plain)
                    .contextMenu { SongMenuItems(song: song) }
                }
            }
            .padding(.horizontal)
        }
    }

    /// Spin: a wheel of songs for when you cannot decide.
    private var spinCard: some View {
        let pool = Array(Set(library.data.likedSongs.map(\.song) + library.recentSongs.prefix(40) + quickPicks))
        return Button {
            guard let pick = pool.randomElement() else { return }
            withAnimation(.spring(duration: 1.2, bounce: 0.2)) { spinning.toggle() }
            spinTask?.cancel()
            // The wheel is theatre: if the listener starts something else while it turns, that wins.
            let playingAtTap = player.currentId
            spinTask = Task {
                try? await Task.sleep(for: .milliseconds(900))
                guard !Task.isCancelled, player.currentId == playingAtTap else { return }
                player.play([pick], radio: true)
            }
        } label: {
            HStack(spacing: 14) {
                Image(systemName: "dial.high.fill").font(KodaFont.largeTitle)
                    .foregroundStyle(.tint)
                    .rotationEffect(.degrees(spinning ? 720 : 0))
                VStack(alignment: .leading) {
                    Text("Spin").font(KodaFont.headline)
                    Text("Can't decide? Let the wheel pick a song.").font(KodaFont.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.forward").font(KodaFont.sans(13, .bold, .footnote)).foregroundStyle(.tertiary)
            }
            .padding(Spacing.m)
            // A card in the content layer: a tinted fill, not glass (glass is for the controls above content).
            .background(.tint.opacity(0.14), in: .rect(cornerRadius: Radius.large))
            .overlay(RoundedRectangle(cornerRadius: Radius.large).strokeBorder(.tint.opacity(0.25), lineWidth: 1))
            .contentShape(.rect(cornerRadius: Radius.large))
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .medium), trigger: spinning)
        .padding(.horizontal)
        .disabled(pool.isEmpty)
        .opacity(pool.isEmpty ? 0.5 : 1)
    }
}
