import Foundation
import Testing
import UIKit
@testable import Koda

@Suite struct CarPlayCategoryLayoutTests {
    @Test func rowsKeepWithinTheCarsLimits() {
        let ids = Array(0..<17)
        let rows = CarPlayCategoryLayout.rows(ids, perRow: 8, maxRows: 3)
        #expect(rows == [Array(0..<8), Array(8..<16), [16]])
        #expect(CarPlayCategoryLayout.rows(ids, perRow: 8, maxRows: 1) == [Array(0..<8)])
        #expect(CarPlayCategoryLayout.rows(ids, perRow: 8, maxRows: 2).flatMap { $0 }.count == 16)
        #expect(CarPlayCategoryLayout.rows([Int](), perRow: 8, maxRows: 3).isEmpty)
        #expect(CarPlayCategoryLayout.rows(ids, perRow: 0, maxRows: 3).isEmpty)
    }

    @Test func saudiCardsLeadWithTheChartAndKhaleeji() {
        let categories = RegionalCatalog.categories(for: "SA")
        let home = CarPlayCategoryLayout.home(categories, limit: 8)
        #expect(home.map(\.id) == ["top", "trending", "khaleeji", "new", "shilat", "arabic", "egyptian", "levant"])
        let rows = CarPlayCategoryLayout.rows(categories, perRow: 8, maxRows: 3)
        // Every category of the region fits in the three rows on Explore.
        #expect(rows.flatMap { $0 }.map(\.id) == categories.map(\.id))
    }

    @Test func everyRegionalCategoryHasItsOwnColours() {
        var ids = Set<String>()
        for region in ["SA", "EG", "LB", "IQ", "MA", "YE", "SD", "US", "IN", "KR", "MX", "NG"] {
            ids.formUnion(RegionalCatalog.categories(for: region).map(\.id))
        }
        for id in ids {
            #expect(CarPlayCategoryLayout.palettes[id] != nil, "no colours for \(id)")
        }
        // Neighbouring cards on the Saudi Home row are told apart by colour.
        let first = CarPlayCategoryLayout.home(RegionalCatalog.categories(for: "SA"), limit: 8).map { CarPlayCategoryLayout.palette(for: $0.id).0 }
        #expect(Set(first).count == first.count)
    }

    @Test func unknownCategoriesGetAStableColour() {
        let a = CarPlayCategoryLayout.palette(for: "somethingNew")
        #expect(a == CarPlayCategoryLayout.palette(for: "somethingNew"))
        #expect(a != CarPlayCategoryLayout.palette(for: "somethingElse"))
        #expect(CarPlayCategoryLayout.rgb(hue: 0, saturation: 1, brightness: 1) == 0xFF0000)
        #expect(CarPlayCategoryLayout.rgb(hue: 1.0 / 3, saturation: 1, brightness: 1) == 0x00FF00)
    }

    @Test func subtitleAndSignature() {
        #expect(CarPlayCategoryLayout.subtitle(songCount: nil) == nil)
        #expect(CarPlayCategoryLayout.subtitle(songCount: 0) == nil)
        #expect(CarPlayCategoryLayout.subtitle(songCount: 42) != nil)
        #expect(CarPlayCategoryLayout.signature(region: "sa", language: "ar") == CarPlayCategoryLayout.signature(region: "SA", language: "ar"))
        #expect(CarPlayCategoryLayout.signature(region: "SA", language: "ar") != CarPlayCategoryLayout.signature(region: "EG", language: "ar"))
        #expect(CarPlayCategoryLayout.isRightToLeft("ar"))
        #expect(!CarPlayCategoryLayout.isRightToLeft("en"))
    }
}

