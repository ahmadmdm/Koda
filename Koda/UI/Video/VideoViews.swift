import SwiftUI

struct VideoCard: View {
    @Environment(\.videoTheme) private var theme
    var video: Video
    var compact = false
    var queue: [Video] = []
    /// Replaces the views and date line in the compact layout (the downloads list shows quality and size).
    var caption: String? = nil
    /// Classic's full-width feed on iPhone: the thumbnail runs edge to edge with square corners and the
    /// text row keeps its own margin.
    var edgeToEdge = false
    var spotlight: TrendingCover.Placement?
    @Environment(VideoPlayerModel.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app
    @Environment(\.m3) private var m3
    @State private var choosingDownload = false

    private var downloads: VideoDownloadManager { .shared }

    var body: some View {
        Group {
            if theme.isClassic && edgeToEdge && !compact {
                ClassicCard(video: video, queue: queue) { menu }
            } else {
                Button { player.open(video, queue: queue) } label: { cardLabel }.buttonStyle(.plain)
            }
        }
        .contextMenu { menu }
        .sheet(isPresented: $choosingDownload) { VideoDownloadSheet(video: video) }
    }

    @ViewBuilder private var cardLabel: some View {
        let expressive = !theme.isClassic && m3 != nil
        let secondary = expressive ? m3SecondaryStyle(m3) : AnyShapeStyle(.secondary)
        if let spotlight {
            TrendingCover(video: video, placement: spotlight, downloaded: downloads.isDownloaded(video.id),
                          progress: library.data.videoHistory.first { $0.video.id == video.id }.flatMap(WatchProgress.fraction))
        } else if theme.isClassic {
            classicLabel
        } else if compact {
            HStack(alignment: .top, spacing: 12) {
                thumbnail.frame(width: 168, height: 94)
                VStack(alignment: .leading, spacing: 4) {
                    Text(video.title)
                        .font(expressive ? M3Type.titleSmall.font : theme.font.sans(15, .medium, .subheadline))
                        .foregroundStyle(m3?.onSurface ?? Color.primary)
                        .lineLimit(2)
                    Text(video.channel)
                        .font(expressive ? M3Type.bodySmall.font : theme.font.caption)
                        .foregroundStyle(secondary).lineLimit(1)
                    VideoMetadataLine(video: video, caption: caption)
                        .font(expressive ? M3Type.bodySmall.font : theme.font.caption).foregroundStyle(secondary)
                }
                Spacer(minLength: 0)
            }
        } else {
            VStack(alignment: .leading, spacing: expressive ? 12 : 10) {
                thumbnail.aspectRatio(16 / 9, contentMode: .fit)
                HStack(alignment: .top, spacing: 10) {
                    if let avatar = video.channelAvatar {
                        Artwork(url: URL(string: avatar), cornerRadius: 18, placeholderIcon: "person.fill").frame(width: 36, height: 36)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        // Two lines kept even for a short title: every card in a feed is the same height,
                        // so the lazy grids measure ahead exactly and scrolling never jumps.
                        Text(video.title)
                            .font(expressive ? M3Type.titleMedium.font : theme.font.sans(17, .medium, .body))
                            .foregroundStyle(m3?.onSurface ?? Color.primary)
                            .lineLimit(2, reservesSpace: true)
                        VideoMetadataLine(video: video, includeChannel: true)
                            .font(expressive ? M3Type.labelMedium.font : theme.font.caption)
                            .foregroundStyle(secondary)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// Classic: a compact row (thumbnail on the leading side, text beside it), or a feed card with the
    /// channel avatar, a two-line title and "channel · views · age" under the thumbnail.
    @ViewBuilder private var classicLabel: some View {
        if compact {
            HStack(alignment: .top, spacing: 12) {
                thumbnail.frame(width: 160, height: 90)
                VStack(alignment: .leading, spacing: 4) {
                    Text(video.title).font(.system(.subheadline, weight: .medium)).lineLimit(2).multilineTextAlignment(.leading)
                    Text(video.channel).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    VideoMetadataLine(video: video, caption: caption, separator: " · ")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        } else {
            VStack(alignment: .leading, spacing: 12) {
                thumbnail.aspectRatio(16 / 9, contentMode: .fit)
                HStack(alignment: .top, spacing: 12) {
                    // Always there (a placeholder without an avatar), so every title lines up.
                    Artwork(url: video.channelAvatar.flatMap(URL.init(string:)), cornerRadius: 18, placeholderIcon: "person.fill")
                        .frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 4) {
                        // Two lines kept even for a short title, as in the default theme: equal card heights.
                        Text(video.title).font(.system(.callout, weight: .medium)).lineLimit(2, reservesSpace: true)
                            .multilineTextAlignment(.leading)
                        VideoMetadataLine(video: video, includeChannel: true, separator: " · ")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, edgeToEdge ? Spacing.s : 0)
            }
            .contentShape(Rectangle())
        }
    }

    private var thumbnailRadius: CGFloat {
        if theme.isClassic { return edgeToEdge && !compact ? 0 : compact ? 8 : Radius.medium }
        // Material 3 Expressive's larger, rounder media corners (20 compact, 28 cards).
        if m3 != nil { return compact ? M3Shapes.medium : M3Shapes.large }
        return compact ? Radius.medium : Radius.thumbnail
    }

    private var thumbnail: some View {
        let radius = thumbnailRadius
        let classic = theme.isClassic
        return Artwork(url: video.thumbnailURL, cornerRadius: radius, placeholderIcon: "play.rectangle")
            .overlay(alignment: .bottomTrailing) {
                if video.isLive {
                    Group {
                        if classic { Label("LIVE", systemImage: "dot.radiowaves.left.and.right").labelStyle(.titleAndIcon) } else { Text("LIVE") }
                    }
                    .font(theme.font.badge).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(classic ? ClassicPalette.red : .red, in: RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)).foregroundStyle(.white).padding(6)
                } else if let d = video.durationText {
                    Text(LocaleDigits.localize(d)).font(theme.font.badge).padding(.horizontal, classic ? 4 : 6).padding(.vertical, 2)
                        .background(.black.opacity(classic ? 0.8 : 0.75), in: RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)).foregroundStyle(.white)
                        .padding(classic ? 8 : 6)
                }
            }
            .overlay(alignment: .topLeading) {
                if downloads.isDownloaded(video.id) {
                    Image(systemName: "arrow.down.circle.fill").font(theme.font.sans(11, .bold, .caption2))
                        .padding(.horizontal, 5).padding(.vertical, 3)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: Radius.badge, style: .continuous)).foregroundStyle(.white).padding(6)
                        .accessibilityLabel("Downloaded")
                }
            }
            .overlay(alignment: .bottom) {
                if let entry = library.data.videoHistory.first(where: { $0.video.id == video.id }),
                   let fraction = WatchProgress.fraction(of: entry) {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            // Classic shows the unwatched part as a faint track, as familiar players do.
                            if classic { Rectangle().fill(.white.opacity(0.35)) }
                            Rectangle().fill(classic ? ClassicPalette.red : .red).frame(width: g.size.width * fraction)
                        }
                    }
                    .frame(height: 3)
                    .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius, style: .continuous))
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
            NotInterestedActions.hide(video, library: library, app: app)
        }
        if let channelId = video.channelId, !channelId.isEmpty {
            Button("Block Channel", systemImage: "hand.raised", role: .destructive) {
                NotInterestedActions.block(video, library: library, app: app)
            }
        }
    }
}

struct VideoHomeView: View {
    @StoredVideoTheme private var theme
    @Environment(\.m3) private var m3
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var account
    @Environment(OfflineStore.self) private var offline
    @Environment(NetworkStatus.self) private var network
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(HideShorts.key) private var hideShorts = false
    // Read so a change of content language or region gives Home a new key (and its own feed).
    @AppStorage("contentLanguage") private var languageSetting: String?
    @AppStorage("contentRegion") private var regionSetting: String?
    /// The feeds live in a store, not in this view: returning from a video, the mini player or another
    /// tab shows the same chip, shelves and pages, and only an explicit change loads anything.
    private var store: VideoFeedStore { .shared }

