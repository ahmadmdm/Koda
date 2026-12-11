import CarPlay
import UIKit

/// The Playlists tab, Home's "Your playlists" row, a playlist's songs (page by page for long
/// YouTube Music playlists) and "Add to playlist" from Now Playing.
extension CarPlaySceneDelegate {
    // MARK: Playlists tab

    func playlistInputs() -> CarPlayPlaylistInputs {
        let data = library.data
        return CarPlayPlaylistInputs(liked: data.likedSongs.map(\.song), downloads: data.downloads.map(\.song),
                                     local: data.playlists, saved: data.savedCollections,
                                     account: accountPlaylists.playlists, accountState: accountPlaylists.state,
                                     accountName: AccountModel.shared.active?.name)
    }

    /// Rebuilds the tab when a playlist, the liked songs, the downloads or the account's list changed.
    func refreshPlaylists() {
        let sections = CarPlayPlaylistCatalog.sections(playlistInputs())
        guard sections.hashValue != lastPlaylistsState else { return }
        lastPlaylistsState = sections.hashValue
        apply(sections.map { section in
            Section(header: section.header, items: section.rows.map(playlistRowItem))
        }, to: playlistsTab)
    }

    private func playlistRowItem(_ row: CarPlayPlaylistRow) -> CPListItem {
        switch row {
        case .playlist(let entry):
            return playlistItem(entry)
        case .loading:
            return loadingItem()
        case .signedOut:
            let item = CPListItem(text: String(localized: "Sign in to see your YouTube Music playlists"),
                                  detailText: String(localized: "Sign in from Settings in Koda on your iPhone."),
                                  image: CarPlayArtwork.symbol("person.crop.circle", tint: .systemGray))
            item.isEnabled = false
            return item
        case .offline:
            let item = CPListItem(text: String(localized: "No connection"),
                                  detailText: String(localized: "Your playlists and downloads still play."),
                                  image: CarPlayArtwork.symbol("wifi.slash", tint: .systemOrange))
            item.handler = { [weak self] _, completion in self?.accountPlaylists.refresh(force: true); completion() }
            return item
        case .failed:
            let item = CPListItem(text: String(localized: "Couldn't load your YouTube Music playlists"),
                                  detailText: String(localized: "Tap to try again"),
                                  image: CarPlayArtwork.symbol("exclamationmark.arrow.circlepath", tint: .systemOrange))
            item.handler = { [weak self] _, completion in self?.accountPlaylists.refresh(force: true); completion() }
            return item
        }
    }

    func playlistItem(_ entry: CarPlayPlaylistEntry) -> CPListItem {
        let item = CPListItem(text: entry.title, detailText: entry.detail, image: cover(entry))
        item.accessoryType = .disclosureIndicator
        item.playingIndicatorLocation = .trailing
        item.isPlaying = isPlaying(source: entry.source.key)
        item.handler = { [weak self] _, completion in self?.openPlaylist(entry); completion() }
        playlistMarks.setObject(entry.source.key as NSString, forKey: item)
        loadImage(entry.artwork, into: item)
        return item
    }

    /// The playlist's artwork when it is in memory, otherwise a drawn tile (the artwork follows).
    func cover(_ entry: CarPlayPlaylistEntry) -> UIImage {
        if let image = CarPlayArtwork.cached(entry.artwork) { return image }
        let name = "\(entry.symbol)|\(entry.hue)"
        if let tile = tiles[name] { return tile }
        let color = UIColor(hue: entry.hue, saturation: 0.7, brightness: 0.85, alpha: 1)
        let tile = CarPlayArtwork.tile(symbol: entry.symbol, colors: CarPlayArtwork.shades(color))
        tiles[name] = tile
        return tile
    }

    // MARK: Home

