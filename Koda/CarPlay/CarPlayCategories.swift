import CarPlay
import UIKit

// MARK: Layout and colours (no CarPlay objects, so it can be tested)

/// Where the region's categories go in the car, and their colours.
///
/// Explore leads with them as rows of large cards (`CPListImageRowItemCardElement`, full-height
/// artwork, the system's label on the category's colour); Home has one row of the first ones.
/// A row's title opens every category as a list; a card opens the category's songs with Play and
/// Shuffle on top. Pages come from `RegionalCache`, so they open at once and without a signal.
nonisolated enum CarPlayCategoryLayout {
    /// The categories in rows of at most `perRow` cards, at most `maxRows` rows.
    static func rows<T>(_ items: [T], perRow: Int, maxRows: Int) -> [[T]] {
        guard perRow > 0, maxRows > 0 else { return [] }
        return stride(from: 0, to: items.count, by: perRow).prefix(maxRows).map {
            Array(items[$0..<min($0 + perRow, items.count)])
        }
    }

    /// Home shows one row: the first categories, which `RegionalCatalog` orders by relevance.
    static func home(_ categories: [RegionalCategory], limit: Int) -> [RegionalCategory] {
        Array(categories.prefix(max(0, limit)))
    }

    /// What a card says under its title: the songs a cached page holds.
    static func subtitle(songCount: Int?) -> String? {
        guard let songCount, songCount > 0 else { return nil }
        return String(localized: "\(songCount) songs")
    }

    /// Region and language: the categories, their titles and their cached pages all follow them.
    static func signature(region: String, language: String) -> String {
        "\(region.uppercased())|\(language)"
    }

    /// Two colours (top-leading → bottom-trailing) per category, 0xRRGGBB. Each regional style
    /// gets a colour that suits it (sand for Khaleeji, Nile blue for Egyptian, cedar green for
    /// the Levant); anything new gets a stable colour from its id.
    static func palette(for id: String) -> (UInt32, UInt32) {
        if let known = palettes[id] { return known }
        // FNV-1a, so the colour stays the same across launches (`hashValue` doesn't).
        var hash: UInt32 = 2_166_136_261
        for byte in id.utf8 { hash = (hash ^ UInt32(byte)) &* 16_777_619 }
        let hue = Double(hash % 360) / 360
        return (rgb(hue: hue, saturation: 0.55, brightness: 0.95), rgb(hue: hue + 0.06, saturation: 0.8, brightness: 0.5))
    }

    /// The category's symbol, with a few swapped so that neighbouring cards never share one
    /// (Iraqi and Tarab, New songs and Pop do in `RegionalCatalog`).
    static func symbol(for category: RegionalCategory) -> String {
        ["tarab": "crown.fill", "pop": "party.popper.fill"][category.id] ?? category.symbol
    }

    static let palettes: [String: (UInt32, UInt32)] = [
        "top": (0xFDC830, 0xE65C19),
        "trending": (0xFF5F6D, 0xA8124A),
        "new": (0x36D1DC, 0x3F5FD0),
        "khaleeji": (0xE9B872, 0x9C4F2E),
        "shilat": (0xC79081, 0x5D4157),
        "arabic": (0x1FB89E, 0x0F4C5C),
        "egyptian": (0x3AA8D8, 0x1B3A6B),
        "levant": (0x7BC74D, 0x1E5631),
        "iraqi": (0x9B5DE5, 0x3D1A78),
        "tarab": (0xD0679D, 0x6A1B4D),
        "anasheed": (0x5C7FA3, 0x1F2B4A),
        "arabicHipHop": (0x7F8C9D, 0x232F3E),
        "mahraganat": (0xF953C6, 0x8A1C6E),
        "shaabi": (0xFF9966, 0xC0392B),
        "maghrebi": (0xE0533D, 0x6E1E14),
        "rai": (0xF4C542, 0x16806A),
        "dabke": (0x9CCC65, 0x33691E),
        "yemeni": (0xC28E5C, 0x4E342E),
        "sudanese": (0xF0A04B, 0x7E3B12),
        "pop": (0xEC77AB, 0x6A5AE0),
        "hipHop": (0x5B7BD5, 0x182848),
        "rnb": (0xE0566B, 0x7A1F5C),
        "dance": (0x20D98A, 0x0B5FC4),
        "rock": (0x6B7A8C, 0x1F262E),
        "indie": (0xB4E06A, 0x3F8E2A),
        "latin": (0xF5AF19, 0xD62A12),
        "kpop": (0xFC5C7D, 0x5A6FE8),
        "jpop": (0xFF9AA8, 0xC93A78),
        "mandopop": (0xF0524E, 0x7A0A0A),
        "bollywood": (0xFF8008, 0xB8175A),
        "african": (0xF7B733, 0x2F7336),
        "reggae": (0x4CC77E, 0x0F5E3E),
        "classical": (0xA3B1BE, 0x3C4E5E),
        "jazz": (0x9A5BB5, 0x2C3E50),
        "blues": (0x3D8FD1, 0x1C2B5A),
        "metal": (0x6D6F72, 0x161718),
        "decades": (0xD94D7A, 0x1D2671),
    ]

    static func rgb(hue: Double, saturation: Double, brightness: Double) -> UInt32 {
        let h = (hue.truncatingRemainder(dividingBy: 1) + 1).truncatingRemainder(dividingBy: 1) * 6
        let c = brightness * saturation, x = c * (1 - abs(h.truncatingRemainder(dividingBy: 2) - 1)), m = brightness - c
        let (r, g, b): (Double, Double, Double) = switch Int(h) {
        case 0: (c, x, 0)
        case 1: (x, c, 0)
        case 2: (0, c, x)
        case 3: (0, x, c)
        case 4: (x, 0, c)
        default: (c, 0, x)
        }
        func byte(_ v: Double) -> UInt32 { UInt32(max(0, min(255, ((v + m) * 255).rounded()))) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }

    /// Whether text in the app's language reads right to left (Arabic titles are drawn that way).
    static func isRightToLeft(_ language: String) -> Bool {
        Locale.Language(identifier: language).characterDirection == .rightToLeft
    }
}

// MARK: Artwork

/// Artwork for categories, in a light and a dark rendering (the car switches with its headlights),
/// at the car's scale: the category's picture (Assets › Art) when it has one, cropped to the card
/// and darkened a little, else a gradient in its colours with its symbol large.
///
/// Pictures are drawn off the main thread: until one is ready a card shows its gradient, and
/// `onArtReady` asks the screens to rebuild once a batch has landed.
@MainActor
enum CarPlayCategoryArt {
    private static var cache: [String: UIImage] = [:]
    /// A label colour taken from each picture's lower part, so the card's label continues it.
    private static var artTints: [String: UIColor] = [:]
    /// Drawings under way, by key: a caller asking for one of them waits for it instead of getting the gradient.
    private static var rendering: [String: Task<Void, Never>] = [:]
    private static var notifyPending = false
    /// Called (coalesced) when pictures finish drawing; the scene rebuilds its category rows.
    static var onArtReady: (() -> Void)?

    nonisolated static func color(_ rgb: UInt32) -> UIColor {
        UIColor(red: CGFloat(rgb >> 16 & 0xff) / 255, green: CGFloat(rgb >> 8 & 0xff) / 255, blue: CGFloat(rgb & 0xff) / 255, alpha: 1)
    }

    /// The colour behind a card's label: from its picture once drawn, else the gradient's deep end,
    /// so white text reads on it.
    static func tint(for id: String) -> UIColor { artTints[id] ?? color(CarPlayCategoryLayout.palette(for: id).1) }

    /// A full-height card: the label sits on the lower part (on `tint`), so the art keeps to the top.
    static func card(_ category: RegionalCategory, size: CGSize, scale: CGFloat) -> UIImage {
        image(category, size: size, scale: scale, title: nil)
    }

    /// A square tile with the title written on it (the page header, the list of categories).
    static func titled(_ category: RegionalCategory, side: CGFloat, scale: CGFloat) -> UIImage {
        image(category, size: CGSize(width: side, height: side), scale: scale, title: category.title)
    }

    /// The titled tile once its picture is drawn (at once when it already is), for a list item to swap in.
    static func titledWhenReady(_ category: RegionalCategory, side: CGFloat, scale: CGFloat) async -> UIImage {
        let size = CGSize(width: side, height: side)
        let key = key(category, size: size, scale: scale, titled: true)
        if let hit = cache[key] { return hit }
        guard AppArt.category(category.id) != nil else { return titled(category, side: side, scale: scale) }
        await draw([(category, size, true)], scale: scale)
        return cache[key] ?? titled(category, side: side, scale: scale)
    }

    /// Draws the pictures of these categories ahead (cards and titled tiles), off the main thread.
    static func warm(_ categories: [RegionalCategory], cardSize: CGSize, scale: CGFloat) {
        let jobs = categories.filter { AppArt.category($0.id) != nil }.flatMap { category in
            [(category, cardSize, false), (category, CGSize(width: 120, height: 120), true), (category, CGSize(width: 180, height: 180), true)]
        }
        guard !jobs.isEmpty else { return }
        Task { await draw(jobs, scale: scale) }
    }

    private static func key(_ category: RegionalCategory, size: CGSize, scale: CGFloat, titled: Bool) -> String {
        "\(category.id)|\(category.title)|\(Int(size.width))x\(Int(size.height))@\(scale)|\(titled)"
    }

    private static func image(_ category: RegionalCategory, size: CGSize, scale: CGFloat, title: String?) -> UIImage {
        let key = key(category, size: size, scale: scale, titled: title != nil)
        if let hit = cache[key] { return hit }
        if AppArt.category(category.id) != nil {
            // The picture is drawn in the background; the gradient stands in until then.
            Task { await draw([(category, size, title != nil)], scale: scale) }
            let fallbackKey = key + "|gradient"
            if let hit = cache[fallbackKey] { return hit }
            let fallback = pair(light: render(category, size: size, scale: scale, title: title, dark: false, useArt: false),
                                dark: render(category, size: size, scale: scale, title: title, dark: true, useArt: false), scale: scale)
            store(fallback, at: fallbackKey)
            return fallback
        }
        let image = pair(light: render(category, size: size, scale: scale, title: title, dark: false),
                         dark: render(category, size: size, scale: scale, title: title, dark: true), scale: scale)
        store(image, at: key)
        return image
    }

    /// Draws the jobs not yet cached, one after another on a background thread, and returns once
    /// they are all in the cache (also those another caller had already started).
    private static func draw(_ jobs: [(RegionalCategory, CGSize, Bool)], scale: CGFloat) async {
        var waits: [Task<Void, Never>] = []
        var todo: [(RegionalCategory, CGSize, Bool)] = []
        var todoKeys = Set<String>()
        for job in jobs {
            let key = key(job.0, size: job.1, scale: scale, titled: job.2)
            guard cache[key] == nil else { continue }
            if let running = rendering[key] { waits.append(running) }
            else if todoKeys.insert(key).inserted { todo.append(job) }
        }
        if !todo.isEmpty {
            let todo = todo, todoKeys = todoKeys
            let batch = Task {
                let drawn: [(String, String, UIImage, UIImage, UIColor?)] = await Task.detached(priority: .utility) {
                    todo.map { category, size, titled in
                        let title = titled ? category.title : nil
                        let light = render(category, size: size, scale: scale, title: title, dark: false)
                        let dark = render(category, size: size, scale: scale, title: title, dark: true)
                        let key = "\(category.id)|\(category.title)|\(Int(size.width))x\(Int(size.height))@\(scale)|\(titled)"
                        return (key, category.id, light, dark, artTint(category.id))
                    }
                }.value
                for (key, id, light, dark, tint) in drawn {
                    store(pair(light: light, dark: dark, scale: scale), at: key)
                    if let tint { artTints[id] = tint }
                }
                for key in todoKeys { rendering[key] = nil }
                notifyArtReady()
            }
            for key in todoKeys { rendering[key] = batch }
            waits.append(batch)
        }
        for wait in waits { await wait.value }
    }

    private static func notifyArtReady() {
        guard !notifyPending else { return }
        notifyPending = true
        Task {
            try? await Task.sleep(for: .milliseconds(200))
            notifyPending = false
            onArtReady?()
        }
    }

    private static func pair(light: UIImage, dark: UIImage, scale: CGFloat) -> UIImage {
        let asset = UIImageAsset()
        asset.register(light, with: UITraitCollection { $0.userInterfaceStyle = .light; $0.displayScale = scale })
        asset.register(dark, with: UITraitCollection { $0.userInterfaceStyle = .dark; $0.displayScale = scale })
        return asset.image(with: UITraitCollection(displayScale: scale))
    }

    private static func store(_ image: UIImage, at key: String) {
        if cache.count > 300 { cache.removeAll() }
        cache[key] = image
    }

    /// The average colour of a picture's lower third, deepened so white text reads on it.
    nonisolated static func artTint(_ id: String) -> UIColor? {
        guard let name = AppArt.category(id), let cg = UIImage(named: name)?.cgImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        // The context writes into `pixel` while drawing, so the buffer's pointer must outlive the
        // whole use of the context, not just its creation (`&pixel` passed to the initialiser doesn't).
        let drew = pixel.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            // Only the lower third lands in the 1×1 pixel (a CGContext's origin is at the bottom).
            context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 3))
            return true
        }
        guard drew else { return nil }
        let color = UIColor(red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255, blue: CGFloat(pixel[2]) / 255, alpha: 1)
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return UIColor(hue: h, saturation: min(1, s * 1.15 + 0.08), brightness: min(b, 0.42), alpha: 1)
    }

    /// One rendering; `dark` deepens the colours and softens the shine for a dark car screen.
    /// With `useArt` and a picture for the category, the picture is the background.
    nonisolated static func render(_ category: RegionalCategory, size: CGSize, scale: CGFloat, title: String?, dark: Bool, useArt: Bool = true) -> UIImage {
        if useArt, let name = AppArt.category(category.id), let art = UIImage(named: name) {
            return renderArt(art, category: category, size: size, scale: scale, title: title, dark: dark)
        }
        let (top, bottom) = CarPlayCategoryLayout.palette(for: category.id)
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, scale)
        format.opaque = true
        let rect = CGRect(origin: .zero, size: size)
        let rtl = CarPlayCategoryLayout.isRightToLeft(Bundle.main.preferredLocalizations.first ?? "en")
        return UIGraphicsImageRenderer(bounds: rect, format: format).image { ctx in
            let cg = ctx.cgContext
            let w = size.width, h = size.height, unit = min(w, h)
            func shade(_ c: UIColor, _ f: CGFloat) -> UIColor {
                var hue: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                c.getHue(&hue, saturation: &s, brightness: &b, alpha: &a)
                return UIColor(hue: hue, saturation: min(1, s * (dark ? 1.05 : 1)), brightness: b * f, alpha: 1)
            }
            let start = shade(color(top), dark ? 0.82 : 1), end = shade(color(bottom), dark ? 0.7 : 1)
            // The gradient runs from the reading side's top corner.
            let from = CGPoint(x: rtl ? w : 0, y: 0), to = CGPoint(x: rtl ? 0 : w, y: h)
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [start.cgColor, end.cgColor] as CFArray, locations: [0, 1]) {
                cg.drawLinearGradient(gradient, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
            }
            // A soft shine at the top corner.
            let shine = CGPoint(x: rtl ? w * 0.85 : w * 0.15, y: h * 0.05)
            if let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [UIColor.white.withAlphaComponent(dark ? 0.16 : 0.3).cgColor, UIColor.white.withAlphaComponent(0).cgColor] as CFArray,
                                     locations: [0, 1]) {
                cg.drawRadialGradient(glow, startCenter: shine, startRadius: 0, endCenter: shine, endRadius: unit * 0.9, options: [])
            }
            // Rings around the far corner, like sound spreading out.
            let ringCenter = CGPoint(x: rtl ? w * 0.08 : w * 0.92, y: h * (title == nil ? 0.62 : 0.9))
            cg.setLineWidth(max(1, unit * 0.018))
            for (i, radius) in [0.28, 0.44, 0.6, 0.76].enumerated() {
                cg.setStrokeColor(UIColor.white.withAlphaComponent((dark ? 0.07 : 0.11) - CGFloat(i) * 0.015).cgColor)
                cg.strokeEllipse(in: CGRect(x: ringCenter.x - unit * radius, y: ringCenter.y - unit * radius,
                                            width: unit * radius * 2, height: unit * radius * 2))
            }
            // A large faded copy of the symbol bleeding off the edge, then the symbol itself.
            let wanted = CarPlayCategoryLayout.symbol(for: category)
            let symbolName = UIImage(systemName: wanted) == nil ? "music.note" : wanted
            if let watermark = UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: unit * 0.95, weight: .bold))?
                .withTintColor(UIColor.white.withAlphaComponent(dark ? 0.08 : 0.12), renderingMode: .alwaysOriginal) {
                let s = watermark.size
                watermark.draw(in: CGRect(x: rtl ? -s.width * 0.28 : w - s.width * 0.72, y: h * (title == nil ? 0.02 : 0.18) - s.height * 0.1,
                                          width: s.width, height: s.height))
            }
            // The card's own label covers its lower part: keep the symbol in the upper part there.
            let glyphPoint = title == nil ? unit * 0.34 : unit * 0.3
            if let glyph = UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: glyphPoint, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let s = glyph.size
                let centerY = title == nil ? h * 0.33 : h * 0.34
                let centerX = title == nil ? w / 2 : (rtl ? w - unit * 0.1 - s.width / 2 : unit * 0.1 + s.width / 2)
                cg.saveGState()
                cg.setShadow(offset: CGSize(width: 0, height: unit * 0.012), blur: unit * 0.05, color: UIColor.black.withAlphaComponent(0.25).cgColor)
                glyph.draw(in: CGRect(x: centerX - s.width / 2, y: centerY - s.height / 2, width: s.width, height: s.height))
                cg.restoreGState()
            }
            if let title { drawTitle(title, in: rect, unit: unit, rtl: rtl, cg: cg) }
        }
    }

    /// A picture cropped to fill the card (centred), darkened a little more in the dark, with the
    /// symbol in a small dark disc at the top of the reading side and, on titled tiles, the title
    /// over a shade at the bottom. A card's own label covers its lower part: the shade there runs
    /// into the label's colour.
    nonisolated static func renderArt(_ art: UIImage, category: RegionalCategory, size: CGSize, scale: CGFloat, title: String?, dark: Bool) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, scale)
        format.opaque = true
        let rect = CGRect(origin: .zero, size: size)
        let rtl = CarPlayCategoryLayout.isRightToLeft(Bundle.main.preferredLocalizations.first ?? "en")
        let space = CGColorSpaceCreateDeviceRGB()
        return UIGraphicsImageRenderer(bounds: rect, format: format).image { ctx in
            let cg = ctx.cgContext
            let w = size.width, h = size.height, unit = min(w, h)
            cg.interpolationQuality = .high
            // Aspect fill, centred.
            let fill = max(w / art.size.width, h / art.size.height)
            let drawn = CGSize(width: art.size.width * fill, height: art.size.height * fill)
            // The chart's crown sits left of centre: a narrow card is cropped around it.
            let focus: CGFloat = category.id == "top" ? 0.3 : 0.5
            let x = min(0, max(w - drawn.width, w / 2 - drawn.width * focus))
            art.draw(in: CGRect(x: x, y: (h - drawn.height) / 2, width: drawn.width, height: drawn.height))
            cg.setFillColor(UIColor.black.withAlphaComponent(dark ? 0.26 : 0.1).cgColor)
            cg.fill(rect)
            // The shade at the bottom: into the label's colour on a card, black under a title.
            let shadeColor = title == nil ? (artTint(category.id) ?? .black) : .black
            let from = title == nil ? 0.55 : 0.35
            if let shade = CGGradient(colorsSpace: space, colors: [shadeColor.withAlphaComponent(0).cgColor,
                                                                   shadeColor.withAlphaComponent(title == nil ? 0.9 : 0.78).cgColor] as CFArray,
                                      locations: [0, 1]) {
                cg.drawLinearGradient(shade, start: CGPoint(x: 0, y: h * from), end: CGPoint(x: 0, y: h), options: [.drawsAfterEndLocation])
            }
            // The symbol, small, in a dark disc at the top of the reading side (the chart wears the
            // crown, as in the app: its trend arrow would point down when mirrored).
            let wanted = category.source == .topSongs ? "crown.fill" : CarPlayCategoryLayout.symbol(for: category)
            let symbolName = UIImage(systemName: wanted) == nil ? "music.note" : wanted
            let disc = unit * (title == nil ? 0.24 : 0.22)
            let inset = unit * 0.07
            let discRect = CGRect(x: rtl ? w - inset - disc : inset, y: inset, width: disc, height: disc)
            cg.setFillColor(UIColor.black.withAlphaComponent(0.38).cgColor)
            cg.fillEllipse(in: discRect)
            cg.setStrokeColor(UIColor.white.withAlphaComponent(0.28).cgColor)
            cg.setLineWidth(max(0.5, unit * 0.006))
            cg.strokeEllipse(in: discRect.insetBy(dx: unit * 0.003, dy: unit * 0.003))
            if let glyph = UIImage(systemName: symbolName, withConfiguration: UIImage.SymbolConfiguration(pointSize: disc * 0.42, weight: .semibold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal) {
                let s = glyph.size
                glyph.draw(in: CGRect(x: discRect.midX - s.width / 2, y: discRect.midY - s.height / 2, width: s.width, height: s.height))
            }
            if let title { drawTitle(title, in: rect, unit: unit, rtl: rtl, cg: cg) }
        }
    }

    /// The title at the bottom, on the reading side, as large as two lines allow.
    nonisolated private static func drawTitle(_ title: String, in rect: CGRect, unit: CGFloat, rtl: Bool, cg: CGContext) {
        let inset = unit * 0.1
        let box = CGRect(x: inset, y: rect.height * 0.52, width: rect.width - inset * 2, height: rect.height * 0.52 - inset)
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = rtl ? .right : .left
        paragraph.baseWritingDirection = rtl ? .rightToLeft : .leftToRight
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineHeightMultiple = 0.95
        var pointSize = unit * 0.17
        var attributes: [NSAttributedString.Key: Any] = [:]
        var measured = CGRect.zero
        repeat {
            let font = UIFont(name: "thmanyahsans-Bold", size: pointSize) ?? .systemFont(ofSize: pointSize, weight: .heavy)
            attributes = [.font: font, .foregroundColor: UIColor.white, .paragraphStyle: paragraph]
            measured = (title as NSString).boundingRect(with: CGSize(width: box.width, height: .greatestFiniteMagnitude),
                                                        options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes, context: nil)
            pointSize -= 1
        } while (measured.height > box.height || measured.height > pointSize * 3.4) && pointSize > unit * 0.07
        let drawRect = CGRect(x: box.minX, y: box.maxY - ceil(measured.height), width: box.width, height: ceil(measured.height))
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: unit * 0.008), blur: unit * 0.03, color: UIColor.black.withAlphaComponent(0.3).cgColor)
        (title as NSString).draw(with: drawRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: attributes, context: nil)
        cg.restoreGState()
    }
}

