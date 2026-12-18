import SwiftUI

/// Position in the selected list before local visibility filters. Local picks are labelled separately.
/// The weekly search is a backup and has no official rank.
nonisolated struct TrendingItem: Identifiable, Sendable {
    let video: Video
    let rank: Int?
    var id: String { video.id }

    static func items(in shelf: VideoShelf, hideShorts: Bool, hidden: (Video) -> Bool) -> [TrendingItem] {
        let ranked = shelf.id != VideoAPI.HomePage.weeklyID
        var seen = Set<String>()
        return shelf.videos.enumerated().compactMap { index, video in
            guard !hidden(video), !(hideShorts && video.isShort), seen.insert(video.id).inserted else { return nil }
            return TrendingItem(video: video, rank: ranked ? index + 1 : nil)
        }
    }
}

enum TrendingStyle {
    static let accent = Color(UIColor { @Sendable traits in
        ClassicPalette.rgb(traits.userInterfaceStyle == .dark ? 0xF0B278 : 0x8C481B)
    })
    static let bronze = LinearGradient(colors: [Color(red: 1, green: 0.83, blue: 0.64),
                                                Color(red: 0.86, green: 0.54, blue: 0.26)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)

    struct Background: View {
        @Environment(\.colorScheme) private var scheme

        var body: some View {
            ZStack {
                Color(uiColor: .systemBackground)
                LinearGradient(colors: [Color.brown.opacity(scheme == .dark ? 0.19 : 0.09), .clear,
                                        .clear, Color.brown.opacity(0.07)], startPoint: .top, endPoint: .bottom)
            }
            .ignoresSafeArea()
        }
    }
}

/// Compact resume strip for the leaderboard. One hit target also covers the title and thumbnail.
struct TrendingResume: View {
    let entry: VideoEntry
    @Environment(VideoPlayerModel.self) private var player
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Button { player.open(entry.video) } label: {
            HStack(spacing: 11) {
                if !typeSize.isAccessibilitySize {
                    Artwork(url: entry.video.thumbnailURL, cornerRadius: 10, placeholderIcon: "play.rectangle")
                        .frame(width: 88, height: 62)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Label("Continue watching", systemImage: "play.fill")
                        .font(KodaFont.sans(12, .medium, .caption)).foregroundStyle(TrendingStyle.accent)
                    Text(entry.video.title).font(KodaFont.sans(15, .bold, .subheadline))
                        .lineLimit(typeSize.isAccessibilitySize ? 3 : 1).multilineTextAlignment(.leading)
                    if let fraction = WatchProgress.fraction(of: entry), fraction.isFinite {
                        ProgressView(value: fraction)
                            .tint(TrendingStyle.accent).padding(.top, 3)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ViewThatFits(in: .horizontal) {
                    Label("Resume", systemImage: "play.fill").fixedSize()
                    Image(systemName: "play.fill")
                }
                .font(KodaFont.sans(13, .bold, .footnote)).foregroundStyle(.black)
                .padding(.horizontal, 11).frame(minHeight: 34)
                .background(TrendingStyle.bronze, in: Capsule())
                .accessibilityHidden(true)
            }
            .padding(9)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: Radius.large))
            .overlay(RoundedRectangle(cornerRadius: Radius.large).strokeBorder(.primary.opacity(0.1)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .padding(.horizontal, 12)
    }
}

struct TrendingShowcase: View {
    let shelf: VideoShelf
    @Environment(LibraryStore.self) private var library
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(HideShorts.key) private var hideShorts = false

    private var title: LocalizedStringKey {
        switch shelf.id {
        case VideoAPI.HomePage.weeklyID: "Popular videos this week"
        case VideoAPI.HomePage.localID: "Popular in \(VideoMarket.current.name)"
        default: "Trending today"
        }
    }

    var body: some View {
        let items = TrendingItem.items(in: shelf, hideShorts: hideShorts, hidden: library.isHidden)
        let queue = items.map(\.video)
        if let head = items.first {
            VStack(alignment: .leading, spacing: 14) {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
                layout {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(KodaFont.sans(24, .bold, .title)).accessibilityAddTraits(.isHeader)
                        if shelf.id == VideoAPI.HomePage.localID {
                            Text("Weekly picks by topic and views").font(KodaFont.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if items.count > 3 {
                        NavigationLink {
                            TrendingList(shelf: shelf).navigationTitle(title)
                        } label: {
                            HStack(spacing: 5) {
                                Text("Show all")
                                Image(systemName: "chevron.forward").font(.caption.bold())
                            }
                            .font(KodaFont.sans(15, .medium, .subheadline))
                            .foregroundStyle(TrendingStyle.accent).frame(minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 3)

                VideoCard(video: head.video, queue: queue, spotlight: .init(rank: head.rank, featured: true))
                if items.count > 1 {
                    let grid = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                                                           : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
                    grid {
                        ForEach(items.dropFirst().prefix(2)) { item in
                            VideoCard(video: item.video, queue: queue, spotlight: .init(rank: item.rank, featured: false))
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct TrendingList: View {
    let shelf: VideoShelf
    @Environment(LibraryStore.self) private var library
    @AppStorage(HideShorts.key) private var hideShorts = false
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let items = TrendingItem.items(in: shelf, hideShorts: hideShorts, hidden: library.isHidden)
        let queue = items.map(\.video)
        ScrollView {
            let layout = typeSize.isAccessibilitySize ? GridItem.Size.flexible() : .adaptive(minimum: 260)
            LazyVGrid(columns: [GridItem(layout, spacing: 16, alignment: .top)], spacing: 20) {
                ForEach(items) { item in
                    VideoCard(video: item.video, queue: queue, spotlight: .init(rank: item.rank, featured: false))
                }
            }
            .padding()
        }
        .background { TrendingStyle.Background() }
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Rendered inside VideoCard so tapping, downloading, queuing and long pressing work identically.
struct TrendingCover: View {
    struct Placement {
        let rank: Int?
        let featured: Bool
    }

    let video: Video
    let placement: Placement
    let downloaded: Bool
    let progress: Double?
    @Environment(\.dynamicTypeSize) private var typeSize

    @State private var sharpCover: URL?

    // Only the lead image warrants a higher-resolution request. Keep the original
    // until YouTube supplies a usable image, including when browsing offline.
    private var largeCover: URL? {
        guard placement.featured, video.thumbnailURL?.host == "i.ytimg.com", !video.isLive else { return nil }
        return video.asSong.largeArtwork
    }

    private var overlayTitle: Bool { placement.featured && typeSize <= .xLarge }
    private var metadata: String { video.metaLine.isEmpty ? video.channel : video.metaLine }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: placement.featured ? 23 : 16, style: .continuous)
        VStack(alignment: .leading, spacing: 7) {
            let large = largeCover
            let cover = large.flatMap { $0 == sharpCover ? $0 : nil } ?? video.thumbnailURL
            Artwork(url: cover, cornerRadius: 0, placeholderIcon: "play.rectangle")
                .task(id: large) {
                    guard let large, let image = await ArtworkLoader.shared.fullImage(large),
                          image.size.width >= 640, !Task.isCancelled else { return }
                    sharpCover = large
                }
                .aspectRatio(placement.featured ? 1.67 : 1.55, contentMode: .fit)
                .overlay {
                    if overlayTitle {
                        LinearGradient(stops: [.init(color: .clear, location: 0.23),
                                               .init(color: .black.opacity(0.64), location: 0.58),
                                               .init(color: .black.opacity(0.96), location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                }
                .overlay(alignment: .top) { badges }
                .overlay(alignment: .bottom) {
                    if overlayTitle {
                        HStack(alignment: .bottom, spacing: 10) {
                            details
                            Image(systemName: "play.fill").font(.body.bold())
                                .frame(width: 44, height: 44)
                                .background(.white.opacity(0.19), in: Circle())
                                .overlay(Circle().strokeBorder(.white.opacity(0.45)))
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(.white)
                        .padding(15)
                    }
                }
                .overlay(alignment: .bottom) {
                    if let progress, progress.isFinite {
                        GeometryReader { geometry in
                            Rectangle().fill(TrendingStyle.bronze).frame(width: geometry.size.width * progress)
                        }
                        .frame(height: 3)
                    }
                }
                .clipShape(shape)
                .overlay(shape.strokeBorder(.white.opacity(0.13)))
            if !overlayTitle { details }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(video.title).font(overlayTitle ? KodaFont.sans(23, .bold, .title2) : KodaFont.sans(16, .bold, .headline))
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
            if !metadata.isEmpty {
                Text(metadata).font(overlayTitle ? KodaFont.subheadline : KodaFont.caption)
                    .foregroundStyle(overlayTitle ? Color.white.opacity(0.87) : Color.secondary)
                    .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
            }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var badges: some View {
        HStack(alignment: .top, spacing: 4) {
            if let rank = placement.rank {
                Text(verbatim: String(rank))
                    .font(.system(size: placement.featured ? 19 : 15, weight: .bold, design: .rounded))
                    .frame(minWidth: placement.featured ? 32 : 26, minHeight: placement.featured ? 32 : 26)
                    .background(.black.opacity(0.70), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityLabel(Text("Rank \(rank)"))
            }
            if downloaded {
                Image(systemName: "arrow.down.circle.fill").padding(5)
                    .background(.black.opacity(0.7), in: Circle()).accessibilityLabel("Downloaded")
            }
            Spacer(minLength: 0)
            if video.isLive {
                Text("LIVE").padding(.horizontal, 6).padding(.vertical, 4)
                    .background(.red, in: RoundedRectangle(cornerRadius: 6))
            } else if let duration = video.durationText {
                Text(LocaleDigits.localize(duration)).padding(.horizontal, 6).padding(.vertical, 4)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .font(KodaFont.sans(12, .bold, .caption).monospacedDigit())
        .foregroundStyle(.white)
        .padding(placement.featured ? 12 : 8)
    }
}
