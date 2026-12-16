import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Koda

@Suite struct LyricSelectionTests {
    @Test func picksAndUnpicks() {
        var s = LyricSelection()
        #expect(s.isEmpty)
        #expect(s.toggle(3) == .added)
        #expect(s.toggle(1) == .added)
        #expect(s.contains(3) && s.contains(1))
        #expect(s.toggle(3) == .removed)
        #expect(!s.contains(3))
        #expect(s.count == 1)
    }

    @Test func refusesASeventhLine() {
        var s = LyricSelection()
        for i in 0..<LyricSelection.limit { #expect(s.toggle(i) == .added) }
        #expect(s.toggle(10) == .refused)
        #expect(s.count == 6)
        // Un-picking one makes room again.
        #expect(s.toggle(0) == .removed)
        #expect(s.toggle(10) == .added)
    }

    @Test func linesComeInTheSongsOrder() {
        let all = ["a", "b", "c", "d", "e"]
        var s = LyricSelection(initial: 3)
        s.toggle(0)
        s.toggle(4)
        #expect(s.lines(from: all) == ["a", "d", "e"])
        // Out-of-range indices (lyrics changed) are dropped, not a crash.
        s.toggle(9)
        #expect(s.lines(from: all) == ["a", "d", "e"])
    }

    @Test func neighboursJoin() {
        var s = LyricSelection()
        s.toggle(2); s.toggle(3); s.toggle(5)
        #expect(s.joinsNext(2) && s.joinsPrevious(3))
        #expect(!s.joinsNext(3) && !s.joinsPrevious(5) && !s.joinsNext(5))
        #expect(!s.joinsPrevious(4))
    }

    @Test func requestSkipsBlankLinesAndCarriesTheTappedLine() {
        let song = Song(id: "x", title: "T", artist: "A")
        let raw = ["", "First line", "♪", "  ", "يا ليل", "(Yes)I said it"]
        let request = LyricsShareRequest.make(song: song, rawLines: raw, tapped: 4)
        #expect(request.lines == ["First line", "يا ليل", "(Yes) I said it"])
        #expect(request.initialLine == 1)
        // A tap on a blank line picks nothing.
        #expect(LyricsShareRequest.make(song: song, rawLines: raw, tapped: 2).initialLine == nil)
        #expect(LyricsShareRequest.spaced("word(oh)") == "word (oh)")
    }

    @Test func cardDirectionFollowsTheLyrics() {
        #expect(LyricCard.direction(for: ["على ضوء القمر", "نمشي سوا"]) == .rightToLeft)
        #expect(LyricCard.direction(for: ["Under the moon", "we walk"]) == .leftToRight)
        #expect(LyricCard.direction(for: []) == .leftToRight)
    }

    @Test func sixColourwaysFromAnyCover() {
        #expect(LyricCardPalette.palettes(seed: .systemTeal).count == 6)
        #expect(LyricCardPalette.palettes(seed: .gray).count == 6)
    }
}

/// Renders sample cards to PNGs to look at: KODA_CARD_DIR, else the test's temporary directory.
@MainActor
@Suite struct LyricCardRenderTests {
    private func cover() -> UIImage {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 300, height: 300), format: format).image { ctx in
            let colors = [UIColor(red: 0.85, green: 0.35, blue: 0.2, alpha: 1).cgColor, UIColor(red: 0.3, green: 0.1, blue: 0.45, alpha: 1).cgColor]
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 300, y: 300), options: [])
            UIColor.white.withAlphaComponent(0.8).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 90, y: 90, width: 120, height: 120))
        }
    }

    @Test func rendersArabicAndEnglishCards() throws {
        let dir = ProcessInfo.processInfo.environment["KODA_CARD_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.temporaryDirectory.appending(path: "lyric-cards", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let art = cover()
        let palettes = LyricCardPalette.palettes(seed: LyricCardPalette.seed(from: art) ?? .systemPurple)
        let arabic = ["على ضوء القمر نمشي سوا", "والقلب يغنّي من غير كلام", "وتبقى الليالي شاهدة علينا"]
        let english = ["We drove until the city lights went quiet", "and every song felt like it knew our names"]
        var written: [String] = []
        for (name, lines, title, artist) in [("ar", arabic, "ليل الرياض", "فنان تجريبي"), ("en", english, "Night Drive", "Test Artist")] {
            for (i, style) in LyricCardStyle.allCases.enumerated() {
                for aspect in LyricCardAspect.allCases {
                    let card = LyricCard(title: title, artist: artist, cover: art, lines: lines, style: style,
                                         palette: palettes[i % palettes.count], aspect: aspect)
                    let image = try #require(LyricCardRenderer.render(card))
                    #expect(image.size.width * image.scale == 1080)
                    let file = dir.appendingPathComponent("card-\(name)-\(style.rawValue)-\(aspect.rawValue).png")
                    let data = try #require(image.pngData())
                    if (try? data.write(to: file)) == nil {
                        let fallback = FileManager.default.temporaryDirectory.appendingPathComponent(file.lastPathComponent)
                        try data.write(to: fallback)
                        written.append(fallback.path)
                    } else {
                        written.append(file.path)
                    }
                }
            }
        }
        print("LYRIC CARDS:", written.joined(separator: "\n"))
    }
}

/// Incognito: the guards at the write paths. Each test restores the switch it found.
@MainActor
@Suite(.serialized) struct IncognitoTests {
    private func withIncognito(_ on: Bool, _ body: () throws -> Void) rethrows {
        let was = IncognitoMode.shared.enabled
        IncognitoMode.shared.enabled = on
        defer { IncognitoMode.shared.enabled = was }
        try body()
    }

    @Test func persistsAndFailsClosed() {
        let defaults = UserDefaults(suiteName: "incognito-test-\(UUID().uuidString)")!
        let mode = IncognitoMode(defaults: defaults)
        #expect(mode.enabled == false)
        mode.enabled = true
        // A fresh launch (a new instance on the same defaults) is still incognito.
        #expect(IncognitoMode(defaults: defaults).enabled == true)
        mode.enabled = false
        #expect(IncognitoMode(defaults: defaults).enabled == false)
    }

    @Test func affinityLearnsNothing() {
        withIncognito(true) {
            let store = AffinityStore.shared
            let song = Song(id: "incognito-affinity-\(UUID().uuidString)", title: "T", artist: "Incognito Artist")
            let before = store.learnedSongCount
            store.record(.skipped, for: song)
            store.record(.completed, for: song)
            #expect(store.learnedSongCount == before)
        }
    }

    @Test func openingAVideoLeavesNoHistory() {
        withIncognito(true) {
            let library = LibraryStore.shared
            let id = "incognitoTst"
            let model = VideoPlayerModel.shared
            model.open(Video(id: id, title: "Incognito test", channel: "Channel"))
            #expect(!library.data.videoHistory.contains { $0.video.id == id })
            model.saveProgress()
            model.close()
            #expect(!library.data.videoHistory.contains { $0.video.id == id })
        }
    }

    @Test func listenBrainzStopsWhileIncognito() {
        withIncognito(true) {
            // Sampling with incognito on never announces or queues anything.
            let lb = ListenBrainzScrobbler.shared
            let pending = lb.pendingCount
            for _ in 0..<3 { lb.sample() }
            #expect(lb.pendingCount == pending)
        }
    }
}
