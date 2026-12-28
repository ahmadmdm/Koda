import SwiftUI

/// Settings › Lossless audio: the entry row in the main Settings list (upstream
/// `ui/settings/LosslessSettings.kt`).
struct LosslessSettingsSection: View {
    @State private var config = LosslessSettings.shared.read()

    var body: some View {
        Section {
            NavigationLink {
                LosslessSettingsView()
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Lossless audio", systemImage: "waveform")
                    Text(summary).font(KodaFont.footnote).foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("Play and download songs as FLAC from lossless servers you run or have access to. Koda has no server of its own, so nothing changes until you add one.")
        }
        .onReceive(NotificationCenter.default.publisher(for: LosslessSettings.didChange)) { _ in config = LosslessSettings.shared.read() }
    }

    private var summary: String {
        guard !config.servers.isEmpty else { return String(localized: "Off. Add a lossless server to use it") }
        guard let first = config.primaryServer else { return String(localized: "Off. Every server is switched off") }
        let name = config.activeServers.count > 1 ? String(localized: "\(first.displayName) and \(config.activeServers.count - 1) more") : first.displayName
        switch (config.streaming, config.downloads) {
        case (true, true): return String(localized: "Streaming and downloads from \(name)")
        case (true, false): return String(localized: "Streaming from \(name)")
        case (false, true): return String(localized: "Downloads from \(name)")
        case (false, false): return String(localized: "\(name), not in use")
        }
    }

    /// Whether a Settings search should show this section.
    static func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let words = ["lossless", "flac", "alac", "hi-res", "hires", "server", "quality", "بدون فقد", "خادم", "جودة",
                     String(localized: "Lossless audio")]
        return words.contains { $0.localizedStandardContains(query) || query.localizedStandardContains($0) }
    }
}

/// The lossless page: servers (add, edit, remove, reorder, test), how to ask them, streaming,
/// downloads and the songs kept on this device.
struct LosslessSettingsView: View {
    @State private var config = LosslessSettings.shared.read()
    @State private var editing: LosslessServer?
    @State private var adding = false
    @State private var testing: Set<String> = []
    @State private var healthTick = 0
    @State private var keptBytes: Int64 = 0
    @State private var confirmForgetAll = false
    @State private var confirmClearKept = false

    var body: some View {
        Form {
            Section {
                NavigationLink { LosslessExplainerView() } label: { Label("What's a lossless server?", systemImage: "questionmark.circle") }
            } footer: {
                Text(config.isConfigured
                     ? "Songs come from your servers when one has them, and from YouTube when none does."
                     : "Play and save songs as FLAC from lossless servers you run or have access to. Koda has no server of its own: add yours below. Songs your servers don't have keep coming from YouTube.")
            }

            serversSection

            if config.servers.count > 1 {
                Section {
                    Picker("How to ask", selection: binding(\.lookupOrder)) {
                        Text("One at a time").tag(LosslessLookupOrder.inOrder)
                        Text("All at once").tag(LosslessLookupOrder.allAtOnce)
                    }
                } footer: {
                    Text(config.lookupOrder == .inOrder
                         ? "The next server is asked only when the one above doesn't have the song. Lightest on your servers"
                         : "Every server is searched together, and the highest one with the song plays it. Faster when your first server often misses")
                }
            }

            Section {
                Toggle("Stream in lossless", isOn: binding(\.streaming))
                Toggle("Only on Wi-Fi", isOn: binding(\.streamingUnmeteredOnly))
                qualityPicker("Streaming quality", binding(\.streamingQuality))
            } header: { Text("Streaming") } footer: {
                Text("Before asking YouTube for a song, Koda asks your servers, from the top of your list. If one has the song, it plays in lossless; if none does, or they're slow, YouTube plays it as usual. On mobile data with Only on Wi-Fi, songs come from YouTube. Hi-Res can use 20 MB a minute.")
            }
            .disabled(!config.isConfigured)

            Section {
                Toggle("Lossless downloads", isOn: binding(\.downloads))
                qualityPicker("Download quality", binding(\.downloadQuality))
                Toggle("Save from YouTube when missing", isOn: binding(\.downloadFallback))
            } header: { Text("Downloads") } footer: {
                Text(config.downloadFallback ? "Songs none of your servers have are saved from YouTube" : "Songs none of your servers have aren't downloaded")
            }
            .disabled(!config.isConfigured)

            Section {
                Toggle("Keep played songs", isOn: binding(\.cacheEnabled))
                Picker("Space for kept songs", selection: binding(\.cacheSize)) {
                    ForEach(LosslessCacheSize.allCases, id: \.self) { size in
                        Text(ByteCountFormatter.string(fromByteCount: size.bytes, countStyle: .file)).tag(size)
                    }
                }
                LabeledContent("Used", value: ByteCountFormatter.string(fromByteCount: keptBytes, countStyle: .file))
                Button("Clear kept songs", role: .destructive) { confirmClearKept = true }.disabled(keptBytes == 0)
            } header: { Text("Kept on this device") } footer: {
                Text("Lossless songs are 30 to 150 MB each, so Koda keeps the ones you play and never fetches them twice. When the space is full, the songs you haven't played for longest make room.")
            }

            if let song = MusicPlayer.shared.current {
                Section("Now playing") {
                    NavigationLink { LosslessQualityView(song: song) } label: {
                        HStack {
                            Text("Check audio quality")
                            Spacer()
                            LosslessPill(songId: song.id)
                        }
                    }
                }
            }

            if !config.servers.isEmpty {
                Section {
                    Button("Forget all servers", role: .destructive) { confirmForgetAll = true }
                } footer: {
                    Text("Addresses and secrets are stored in the Keychain on this iPhone and never go into backups. A server sees which songs you ask for and your internet address, never your YouTube account.")
                }
            }
        }
        .navigationTitle("Lossless audio")
        .m3ListBackground()
        .toolbar { if config.servers.count > 1 { EditButton() } }
        .sheet(isPresented: $adding) { LosslessServerEditor(server: nil, existing: config.servers) { save($0) } }
        .sheet(item: $editing) { server in
            LosslessServerEditor(server: server, existing: config.servers, onSave: { save($0) }, onRemove: { remove(server) })
        }
        .confirmationDialog("Forget all servers?", isPresented: $confirmForgetAll, titleVisibility: .visible) {
            Button("Forget", role: .destructive) {
                LosslessSettings.shared.forget()
                LosslessStreamSource.shared.clear()
                config = LosslessSettings.shared.read()
            }
        } message: {
            Text("Lossless streaming and downloads turn off. Songs you already downloaded in lossless stay where they are.")
        }
        .confirmationDialog("Clear kept songs", isPresented: $confirmClearKept, titleVisibility: .visible) {
            Button("Clear kept songs", role: .destructive) {
                LosslessKeptCache.shared.clear()
                keptBytes = 0
            }
        } message: {
            Text("Songs play from your servers again next time.")
        }
        .onReceive(NotificationCenter.default.publisher(for: LosslessServerHealth.didChange)) { _ in healthTick += 1 }
        .task { keptBytes = await Task.detached { LosslessKeptCache.shared.size() }.value }
    }

