import SwiftUI

/// Settings › Video: "Hide Shorts" (Koda for Android's "Fully block Shorts"). Off by default.
struct ShortsSettingsSection: View {
    @AppStorage(HideShorts.key) private var hideShorts = false

    var body: some View {
        Section {
            Toggle("Hide Shorts", isOn: $hideShorts)
        } footer: {
            Text("Removes the Shorts shelves, and Shorts in feeds, search, related videos and channel pages. A shared Shorts link opens as an ordinary video.")
        }
    }

    /// Whether a Settings search should show this section.
    static func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return false }
        return ["shorts", "short", "شورت", "الشورتس", String(localized: "Hide Shorts")].contains { $0.localizedStandardContains(query) || query.localizedStandardContains($0) }
    }
}
