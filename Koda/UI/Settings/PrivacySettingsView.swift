import SwiftUI

/// Settings › Privacy: the incognito switch (Koda for Android's Account › Incognito).
struct PrivacySettingsSection: View {
    @State private var incognito = IncognitoMode.shared

    var body: some View {
        @Bindable var incognito = incognito
        Section {
            Toggle(isOn: $incognito.enabled.animation(.snappy)) {
                Label("Incognito", systemImage: "eye.slash")
            }
        } header: {
            Text("Privacy")
        } footer: {
            Text("Pause watch, search and listening history, Recap, scrobbling and suggestions. Downloads, playlists and likes still save. Stays on until you turn it off.")
        }
    }

    /// Whether a Settings search should show this section.
    static func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let words = ["incognito", "private", "privacy", "history", "pause", "tracking", "خصوصية", "مخفي", "التخفي", "السجل",
                     String(localized: "Incognito"), String(localized: "Privacy")]
        return words.contains { $0.localizedStandardContains(query) || query.localizedStandardContains($0) }
    }
}