    // MARK: Servers

    private var serversSection: some View {
        Section {
            if config.servers.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No servers yet").font(KodaFont.sans(16, .semibold, .headline))
                    Text("Add the address a lossless server gave you. Until then, every song comes from YouTube as usual.")
                        .font(KodaFont.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(config.servers) { server in
                serverRow(server)
            }
            .onMove { from, to in
                LosslessSettings.shared.update { $0.servers.move(fromOffsets: from, toOffset: to) }
                config = LosslessSettings.shared.read()
            }
            .onDelete { offsets in
                for index in offsets { remove(config.servers[index]) }
            }
            Button {
                adding = true
            } label: {
                Label("Add server", systemImage: "plus")
            }
            .disabled(config.servers.count >= LosslessServer.maxServers)
            if config.servers.count > 1 {
                Button("Test all servers", systemImage: "bolt.horizontal") {
                    for server in config.servers where server.isUsable { test(server) }
                }
            }
        } header: { Text("Servers") } footer: {
            if config.servers.count >= LosslessServer.maxServers {
                Text("You've added \(LosslessServer.maxServers), the most Koda asks")
            } else if config.servers.count > 1 {
                Text("Koda asks them from the top. Tap Edit to change the order, and switch one off to skip it.")
            } else if config.servers.count == 1 {
                Text("Tap a server to edit it, or add another as a backup.")
            }
        }
    }

    private func serverRow(_ server: LosslessServer) -> some View {
        HStack {
            Button { editing = server } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(server.displayName).foregroundStyle(.primary)
                        if server.isSigned { Image(systemName: "key.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel(Text("Signed with a secret")) }
                    }
                    Text(status(server)).font(KodaFont.footnote).foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            Spacer()
            if testing.contains(server.id) {
                ProgressView()
            } else if server.isUsable {
                Button("Test") { test(server) }.buttonStyle(.borderless).font(KodaFont.footnote)
            }
            Toggle("", isOn: Binding(get: { server.enabled }, set: { on in
                LosslessSettings.shared.update { config in
                    if let i = config.servers.firstIndex(where: { $0.id == server.id }) { config.servers[i].enabled = on }
                }
                config = LosslessSettings.shared.read()
            }))
            .labelsHidden()
        }
        .contextMenu {
            if let index = config.servers.firstIndex(of: server) {
                if index > 0 { Button("Move \(server.displayName) up", systemImage: "arrow.up") { move(server, by: -1) } }
                if index < config.servers.count - 1 { Button("Move \(server.displayName) down", systemImage: "arrow.down") { move(server, by: 1) } }
            }
            Button("Remove server", systemImage: "trash", role: .destructive) { remove(server) }
        }
    }

    private func status(_ server: LosslessServer) -> String {
        _ = healthTick
        if !server.hasValidAddress { return String(localized: "The address isn't valid. Tap to fix it") }
        if !server.enabled { return String(localized: "Off. Koda skips it") }
        guard let report = LosslessServerHealth.shared.report(for: server.id) else {
            return config.primaryServer?.id == server.id ? String(localized: "Asked first. Not checked yet") : String(localized: "Not checked yet")
        }
        switch report.attempt {
        case .found, .missing:
            if let ms = report.latencyMs { return String(localized: "Working · \(ms) ms") }
            return String(localized: "Working")
        case .refused: return String(localized: "Refused, check the address and secret")
        case .unreachable: return String(localized: "Couldn't be reached")
        case .timedOut: return String(localized: "Too slow to answer")
        case .failed: return String(localized: "Answered with an error")
        }
    }

    private func test(_ server: LosslessServer) {
        testing.insert(server.id)
        Task {
            await Self.check(server)
            testing.remove(server.id)
        }
    }

    /// One connection test, recorded in `LosslessServerHealth`.
    static func check(_ server: LosslessServer) async {
        switch await LosslessServerChain.attempt(timeout: .seconds(15), { try await LosslessClient(server: server).check() }) {
        case .done(let ms): LosslessServerHealth.shared.record(server.id, .found, latencyMs: ms)
        case .failed(let attempt): LosslessServerHealth.shared.record(server.id, attempt)
        }
    }

    private func move(_ server: LosslessServer, by offset: Int) {
        LosslessSettings.shared.update { config in
            guard let i = config.servers.firstIndex(where: { $0.id == server.id }) else { return }
            let j = i + offset
            guard config.servers.indices.contains(j) else { return }
            config.servers.swapAt(i, j)
        }
        config = LosslessSettings.shared.read()
    }

    private func save(_ server: LosslessServer) {
        LosslessSettings.shared.update { config in
            if let i = config.servers.firstIndex(where: { $0.id == server.id }) { config.servers[i] = server }
            else if config.servers.count < LosslessServer.maxServers { config.servers.append(server) }
        }
        config = LosslessSettings.shared.read()
    }

    private func remove(_ server: LosslessServer) {
        LosslessSettings.shared.update { $0.servers.removeAll { $0.id == server.id } }
        LosslessServerHealth.shared.forget(server.id)
        config = LosslessSettings.shared.read()
    }

    private func binding<T>(_ path: WritableKeyPath<LosslessConfig, T>) -> Binding<T> {
        Binding(get: { config[keyPath: path] }, set: { value in
            config = LosslessSettings.shared.update { $0[keyPath: path] = value }
        })
    }

    private func qualityPicker(_ title: LocalizedStringKey, _ selection: Binding<LosslessQuality>) -> some View {
        Picker(title, selection: selection) {
            Text("Hi-Res").tag(LosslessQuality.hiRes)
            Text("CD quality").tag(LosslessQuality.cd)
        }
    }
}

/// Adds or edits one server: a name, the address (which carries the access token) and an optional
/// signing secret. Test checks it before it is saved.
struct LosslessServerEditor: View {
    let server: LosslessServer?
    let existing: [LosslessServer]
    var onSave: (LosslessServer) -> Void
    var onRemove: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var url = ""
    @State private var secret = ""
    @State private var showSecret = false
    @State private var testResult: String?
    @State private var testing = false
    @State private var confirmRemove = false
    @State private var id = LosslessServer.newId()

    private var draft: LosslessServer {
        LosslessServer(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                       url: url.trimmingCharacters(in: .whitespacesAndNewlines),
                       secret: secret.trimmingCharacters(in: .whitespacesAndNewlines), enabled: server?.enabled ?? true)
    }

    private var duplicate: LosslessServer? {
        existing.first { $0.id != id && LosslessServer.sameAddress($0.url, url) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text("Home server"))
                } footer: { Text("Shown in Koda instead of the address") }
                Section {
                    TextField("Server address", text: $url, prompt: Text(verbatim: "https://…/a/…"))
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                    HStack {
                        Group {
                            if showSecret { TextField("Signing secret (optional)", text: $secret) }
                            else { SecureField("Signing secret (optional)", text: $secret) }
                        }
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button { showSecret.toggle() } label: {
                            Image(systemName: showSecret ? "eye.slash" : "eye")
                                .accessibilityLabel(showSecret ? Text("Hide secret") : Text("Show secret"))
                        }
                        .buttonStyle(.borderless)
                    }
                } footer: {
                    if !url.isEmpty, !LosslessServer.isServerAddress(url) {
                        Text("Enter a full address starting with https://").foregroundStyle(.red)
                    } else if let duplicate {
                        Text("Already in your list as \(duplicate.displayName)").foregroundStyle(.red)
                    } else {
                        Text("Paste the address the server gave you, usually ending in /a/ and an access token. The secret is only needed if your server gave you one. Both stay in the Keychain on this iPhone.")
                    }
                }
                Section {
                    Button {
                        testing = true
                        testResult = nil
                        let candidate = draft
                        Task {
                            await LosslessSettingsView.check(candidate)
                            testResult = Self.describe(LosslessServerHealth.shared.report(for: candidate.id))
                            testing = false
                        }
                    } label: {
                        HStack {
                            Text("Test connection")
                            if testing { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(!LosslessServer.isServerAddress(url) || testing)
                    if let testResult { Text(testResult).font(KodaFont.footnote).foregroundStyle(.secondary) }
                }
                if server != nil, let onRemove {
                    Section {
                        Button("Remove server", role: .destructive) { confirmRemove = true }
                            .confirmationDialog("Remove \(draft.displayName)?", isPresented: $confirmRemove, titleVisibility: .visible) {
                                Button("Remove", role: .destructive) { onRemove(); dismiss() }
                            } message: {
                                Text("Koda stops asking it. Songs you downloaded or kept from it stay on your phone.")
                            }
                    }
                }
            }
            .navigationTitle(server == nil ? "Add server" : "Edit server")
            .m3ListBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { onSave(draft); dismiss() }
                        .disabled(!LosslessServer.isServerAddress(url) || duplicate != nil)
                }
            }
            .onAppear {
                guard let server else { return }
                id = server.id
                name = server.name
                url = server.url
                secret = server.secret
            }
        }
    }

