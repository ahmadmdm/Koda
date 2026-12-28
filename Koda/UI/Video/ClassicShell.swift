import SwiftUI

/// Keep routing, queues, accounts and downloads in the existing app. Only Classic on iPhone
/// replaces the native sidebar/tab bar. iPad keeps its sidebar and multi-column layouts.
struct ClassicShell: View {
    @Environment(AppState.self) private var app
    @Environment(MusicPlayer.self) private var music
    @Environment(VideoPlayerModel.self) private var video

    var body: some View {
        NavigationStack(path: app.path(app.tab)) {
            Group {
                switch app.tab {
                case .home: VideoHomeView()
                case .subscriptions: SubscriptionsView()
                case .library: ClassicLibrary()
                case .settings: SettingsView()
                case .search: VideoSearchView()
                }
            }
            .kodaDestinations()
        }
        .id(app.tab)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 6) {
                if video.current != nil {
                    VideoMiniPlayer().padding(.horizontal, 10).frame(height: 54).background(.regularMaterial, in: Capsule()).padding(.horizontal)
                } else if music.current != nil {
                    MiniPlayer().padding(.horizontal, 10).frame(height: 54).background(.regularMaterial, in: Capsule())
                        .onTapGesture { app.showPlayer = true }
                        .contextMenu { Button("Close Player", systemImage: "xmark.circle") { music.stop() } }
                        .padding(.horizontal)
                }
                ClassicDock()
            }
            .padding(.bottom, 4)
        }
        .videoThemeRoot(.classic)
    }
}

struct ClassicDock: View {
    @Environment(AppState.self) private var app
    @Environment(AccountModel.self) private var account
    @Environment(LibraryStore.self) private var library
    @AppStorage(HideShorts.key) private var hideShorts = false
    @State private var loading = false
    @State private var enterLink = false
    @State private var link = ""
    var inShorts = false
    var close: (() -> Void)? = nil

    private func go(_ tab: AppTab) {
        close?()
        app.paths[tab] = NavigationPath()
        app.tab = tab
        if tab == .home { VideoFeedStore.shared.topic = VideoTopic.all[0] }
        if tab == .search { app.focusSearch += 1 }
    }

