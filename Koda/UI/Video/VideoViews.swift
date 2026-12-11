import SwiftUI

struct VideoCard: View {
    var video: Video
    var compact = false
    var queue: [Video] = []
    /// Replaces the views and date line in the compact layout (the downloads list shows quality and size).
    var caption: String? = nil
    @Environment(VideoPlayerModel.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app
    @State private var choosingDownload = false

    private var downloads: VideoDownloadManager { .shared }

    var body: some View {
        Button { player.open(video, queue: queue) } label: {
            if compact {
                HStack(alignment: .top, spacing: 12) {
                    thumbnail.frame(width: 168, height: 94)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(video.title).font(KodaFont.sans(15, .medium, .subheadline)).lineLimit(2)
                        Text(video.channel).font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                        Text(caption ?? video.metaLine).font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    thumbnail.aspectRatio(16 / 9, contentMode: .fit)
                    HStack(alignment: .top, spacing: 10) {
                        if let avatar = video.channelAvatar {
                            Artwork(url: URL(string: avatar), cornerRadius: 18, placeholderIcon: "person.fill").frame(width: 36, height: 36)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(video.title).font(KodaFont.sans(17, .medium, .body)).lineLimit(2)
                            Text([video.channel, video.metaLine].filter { !$0.isEmpty }.joined(separator: " • "))
                                .font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu { menu }
        .sheet(isPresented: $choosingDownload) { VideoDownloadSheet(video: video) }
    }

    private var thumbnail: some View {
        Artwork(url: video.thumbnailURL, cornerRadius: compact ? 10 : 16, placeholderIcon: "play.rectangle")
            .overlay(alignment: .bottomTrailing) {
                if video.isLive {
                    Text("LIVE").font(KodaFont.sans(11, .bold, .caption2)).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.red, in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(6)
                } else if let d = video.durationText {
                    Text(d).font(.caption2.weight(.semibold).monospacedDigit()).padding(.horizontal, 6).padding(.vertical, 2)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(6)
                }
            }
            .overlay(alignment: .topLeading) {
                if downloads.isDownloaded(video.id) {
                    Image(systemName: "arrow.down.circle.fill").font(KodaFont.sans(11, .bold, .caption2))
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(6)
                        .accessibilityLabel("Downloaded")
                }
            }
            .overlay(alignment: .bottom) {
                if let entry = library.data.videoHistory.first(where: { $0.video.id == video.id }),
                   let fraction = WatchProgress.fraction(of: entry) {
                    GeometryReader { g in
                        Rectangle().fill(.red).frame(width: g.size.width * fraction, height: 3)
                    }
                    .frame(height: 3)
                    .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: compact ? 10 : 16, bottomTrailingRadius: compact ? 10 : 16))
                }
            }
    }

    @ViewBuilder private var menu: some View {
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
            if player.playNextInQueue(video) { app.showToast("Playing next") }
        }
        Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") {
            if player.addToQueue(video) { app.showToast("Added to queue") }
        }
        Button(library.isInWatchLater(video.id) ? "Remove from Watch Later" : "Watch Later", systemImage: "clock") { library.toggleWatchLater(video) }
        Button("Play as Audio", systemImage: "headphones") { MusicPlayer.shared.play([video.asSong], radio: true) }
        Button("Add Audio to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") { MusicPlayer.shared.addToQueue([video.asSong]) }
        if let item = downloads.items.first(where: { $0.id == video.id }) {
            VideoExportButtons(item: item)
            Button("Remove Download", systemImage: "trash") { downloads.delete(video.id) }
        } else if downloads.isInProgress(video.id) {
            Button("Cancel Download", systemImage: "xmark.circle") { downloads.cancel(video.id) }
        } else if !video.isLive {
            Button("Download…", systemImage: "arrow.down.circle") { choosingDownload = true }
        }
        if let channelId = video.channelId {
            Button("Go to Channel", systemImage: "person.crop.square") { app.navigate(.channel(channelId)) }
        }
        ShareLink(item: URL(string: "https://youtu.be/\(video.id)")!) { Label("Share", systemImage: "square.and.arrow.up") }
        Divider()
        Button("Not Interested", systemImage: "eye.slash") {
            if !library.data.hiddenVideos.contains(video.id) { library.data.hiddenVideos.append(video.id) }
            app.showToast("Hidden")
        }
        if let channelId = video.channelId {
            Button("Block Channel", systemImage: "hand.raised", role: .destructive) {
                library.hideChannel(ChannelSummary(id: channelId, name: video.channel, avatar: video.channelAvatar))
                app.showToast("Blocked \(video.channel)")
            }
        }
    }
}

struct VideoHomeView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var account
    @Environment(OfflineStore.self) private var offline
    @Environment(NetworkStatus.self) private var network
    @State private var topic = VideoTopic.all[0]
    /// Each topic's shelves, so going back to a chip shows what it had at once.
    @State private var feeds: [String: [VideoShelf]] = [:]
    @State private var stamps: [String: LoadStamp] = [:]
    @State private var errors: [String: String] = [:]
    @State private var loadingKey: String?
    /// Videos appended past the topic's first shelves, keyed like `feeds`.
    @State private var more: [String: [Video]] = [:]
    @State private var moreTokens: [String: String] = [:]
    @State private var moreDone: Set<String> = []
    @State private var moreLoading: Set<String> = []
    @State private var moreErrors: [String: String] = [:]
    @State private var moreVisible: Set<String> = []
    @State private var cachedAt: [String: Date] = [:]
    @AppStorage(HideShorts.key) private var hideShorts = false

    private var key: String { "\(topic.id)|\(account.active?.id.uuidString ?? "")" }

    var body: some View {
        let key = key
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 22) {
                UpdateBanner()
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: 8) {
                        HStack(spacing: 8) {
                            ForEach(VideoTopic.all) { t in
                                Button { topic = t } label: { Label(t.title, systemImage: t.icon).font(KodaFont.sans(15, .medium, .subheadline)) }
                                    .filterChip(selected: topic == t)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                let continueWatching = WatchProgress.continueWatching(library.data.videoHistory.filter { !library.isHidden($0.video) && !(hideShorts && $0.video.isShort) })
                if topic.source == .forYou, !continueWatching.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Continue watching").font(KodaFont.title3Bold).padding(.horizontal)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(continueWatching) { e in VideoCard(video: e.video).frame(width: 260) }
                            }.padding(.horizontal)
                        }
                    }
                }
                OfflineBanner(date: cachedAt[key])
                ContinueCard()
                if !hideShorts {
                    ShortsShelf(source: .search(topic.shortsQuery(language: InnerTube.shared.language)))
                }
                feed(key: key)
                moreSection(key: key)
            }
            .padding(.bottom, 24)
        }
        .navigationTitle("Home")
        .toolbarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { ModeSwitcher() } }
        .refreshable { await load(force: true) }
        .task(id: key) {
            // Show the last feed for this topic immediately, even offline.
            if feeds[key] == nil, let saved = offline.videoHome(key: cacheKey(key)), !saved.isEmpty {
                feeds[key] = saved
                cachedAt[key] = offline.videoHomeDate(key: cacheKey(key))
            }
            guard network.isOnline else { return }
            // Back on Home after a channel or playlist: keep the feed while it is fresh.
            await load(force: false)
        }
        .onChange(of: network.isOnline) { _, online in
            if online { Task { await load(force: true) } }
        }
    }

    private func cacheKey(_ key: String) -> String {
        "\(key)|\(InnerTube.shared.language)|\(InnerTube.shared.region)"
    }

    /// The videos past the topic's first shelves. YouTube's browse pages are finite, so the feed
    /// continues with a paged video search for the topic; it loads automatically when the footer
    /// scrolls into view, with a button in case the auto-load is missed.
    @ViewBuilder private func moreSection(key: String) -> some View {
        let videos = library.filtered(more[key] ?? []).withoutShorts(hideShorts)
        // Wait for the topic's own feed: loading a search page before it arrives would duplicate videos.
        if !videos.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("More videos").font(KodaFont.title3Bold).padding(.horizontal)
                VideoGrid(videos: videos)
            }
        }
        if feeds[key] == nil || !network.isOnline {
            EmptyView()
        } else if let error = moreErrors[key] {
            ErrorView(message: error) { Task { await loadMore(key: key) } }
        } else if !moreDone.contains(key) {
            Button { Task { await loadMore(key: key) } } label: {
                HStack(spacing: 8) {
                    if moreLoading.contains(key) { ProgressView() } else { Image(systemName: "arrow.down.circle") }
                    Text(moreLoading.contains(key) ? "Loading more…" : "Load more videos")
                }
                .font(KodaFont.sans(15, .medium, .subheadline))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
            .buttonStyle(.glass)
            .padding(.horizontal)
            .onScrollVisibilityChange(threshold: 0.05) { visible in
                if visible {
                    moreVisible.insert(key)
                    Task { await loadMore(key: key) }
                } else {
                    moreVisible.remove(key)
                }
            }
            .onChange(of: more[key]?.count) { _, _ in
                // The footer can stay on screen when a page is short: keep filling until it moves.
                if moreVisible.contains(key), !moreDone.contains(key) {
                    Task { await loadMore(key: key) }
                }
            }
        }
    }

    private func loadMore(key: String) async {
        guard feeds[key] != nil, !moreLoading.contains(key), !moreDone.contains(key) else { return }
        moreLoading.insert(key)
        moreErrors[key] = nil
        defer { moreLoading.remove(key) }
        do {
            let (results, next) = try await VideoAPI.search(topic.feedQuery(language: InnerTube.shared.language),
                                                           filter: .videos, continuation: moreTokens[key])
            guard !Task.isCancelled else { return }
            let videos = results.compactMap { if case .video(let v) = $0 { return v } else { return nil } }
            let known = Set((feeds[key] ?? []).flatMap { $0.videos.map(\.id) } + (more[key] ?? []).map(\.id))
            let fresh = videos.filter { !known.contains($0.id) && !library.isHidden($0) }
            more[key, default: []] += fresh
            moreTokens[key] = next?.isEmpty == false ? next : nil
            if moreTokens[key] == nil || fresh.isEmpty { moreDone.insert(key) }
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            moreErrors[key] = error.localizedDescription
        }
    }

    @ViewBuilder private func feed(key: String) -> some View {
        let shelves = (feeds[key] ?? []).map { s in var s = s; s.videos = library.filtered(s.videos).withoutShorts(hideShorts); return s }.filter { !$0.isEmpty }
        if shelves.isEmpty {
            if !network.isOnline {
                ContentUnavailableView("Nothing saved for this topic", systemImage: "wifi.slash",
                                       description: Text("Open this topic while online and it will be here next time."))
            } else if loadingKey == key || (feeds[key] == nil && errors[key] == nil) {
                LoadingView()
            } else if let error = errors[key] {
                ErrorView(message: error) { Task { await load(force: true) } }
            } else {
                ContentUnavailableView("Nothing here right now", systemImage: topic.icon,
                                       description: Text("Pull to refresh or choose another topic."))
            }
        } else if shelves.count == 1, shelves[0].playlists.isEmpty {
            VideoGrid(videos: shelves[0].videos)
        } else {
            ForEach(shelves) { shelf in VideoShelfRow(shelf: shelf) }
        }
    }

    private func load(force: Bool) async {
        guard network.isOnline else { return }
        let key = key, topic = topic
        if !force, feeds[key] != nil, stamps[key]?.isFresh(for: key) == true { return }
        if force {
            more[key] = nil
            moreTokens[key] = nil
            moreDone.remove(key)
            moreErrors[key] = nil
        }
        loadingKey = key
        defer { if loadingKey == key { loadingKey = nil } }
        do {
            let shelves: [VideoShelf]
            if topic.source == .forYou, AccountAPI.isSignedIn, let home = try? await AccountAPI.videoHome(), !home.isEmpty {
                shelves = [VideoShelf(id: "home", title: nil, videos: home)]
            } else {
                shelves = try await VideoAPI.feed(topic: topic, seeds: library.data.videoHistory.prefix(3).map(\.video.id))
            }
            feeds[key] = shelves
            offline.saveVideoHome(shelves, key: cacheKey(key))
            cachedAt[key] = nil
            stamps[key] = LoadStamp(key: key)
            errors[key] = nil
        } catch {
            // Switching chips cancels the request of the one left; that is not an error to show.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            errors[key] = error.localizedDescription
        }
    }
}

