import SwiftUI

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
                            .toggleStyle(.button).buttonStyle(.glass).controlSize(.small)
                            .textCase(nil)
                    }
                }
            }
            .listStyle(.insetGrouped)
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
    @State private var lyrics: Lyrics?
    @State private var loading = true
    /// The line being sung, set by `LyricsClock`, so the lyrics redraw when it changes rather than on
    /// every one of the player's four time updates a second.
    @State private var active = -1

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
            } else {
                ContentUnavailableView("No lyrics", systemImage: "quote.bubble", description: Text("No provider has lyrics for this song yet."))
            }
        }
        .frame(maxHeight: .infinity)
        .task(id: player.current?.id) {
            guard let song = player.current else { lyrics = nil; loading = false; return }
            loading = true
            let found = await LyricsService.lyrics(for: song, duration: player.duration > 0 ? player.duration : nil)
            // The song changed while this was loading: the newer task shows its own lyrics.
            guard !Task.isCancelled else { return }
            lyrics = found
            loading = false
        }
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
                    ForEach(lines) { line in
                        Text(line.text.isEmpty ? "♪" : line.text)
                            .font(KodaFont.text(size, .bold, .body))
                            .lineSpacing(size * 0.2)
                            .multilineTextAlignment(alignment(for: line.text))
                            .frame(maxWidth: .infinity, alignment: alignment(for: line.text) == .leading ? .leading : .trailing)
                            .foregroundStyle(line.id == active ? .primary : .secondary)
                            .opacity(line.id == active ? 1 : (line.id < active ? 0.45 : 0.6))
                            .scaleEffect(line.id == active ? 1.0 : 0.96, anchor: .center)
                            .blur(radius: abs(line.id - active) > 2 ? 0.6 : 0)
                            .animation(.spring(duration: 0.4), value: active)
                            .id(line.id)
                            .onTapGesture { player.seek(to: line.time - offset) }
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
                        Button("Reset (\(String(format: "%+.1f", offset))s)") { offset = 0 }
                    }
                    Section("Size") {
                        Button("Larger", systemImage: "textformat.size.larger") { size = min(size + 2, 44) }
                        Button("Smaller", systemImage: "textformat.size.smaller") { size = max(size - 2, 18) }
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