    private var topic: VideoTopic { store.topic }
    private var custom: HomeCustomization { .shared }
    private var classicPhone: Bool { theme.isClassic && UIDevice.current.userInterfaceIdiom == .phone }
    private var cinematic: Bool { topic == .hype && !theme.isClassic }
    @State private var originalLeaderboard = false
    private var market: VideoMarket { .current }
    private var shortsQuery: String {
        let base = topic.shortsQuery(language: market.language)
        if topic == .hype || topic.source == .forYou { return base + " " + market.searchName }
        return base
    }

    private var key: String {
        _ = (languageSetting, regionSetting)
        var source = topic.id
        if topic == .hype { source += originalLeaderboard ? "-youtube" : "-local" }
        if topic.source == .forYou { source += "-v2-" + (library.activeProfile?.id.uuidString ?? "default") }
        return VideoFeedStore.homeKey(topic: source, account: account.active?.id.uuidString,
                                      language: market.language, region: market.region)
    }

    /// Continue watching as of Home's last load, with each entry's latest progress.
    private var continueWatching: [VideoEntry] {
        let history = library.data.videoHistory
        let ids = store.continueIDs ?? WatchProgress.continueWatching(history).map(\.video.id)
        let byId = Dictionary(history.map { ($0.video.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byId[$0] }.filter { !library.isHidden($0.video) && !(hideShorts && $0.video.isShort) }
    }

    var body: some View {
        let key = key
        // The video topics in the viewer's saved order, hidden ones left out (Settings › Home sections).
        let topics = custom.visibleTopics
        ScrollView {
            // A plain VStack: the feed is one lazy grid inside it. A LazyVStack around the grid kept
            // re-estimating the grid's height (thousands of points either way) as it scrolled, so the
            // page jumped back; the grid alone lays out lazily and exactly.
            VStack(alignment: .leading, spacing: cinematic ? 14 : 22) {
                UpdateBanner()
                if !classicPhone {
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(topics) { t in
                                    if cinematic && topic == t {
                                        Button { store.topic = t } label: {
                                            Label(t.title, systemImage: t.icon)
                                                .font(KodaFont.sans(15, .bold, .subheadline))
                                                .foregroundStyle(.black)
                                                .padding(.horizontal, 14).frame(minHeight: 34)
                                                .background(TrendingStyle.bronze, in: Capsule())
                                        }
                                        .buttonStyle(.plain).accessibilityAddTraits(.isSelected)
                                    } else {
                                        Button { store.topic = t } label: {
                                            if theme.isClassic {
                                                Text(t.title)
                                            } else {
                                                Label(t.title, systemImage: t.icon)
                                                    .font(m3 != nil ? M3Type.labelLarge.font : theme.font.sans(15, .medium, .subheadline))
                                            }
                                        }
                                        .videoChip(selected: topic == t, theme: theme)
                                    }
                                }
                            }
                            .padding(.horizontal)
                        }
                    }
                }
                if topic == .hype {
                    Picker("Trending source", selection: $originalLeaderboard) {
                        Text(verbatim: market.name).tag(false)
                        Text("YouTube Hype").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                }
                if store.feeds[key] != nil || store.loadedAt[key] != nil || store.cachedAt[key] != nil {
                    RefreshStatusBar(updated: store.loadedAt[key] ?? store.cachedAt[key],
                                     loading: store.loadingKey == key,
                                     font: theme.font.caption,
                                     tint: theme.isClassic ? ClassicPalette.red : .accentColor) {
                        Task { await load(key: key) }
                    }
                    .padding(.horizontal)
                }
                let continueWatching = continueWatching
                if !classicPhone, topic.source == .forYou, continueWatching.count > 1 {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Continue watching")
                            .font(m3 != nil && !theme.isClassic ? M3Type.titleLarge.font : theme.font.title3Bold)
                            .padding(.horizontal)
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 14) {
                                ForEach(continueWatching) { e in VideoCard(video: e.video).frame(width: 260) }
                            }.padding(.horizontal)
                        }
                    }
                }
                OfflineBanner(date: store.cachedAt[key])
                // The same snapshot as the row: it doesn't come and go as a video opens and minimizes.
                if classicPhone, !continueWatching.isEmpty {
                    ClassicContinueRow(entries: continueWatching)
                }
                if !classicPhone, let first = continueWatching.first, topic.source != .forYou || continueWatching.count == 1 {
                    if cinematic { TrendingResume(entry: first) } else { ContinueCard(videoEntry: first) }
                }
                if !cinematic && !hideShorts && (topic.source != .forYou || classicPhone) {
                    ShortsShelf(source: .search(shortsQuery))
                }
                feed(key: key)
                moreSection(key: key)
            }
            .padding(.bottom, 24)
        }
        .safeAreaInset(edge: .top, spacing: 0) { if classicPhone { ClassicHeader() } }
        .toolbar(classicPhone ? .hidden : .automatic, for: .navigationBar)
        .background { if cinematic { TrendingStyle.Background() } }
        .videoPageBackground(theme)
        .videoThemeRoot(theme)
        .navigationTitle("Home")
        .toolbarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .principal) { ModeSwitcher() } }
        .refreshable { await load(key: key) }
        .task(id: key) {
            if store.continueIDs == nil { snapshotContinueWatching() }
            // Show the last feed for this topic immediately, even offline.
            if store.feeds[key] == nil, let saved = offline.videoHome(key: key), !saved.isEmpty {
                store.feeds[key] = saved
                store.cachedAt[key] = offline.videoHomeDate(key: key)
            }
            // The same key as last time: Home came back (after a video, the mini player, a channel or
            // another tab) and keeps what it shows. A new key is a chip, account or region change, and
            // loads unless that feed is here and recent.
            let changed = store.shownKey != key
            store.shownKey = key
            guard network.isOnline else { return }
            let hasLiveFeed = store.feeds[key] != nil && store.cachedAt[key] == nil
            if FeedFreshness.needsLoad(hasContent: hasLiveFeed, loadedAt: store.loadedAt[key],
                                       trigger: changed ? .revisit : .reappear) {
                await load(key: key)
            }
        }
        .onChange(of: topics.map(\.key), initial: true) { _, keys in
            // Hiding the topic on screen in Settings moves Home to the first topic still shown.
            guard !keys.contains(store.topic.key) else { return }
            let visible = HomeCustomization.shared.visibleTopics
            if let first = visible.first { store.topic = first }
        }
        .onChange(of: regionSetting) { _, _ in originalLeaderboard = false }
        .onChange(of: library.activeProfile?.id) { _, _ in snapshotContinueWatching() }
        .onChange(of: network.isOnline) { _, online in
            if online { revisit() }
        }
        .onChange(of: scenePhase) { _, phase in
            // Back in the app after a while: a feed older than half an hour loads again.
            if phase == .active { revisit() }
        }
    }

    private func revisit() {
        let key = key
        guard network.isOnline, store.loadingKey != key,
              FeedFreshness.needsLoad(hasContent: store.feeds[key] != nil && store.cachedAt[key] == nil,
                                      loadedAt: store.loadedAt[key], trigger: .revisit) else { return }
        Task { await load(key: key) }
    }

    private func snapshotContinueWatching() {
        store.continueIDs = WatchProgress.continueWatching(library.data.videoHistory).map(\.video.id)
    }

    /// The videos past the topic's first shelves. YouTube's browse pages are finite, so the feed
    /// continues with a paged video search for the topic; it loads automatically when the footer
    /// scrolls into view, with a button in case the auto-load is missed.
    @ViewBuilder private func moreSection(key: String) -> some View {
        let videos = library.filtered(store.more[key] ?? []).withoutShorts(hideShorts)
        // Wait for the topic's own feed: loading a search page before it arrives would duplicate videos.
        if !videos.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("More videos")
                    .font(m3 != nil && !theme.isClassic ? M3Type.titleLarge.font : theme.font.title3Bold)
                    .padding(.horizontal)
                VideoGrid(videos: videos)
            }
        }
        let needsWeeklyRefresh = store.feeds[key]?.first?.id == VideoAPI.HomePage.weeklyID && store.moreTokens[key] == nil
        if store.feeds[key] == nil || !network.isOnline || needsWeeklyRefresh {
            EmptyView()
        } else if let error = store.moreErrors[key] {
            ErrorView(message: error) { Task { await loadMore(key: key) } }
        } else if !store.moreDone.contains(key) {
            Button { Task { await loadMore(key: key) } } label: {
                HStack(spacing: 8) {
                    if store.moreLoading.contains(key) { ProgressView() } else { Image(systemName: "arrow.down.circle") }
                    Text(store.moreLoading.contains(key) ? "Loading more…" : "Load more videos")
                }
                .font(theme.font.sans(15, .medium, .subheadline))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
            }
            .prominentButton(compact: true)
            .padding(.horizontal)
            .onScrollVisibilityChange(threshold: 0.05) { visible in
                if visible {
                    store.moreVisible.insert(key)
                    Task { await loadMore(key: key) }
                } else {
                    store.moreVisible.remove(key)
                }
            }
            .onChange(of: store.more[key]?.count) { _, _ in
                // The footer can stay on screen when a page is short: keep filling until it moves.
                if store.moreVisible.contains(key), !store.moreDone.contains(key) {
                    Task { await loadMore(key: key) }
                }
            }
        }
    }

    private func loadMore(key: String) async {
        guard key == self.key, store.feeds[key] != nil, !store.moreLoading.contains(key), !store.moreDone.contains(key) else { return }
        let topic = topic
        let loadedAt = store.loadedAt[key]
        // The offline copy doesn't persist YouTube's short-lived continuation token.
        let weekly = store.feeds[key]?.first?.id == VideoAPI.HomePage.weeklyID
        if weekly && store.moreTokens[key] == nil { return }
        store.moreLoading.insert(key)
        store.moreErrors[key] = nil
        defer { store.moreLoading.remove(key) }
        do {
            let videos: [Video]
            let next: String?
            if weekly || topic == .hype || topic.source == .forYou {
                (videos, next) = try await VideoAPI.weeklyVideos(market: market, continuation: store.moreTokens[key])
            } else {
                let page = try await VideoAPI.search(topic.feedQuery(language: InnerTube.shared.language),
                                                     filter: .videos, continuation: store.moreTokens[key])
                videos = page.0.compactMap { if case .video(let v) = $0 { return v } else { return nil } }
                next = page.1
            }
            // A refresh may have switched between the leaderboard and weekly feed.
            guard !Task.isCancelled, key == self.key, store.loadedAt[key] == loadedAt else { return }
            let known = Set((store.feeds[key] ?? []).flatMap { $0.videos.map(\.id) } + (store.more[key] ?? []).map(\.id))
            let watched = topic.source == .forYou ? Set(library.data.videoHistory.prefix(100).map(\.id)) : []
            let fresh = videos.filter { !known.contains($0.id) && !watched.contains($0.id) && !library.isHidden($0) }
            store.more[key, default: []] += fresh
            store.moreTokens[key] = next?.isEmpty == false ? next : nil
            if store.moreTokens[key] == nil || fresh.isEmpty { store.moreDone.insert(key) }
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            guard store.loadedAt[key] == loadedAt else { return }
            store.moreErrors[key] = error.localizedDescription
        }
    }

    @ViewBuilder private func feed(key: String) -> some View {
        let shelves = (store.feeds[key] ?? []).map { s in var s = s; s.videos = library.filtered(s.videos).withoutShorts(hideShorts); return s }.filter { !$0.isEmpty }
        if shelves.isEmpty {
            if !network.isOnline {
                IllustratedEmptyState(image: AppArt.emptyOffline, title: "Nothing saved for this topic",
                                      message: "Open this topic while online and it will be here next time.")
            } else if store.loadingKey == key || (store.feeds[key] == nil && store.errors[key] == nil) {
                VideoFeedSkeleton()
            } else if let error = store.errors[key] {
                ErrorView(message: error) { Task { await load(key: key) } }
            } else {
                EmptyState("Nothing here right now", systemImage: topic.icon,
                                       description: Text("Pull to refresh or choose another topic."))
            }
        } else if classicPhone && topic != .hype {
            ClassicTopicFeed(shelves: shelves, live: topic.key == "Live")
        } else if topic.source == .forYou, let first = shelves.first {
            let discovery = first.id == "discover"
            VStack(alignment: .leading, spacing: 5) {
                Label {
                    if discovery { Text("Discover in \(market.name)") } else { Text("Picked for you") }
                } icon: {
                    Image(systemName: discovery ? "globe" : "sparkles").foregroundStyle(.tint)
                }
                .font(theme.font.title2).accessibilityAddTraits(.isHeader)
                if !discovery {
                    Text("A mix of channels based on your interests")
                        .font(theme.font.footnote).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            VideoGrid(videos: Array(first.videos.prefix(3)), queue: first.videos)
            if !hideShorts { ShortsShelf(source: .search(shortsQuery)) }
            if first.videos.count > 3 {
                VideoGrid(videos: Array(first.videos.dropFirst(3)), queue: first.videos)
            }
        } else if cinematic, let first = store.feeds[key]?.first, !first.videos.isEmpty {
            TrendingShowcase(shelf: first)
            if !hideShorts {
                ShortsShelf(source: .search(shortsQuery))
            }
            // The spotlight replaces only the first row's videos. Preserve playlists and all categories.
            ForEach(shelves) { shelf in
                if shelf.id != first.id {
                    VideoShelfRow(shelf: shelf)
                } else if !shelf.playlists.isEmpty {
                    VideoShelfRow(shelf: VideoShelf(id: shelf.id, title: shelf.title, playlists: shelf.playlists))
                }
            }
        } else if shelves.count == 1, shelves[0].playlists.isEmpty {
            if shelves[0].id == VideoAPI.HomePage.weeklyID {
                Text("Popular videos this week")
                    .font(m3 != nil && !theme.isClassic ? M3Type.titleLarge.font : theme.font.title3Bold)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal)
            }
            VideoGrid(videos: shelves[0].videos)
        } else {
            ForEach(shelves) { shelf in VideoShelfRow(shelf: shelf) }
        }
    }

    private func load(key: String) async {
        guard network.isOnline else { return }
        guard key == self.key else { return }
        let topic = topic
        let market = market
        store.loadingKey = key
        defer { if store.loadingKey == key { store.loadingKey = nil } }
        do {
            let page: VideoAPI.HomePage
            if topic.source == .forYou {
                let follows = library.subscriptions(for: account.active)
                var preferences = VideoPreferences(
                    history: library.data.videoHistory, likes: library.data.likedVideos,
                    follows: follows, hiddenVideos: library.data.hiddenVideos,
                    hiddenChannels: library.data.hiddenChannels, hideShorts: hideShorts)
                let uploadsKey = VideoFeedStore.subscriptionKey(follows: follows.map(\.id), account: account.active?.id.uuidString)
                if store.subscriptionKey == uploadsKey {
                    preferences.recentUploads = Array(store.subscriptionFeed.prefix(12))
                }
                page = try await VideoAPI.forYou(preferences, market: market, signedIn: AccountAPI.isSignedIn)
            } else if topic == .hype && originalLeaderboard {
                page = try await VideoAPI.hypePage()
            } else {
                page = try await VideoAPI.feed(topic: topic, seeds: [])
            }
            guard !Task.isCancelled, key == self.key else { return }
            store.replaceHome(page, key: key)
            offline.saveVideoHome(page.shelves, key: key)
            store.cachedAt[key] = nil
            store.loadedAt[key] = .now
            store.errors[key] = nil
            // Continue watching catches up with the history when the feed does.
            if topic.source == .forYou { snapshotContinueWatching() }
        } catch {
            // Switching chips cancels the request of the one left; that is not an error to show.
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            store.errors[key] = error.localizedDescription
        }
    }
}