    var recentPlaylistKeys: [String] {
        get { UserDefaults.standard.stringArray(forKey: "carplay.recentPlaylists") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "carplay.recentPlaylists") }
    }

    /// The playlists on Home: those played in the car lately first.
    func homePlaylists() -> [CarPlayPlaylistEntry] {
        let entries = CarPlayPlaylistCatalog.sections(playlistInputs()).flatMap(\.rows).compactMap { row -> CarPlayPlaylistEntry? in
            if case .playlist(let entry) = row { entry } else { nil }
        }
        return CarPlayPlaylistCatalog.homeShelf(entries, recentKeys: recentPlaylistKeys, limit: Int(CPMaximumNumberOfGridImages))
    }

    func playlistShelfRow(_ entries: [CarPlayPlaylistEntry]) -> CPListImageRowItem {
        let elements = entries.map {
            CPListImageRowItemImageGridElement(image: cover($0), imageShape: .roundedRectangle, title: $0.title, accessorySymbolName: nil)
        }
        let row = CPListImageRowItem(text: String(localized: "Your playlists"), imageGridElements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            if entries.indices.contains(index) { self?.openPlaylist(entries[index]) }
            completion()
        }
        // The row's title opens the Playlists tab.
        row.handler = { [weak self] _, completion in
            if let self { self.tabBar?.select(self.playlistsTab) }
            completion()
        }
        loadImages(entries.map(\.artwork), into: row)
        return row
    }

    // MARK: Opening a playlist

    func openPlaylist(_ entry: CarPlayPlaylistEntry) {
        let key = entry.source.key
        switch entry.source {
        case .liked:
            openSongs(entry.title, source: key) { LibraryStore.shared.data.likedSongs.map(\.song) }
        case .downloads:
            openSongs(entry.title, source: key, emptyTitle: String(localized: "No downloads"),
                      emptySubtitle: String(localized: "Download songs on your iPhone to play them without a signal.")) {
                LibraryStore.shared.data.downloads.map(\.song)
            }
        case .local(let id):
            openSongs(entry.title, source: key) { LibraryStore.shared.playlist(id)?.songs ?? [] }
        case .account(let id), .saved(let id):
            openRemotePlaylist(id: id, entry: entry)
        }
    }

    /// Songs already on the phone: shown at once, and kept up to date while the page is open.
    func openSongs(_ title: String, source: String, emptyTitle: String? = nil, emptySubtitle: String? = nil,
                   songs: @escaping () -> [Song]) {
        let t = CPListTemplate(title: title, sections: [])
        t.emptyViewTitleVariants = [emptyTitle ?? String(localized: "Nothing here yet")]
        if let emptySubtitle { t.emptyViewSubtitleVariants = [emptySubtitle] }
        let render = { [weak self, weak t] in
            guard let self, let t else { return }
            self.apply(self.songPageSections(SongPage(songs: songs()), title: title, in: t, source: source), to: t)
        }
        render()
        livePages.append(LivePage(template: t, signature: {
            let list = songs()
            var hasher = Hasher()
            for song in list { hasher.combine(song.id) }
            return "\(list.count)|\(hasher.finalize())"
        }, rebuild: render))
        push(t)
    }

    /// A YouTube Music playlist: the last copy shows at once, the first page replaces it, then the
    /// next pages load on their own up to `CarPlaySongPager.automaticLimit` songs; past that a
    /// "More songs" row at the end loads the next page, up to the car's item limit.
    func openRemotePlaylist(id: String, entry: CarPlayPlaylistEntry) {
        let t = CPListTemplate(title: entry.title, sections: [])
        t.emptyViewTitleVariants = [String(localized: "Nothing here yet")]
        // Play and Shuffle (on older systems), and the "More songs" row.
        let pager = PagerBox(CarPlaySongPager(cap: CarPlaySongPager.cap(maximumItemCount: Int(CPListTemplate.maximumItemCount), reservedRows: 3)))
        if let cached = accountPlaylists.page(id) {
            pager.page = cached
            pager.pager.reset(cached.songs, next: cached.continuation)
            renderRemote(pager, entry: entry, in: t)
        } else {
            apply([Section(items: [loadingItem()])], to: t)
        }
        push(t)
        loadFirstPage(id: id, pager: pager, entry: entry, in: t)
    }

    final class PagerBox {
        var pager: CarPlaySongPager
        var page: CollectionPage?
        init(_ pager: CarPlaySongPager) { self.pager = pager }
    }

    private func loadFirstPage(id: String, pager: PagerBox, entry: CarPlayPlaylistEntry, in template: CPListTemplate) {
        Task { [weak self, weak template] in
            let page = try? await MusicAPI.collection(id)
            guard let self, let template else { return }
            if let page {
                self.accountPlaylists.store(page, for: id)
                pager.page = page
                pager.pager.reset(page.songs, next: page.continuation)
                self.renderRemote(pager, entry: entry, in: template)
                self.loadMore(pager, entry: entry, in: template, automatic: true)
            } else if pager.pager.songs.isEmpty {
                self.apply([Section(items: self.offlineItems { [weak self, weak template] in
                    guard let self, let template else { return }
                    self.apply([Section(items: [self.loadingItem()])], to: template)
                    self.loadFirstPage(id: id, pager: pager, entry: entry, in: template)
                })], to: template)
            }
        }
    }

    private func loadMore(_ box: PagerBox, entry: CarPlayPlaylistEntry, in template: CPListTemplate, automatic: Bool,
                          completion: (() -> Void)? = nil) {
        guard let token = box.pager.continuation, !box.pager.isLoading,
              automatic ? box.pager.shouldLoadAutomatically : box.pager.canLoadMore else { completion?(); return }
        box.pager.isLoading = true
        if !automatic { renderRemote(box, entry: entry, in: template) }
        Task { [weak self, weak template] in
            let result = try? await MusicAPI.collectionPage(continuation: token)
            if let result {
                box.pager.append(result.0, next: result.1)
            } else {
                box.pager.isLoading = false
                box.pager.failed = true
            }
            completion?()
            // The page was closed: stop loading.
            guard let self, let template else { return }
            self.renderRemote(box, entry: entry, in: template)
            self.loadMore(box, entry: entry, in: template, automatic: true)
        }
    }

    private func renderRemote(_ box: PagerBox, entry: CarPlayPlaylistEntry, in template: CPListTemplate) {
        let page = box.page
        let subtitle = [page?.secondSubtitle, page?.subtitle].compactMap { $0 }.first { !$0.isEmpty }
        let artwork = page?.thumbnail.flatMap { URL(string: $0.upscaledThumbnail()) } ?? entry.artwork
        var footer: [CPListItem] = []
        if box.pager.canLoadMore {
            if box.pager.isLoading {
                footer = [loadingItem()]
            } else {
                let more = CPListItem(text: String(localized: "More songs"),
                                      detailText: box.pager.failed ? String(localized: "Tap to try again") : nil,
                                      image: CarPlayArtwork.symbol("ellipsis.circle"))
                more.handler = { [weak self, weak template] _, completion in
                    guard let self, let template else { completion(); return }
                    box.pager.failed = false
                    // The row shows its spinner until the page is in.
                    self.loadMore(box, entry: entry, in: template, automatic: false, completion: completion)
                }
                footer = [more]
            }
        }
        let songPage = SongPage(songs: box.pager.songs, subtitle: subtitle, artwork: artwork)
        apply(songPageSections(songPage, title: page?.title ?? entry.title, in: template, source: entry.source.key, footer: footer),
              to: template)
    }

    // MARK: Add to playlist

    /// From Now Playing: the playlists made in Koda; a tap adds the song and goes back.
    func openAddToPlaylist() {
        guard let song = player.current else { return }
        let playlists = library.data.playlists
        guard !playlists.isEmpty else {
            alert(String(localized: "No playlists yet"), message: String(localized: "Create a playlist in Koda on your iPhone first."))
            return
        }
        let items = playlists.prefix(Int(CPListTemplate.maximumItemCount)).map { p -> CPListItem in
            let contains = p.songs.contains { $0.id == song.id }
            let entry = CarPlayPlaylistCatalog.localEntry(p)
            let item = CPListItem(text: p.name, detailText: contains ? String(localized: "Already in this playlist") : entry.detail,
                                  image: cover(entry), accessoryImage: contains ? UIImage(systemName: "checkmark") : nil,
                                  accessoryType: .none)
            item.handler = { [weak self] _, completion in
                if !contains { self?.library.add([song], to: p.id) }
                self?.interfaceController?.popTemplate(animated: true, completion: nil)
                completion()
            }
            loadImage(entry.artwork, into: item)
            return item
        }
        let t = CPListTemplate(title: String(localized: "Add to playlist"), sections: [])
        apply([Section(header: song.title, items: Array(items))], to: t)
        push(t)
    }
}
