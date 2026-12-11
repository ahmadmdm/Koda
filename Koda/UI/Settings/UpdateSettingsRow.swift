import SwiftUI

/// Settings › About: the running version/build, "Check now", and "Update" when the install server
/// has a newer build (see `UpdateChecker`).
struct UpdateSettingsRow: View {
    @State private var checker = UpdateChecker.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Updates", systemImage: "arrow.down.app")
                Spacer()
                Text(verbatim: "\u{200E}\(checker.currentVersion) (\(checker.currentBuild))\u{200E}")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .accessibilityLabel(Text("Version \(checker.currentVersion), build \(checker.currentBuild)"))
            }
            if !checker.isEnabled {
                Text("Update checks run only in builds installed from the install link.")
                    .font(KodaFont.footnote).foregroundStyle(.secondary)
            } else if let update = checker.available {
                Text("New update available (\(update.version) · \(update.build))")
                    .font(KodaFont.footnote)
                if let notes = update.notes, !notes.isEmpty {
                    Text(verbatim: notes).font(KodaFont.footnote).foregroundStyle(.secondary)
                }
            } else if let last = checker.lastCheck {
                Text("Up to date · checked \(last, style: .relative) ago")
                    .font(KodaFont.footnote).foregroundStyle(.secondary)
            }
            if checker.isEnabled {
                HStack(spacing: 10) {
                    Button {
                        checker.checkNow()
                    } label: {
                        if checker.checking {
                            HStack(spacing: 6) { ProgressView().controlSize(.mini); Text("Checking…") }
                        } else {
                            Text("Check now")
                        }
                    }
                    .buttonStyle(.glass)
                    .disabled(checker.checking)
                    if checker.available != nil {
                        Button("Update") { checker.install() }
                            .buttonStyle(.glassProminent)
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}
