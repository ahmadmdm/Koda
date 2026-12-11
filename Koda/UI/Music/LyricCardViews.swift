import Photos
import SwiftUI
import UIKit

// Lyric cards (Koda for Android's `ui/lyricsshare/`): pick up to six lines of the playing song, then
// make them into an image card — Album, Glow, Poster or Shape; Square or Story; six colourways taken
// from the cover — to share, save to Photos or copy.

// MARK: - Model

/// What a share request carries: the song and its non-blank lines, taken when it opened, so the song
/// ending underneath does not swap the lyrics out.
nonisolated struct LyricsShareRequest: Identifiable, Sendable {
    let id = UUID()
    var song: Song
    var lines: [String]
    /// The line to start with picked, if any (an index into `lines`).
    var initialLine: Int?

    /// Builds a request from the lyrics as shown: blank lines (and "♪" gaps) are left out, `tapped`
    /// (an index into `rawLines`) is carried over to the kept lines, and ad-libs written hard against
    /// the words ("(Yes)I") get their space back.
    static func make(song: Song, rawLines: [String], tapped: Int? = nil) -> LyricsShareRequest {
        var lines: [String] = []
        var initial: Int?
        for (index, raw) in rawLines.enumerated() {
            let line = spaced(raw.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !line.isEmpty, line != "♪" else { continue }
            if index == tapped { initial = lines.count }
            lines.append(line)
        }
        return LyricsShareRequest(song: song, lines: lines, initialLine: initial)
    }

    /// "(Yes)I" → "(Yes) I", "I(yeah)" → "I (yeah)".
    static func spaced(_ line: String) -> String {
        line.replacing(/\)(?=[\p{L}\p{N}])/, with: ") ")
            .replacing(/([\p{L}\p{N}])\(/) { "\($0.1) (" }
    }
}

/// The lines picked for a card: at most `limit`, shown in the song's order whatever order they were
/// tapped in.
nonisolated struct LyricSelection: Equatable, Sendable {
    /// The most lines a card holds; past it the words get too small to read in a story.
    static let limit = 6

    enum Change: Equatable { case added, removed, refused }

    private(set) var picked: [Int] = []

    init(initial: Int? = nil) {
        if let initial { picked = [initial] }
    }

    var count: Int { picked.count }
    var isEmpty: Bool { picked.isEmpty }
    func contains(_ index: Int) -> Bool { picked.contains(index) }

    /// Picks or un-picks a line. A seventh is refused.
    @discardableResult
    mutating func toggle(_ index: Int) -> Change {
        if let i = picked.firstIndex(of: index) {
            picked.remove(at: i)
            return .removed
        }
        guard picked.count < Self.limit else { return .refused }
        picked.append(index)
        return .added
    }

    mutating func clear() { picked = [] }

    /// The picked lines in the song's order.
    func lines(from all: [String]) -> [String] {
        picked.sorted().compactMap { all.indices.contains($0) ? all[$0] : nil }
    }

    /// Whether a picked line has a picked neighbour above / below, so a run reads as one quote.
    func joinsPrevious(_ index: Int) -> Bool { contains(index) && contains(index - 1) }
    func joinsNext(_ index: Int) -> Bool { contains(index) && contains(index + 1) }
}

enum LyricCardStyle: String, CaseIterable, Identifiable, Sendable {
    case album, glow, poster, shape
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .album: "Album"
        case .glow: "Glow"
        case .poster: "Poster"
        case .shape: "Shape"
        }
    }
}

enum LyricCardAspect: String, CaseIterable, Identifiable, Sendable {
    case square, story
    var id: String { rawValue }
    var title: LocalizedStringKey { self == .square ? "Square" : "Story" }
    /// Designed on a 360-point-wide grid and rendered at 3×, so the image is 1080 wide.
    var size: CGSize { CGSize(width: 360, height: self == .square ? 360 : 640) }
}

/// One colourway: the page, its far corner, the words, and an accent for the decoration.
struct LyricCardPalette: Equatable {
    var container: Color
    var containerEnd: Color
    var content: Color
    var accent: Color