/// A titled, horizontally scrolling row of videos and playlists.
struct VideoShelfRow: View {
    @Environment(\.videoTheme) private var theme
    @Environment(\.m3) private var m3
    var shelf: VideoShelf

    var body: some View {
        let expressive = m3 != nil && !theme.isClassic
        VStack(alignment: .leading, spacing: 10) {
            if let title = shelf.title, !title.isEmpty, !shelf.isEmpty {
                // The header opens the whole shelf as its own page.
                NavigationLink(value: Route.videoShelf(shelf)) {
                    HStack(spacing: 8) {
                        Text(title)
                            .font(expressive ? M3Type.titleLarge.font : theme.font.title3Bold)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if expressive, let m3 {
                            Image(systemName: "chevron.forward")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(m3.onSecondaryContainer)
                                .frame(width: 28, height: 28)
                                .background(m3.secondaryContainer, in: Circle())
                        } else {
                            Image(systemName: "chevron.forward")
                                .font(theme.font.sans(12, .bold, .footnote))
                                .foregroundStyle(theme.isClassic ? AnyShapeStyle(ClassicPalette.red) : AnyShapeStyle(.tertiary))
                        }
                    }
                    .padding(.horizontal)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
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
    @Environment(\.videoTheme) private var theme
    @Environment(\.m3) private var m3
    var playlist: VideoPlaylistSummary
    var showsChannel = true

    var body: some View {
        let expressive = m3 != nil && !theme.isClassic
        let radius = expressive ? M3Shapes.medium : 14
        NavigationLink(value: Route.videoPlaylist(playlist.id, playlist.title)) {
            VStack(alignment: .leading, spacing: 8) {
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { Artwork(url: playlist.thumbnail.flatMap(URL.init(string:)), cornerRadius: 0, placeholderIcon: "list.bullet.rectangle") }
                    .clipShape(RoundedRectangle(cornerRadius: radius, style: expressive ? .circular : .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        if let c = playlist.count {
                            Label(c, systemImage: "list.bullet").font(theme.font.sans(11, .bold, .caption2)).padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: expressive ? 8 : 5)).foregroundStyle(.white).padding(6)
                        }
                    }
                Text(playlist.title)
                    .font(expressive ? M3Type.titleSmall.font : theme.font.sans(15, .medium, .subheadline))
                    .lineLimit(2).multilineTextAlignment(.leading)
                if showsChannel, !playlist.channel.isEmpty {
                    Text(playlist.channel)
                        .font(expressive ? M3Type.bodySmall.font : theme.font.caption)
                        .foregroundStyle(expressive ? m3SecondaryStyle(m3) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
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
    @StoredVideoTheme private var theme
    @Environment(LibraryStore.self) private var library
    @Environment(OfflineStore.self) private var offline
    @Environment(NetworkStatus.self) private var network
    @Environment(AppState.self) private var app
    @State private var query = ""
    @State private var search = SearchSession<VideoSearchResult>()
    @State private var filter: VideoSearchFilter = .all
    @FocusState private var searchFocused: Bool
    @State private var sort: VideoSort = .relevance
    @State private var suggestions: [String] = []
    @AppStorage(HideShorts.key) private var hideShorts = false

    var body: some View {
        List {
            if search.submitted.isEmpty {
                SearchStart(mode: .video, query: query, suggestions: suggestions, theme: theme,
                            run: submit, fill: { query = $0; searchFocused = true })
            } else {
                // The same scrolling glass chips as music search, so the two searches look alike.
                ScrollView(.horizontal, showsIndicators: false) {
                    GlassEffectContainer(spacing: Spacing.xs) {
                        HStack(spacing: Spacing.xs) {
                            if filter == .videos {
                                Menu { Picker("Sort", selection: $sort) { ForEach(VideoSort.allCases) { Text($0.title).tag($0) } } } label: {
                                    Label(sort.title, systemImage: "arrow.up.arrow.down").font(theme.font.subheadline)
                                }
                                .videoChip(selected: sort != .relevance, theme: theme)
                                .accessibilityLabel("Sort").accessibilityValue(sort.title)
                            }
                            ForEach(VideoSearchFilter.allCases) { f in
                                Button { filter = f } label: { Text(f.title).font(theme.font.sans(15, .medium, .subheadline)) }
                                    .videoChip(selected: filter == f, theme: theme)
                            }
                        }
                        .padding(.horizontal, Spacing.m)
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: Spacing.xxs, leading: 0, bottom: Spacing.xxs, trailing: 0))
                if search.loading {
                    SearchSkeleton(video: true).listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
                if search.saved {
                    Label("Saved results", systemImage: "clock.arrow.circlepath")
                        .font(theme.font.subheadline).foregroundStyle(.secondary).listRowSeparator(.hidden)
                }
                if let error = search.error {
                    Group {
                        if network.isOnline { ErrorView(message: error) { startSearch() } }
                        else { IllustratedEmptyState(image: AppArt.emptyOffline, title: "No connection", verbatim: error) }
                    }
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                let shown = search.items.visibleResults(hideShorts: hideShorts, isHidden: library.isHidden)
                if !search.loading, search.error == nil, shown.isEmpty, search.continuation == nil {
                    IllustratedEmptyState(image: AppArt.emptySearch, title: "No results", message: "Try other words or check the spelling.")
                        .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                let videos = shown.compactMap { if case .video(let v) = $0 { v } else { nil } }
                ForEach(shown) { r in
                    switch r {
                    case .video(let v): VideoCard(video: v, compact: true, queue: videos)
                    case .channel(let c):
                        NavigationLink(value: Route.channel(c.id)) {
                            HStack(spacing: 14) {
                                Artwork(url: c.avatar.flatMap(URL.init(string:)), cornerRadius: 34, placeholderIcon: "person.fill").frame(width: 68, height: 68)
                                VStack(alignment: .leading) { Text(c.name).font(theme.font.headline); Text(LocaleDigits.localize(c.subscribers ?? "")).font(theme.font.caption).foregroundStyle(.secondary) }
                            }
                        }
                    case .playlist(let p):
                        NavigationLink(value: Route.videoPlaylist(p.id, p.title)) {
                            HStack(alignment: .top, spacing: 12) {
                                Artwork(url: p.thumbnail.flatMap(URL.init(string:)), cornerRadius: 10, placeholderIcon: "list.bullet.rectangle")
                                    .frame(width: 168, height: 94)
                                    .overlay(alignment: .bottomTrailing) {
                                        if let c = p.count { Text(c).font(theme.font.sans(11, .bold, .caption2)).padding(4).background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 4)).foregroundStyle(.white).padding(4) }
                                    }
                                VStack(alignment: .leading) { Text(p.title).font(theme.font.sans(15, .medium, .subheadline)).lineLimit(2); Text(p.channel).font(theme.font.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                if let token = search.continuation { pageFooter(token) }
            }
        }
        .listStyle(.plain)
        .m3ListBackground()
        .readableContentWidth()
        .videoListBackground(theme)
        .videoThemeRoot(theme)
        .navigationTitle("Search")
        .searchable(text: $query, prompt: "Search YouTube")
        .searchFocused($searchFocused)
        .scrollDismissesKeyboard(.immediately)
        // Opening Search with nothing searched yet goes straight to typing.
        .task {
            // After the search field is in the bar; focusing earlier is ignored.
            guard search.submitted.isEmpty, query.isEmpty else { return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, query.isEmpty else { return }
            searchFocused = true
        }
        .onSubmit(of: .search) { submit(query) }
        .onChange(of: query) { _, text in
            search.edit(text)
            suggestions = []
        }
        .task(id: query) {
            guard let q = RecentSearches.cleaned(query), q != search.submitted, network.isOnline else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, q != search.submitted else { return }
            let found = await VideoAPI.suggestions(q)
            guard !Task.isCancelled, q == RecentSearches.cleaned(query), q != search.submitted else { return }
            suggestions = found
        }
        .task(id: search.id) { await loadResults() }
        .onChange(of: network.isOnline) { _, online in
            if online && (search.saved || search.error != nil) { startSearch() }
        }
        .onChange(of: filter) { startSearch() }
        .onChange(of: sort) { startSearch() }
        // ⌘F from a hardware keyboard, as music search does: in video mode it only switched tabs.
        .onChange(of: app.focusSearch) { searchFocused = true }
        .onChange(of: app.videoSearchRequest, initial: true) { _, request in
            guard let request else { return }
            app.videoSearchRequest = nil
            filter = .all
            sort = .relevance
            if request.isEmpty {
                query = ""
                search.begin("")
                searchFocused = true
            } else {
                submit(request)
            }
        }
        .toolbar { ToolbarItem(placement: .principal) { ModeSwitcher() } }
    }

    private func submit(_ raw: String) {
        guard let q = RecentSearches.cleaned(raw.decodingHTMLEntities) else { return }
        searchFocused = false
        query = q
        suggestions = []
        library.recordSearch(q, mode: .video)
        search.begin(q)
    }

    private func startSearch() {
        guard !search.submitted.isEmpty else { return }
        search.begin(search.submitted)
    }

    private func loadResults() async {
        let q = search.submitted, f = filter, order = filter == .videos ? sort : .relevance
        let key = "video|\(q)|\(f.rawValue)|\(order.rawValue)|\(InnerTube.shared.language)"
        await search.load(key: key, online: network.isOnline, offline: offline) {
            try await VideoAPI.search(q, filter: f, sort: order)
        }
    }

    private func pageFooter(_ token: String) -> some View {
        SearchPageFooter(failed: search.pageFailed, online: network.isOnline, retry: search.retryPage) {
            await search.loadMore(token) {
                try await VideoAPI.search(search.submitted, filter: filter, sort: sort, continuation: token)
            }
        }
        .id(token)
    }
}

struct ChannelView: View {
    @StoredVideoTheme private var theme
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
        .videoPageBackground(theme)
        .videoThemeRoot(theme)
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
            more = try await VideoAPI.channelTab(page.id, tab: tab, name: page.name, continuation: token, anonymous: current.anonymous)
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
                    let radius = theme.isClassic ? Radius.medium : Radius.thumbnail
                    Artwork(url: URL(string: banner), cornerRadius: radius).frame(height: theme.isClassic ? 96 : 110).clipped()
                        // A hairline edge, so a dark banner keeps its shape on the dark background.
                        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
                        .padding(.horizontal)
                }
                HStack(spacing: 14) {
                    Artwork(url: page.avatar.flatMap(URL.init(string:)), cornerRadius: 40, placeholderIcon: "person.fill").frame(width: 80, height: 80)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(page.name).font(theme.font.title2).lineLimit(2)
                            if page.isVerified {
                                Image(systemName: "checkmark.seal.fill").foregroundStyle(.secondary).accessibilityLabel("Verified")
                            }
                        }
                        if let handle = page.handle { Text(handle).font(theme.font.subheadline).foregroundStyle(.secondary) }
                        let counts = [page.subscribers, page.videoCount].compactMap { $0 }
                        if !counts.isEmpty { Text(LocaleDigits.localize(counts.joined(separator: " • "))).font(theme.font.subheadline).foregroundStyle(.secondary) }
                    }
                }
                .padding(.horizontal)
                Button { showAbout = true } label: {
                    HStack(alignment: .firstTextBaseline) {
                        if let d = page.description, !d.isEmpty {
                            Text(d).font(theme.font.footnote).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                        } else {
                            Text("About").font(theme.font.sans(13, .bold, .footnote))
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.forward").font(theme.font.sans(13, .bold, .footnote)).foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
                .accessibilityLabel("About")
                if theme.isClassic {
                    // A full-width flat pill: red to subscribe, grey once subscribed.
                    Button { library.toggleSubscription(summary) } label: {
                        Text(library.isSubscribed(page.id) ? "Subscribed" : "Subscribe")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(ClassicPillStyle(prominent: !library.isSubscribed(page.id)))
                    .padding(.horizontal)
                } else {
                    Button { library.toggleSubscription(summary) } label: {
                        Label(library.isSubscribed(page.id) ? "Subscribed" : "Subscribe", systemImage: library.isSubscribed(page.id) ? "bell.fill" : "bell")
                            .frame(maxWidth: .infinity)
                    }
                    .prominentButton(prominent: !library.isSubscribed(page.id))
                    .controlSize(.large).padding(.horizontal)
                }
                if page.hasShorts, !hideShorts { ShortsShelf(source: .channel(page.id)) }
                if page.contentTabs.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        GlassEffectContainer(spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(page.contentTabs) { t in
                                    Button { tab = t } label: { Text(t.title).font(theme.font.sans(15, .medium, .subheadline)) }
                                        .videoChip(selected: tab == t, theme: theme)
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
                EmptyState("No playlists", systemImage: "list.bullet.rectangle")
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 14, alignment: .top)], alignment: .leading, spacing: 18) {
                    ForEach(items.playlists) { VideoPlaylistCard(playlist: $0, showsChannel: false) }
                }
                .padding(.horizontal)
            }
        } else {
            let uploads = items.videos.withoutShorts(hideShorts).filter { !library.isRemoved($0) }
            let videos = uploads.filter { filter.isEmpty || $0.title.localizedCaseInsensitiveContains(filter) }
            HStack {
                TextField("Search uploads", text: $filter).textFieldStyle(.roundedBorder)
                Button { sortNewest.toggle() } label: { Label(sortNewest ? "Newest" : "Oldest", systemImage: "arrow.up.arrow.down") }.tonalButton()
            }
            .padding(.horizontal)
            if uploads.isEmpty {
                // While more pages are coming, the spinner below says so (a first page can be all Shorts).
                if items.continuation == nil || tab == nil { EmptyState("No videos", systemImage: "play.rectangle") }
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
    @StoredVideoTheme private var theme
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
                                        Text(link.display).font(theme.font.caption).foregroundStyle(.tint)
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
                    if let error { Text(error).font(theme.font.footnote).foregroundStyle(.secondary) }
                }
            }
            .videoThemeRoot(theme)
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
    @StoredVideoTheme private var theme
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
        let visible = videos.filter { !library.isRemoved($0) }
        List {
            if !visible.isEmpty {
                Button { player.playAll(library.filtered(visible)) } label: { Label("Play all", systemImage: "play.fill").frame(maxWidth: .infinity) }
                    .prominentButton().controlSize(.large).listRowBackground(Color.clear)
            }
            ForEach(visible) { VideoCard(video: $0, compact: true, queue: visible) }
            if let token = nextPage {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .listRowSeparator(.hidden)
                    .task(id: token) { await loadMore(token) }
            }
            if let error { ErrorView(message: error) { Task { await load() } } }
        }
        .listStyle(.plain)
        .m3ListBackground()
        .readableContentWidth()
        .overlay {
            if visible.isEmpty && nextPage == nil && error == nil {
                if loaded { EmptyState("No videos", systemImage: "list.bullet.rectangle", description: Text("This playlist is empty.")) }
                else { LoadingView() }
            }
        }
        .videoListBackground(theme)
        .videoThemeRoot(theme)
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
    @StoredVideoTheme private var theme
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var account
    @Environment(AppState.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(NetworkStatus.self) private var network
    private var classicPhone: Bool { theme.isClassic && UIDevice.current.userInterfaceIdiom == .phone }
    @AppStorage("classicSubscriptionsOpened") private var lastOpened = 0.0
    @State private var loading = false
    @State private var loadingMore = false
    @State private var onlyNew = false
    @State private var channelFilter: String?
    @State private var maxAgeDays = 0
    @AppStorage(HideShorts.key) private var hideShorts = false
    /// The feed lives in a store, not in this view, so coming back from a video (or any rebuild of the
    /// tab) shows it as it was. The cached list stays on screen while a refresh runs: a pull to
    /// refresh, a change of follows or account, or cached uploads older than
    /// `FeedFreshness.subscriptionsStaleAfter` on the tab's appearance or the app's return.
    private var store: VideoFeedStore { .shared }
    private var feed: [Video] { store.subscriptionFeed }
    /// When each feed video went up: RSS's exact date, else worked out from the account feed's
    /// "3 hours ago".
    private var dates: [String: Date] { store.subscriptionDates }
    private var loaded: Bool { store.subscriptionLoaded }
    private var key: String { VideoFeedStore.subscriptionKey(follows: follows.map(\.id), account: account.active?.id.uuidString) }

    /// The device's follows and the active account's channels.
    private var follows: [ChannelSummary] { library.subscriptions(for: account.active) }

    var body: some View {
        let follows = follows
        let visible = Self.filter(feed.withoutShorts(hideShorts), channel: channelFilter, maxAgeDays: maxAgeDays, dates: dates)
        // Uploads newer than the last time the viewer left this tab. `lastOpened` is 0 on first
        // launch, so there is nothing to mark as new yet.
        let fresh = lastOpened > 0 ? visible.filter { (dates[$0.id]?.timeIntervalSince1970 ?? 0) > lastOpened } : []
        // With no fresh upload the chip is hidden, so the filter falls back to the whole list.
        let shown = onlyNew && !fresh.isEmpty ? fresh : visible
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if classicPhone && !follows.isEmpty {
                    HStack(spacing: 4) {
                        ClassicChannels(channels: follows, selected: channelFilter, live: false,
                                        fresh: Set(feed.filter { (dates[$0.id]?.timeIntervalSince1970 ?? 0) > lastOpened }.compactMap(\.channelId))) { id in
                            channelFilter = channelFilter == id ? nil : id
                        }
                        Menu {
                            Button("All") { channelFilter = nil; maxAgeDays = 0 }
                            Picker("Uploaded", selection: $maxAgeDays) {
                                Text("Today").tag(1); Text("This week").tag(7); Text("This month").tag(30); Text("Any time").tag(0)
                            }
                            NavigationLink(value: Route.subscriptionsManage) { Text("Manage") }
                        } label: { Text("All").font(.subheadline.bold()).foregroundStyle(.blue).frame(minWidth: 44, minHeight: 44) }
                    }.padding(.trailing, 8)
                } else if !follows.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 14) {
                            ForEach(follows) { c in
                                Button { channelFilter = channelFilter == c.id ? nil : c.id } label: {
                                    VStack {
                                        Artwork(url: c.avatar.flatMap(URL.init(string:)), cornerRadius: 30, placeholderIcon: "person.fill").frame(width: 60, height: 60)
                                            .overlay(Circle().stroke(theme.isClassic ? AnyShapeStyle(ClassicPalette.red) : AnyShapeStyle(.tint), lineWidth: channelFilter == c.id ? 3 : 0).padding(theme.isClassic ? -3 : 0))
                                            // Classic dims the others while one channel is chosen.
                                            .opacity(theme.isClassic && channelFilter != nil && channelFilter != c.id ? 0.45 : 1)
                                        Text(c.name).font(theme.font.caption2).lineLimit(1).frame(width: 66)
                                            .foregroundStyle(theme.isClassic && channelFilter != nil && channelFilter != c.id ? .secondary : .primary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                statusBar(fresh: fresh.count)
                VideoGrid(videos: shown, spacing: 20)
                if loading && feed.isEmpty { LoadingView() }
                if !loading && loaded && hasFollows {
                    // Every channel's feed normally has uploads, so an empty feed means they all failed.
                    if feed.isEmpty {
                        ErrorView(message: String(localized: "Couldn't load your subscriptions. Check your connection and try again.")) { Task { await load() } }
                    } else if shown.isEmpty {
                        EmptyState("No videos", systemImage: "line.3.horizontal.decrease.circle", description: Text("Nothing matches these filters."))
                    }
                }
                moreSection
            }
            .padding(.vertical)
        }
        .videoPageBackground(theme)
        .videoThemeRoot(theme)
        .overlay {
            if !hasFollows {
                EmptyState("No subscriptions", systemImage: "rectangle.stack.badge.person.crop", description: Text("Subscribe to channels from their page. Follows stay on this iPhone."))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { if classicPhone { ClassicHeader() } }
        .onDisappear { if classicPhone && loaded { lastOpened = Date().timeIntervalSince1970 } }
        .onChange(of: app.tab) { old, new in
            // Leaving the tab is what marks its uploads as seen, even for themes where the view is
            // kept alive between tabs. Pushing a video keeps the tab selected, so "New" stays.
            guard old == .subscriptions, new != .subscriptions, loaded else { return }
            lastOpened = Date.now.timeIntervalSince1970
            onlyNew = false
        }
        .toolbar(classicPhone ? .hidden : .automatic, for: .navigationBar)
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
        .task(id: key) {
            let key = key
            // Another account's channels, or other follows: don't show the old uploads while this loads.
            let changed = store.subscriptionKey != nil && store.subscriptionKey != key
            if changed {
                store.subscriptionFeed = []
                store.subscriptionDates = [:]
                store.subscriptionLoaded = false
                store.subscriptionLoadedAt = nil
                store.subscriptionMoreToken = nil
            }
            // A refresh of this same feed is already running (the tab came back while it ran).
            guard store.subscriptionLoadToken == nil || store.subscriptionLoadKey != key else { return }
            // One RSS request per followed channel: coming back to this tab (or from a video) keeps
            // the feed, but revalidates it once it is older than the subscriptions window. A
            // snapshot restored at launch is therefore refreshed on the first visit, never left
            // on screen until a manual pull.
            guard FeedFreshness.needsLoad(hasContent: !feed.isEmpty, loadedAt: store.subscriptionLoadedAt,
                                          trigger: .revisit, after: FeedFreshness.subscriptionsStaleAfter) else { return }
            await load()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await loadIfStale() }
        }
        .onChange(of: network.isOnline) { _, online in
            guard online else { return }
            Task { await loadIfStale() }
        }
    }

    private var hasFollows: Bool { !follows.isEmpty || account.isSignedIn }

    /// Last refresh, a manual refresh button, and (when there are uploads from after the last
    /// visit) a "New" chip that narrows the grid to just those.
    @ViewBuilder
    private func statusBar(fresh: Int) -> some View {
        if loaded, !feed.isEmpty {
            RefreshStatusBar(updated: store.subscriptionLoadedAt, loading: loading,
                             font: theme.font.caption,
                             tint: theme.isClassic ? ClassicPalette.red : .accentColor,
                             onRefresh: { Task { await load() } }) {
                if fresh > 0 {
                    Button { onlyNew.toggle() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: onlyNew ? "checkmark.circle.fill" : "sparkles")
                            Text("New")
                            Text(verbatim: LocaleDigits.localize(String(fresh)))
                        }
                        .font(theme.font.caption.bold())
                        .foregroundStyle(theme.isClassic ? AnyShapeStyle(ClassicPalette.red) : AnyShapeStyle(.tint))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 32)
                        .background((theme.isClassic ? ClassicPalette.red : Color.accentColor).opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(onlyNew ? .isSelected : [])
                    .accessibilityLabel(Text("New"))
                    .accessibilityValue(Text(verbatim: LocaleDigits.localize(String(fresh))))
                }
            }
            .padding(.horizontal)
        }
    }

    /// Older uploads from the signed-in account feed, one page at a time.
    @ViewBuilder
    private var moreSection: some View {
        if !feed.isEmpty, !onlyNew, hasFollows, let token = store.subscriptionMoreToken, AccountAPI.isSignedIn {
            Button {
                Task { await loadMore(token) }
            } label: {
                HStack(spacing: 8) {
                    if loadingMore { ProgressView() } else { Image(systemName: "arrow.down.circle") }
                    Text(loadingMore ? "Loading more…" : "Load more videos")
                }
                .font(theme.font.subheadline)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(loadingMore)
            .foregroundStyle(theme.isClassic ? AnyShapeStyle(ClassicPalette.red) : AnyShapeStyle(.primary))
            .padding(.horizontal)
        }
    }

    /// Automatic revalidation for the subscriptions window: the existing uploads stay on screen
    /// while a single refresh runs (no duplicate loads when foreground and network return together).
    private func loadIfStale() async {
        guard hasFollows, network.isOnline, store.subscriptionLoadToken == nil,
              FeedFreshness.needsLoad(hasContent: !feed.isEmpty, loadedAt: store.subscriptionLoadedAt,
                                      trigger: .revisit, after: FeedFreshness.subscriptionsStaleAfter) else { return }
        await load()
    }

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
        let key = key
        let token = UUID()
        store.subscriptionLoadToken = token
        store.subscriptionLoadKey = key
        defer {
            if store.subscriptionLoadToken == token {
                store.subscriptionLoadToken = nil
                store.subscriptionLoadKey = nil
            }
        }
        loading = true; defer { loading = false }
        let follows = follows
        let avatars = Dictionary(follows.compactMap { c in c.avatar.map { (c.id, $0) } }, uniquingKeysWith: { a, _ in a })
        let split = SubscriptionsFeed.split(follows)
        let sources = await SubscriptionsFeed.fetchSources(deviceChannelIDs: split.device, accountChannelIDs: split.account,
                                                           signedIn: AccountAPI.isSignedIn)
        // Cancelled (the account or the follows changed, or the tab left): the requests came back
        // empty, and an empty feed here would replace the good one and show the error.
        // The account or the follows changed while this ran (a pull to refresh or a return to the app
        // isn't cancelled by that): this feed is the old one's, and the newer load fills the store.
        guard !Task.isCancelled, key == self.key else { return }
        let now = Date.now
        let built = SubscriptionsFeed.merge(channelVideos: sources.channels, accountVideos: sources.account,
                                            avatars: avatars, now: now)
        let feed = library.filtered(built.videos)
        let kept = Set(feed.map(\.id))
        store.subscriptionLoaded = true
        // Every request failing (offline, say) must not wipe a feed that is on screen.
        if feed.isEmpty, !store.subscriptionFeed.isEmpty, store.subscriptionKey == key { return }
        store.subscriptionDates = built.dates.filter { kept.contains($0.key) }
        store.subscriptionFeed = feed
        store.subscriptionKey = key
        store.subscriptionMoreToken = feed.isEmpty ? nil : sources.accountNext
        if !feed.isEmpty { store.subscriptionLoadedAt = now }
    }

    /// Brings in the next (older) page of the signed-in account feed and re-merges it into the
    /// list using the dates already resolved for the uploads on screen, so time passing while the
    /// tab is open does not reshuffle them.
    private func loadMore(_ token: String) async {
        guard !loadingMore, store.subscriptionMoreToken == token, store.subscriptionLoadToken == nil else { return }
        loadingMore = true; defer { loadingMore = false }
        let key = key
        let avatars = Dictionary(follows.compactMap { c in c.avatar.map { (c.id, $0) } }, uniquingKeysWith: { a, _ in a })
        do {
            let page = try await AccountAPI.subscriptionsFeed(continuation: token)
            guard !Task.isCancelled, key == self.key, store.subscriptionMoreToken == token else { return }
            let known = Set(store.subscriptionFeed.map(\.id))
            let addedNew = page.videos.contains { !known.contains($0.id) }
            let built = SubscriptionsFeed.merge(channelVideos: store.subscriptionFeed, accountVideos: page.videos,
                                                avatars: avatars, knownDates: store.subscriptionDates, now: .now)
            let feed = library.filtered(built.videos)
            let kept = Set(feed.map(\.id))
            store.subscriptionDates = built.dates.filter { kept.contains($0.key) }
            store.subscriptionFeed = feed
            // A page that adds nothing new, or echoes the token it was asked with, has no more to give.
            store.subscriptionMoreToken = addedNew && page.next != token ? page.next : nil
        } catch {
            // Keep the token: the footer's button retries the same page.
        }
    }
}

struct ManageSubscriptionsView: View {
    @StoredVideoTheme private var theme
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
        .videoThemeRoot(theme)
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
    @StoredVideoTheme private var theme
    var kind: VideoListKind
    @Environment(LibraryStore.self) private var library
    var body: some View {
        let entries: [VideoEntry] = switch kind {
        case .history: library.data.videoHistory
        case .watchLater: library.data.watchLater
        case .liked: library.data.likedVideos
        }
        let videos = entries.map(\.video).filter { !library.isRemoved($0) }
        List {
            ForEach(videos) { VideoCard(video: $0, compact: true, queue: videos) }
                .onDelete { offsets in
                    // Hidden removals shift the visible offsets. Delete the selected IDs only.
                    let ids = Set(offsets.map { videos[$0].id })
                    let idx = IndexSet(entries.indices.filter { ids.contains(entries[$0].video.id) })
                    switch kind {
                    case .history: library.data.videoHistory.remove(atOffsets: idx)
                    case .watchLater: library.data.watchLater.remove(atOffsets: idx)
                    case .liked: library.data.likedVideos.remove(atOffsets: idx)
                    }
                }
        }
        .listStyle(.plain)
        .m3ListBackground()
        .readableContentWidth()
        .videoListBackground(theme)
        .videoThemeRoot(theme)
        .overlay { if videos.isEmpty { EmptyState("Nothing here yet", systemImage: "play.rectangle") } }
        .navigationTitle(kind == .history ? Text("History") : kind == .watchLater ? Text("Watch Later") : Text("Liked videos"))
    }
}

struct VideoLibraryView: View {
    @StoredVideoTheme private var theme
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
                    ForEach(library.data.videoHistory.filter { !library.isRemoved($0.video) }.prefix(10)) { VideoCard(video: $0.video, compact: true) }
                }
            }
        }
        .readableContentWidth()
        .videoThemeRoot(theme)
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
    @StoredVideoTheme private var theme
    @State private var videos: [Video] = []
    @State private var loading = true
    @State private var error: String?
    var body: some View {
        List { ForEach(videos) { VideoCard(video: $0, compact: true, queue: videos) } }
            .listStyle(.plain)
            .m3ListBackground()
            .readableContentWidth()
            .overlay {
                if loading { LoadingView() }
                else if let error, videos.isEmpty { ErrorView(message: error) { Task { await load() } } }
                else if videos.isEmpty { EmptyState("Nothing here yet", systemImage: "clock") }
            }
            .videoListBackground(theme)
            .videoThemeRoot(theme)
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
