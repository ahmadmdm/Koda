import SwiftUI

// MARK: Theme

/// A category's own look: four colours for its mesh (deep → glow) and the glyph it wears.
/// Music Home's cards and the category page's header share it, so the page continues the card.
struct CategoryTheme {
    /// Deep, mid, bright and glow: the mesh runs from the deep corner to the glowing one.
    var colors: [Color]
    var glyph: String

    var deep: Color { colors[0] }
    var bright: Color { colors[2] }

    /// A tint for controls next to the card: the mid colour on light, the brighter one on dark.
    func accent(_ scheme: ColorScheme) -> Color { scheme == .dark ? colors[2] : colors[1] }

    init(_ hex: [UInt32], glyph: String) {
        colors = hex.map { Color(hex: $0) }
        self.glyph = glyph
    }

    static func of(_ category: RegionalCategory) -> CategoryTheme {
        let glyph = category.symbol
        switch category.id {
        case "top": return CategoryTheme([0x1A0F5C, 0x4C2BE0, 0xE2368F, 0xFFB36B], glyph: "chart.bar.fill")
        case "trending": return CategoryTheme([0x5C0A0A, 0xD7301A, 0xFF7A00, 0xFFD25E], glyph: "flame.fill")
        case "new": return CategoryTheme([0x04574A, 0x0FA678, 0x7FD83A, 0xB6F3FF], glyph: "sparkles")
        case "khaleeji": return CategoryTheme([0x5E3509, 0xB97A22, 0xE3B65A, 0xFBE7B8], glyph: "sun.max.fill")
        case "arabic": return CategoryTheme([0x032F35, 0x0B6E68, 0x19A99A, 0x8EF0DD], glyph: "music.note")
        case "egyptian": return CategoryTheme([0x081E55, 0x1B56A6, 0x3F94D1, 0xF1C75A], glyph: "music.note.house.fill")
        case "levant": return CategoryTheme([0x082E22, 0x1B6545, 0x4B9C6C, 0xD3EBB4], glyph: "tree.fill")
        case "iraqi": return CategoryTheme([0x351A0B, 0x7A3E17, 0xB8691F, 0x9DB45A], glyph: "leaf.fill")
        case "shilat": return CategoryTheme([0x0A0E26, 0x2A1C5E, 0xB95A28, 0xF6A85A], glyph: "moon.stars.fill")
        case "tarab": return CategoryTheme([0x330514, 0x761034, 0xB2394A, 0xEDB9A3], glyph: "music.quarternote.3")
        case "anasheed": return CategoryTheme([0x053F31, 0x0A8A64, 0x58D3A3, 0xE3FBEF], glyph: "moon.stars.fill")
        case "arabicHipHop": return CategoryTheme([0x0E1118, 0x2E3442, 0xE23A5E, 0xF8C630], glyph: "mic.fill")
        case "mahraganat": return CategoryTheme([0x2E0654, 0x9A1AA8, 0xF2701E, 0xFDE047], glyph: "speaker.wave.3.fill")
        case "shaabi": return CategoryTheme([0x5F1F0B, 0xD24E0E, 0xF59E0B, 0xFFE08A], glyph: "person.3.fill")
        case "maghrebi": return CategoryTheme([0x16307E, 0x2D5BE0, 0xC2410C, 0xFDBA74], glyph: "map.fill")
        case "rai": return CategoryTheme([0x5E1414, 0xC8282A, 0xF58A3C, 0xFFD3A1], glyph: "sun.horizon.fill")
        case "dabke": return CategoryTheme([0x2F4512, 0x5E9A12, 0xD8352A, 0xF2E8A0], glyph: "figure.socialdance")
        case "yemeni": return CategoryTheme([0x3A1C05, 0x8A3D0E, 0xD27F12, 0xF5D7A0], glyph: "mountain.2.fill")
        case "sudanese": return CategoryTheme([0x1A1513, 0x6E3410, 0x0E92CF, 0xA9E4FA], glyph: "drop.fill")
        case "pop": return CategoryTheme([0x4A0B5C, 0xC026D3, 0xFB6FA6, 0xFFD6E8], glyph: glyph)
        case "hipHop": return CategoryTheme([0x111111, 0x3B3024, 0xD39A2C, 0xFCE3A1], glyph: glyph)
        case "rnb": return CategoryTheme([0x2B0A3D, 0x6B1F7A, 0xC0508A, 0xF7C2D6], glyph: glyph)
        case "dance": return CategoryTheme([0x0A0F3D, 0x2F2DD6, 0x13C6E8, 0xF04CD1], glyph: glyph)
        case "rock": return CategoryTheme([0x141414, 0x3A1010, 0xB3261E, 0xF0B49E], glyph: glyph)
        case "latin": return CategoryTheme([0x5A0E24, 0xE0344B, 0xFF9F1C, 0xFFE38F], glyph: glyph)
        case "kpop", "jpop", "mandopop": return CategoryTheme([0x3B0D5E, 0x8B3FE0, 0xFF7EB6, 0xC9F2FF], glyph: glyph)
        default:
            // Any other genre: a hue from its id, stable from launch to launch.
            let hue = Double(category.id.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) % 360 }) / 360
            let theme = CategoryTheme(colors: [
                Color(hue: hue, saturation: 0.85, brightness: 0.28),
                Color(hue: hue, saturation: 0.8, brightness: 0.6),
                Color(hue: (hue + 0.06).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.85),
                Color(hue: (hue + 0.12).truncatingRemainder(dividingBy: 1), saturation: 0.35, brightness: 1),
            ], glyph: glyph)
            return theme
        }
    }

    private init(colors: [Color], glyph: String) { self.colors = colors; self.glyph = glyph }
}