    /// Deep, vivid, soft, the third tone, night and paper, all from the cover's colour.
    static func palettes(seed: UIColor) -> [LyricCardPalette] {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        seed.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        // A grey cover gives grey cards rather than an invented hue.
        let sat = s < 0.08 ? 0.0 : (s < 0.25 ? 0.6 : 1.0)
        func c(_ hue: CGFloat, _ saturation: CGFloat, _ brightness: CGFloat) -> Color {
            Color(hue: Double((hue + 1).truncatingRemainder(dividingBy: 1)), saturation: Double(saturation * sat),
                  brightness: Double(brightness))
        }
        let third = h + 0.36
        return [
            LyricCardPalette(container: c(h, 0.6, 0.32), containerEnd: c(h, 0.5, 0.1), content: c(h, 0.1, 0.98), accent: c(h, 0.55, 0.88)),
            LyricCardPalette(container: c(h, 0.78, 0.72), containerEnd: c(h + 0.07, 0.75, 0.5), content: .white, accent: c(h, 0.35, 1)),
            LyricCardPalette(container: c(h, 0.2, 0.96), containerEnd: c(h + 0.1, 0.26, 0.88), content: c(h, 0.75, 0.22), accent: c(h, 0.65, 0.55)),
            LyricCardPalette(container: c(third, 0.55, 0.3), containerEnd: c(third, 0.45, 0.09), content: c(third, 0.1, 0.98), accent: c(third, 0.5, 0.88)),
            LyricCardPalette(container: c(h, 0.25, 0.07), containerEnd: c(h, 0.2, 0.2), content: Color(white: 0.96), accent: c(h, 0.6, 0.88)),
            LyricCardPalette(container: c(h, 0.04, 0.99), containerEnd: c(h, 0.08, 0.92), content: c(h, 0.35, 0.12), accent: c(h, 0.7, 0.55)),
        ]
    }

    /// The cover's average colour (one pixel of it), or nil with no cover.
    nonisolated static func seed(from image: UIImage?) -> UIColor? {
        guard let cg = image?.cgImage else { return nil }
        var px = [UInt8](repeating: 0, count: 4)
        let drawn = px.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return nil }
        return UIColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
    }
}

// MARK: - The card

/// The card at its design size (360 wide). `LyricCardRenderer` draws it at 3×.
struct LyricCard: View {
    var title: String
    var artist: String
    var cover: UIImage?
    var lines: [String]
    var style: LyricCardStyle
    var palette: LyricCardPalette
    var aspect: LyricCardAspect

    /// The card reads in the lyrics' own direction: Arabic lines right to left, whatever the app's
    /// language, so the quote rail and the alignment sit at the start of the words.
    static func direction(for lines: [String]) -> LayoutDirection {
        let rtl = lines.filter(\.isRightToLeft).count
        return rtl * 2 >= max(lines.count, 1) && rtl > 0 ? .rightToLeft : .leftToRight
    }

    var body: some View {
        ZStack {
            palette.container
            switch style {
            case .album: album
            case .glow: glow
            case .poster: poster
            case .shape: shape
            }
        }
        .frame(width: aspect.size.width, height: aspect.size.height)
        .clipped()
        .environment(\.layoutDirection, Self.direction(for: lines))
    }

    private var story: Bool { aspect == .story }

    // MARK: Album: the album's own light, the cover glowing, the words against a rail.

    private var album: some View {
        ZStack {
            coverWash(opacity: 0.28, blur: 48, scale: 1.6)
            GeometryReader { geo in
                let w = geo.size.width, h = geo.size.height
                ZStack {
                    RadialGradient(colors: [palette.accent.opacity(0.5), palette.accent.opacity(0)],
                                   center: UnitPoint(x: 0.98, y: 0.02), startRadius: 0, endRadius: w * 0.95)
                    RadialGradient(colors: [palette.containerEnd.opacity(0.95), palette.containerEnd.opacity(0)],
                                   center: UnitPoint(x: 0.02, y: 1.02), startRadius: 0, endRadius: w * 1.15)
                    RadialGradient(colors: [palette.accent.opacity(0.16), palette.accent.opacity(0)],
                                   center: UnitPoint(x: 0.15, y: 0.42), startRadius: 0, endRadius: w * 0.6)
                }
                .frame(width: w, height: h)
            }
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) {
                    let side: CGFloat = story ? 88 : 66
                    ZStack {
                        coverImage(side: side, corner: side * 0.2)
                            .scaleEffect(1.12).offset(y: 6).blur(radius: 16).opacity(0.85)
                        coverImage(side: side, corner: side * 0.2)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: title).font(.custom(CardFont.black, fixedSize: story ? 19 : 16.5))
                            .lineLimit(2)
                        if !artist.isEmpty {
                            Text(verbatim: artist).font(.custom(CardFont.bold, fixedSize: story ? 14 : 12.5))
                                .foregroundStyle(palette.content.opacity(0.72)).lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer().frame(height: story ? 30 : 20)
                CardLyrics(lines: lines, color: palette.content, maxSize: story ? 25 : 19, alignment: .leading, rail: palette.accent)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                Spacer().frame(height: 16)
                wordmark
            }
            .foregroundStyle(palette.content)
            .padding(story ? 30 : 26)
        }
    }