// MARK: In the car

extension CarPlaySceneDelegate {
    var categoryRegion: String { InnerTube.shared.region }
    var categoryLanguage: String { InnerTube.shared.language }

    /// The car's display scale (2 or 3), for drawing at its pixel size.
    var carScale: CGFloat {
        let scale = interfaceController?.carTraitCollection.displayScale ?? 0
        return scale > 0 ? scale : 2
    }

    func regionalCategories() -> [RegionalCategory] { RegionalCatalog.categories(for: categoryRegion) }

    func cacheKey(_ category: RegionalCategory) -> String {
        RegionalCache.key(category, region: categoryRegion, language: categoryLanguage)
    }

    /// Rows of category cards: the first titled "Categories", the rest continuing it untitled.
    func categoryRows(maxRows: Int) -> [CPListImageRowItem] {
        let categories = regionalCategories()
        let perRow = max(1, Int(CPMaximumNumberOfGridImages))
        let rows = CarPlayCategoryLayout.rows(categories, perRow: perRow, maxRows: maxRows)
        return rows.enumerated().map { i, shown in categoryRow(shown, title: i == 0 ? String(localized: "Categories") : nil) }
    }

    private func categoryRow(_ shown: [RegionalCategory], title: String?) -> CPListImageRowItem {
        let size = Self.cardSize
        let elements = shown.map { category in
            CPListImageRowItemCardElement(image: CarPlayCategoryArt.card(category, size: size, scale: carScale),
                                          showsImageFullHeight: true, title: category.title,
                                          subtitle: CarPlayCategoryLayout.subtitle(songCount: RegionalCache.shared.page(cacheKey(category))?.songs.count),
                                          tintColor: CarPlayCategoryArt.tint(for: category.id))
        }
        let row = CPListImageRowItem(text: title, cardElements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            if shown.indices.contains(index) { self?.openCategory(shown[index]) }
            completion()
        }
        // The row's title lists every category.
        row.handler = { [weak self] _, completion in self?.openAllCategories(); completion() }
        return row
    }