extension Color {
    fileprivate init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// The category's mesh: deep at the leading bottom, glowing at the trailing top, with a sheen and,
/// in dark mode, a touch of shade so it sits in the dark interface instead of shining out of it.
struct CategoryBackground: View {
    var theme: CategoryTheme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = theme.colors
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], [0.62, 0.42], [1, 0.5],
            [0, 1], [0.5, 1], [1, 1],
        ], colors: [
            c[1], c[2], c[3],
            c[0], c[1], c[2],
            c[0], c[0], c[1],
        ], smoothsColors: true)
        .overlay {
            // A soft top light, as on glass: depth without a border.
            LinearGradient(colors: [.white.opacity(0.22), .white.opacity(0)], startPoint: .top, endPoint: .center)
                .blendMode(.softLight)
        }
        .overlay { if scheme == .dark { Color.black.opacity(0.14) } }
        .environment(\.layoutDirection, .leftToRight) // The mesh keeps its light in the same corner in both directions.
    }
}

// MARK: Press style

/// Cards sink a little under the finger and spring back, with a light tap (Settings › Haptics).
struct CategoryCardButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.cardPressed, configuration.isPressed)
            .scaleEffect(configuration.isPressed ? 0.95 : 1)
            .brightness(configuration.isPressed ? -0.03 : 0)
            .animation(.spring(response: 0.28, dampingFraction: 0.62), value: configuration.isPressed)
            .onChange(of: configuration.isPressed) { _, pressed in
                guard pressed else { return }
                let level = UserDefaults.standard.string(forKey: "haptics") ?? "balanced"
                guard level != "off" else { return }
                UIImpactFeedbackGenerator(style: level == "rich" ? .medium : .soft).impactOccurred(intensity: level == "subtle" ? 0.5 : 0.8)
            }
    }
}

// MARK: Covers

/// A few covers per category from the cached category pages, read off the main thread. Nothing is
/// fetched for a card, except the chart's page once when it was never loaded (the hero shows it).
@MainActor @Observable
final class CategoryCovers {
    static let shared = CategoryCovers()
    private(set) var covers: [String: [URL]] = [:]
    @ObservationIgnored private var loadedFor: String?

    func load(_ categories: [RegionalCategory], region: String, language: String, online: Bool) async {
        let signature = "\(region)|\(language)"
        if loadedFor != signature {
            covers = [:]
            loadedFor = signature
        }
        let read: [String: [URL]] = await Task.detached(priority: .utility) {
            var found: [String: [URL]] = [:]
            for category in categories {
                let key = RegionalCache.key(category, region: region, language: language)
                guard let page = RegionalCache.shared.page(key) else { continue }
                let urls = page.songs.lazy.compactMap(\.artwork).prefix(3)
                if !urls.isEmpty { found[category.id] = Array(urls) }
            }
            return found
        }.value
        guard !Task.isCancelled else { return }
        covers.merge(read) { _, new in new }

        // The chart: Music Home's chart shelf loads it too, so wait for that first.
        guard online, let top = categories.first(where: { $0.source == .topSongs }), covers[top.id] == nil else { return }
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled else { return }
        if let page = try? await RegionalCache.shared.load(top, region: region, language: language), !Task.isCancelled {
            let urls = Array(page.songs.compactMap(\.artwork).prefix(3))
            if !urls.isEmpty { covers[top.id] = urls }
        }
    }
}

