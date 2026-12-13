import Foundation
import SwiftUI
import Testing
@testable import Koda

/// Crash reports from users' iPhones (25 Nov and 2 Dec 2026) showed SwiftUI calling the window's content
/// closure on its own render thread (com.apple.SwiftUI.AsyncRenderer); a main-actor closure trapped there.
/// The window content is now `AppSceneRoot`, which must be constructible from any thread.
@Suite struct SceneIsolationTests {
    nonisolated static func onMainThread() -> Bool { Thread.isMainThread }

    @Test func windowContentIsMadeOffTheMainThread() async {
        let app = await MainActor.run { AppState() }
        let madeOffMain = await Task.detached { () -> Bool in
            _ = AppSceneRoot(app: app)
            return !Self.onMainThread()
        }.value
        #expect(madeOffMain)
    }

    /// The palette's light/dark colour is resolved by UIKit on whatever thread renders (crash of 8 Dec).
    @Test func paletteColoursResolveOffTheMainThread() async {
        let color = await MainActor.run { UIColor(Palette.ocean.color) }
        let resolved = await Task.detached { () -> Bool in
            let dark = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
            let light = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
            return !Self.onMainThread() && dark != light
        }.value
        #expect(resolved)
    }
}
