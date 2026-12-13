import SwiftUI
import UIKit

/// The app's own artwork (Assets › Art): category cards, the smart mix's time of day and the
/// empty-state illustrations. Categories without art keep their drawn gradient.
nonisolated enum AppArt {
    /// The categories that have a picture, by `RegionalCategory.id`.
    static let categoryIDs: Set<String> = [
        "top", "trending", "new", "khaleeji", "arabic", "egyptian", "levant", "iraqi",
        "shilat", "tarab", "anasheed", "arabicHipHop", "pop", "hipHop", "dance", "rnb",
    ]

    static func category(_ id: String) -> String? { categoryIDs.contains(id) ? "Art/cat-\(id)" : nil }

    /// The smart mix's background for a part of the day; the calm half is on the left.
    static func daypart(_ daypart: Daypart) -> String { "Art/time-\(daypart.rawValue)" }

    static let emptyOffline = "Art/empty-offline"
    static let emptyDownloads = "Art/empty-downloads"
    static let emptySearch = "Art/empty-search"

    /// Pictures that are light in their upper half, where a card's title sits: they get a deeper scrim.
    static let brightTop: Set<String> = ["anasheed", "new", "pop", "levant", "arabicHipHop", "khaleeji"]

    /// The picture decoded at the size it is shown (enough pixels to cover `pixels`, its aspect
    /// kept), so a card never holds a full-size bitmap. Safe off the main thread.
    static func decode(_ name: String, covering pixels: CGSize) -> UIImage? {
        guard let source = UIImage(named: name) else { return nil }
        let full = CGSize(width: source.size.width * source.scale, height: source.size.height * source.scale)
        guard full.width > 0, full.height > 0 else { return nil }
        let factor = max(pixels.width / full.width, pixels.height / full.height)
        if factor >= 1 { return source.preparingForDisplay() ?? source }
        let target = CGSize(width: (full.width * factor).rounded(.up), height: (full.height * factor).rounded(.up))
        return source.preparingThumbnail(of: target) ?? source
    }
}

/// Decoded art by name and size, shared by every card so scrolling back shows it at once.
nonisolated final class ArtImageCache: @unchecked Sendable {
    static let shared = ArtImageCache()
    private let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 80
        return cache
    }()

    /// Sizes go up in steps of 96 px, so a few Dynamic Type sizes share one decode.
    static func bucket(_ pixels: CGSize) -> CGSize {
        func up(_ v: CGFloat) -> CGFloat { max(96, (v / 96).rounded(.up) * 96) }
        return CGSize(width: up(pixels.width), height: up(pixels.height))
    }

    static func key(_ name: String, _ pixels: CGSize) -> String {
        let b = bucket(pixels)
        return "\(name)|\(Int(b.width))x\(Int(b.height))"
    }

    func cached(_ name: String, pixels: CGSize) -> UIImage? {
        cache.object(forKey: Self.key(name, pixels) as NSString)
    }

    /// Decodes on a background thread (or returns the cached copy).
    func load(_ name: String, pixels: CGSize) async -> UIImage? {
        let key = Self.key(name, pixels) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let size = Self.bucket(pixels)
        let image = await Task.detached(priority: .userInitiated) { AppArt.decode(name, covering: size) }.value
        if let image { cache.setObject(image, forKey: key) }
        return image
    }
}

/// Fills its frame with a piece of art (aspect-fill, centred, clipped), decoded off the main
/// thread at the frame's pixel size. Shows nothing until it is ready, so put a placeholder behind it.
struct ArtImage: View {
    var name: String
    /// Flipped left to right (the art has no text, so either way reads).
    var mirrored = false
    @Environment(\.displayScale) private var scale
    @State private var loaded: (key: String, image: UIImage)?

    var body: some View {
        GeometryReader { geo in
            let pixels = CGSize(width: geo.size.width * scale, height: geo.size.height * scale)
            let key = ArtImageCache.key(name, pixels)
            let image = loaded?.key == key ? loaded?.image : ArtImageCache.shared.cached(name, pixels: pixels)
            ZStack {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(x: mirrored ? -1 : 1, y: 1)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .transition(.opacity)
                }
            }
            .task(id: key) {
                guard geo.size.width > 0, geo.size.height > 0 else { return }
                // Already decoded: hold it here too, or the card goes blank when the shared cache
                // evicts it (memory warning, its 80-image limit) and the view draws again.
                if let hit = ArtImageCache.shared.cached(name, pixels: pixels) { loaded = (key, hit); return }
                let image = await ArtImageCache.shared.load(name, pixels: pixels)
                guard !Task.isCancelled, let image else { return }
                withAnimation(.easeOut(duration: 0.25)) { loaded = (key, image) }
            }
        }
        .accessibilityHidden(true)
    }
}

extension EnvironmentValues {
    /// Whether the card around this view is held down (`CategoryCardButtonStyle`): art zooms in a little.
    @Entry var cardPressed = false
}
