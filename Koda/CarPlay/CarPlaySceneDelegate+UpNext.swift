import CarPlay
import UIKit

/// CarPlay's Up Next screen: the next songs as large artwork cards, the song playing, then the
/// rest of the queue a page at a time. A tap plays the song at once and the list stays on screen,
/// so the system's mini player (iOS 27) shows the new song beside it. The list follows the player:
/// the song played drops off, radio songs appear, and it is rebuilt only when what it shows changes.
///
/// Reached from Now Playing's Up Next button and from Home's "Playing now · Up Next" row. Starting
/// playback anywhere else still opens Now Playing, as the CarPlay guidelines ask.
extension CarPlaySceneDelegate {
    static var upNextCardLimit: Int { max(0, min(6, Int(CPMaximumNumberOfGridImages))) }

    /// Opens Up Next, or goes back to it when it is already in the stack.
    func openUpNext() {
        guard let controller = interfaceController else { return }
        if let t = upNextTemplate, controller.templates.contains(where: { $0 === t }) {
            if controller.topTemplate !== t { controller.pop(to: t, animated: true, completion: nil) }
            return
        }
        let t = CPListTemplate(title: String(localized: "Up Next"), sections: [])
        t.emptyViewTitleVariants = [String(localized: "No songs up next — start a radio")]
        upNextTemplate = t
        upNextPage = 0
        lastUpNextState = ""
        refreshUpNext()
        push(t)
    }

    /// Rebuilds Up Next when the song playing, the songs shown or the page changed.
    func refreshUpNext() {
        guard let t = upNextTemplate else { return }
        let upNext = player.upNext
        let current = player.current
        let maxItems = Int(CPListTemplate.maximumItemCount)
        let plan = CarPlayUpNextLayout.plan(hasCurrent: current != nil, upNextCount: upNext.count, page: upNextPage,
                                            maxItems: maxItems, maxSections: Int(CPListTemplate.maximumSectionCount),
                                            cardLimit: Self.upNextCardLimit)
        upNextPage = plan.page
        let state = CarPlayUpNextLayout.signature(currentId: current?.id, playing: player.isPlaying, upNextIds: upNext.map(\.id),
                                                  page: plan.page, visible: (plan.offsets.last ?? -1) + 1)
        guard state != lastUpNextState else { return }
        lastUpNextState = state

        if #available(iOS 26.4, *) { t.listHeader = upNextHeader(upNext) }
        let sections = plan.sections.map { section -> Section in
            let header: String? = switch section.header {
            case .none: nil
            case .nowPlaying: String(localized: "Playing now")
            case .later: String(localized: "Later in the queue")
            }
            let items = section.slots.compactMap { slot -> (any CPListTemplateItem)? in
                switch slot {
                case .cards(let range): upNextCardRow(Array(upNext[range]), from: range.lowerBound)
                case .nowPlaying: current.map(nowPlayingRow)
                case .song(let offset): upNext.indices.contains(offset) ? upNextRow(upNext[offset], at: offset) : nil
                case .previous: pageRow(String(localized: "Previous songs"), symbol: "chevron.up.circle.fill", delta: -1)
                case .more(let remaining): pageRow(String(localized: "More songs (\(remaining))"), symbol: "chevron.down.circle.fill", delta: 1)
                case .empty: emptyRow()
                }
            }
            return Section(header: header, items: items)
        }
        apply(sections, to: t)
    }

    // MARK: Rows

    /// The next songs as large cards; a card plays its song.
    private func upNextCardRow(_ songs: [Song], from start: Int) -> CPListImageRowItem {
        let tint = Self.accent
        let elements = songs.map { song in
            CPListImageRowItemCardElement(image: CarPlayArtwork.cached(song.artwork) ?? songTile(song), showsImageFullHeight: true,
                                          title: song.title, subtitle: song.artist, tintColor: tint)
        }
        let row = CPListImageRowItem(text: String(localized: "Coming up"), cardElements: elements, allowsMultipleLines: false)
        let ids = songs.map(\.id)
        row.listImageRowHandler = { [weak self] _, index, completion in
            if ids.indices.contains(index) { self?.playFromUpNext(ids[index], at: start + index) }
            completion()
        }
        // The row's title plays the next song.
        row.handler = { [weak self] _, completion in
            if let first = ids.first { self?.playFromUpNext(first, at: start) }
            completion()
        }
        loadImages(songs.map(\.artwork), into: row)
        return row
    }

