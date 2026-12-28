import CarPlay
import MediaPlayer
import Observation
import UIKit

/// Koda in the car: an audio app with Home, Playlists, Library and Explore tabs, and the system
/// Now Playing screen with shuffle, like, radio, speed and a sheet for the sleep timer, repeat and
/// adding the song to a playlist.
///
/// Home: Continue listening, For the Drive mixes, Your playlists, Your artists, Speed dial, Quick picks, Liked songs.
/// Playlists: liked songs, downloads, playlists made in Koda, the account's YouTube Music playlists
/// and saved ones (see `CarPlaySceneDelegate+Playlists.swift`).
/// Library: recently played, songs on this iPhone, saved albums and artists.
/// Explore: the region's categories as cards (Khaleeji, Arabic, … see `CarPlayCategories.swift`),
/// YouTube Music's Moods & genres, then its Home shelves. Home has one row of the categories too.
/// Every list respects `CPListTemplate.maximumItemCount` and `maximumSectionCount`, and rebuilds
/// only when what it shows changes; the song playing is marked in every list on screen.
@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPNowPlayingTemplateObserver {
    var interfaceController: CPInterfaceController?
    var tabBar: CPTabBarTemplate?
    let home = CPListTemplate(title: String(localized: "Home"), sections: [])
    let playlistsTab = CPListTemplate(title: String(localized: "Playlists"), sections: [])
    let libraryList = CPListTemplate(title: String(localized: "Library"), sections: [])
    let explore = CPListTemplate(title: String(localized: "Explore"), sections: [])

    var player: MusicPlayer { .shared }
    var library: LibraryStore { .shared }
    var accountPlaylists: CarPlayAccountPlaylists { .shared }

    enum Remote: Equatable { case loading, loaded, failed }

    // Home: what comes from the network, kept so local changes rebuild Home without refetching.
    private var homeTask: Task<Void, Never>?
    private var exploreTask: Task<Void, Never>?
    var homeRemote = Remote.loading
    var quickPicks: [Song] = []
    var homeFallback: [MusicShelf] = []
    var buildingMix = false

    // Explore
    var exploreRemote = Remote.loading
    var moods: [MoodGroup] = []
    var exploreShelves: [MusicShelf] = []
    /// Bumped by each Explore load: only the latest one (the current region's) may fill the tab.
    var exploreLoad = 0

    // Signatures of what each screen last showed.
    var lastHomeState = ""
    var lastLibraryState = ""
    var lastPlaylistsState: Int?
    var lastButtonState = ""
    var lastMarkState = ""
    /// The connection and account last seen, to reload what depends on them when they change.
    var lastOnline: Bool?
    var lastAccount: UUID?
    var watchedEnvironment = false
    /// Region and language the category cards were built for; Settings can change either.
    var categorySignature = ""
    var defaultsObserver: NSObjectProtocol?
    /// Bumped on every connect, so an observation loop from an earlier connection ends instead of
    /// running alongside the new one.
    var observation = 0

    /// Song rows on screen and the song each shows, so the playing mark moves without a rebuild.
    let songMarks = NSMapTable<CPListItem, NSString>.weakToStrongObjects()
    /// Playlist rows and the playlist each opens.
    let playlistMarks = NSMapTable<CPListItem, NSString>.weakToStrongObjects()
    /// The playlist the car started playing, and its songs.
    var playingSource: (key: String, ids: Set<String>)?
    /// Pushed pages that follow the library (a playlist's songs, the history).
    var livePages: [LivePage] = []
    /// Drawn covers, by name, so lists rebuilt every few seconds don't redraw them (bounded).
    let tiles = CarPlayTileCache()
    /// The Up Next screen while it is open, its page of rows, and what it last showed
    /// (see `CarPlaySceneDelegate+UpNext.swift`).
    weak var upNextTemplate: CPListTemplate?
    var upNextPage = 0
    var lastUpNextState = ""

    // MARK: Connection

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        self.interfaceController = interfaceController
        home.tabImage = UIImage(systemName: "house.fill")
        home.emptyViewTitleVariants = [String(localized: "Nothing here yet")]
        playlistsTab.tabImage = UIImage(systemName: "music.note.list")
        libraryList.tabImage = UIImage(systemName: "music.note.square.stack.fill")
        libraryList.emptyViewTitleVariants = [String(localized: "Nothing here yet")]
        explore.tabImage = UIImage(systemName: "sparkles")
        let templates = [home, playlistsTab, libraryList, explore].prefix(max(1, CPTabBarTemplate.maximumTabCount))
        let tabs = CPTabBarTemplate(templates: Array(templates))
        tabBar = tabs
        interfaceController.setRootTemplate(tabs, animated: false, completion: nil)
        configureNowPlaying()
        accountPlaylists.onChange = { [weak self] in
            self?.refreshPlaylists()
            self?.refreshHome()
        }
        accountPlaylists.refresh(force: true)
        categorySignature = CarPlayCategoryLayout.signature(region: categoryRegion, language: categoryLanguage)
        // A connect without a disconnect in between must not leave the old observer behind.
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.regionMayHaveChanged() }
        }
        loadHomeRemote()
        loadExplore()
        warmCategories()
        observation += 1
        observe(observation)
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        homeTask?.cancel()
        exploreTask?.cancel()
        exploreLoad += 1
        CPNowPlayingTemplate.shared.remove(self)
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
        defaultsObserver = nil
        accountPlaylists.onChange = nil
        self.interfaceController = nil
        tabBar = nil
        livePages = []
        upNextTemplate = nil
        upNextPage = 0
        lastUpNextState = ""
        songMarks.removeAllObjects()
        playlistMarks.removeAllObjects()
        lastHomeState = ""; lastLibraryState = ""; lastPlaylistsState = nil; lastButtonState = ""; lastMarkState = ""
        watchedEnvironment = false
    }

    // MARK: Observation

    /// Rebuilds whatever changed in the library or the player, then watches again. Each screen
    /// compares a small signature first, so the frequent play-time updates cost almost nothing.
    private func observe(_ generation: Int) {
        guard tabBar != nil, generation == observation else { return }
        withObservationTracking {
            watchEnvironment()
            refreshHome()
            refreshPlaylists()
            refreshLibraryTab()
            refreshLivePages()
            refreshUpNext()
            refreshPlayingMarks()
            refreshNowPlayingButtons()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe(generation) }
        }
    }

    /// Reloads what failed for want of a signal once it is back, and the account's playlists when
    /// the account changes.
    private func watchEnvironment() {
        let online = NetworkStatus.shared.isOnline
        let account = AccountModel.shared.active?.id
        defer { lastOnline = online; lastAccount = account; watchedEnvironment = true }
        guard watchedEnvironment else { return }
        if account != lastAccount {
            accountPlaylists.refresh(force: true)
            loadHomeRemote()
            loadExplore()
            return
        }
        if online != lastOnline {
            accountPlaylists.refresh()
            if online {
                if homeRemote == .failed { loadHomeRemote() }
                if exploreRemote == .failed { loadExplore() }
            } else {
                loadHomeRemote()
                loadExplore()
            }
        }
    }

    /// Settings › Region (or the content language) changed: other categories, other titles, other
    /// pages. Explore's moods and shelves follow the region too.
    private func regionMayHaveChanged() {
        let now = CarPlayCategoryLayout.signature(region: categoryRegion, language: categoryLanguage)
        guard tabBar != nil, now != categorySignature else { return }
        categorySignature = now
        loadHomeRemote()
        loadExplore()
        warmCategories()
    }

    /// Rebuilds the screens that show category cards (new song counts, another region).
    func refreshCategoryRows() {
        guard tabBar != nil else { return }
        refreshHome(force: true)
        if exploreRemote != .loading { apply(exploreSections(), to: explore) }
    }

    // MARK: Home

    private func loadHomeRemote() {
        homeTask?.cancel()
        quickPicks = []
        homeFallback = []
        homeRemote = NetworkStatus.shared.isOnline ? .loading : .failed
        refreshHome(force: true)
        guard homeRemote == .loading else { return }
        let seed = library.recentSongs.first(where: { !$0.isLocal }) ?? library.data.likedSongs.first(where: { !$0.song.isLocal })?.song
        homeTask = Task { [weak self] in
            var picks: [Song] = []
            if let seed, let results = try? await MusicAPI.radio(for: seed.id) {
                var seen: Set<String> = [seed.id]
                picks = Array(results.lazy.filter { seen.insert($0.id).inserted }.prefix(12))
            }
            guard !Task.isCancelled else { return }
            var fallback: [MusicShelf] = []
            if picks.isEmpty, let shelves = try? await MusicAPI.home().shelves {
                fallback = Array(shelves.filter { !$0.items.isEmpty }.prefix(3))
            }
            guard let self, !Task.isCancelled else { return }
            quickPicks = picks
            homeFallback = fallback
            homeRemote = picks.isEmpty && fallback.isEmpty ? .failed : .loaded
            refreshHome(force: true)
        }
    }

    private func refreshHome(force: Bool = false) {
        let data = library.data
        let current = player.current
        let paused = current != nil && !player.isPlaying
        let state = [
            "\(data.plays.count)|\(data.likedSongs.count)|\(data.downloads.count)|\(LocalMusicLibrary.shared.songs.count)",
            data.tasteArtists.joined(separator: ","),
            "\(current?.id ?? "")|\(paused)|\(player.upNext.first?.id ?? "")|\(homeRemote)|\(quickPicks.count)|\(homeFallback.count)",
            Daypart(hour: Calendar.current.component(.hour, from: .now)).rawValue,
            categorySignature,
            homePlaylists().map { "\($0.source.key)\($0.count ?? -1)\($0.title)" }.joined(separator: ","),
        ].joined(separator: "|")
        guard force || state != lastHomeState else { return }
        lastHomeState = state
        apply(homeSections(), to: home)
    }

    private func homeSections() -> [Section] {
        var sections: [Section] = []
        if let song = player.current, !player.isPlaying {
            sections.append(Section(header: String(localized: "Continue listening"), items: [continueItem(song)]))
        }
        // The song playing and what follows: the list to pick the next song, with the mini player.
        if let song = player.current { sections.append(Section(items: [upNextHomeItem(song)])) }
        if homeRemote == .failed {
            sections.append(Section(items: offlineItems { [weak self] in self?.loadHomeRemote() }))
        }
        let inputs = MixBuilder.inputs()
        let top = Array(inputs.top.prefix(Int(CPMaximumNumberOfGridImages)))
        if top.count >= 2 { sections.append(Section(items: [speedDialRow(top)])) }
        let mixes = MixPlanner.mixes(for: inputs, hour: Calendar.current.component(.hour, from: .now), limit: 12)
        if !mixes.isEmpty { sections.append(Section(items: [mixRow(mixes)])) }
        // The region's categories (Khaleeji, Arabic, …): one row here, all of them on Explore.
        if let categories = categoryRows(maxRows: 1).first { sections.append(Section(items: [categories])) }
        let playlists = homePlaylists()
        if playlists.count >= 2 { sections.append(Section(items: [playlistShelfRow(playlists)])) }
        let artists = topArtists(limit: Int(CPMaximumNumberOfGridImages))
        if artists.count >= 3 { sections.append(Section(items: [artistRow(artists)])) }

        switch homeRemote {
        case .loading:
            sections.append(Section(header: String(localized: "Quick picks"), items: [loadingItem()]))
        case .failed:
            break // Recovery controls precede the online shelves.
        case .loaded:
            if !quickPicks.isEmpty {
                sections.append(Section(header: String(localized: "Quick picks"), items: songItems(quickPicks)))
            }
        }
        let liked = library.data.likedSongs.prefix(12).map(\.song)
        if !liked.isEmpty { sections.append(Section(header: String(localized: "Liked songs"), items: songItems(liked))) }
        for shelf in homeFallback { sections.append(Section(header: shelf.title, items: cardItems(Array(shelf.items.prefix(10))))) }
        return sections
    }

    /// The last song, paused: one tap resumes it where it stopped.
    private func continueItem(_ song: Song) -> CPListItem {
        let duration = player.duration > 0 ? player.duration : Double(song.duration ?? 0)
        let position = player.currentTime
        var detail = song.artist
        if duration > 0, position > 1 {
            let left = Int(max(0, duration - position)).formattedDuration
            detail = String(localized: "\(song.artist) · \(left) left")
        }
        let item = CPListItem(text: song.title, detailText: detail, image: CarPlayArtwork.cached(song.artwork) ?? songTile(song),
                              accessoryImage: UIImage(systemName: "play.circle.fill"), accessoryType: .none)
        if duration > 0 { item.playbackProgress = min(1, max(0, position / duration)) }
        item.handler = { [weak self] _, completion in
            self?.player.play()
            self?.showNowPlaying()
            completion()
        }
        loadImage(song.artwork, into: item)
        return item
    }

    // MARK: For the Drive

    private func mixRow(_ mixes: [DriveMix]) -> CPListImageRowItem {
        let shown = Array(mixes.prefix(Int(CPMaximumNumberOfGridImages)))
        let elements = shown.map { mix in
            CPListImageRowItemCardElement(image: mixTile(mix), showsImageFullHeight: true, title: mix.title,
                                          subtitle: mix.subtitle, tintColor: mixColor(mix))
        }
        let row = CPListImageRowItem(text: String(localized: "For the Drive"), cardElements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            guard let self, shown.indices.contains(index) else { completion(); return }
            self.start(shown[index], completion: completion)
        }
        // The row's title opens every mix as a list.
        row.handler = { [weak self] _, completion in
            self?.pushMixes(mixes); completion()
        }
        return row
    }

    private func pushMixes(_ mixes: [DriveMix]) {
        let items = mixes.map { mix -> CPListItem in
            let item = CPListItem(text: mix.title, detailText: mix.subtitle, image: mixTile(mix))
            item.handler = { [weak self] _, completion in self?.start(mix, completion: completion) }
            return item
        }
        let t = CPListTemplate(title: String(localized: "For the Drive"), sections: [])
        apply([Section(items: items)], to: t)
        push(t)
    }

    /// Builds the mix (the list shows its spinner meanwhile), then plays it.
    private func start(_ mix: DriveMix, completion: @escaping () -> Void) {
        guard !buildingMix else { completion(); return }
        buildingMix = true
        Task {
            let songs = await MixBuilder.build(mix)
            buildingMix = false
            completion()
            guard !songs.isEmpty else {
                alert(String(localized: "Couldn't make this mix"),
                      message: String(localized: "Check your connection, or play your downloads."))
                return
            }
            player.play(songs, startAt: 0)
            showNowPlaying()
        }
    }

    private func mixTile(_ mix: DriveMix) -> UIImage {
        // Home is rebuilt often: draw each tile once.
        let name = "mix|\(mix.symbol)|\(mix.hue)"
        if let tile = tiles[name] { return tile }
        let tile = CarPlayArtwork.tile(symbol: mix.symbol, colors: CarPlayArtwork.shades(mixColor(mix)))
        tiles[name] = tile
        return tile
    }

    private func mixColor(_ mix: DriveMix) -> UIColor {
        UIColor(hue: mix.hue, saturation: 0.7, brightness: 0.85, alpha: 1)
    }

    // MARK: Your artists

    private struct ArtistSummary { var id: String; var name: String; var artwork: URL? }

    /// The most played artists of the recent history that have a YouTube Music page.
    private func topArtists(limit: Int) -> [ArtistSummary] {
        var counts: [String: (name: String, plays: Int, artwork: URL?)] = [:]
        for p in library.data.plays.suffix(3000) {
            guard let id = p.song.artistId, !p.song.isLocal else { continue }
            let name = p.song.artist.components(separatedBy: ",").first?.trimmingCharacters(in: .whitespaces) ?? p.song.artist
            guard !name.isEmpty else { continue }
            let c = counts[id] ?? (name, 0, p.song.artwork)
            counts[id] = (c.name, c.plays + 1, c.artwork)
        }
        return counts.sorted { $0.value.plays > $1.value.plays }.prefix(limit)
            .map { ArtistSummary(id: $0.key, name: $0.value.name, artwork: $0.value.artwork) }
    }

    private func artistRow(_ artists: [ArtistSummary]) -> CPListImageRowItem {
        let elements = artists.map {
            CPListImageRowItemImageGridElement(image: CarPlayArtwork.cached($0.artwork) ?? CarPlayArtwork.placeholder,
                                               imageShape: .circular, title: $0.name, accessorySymbolName: nil)
        }
        let row = CPListImageRowItem(text: String(localized: "Your artists"), imageGridElements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            if artists.indices.contains(index) { self?.openArtist(id: artists[index].id, name: artists[index].name) }
            completion()
        }
        row.handler = { [weak self] _, completion in
            if let first = artists.first { self?.openArtist(id: first.id, name: first.name) }
            completion()
        }
        loadImages(artists.map(\.artwork), into: row)
        return row
    }

    // MARK: Speed dial

    private func speedDialRow(_ songs: [Song]) -> CPListImageRowItem {
        let elements = songs.map {
            CPListImageRowItemImageGridElement(image: CarPlayArtwork.cached($0.artwork) ?? songTile($0),
                                               imageShape: .roundedRectangle, title: $0.title, accessorySymbolName: nil)
        }
        let row = CPListImageRowItem(text: String(localized: "Speed dial"), imageGridElements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            self?.play(songs, at: index); completion()
        }
        row.handler = { [weak self] _, completion in self?.play(songs, at: 0); completion() }
        loadImages(songs.map(\.artwork), into: row)
        return row
    }

    // MARK: Library and History

    private func refreshLibraryTab() {
        // The library changes every few seconds while a play is recorded: rebuild only for what the tab shows.
        let data = library.data
        let state = [
            "\(data.likedSongs.count)|\(data.downloads.count)|\(data.likedSongs.first?.song.id ?? "")|\(data.downloads.first?.song.id ?? "")",
            "\(data.plays.isEmpty)|\(LocalMusicLibrary.shared.songs.count)",
            (data.savedCollections + data.followedArtists).map(\.id).joined(separator: ","),
        ].joined(separator: "|")
        guard state != lastLibraryState else { return }
        lastLibraryState = state
        apply(librarySections(), to: libraryList)
    }

    private func librarySections() -> [Section] {
        var rows: [CPListItem] = []
        if !library.data.downloads.isEmpty {
            rows.append(playlistItem(CarPlayPlaylistCatalog.downloadsEntry(library.data.downloads.map(\.song))))
        }
        if !library.data.likedSongs.isEmpty {
            rows.append(playlistItem(CarPlayPlaylistCatalog.likedEntry(library.data.likedSongs.map(\.song))))
        }
        if !library.data.plays.isEmpty {
            let item = CPListItem(text: String(localized: "Recently played"), detailText: nil, image: CarPlayArtwork.symbol("clock.fill", tint: .systemIndigo))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in self?.openHistory(); completion() }
            rows.append(item)
        }
        let local = LocalMusicLibrary.shared.songs
        if !local.isEmpty {
            let item = CPListItem(text: String(localized: "On this iPhone"), detailText: CarPlayPlaylistCatalog.songCount(local.count),
                                  image: CarPlayArtwork.symbol("iphone", tint: .systemTeal))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in
                self?.openSongs(String(localized: "On this iPhone"), source: "onThisiPhone") { LocalMusicLibrary.shared.songs }
                completion()
            }
            rows.append(item)
        }
        var sections = [Section(items: rows)]
        // Playlists have their own tab; albums stay here.
        let albums = library.data.savedCollections.filter { $0.kind != .playlist }
        if !albums.isEmpty { sections.append(Section(header: String(localized: "Albums"), items: cardItems(albums))) }
        if !library.data.followedArtists.isEmpty {
            sections.append(Section(header: String(localized: "Artists"), items: cardItems(library.data.followedArtists)))
        }
        return sections
    }

    /// The songs played lately, newest first, with a row to shuffle them; follows new plays.
    private func openHistory() {
        let t = CPListTemplate(title: String(localized: "History"), sections: [])
        t.emptyViewTitleVariants = [String(localized: "No history")]
        t.emptyViewSubtitleVariants = [String(localized: "Songs you play show up here.")]
        let render = { [weak self, weak t] in
            guard let self, let t else { return }
            let recent = Array(self.library.recentSongs.prefix(100))
            var sections: [Section] = []
            if recent.count > 1 {
                let shuffle = CPListItem(text: String(localized: "Shuffle history"), detailText: nil, image: CarPlayArtwork.symbol("shuffle"))
                shuffle.handler = { [weak self] _, completion in self?.shuffle(recent); completion() }
                sections.append(Section(items: [shuffle]))
            }
            sections.append(Section(header: String(localized: "Recently played"), items: self.songItems(recent)))
            self.apply(sections, to: t)
        }
        render()
        livePages.append(LivePage(template: t, signature: { [weak self] in
            let plays = self?.library.data.plays
            return "\(plays?.count ?? 0)|\(plays?.last?.song.id ?? "")"
        }, rebuild: render))
        push(t)
    }

    // MARK: Explore

    private func loadExplore() {
        exploreTask?.cancel()
        exploreLoad += 1
        moods = []
        exploreShelves = []
        guard NetworkStatus.shared.isOnline else {
            exploreRemote = .failed
            apply(exploreSections(), to: explore)
            return
        }
        exploreRemote = .loading
        let generation = exploreLoad
        // The categories come from the phone and the cache: they show while the rest loads.
        apply(categorySections() + [Section(items: [loadingItem()])], to: explore)
        exploreTask = Task { [weak self] in
            async let moodsResult = try? MusicAPI.moodsAndGenres()
            async let homeResult = try? MusicAPI.home()
            let (groups, page) = await (moodsResult, homeResult)
            // A region change started another load meanwhile: this answer is the old region's.
            guard let self, !Task.isCancelled, generation == exploreLoad else { return }
            moods = groups ?? []
            exploreShelves = page?.shelves ?? []
            exploreRemote = moods.isEmpty && exploreShelves.isEmpty ? .failed : .loaded
            apply(exploreSections(), to: explore)
        }
    }

    /// The category cards, in rows, under one "Categories" heading row.
    private func categorySections() -> [Section] {
        let rows = categoryRows(maxRows: 3)
        return rows.isEmpty ? [] : [Section(items: rows)]
    }

    private func exploreSections() -> [Section] {
        guard exploreRemote != .failed else {
            return categorySections() + [Section(items: offlineItems { [weak self] in self?.loadExplore() })]
        }
        var sections = categorySections()
        for (i, group) in moods.enumerated() {
            // Commute leads the moods: it is what a driver most likely wants.
            var categories = group.categories
            if i == 0, let commute = categories.firstIndex(where: { $0.title.localizedCaseInsensitiveContains("Commute") }) {
                categories.insert(categories.remove(at: commute), at: 0)
            }
            sections.append(Section(items: [moodRow(group.title, categories)]))
        }
        for shelf in exploreShelves.prefix(8) {
            sections.append(Section(header: shelf.title, items: cardItems(Array(shelf.items.prefix(10)))))
        }
        return sections
    }

    private func moodRow(_ title: String, _ categories: [MoodCategory]) -> CPListImageRowItem {
        let shown = Array(categories.prefix(Int(CPMaximumNumberOfGridImages)))
        let elements = shown.map {
            CPListImageRowItemImageGridElement(image: moodTile($0), imageShape: .roundedRectangle, title: $0.title, accessorySymbolName: nil)
        }
        let row = CPListImageRowItem(text: title, imageGridElements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            if shown.indices.contains(index) { self?.openMood(shown[index]) }
            completion()
        }
        // The row's title lists every category of the group.
        row.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            let items = categories.map { category -> CPListItem in
                let item = CPListItem(text: category.title, detailText: nil, image: self.moodTile(category))
                item.accessoryType = .disclosureIndicator
                item.handler = { [weak self] _, completion in self?.openMood(category); completion() }
                return item
            }
            let t = CPListTemplate(title: title, sections: [])
            self.apply([Section(items: items)], to: t)
            self.push(t)
            completion()
        }
        return row
    }

    private func moodTile(_ category: MoodCategory) -> UIImage {
        let name = "mood|\(category.title)|\(category.color ?? 0)"
        if let tile = tiles[name] { return tile }
        let base = category.color.map(CarPlayArtwork.color(argb:)) ?? .systemIndigo
        let tile = CarPlayArtwork.tile(symbol: Self.moodSymbol(category.title), colors: CarPlayArtwork.shades(base))
        tiles[name] = tile
        return tile
    }

    private static func moodSymbol(_ title: String) -> String {
        let t = title.lowercased()
        let table: [(String, String)] = [
            ("commute", "car.fill"), ("chill", "leaf.fill"), ("energ", "bolt.fill"), ("feel good", "face.smiling"),
            ("focus", "scope"), ("gaming", "gamecontroller.fill"), ("party", "party.popper.fill"), ("romance", "heart.fill"),
            ("sad", "cloud.rain.fill"), ("sleep", "moon.zzz.fill"), ("workout", "figure.run"), ("classical", "pianokeys"),
            ("jazz", "music.quarternote.3"), ("rock", "guitars.fill"), ("metal", "flame.fill"), ("hip-hop", "music.mic"),
            ("dance", "sparkles"), ("decades", "clock.arrow.circlepath"), ("seasonal", "snowflake"), ("arab", "moon.stars.fill"),
            ("khaleeji", "sun.horizon.fill"), ("iraqi", "music.note.house.fill"), ("latin", "sun.max.fill"),
        ]
        return table.first { t.contains($0.0) }?.1 ?? "music.note"
    }

    private func openMood(_ category: MoodCategory) {
        let t = CPListTemplate(title: category.title, sections: [])
        push(t) { [weak self] in
            guard let self, let shelves = try? await MusicAPI.moodPlaylists(category) else { return nil }
            return shelves.map { Section(header: $0.title, items: self.cardItems(Array($0.items.prefix(12)))) }
        }
    }

    // MARK: Pages

    struct Section {
        var header: String?
        var items: [any CPListTemplateItem]
    }

    /// A pushed page that rebuilds when what it shows changes in the library.
    final class LivePage {
        weak var template: CPListTemplate?
        let signature: () -> String
        let rebuild: () -> Void
        var last: String

        init(template: CPListTemplate, signature: @escaping () -> String, rebuild: @escaping () -> Void) {
            self.template = template
            self.signature = signature
            self.rebuild = rebuild
            last = signature()
        }
    }

    private func refreshLivePages() {
        livePages.removeAll { $0.template == nil }
        for page in livePages {
            let now = page.signature()
            guard now != page.last else { continue }
            page.last = now
            page.rebuild()
        }
    }

    /// What a page of songs shows: the songs, and for the header its artwork and a radio seed.
    struct SongPage {
        var songs: [Song]
        var subtitle: String?
        var artwork: URL?
        /// Drawn artwork for the header (a category's card), instead of a cover to download.
        var thumbnail: UIImage? = nil
    }

    /// Puts sections on a template, trimmed to the car's section and item limits.
    func apply(_ sections: [Section], to template: CPListTemplate) {
        var budget = Int(CPListTemplate.maximumItemCount)
        var out: [CPListSection] = []
        for section in sections.filter({ !$0.items.isEmpty }).prefix(Int(CPListTemplate.maximumSectionCount)) {
            guard budget > 0 else { break }
            let items = Array(section.items.prefix(budget))
            budget -= items.count
            out.append(CPListSection(items: items, header: section.header, sectionIndexTitle: nil))
        }
        template.updateSections(out)
    }

    /// Pushes a template showing "Loading…", then fills it; a failed load offers to try again.
    func push(_ template: CPListTemplate, load: @escaping () async -> [Section]?) {
        template.emptyViewTitleVariants = [String(localized: "Nothing here yet")]
        push(template)
        fill(template, load: load)
    }

    private func fill(_ template: CPListTemplate, load: @escaping () async -> [Section]?) {
        apply([Section(items: [loadingItem()])], to: template)
        Task { [weak self, weak template] in
            let sections = await load()
            guard let self, let template else { return }
            if let sections {
                self.apply(sections, to: template)
            } else {
                self.apply([Section(items: self.offlineItems { [weak self, weak template] in
                    if let template { self?.fill(template, load: load) }
                })], to: template)
            }
        }
    }

    /// A page of songs with Play, Shuffle and Radio: in the details header where the car supports
    /// one (iOS 26.4), otherwise as the first rows.
    private func pushSongs(_ title: String, load: @escaping () async -> SongPage?) {
        let t = CPListTemplate(title: title, sections: [])
        push(t) { [weak self, weak t] in
            guard let page = await load() else { return nil }
            guard let self, let t else { return [] }
            return self.songPageSections(page, title: title, in: t)
        }
    }

    /// The songs of a page with Play and Shuffle (and Radio) on top; tapping a song plays the whole
    /// page from it. `source` names the playlist, for the playing mark; `footer` follows the songs.
    func songPageSections(_ page: SongPage, title: String, in template: CPListTemplate,
                          source: String? = nil, footer: [CPListItem] = []) -> [Section] {
        let songs = page.songs
        guard !songs.isEmpty else {
            if #available(iOS 26.4, *) { template.listHeader = nil }
            return footer.isEmpty ? [] : [Section(items: footer)]
        }
        let actions: [(String, String, () -> Void)] = [
            (String(localized: "Play"), "play.fill", { [weak self] in self?.play(songs, at: 0, radio: false, source: source) }),
            (String(localized: "Shuffle"), "shuffle", { [weak self] in self?.shuffle(songs, source: source) }),
            (String(localized: "Radio"), "dot.radiowaves.left.and.right", { [weak self] in
                guard let seed = songs.first(where: { !$0.isLocal }) else { return }
                self?.player.startRadio(from: seed); self?.showNowPlaying()
            }),
        ]
        var sections: [Section] = []
        if #available(iOS 26.4, *) {
            let buttons = actions.prefix(CPListTemplateDetailsHeader.maximumActionButtonCount).map { action -> CPButton in
                let button = CPButton(image: UIImage(systemName: action.1)!) { _ in action.2() }
                button.title = action.0
                return button
            }
            let artwork = page.thumbnail == nil ? page.artwork ?? songs.first?.artwork : nil
            let header = CPListTemplateDetailsHeader(thumbnail: CPThumbnailImage(image: page.thumbnail ?? CarPlayArtwork.cached(artwork) ?? CarPlayArtwork.placeholder),
                                                     title: title, subtitle: page.subtitle ?? String(localized: "\(songs.count) songs"),
                                                     actionButtons: Array(buttons))
            header.wantsAdaptiveBackgroundStyle = true
            template.listHeader = header
            if let artwork, CarPlayArtwork.cached(artwork) == nil {
                Task { [weak header, weak template] in
                    guard let image = await CarPlayArtwork.image(artwork), let header, let template else { return }
                    header.thumbnail = CPThumbnailImage(image: image)
                    template.listHeader = header
                }
            }
        } else {
            // Play and Shuffle as the first rows; Radio stays on the song's own Now Playing screen.
            let rows = actions.prefix(songs.count > 1 ? 2 : 1).map { action -> CPListItem in
                let item = CPListItem(text: action.0, detailText: nil, image: CarPlayArtwork.symbol(action.1))
                item.handler = { _, completion in action.2(); completion() }
                return item
            }
            sections.append(Section(items: rows))
        }
        // Leave room for the footer (a "load more" row) within the car's item limit.
        let room = Int(CPListTemplate.maximumItemCount) - sections.reduce(0) { $0 + $1.items.count } - footer.count
        sections.append(Section(items: songItems(songs, limit: room, source: source) + footer))
        return sections
    }

    private func openArtist(id: String, name: String) {
        pushSongs(name) {
            guard let page = try? await MusicAPI.artist(id) else { return nil }
            return SongPage(songs: page.topSongs, subtitle: page.subscribers, artwork: page.thumbnail.flatMap { URL(string: $0.upscaledThumbnail()) })
        }
    }

    func openCollection(_ card: MusicCard) {
        if card.kind == .artist { openArtist(id: card.id, name: card.title); return }
        // Playlists can be long: they load page by page.
        if card.kind == .playlist { openPlaylist(CarPlayPlaylistCatalog.remoteEntry(card, saved: true)); return }
        pushSongs(card.title) {
            guard let page = try? await MusicAPI.collection(card.id) else { return nil }
            return SongPage(songs: page.songs, subtitle: page.subtitle.isEmpty ? nil : page.subtitle,
                            artwork: page.thumbnail.flatMap { URL(string: $0.upscaledThumbnail()) } ?? card.artwork)
        }
    }

    // MARK: Items

    /// Rows for songs; a tap plays all of `songs` (not only the rows shown) from that song.
    func songItems(_ songs: [Song], limit: Int? = nil, source: String? = nil) -> [CPListItem] {
        let shown = songs.prefix(max(0, min(limit ?? .max, Int(CPListTemplate.maximumItemCount))))
        let currentId = player.current?.id
        return shown.enumerated().map { i, song in
            let item = CPListItem(text: song.title, detailText: song.artist,
                                  image: CarPlayArtwork.cached(song.artwork) ?? songTile(song))
            item.isPlaying = currentId == song.id
            item.playingIndicatorLocation = .trailing
            item.handler = { [weak self] _, completion in self?.play(songs, at: i, source: source); completion() }
            songMarks.setObject(song.id as NSString, forKey: item)
            loadImage(song.artwork, into: item)
            return item
        }
    }

    func cardItems(_ cards: [MusicCard]) -> [CPListItem] {
        cards.prefix(Int(CPListTemplate.maximumItemCount)).map { card in
            let item = CPListItem(text: card.title, detailText: card.subtitle,
                                  image: CarPlayArtwork.cached(card.artwork) ?? CarPlayArtwork.placeholder)
            loadImage(card.artwork, into: item)
            if let song = card.song {
                item.handler = { [weak self] _, completion in self?.play([song], at: 0); completion() }
            } else {
                item.accessoryType = .disclosureIndicator
                item.handler = { [weak self] _, completion in self?.openCollection(card); completion() }
            }
            return item
        }
    }

    func loadingItem() -> CPListItem {
        let item = CPListItem(text: String(localized: "Loading…"), detailText: nil)
        item.isEnabled = false
        return item
    }

    /// Shown when YouTube Music can't be reached: try again, or keep driving with the downloads.
    func offlineItems(retry: @escaping () -> Void) -> [CPListItem] {
        let again = CPListItem(text: String(localized: "Can't reach YouTube Music"), detailText: String(localized: "Tap to try again"),
                               image: CarPlayArtwork.symbol("wifi.exclamationmark", tint: .systemOrange))
        again.handler = { _, completion in retry(); completion() }
        var items = [again]
        let offline = MixBuilder.inputs().offline
        if !offline.isEmpty {
            let play = CPListItem(text: String(localized: "Play your downloads"), detailText: String(localized: "\(offline.count) songs, no signal needed"),
                                  image: CarPlayArtwork.symbol("arrow.down.circle.fill", tint: .systemGreen))
            play.handler = { [weak self] _, completion in self?.shuffle(offline); completion() }
            items.insert(play, at: 0)
        }
        return items
    }

    func loadImage(_ url: URL?, into item: CPListItem) {
        guard let url, CarPlayArtwork.cached(url) == nil else { return }
        Task { [weak item] in
            guard item != nil, let image = await CarPlayArtwork.image(url) else { return }
            item?.setImage(image)
        }
    }

    func loadImages(_ urls: [URL?], into row: CPListImageRowItem) {
        guard urls.contains(where: { $0 != nil && CarPlayArtwork.cached($0) == nil }) else { return }
        let elements = row.elements
        Task { [weak row] in
            for (element, url) in zip(elements, urls) {
                // The row was replaced (or CarPlay went away): stop downloading its covers.
                guard row != nil else { return }
                if let image = await CarPlayArtwork.image(url) { element.image = image }
            }
            // Assigning the elements again makes a row on screen reload, once for all the covers.
            row?.elements = elements
        }
    }

    // MARK: Playback

    func play(_ songs: [Song], at index: Int, radio: Bool? = nil, source: String? = nil) {
        guard songs.indices.contains(index) else { return }
        remember(source, songs)
        player.play(songs, startAt: index, radio: radio ?? (songs.count == 1))
        showNowPlaying()
    }

    func shuffle(_ songs: [Song], source: String? = nil) {
        guard !songs.isEmpty else { return }
        remember(source, songs)
        player.play(songs, startAt: Int.random(in: 0..<songs.count), shuffled: true)
        showNowPlaying()
    }

    /// Notes the playlist a queue came from: its row shows the playing mark, and Home lists it first.
    private func remember(_ source: String?, _ songs: [Song]) {
        guard let source else { playingSource = nil; return }
        playingSource = (source, Set(songs.map(\.id)))
        recentPlaylistKeys = CarPlayPlaylistCatalog.remember(source, in: recentPlaylistKeys)
        refreshHome()
    }

    /// Moves the playing mark to the song now playing (and its playlist) in every list on screen.
    private func refreshPlayingMarks() {
        let current = player.current?.id ?? ""
        let source = playingSource.flatMap { $0.ids.contains(current) ? $0.key : nil } ?? ""
        let state = current + "|" + source
        guard state != lastMarkState else { return }
        lastMarkState = state
        for case let item as CPListItem in songMarks.keyEnumerator().allObjects {
            let playing = (songMarks.object(forKey: item) as String?) == current
            if item.isPlaying != playing { item.isPlaying = playing }
        }
        for case let item as CPListItem in playlistMarks.keyEnumerator().allObjects {
            let playing = !source.isEmpty && (playlistMarks.object(forKey: item) as String?) == source
            if item.isPlaying != playing { item.isPlaying = playing }
        }
    }

    /// Whether the song playing came from this playlist, for a row built now.
    func isPlaying(source key: String) -> Bool {
        guard let source = playingSource, source.key == key, let current = player.current?.id else { return false }
        return source.ids.contains(current)
    }

    func alert(_ title: String, message: String) {
        let ok = CPAlertAction(title: String(localized: "OK"), style: .cancel) { [weak self] _ in
            self?.interfaceController?.dismissTemplate(animated: true, completion: nil)
        }
        // `titleVariants` are renderings of one title (longest first), not title and message.
        let text = message.isEmpty ? title : "\(title) — \(message)"
        present(CPAlertTemplate(titleVariants: [text], actions: [ok]))
    }

    /// The current modal, then a template, waiting for its dismissal. A rejected presentation with
    /// no completion block raises an Objective-C exception in CarPlay.
    private func present(_ template: CPTemplate) {
        guard let controller = interfaceController else { return }
        let show = {
            controller.presentTemplate(template, animated: true) { _, error in
                if let error { NSLog("CarPlay: could not present template: %@", error.localizedDescription) }
            }
        }
        if controller.presentedTemplate != nil {
            controller.dismissTemplate(animated: false) { _, _ in Task { @MainActor in show() } }
        } else {
            show()
        }
    }

    /// Pushes a template, keeping the navigation stack within CarPlay's audio-app depth (the root
    /// plus four). A fifth push would be rejected, and without a completion block it throws.
    func push(_ template: CPTemplate) {
        guard let controller = interfaceController else { return }
        let show = {
            controller.pushTemplate(template, animated: true) { _, error in
                if let error { NSLog("CarPlay: could not push template: %@", error.localizedDescription) }
            }
        }
        if controller.templates.count >= 5 {
            controller.popToRootTemplate(animated: false) { _, _ in Task { @MainActor in show() } }
        } else {
            show()
        }
    }

    // MARK: Now Playing

    private func configureNowPlaying() {
        let np = CPNowPlayingTemplate.shared
        np.add(self)
        np.upNextTitle = String(localized: "Up Next")
        // The mini player shows the song playing while the listener is on Up Next or any list.
        if #available(iOS 27.0, *) { np.allowsMiniPlayer = true }
        lastButtonState = ""
        refreshNowPlayingButtons()
    }

    private func refreshNowPlayingButtons() {
        let song = player.current
        let liked = song.map(library.isLiked) ?? false
        let sleeping = player.sleepTimerEnd != nil || player.sleepAtEndOfTrack
        let hasUpNext = !player.upNext.isEmpty
        let canOpenAlbum = song?.albumId != nil || song?.artistId != nil
        let state = "\(player.shuffle)\(player.repeatMode)\(liked)\(player.rate)\(sleeping)\(hasUpNext)\(canOpenAlbum)\(song?.isLocal ?? false)"
        guard state != lastButtonState else { return }
        lastButtonState = state
        let np = CPNowPlayingTemplate.shared
        np.isUpNextButtonEnabled = hasUpNext
        np.isAlbumArtistButtonEnabled = canOpenAlbum

        let shuffle = CPNowPlayingShuffleButton { [weak self] _ in self?.player.toggleShuffle(); self?.player.updateNowPlaying() }
        let like = CPNowPlayingImageButton(image: UIImage(systemName: liked ? "heart.fill" : "heart")!) { [weak self] _ in
            guard let self, let song = self.player.current else { return }
            self.library.toggleLike(song)
            self.player.updateNowPlaying()
        }
        let radio = CPNowPlayingImageButton(image: UIImage(systemName: "dot.radiowaves.left.and.right")!) { [weak self] _ in
            guard let self, let song = self.player.current, !song.isLocal else { return }
            self.player.startRadio(from: song)
        }
        radio.isEnabled = song.map { !$0.isLocal } ?? false
        // Shows the speed itself ("1.25×"); each tap moves to the next one.
        let rate = CPNowPlayingImageButton(image: Self.rateImage(player.rate)) { [weak self] _ in
            guard let self else { return }
            let rates: [Float] = [1, 1.25, 1.5, 2, 0.75]
            self.player.rate = rates[((rates.firstIndex(of: self.player.rate) ?? 0) + 1) % rates.count]
        }
        // The fifth and last slot: sleep timer and repeat, in a sheet. The moon shows a running timer.
        let more = CPNowPlayingImageButton(image: UIImage(systemName: sleeping ? "moon.zzz.fill" : "ellipsis.circle")!) { [weak self] _ in
            self?.presentMoreSheet()
        }
        np.updateNowPlayingButtons([shuffle, like, radio, rate, more])
    }

    private static func rateImage(_ rate: Float) -> UIImage {
        let text = rate.formatted(.number.precision(.fractionLength(0...2))) + "×"
        let size = CPNowPlayingButtonMaximumImageSize
        let side = min(size.width, size.height) > 0 ? min(size.width, size.height) : 40
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            var pointSize = side * 0.5
            var attributes: [NSAttributedString.Key: Any] = [:]
            var measured = CGSize.zero
            repeat {
                attributes = [.font: UIFont.systemFont(ofSize: pointSize, weight: .bold), .foregroundColor: UIColor.black]
                measured = (text as NSString).size(withAttributes: attributes)
                pointSize -= 1
            } while measured.width > side * 0.95 && pointSize > 8
            (text as NSString).draw(at: CGPoint(x: (side - measured.width) / 2, y: (side - measured.height) / 2), withAttributes: attributes)
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    private func presentMoreSheet() {
        let repeatTitle: String = switch player.repeatMode {
        case .off: String(localized: "Repeat: Off")
        case .all: String(localized: "Repeat: All")
        case .one: String(localized: "Repeat: One")
        }
        let sleepTitle: String
        if let end = player.sleepTimerEnd {
            let minutes = max(1, Int((end.timeIntervalSinceNow / 60).rounded(.up)))
            sleepTitle = String(localized: "Sleep timer: \(minutes) min left")
        } else if player.sleepAtEndOfTrack {
            sleepTitle = String(localized: "Sleep timer: end of song")
        } else {
            sleepTitle = String(localized: "Sleep timer")
        }
        let sleep = CPAlertAction(title: sleepTitle, style: .default) { [weak self] _ in
            self?.dismissThen { self?.presentSleepSheet() }
        }
        let repeatAction = CPAlertAction(title: repeatTitle, style: .default) { [weak self] _ in
            self?.player.cycleRepeat()
            self?.dismissThen {}
        }
        let cancel = CPAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self] _ in self?.dismissThen {} }
        var actions = [sleep, repeatAction]
        if player.current != nil {
            actions.insert(CPAlertAction(title: String(localized: "Add to playlist"), style: .default) { [weak self] _ in
                self?.dismissThen { self?.openAddToPlaylist() }
            }, at: 0)
        }
        let sheet = CPActionSheetTemplate(title: player.current?.title, message: nil, actions: actions + [cancel])
        present(sheet)
    }

    private func presentSleepSheet() {
        var actions = [15, 30, 45, 60].map { minutes in
            CPAlertAction(title: String(localized: "\(minutes) minutes"), style: .default) { [weak self] _ in
                self?.player.setSleepTimer(minutes: minutes)
                self?.dismissThen {}
            }
        }
        actions.append(CPAlertAction(title: String(localized: "End of song"), style: .default) { [weak self] _ in
            self?.player.sleepAtEnd()
            self?.dismissThen {}
        })
        if player.sleepTimerEnd != nil || player.sleepAtEndOfTrack {
            actions.append(CPAlertAction(title: String(localized: "Turn off timer"), style: .destructive) { [weak self] _ in
                self?.player.setSleepTimer(minutes: nil)
                self?.dismissThen {}
            })
        }
        actions.append(CPAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self] _ in self?.dismissThen {} })
        let sheet = CPActionSheetTemplate(title: String(localized: "Sleep timer"), message: String(localized: "Pause the music after"), actions: actions)
        present(sheet)
    }

    func dismissThen(_ next: @escaping () -> Void) {
        guard let controller = interfaceController, controller.presentedTemplate != nil else { next(); return }
        controller.dismissTemplate(animated: true) { _, _ in
            Task { @MainActor in next() }
        }
    }

    func showNowPlaying() {
        let np = CPNowPlayingTemplate.shared
        guard let controller = interfaceController, controller.topTemplate !== np else { return }
        // Already in the stack (a page opened from Now Playing's album/artist button): go back to
        // it, since pushing a template that is already on the stack raises an exception.
        if controller.templates.contains(where: { $0 === np }) {
            controller.pop(to: np, animated: true, completion: nil)
        } else {
            push(np)
        }
    }

    // `CPNowPlayingTemplateObserver` is not main-actor annotated and nothing documents the thread these
    // arrive on, so they hop instead of asserting (`MainActor.assumeIsolated` traps off the main thread).
    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in self.openUpNext() }
    }

    nonisolated func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        Task { @MainActor in
            guard let song = player.current else { return }
            if let albumId = song.albumId {
                openCollection(MusicCard(kind: .album, id: albumId, title: song.album ?? song.title, subtitle: song.artist))
            } else if let artistId = song.artistId {
                openArtist(id: artistId, name: song.artist)
            }
        }
    }
}
