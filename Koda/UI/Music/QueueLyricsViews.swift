import SwiftUI
@preconcurrency import Translation

struct QueueView: View {
    /// True when the queue is its own sheet, so the playlist sheet has to be presented from here.
    var presentsAddToPlaylist = false
    @Environment(MusicPlayer.self) private var player
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var player = player
        NavigationStack {
            List {
                if let current = player.current {
                    Section("Now Playing") {
                        SongRow(song: current) {}
                    }
                }
                Section {
                    // By position: a queue started from a playlist can hold the same song twice.
                    ForEach(Array(player.upNext.enumerated()), id: \.offset) { i, song in
                        SongRow(song: song) { player.jump(toUpNext: i) }
                    }
                    .onMove { player.move(from: $0, to: $1) }
                    .onDelete { player.removeFromUpNext(at: $0) }
                } header: {
                    HStack {
                        Text("Up Next")
                        Spacer()
                        Toggle(isOn: $player.radioEnabled) { Label("Autoplay radio", systemImage: "infinity") }
                            .toggleStyle(.button).tonalButton().controlSize(.small)
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .m3ListBackground()
            .scrollContentBackground(.hidden)
            .environment(\.editMode, .constant(.active))
            .addToPlaylistPresenter(isActive: presentsAddToPlaylist)
            .navigationTitle("Queue")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Save", systemImage: "square.and.arrow.down") {
                        app.addToPlaylist = [player.current].compactMap { $0 } + player.upNext
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear", systemImage: "trash") { player.clearUpNext() }
                }
            }
        }
    }
}

struct LyricsPanel: View {
    @Environment(MusicPlayer.self) private var player
    @Environment(\.layoutDirection) private var layoutDirection
    @AppStorage("lyricsOffset") private var offset: Double = 0
    @AppStorage("lyricsSize") private var size: Double = 28
    @AppStorage("lyricsKaraoke") private var karaoke = true
    @AppStorage("lyricsTranslate") private var translate = false
    @State private var lyrics: Lyrics?
    @State private var loading = true
    @State private var translations: [Int: String] = [:]
    @State private var translationConfig: TranslationSession.Configuration?
    @State private var translationError: String?
    /// The line being sung, set by `LyricsClock`, so the lyrics redraw when it changes rather than on
    /// every one of the player's four time updates a second.
    @State private var active = -1
    /// Set to open the lyric card screen ("Share lyrics").
    @State private var shareRequest: LyricsShareRequest?

    var body: some View {
        Group {
            if loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let lyrics, lyrics.isSynced {
                synced(lyrics.synced, source: lyrics.source)
            } else if let plain = lyrics?.plain {
                ScrollView {
                    Text(plain).font(KodaFont.text(size * 0.75, .bold, .body))
                        // Arabic needs room above and below the line for its dots and marks.
                        .lineSpacing(size * 0.3)
                        .padding(.horizontal, 26).padding(.vertical, Spacing.xl)
                        .multilineTextAlignment(alignment(for: plain))
                        .frame(maxWidth: .infinity, alignment: alignment(for: plain) == .leading ? .leading : .trailing)
                    Text("Lyrics from \(lyrics?.source ?? "")").font(KodaFont.caption).foregroundStyle(.secondary).padding(.bottom, Spacing.xxl)
                }
                .lyricsEdgeFade()
                .overlay(alignment: .topTrailing) {
                    Button { share(tapped: nil) } label: {
                        Image(systemName: "quote.bubble").frame(width: 40, height: 40)
                    }
                    .glassIconButton()
                    .accessibilityLabel("Share lyrics")
                    .padding(.trailing, 16)
                }
            } else {
                EmptyState("No lyrics", systemImage: "quote.bubble", description: Text("No provider has lyrics for this song yet."))
            }
        }
        .frame(maxHeight: .infinity)
        .sheet(item: $shareRequest) { request in
            LyricsShareSheet(request: request)
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: shareRequest?.id) { _, new in new != nil }
        .task(id: player.current?.id) {
            translations = [:]
            translationError = nil
            guard let song = player.current else { lyrics = nil; loading = false; return }
            loading = true
            let found = await LyricsService.lyrics(for: song, duration: player.duration > 0 ? player.duration : nil)
            // The song changed while this was loading: the newer task shows its own lyrics.
            guard !Task.isCancelled else { return }
            lyrics = found
            loading = false
            requestTranslationIfNeeded()
        }
        .translationTask(translationConfig) { session in
            guard translate, let synced = lyrics?.synced, !synced.isEmpty else { return }
            translationError = nil
            do {
                let found = try await Self.translate(session, lines: synced)
                // The next song's lyrics came in while this ran: these lines are the old song's, and
                // keyed by line number they would show under the new song's lines.
                guard lyrics?.synced == synced else { return }
                translations = found
            } catch {
                guard lyrics?.synced == synced else { return }
                // A missing language pack or a failed request: keep the original lyrics readable.
                translationError = error.localizedDescription
            }
        }
        .onChange(of: translate) { _, on in
            translations = [:]
            translationError = nil
            translationConfig = on ? TranslationSession.Configuration(source: nil, target: targetLanguage) : nil
        }
    }