@MainActor
@Suite struct CarPlayCategoryArtTests {
    @Test func cardsAreDrawnAtTheCarsScale() {
        let category = RegionalCatalog.categories(for: "SA").first { $0.id == "khaleeji" }!
        let card = CarPlayCategoryArt.card(category, size: CGSize(width: 150, height: 190), scale: 3)
        #expect(card.size == CGSize(width: 150, height: 190))
        #expect(card.scale == 3)
        let tile = CarPlayCategoryArt.titled(category, side: 120, scale: 2)
        #expect(tile.size == CGSize(width: 120, height: 120))
        // Light and dark renderings differ.
        let light = CarPlayCategoryArt.render(category, size: CGSize(width: 60, height: 60), scale: 1, title: nil, dark: false)
        let dark = CarPlayCategoryArt.render(category, size: CGSize(width: 60, height: 60), scale: 1, title: nil, dark: true)
        #expect(light.pngData() != dark.pngData())
    }

    @Test func sharedThumbnailAndCarCover() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        defer { try? FileManager.default.removeItem(at: url) }
        let tile = CarPlayArtwork.tile(symbol: "car.fill", colors: [.systemIndigo, .systemTeal])
        try #require(tile.pngData()).write(to: url)
        let loader = ArtworkLoader.shared
        let size = CGSize(width: 128, height: 128)
        async let first = loader.image(url, filling: size)
        async let second = loader.image(url, filling: size)
        let (a, b) = await (first, second)
        #expect(a != nil && a === b)
        let cover = await CarPlayArtwork.image(url)
        let car = try #require(cover)
        #expect(car.size.width * car.scale <= 300)
        #expect(CarPlayArtwork.cached(url) === car)
    }

    /// Writes every card of a few regions as PNGs, to look at: run with
    /// `TEST_RUNNER_CARPLAY_ART_DIR=/some/dir xcodebuild test …`.
    @Test func exportsCardsWhenAsked() throws {
        guard let dir = ProcessInfo.processInfo.environment["CARPLAY_ART_DIR"] else { return }
        let folder = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for region in ["SA", "EG", "US"] {
            for category in RegionalCatalog.categories(for: region) {
                for dark in [false, true] {
                    let suffix = dark ? "dark" : "light"
                    let card = CarPlayCategoryArt.render(category, size: CGSize(width: 150, height: 190), scale: 2, title: nil, dark: dark)
                    try card.pngData()?.write(to: folder.appendingPathComponent("\(region)-\(category.id)-card-\(suffix).png"))
                    let tile = CarPlayCategoryArt.render(category, size: CGSize(width: 180, height: 180), scale: 2, title: category.title, dark: dark)
                    try tile.pngData()?.write(to: folder.appendingPathComponent("\(region)-\(category.id)-tile-\(suffix).png"))
                }
            }
        }
        let strip = UIGraphicsImageRenderer(size: CGSize(width: 654, height: 174)).image { context in
            UIColor(white: 0.055, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 654, height: 174))
            let samples: [(String, UIColor)] = [("heart.fill", .systemPink), ("moon.stars.fill", .systemIndigo),
                                                  ("arrow.down.circle.fill", .systemTeal), ("car.fill", .systemOrange)]
            for (index, sample) in samples.enumerated() {
                let rect = CGRect(x: 12 + index * 160, y: 12, width: 150, height: 150)
                context.cgContext.saveGState()
                UIBezierPath(roundedRect: rect, cornerRadius: 20).addClip()
                CarPlayArtwork.tile(symbol: sample.0, colors: CarPlayArtwork.shades(sample.1)).draw(in: rect)
                context.cgContext.restoreGState()
            }
        }
        try strip.pngData()?.write(to: folder.appendingPathComponent("drive.png"))
        let mix = CarPlayArtwork.tile(symbol: "car.fill", colors: CarPlayArtwork.shades(.systemTeal))
        try mix.pngData()?.write(to: folder.appendingPathComponent("mix-tile.png"))
    }
}

@Suite struct CarPlayCategorySymbolTests {
    @Test func cardsInARegionNeverShareASymbol() {
        for region in ["SA", "EG", "IQ"] {
            let symbols = RegionalCatalog.categories(for: region).prefix(16).map(CarPlayCategoryLayout.symbol(for:))
            #expect(Set(symbols).count == symbols.count, "\(region): \(symbols)")
        }
    }
}