    /// The song playing; a tap resumes it if paused and opens Now Playing.
    private func nowPlayingRow(_ song: Song) -> CPListItem {
        let item = CPListItem(text: song.title, detailText: Self.detail(song),
                              image: CarPlayArtwork.cached(song.artwork) ?? songTile(song),
                              accessoryImage: nil, accessoryType: .disclosureIndicator)
        item.isPlaying = player.isPlaying
        item.playingIndicatorLocation = .trailing
        item.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            if !self.player.isPlaying { self.player.play() }
            self.showNowPlaying()
            completion()
        }
        loadImage(song.artwork, into: item)
        return item
    }

    private func upNextRow(_ song: Song, at offset: Int) -> CPListItem {
        let item = CPListItem(text: song.title, detailText: Self.detail(song),
                              image: CarPlayArtwork.cached(song.artwork) ?? songTile(song))
        item.playingIndicatorLocation = .trailing
        let id = song.id
        item.handler = { [weak self] _, completion in self?.playFromUpNext(id, at: offset); completion() }
        loadImage(song.artwork, into: item)
        return item
    }

    private func pageRow(_ title: String, symbol: String, delta: Int) -> CPListItem {
        let item = CPListItem(text: title, detailText: nil, image: CarPlayArtwork.symbol(symbol, tint: Self.accent))
        item.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            self.upNextPage = max(0, self.upNextPage + delta)
            self.refreshUpNext()
            completion()
        }
        return item
    }

    /// Nothing follows the song playing: a tap adds its radio (or, with nothing to seed it from,
    /// starts a radio from the last song heard).
    private func emptyRow() -> CPListItem {
        let item = CPListItem(text: String(localized: "No songs up next — start a radio"), detailText: nil,
                              image: CarPlayArtwork.symbol("dot.radiowaves.left.and.right", tint: Self.accent))
        item.handler = { [weak self] _, completion in self?.radioFromUpNext(completion: completion) ?? completion() }
        return item
    }

    @available(iOS 26.4, *)
    private func upNextHeader(_ upNext: [Song]) -> CPListTemplateDetailsHeader {
        let shuffle = CPButton(image: UIImage(systemName: "shuffle")!) { [weak self] _ in
            self?.player.toggleShuffle()
            self?.player.updateNowPlaying()
        }
        shuffle.title = String(localized: "Shuffle")
        let radio = CPButton(image: UIImage(systemName: "dot.radiowaves.left.and.right")!) { [weak self] _ in
            self?.radioFromUpNext {}
        }
        radio.title = String(localized: "Radio")
        radio.isEnabled = player.current.map { !$0.isLocal } ?? false
        shuffle.isEnabled = upNext.count > 1
        let buttons = Array([shuffle, radio].prefix(max(0, CPListTemplateDetailsHeader.maximumActionButtonCount)))
        let header = CPListTemplateDetailsHeader(thumbnail: CPThumbnailImage(image: upNextTile()), title: String(localized: "Up Next"),
                                                 subtitle: CarPlayUpNextLayout.summary(upNext), actionButtons: buttons)
        header.wantsAdaptiveBackgroundStyle = true
        return header
    }

    // MARK: Actions

    /// Plays a song of the queue at once, staying on the list. The queue may have moved on since
    /// the row was built, so the song is found again by its id (at the row's own place when it is still there).
    func playFromUpNext(_ id: String, at hint: Int? = nil) {
        guard let offset = CarPlayUpNextLayout.offset(of: id, hint: hint, in: player.upNext.map(\.id)) else { return }
        upNextPage = 0
        player.jump(toUpNext: offset)
    }

    private func radioFromUpNext(completion: @escaping () -> Void) {
        if let song = player.current, !song.isLocal {
            Task {
                let added = await player.continueWithRadio()
                completion()
                if !added, player.upNext.isEmpty {
                    alert(String(localized: "Can't reach YouTube Music"), message: "")
                }
            }
        } else if let seed = library.recentSongs.first(where: { !$0.isLocal }) ?? library.data.likedSongs.first?.song {
            player.startRadio(from: seed)
            completion()
        } else {
            completion()
        }
    }

    // MARK: Home

    /// Home's way in while a song is loaded: the song playing and what follows, one tap away.
    func upNextHomeItem(_ song: Song) -> CPListItem {
        let next = player.upNext.first
        let detail = next.map { String(localized: "Next: \($0.title)") } ?? "\(song.title) · \(song.artist)"
        let item = CPListItem(text: String(localized: "Playing now · Up Next"), detailText: detail,
                              image: CarPlayArtwork.cached(song.artwork) ?? songTile(song),
                              accessoryImage: nil, accessoryType: .disclosureIndicator)
        item.isPlaying = player.isPlaying
        item.playingIndicatorLocation = .trailing
        item.handler = { [weak self] _, completion in self?.openUpNext(); completion() }
        loadImage(song.artwork, into: item)
        return item
    }

    // MARK: Artwork

    static var accent: UIColor { UIColor(named: "AccentColor") ?? .systemPurple }

    /// Drawn cover for a song whose artwork isn't here (yet, or offline): one of a few colours, so
    /// neighbouring cards differ, each drawn once.
    func songTile(_ song: Song) -> UIImage {
        let bucket = CarPlayUpNextLayout.hueBucket(for: song.id)
        let name = "upnext|\(bucket)"
        if let tile = tiles[name] { return tile }
        let tile = CarPlayArtwork.tile(symbol: "music.note", colors: CarPlayArtwork.shades(CarPlayUpNextLayout.color(bucket: bucket)))
        tiles[name] = tile
        return tile
    }

    private func upNextTile() -> UIImage {
        if let tile = tiles["upnext|header"] { return tile }
        let tile = CarPlayArtwork.tile(symbol: "text.line.first.and.arrowtriangle.forward", colors: CarPlayArtwork.shades(Self.accent))
        tiles["upnext|header"] = tile
        return tile
    }

    static func detail(_ song: Song) -> String {
        guard let seconds = song.duration, seconds > 0 else { return song.artist }
        return "\(song.artist) · \(seconds.formattedDuration)"
    }
}

nonisolated extension CarPlayUpNextLayout {
    static let bucketCount = 8

    /// A stable colour slot for a song (Swift's `hashValue` changes every launch).
    static func hueBucket(for id: String) -> Int {
        id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff } % bucketCount
    }

    static func color(bucket: Int) -> UIColor {
        UIColor(hue: CGFloat(bucket) / CGFloat(bucketCount), saturation: 0.62, brightness: 0.82, alpha: 1)
    }

    /// "12 songs · 47:10": how much is queued (the time only counts songs with a known length).
    static func summary(_ songs: [Song]) -> String? {
        guard !songs.isEmpty else { return nil }
        let count = String(localized: "\(songs.count) songs")
        let seconds = songs.reduce(0) { $0 + max(0, $1.duration ?? 0) }
        return seconds > 0 ? "\(count) · \(seconds.formattedDuration)" : count
    }
}