    /// The card's image size: the car's full-height card size, else a portrait card.
    static var cardSize: CGSize {
        let size = CPListImageRowItemCardElement.maximumFullHeightImageSize
        return size.width > 0 && size.height > 0 ? size : CGSize(width: 150, height: 190)
    }

    func openAllCategories() {
        let t = CPListTemplate(title: String(localized: "Categories"), sections: [])
        let items = regionalCategories().map { category -> CPListItem in
            let count = RegionalCache.shared.page(cacheKey(category))?.songs.count
            let item = CPListItem(text: category.title, detailText: CarPlayCategoryLayout.subtitle(songCount: count),
                                  image: CarPlayCategoryArt.titled(category, side: 120, scale: carScale))
            item.accessoryType = .disclosureIndicator
            item.handler = { [weak self] _, completion in self?.openCategory(category); completion() }
            if AppArt.category(category.id) != nil {
                let scale = carScale
                Task { [weak item] in
                    let image = await CarPlayCategoryArt.titledWhenReady(category, side: 120, scale: scale)
                    item?.setImage(image)
                }
            }
            return item
        }
        apply([Section(items: items)], to: t)
        push(t)
    }

    /// A category's songs (Play and Shuffle on top), then its playlists, charts and artists as
    /// rows of covers. The cached copy shows at once; a stale one is refreshed when online.
    func openCategory(_ category: RegionalCategory) {
        let t = CPListTemplate(title: category.title, sections: [])
        t.emptyViewTitleVariants = [String(localized: "No songs in this category right now.")]
        fillCategory(t, category)
        push(t)
    }

