import SwiftUI
import CoreImage
import Observation

/// The dominant colour of the current artwork, used by the "From Artwork"
/// palette and the ambient player backgrounds.
@MainActor
@Observable
final class ArtworkTint {
    static let shared = ArtworkTint()
    var color: Color?
    var colors: [Color] = []
    /// Three or four of the cover's own main colours (most present first), for the living player background.
    var palette: [PaletteColor] = []
    var image: UIImage?

    /// Made on first use, off the main thread: creating it at launch cost 10–25 ms before the first frame.
    nonisolated private static let context = CIContext(options: [.workingColorSpace: NSNull()])

    func update(from url: URL?) async {
        // The same download and decode as the Now Playing artwork, which asks for this cover too.
        // The caller's `.task(id:)` is cancelled when the song changes: a cover that arrives late must
        // not replace the next song's colours.
        guard let url else {
            // The next song has no cover (an imported file, a broken URL): the old colour is not its own.
            clear()
            return
        }
        guard let image = await ArtworkLoader.shared.fullImage(url), !Task.isCancelled else {
            if !Task.isCancelled { clear() }
            return
        }
        self.image = image
        let (extracted, main) = await Task.detached(priority: .utility) {
            (Self.extract(image, context: Self.context), Self.palette(of: image))
        }.value
        guard !Task.isCancelled else { return }
        withAnimation(.easeInOut(duration: 0.6)) {
            colors = extracted
            color = extracted.first
            palette = main
        }
    }

    private func clear() {
        guard image != nil || !colors.isEmpty || color != nil || !palette.isEmpty else { return }
        image = nil
        colors = []
        color = nil
        palette = []
    }

    nonisolated private static func extract(_ image: UIImage, context: CIContext) -> [Color] {
        guard let ci = CIImage(image: image) else { return [] }
        let extent = ci.extent
        // Average of the whole image and of four quadrants: a cheap palette.
        let regions = [extent,
                       CGRect(x: extent.minX, y: extent.midY, width: extent.width / 2, height: extent.height / 2),
                       CGRect(x: extent.midX, y: extent.minY, width: extent.width / 2, height: extent.height / 2),
                       CGRect(x: extent.minX, y: extent.minY, width: extent.width / 2, height: extent.height / 2)]
        return regions.compactMap { rect -> Color? in
            guard let filter = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: rect)]),
                  let output = filter.outputImage else { return nil }
            var px = [UInt8](repeating: 0, count: 4)
            context.render(output, toBitmap: &px, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1).getHue(&h, saturation: &s, brightness: &b, alpha: &a)
            // Keep it vivid enough to read as an accent.
            return Color(hue: Double(h), saturation: Double(max(s, 0.45)), brightness: Double(min(max(b, 0.55), 0.85)))
        }
    }

    /// The cover drawn small (24×24) and read back, then grouped into colours.
    nonisolated static func palette(of image: UIImage) -> [PaletteColor] {
        guard let cg = image.cgImage else { return [] }
        let side = 24
        var px = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = px.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? palette(rgba: px, maxColors: 4) : []
    }

    /// The main colours of RGBA pixels: pixels are grouped by hue (12 groups, plus one for greys), each
    /// group's average is a candidate, and the biggest groups win, weighted towards colourful ones so a
    /// small vivid area still shows. Groups next to one already chosen with a close colour are skipped.
    /// Pure, for the tests.
    nonisolated static func palette(rgba px: [UInt8], maxColors: Int = 4) -> [PaletteColor] {
        struct Bucket { var r = 0.0, g = 0.0, b = 0.0, n = 0.0, sat = 0.0 }
        var buckets = [Bucket](repeating: Bucket(), count: 13)
        var i = 0
        while i + 3 < px.count {
            let a = Double(px[i + 3]) / 255
            if a > 0.5 {
                let r = Double(px[i]) / 255 / a, g = Double(px[i + 1]) / 255 / a, b = Double(px[i + 2]) / 255 / a
                let hsb = PaletteColor(r: r, g: g, b: b).hsb
                let index = hsb.s < 0.18 || hsb.b < 0.12 ? 12 : min(11, Int(hsb.h * 12))
                buckets[index].r += r; buckets[index].g += g; buckets[index].b += b
                buckets[index].n += 1; buckets[index].sat += hsb.s
            }
            i += 4
        }
        let total = max(1, buckets.reduce(0) { $0 + $1.n })
        let ranked = buckets.enumerated()
            .filter { $0.element.n / total >= 0.02 }
            .map { (index: $0.offset, color: PaletteColor(r: $0.element.r / $0.element.n, g: $0.element.g / $0.element.n, b: $0.element.b / $0.element.n),
                    score: $0.element.n / total * (0.35 + $0.element.sat / $0.element.n)) }
            .sorted { $0.score > $1.score }
        var chosen: [PaletteColor] = []
        for candidate in ranked where chosen.count < maxColors {
            if chosen.allSatisfy({ $0.distance(to: candidate.color) > 0.12 }) { chosen.append(candidate.color) }
        }
        // One colour (a plain cover): add darker and lighter tones of it, so the background still moves.
        if chosen.count == 1, let only = chosen.first {
            chosen.append(only.scaled(brightness: 0.6))
            chosen.append(only.scaled(brightness: 1.3))
        }
        return chosen
    }
}

