import UIKit

/// Artwork for the car screen: downloaded covers kept in a small memory cache (lists are rebuilt
/// often, and the head unit asks for the same covers again), and tiles drawn on the phone for
/// mixes and moods so they show instantly, even without a signal.
@MainActor
enum CarPlayArtwork {
    private static let cache: NSCache<NSURL, UIImage> = {
        let c = NSCache<NSURL, UIImage>()
        c.countLimit = 300
        return c
    }()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 15
        return URLSession(configuration: config)
    }()

    static func cached(_ url: URL?) -> UIImage? {
        url.flatMap { cache.object(forKey: $0 as NSURL) }
    }

    static func image(_ url: URL?) async -> UIImage? {
        guard let url else { return nil }
        if let hit = cache.object(forKey: url as NSURL) { return hit }
        var data: Data?
        if !url.isFileURL {
            data = try? await session.data(from: url).0
            if data == nil { return nil }
        }
        // Reading the file and decoding (`preparingThumbnail` decodes the whole cover) happen off the main
        // actor: a page of a hundred songs used to decode a hundred covers on it, stalling both screens.
        let small = await Task.detached(priority: .utility) { [data] () -> UIImage? in
            guard let image = data.flatMap(UIImage.init(data:)) ?? (url.isFileURL ? UIImage(contentsOfFile: url.path) : nil) else { return nil }
            // Covers come at 544 px; the largest CarPlay slot is far smaller.
            return image.preparingThumbnail(of: CGSize(width: 300, height: 300)) ?? image
        }.value
        guard let small else { return nil }
        cache.setObject(small, forKey: url as NSURL)
        return small
    }

    static var placeholder: UIImage {
        UIImage(systemName: "music.note")!.withTintColor(.systemGray, renderingMode: .alwaysOriginal)
    }

    static func symbol(_ name: String, tint: UIColor = .systemPink) -> UIImage {
        (UIImage(systemName: name) ?? placeholder).withTintColor(tint, renderingMode: .alwaysOriginal)
    }

    /// A square gradient tile with a white symbol, for mixes and moods: the same style as the
    /// category cards (`CarPlayCategoryArt`), with a shine, rings and a faded copy of the symbol.
    static func tile(symbol: String, colors: [UIColor], size: CGFloat = 240) -> UIImage {
        let rect = CGRect(x: 0, y: 0, width: size, height: size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 2
        format.opaque = true
        return UIGraphicsImageRenderer(bounds: rect, format: format).image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            let cgColors = (colors.isEmpty ? [.systemPink, .systemPurple] : colors).map(\.cgColor) as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: cgColors, locations: nil) {
                cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size, y: size), options: [.drawsAfterEndLocation])
            }
            let shine = CGPoint(x: size * 0.15, y: size * 0.05)
            if let glow = CGGradient(colorsSpace: space, colors: [UIColor.white.withAlphaComponent(0.28).cgColor,
                                                                  UIColor.white.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1]) {
                cg.drawRadialGradient(glow, startCenter: shine, startRadius: 0, endCenter: shine, endRadius: size * 0.9, options: [])
            }
            let ring = CGPoint(x: size * 0.92, y: size * 0.9)
            cg.setLineWidth(size * 0.018)
            for (i, radius) in [0.28, 0.44, 0.6].enumerated() {
                cg.setStrokeColor(UIColor.white.withAlphaComponent(0.11 - CGFloat(i) * 0.025).cgColor)
                cg.strokeEllipse(in: CGRect(x: ring.x - size * radius, y: ring.y - size * radius, width: size * radius * 2, height: size * radius * 2))
            }
            let config = UIImage.SymbolConfiguration(pointSize: size * 0.36, weight: .semibold)
            if let glyph = UIImage(systemName: symbol, withConfiguration: config)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                let s = glyph.size
                cg.setShadow(offset: CGSize(width: 0, height: size * 0.012), blur: size * 0.05, color: UIColor.black.withAlphaComponent(0.25).cgColor)
                glyph.draw(in: CGRect(x: (size - s.width) / 2, y: (size - s.height) / 2, width: s.width, height: s.height))
            }
        }
    }

    /// Two shades of one colour for a gradient tile.
    static func shades(_ base: UIColor) -> [UIColor] {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        base.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return [UIColor(hue: h, saturation: min(1, s * 0.9), brightness: min(1, b * 1.05 + 0.1), alpha: 1),
                UIColor(hue: h, saturation: min(1, s + 0.1), brightness: max(0.2, b * 0.55), alpha: 1)]
    }

    static func color(argb: UInt32) -> UIColor {
        UIColor(red: CGFloat((argb >> 16) & 0xff) / 255, green: CGFloat((argb >> 8) & 0xff) / 255,
                blue: CGFloat(argb & 0xff) / 255, alpha: 1)
    }
}

/// The drawn tiles (mixes, moods, playlists without a cover, Up Next), by name, so lists rebuilt
/// every few seconds don't draw them again. Each is about 1 MB (480 px square), and a dictionary
/// kept one per playlist and mood for the whole drive. Bounded by what the tiles weigh, the least
/// recently used going first, and emptied on a memory warning; a tile that went is drawn again.
@MainActor
final class CarPlayTileCache {
    private var tiles: [String: (image: UIImage, cost: Int)] = [:]
    /// Names, least recently used first.
    private var order: [String] = []
    private var total = 0
    private let costLimit: Int
    private var observer: NSObjectProtocol?

    init(costLimit: Int = 32 * 1024 * 1024) {
        self.costLimit = costLimit
        observer = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.removeAll() }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    subscript(name: String) -> UIImage? {
        get {
            guard let entry = tiles[name] else { return nil }
            order.removeAll { $0 == name }
            order.append(name)
            return entry.image
        }
        set {
            remove(name)
            guard let newValue else { return }
            let cost = Self.cost(of: newValue)
            tiles[name] = (newValue, cost)
            order.append(name)
            total += cost
            // The newest stays even alone over the limit: it is on screen.
            while total > costLimit, order.count > 1 { remove(order[0]) }
        }
    }

    func removeAll() {
        tiles.removeAll()
        order.removeAll()
        total = 0
    }

    private func remove(_ name: String) {
        guard let entry = tiles.removeValue(forKey: name) else { return }
        order.removeAll { $0 == name }
        total -= entry.cost
    }

    /// The decoded bitmap's size in bytes.
    nonisolated static func cost(of image: UIImage) -> Int {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        return pixels.isFinite ? Int(pixels) * 4 : 0
    }
}
