import SwiftUI
import Combine

/// The "Living background" setting (on by default).
enum LivingBackgroundSetting {
    static let key = "livingBackground"
}

/// A calm glow behind the player made from the cover's main colours: a mesh gradient whose middle points
/// drift slowly, cross-fading to the next song's colours. It is redrawn at a low rate (15 fps) and only
/// while it is on screen, the app is active and music plays; with Reduce Motion or Low Power Mode it
/// stands still. A scrim keeps the text over it readable.
struct LivingBackground: View {
    /// A small preview (the layout editor and gallery): drawn still.
    var miniature = false
    @Environment(MusicPlayer.self) private var player
    @Environment(ArtworkTint.self) private var tint
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var visible = false
    /// The colours faded from and to, and when the fade began.
    @State private var from: [PaletteColor] = []
    @State private var to: [PaletteColor] = []
    @State private var changedAt = Date.distantPast

    private var moves: Bool {
        !miniature && !reduceMotion && !lowPower && visible && scenePhase == .active && player.isPlaying
    }

    var body: some View {
        let dark = scheme == .dark
        let frame = LivingMeshFrame(from: from, to: to, changedAt: changedAt, dark: dark, base: Color(.systemBackground))
        ZStack {
            Color(.systemBackground)
            if moves {
                TimelineView(.animation(minimumInterval: 1 / 15)) { @Sendable context in
                    frame.at(context.date)
                }
            } else {
                // Still: the fade to new colours is done by SwiftUI's animation of the mesh's colours instead.
                frame.at(nil)
                    .animation(.easeInOut(duration: 1.2), value: to)
            }
            LivingScrim(dark: dark)
        }
        .ignoresSafeArea()
        .onAppear {
            visible = true
            if to.isEmpty { from = tint.palette; to = tint.palette }
        }
        .onDisappear { visible = false }
        .onChange(of: tint.palette) { _, new in
            guard new != to else { return }
            from = to.isEmpty ? new : to
            to = new
            changedAt = .now
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .accessibilityHidden(true)
    }
}

/// Everything one frame needs, as plain values: TimelineView may build its content off the main thread,
/// so the closure only calls this and the views come from `LivingMeshView`'s body.
nonisolated struct LivingMeshFrame: Sendable {
    var from: [PaletteColor]
    var to: [PaletteColor]
    var changedAt: Date
    var dark: Bool
    var base: Color

    static let fade = 1.6

    func at(_ date: Date?) -> LivingMeshView {
        let t = date?.timeIntervalSinceReferenceDate ?? 0
        let progress = date.map { min(1, max(0, $0.timeIntervalSince(changedAt) / Self.fade)) } ?? 1
        let eased = progress * progress * (3 - 2 * progress)
        return LivingMeshView(points: Self.points(at: t), colors: colors(progress: eased), base: base)
    }

    /// Nine colours for a 3×3 mesh, from up to four palette colours mixed from the old to the new song's.
    func colors(progress: Double) -> [PaletteColor] {
        let fallback = [PaletteColor(r: 0.45, g: 0.32, b: 0.85), PaletteColor(r: 0.85, g: 0.3, b: 0.6), PaletteColor(r: 0.3, g: 0.4, b: 0.9)]
        let a = from.isEmpty ? fallback : from
        let b = to.isEmpty ? fallback : to
        func pick(_ list: [PaletteColor], _ i: Int) -> PaletteColor { list[i % list.count] }
        // Which palette colour sits at each of the nine points: the main colour at the top and centre.
        let layout = [0, 1, 2, 2, 0, 1, 1, 3, 0]
        return layout.map { i in pick(a, i).mixed(with: pick(b, i), by: progress).forBackground(dark: dark) }
    }

    /// The middle row and the centre drift on slow, unrelated sine waves (periods of 17–29 s).
    static func points(at t: Double) -> [SIMD2<Float>] {
        func wave(_ period: Double, _ amp: Double, _ phase: Double = 0) -> Float { Float(sin(t * 2 * .pi / period + phase) * amp) }
        return [
            [0, 0], [0.5 + wave(23, 0.12), 0], [1, 0],
            [0, 0.45 + wave(19, 0.12, 1)], [0.5 + wave(29, 0.16, 2), 0.5 + wave(17, 0.14)], [1, 0.55 + wave(21, 0.12, 3)],
            [0, 1], [0.5 + wave(25, 0.12, 4), 1], [1, 1],
        ]
    }
}

nonisolated struct LivingMeshView: View, Sendable {
    var points: [SIMD2<Float>]
    var colors: [PaletteColor]
    var base: Color

    @MainActor var body: some View {
        MeshGradient(width: 3, height: 3, points: points, colors: colors.map(\.color), background: base, smoothsColors: true)
    }
}

/// Keeps text readable: a light veil in the middle and a deeper one at the foot, where the controls sit.
private struct LivingScrim: View {
    var dark: Bool
    var body: some View {
        LinearGradient(stops: [.init(color: Color(.systemBackground).opacity(dark ? 0.15 : 0.2), location: 0),
                               .init(color: Color(.systemBackground).opacity(dark ? 0.25 : 0.3), location: 0.5),
                               .init(color: Color(.systemBackground).opacity(dark ? 0.55 : 0.6), location: 1)],
                       startPoint: .top, endPoint: .bottom)
    }
}
