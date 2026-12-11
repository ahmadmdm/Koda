import Foundation
import Observation
import SwiftUI

/// Incognito (Koda for Android's `IncognitoMode`): while it is on, nothing about what is played is
/// recorded — no listening history or Recap stats, no video history or Continue watching position,
/// no search history, no Last.fm / ListenBrainz scrobbles or now-playing, no skip/listen learning,
/// no Siri donations.
///
/// It suppresses *recording*, not *doing*: playback, downloads, playlists, likes and subscriptions
/// are things asked for by name and still save.
///
/// Like upstream it stays on until it is turned off (no timer), and it is persisted so it fails
/// closed: an app relaunched in the background must not start recording again on its own. It is
/// not part of a backup — it describes this device's session, not a preference.
///
/// Each recording path checks `IncognitoMode.isOn` itself at the write.
@MainActor
@Observable
final class IncognitoMode {
    static let shared = IncognitoMode()
    nonisolated static let key = "incognito"

    var enabled: Bool {
        // Written to UserDefaults before anything reads the new value, so a crash right after the
        // switch cannot leave it on in memory and off on disk.
        didSet { defaults.set(enabled, forKey: Self.key) }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        enabled = defaults.bool(forKey: Self.key)
    }

    /// The read for the write paths.
    static var isOn: Bool { shared.enabled }
}

/// The small "Incognito" capsule shown while it is on (mini player, Home). A mode that silently
/// stops recording has to be visible, or someone will assume it is off at the wrong moment.
struct IncognitoBadge: View {
    var compact = false
    @State private var incognito = IncognitoMode.shared

    var body: some View {
        if incognito.enabled {
            Group {
                if compact {
                    Image(systemName: "eye.slash")
                        .font(KodaFont.sans(12, .bold, .caption))
                        .frame(width: 22, height: 22)
                        .background(.tint.opacity(0.18), in: Circle())
                } else {
                    Label("Private", systemImage: "eye.slash")
                        .font(KodaFont.sans(12, .bold, .caption))
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.tint.opacity(0.18), in: Capsule())
                }
            }
            .foregroundStyle(.tint)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Incognito is on"))
            .transition(.scale.combined(with: .opacity))
        }
    }
}

/// A quick switch for a toolbar or menu: the glasses filled while incognito is on.
struct IncognitoToggleButton: View {
    @State private var incognito = IncognitoMode.shared

    var body: some View {
        Button {
            withAnimation(.snappy) { incognito.enabled.toggle() }
        } label: {
            Label(incognito.enabled ? "Turn Off Incognito" : "Turn On Incognito",
                  systemImage: incognito.enabled ? "eye.slash.fill" : "eye.slash")
        }
        .sensoryFeedback(.selection, trigger: incognito.enabled)
        .accessibilityValue(incognito.enabled ? Text("On") : Text("Off"))
    }
}