/// Covers fanned like cards in a hand, the front one on the trailing side.
private struct CoverFan: View {
    var urls: [URL]
    var size: CGFloat
    var spread: CGFloat

    var body: some View {
        let shown = Array(urls.prefix(3))
        ZStack {
            ForEach(Array(shown.enumerated().reversed()), id: \.offset) { i, url in
                // Index 0 is the front cover; the others lean out behind it.
                let step = CGFloat(i)
                Artwork(url: url, cornerRadius: size * 0.16)
                    .frame(width: size, height: size)
                    .overlay(RoundedRectangle(cornerRadius: size * 0.16, style: .continuous).strokeBorder(.white.opacity(0.25), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                    // Rotations and offsets both follow the layout direction (SwiftUI mirrors them right to
                    // left): the back covers lean out behind the front one on both sides.
                    .rotationEffect(.degrees(4 - Double(step) * 8))
                    .offset(x: -step * spread, y: step * 2)
                    .scaleEffect(1 - step * 0.08)
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: Music Home

/// The region's categories on Music Home: the chart as a wide hero card, then the rest as a
/// two-row shelf of cards. The list follows Settings › Region: a Saudi listener sees the Saudi
/// chart, Khaleeji and Shilat first.
struct RegionalCategoryCards: View {
    var region: String
    @Environment(NetworkStatus.self) private var network
    @State private var covers = CategoryCovers.shared
    @ScaledMetric(relativeTo: .headline) private var tileWidth: CGFloat = 158
    @ScaledMetric(relativeTo: .headline) private var tileHeight: CGFloat = 98
    @ScaledMetric(relativeTo: .title2) private var heroHeight: CGFloat = 156

    var body: some View {
        let categories = RegionalCatalog.categories(for: region)
        let hero = categories.first { $0.source == .topSongs }
        let rest = categories.filter { $0.id != hero?.id }
        VStack(alignment: .leading, spacing: Spacing.s) {
            Text("Categories").font(KodaFont.title3Bold).padding(.horizontal)
                .accessibilityAddTraits(.isHeader)
            if let hero {
                NavigationLink(value: RegionalCategoryRoute(category: hero, region: region)) {
                    CategoryHeroCard(category: hero, covers: covers.covers[hero.id] ?? [])
                        .frame(height: heroHeight)
                }
                .buttonStyle(CategoryCardButtonStyle())
                .padding(.horizontal)
                .accessibilityHint(Text("Opens songs, playlists and albums"))
            }
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHGrid(rows: [GridItem(.fixed(tileHeight), spacing: Spacing.s), GridItem(.fixed(tileHeight))], spacing: Spacing.s) {
                    ForEach(rest) { category in
                        NavigationLink(value: RegionalCategoryRoute(category: category, region: region)) {
                            CategoryTile(category: category, covers: covers.covers[category.id] ?? [])
                                .frame(width: tileWidth, height: tileHeight)
                        }
                        .buttonStyle(CategoryCardButtonStyle())
                        .accessibilityHint(Text("Opens songs, playlists and albums"))
                    }
                }
                .scrollTargetLayout()
            }
            .contentMargins(.horizontal, Spacing.m, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollClipDisabled()
        }
        .task(id: "\(region)|\(InnerTube.shared.language)") {
            await covers.load(categories, region: region, language: InnerTube.shared.language, online: network.isOnline)
        }
    }
}

/// One category card: its title on its own mesh, a glass badge with its glyph, and up to three
/// covers from its songs (the glyph, large and faint, when none is cached yet).
struct CategoryTile: View {
    var category: RegionalCategory
    var covers: [URL]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.cardPressed) private var pressed

    var body: some View {
        let theme = CategoryTheme.of(category)
        let shape = RoundedRectangle(cornerRadius: Radius.large, style: .continuous)
        let art = AppArt.category(category.id)
        ZStack(alignment: .topLeading) {
            CategoryBackground(theme: theme)
            if let art {
                // The picture fills the card; its upper half is kept quiet for the title.
                ArtImage(name: art)
                    .scaleEffect(pressed ? 1.07 : 1)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: pressed)
                CategoryArtScrim(edge: .top, strength: AppArt.brightTop.contains(category.id) ? 1.2 : 1)
            } else {
                // The glyph as a large watermark, leaning out of the trailing corner. Offset and rotation
                // are mirrored right to left by SwiftUI itself: flipping them here as well put the glyph
                // inside the card in Arabic, leaning the wrong way.
                Color.clear.overlay(alignment: .bottomTrailing) {
                    Image(systemName: theme.glyph)
                        .font(.system(size: 70, weight: .bold))
                        .foregroundStyle(.white.opacity(covers.isEmpty ? 0.22 : 0.12))
                        .rotationEffect(.degrees(-14))
                        .offset(x: 14, y: 16)
                }
                .accessibilityHidden(true)
                if !covers.isEmpty {
                    Color.clear.overlay(alignment: .bottomTrailing) {
                        CoverFan(urls: covers, size: 52, spread: 14)
                            .padding(.trailing, 14).padding(.bottom, -8)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(category.title)
                    .font(KodaFont.sans(18, .black, .headline))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .shadow(color: (art == nil ? theme.deep : .black).opacity(0.5), radius: 6, y: 1)
                Spacer(minLength: 0)
                Image(systemName: category.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .adaptiveGlass(in: .circle, mediaOverlay: true, tint: theme.deep.opacity(0.25))
                    .accessibilityHidden(true)
            }
            .padding(Spacing.s)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.14 : 0.22), lineWidth: 0.75))
        .shadow(color: theme.colors[1].opacity(scheme == .dark ? 0.25 : 0.32), radius: 10, y: 6)
        .contentShape(.hoverEffect, shape)
        .hoverEffect(.lift)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(category.title))
        .accessibilityAddTraits(.isButton)
    }
}

/// The chart, as a wide card: the country's chart title on its picture (or a rising-bars motif and its top covers).
struct CategoryHeroCard: View {
    var category: RegionalCategory
    var covers: [URL]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction
    @Environment(\.cardPressed) private var pressed

    var body: some View {
        let theme = CategoryTheme.of(category)
        let shape = RoundedRectangle(cornerRadius: Radius.xLarge, style: .continuous)
        let art = AppArt.category(category.id)
        ZStack(alignment: .leading) {
            CategoryBackground(theme: theme)
            if let art {
                // The picture keeps its quiet side on the right: where an Arabic title starts. In a
                // left-to-right language it is flipped, so the title still starts on the quiet side.
                ArtImage(name: art, mirrored: direction == .leftToRight)
                    .scaleEffect(pressed ? 1.05 : 1)
                    .animation(.spring(response: 0.35, dampingFraction: 0.8), value: pressed)
                CategoryArtScrim(edge: .leading, strength: 1)
            } else {
                ChartBars()
                    .fill(LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    .padding(.horizontal, Spacing.m)
                    .padding(.top, 78)
                    .accessibilityHidden(true)
            }
            HStack(alignment: .center, spacing: Spacing.s) {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Label("Chart", systemImage: "crown.fill")
                        .font(KodaFont.sans(12, .bold, .caption))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .adaptiveGlass(in: .capsule, mediaOverlay: true,
                                        tint: (art == nil ? theme.deep : .black).opacity(art == nil ? 0.3 : 0.2))
                    Text(category.title)
                        .font(KodaFont.display(25, .black, .title2))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .minimumScaleFactor(0.7)
                        .shadow(color: (art == nil ? theme.deep : .black).opacity(0.55), radius: 8, y: 2)
                    Text("Updated every day")
                        .font(KodaFont.sans(13, .medium, .footnote))
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                        .shadow(color: .black.opacity(art == nil ? 0 : 0.4), radius: 4, y: 1)
                }
                .frame(maxWidth: art == nil ? nil : 230, alignment: .leading)
                Spacer(minLength: 0)
                if art != nil {
                    // The art is the motif; the covers would sit on it.
                } else if !covers.isEmpty {
                    CoverFan(urls: covers, size: 84, spread: 22)
                        .padding(.trailing, 40)
                } else {
                    Image(systemName: theme.glyph)
                        .font(.system(size: 64, weight: .bold))
                        .foregroundStyle(.white.opacity(0.85))
                        .padding(.trailing, Spacing.m)
                        .accessibilityHidden(true)
                }
            }
            .padding(Spacing.m)
        }
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.14 : 0.22), lineWidth: 0.75))
        .shadow(color: theme.colors[1].opacity(scheme == .dark ? 0.3 : 0.38), radius: 16, y: 8)
        .contentShape(.hoverEffect, shape)
        .hoverEffect(.lift)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(category.title))
        .accessibilityValue(Text("Updated every day"))
        .accessibilityAddTraits(.isButton)
    }
}

