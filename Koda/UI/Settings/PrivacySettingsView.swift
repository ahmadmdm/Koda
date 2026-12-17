import SwiftUI

/// Settings › Privacy: the incognito switch (Koda for Android's Account › Incognito).
struct PrivacySettingsSection: View {
    @State private var incognito = IncognitoMode.shared
    @Environment(LibraryStore.self) private var library
    @AppStorage(RecentSearches.enabledKey) private var saveSearches = true
    @State private var confirmClearSearches = false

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
        Section {
            Toggle(isOn: $saveSearches) {
                Label("Save Searches", systemImage: "clock.arrow.circlepath")
            }
            Button("Clear Searches", role: .destructive) { confirmClearSearches = true }
                .disabled(library.data.musicSearches.isEmpty && library.data.videoSearches.isEmpty)
                .confirmationDialog("Clear all searches?", isPresented: $confirmClearSearches, titleVisibility: .visible) {
                    Button("Clear Searches", role: .destructive) { library.clearSearches() }
                } message: {
                    Text("Recent music and video searches in this profile are removed from this iPhone.")
                }
        } footer: {
            Text("Recent searches are kept on this iPhone for each profile, and not while incognito is on.")
        }
    }

    /// Whether a Settings search should show this section.
    static func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let words = ["incognito", "private", "privacy", "history", "pause", "tracking", "خصوصية", "مخفي", "التخفي", "السجل",
                     "search", "searches", "recent", "بحث", "البحث",
                     String(localized: "Incognito"), String(localized: "Privacy"), String(localized: "Save Searches")]
        return words.contains { $0.localizedStandardContains(query) || query.localizedStandardContains($0) }
    }
}