    private func item(_ symbol: String, selected: Bool) -> some View {
        Image(systemName: symbol).font(.system(size: 21, weight: .semibold))
            .frame(maxWidth: .infinity).frame(height: 44)
            .background(.primary.opacity(selected ? 0.19 : 0), in: Capsule()).contentShape(Capsule())
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    var body: some View {
        let home = !inShorts && (app.tab == .home || app.tab == .subscriptions)
        let libraryTab = !inShorts && app.tab == .library
        HStack(spacing: 2) {
            Button { go(.home) } label: { item(home ? "house.fill" : "house", selected: home) }.accessibilityLabel("Home")
            if !hideShorts {
                Button {
                    if inShorts { close?() } else { loading = true }
                } label: {
                    item(inShorts ? "play.square.stack.fill" : "play.square.stack", selected: inShorts)
                        .opacity(loading ? 0 : 1).overlay { if loading { ProgressView() } }
                }
                .disabled(loading)
                .accessibilityLabel("Shorts")
            } else {
                Button { go(.search) } label: { item("magnifyingglass", selected: app.tab == .search) }.accessibilityLabel("Search")
            }
            Menu {
                Button("Open YouTube link", systemImage: "link") { enterLink = true }
                Button("Downloads", systemImage: "arrow.down.circle") { close?(); app.navigate(.videoDownloads) }
                Button("Watch Later", systemImage: "bookmark") { close?(); app.navigate(.watchLater) }
                Button("Music", systemImage: "music.note") { go(.home); app.mode = .music }
                Button("Settings", systemImage: "gearshape") { go(.settings) }
            } label: { item("plus.circle", selected: false) }.accessibilityLabel("More")
            Button { go(.library) } label: {
                Group {
                    if let avatar = account.active?.avatar, let url = URL(string: avatar) {
                        Artwork(url: url, cornerRadius: 12, placeholderIcon: "person.fill").frame(width: 24, height: 24)
                    } else {
                        Image(systemName: "person.crop.circle").font(.system(size: 23))
                    }
                }
                .overlay { if libraryTab { Circle().stroke(.primary, lineWidth: 1.3).padding(-2) } }
                .frame(maxWidth: .infinity).frame(height: 44)
                .background(.primary.opacity(libraryTab ? 0.15 : 0), in: Capsule()).contentShape(Capsule())
            }
            .accessibilityLabel("Library").accessibilityAddTraits(libraryTab ? .isSelected : [])
        }
        .buttonStyle(.plain).padding(4).frame(maxWidth: 366)
        .glassEffect(.regular.tint(Color.black.opacity(0.26)), in: .capsule).padding(.horizontal, 28)
        .alert("Open YouTube link", isPresented: $enterLink) {
            TextField("URL", text: $link).keyboardType(.URL).textInputAutocapitalization(.never)
            Button("Open") {
                defer { link = "" }
                guard let url = URL(string: link.trimmingCharacters(in: .whitespacesAndNewlines)),
                      ["https","http"].contains(url.scheme), let host = url.host, AppState.isYouTubeHost(host)
                else { app.showToast("Invalid YouTube link"); return }
                app.open(url: url)
            }
            Button("Cancel", role: .cancel) { link = "" }
        }
        .task(id: loading) {
            guard loading else { return }
            defer { loading = false }
            var items = (try? await ShortsAPI.seedless().items) ?? []
            if items.isEmpty && !Task.isCancelled {
                items = (try? await ShortsAPI.search(VideoMarket.current.query(nil) + " shorts")) ?? []
            }
            guard !Task.isCancelled, !hideShorts else { return }
            items.removeAll { library.data.hiddenVideos.contains($0.id) }
            if items.isEmpty { app.showToast("Nothing here right now") }
            else { app.shorts = ShortsLaunch(items: items) }
        }
    }
}

extension VideoTopic {
    nonisolated static let podcasts = VideoTopic(key: "Podcasts", icon: "mic.fill", source: .search(en: "podcasts", ar: "بودكاست"),
                                      shortsEn: "podcast shorts", shortsAr: "بودكاست قصير", feedEn: "podcasts", feedAr: "بودكاست")
}

struct ClassicHeader: View {
    @Environment(AppState.self) private var app
    @Environment(AccountModel.self) private var account
    @Environment(\.colorScheme) private var scheme
    var profile = false
    private var store: VideoFeedStore { .shared }
    /// The viewer's saved topic order from Settings › Home sections (hidden topics left out).
    private var topics: [VideoTopic] { HomeCustomization.shared.visibleTopics }
    /// The first topic shown is Classic's "Home" tab; the rest live in the chips or the More menu.
    private var homeTopic: VideoTopic { topics.first ?? VideoTopic.all[0] }
    private var extras: [VideoTopic] {
        topics.filter { $0.key != homeTopic.key && !["Music", "Live"].contains($0.key) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if profile {
                    Menu {
                        ForEach(account.accounts) { a in
                            Button { AccountSession.shared.switchTo(a.id) } label: {
                                Label(a.name ?? "YouTube", systemImage: a.id == account.active?.id ? "checkmark" : "person")
                            }
                        }
                        Button("Sign in", systemImage: "person.badge.plus") { account.showSignIn = true }
                        if account.isSignedIn {
                            Button("Use without an account") { AccountSession.shared.switchTo(nil) }
                        }
                    } label: {
                        HStack(spacing: 7) { Text("Accounts"); Image(systemName: "chevron.down") }
                            .font(.subheadline.bold()).padding(.horizontal, 14).frame(minHeight: 38)
                            .background(.primary.opacity(0.1), in: Capsule())
                    }
                } else {
                    Menu {
                        Button("Music", systemImage: "music.note") { app.mode = .music }
                        Button("Library", systemImage: "person.circle") { app.tab = .library }
                        Button("Settings", systemImage: "gearshape") { app.tab = .settings }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "play.rectangle.fill").symbolRenderingMode(.palette)
                                .foregroundStyle(.white, Color(red: 0.94, green: 0.17, blue: 0.23)).font(.system(size: 23))
                            Text(verbatim: "A! Tube").font(.system(size: 24, weight: .heavy)).fontWidth(.condensed).tracking(-1)
                        }.frame(height: 44).environment(\.layoutDirection, .leftToRight)
                    }.accessibilityLabel("Mode")
                }
                Spacer(minLength: 2)
                CastButton().frame(width: 28, height: 26).padding(8).accessibilityLabel("Cast")
                Button { app.tab = .subscriptions } label: {
                    Image(systemName: "bell").frame(width: 44, height: 44)
                        .overlay(alignment: .topTrailing) {
                            if unread > 0 {
                                Text(verbatim: unread > 9 ? "9+" : String(unread)).font(.caption.bold()).foregroundStyle(.white)
                                    .padding(.horizontal, 5).padding(.vertical, 2).background(ClassicPalette.red, in: Capsule())
                            }
                        }
                }.accessibilityLabel("Subscriptions")
                Button { app.tab = .search; app.focusSearch += 1 } label: {
                    Image(systemName: "magnifyingglass").frame(width: 44, height: 44)
                }.accessibilityLabel("Search")
                if profile {
                    Button { app.tab = .settings } label: { Image(systemName: "gearshape").frame(width: 44, height: 44) }
                        .accessibilityLabel("Settings")
                }
            }
            .font(.system(size: 21, weight: .medium)).padding(.leading, 16).padding(.trailing, 6).frame(minHeight: 48)
            if !profile {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        Menu {
                            ForEach(topics + [.podcasts]) { topic in
                                Button(topic.title, systemImage: topic.icon) { select(topic) }
                            }
                            Divider()
                            Button("Music", systemImage: "headphones") { app.mode = .music }
                        } label: { Image(systemName: "plus").frame(width: 34, height: 44) }.accessibilityLabel("Topics")
                        chip(String(localized: "Home"), homeTopic)
                        chip(String(localized: "Subs"), nil)
                        ForEach(topics.filter { $0.key != homeTopic.key && ["Music", "Live"].contains($0.key) } + [.podcasts]) { chip($0.title, $0) }
                        Menu {
                            ForEach(extras) { t in Button(t.title, systemImage: t.icon) { select(t) } }
                        } label: {
                            let other = app.tab == .home && extras.contains(store.topic)
                            chipLabel(other ? store.topic.title : String(localized: "More"), selected: other)
                        }
                    }.padding(.horizontal, 7)
                }
                .frame(minHeight: 48)
            }
        }
        .buttonStyle(.plain)
        .background {
            if !profile { (scheme == .dark ? Color(white: 0.085) : Color.white).ignoresSafeArea(edges: .top) }
        }
    }

    @AppStorage("classicSubscriptionsOpened") private var lastOpened = 0.0
    @Environment(LibraryStore.self) private var library
    private var unread: Int {
        let ids = library.subscriptions(for: account.active).map(\.id)
        guard store.subscriptionKey == VideoFeedStore.subscriptionKey(follows: ids, account: account.active?.id.uuidString)
        else { return 0 }
        return store.subscriptionDates.values.lazy.filter { $0.timeIntervalSince1970 > lastOpened }.prefix(10).count
    }
    private func select(_ topic: VideoTopic) {
        store.topic = topic
        app.tab = .home
    }
    private func chip(_ label: String, _ topic: VideoTopic?) -> some View {
        let selected = topic == nil ? app.tab == .subscriptions : app.tab == .home && topic == store.topic
        return Button {
            if let topic { select(topic) } else { app.tab = .subscriptions }
        } label: { chipLabel(label, selected: selected) }
    }
    private func chipLabel(_ text: String, selected: Bool) -> some View {
        Text(verbatim: text).font(.system(.body, weight: .medium)).lineLimit(1)
            .padding(.horizontal, selected ? 10 : 7).frame(minHeight: 36)
            .background {
                if selected {
                    Capsule().fill(.primary.opacity(0.09))
                        .overlay(Capsule().fill(LinearGradient(colors: [.red.opacity(0.13), .clear, .clear],
                                                              startPoint: .topLeading, endPoint: .bottomTrailing)))
                        .overlay(Capsule().stroke(.primary.opacity(0.08), lineWidth: 0.5))
                }
            }.frame(minHeight: 44).contentShape(Rectangle()).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ClassicTopicFeed: View {
    let shelves: [VideoShelf]
    let live: Bool
    @State private var selected: String?
    var body: some View {
        let all = Self.unique(shelves.flatMap(\.videos))
        let streams = live ? all.filter(\.isLive) : []
        let videos = streams.isEmpty ? all : streams
        let channels = Self.uniqueChannels(streams)
        if live && !channels.isEmpty {
            ClassicChannels(channels: channels, selected: selected, live: true, fresh: []) { id in
                selected = selected == id ? nil : id
            }.padding(.top, 10)
        }
        let filter = live && channels.contains { $0.id == selected } ? selected : nil
        VideoGrid(videos: filter.map { id in videos.filter { $0.channelId == id } } ?? videos, spacing: 20)
        ForEach(shelves.filter { !$0.playlists.isEmpty }) { shelf in
            VideoShelfRow(shelf: VideoShelf(id: shelf.id, title: shelf.title, playlists: shelf.playlists))
        }
    }

    nonisolated static func unique(_ videos: [Video]) -> [Video] {
        var seen = Set<String>()
        return videos.filter { seen.insert($0.id).inserted }
    }
    nonisolated static func uniqueChannels(_ videos: [Video]) -> [ChannelSummary] {
        var seen = Set<String>()
        return videos.compactMap { v in
            guard let id = v.channelId, !id.isEmpty, seen.insert(id).inserted else { return nil }
            return ChannelSummary(id: id, name: v.channel, avatar: v.channelAvatar ?? v.thumbnail)
        }
    }
}

struct ClassicChannels: View {
    let channels: [ChannelSummary]
    let selected: String?
    let live: Bool
    let fresh: Set<String>
    let select: (String) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: live ? 6 : 12) {
                ForEach(channels) { channel in
                    Button { select(channel.id) } label: {
                        VStack(spacing: 6) {
                            Artwork(url: channel.avatar.flatMap(URL.init(string:)), cornerRadius: 28, placeholderIcon: "person.fill")
                                .frame(width: live ? 49 : 56, height: live ? 49 : 56)
                                .padding(live ? 3 : 0)
                                .overlay(Circle().stroke(live || selected == channel.id ? ClassicPalette.red : Color.clear, lineWidth: 2))
                                .overlay(alignment: .bottomTrailing) {
                                    if fresh.contains(channel.id) {
                                        Circle().fill(.blue).frame(width: 12, height: 12).overlay(Circle().stroke(ClassicPalette.background, lineWidth: 2))
                                    }
                                }
                            Text(channel.name).font(.footnote).lineLimit(1).frame(width: 60)
                        }.opacity(selected == nil || selected == channel.id ? 1 : 0.55)
                    }.buttonStyle(.plain).accessibilityAddTraits(selected == channel.id ? .isSelected : [])
                }
            }.padding(.horizontal, 12).padding(.vertical, 2)
        }
    }
}