/// The shade under a title on art: from the title's edge into the picture, deeper in dark mode
/// (where the card sits in a dark interface) and on pictures that are light where the title is.
struct CategoryArtScrim: View {
    enum Edge { case top, bottom, leading }
    var edge: Edge
    var strength: Double = 1
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        let base = (scheme == .dark ? 0.62 : 0.5) * strength
        let stops: [Gradient.Stop] = [
            .init(color: .black.opacity(base), location: 0),
            .init(color: .black.opacity(base * 0.55), location: 0.3),
            .init(color: .black.opacity(base * 0.15), location: 0.62),
            .init(color: .black.opacity(0), location: 0.9),
        ]
        // Points in absolute terms (the layer is laid out left to right), so "leading" follows the language.
        let (start, end): (UnitPoint, UnitPoint) = switch edge {
        case .top: (.top, .bottom)
        case .bottom: (.bottom, .top)
        case .leading: direction == .rightToLeft ? (.trailing, .leading) : (.leading, .trailing)
        }
        ZStack {
            LinearGradient(stops: stops, startPoint: start, endPoint: end)
            // A whisper of shade over the whole picture in the dark, so it sits in the interface.
            if scheme == .dark { Color.black.opacity(0.1) }
        }
        .environment(\.layoutDirection, .leftToRight)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Rising rounded bars along the bottom of a card, for the chart.
nonisolated struct ChartBars: Shape {
    var heights: [CGFloat] = [0.22, 0.34, 0.3, 0.48, 0.44, 0.62, 0.58, 0.78, 0.72, 0.95]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let gap: CGFloat = 6
        let width = (rect.width - gap * CGFloat(heights.count - 1)) / CGFloat(heights.count)
        for (i, h) in heights.enumerated() {
            let height = rect.height * h
            let bar = CGRect(x: rect.minX + CGFloat(i) * (width + gap), y: rect.maxY - height, width: width, height: height + 12)
            path.addRoundedRect(in: bar, cornerSize: CGSize(width: width / 2.4, height: width / 2.4), style: .continuous)
        }
        return path
    }
}