    static func describe(_ report: LosslessServerHealth.Report?) -> String {
        switch report?.attempt {
        case .found?, .missing?:
            if let ms = report?.latencyMs { return String(localized: "Connected in \(ms) ms") }
            return String(localized: "Working")
        case .refused?: return String(localized: "Refused. Check the address and secret")
        case .unreachable?: return String(localized: "Couldn't reach the server")
        case .timedOut?: return String(localized: "No answer in time")
        case .failed?, nil: return String(localized: "The server answered with an error")
        }
    }
}

/// "What's a lossless server?" (upstream's explainer sheet).
struct LosslessExplainerView: View {
    private let items: [(LocalizedStringKey, LocalizedStringKey, String)] = [
        ("Lossless, in a sentence", "YouTube sends music compressed, which throws away some of the sound to save data. A lossless file keeps every bit: CD quality is 16-bit at 44.1 kHz, and Hi-Res goes up to 24-bit at 192 kHz.", "waveform"),
        ("What a lossless server does", "It's a small web service that can find songs in lossless and hand them over as FLAC. Koda sends it a song's title, artist and length, and plays or saves the file it gets back.", "server.rack"),
        ("Koda doesn't come with one", "Koda has no server of its own and doesn't point you to any. You need an address from someone who runs one, usually ending in /a/ and an access token, sometimes with a signing secret.", "xmark.circle"),
        ("Several servers, in your order", "Add more than one and name each. Koda asks them from the top of your list and plays from the first that has the song, so a backup fills in when your main server is down or missing something. When none has it, YouTube plays it as usual.", "list.number"),
        ("Data and storage", "Lossless is big: about 7 MB a minute in CD quality and 15 to 35 MB in Hi-Res. Streaming stays on Wi-Fi unless you change it, and songs you've played are kept on your phone so they're never fetched twice.", "internaldrive"),
        ("What stays private", "Addresses and secrets are stored in the Keychain on this iPhone and never go into backups. A server sees which songs you ask for and your internet address, never your YouTube account.", "lock"),
        ("Is it really lossless?", "Open Check audio quality. Koda shows which server the song came from, reads the file, and tells you if it was made from a compressed copy.", "checkmark.seal"),
    ]

    var body: some View {
        List {
            Section {
                Text("A way to hear songs the way they were mastered, from a server you choose. Here's what it is and how Koda uses it.")
                    .foregroundStyle(.secondary)
            }
            ForEach(items.indices, id: \.self) { i in
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Label(items[i].0, systemImage: items[i].2).font(KodaFont.sans(16, .semibold, .headline))
                        Text(items[i].1).font(KodaFont.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .navigationTitle("What's a lossless server?")
        .m3ListBackground()
    }
}