/// A titled, horizontally scrolling row of videos and playlists.
struct VideoShelfRow: View {
    var shelf: VideoShelf

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = shelf.title, !title.isEmpty {
                Text(title).font(KodaFont.title3Bold).lineLimit(1).padding(.horizontal)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(shelf.videos) { VideoCard(video: $0, queue: shelf.videos).frame(width: 260) }
                    ForEach(shelf.playlists) { VideoPlaylistCard(playlist: $0).frame(width: 220) }
                }
                .padding(.horizontal)
            }
        }
    }
}

/// A playlist (or podcast, or YouTube Music station) that opens the playlist page.
struct VideoPlaylistCard: View {
    var playlist: VideoPlaylistSummary
    var showsChannel = true

    var body: some View {
        NavigationLink(value: Route.videoPlaylist(playlist.id, playlist.title)) {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { Artwork(url: playlist.thumbnail.flatMap(URL.init(string:)), cornerRadius: 0, placeholderIcon: "list.bullet.rectangle") }
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .overlay(alignment: .bottomTrailing) {
                        if let c = playlist.count {
                            Label(c, systemImage: "list.bullet").font(KodaFont.sans(11, .bold, .caption2)).padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 5)).foregroundStyle(.white).padding(6)
                        }
                    }
                Text(playlist.title).font(KodaFont.sans(15, .medium, .subheadline)).lineLimit(2).multilineTextAlignment(.leading)
                if showsChannel, !playlist.channel.isEmpty {
                    Text(playlist.channel).font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: PrimitiveButtonStyle>(_ style: S) {
        make = { config in AnyView(Button(role: config.role, action: config.trigger) { config.label }.buttonStyle(style)) }
    }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

struct VideoSearchView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(OfflineStore.self) private var offline
    @Environment(NetworkStatus.self) private var network
    @State private var query = ""
    @State private var submitted = ""
    @State private var filter: VideoSearchFilter = .all
    @FocusState private var searchFocused: Bool
    @State private var sort: VideoSort = .relevance
    @State private var results: [VideoSearchResult] = []
    @State private var continuation: String?
    @State private var suggestions: [String] = []
    @State private var loading = false
    @State private var error: String?
    /// The running search, cancelled when a newer one starts so its results can't land last.
    @State private var searchTask: Task<Void, Never>?
    @AppStorage(HideShorts.key) private var hideShorts = false

    var body: some View {
        List {
            if submitted.isEmpty {
                let items = suggestions.isEmpty ? library.data.videoSearches : suggestions
                ForEach(items, id: \.self) { s in
                    Button { submit(s) } label: {
                        Label(s, systemImage: suggestions.isEmpty ? "clock.arrow.circlepath" : "magnifyingglass").foregroundStyle(.primary)
                    }
                }
                .onDelete { if suggestions.isEmpty { library.data.videoSearches.remove(atOffsets: $0) } }
                if items.isEmpty {
                    ContentUnavailableView("Search YouTube", systemImage: "play.rectangle.on.rectangle", description: Text("Videos, channels and playlists."))
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
            } else {
                // The same scrolling glass chips as music search, so the two searches look alike.
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: Spacing.xs) {
                        HStack(spacing: Spacing.xs) {
                            ForEach(VideoSearchFilter.allCases) { f in
                                Button { filter = f } label: { Text(f.title).font(KodaFont.sans(15, .medium, .subheadline)) }
                                    .filterChip(selected: filter == f)
                            }
                            if filter == .videos {
                                Menu { Picker("Sort", selection: $sort) { ForEach(VideoSort.allCases) { Text($0.title).tag($0) } } } label: {
                                    Image(systemName: "line.3.horizontal.decrease")
                                }
                                .filterChip(selected: false)
                                .accessibilityLabel("Sort")
                            }
                        }
                        .padding(.horizontal, Spacing.m)
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: Spacing.xxs, leading: 0, bottom: Spacing.xxs, trailing: 0))
                if loading && results.isEmpty { LoadingView().listRowBackground(Color.clear).listRowSeparator(.hidden) }
                if let error, results.isEmpty { ErrorView(message: error) { startSearch() }.listRowSeparator(.hidden) }
                let shown = results.withoutShorts(hideShorts)
                let videos = shown.compactMap { if case .video(let v) = $0 { v } else { nil } }
                ForEach(shown) { r in
                    switch r {
                    case .video(let v): if !library.isHidden(v) { VideoCard(video: v, compact: true, queue: videos) }
                    case .channel(let c):
                        NavigationLink(value: Route.channel(c.id)) {
                            HStack(spacing: 14) {
                                Artwork(url: c.avatar.flatMap(URL.init(string:)), cornerRadius: 34, placeholderIcon: "person.fill").frame(width: 68, height: 68)
                                VStack(alignment: .leading) { Text(c.name).font(KodaFont.headline); Text(c.subscribers ?? "").font(KodaFont.caption).foregroundStyle(.secondary) }
                            }
                        }
                    case .playlist(let p):
                        NavigationLink(value: Route.videoPlaylist(p.id, p.title)) {
                            HStack(alignment: .top, spacing: 12) {
                                Artwork(url: p.thumbnail.flatMap(URL.init(string:)), cornerRadius: 10, placeholderIcon: "list.bullet.rectangle")
                                    .frame(width: 168, height: 94)
                                    .overlay(alignment: .bottomTrailing) {
                                        if let c = p.count { Text(c).font(KodaFont.sans(11, .bold, .caption2)).padding(4).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(4) }
                                    }
                                VStack(alignment: .leading) { Text(p.title).font(KodaFont.sans(15, .medium, .subheadline)).lineLimit(2); Text(p.channel).font(KodaFont.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                if let continuation { ProgressView().frame(maxWidth: .infinity).task(id: continuation) { await loadMore() } }
            }
        }
        .listStyle(.plain)
        .readableContentWidth()
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Search YouTube")
        .searchFocused($searchFocused)
        .scrollDismissesKeyboard(.immediately)
        // Opening Search with nothing searched yet goes straight to typing.
        .task {
            // After the search field is in the bar; focusing earlier is ignored.
            guard submitted.isEmpty, query.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(350))
            searchFocused = true
        }
        .onSubmit(of: .search) { submit(query) }
        .onChange(of: query) { _, new in
            if new.isEmpty { searchTask?.cancel(); submitted = ""; results = []; continuation = nil }
        }
        // Debounced; typing again cancels the previous request.
        .task(id: query) {
            let q = query
            guard !q.isEmpty, q != submitted else { suggestions = []; return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = await VideoAPI.suggestions(q)
            guard !Task.isCancelled, q == query, q != submitted else { return }
            suggestions = found
        }
        .onChange(of: filter) { startSearch() }
        .onChange(of: sort) { startSearch() }
        .toolbar { ToolbarItem(placement: .principal) { ModeSwitcher() } }
    }

    private func submit(_ raw: String) {
        searchFocused = false
        let q = raw.decodingHTMLEntities
        query = q; submitted = q; suggestions = []
        if !IncognitoMode.isOn { library.addSearch(q, mode: .video) }
        startSearch()
    }

    private func startSearch() {
        searchTask?.cancel()
        searchTask = Task { await search() }
    }

    private func search() async {
        guard !submitted.isEmpty else { return }
        // The old query's next page must not load (or land) while the new one is on its way.
        loading = true; error = nil; continuation = nil
        let key = "video|\(submitted)|\(filter.rawValue)|\(sort.rawValue)|\(InnerTube.shared.language)"
        guard network.isOnline else {
            if let saved = offline.search([VideoSearchResult].self, key: key) {
                results = saved; error = nil
            } else {
                self.error = String(localized: "No connection. Search results you have opened before appear here.")
                results = []
            }
            loading = false
            return
        }
        do {
            let (found, next) = try await VideoAPI.search(submitted, filter: filter, sort: sort)
            guard !Task.isCancelled else { return }
            results = found; continuation = next
            offline.saveSearch(found, key: key)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            if let saved = offline.search([VideoSearchResult].self, key: key) {
                results = saved; self.error = nil
            } else {
                self.error = error.localizedDescription; results = []
            }
        }
        loading = false
    }

    private func loadMore() async {
        guard network.isOnline, let token = continuation else { return }
        do {
            let (more, next) = try await VideoAPI.search(submitted, filter: filter, continuation: token)
            // A new search started meanwhile: this page belongs to the old one.
            guard continuation == token else { return }
            let ids = Set(results.map(\.id))
            let fresh = more.filter { !ids.contains($0.id) }
            results += fresh
            // A page that adds nothing new would only bring the same spinner back.
            continuation = fresh.isEmpty ? nil : next
        } catch {
            // Scrolling the spinner away cancels the request; it should load again when it's back.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            continuation = nil
        }
    }
}

struct ChannelView: View {
    var channelId: String
    @Environment(LibraryStore.self) private var library
    @State private var page: ChannelPage?
    @State private var error: String?
    @State private var tab: ChannelTab?
    @State private var tabPages: [String: ChannelTabPage] = [:]
    @State private var tabErrors: [String: String] = [:]
    @State private var filter = ""
    @State private var sortNewest = true
    @State private var showAbout = false
    @AppStorage(HideShorts.key) private var hideShorts = false

    var body: some View {
        Group {
            if let page { content(page) }
            else if let error { ErrorView(message: error) { Task { await load() } } }
            else { LoadingView() }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task { if page == nil { await load() } }
        .sheet(isPresented: $showAbout) { if let page { ChannelAboutSheet(page: page) } }
    }

    private func load() async {
        do {
            let (p, t, c) = try await VideoAPI.channel(channelId)
            if let t { tabPages[t.id] = c }
            tab = t
            page = p
            error = nil
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            self.error = error.localizedDescription
        }
    }

    private func loadTab(_ tab: ChannelTab, page: ChannelPage) async {
        do {
            tabPages[tab.id] = try await VideoAPI.channelTab(page.id, tab: tab, name: page.name)
            tabErrors[tab.id] = nil
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            tabErrors[tab.id] = error.localizedDescription
        }
    }

    private func loadMore(_ tab: ChannelTab, page: ChannelPage) async {
        guard let current = tabPages[tab.id], let token = current.continuation else { return }
        let more: ChannelTabPage
        do {
            more = try await VideoAPI.channelTab(page.id, tab: tab, name: page.name, continuation: token)
        } catch {
            // Scrolling the spinner away cancels the request; it should load again when it's back.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            tabPages[tab.id]?.continuation = nil; return
        }
        // This page was already added (or the tab reloaded) while it was on its way.
        guard let latest = tabPages[tab.id], latest.continuation == token else { return }
        let videoIds = Set(latest.videos.map(\.id)), playlistIds = Set(latest.playlists.map(\.id))
        let videos = more.videos.filter { !videoIds.contains($0.id) }, playlists = more.playlists.filter { !playlistIds.contains($0.id) }
        tabPages[tab.id]?.videos += videos
        tabPages[tab.id]?.playlists += playlists
        // A page that adds nothing new would only bring the same spinner back.
        tabPages[tab.id]?.continuation = videos.isEmpty && playlists.isEmpty ? nil : more.continuation
    }

    private func content(_ page: ChannelPage) -> some View {
        let summary = ChannelSummary(id: page.id, name: page.name, avatar: page.avatar, subscribers: page.subscribers)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if let banner = page.banner {
                    Artwork(url: URL(string: banner), cornerRadius: 16).frame(height: 110).clipped().padding(.horizontal)
                }
                HStack(spacing: 14) {
                    Artwork(url: page.avatar.flatMap(URL.init(string:)), cornerRadius: 40, placeholderIcon: "person.fill").frame(width: 80, height: 80)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(page.name).font(KodaFont.title2).lineLimit(2)
                            if page.isVerified {
                                Image(systemName: "checkmark.seal.fill").foregroundStyle(.secondary).accessibilityLabel("Verified")
                            }
                        }
                        if let handle = page.handle { Text(handle).font(KodaFont.subheadline).foregroundStyle(.secondary) }
                        let counts = [page.subscribers, page.videoCount].compactMap { $0 }
                        if !counts.isEmpty { Text(counts.joined(separator: " • ")).font(KodaFont.subheadline).foregroundStyle(.secondary) }
                    }
                }
                .padding(.horizontal)
                Button { showAbout = true } label: {
                    HStack(alignment: .firstTextBaseline) {
                        if let d = page.description, !d.isEmpty {
                            Text(d).font(KodaFont.footnote).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                        } else {
                            Text("About").font(KodaFont.sans(13, .bold, .footnote))
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.forward").font(KodaFont.sans(13, .bold, .footnote)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
                .accessibilityLabel("About")
                Button { library.toggleSubscription(summary) } label: {
                    Label(library.isSubscribed(page.id) ? "Subscribed" : "Subscribe", systemImage: library.isSubscribed(page.id) ? "bell.fill" : "bell")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(library.isSubscribed(page.id) ? AnyPrimitiveButtonStyle(.glass) : AnyPrimitiveButtonStyle(.glassProminent))
                .controlSize(.large).padding(.horizontal)
                if page.hasShorts, !hideShorts { ShortsShelf(source: .channel(page.id)) }
                if page.contentTabs.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(page.contentTabs) { t in
                                    Button { tab = t } label: { Text(t.title).font(KodaFont.sans(15, .medium, .subheadline)) }
                                        .filterChip(selected: tab == t)
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                }
                if let tab { tabContent(tab, page: page) }
                else { tabItems(ChannelTabPage(videos: page.videos), tab: nil, page: page) }
            }
            .padding(.vertical)
        }
        .task(id: tab?.id) {
            if let tab, tabPages[tab.id] == nil { await loadTab(tab, page: page) }
        }
    }

    @ViewBuilder private func tabContent(_ tab: ChannelTab, page: ChannelPage) -> some View {
        if let items = tabPages[tab.id] {
            tabItems(items, tab: tab, page: page)
        } else if let message = tabErrors[tab.id] {
            ErrorView(message: message) { Task { await loadTab(tab, page: page) } }
        } else {
            LoadingView()
        }
    }

    @ViewBuilder private func tabItems(_ items: ChannelTabPage, tab: ChannelTab?, page: ChannelPage) -> some View {
        if tab?.kind == .playlists || tab?.kind == .podcasts {
            if items.playlists.isEmpty {
                ContentUnavailableView("No playlists", systemImage: "list.bullet.rectangle")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 14, alignment: .top)], alignment: .leading, spacing: 18) {
                    ForEach(items.playlists) { VideoPlaylistCard(playlist: $0, showsChannel: false) }
                }
                .padding(.horizontal)
            }
        } else {
            let uploads = items.videos.withoutShorts(hideShorts)
            let videos = uploads.filter { filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) }
            HStack {
                TextField("Search uploads", text: $filter).textFieldStyle(.roundedBorder)
                Button { sortNewest.toggle() } label: { Label(sortNewest ? "Newest" : "Oldest", systemImage: "arrow.up.arrow.down") }.buttonStyle(.glass)
            }
            .padding(.horizontal)
            if uploads.isEmpty {
                // While more pages are coming, the spinner below says so (a first page can be all Shorts).
                if items.continuation == nil || tab == nil { ContentUnavailableView("No videos", systemImage: "play.rectangle") }
            } else {
                VideoGrid(videos: sortNewest ? videos : videos.reversed(), spacing: 20)
            }
        }
        if let tab, let token = items.continuation {
            ProgressView().frame(maxWidth: .infinity).task(id: token) { await loadMore(tab, page: page) }
        }
    }
}

/// A channel's About panel: description, links and the details YouTube lists.
struct ChannelAboutSheet: View {
    var page: ChannelPage
    @Environment(\.dismiss) private var dismiss
    @State private var about: ChannelAbout?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                let description = about?.description ?? page.description
                if let description, !description.isEmpty {
                    Section("Description") { LinkedText(text: description) { _ in } }
                }
                if let links = about?.links, !links.isEmpty {
                    Section("Links") {
                        ForEach(links) { link in
                            Link(destination: link.url) {
                                Label {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(link.title).foregroundStyle(.primary)
                                        Text(link.display).font(KodaFont.caption).foregroundStyle(.tint)
                                    }
                                } icon: { Image(systemName: "link") }
                            }
                        }
                    }
                }
                Section("More info") {
                    if let url = about?.url ?? page.handle { row(url, "globe") }
                    if let s = about?.subscribers ?? page.subscribers { row(s, "person.2") }
                    if let v = about?.videos ?? page.videoCount { row(v, "play.rectangle") }
                    if let v = about?.views { row(v, "chart.line.uptrend.xyaxis") }
                    if let j = about?.joined { row(j, "info.circle") }
                    if let c = about?.country { row(c, "mappin.and.ellipse") }
                    if about == nil, page.aboutToken != nil, error == nil {
                        ProgressView().frame(maxWidth: .infinity)
                    }
                    if let error { Text(error).font(KodaFont.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle(page.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(role: .close) { dismiss() }
                }
            }
            .task {
                guard about == nil, let token = page.aboutToken else { return }
                do { about = try await VideoAPI.channelAbout(token: token) } catch { self.error = error.localizedDescription }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon).textSelection(.enabled)
    }
}

struct VideoPlaylistView: View {
    var playlistId: String
    var title: String
    @State private var videos: [Video] = []
    @State private var loadedTitle: String?
    @State private var error: String?
    @State private var loaded = false
    @State private var nextPage: String?
    @State private var loadingMore = false
    @Environment(VideoPlayerModel.self) private var player
    @Environment(LibraryStore.self) private var library

    var body: some View {
        List {
            if !videos.isEmpty {
                Button { player.playAll(library.filtered(videos)) } label: { Label("Play all", systemImage: "play.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(.glassProminent).controlSize(.large).listRowBackground(Color.clear)
            }
            ForEach(videos) { VideoCard(video: $0, compact: true, queue: videos) }
            if let token = nextPage {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .task(id: token) { await loadMore(token) }
            }
            if let error { ErrorView(message: error) { Task { await load() } } }
        }
        .listStyle(.plain)
        .readableContentWidth()
        .overlay {
            if videos.isEmpty && error == nil {
                if loaded { ContentUnavailableView("No videos", systemImage: "list.bullet.rectangle", description: Text("This playlist is empty.")) }
                else { LoadingView() }
            }
        }
        .navigationTitle(loadedTitle ?? title)
        .task { if !loaded { await load() } }
    }

    private func load() async {
        error = nil
        do {
            let (title, list, next) = try await VideoAPI.playlist(playlistId)
            loadedTitle = title
            videos = list
            nextPage = next
            error = nil
            loaded = true
        } catch {
            // Leaving the tab cancels the request: not a failure, and the next visit should retry.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            self.error = error.localizedDescription
            loaded = true
        }
    }

    private func loadMore(_ token: String) async {
        guard !loadingMore, nextPage == token else { return }
        loadingMore = true
        defer { loadingMore = false }
        do {
            let (more, next) = try await VideoAPI.playlistPage(continuation: token)
            guard !Task.isCancelled, nextPage == token else { return }
            let known = Set(videos.map(\.id))
            videos += more.filter { !known.contains($0.id) }
            nextPage = next == token ? nil : next
        } catch {
            if !Task.isCancelled, nextPage == token { nextPage = nil }
        }
    }
}

struct SubscriptionsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var account
    @State private var feed: [Video] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var loadStamp: LoadStamp?
    @State private var channelFilter: String?
    @State private var maxAgeDays = 0
    /// When each feed video went up: RSS's exact date, else worked out from the account feed's
    /// "3 hours ago".
    @State private var dates: [String: Date] = [:]
    @AppStorage(HideShorts.key) private var hideShorts = false

    /// The device's follows and the active account's channels.
    private var follows: [ChannelSummary] { library.subscriptions(for: account.active) }

    var body: some View {
        let follows = follows
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if !follows.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(follows) { c in
                                Button { channelFilter = channelFilter == c.id ? nil : c.id } label: {
                                    VStack {
                                        Artwork(url: c.avatar.flatMap(URL.init(string:)), cornerRadius: 30, placeholderIcon: "person.fill").frame(width: 60, height: 60)
                                            .overlay(Circle().stroke(.tint, lineWidth: channelFilter == c.id ? 3 : 0))
                                        Text(c.name).font(KodaFont.caption2).lineLimit(1).frame(width: 66)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                let visible = Self.filter(feed.withoutShorts(hideShorts), channel: channelFilter, maxAgeDays: maxAgeDays, dates: dates)
                VideoGrid(videos: visible, spacing: 20)
                if loading && feed.isEmpty { LoadingView() }
                if !loading && loaded && hasFollows {
                    // Every channel's feed normally has uploads, so an empty feed means they all failed.
                    if feed.isEmpty {
                        ErrorView(message: String(localized: "Couldn't load your subscriptions. Check your connection and try again.")) { Task { await load() } }
                    } else if visible.isEmpty {
                        ContentUnavailableView("No videos", systemImage: "line.3.horizontal.decrease.circle", description: Text("Nothing matches these filters."))
                    }
                }
            }
            .padding(.vertical)
        }
        .overlay {
            if !hasFollows {
                ContentUnavailableView("No subscriptions", systemImage: "rectangle.stack.badge.person.crop", description: Text("Subscribe to channels from their page. Follows stay on this iPhone."))
            }
        }
        .navigationTitle("Subscriptions")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Uploaded", selection: $maxAgeDays) {
                        Text("Any time").tag(0); Text("Today").tag(1); Text("This week").tag(7); Text("This month").tag(30)
                    }
                    NavigationLink(value: Route.subscriptionsManage) { Label("Manage", systemImage: "person.2") }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                .accessibilityLabel("Filter")
            }
        }
        .refreshable { await load() }
        .onChange(of: account.active?.id) { channelFilter = nil }
        .task(id: "\(follows.count)|\(account.active?.id.uuidString ?? "")") {
            // One RSS request per followed channel: don't send them all again on every return to this tab.
            let key = "\(follows.count)|\(account.active?.id.uuidString ?? "")"
            guard loadStamp?.isFresh(for: key) != true else { return }
            // Another account's channels: don't show its uploads while this account's load runs.
            if let loadedKey = loadStamp?.key, loadedKey != key {
                feed = []
                dates = [:]
                loaded = false
            }
            await load()
            if !Task.isCancelled, !feed.isEmpty { loadStamp = LoadStamp(key: key) }
        }
    }

    private var hasFollows: Bool { !follows.isEmpty || account.isSignedIn }

    /// The feed narrowed to one channel and to uploads newer than `maxAgeDays` (0: any time).
    /// A video whose date is unknown is left out once an age is chosen.
    static func filter(_ feed: [Video], channel: String?, maxAgeDays: Int, dates: [String: Date], now: Date = .now) -> [Video] {
        let cutoff = maxAgeDays > 0 ? Calendar.current.date(byAdding: .day, value: -maxAgeDays, to: now) : nil
        return feed.filter { v in
            guard channel == nil || v.channelId == channel else { return false }
            guard let cutoff else { return true }
            guard let date = dates[v.id] ?? v.publishedDate else { return false }
            return date >= cutoff
        }
    }

    private func load() async {
        loading = true; defer { loading = false; if !Task.isCancelled { loaded = true } }
        let follows = follows
        let ids = follows.map(\.id)
        let avatars = Dictionary(follows.map { ($0.id, $0.avatar) }, uniquingKeysWith: { a, _ in a })
        var all: [Video] = []
        await withTaskGroup(of: [Video].self) { group in
            for id in ids { group.addTask { await VideoAPI.rssFeed(channelId: id) } }
            if AccountAPI.isSignedIn { group.addTask { (try? await AccountAPI.subscriptionsFeed()) ?? [] } }
            for await vids in group { all += vids }
        }
        // Cancelled (the account or the follows changed, or the tab left): the requests came back
        // empty, and an empty feed here would replace the good one and show the error.
        guard !Task.isCancelled else { return }
        var seen = Set<String>()
        all = all.filter { seen.insert($0.id).inserted }
        feed = library.filtered(all.map { var v = $0; v.channelAvatar = v.channelAvatar ?? v.channelId.flatMap { avatars[$0] ?? nil }; return v })

        // The account feed arrives newest-first without dates and keeps YouTube's order; device-only
        // follows from RSS carry dates and follow it, newest first.
        feed = feed.filter { $0.publishedDate == nil }
            + feed.filter { $0.publishedDate != nil }.sorted { $0.publishedDate! > $1.publishedDate! }
        let now = Date.now
        dates = Dictionary(feed.compactMap { v in (v.publishedDate ?? PublishedDate.parse(v.published, now: now)).map { (v.id, $0) } },
                           uniquingKeysWith: { a, _ in a })
    }
}

struct ManageSubscriptionsView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var account
    var body: some View {
        let follows = library.subscriptions(for: account.active)
        List {
            ForEach(follows) { c in
                NavigationLink(value: Route.channel(c.id)) {
                    HStack {
                        Artwork(url: c.avatar.flatMap(URL.init(string:)), cornerRadius: 20, placeholderIcon: "person.fill").frame(width: 40, height: 40)
                        Text(c.name)
                    }
                }
            }
            .onDelete { idx in idx.map { follows[$0].id }.forEach { library.unsubscribe($0) } }
        }
        .navigationTitle("Subscriptions")
        .toolbar { EditButton() }
    }
}

struct HiddenItemsView: View {
    @Environment(LibraryStore.self) private var library
    var body: some View {
        List {
            Section("Blocked channels") {
                ForEach(library.data.hiddenChannels) { Text($0.name) }.onDelete { library.data.hiddenChannels.remove(atOffsets: $0) }
            }
            Section("Hidden videos") {
                Text("\(library.data.hiddenVideos.count) videos hidden")
                if !library.data.hiddenVideos.isEmpty { Button("Unhide all") { library.data.hiddenVideos.removeAll() } }
            }
        }
        .navigationTitle("Hidden")
    }
}

enum VideoListKind { case history, watchLater, liked }

struct VideoListView: View {
    var kind: VideoListKind
    @Environment(LibraryStore.self) private var library
    var body: some View {
        let entries: [VideoEntry] = switch kind {
        case .history: library.data.videoHistory
        case .watchLater: library.data.watchLater
        case .liked: library.data.likedVideos
        }
        let videos = entries.map(\.video)
        List {
            ForEach(videos) { VideoCard(video: $0, compact: true, queue: videos) }
                .onDelete { idx in
                    switch kind {
                    case .history: library.data.videoHistory.remove(atOffsets: idx)
                    case .watchLater: library.data.watchLater.remove(atOffsets: idx)
                    case .liked: library.data.likedVideos.remove(atOffsets: idx)
                    }
                }
        }
        .listStyle(.plain)
        .readableContentWidth()
        .overlay { if videos.isEmpty { ContentUnavailableView("Nothing here yet", systemImage: "play.rectangle") } }
        .navigationTitle(kind == .history ? Text("History") : kind == .watchLater ? Text("Watch Later") : Text("Liked videos"))
    }
}

struct VideoLibraryView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var account
    @Environment(VideoPlaybackCache.self) private var videoCache
    var body: some View {
        List {
            if account.isSignedIn {
                Section {
                    NavigationLink(value: Route.videoPlaylist("WL", String(localized: "Watch Later"))) { Label("Watch Later", systemImage: "clock.badge.checkmark") }
                    NavigationLink(value: Route.videoPlaylist("LL", String(localized: "Liked videos"))) { Label("Liked videos", systemImage: "hand.thumbsup") }
                    NavigationLink(value: Route.accountHistory) { Label("Watch history", systemImage: "clock.arrow.circlepath") }
                } header: { Label(account.active?.name ?? "YouTube", systemImage: "person.crop.circle") }
            }
            Section {
                link(.offline, "Available offline", "internaldrive.fill", .mint,
                     VideoDownloadManager.shared.items.count + videoCache.entries.count)
                link(.videoHistory, "History", "clock.fill", .orange, library.data.videoHistory.count)
                link(.watchLater, "Watch Later", "clock.badge.checkmark.fill", .blue, library.data.watchLater.count)
                link(.likedVideos, "Liked videos", "hand.thumbsup.fill", .pink, library.data.likedVideos.count)
                link(.videoDownloads, "Downloads", "arrow.down.circle.fill", .indigo, VideoDownloadManager.shared.items.count)
                link(.subscriptionsManage, "Subscriptions", "person.2.fill", .green, library.subscriptions(for: account.active).count)
                link(.hidden, "Hidden & blocked", "eye.slash.fill", .gray, library.data.hiddenChannels.count + library.data.hiddenVideos.count)
            }
            if !library.data.videoHistory.isEmpty {
                Section("Recently watched") {
                    ForEach(library.data.videoHistory.prefix(10)) { VideoCard(video: $0.video, compact: true) }
                }
            }
        }
        .readableContentWidth()
        .navigationTitle("Library")
        .toolbar { ToolbarItem(placement: .principal) { ModeSwitcher() } }
    }