// MARK: Category page

/// The category page's header: the card it was opened from, grown to the page's width.
struct CategoryPageHeader: View {
    var category: RegionalCategory
    var songs: [Song]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.layoutDirection) private var direction
    @ScaledMetric(relativeTo: .title) private var height: CGFloat = 190

    var body: some View {
        let theme = CategoryTheme.of(category)
        let shape = RoundedRectangle(cornerRadius: Radius.xLarge, style: .continuous)
        let art = AppArt.category(category.id)
        // On art the picture is the motif: no covers over it.
        let covers = art == nil ? Array(songs.lazy.compactMap(\.artwork).prefix(3)) : []
        ZStack(alignment: .bottomLeading) {
            CategoryBackground(theme: theme)
            if let art {
                ArtImage(name: art, mirrored: category.source == .topSongs && direction == .leftToRight)
                CategoryArtScrim(edge: .bottom, strength: 1.1)
            } else {
                if category.source == .topSongs {
                    ChartBars().fill(.white.opacity(0.12)).padding(.horizontal, Spacing.m).padding(.top, 70)
                        .accessibilityHidden(true)
                }
                Color.clear.overlay(alignment: .topTrailing) {
                    if covers.isEmpty {
                        Image(systemName: theme.glyph)
                            .font(.system(size: 96, weight: .bold))
                            .foregroundStyle(.white.opacity(0.2))
                            .padding(Spacing.l)
                    } else {
                        CoverFan(urls: covers, size: 88, spread: 26).padding(.top, 26).padding(.trailing, 34)
                    }
                }
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: Spacing.xs) {
                // The chart's trend arrow would point down when mirrored; it wears the crown, as on its card.
                Image(systemName: category.source == .topSongs ? "crown.fill" : category.symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .adaptiveGlass(in: .circle, mediaOverlay: true,
                                    tint: (art == nil ? theme.deep : .black).opacity(art == nil ? 0.3 : 0.2))
                    .accessibilityHidden(true)
                Text(category.title)
                    .font(KodaFont.display(30, .black, .title))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .shadow(color: (art == nil ? theme.deep : .black).opacity(0.55), radius: 8, y: 2)
                    .accessibilityAddTraits(.isHeader)
                if !songs.isEmpty {
                    Text("\(songs.count) songs")
                        .font(KodaFont.sans(14, .medium, .subheadline))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }
            // Clear of the covers above the trailing side, so a long title wraps instead of running under them.
            .padding(.trailing, covers.isEmpty ? 0 : 150)
            .padding(Spacing.l)
        }
        .frame(height: height)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.14 : 0.22), lineWidth: 0.75))
        .shadow(color: theme.colors[1].opacity(scheme == .dark ? 0.3 : 0.35), radius: 16, y: 8)
        .accessibilityElement(children: .combine)
    }
}