    // MARK: Glow: the cover itself as light, the words centred over it.

    private var glow: some View {
        ZStack {
            coverWash(opacity: 1, blur: 36, scale: 1.5)
            LinearGradient(stops: [.init(color: palette.container.opacity(0.55), location: 0),
                                   .init(color: palette.container.opacity(0.72), location: 0.5),
                                   .init(color: palette.containerEnd.opacity(0.9), location: 1)],
                           startPoint: .top, endPoint: .bottom)
            VStack(spacing: 0) {
                wordmark
                CardLyrics(lines: lines, color: palette.content, maxSize: story ? 25 : 19, alignment: .center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.vertical, 18)
                credit(cover: 44)
            }
            .foregroundStyle(palette.content)
            .padding(30)
        }
    }

    // MARK: Poster: an editorial page, the cover large, an oversized quote mark.

    private var poster: some View {
        VStack(alignment: .leading, spacing: 0) {
            if story {
                coverImage(side: 312, corner: 18)
                Spacer().frame(height: 6)
            } else {
                credit(cover: 54)
            }
            // The opening mark of the words' own script: “ for English, ” (it opens Arabic) on the right.
            Text(verbatim: Self.direction(for: lines) == .rightToLeft ? "”" : "“")
                .font(.custom(CardFont.black, fixedSize: story ? 64 : 52))
                .foregroundStyle(palette.accent)
                .frame(height: story ? 52 : 40, alignment: .top)
                .padding(.top, 4)
            CardLyrics(lines: lines, color: palette.content, maxSize: story ? 22 : 18, alignment: .leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Spacer().frame(height: 14)
            HStack {
                if story { credit(cover: 0) }
                Spacer(minLength: 8)
                wordmark
            }
        }
        .foregroundStyle(palette.content)
        .padding(24)
    }

    // MARK: Shape: shapes as the page's art, a burst behind and a clover for the cover.

    private var shape: some View {
        ZStack {
            LobedShape(lobes: 12, depth: 0.07)
                .fill(palette.accent.opacity(0.2))
                .frame(width: 380, height: 380)
                .rotationEffect(.degrees(14))
                .offset(x: 120, y: -110)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            LobedShape(lobes: 8, depth: 0.16)
                .fill(palette.accent.opacity(0.14))
                .frame(width: 220, height: 220)
                .rotationEffect(.degrees(-18))
                .offset(x: -70, y: 70)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            VStack(spacing: 0) {
                let side: CGFloat = story ? 132 : 84
                coverFill.frame(width: side, height: side).clipShape(LobedShape(lobes: 4, depth: 0.22))
                Spacer().frame(height: story ? 26 : 14)
                CardLyrics(lines: lines, color: palette.content, maxSize: story ? 22 : 17, alignment: .center)
                    .frame(maxWidth: .infinity, maxHeight: story ? .infinity : nil)
                    .layoutPriority(1)
                Spacer().frame(height: story ? 26 : 14)
                Text(verbatim: [title, artist].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                    .font(.custom(CardFont.bold, fixedSize: 12.5))
                    .foregroundStyle(palette.content.opacity(0.78))
                    .lineLimit(1)
                Spacer().frame(height: 10)
                wordmark
            }
            .foregroundStyle(palette.content)
            .padding(30)
        }
    }

    // MARK: Parts

    private var coverFill: some View {
        ZStack {
            if let cover {
                Image(uiImage: cover).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [palette.accent, palette.containerEnd], startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: "music.note").font(.system(size: 28, weight: .bold)).foregroundStyle(palette.content.opacity(0.7))
            }
        }
    }

    private func coverImage(side: CGFloat, corner: CGFloat) -> some View {
        coverFill.frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }

    @ViewBuilder private func coverWash(opacity: Double, blur: CGFloat, scale: CGFloat) -> some View {
        if let cover {
            Image(uiImage: cover).resizable().scaledToFill()
                .frame(width: aspect.size.width, height: aspect.size.height)
                .scaleEffect(scale)
                .blur(radius: blur)
                .opacity(opacity)
                .frame(width: aspect.size.width, height: aspect.size.height)
                .clipped()
        }
    }

    private func credit(cover side: CGFloat) -> some View {
        HStack(spacing: 12) {
            if side > 0 { coverImage(side: side, corner: side * 0.22) }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(.custom(CardFont.bold, fixedSize: 15)).lineLimit(1)
                if !artist.isEmpty {
                    Text(verbatim: artist).font(.custom(CardFont.medium, fixedSize: 12.5))
                        .foregroundStyle(palette.content.opacity(0.72)).lineLimit(1)
                }
            }
        }
    }