/// A colour as plain numbers (0…1), so it can be compared and mixed off the main thread and in tests.
nonisolated struct PaletteColor: Equatable, Sendable {
    var r: Double, g: Double, b: Double

    init(r: Double, g: Double, b: Double) {
        self.r = min(max(r, 0), 1); self.g = min(max(g, 0), 1); self.b = min(max(b, 0), 1)
    }

    var hsb: (h: Double, s: Double, b: Double) {
        let maxC = max(r, g, b), minC = min(r, g, b), delta = maxC - minC
        var h = 0.0
        if delta > 0 {
            if maxC == r { h = ((g - b) / delta).truncatingRemainder(dividingBy: 6) }
            else if maxC == g { h = (b - r) / delta + 2 }
            else { h = (r - g) / delta + 4 }
            h /= 6
            if h < 0 { h += 1 }
        }
        return (h, maxC == 0 ? 0 : delta / maxC, maxC)
    }

    func distance(to other: PaletteColor) -> Double {
        ((r - other.r) * (r - other.r) + (g - other.g) * (g - other.g) + (b - other.b) * (b - other.b)).squareRoot()
    }

    func scaled(brightness k: Double) -> PaletteColor { PaletteColor(r: r * k, g: g * k, b: b * k) }

    /// Mixed towards `other` by `t` (0 = self, 1 = other).
    func mixed(with other: PaletteColor, by t: Double) -> PaletteColor {
        let t = min(max(t, 0), 1)
        return PaletteColor(r: r + (other.r - r) * t, g: g + (other.g - g) * t, b: b + (other.b - b) * t)
    }

    /// Tuned for the background: deep in dark mode, soft and light in light mode, never grey-dull.
    func forBackground(dark: Bool) -> PaletteColor {
        let (h, s, v) = hsb
        let sat = min(max(s, 0.3), 0.85)
        let value = dark ? min(max(v * 0.6, 0.18), 0.45) : min(max(v, 0.75), 0.95)
        let tuned = PaletteColor(hue: h, saturation: dark ? sat : sat * 0.7, brightness: value)
        return tuned
    }

    init(hue h: Double, saturation s: Double, brightness v: Double) {
        let i = Int(h * 6) % 6, f = h * 6 - Double(Int(h * 6))
        let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
        switch i {
        case 0: self.init(r: v, g: t, b: p)
        case 1: self.init(r: q, g: v, b: p)
        case 2: self.init(r: p, g: v, b: t)
        case 3: self.init(r: p, g: q, b: v)
        case 4: self.init(r: t, g: p, b: v)
        default: self.init(r: v, g: p, b: q)
        }
    }

    var color: Color { Color(red: r, green: g, blue: b) }
}
