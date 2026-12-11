import AVFoundation
import SwiftUI

/// Hardware-keyboard shortcuts for the whole app, after upstream Koda's: Space plays or pauses,
/// ⌘→ and ⌘← skip songs, ⌥→ and ⌥← seek 10 seconds, ⌘F opens Search, and on the watch page
/// YouTube's own keys (K, J, L, M and the arrow keys). Hold ⌘ on an iPad to see the list.
///
/// They are invisible buttons on the root view: a full-screen player or watch page presented over
/// it passes unhandled keys up to it. A text field that is typing keeps Space and letters for itself.
struct KeyboardShortcutsLayer: View {
    @Environment(AppState.self) private var app
    @Environment(MusicPlayer.self) private var player
    @Environment(VideoPlayerModel.self) private var video

    var body: some View {
        ZStack {
            Button("Play/Pause") { togglePlay() }.keyboardShortcut(.space, modifiers: [])
            Button("Next Song") { player.next() }.keyboardShortcut(.rightArrow, modifiers: .command)
            Button("Previous Song") { player.previous() }.keyboardShortcut(.leftArrow, modifiers: .command)
            Button("Forward 10 Seconds") { seek(by: 10) }.keyboardShortcut(.rightArrow, modifiers: .option)
            Button("Back 10 Seconds") { seek(by: -10) }.keyboardShortcut(.leftArrow, modifiers: .option)
            Button("Search") { openSearch() }.keyboardShortcut("f", modifiers: .command)
            if video.isPresented {
                Button("Play/Pause Video") { video.togglePlay() }.keyboardShortcut("k", modifiers: [])
                Button("Back 10 Seconds") { seek(by: -10) }.keyboardShortcut("j", modifiers: [])
                Button("Forward 10 Seconds") { seek(by: 10) }.keyboardShortcut("l", modifiers: [])
                Button("Back 5 Seconds") { seek(by: -5) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("Forward 5 Seconds") { seek(by: 5) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("Mute") { video.player.isMuted.toggle() }.keyboardShortcut("m", modifiers: [])
            }
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The watch page's video when it is open; otherwise the music, or a video in its mini player.
    private var videoFirst: Bool { video.isPresented || (player.current == nil && video.current != nil) }

    private func togglePlay() {
        if videoFirst { video.togglePlay() } else if player.current != nil { player.togglePlay() }
    }

    private func seek(by seconds: Double) {
        if videoFirst {
            let target = KeyboardSeek.target(from: video.elapsed, by: seconds, duration: video.duration)
            video.seek(to: target)
        } else if player.current != nil {
            player.skip(by: seconds)
        }
    }

    private func openSearch() {
        app.showPlayer = false
        app.closeVideoCovers()
        app.tab = .search
        app.focusSearch += 1
    }
}

/// Where a keyboard seek lands: kept inside the video, and short of its very end so a seek forward
/// doesn't finish it by accident.
nonisolated enum KeyboardSeek {
    static func target(from position: Double, by delta: Double, duration: Double) -> Double {
        let end = duration > 0 ? max(0, duration - 1) : .infinity
        return min(max(0, position + delta), end)
    }
}