    /// The app's mark, small, so a shared card says where it was made without shouting.
    private var wordmark: some View {
        HStack(spacing: 4) {
            Image(systemName: "waveform").font(.system(size: 11, weight: .bold))
            Text(verbatim: "A!").font(.custom(CardFont.black, fixedSize: 12))
        }
        .foregroundStyle(palette.content.opacity(0.62))
        .environment(\.layoutDirection, .leftToRight)
    }
}

private enum CardFont {
    static let black = "thmanyahsans-Black"
    static let bold = "thmanyahsans-Bold"
    static let medium = "thmanyahsans-Medium"
}

/// The words, as large as the room allows: each lyric line its own paragraph with half a line of
/// space after it, so a line that wraps never runs into the next.
private struct CardLyrics: View {
    var lines: [String]
    var color: Color
    var maxSize: CGFloat
    var alignment: HorizontalAlignment
    var rail: Color?

    private var sizes: [CGFloat] { stride(from: maxSize, through: 11, by: -1).map { $0 } }

    var body: some View {
        ViewThatFits(in: .vertical) {
            ForEach(sizes, id: \.self) { size in
                block(size).fixedSize(horizontal: false, vertical: true)
            }
            block(11).minimumScaleFactor(0.5)
        }
    }

    private func block(_ size: CGFloat) -> some View {
        HStack(alignment: .top, spacing: rail == nil ? 0 : 14) {
            if let rail {
                Capsule().fill(rail).frame(width: 3.5)
            }
            VStack(alignment: alignment, spacing: size * 0.5) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line)
                        .font(.custom(CardFont.black, fixedSize: size))
                        // Arabic needs room above and below for its dots and marks.
                        .lineSpacing(size * (line.isRightToLeft ? 0.3 : 0.1))
                        .tracking(line.isRightToLeft ? 0 : -0.015 * size)
                        .multilineTextAlignment(alignment == .center ? .center : .leading)
                        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
                }
            }
            .foregroundStyle(color)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A circle with `lobes` rounded bumps: 12 shallow ones make a burst, 4 deep ones a clover, 8 a flower.
nonisolated struct LobedShape: Shape {
    var lobes: Int
    var depth: CGFloat

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        var path = Path()
        let steps = 360
        for step in 0...steps {
            let theta = Double(step) / Double(steps) * 2 * .pi
            let r = radius * (1 - depth * (1 - cos(Double(lobes) * theta)) / 2)
            let point = CGPoint(x: center.x + r * cos(theta - .pi / 2), y: center.y + r * sin(theta - .pi / 2))
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Rendering

enum LyricCardRenderer {
    /// The card as an image, 1080 wide (3×), in the lyrics' direction.
    static func render(_ card: LyricCard, locale: Locale = .current) -> UIImage? {
        let renderer = ImageRenderer(content: card.environment(\.locale, locale).environment(\.colorScheme, .dark))
        renderer.scale = 3
        renderer.isOpaque = true
        renderer.proposedSize = ProposedViewSize(card.aspect.size)
        return renderer.uiImage
    }

    /// Adds the image to Photos, asking for add-only access first.
    nonisolated static func saveToPhotos(_ image: UIImage) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Allow A! to add to Photos in Settings › Privacy & Security › Photos."),
            ])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAsset(from: image)
        }
    }
}