    nonisolated private static func translate(_ session: sending TranslationSession,
                                             lines: [LyricLine]) async throws -> [Int: String] {
        let requests = lines.map {
            TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.id))
        }
        let responses = try await session.translations(from: requests)
        var found: [Int: String] = [:]
        for response in responses {
            if let id = response.clientIdentifier.flatMap(Int.init) { found[id] = response.targetText }
        }
        return found
    }

    private var targetLanguage: Locale.Language {
        Locale.Language(identifier: Bundle.main.preferredLocalizations.first == "ar" ? "ar" : "en")
    }

    private func requestTranslationIfNeeded() {
        // Whatever arrived for the previous song's lines while these loaded is not for these.
        translations = [:]
        guard translate, lyrics?.isSynced == true else { return }
        translationConfig = LyricsTranslation.configuration(after: translationConfig, target: targetLanguage)
    }

    /// Opens "Share lyrics" with the lines shown now, `tapped` (an index into the synced lines) picked.
    private func share(tapped: Int?) {
        guard let song = player.current, let lyrics else { return }
        let raw = lyrics.isSynced ? lyrics.synced.map(\.text) : (lyrics.plain ?? "").components(separatedBy: .newlines)
        let request = LyricsShareRequest.make(song: song, rawLines: raw, tapped: tapped)
        guard !request.lines.isEmpty else { return }
        shareRequest = request
    }

    private func alignment(for text: String) -> TextAlignment {
        text.isRightToLeft == (layoutDirection == .rightToLeft) ? .leading : .trailing
    }

    private func synced(_ lines: [LyricLine], source: String) -> some View {
        let active = self.active
        return ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    Color.clear.frame(height: 120)
                    ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                        VStack(alignment: alignment(for: line.text) == .leading ? .leading : .trailing, spacing: 4) {
                            if line.id == active, karaoke {
                                KaraokeLine(text: line.text, words: line.words, start: line.time,
                                            end: index + 1 < lines.count ? lines[index + 1].time : line.time + 8,
                                            offset: offset, size: size, alignment: alignment(for: line.text))
                            } else {
                                Text(line.text.isEmpty ? "♪" : line.text)
                                    .font(KodaFont.text(size, .bold, .body))
                                    .lineSpacing(size * 0.2)
                                    .multilineTextAlignment(alignment(for: line.text))
                                    .foregroundStyle(line.id == active ? .primary : .secondary)
                            }
                            // Background vocals: a smaller line under the main one, lit by their own timing.
                            if !line.backgroundText.isEmpty {
                                if line.id == active, karaoke, !line.background.isEmpty {
                                    KaraokeLine(text: line.backgroundText, words: line.background,
                                                start: line.background[0].time, end: line.background.last?.end ?? line.time,
                                                offset: offset, size: size * 0.62, alignment: alignment(for: line.backgroundText))
                                        .opacity(0.85)
                                } else {
                                    Text(line.backgroundText)
                                        .font(KodaFont.text(size * 0.62, .bold, .body))
                                        .multilineTextAlignment(alignment(for: line.backgroundText))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if translate, let translated = translations[line.id], !translated.isEmpty {
                                Text(translated)
                                    .font(KodaFont.text(max(12, size * 0.55), .regular, .body))
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(alignment(for: translated))
                                    .transition(.opacity)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: alignment(for: line.text) == .leading ? .leading : .trailing)
                        .opacity(line.id == active ? 1 : (line.id < active ? 0.45 : 0.6))
                        .scaleEffect(line.id == active ? 1.0 : 0.96, anchor: .center)
                        .blur(radius: abs(line.id - active) > 2 ? 0.6 : 0)
                        .animation(.spring(duration: 0.4), value: active)
                        .id(line.id)
                        .onTapGesture { player.seek(to: line.time - offset) }
                        // Long press: "Share lyrics" with this line picked.
                        .onLongPressGesture(minimumDuration: 0.45) { share(tapped: index) }
                        .accessibilityAction(named: Text("Share lyrics")) { share(tapped: index) }
                    }
                    Text("Lyrics from \(source)").font(KodaFont.caption).foregroundStyle(.secondary)
                    Color.clear.frame(height: 200)
                }
                .padding(.horizontal, 26)
            }
            .lyricsEdgeFade()
            .onChange(of: active) { _, new in
                withAnimation(.smooth(duration: 0.5)) { proxy.scrollTo(new, anchor: UnitPoint(x: 0, y: 0.3)) }
            }
            .background { LyricsClock(lines: lines, offset: offset, active: $active) }
            .overlay(alignment: .topTrailing) {
                Menu {
                    Section("Timing") {
                        Button("Earlier 0.5s", systemImage: "minus") { offset -= 0.5 }
                        Button("Later 0.5s", systemImage: "plus") { offset += 0.5 }
                        Button("Reset (\(LocaleDigits.localize(String(format: "%+.1f", offset)))s)") { offset = 0 }
                    }
                    Section("Size") {
                        Button("Larger", systemImage: "textformat.size.larger") { size = min(size + 2, 44) }
                        Button("Smaller", systemImage: "textformat.size.smaller") { size = max(size - 2, 18) }
                    }
                    Section("Words") {
                        Toggle("Karaoke words", isOn: $karaoke)
                    }
                    Section {
                        Button("Share lyrics", systemImage: "quote.bubble") { share(tapped: active >= 0 ? active : nil) }
                    }
                    Section("Translation") {
                        Toggle("Translate lyrics", isOn: $translate)
                        if let translationError {
                            Text(translationError).font(KodaFont.caption).foregroundStyle(.secondary)
                        }
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3").frame(width: 40, height: 40)
                }
                .glassIconButton()
                .accessibilityLabel("Lyrics Options")
                .padding(.trailing, 16)
            }
        }
    }
}