    private func fillCategory(_ t: CPListTemplate, _ category: RegionalCategory) {
        let region = categoryRegion, language = categoryLanguage
        let cached = RegionalCache.shared.page(cacheKey(category))
        if let cached {
            apply(categorySections(cached, category, in: t), to: t)
        } else {
            apply([Section(items: [loadingItem()])], to: t)
        }
        if let cached, RegionalCache.shared.isFresh(cached, ttl: category.timeToLive) { return }
        Task { [weak self, weak t] in
            let page = try? await RegionalCache.shared.load(category, region: region, language: language)
            guard let self, let t else { return }
            if let page {
                self.apply(self.categorySections(page, category, in: t), to: t)
            } else if cached == nil {
                // Nothing kept and no signal: try again, or play the downloads.
                self.apply([Section(items: self.offlineItems { [weak self, weak t] in
                    if let self, let t { self.fillCategory(t, category) }
                })], to: t)
            }
        }
    }

    func categorySections(_ page: RegionalCategoryPage, _ category: RegionalCategory, in template: CPListTemplate) -> [Section] {
        let thumbnail = CarPlayCategoryArt.titled(category, side: 180, scale: carScale)
        let songPage = SongPage(songs: page.songs, subtitle: CarPlayCategoryLayout.subtitle(songCount: page.songs.count),
                                artwork: nil, thumbnail: thumbnail)
        var sections = songPageSections(songPage, title: category.title, in: template)
        // The covers go between Play/Shuffle and the songs: one row each, so the songs keep the room.
        let rows = page.shelves.filter { !$0.items.isEmpty }.prefix(3).map { Section(items: [coverRow($0)]) }
        let at = sections.count > 1 ? 1 : 0
        sections.insert(contentsOf: rows, at: min(at, sections.count))
        return sections
    }

