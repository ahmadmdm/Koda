import SwiftUI

/// Settings › ListenBrainz: a user token from listenbrainz.org/settings, checked before it is saved.
struct ListenBrainzSection: View {
    @State private var listenBrainz = ListenBrainzScrobbler.shared
    @State private var token = ""
    @State private var confirmDisconnect = false

    var body: some View {
        Section {
            if listenBrainz.isConnected, let user = listenBrainz.user {
                LabeledContent("Connected as", value: user)
                if let count = listenBrainz.listenCount {
                    LabeledContent("Listens", value: count.formatted())
                }
                Toggle("Send listens", isOn: $listenBrainz.enabled)
                if listenBrainz.pendingCount > 0 {
                    LabeledContent("Waiting to send", value: listenBrainz.pendingCount.formatted())
                    Button("Send now", systemImage: "arrow.up.circle") { listenBrainz.flush() }
                }
                Button("Disconnect ListenBrainz", role: .destructive) { confirmDisconnect = true }
            } else {
                SecureField("User token", text: $token)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Button {
                    Task {
                        await listenBrainz.connect(token: token)
                        if listenBrainz.isConnected { token = "" }
                    }
                } label: {
                    HStack {
                        Text("Connect ListenBrainz")
                        if listenBrainz.isBusy { Spacer(); ProgressView() }
                    }
                }
                .disabled(listenBrainz.isBusy || token.trimmingCharacters(in: .whitespaces).isEmpty)
                Link("Get your user token", destination: URL(string: "https://listenbrainz.org/settings/")!)
            }
            if let error = listenBrainz.lastError {
                Text(error).font(KodaFont.footnote).foregroundStyle(.red)
            }
        } header: {
            Text("ListenBrainz")
        } footer: {
            Text("ListenBrainz needs only your user token, which stays in the Keychain on this iPhone. A song counts as a listen after half its length or 4 minutes; songs of 30 seconds or less are skipped. Listens played offline are sent once you are back online. Works with or without Last.fm.")
        }
        .task { if listenBrainz.isConnected { await listenBrainz.refreshCount() } }
        .confirmationDialog("Disconnect ListenBrainz?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { listenBrainz.disconnect() }
        } message: {
            Text("Listens not sent yet are removed from this iPhone.")
        }
    }
}
