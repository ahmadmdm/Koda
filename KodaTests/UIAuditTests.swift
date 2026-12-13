import Foundation
import SwiftUI
import Testing
import Translation
import UIKit
@testable import Koda

/// Lyrics translation: each new song's lines have to start `.translationTask` again.
@Suite struct LyricsTranslationRestartTests {
    private let arabic = Locale.Language(identifier: "ar")

    @Test func firstSongGetsAConfiguration() {
        let config = LyricsTranslation.configuration(after: nil, target: arabic)
        #expect(config.target == arabic)
    }

    /// The old code set nil and then a fresh configuration in the same update: that fresh one equals the
    /// one in use, so SwiftUI saw no change and the second song was never translated.
    @Test func aFreshConfigurationIsNoChange() {
        let inUse = TranslationSession.Configuration(source: nil, target: arabic)
        #expect(TranslationSession.Configuration(source: nil, target: arabic) == inUse)
    }

    @Test func nextSongChangesTheConfiguration() {
        let first = LyricsTranslation.configuration(after: nil, target: arabic)
        let second = LyricsTranslation.configuration(after: first, target: arabic)
        let third = LyricsTranslation.configuration(after: second, target: arabic)
        #expect(second != first)
        #expect(third != second)
        #expect(second.target == arabic)
    }

    @Test func anotherLanguageStartsOver() {
        let first = LyricsTranslation.configuration(after: nil, target: arabic)
        let english = Locale.Language(identifier: "en")
        let next = LyricsTranslation.configuration(after: first, target: english)
        #expect(next.target == english)
        #expect(next != first)
    }
}

/// The clip splitter's fallback length, read from YouTube's duration text.
@Suite struct ClipTimeParsingTests {
    @Test func readsLengths() {
        #expect(parseClipTime("12:34") == 754)
        #expect(parseClipTime("1:02:03") == 3723)
        #expect(parseClipTime("45") == 45)
        #expect(parseClipTime(" 4 : 05 ") == 245)
    }

    /// "999999999999999999:00" overflowed `Int * 60` and trapped.
    @Test func hugeFieldsAreRefusedNotOverflowed() {
        #expect(parseClipTime("999999999999999999:00") == nil)
        #expect(parseClipTime("9223372036854775807:59:59") == nil)
        #expect(parseClipTime("300:00:00") == nil)
    }

    @Test func notALength() {
        #expect(parseClipTime(nil) == nil)
        #expect(parseClipTime("") == nil)
        #expect(parseClipTime("-5:00") == nil)
        #expect(parseClipTime("1:2:3:4") == nil)
        #expect(parseClipTime("LIVE") == nil)
        #expect(parseClipTime("3:xx") == nil)
    }
}

/// The custom player editor draws its handles and outlines over a canvas whose blocks sit at absolute,
/// left-to-right positions. In Arabic the layer above has to stay left to right too.
@MainActor
@Suite struct EditorCanvasDirectionTests {
    /// The red marker's horizontal extent in the rendered image.
    private func redColumns(_ view: some View, size: CGSize) throws -> ClosedRange<Int> {
        let renderer = ImageRenderer(content: view)
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(size)
        let cg = try #require(renderer.cgImage)
        let w = cg.width, h = cg.height
        let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let pixels = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        var minX = Int.max, maxX = -1
        for y in 0..<h {
            for x in 0..<w {
                let p = pixels + (y * w + x) * 4
                if p[0] > 200 && p[1] < 60 && p[2] < 60 { minX = min(minX, x); maxX = max(maxX, x) }
            }
        }
        try #require(maxX >= 0, "the marker was not drawn")
        return minX...maxX
    }

    private func editor(direction: LayoutDirection) -> some View {
        let model = LayoutEditorModel(request: LayoutEditorRequest(layout: PlayerLayout(name: "", background: .solid), isNew: true))
        model.screen = CGSize(width: 100, height: 200)
        model.insets = AreaInsets()
        // A handle 20 points in from the left edge, as the editing layer places one over its block.
        return EditorCanvasFrame(model: model, layout: model.layout) { _ in
            ZStack(alignment: .topLeading) {
                Color.clear
                Color(red: 1, green: 0, blue: 0).frame(width: 10, height: 10).offset(x: 20, y: 100)
            }
            .frame(width: 100, height: 200, alignment: .topLeading)
        }
        .frame(width: 100, height: 200)
        .environment(MusicPlayer.shared)
        .environment(ArtworkTint.shared)
        .environment(\.layoutDirection, direction)
    }

    @Test func handlesStayOverTheirBlocksInArabic() throws {
        let size = CGSize(width: 100, height: 200)
        let ltr = try redColumns(editor(direction: .leftToRight), size: size)
        let rtl = try redColumns(editor(direction: .rightToLeft), size: size)
        // On the left in both: mirrored, it was drawn about 70 points in from the left.
        #expect(ltr.upperBound < 50)
        #expect(rtl == ltr)
    }
}