    private func link(_ route: Route, _ title: LocalizedStringKey, _ icon: String, _ color: Color, _ count: Int) -> some View {
        NavigationLink(value: route) {
            HStack {
                Label { Text(title) } icon: {
                    Image(systemName: icon).foregroundStyle(.white).frame(width: 30, height: 30).background(color.gradient, in: RoundedRectangle(cornerRadius: 8))
                }
                Spacer()
                // No "0": in Arabic its digit (٠) reads as a stray dot.
                if count > 0 { Text(count, format: .number).foregroundStyle(.secondary).monospacedDigit() }
            }
        }
    }
}

/// The account's YouTube watch history.
struct AccountHistoryView: View {
    @State private var videos: [Video] = []
    @State private var loading = true
    @State private var error: String?
    var body: some View {
        List { ForEach(videos) { VideoCard(video: $0, compact: true, queue: videos) } }
            .listStyle(.plain)
            .readableContentWidth()
            .overlay {
                if loading { LoadingView() }
                else if let error, videos.isEmpty { ErrorView(message: error) { Task { await load() } } }
                else if videos.isEmpty { ContentUnavailableView("Nothing here yet", systemImage: "clock") }
            }
            .navigationTitle("Watch history")
            .task { await load() }
    }

    private func load() async {
        loading = true; defer { loading = false }
        do { videos = try await AccountAPI.watchHistory(); error = nil }
        catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            self.error = error.localizedDescription
        }
    }
}
