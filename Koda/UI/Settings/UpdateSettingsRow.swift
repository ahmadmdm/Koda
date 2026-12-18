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

/// Only the signed app can ask for a fresh, short-lived companion link. Never persist it.
struct LumenInstallButton: View {
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        if UpdateChecker.appKey != nil {
            Button {
                loading = true
            } label: {
                HStack {
                    Label("Install Lumen", systemImage: "arrow.down.app")
                    Spacer()
                    if loading { ProgressView() }
                }
            }
            .disabled(loading)
            .task(id: loading) {
                guard loading else { return }
                defer { loading = false }
                guard let manifest = await UpdateChecker.fetchLatest()?.lumenManifest,
                      let url = Self.installURL(manifest), !Task.isCancelled else { failed = !Task.isCancelled; return }
                failed = !(await UIApplication.shared.open(url))
            }
            .alert("Lumen is unavailable. Try again later.", isPresented: $failed) { Button("OK") {} }
        }
    }

    nonisolated static func installURL(_ manifest: String) -> URL? {
        guard let url = URLComponents(string: manifest), url.scheme == "https",
              url.host == UpdateChecker.endpoint.host, url.port == nil, url.user == nil, url.password == nil,
              url.fragment == nil, url.queryItems?.count == 1, url.queryItems?.first?.name == "g",
              let token = url.queryItems?.first?.value, !token.isEmpty else { return nil }
        let path = url.path.components(separatedBy: "/")
        guard path.count == 4, path[0].isEmpty, path[1] == "b", path[3] == "lumen.plist",
              !path[2].isEmpty, path[2].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else { return nil }
        var install = URLComponents()
        install.scheme = "itms-services"
        install.host = ""
        install.queryItems = [.init(name: "action", value: "download-manifest"), .init(name: "url", value: manifest)]
        return install.url
    }
}