    /// A shelf as one row of covers: playlists and albums square, artists round.
    private func coverRow(_ shelf: MusicShelf) -> CPListImageRowItem {
        let shown = Array(shelf.items.prefix(Int(CPMaximumNumberOfGridImages)))
        let elements = shown.map {
            CPListImageRowItemImageGridElement(image: CarPlayArtwork.cached($0.artwork) ?? CarPlayArtwork.placeholder,
                                               imageShape: $0.kind == .artist ? .circular : .roundedRectangle,
                                               title: $0.title, accessorySymbolName: nil)
        }
        let row = CPListImageRowItem(text: shelf.title, imageGridElements: elements, allowsMultipleLines: false)
        row.listImageRowHandler = { [weak self] _, index, completion in
            guard let self, shown.indices.contains(index) else { completion(); return }
            let card = shown[index]
            if let song = card.song { self.play([song], at: 0) } else { self.openCollection(card) }
            completion()
        }
        row.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            let t = CPListTemplate(title: shelf.title, sections: [])
            self.apply([Section(items: self.cardItems(shelf.items))], to: t)
            self.push(t)
            completion()
        }
        loadImages(shown.map(\.artwork), into: row)
        return row
    }

    /// Fills the cache for the first categories in the background, so they open at once, show
    /// their song counts and still work later without a signal.
    func warmCategories() {
        // The category pictures, drawn in the background; the rows rebuild when they are ready.
        CarPlayCategoryArt.onArtReady = { [weak self] in self?.refreshCategoryRows() }
        CarPlayCategoryArt.warm(regionalCategories(), cardSize: Self.cardSize, scale: carScale)
        guard NetworkStatus.shared.isOnline else { return }
        let region = categoryRegion, language = categoryLanguage
        let first = Array(regionalCategories().prefix(4))
        Task { [weak self] in
            var loaded = false
            for category in first {
                let key = RegionalCache.key(category, region: region, language: language)
                if let page = RegionalCache.shared.page(key), RegionalCache.shared.isFresh(page, ttl: category.timeToLive) { continue }
                if (try? await RegionalCache.shared.load(category, region: region, language: language)) != nil { loaded = true }
            }
            // Song counts on the cards.
            if loaded { self?.refreshCategoryRows() }
        }
    }
}
