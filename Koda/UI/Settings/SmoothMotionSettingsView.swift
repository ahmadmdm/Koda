import SwiftUI

/// Settings › Video: Smooth motion (Koda for Android's "Smooth motion", video frame interpolation).
/// Off by default.
struct SmoothMotionSettingsSection: View {
    @AppStorage(SmoothMotionSettings.key) private var enabled = false

    var body: some View {
        Section {
            Toggle("Smooth motion", isOn: $enabled)
                .disabled(!SmoothMotionEngines.isSupported)
        } footer: {
            if SmoothMotionEngines.isSupported {
                Text("Experimental. Adds in-between frames so 24 and 30 fps videos play smoothly at your screen's rate, up to 120 fps. Uses more battery, and pauses in Low Power Mode and when the phone is hot. Also in the video player's menu.")
            } else {
                Text("Not supported on this iPhone")
            }
        }
    }

    /// Whether a Settings search should show this section.
    static func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return false }
        return ["smooth", "motion", "interpolation", "fps", "120", "ناعم", "الحركة", "إطار", String(localized: "Smooth motion")]
            .contains { $0.localizedStandardContains(query) || query.localizedStandardContains($0) }
    }
}

/// The Smooth motion switch in the watch page's menu, with what it is doing for this video as its
/// subtitle ("On: 24 fps shown as 120 fps", "Not needed", "Paused while the phone is hot", …).
struct SmoothMotionMenuToggle: View {
    @AppStorage(SmoothMotionSettings.key) private var enabled = false

    var body: some View {
        if SmoothMotionEngines.isSupported {
            Section {
                // Two texts: a menu shows the second as the row's subtitle.
                Toggle(isOn: $enabled) {
                    Text("Smooth motion")
                    Text(SmoothMotionStatus.shared.summary)
                }
            }
        }
    }
}