// MARK: - The share screen

/// Two steps, like upstream: pick the lines, then make the card.
struct LyricsShareSheet: View {
    let request: LyricsShareRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var selection: LyricSelection
    @State private var step = Step.pick
    @State private var cover: UIImage?
    @State private var palettes = LyricCardPalette.palettes(seed: .systemPurple)
    @State private var paletteIndex = 0
    @State private var style = LyricCardStyle.album
    @State private var aspect = LyricCardAspect.square
    @State private var rendered: UIImage?
    @State private var refusedCount = 0
    @State private var showLimit = false
    @State private var saved = false
    @State private var copied = false
    @State private var saveError: String?

    enum Step { case pick, card }

    init(request: LyricsShareRequest) {
        self.request = request
        _selection = State(initialValue: LyricSelection(initial: request.initialLine))
    }

    var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .pick: pickLines.transition(.opacity.combined(with: .scale(scale: 1.04)))
                case .card: cardEditor.transition(.opacity.combined(with: .scale(scale: 0.94)))
                }
            }
            .animation(.spring(duration: 0.45, bounce: 0.2), value: step)
            .navigationTitle(step == .pick ? Text("Share lyrics") : Text("Lyrics card"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if step == .card {
                        Button("Back to lines", systemImage: "chevron.backward") { step = .pick }
                    } else {
                        Button("Close", systemImage: "xmark") { dismiss() }
                    }
                }
            }
        }
        .task {
            let song = request.song
            for url in [song.largeArtwork, song.artwork].compactMap({ $0 }) {
                if let image = await ArtworkLoader.shared.fullImage(url) { cover = image; break }
            }
            if let seed = LyricCardPalette.seed(from: cover) ?? ArtworkTint.shared.color.map({ UIColor($0) }) {
                palettes = LyricCardPalette.palettes(seed: seed)
            }
        }
    }

    // MARK: Pick

    private var pickLines: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(Array(request.lines.enumerated()), id: \.offset) { index, line in
                        lineRow(index, line)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
            }
            .onAppear { if let first = request.initialLine { proxy.scrollTo(first, anchor: .center) } }
        }
        .safeAreaInset(edge: .bottom) { pickBar }
        .sensoryFeedback(.selection, trigger: selection)
        .sensoryFeedback(.error, trigger: refusedCount)
    }

    private func lineRow(_ index: Int, _ line: String) -> some View {
        let picked = selection.contains(index)
        let rtl = line.isRightToLeft
        let top: CGFloat = selection.joinsPrevious(index) ? 4 : 18
        let bottom: CGFloat = selection.joinsNext(index) ? 4 : 18
        return Button {
            withAnimation(.spring(duration: 0.35, bounce: 0.35)) {
                if selection.toggle(index) == .refused {
                    refusedCount += 1
                    showLimit = true
                }
            }
        } label: {
            Text(verbatim: line)
                .font(KodaFont.text(21, .bold, .title3))
                .lineSpacing(rtl ? 6 : 2)
                .multilineTextAlignment(rtl ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: rtl ? .trailing : .leading)
                .environment(\.layoutDirection, .leftToRight)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .foregroundStyle(picked ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background {
                    UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                           bottomTrailingRadius: bottom, topTrailingRadius: top, style: .continuous)
                        .fill(picked ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.clear))
                }
                .opacity(selection.isEmpty || picked ? 1 : 0.55)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
        .id(index)
    }

    private var pickBar: some View {
        HStack(spacing: 12) {
            Group {
                if showLimit {
                    Text("Up to \(LyricSelection.limit) lines fit on a card")
                } else if selection.isEmpty {
                    Text("Tap the lines you want to share")
                } else {
                    Text("\(selection.count) of \(LyricSelection.limit) lines")
                }
            }
            .font(KodaFont.sans(14, .medium, .subheadline))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentTransition(.numericText())
            if !selection.isEmpty {
                Button("Clear") { withAnimation { selection.clear() } }
                    .buttonStyle(.glass)
            }
            Button {
                step = .card
            } label: {
                Label("Next", systemImage: "arrow.forward").labelStyle(.titleAndIcon)
            }
            .buttonStyle(.glassProminent)
            .disabled(selection.isEmpty)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 12).padding(.bottom, 8)
        .task(id: refusedCount) {
            guard showLimit else { return }
            try? await Task.sleep(for: .seconds(2.2))
            if !Task.isCancelled { withAnimation { showLimit = false } }
        }
    }

    // MARK: Card

    private var card: LyricCard {
        LyricCard(title: request.song.title, artist: request.song.artist, cover: cover,
                  lines: selection.lines(from: request.lines), style: style,
                  palette: palettes[min(paletteIndex, palettes.count - 1)], aspect: aspect)
    }

    private var cardEditor: some View {
        VStack(spacing: 14) {
            GeometryReader { geo in
                let size = aspect.size
                let fit = min(geo.size.width / size.width, geo.size.height / size.height)
                card
                    .clipShape(RoundedRectangle(cornerRadius: 18 / max(fit, 0.01), style: .continuous))
                    .scaleEffect(fit)
                    .frame(width: geo.size.width, height: geo.size.height)
                    .shadow(color: .black.opacity(0.25), radius: 20, y: 10)
                    .animation(.spring(duration: 0.4), value: aspect)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Lyrics card"))
            }
            .padding(.horizontal, 24)

            Picker("Card size", selection: $aspect) {
                ForEach(LyricCardAspect.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)

            Picker("Style", selection: $style) {
                ForEach(LyricCardStyle.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)

            HStack(spacing: 14) {
                ForEach(Array(palettes.enumerated()), id: \.offset) { index, palette in
                    Button { withAnimation(.snappy) { paletteIndex = index } } label: {
                        Circle()
                            .fill(LinearGradient(colors: [palette.container, palette.containerEnd], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .overlay(Circle().fill(palette.content).frame(width: 10, height: 10))
                            .frame(width: 36, height: 36)
                            .overlay(Circle().stroke(.primary, lineWidth: paletteIndex == index ? 3 : 0).padding(-4))
                            .scaleEffect(paletteIndex == index ? 1.1 : 1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Card color \(index + 1)"))
                    .accessibilityAddTraits(paletteIndex == index ? .isSelected : [])
                }
            }
            .sensoryFeedback(.selection, trigger: paletteIndex)

            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.string = selection.lines(from: request.lines).joined(separator: "\n")
                        + "\n\n" + [request.song.title, request.song.artist].filter { !$0.isEmpty }.joined(separator: " - ")
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                Button {
                    guard let rendered else { return }
                    Task {
                        do { try await LyricCardRenderer.saveToPhotos(rendered); saved = true }
                        catch { saveError = error.localizedDescription }
                    }
                } label: {
                    Label(saved ? "Saved" : "Save to Photos", systemImage: saved ? "checkmark" : "square.and.arrow.down")
                }
                .disabled(rendered == nil)
                if let rendered {
                    ShareLink(item: Image(uiImage: rendered),
                              preview: SharePreview(Text(verbatim: request.song.title), image: Image(uiImage: rendered))) {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(.glassProminent)
                }
            }
            .buttonStyle(.glass)
            .labelStyle(.titleAndIcon)
            .font(KodaFont.sans(15, .bold, .subheadline))
            .padding(.bottom, 12)
            .sensoryFeedback(.success, trigger: saved)
        }
        .padding(.top, 8)
        // Render once per change of what the card shows, not on every redraw.
        .task(id: "\(style.rawValue)|\(aspect.rawValue)|\(paletteIndex)|\(selection.picked)|\(cover != nil)|\(palettes.count)") {
            saved = false
            copied = false
            rendered = LyricCardRenderer.render(card, locale: locale)
            if rendered == nil { saveError = String(localized: "Could not make the image. Try again.") }
        }
        .alert("Could not save", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK") {}
        } message: { Text(saveError ?? "") }
    }
}