/// Starting a lyrics translation again for the song now playing.
nonisolated enum LyricsTranslation {
    /// The configuration that makes `.translationTask` run for the lines on screen now. A new
    /// configuration for the same language equals the one in use (both version 0), and setting nil
    /// then that one in the same update is no change at all, so after the first song nothing was
    /// translated again: only `invalidate()` starts a translation with the same languages.
    static func configuration(after current: TranslationSession.Configuration?,
                              target: Locale.Language) -> TranslationSession.Configuration {
        guard var config = current, config.target == target else {
            return TranslationSession.Configuration(source: nil, target: target)
        }
        config.invalidate()
        return config
    }
}

private extension View {
    /// Fades lyrics out at the top and bottom edges instead of cutting a line in half against the
    /// player's header and controls.
    func lyricsEdgeFade() -> some View {
        mask {
            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                                   .init(color: .black, location: 0.9), .init(color: .clear, location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
    }
}

/// The active lyric line with its words coloured as they are sung. With the provider's word timing
/// (LRCLIB's `lyricsfile`) each whole word lights at its own time; with line timing only, each word
/// gets a share of the line proportional to its length. Words are coloured whole and drawn in one
/// `Text`, so Arabic letters keep their joins and the line reads in its own direction.
private struct KaraokeLine: View {
    var text: String
    var words: [LyricWord] = []
    var start: Double
    var end: Double
    var offset: Double
    var size: Double
    var alignment: TextAlignment
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1, paused: !player.isPlaying)) { _ in
            styled(at: player.currentTime + offset)
                .font(KodaFont.text(size, .bold, .body))
                .lineSpacing(size * 0.2)
                .multilineTextAlignment(alignment)
        }
    }

    private func styled(at current: Double) -> Text {
        if !words.isEmpty { return timed(at: current) }
        let words = text.split(separator: " ", omittingEmptySubsequences: false)
        guard !words.isEmpty else { return Text("♪") }
        let span = max(0.6, end - start)
        let total = max(1, words.reduce(0) { $0 + $1.count })
        var offset = 0
        var result = AttributedString()
        for (index, word) in words.enumerated() {
            let wordStart = start + span * Double(offset) / Double(total)
            let wordEnd = start + span * Double(offset + word.count) / Double(total)
            let color: Color = current >= wordEnd ? .primary : (current >= wordStart ? .accentColor : .secondary)
            var piece = AttributedString(String(word))
            piece.foregroundColor = color
            result += piece
            if index < words.count - 1 { result += AttributedString(" ") }
            offset += word.count
        }
        return Text(result)
    }
}

extension KaraokeLine {
    /// Colours each whole word by the provider's timing: sung, being sung (accent) or still to come.
    private func timed(at current: Double) -> Text {
        var result = AttributedString()
        for word in LyricWord.wholeWords(words) {
            var piece = AttributedString(word.text)
            piece.foregroundColor = current >= word.end ? .primary : (current >= word.time ? .accentColor : .secondary)
            result += piece
        }
        return Text(result)
    }
}

/// Follows the play position, which changes four times a second: only this empty view redraws on
/// each change, and it hands the lyrics the line being sung.
private struct LyricsClock: View {
    var lines: [LyricLine]
    var offset: Double
    @Binding var active: Int
    @Environment(MusicPlayer.self) private var player

    var body: some View {
        let t = player.currentTime + offset
        let line = lines.lastIndex { $0.time <= t } ?? -1
        Color.clear.onChange(of: line, initial: true) { _, new in active = new }
    }
}

extension String {
    /// True when the first strong character is Arabic or Hebrew.
    var isRightToLeft: Bool {
        for scalar in unicodeScalars {
            switch scalar.value {
            case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF: return true
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x024F: return false
            default: continue
            }
        }
        return false
    }
}
