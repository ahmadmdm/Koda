import SwiftUI

/// Settings, Koda Cloud: the row that opens the page.
struct CloudSettingsSection: View {
    @State private var cloud = KodaCloud.shared

    var body: some View {
        Section {
            NavigationLink {
                CloudSettingsPage()
            } label: {
                LabeledContent {
                    Text(cloud.hasAccount ? (cloud.isSyncing ? String(localized: "Syncing…") : String(localized: "On")) : String(localized: "Off"))
                } label: {
                    Label("Koda Cloud", systemImage: "icloud")
                }
            }
        } footer: {
            Text("Your likes, playlists and history on all your devices, end-to-end encrypted, and play across them.")
        }
    }

    static func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let words = ["cloud", "sync", "devices", "pair", "qr", "koda cloud", "سحابة", "مزامنة", "الأجهزة", "إقران", "ربط",
                     String(localized: "Koda Cloud"), String(localized: "Devices")]
        return words.contains { $0.localizedStandardContains(query) || query.localizedStandardContains($0) }
    }
}

/// The Koda Cloud page: the account, its plan and devices, who's on now, what's kept offline.
struct CloudSettingsPage: View {
    @State private var cloud = KodaCloud.shared
    @State private var live = CloudLive.shared
    @State private var serverText = KodaCloud.shared.server
    @State private var words: String?
    @State private var busy = false
    @State private var message: String?
    @State private var pairing: CloudPairingSession?
    @State private var joinSheet = false
    @State private var recoverSheet = false
    @State private var confirmLeave = false
    @State private var confirmDelete = false
    @State private var confirmCreate = false
    @State private var renaming: CloudAccount.DeviceInfo?
    @State private var renameText = ""
    @State private var removing: CloudAccount.DeviceInfo?
    @State private var remote: String?
    @State private var sending: CloudLiveCore.Item?

    var body: some View {
        Form {
            if cloud.hasAccount { accountSections } else { setupSections }
        }
        .navigationTitle("Koda Cloud")
        .onAppear { cloud.openActiveProfile(); if cloud.hasAccount { cloud.syncSoon(0.5) } }
        .sheet(item: $pairing.animation()) { CloudPairingSheet(session: $0) }
        .sheet(isPresented: $joinSheet) { CloudJoinSheet(server: serverText) { pairing = $0 } }
        .sheet(isPresented: $recoverSheet) { CloudRecoverSheet(server: serverText) }
        .sheet(isPresented: Binding(get: { words != nil }, set: { if !$0 { words = nil } })) { CloudWordsSheet(words: words ?? "") }
        .sheet(isPresented: Binding(get: { remote != nil }, set: { if !$0 { remote = nil } })) { CloudRemoteSheet(peer: remote ?? "") }
        .sheet(isPresented: Binding(get: { sending != nil }, set: { if !$0 { sending = nil } })) {
            if let sending { CloudSendSheet(item: sending) }
        }
        .alert("Couldn't finish", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(message ?? "") }
        .alert("Rename device", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $renameText)
            Button("Rename") { if let d = renaming { act { try await cloud.rename(deviceId: d.id, to: renameText) } } }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Remove this device?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
            Button("Remove", role: .destructive) { if let d = removing { act { try await cloud.removeDevice(d.id) } } }
        } message: {
            Text("It stops syncing and can't read anything written after this. The account moves to new keys.")
        }
    }

    // MARK: No account yet

    @ViewBuilder private var setupSections: some View {
        Section {
            TextField("Server", text: $serverText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .environment(\.layoutDirection, .leftToRight)
        } header: { Text("Server") } footer: {
            Text("Koda Cloud is end-to-end encrypted: the server keeps your library sealed and can't read it. The default server is \(KodaCloud.defaultServer).")
        }
        Section {
            Button("Join from another device", systemImage: "qrcode.viewfinder") { joinSheet = true }
            Button("Create an account", systemImage: "person.badge.plus") { confirmCreate = true }
                .disabled(busy)
            Button("Recover with your 24 words", systemImage: "key") { recoverSheet = true }
        } footer: {
            Text("To join, open Koda Cloud on a device that's already in your account, choose Add a device, and scan the code it shows.")
        }
        .confirmationDialog("Create a Koda Cloud account?", isPresented: $confirmCreate, titleVisibility: .visible) {
            Button("Create") {
                act {
                    words = try await cloud.createAccount(server: serverText)
                }
            }
        } message: {
            Text("You'll see 24 recovery words once. Write them down: they're the only way back in if you lose every device.")
        }
    }

    // MARK: With an account

    @ViewBuilder private var accountSections: some View {
        Section {
            if cloud.isRemoved {
                Label("This device was removed from your Koda Cloud account.", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            LabeledContent("Server", value: cloud.origin?.replacingOccurrences(of: "https://", with: "") ?? "")
            LabeledContent("Last synced") {
                if cloud.isSyncing { ProgressView() }
                else if let ms = cloud.lastSyncedMs { Text(Date(timeIntervalSince1970: Double(ms) / 1000), style: .relative) }
                else { Text("Not yet") }
            }
            if let e = cloud.lastError { Text(e).font(.footnote).foregroundStyle(.red) }
            Button("Sync now", systemImage: "arrow.triangle.2.circlepath") { cloud.syncNow() }.disabled(cloud.isSyncing)
        } header: { Text("Koda Cloud") } footer: {
            Text("Likes, saved albums and playlists, your playlists, history, your profile's name and what's kept offline sync, sealed so only your devices read them.")
        }
        if let plan = cloud.plan { planSection(plan) }
        if !cloud.staleDevices.isEmpty {
            Section("Not seen for a long time") {
                ForEach(cloud.staleDevices) { d in
                    HStack {
                        Text(d.name ?? String(localized: "Unnamed device"))
                        Spacer()
                        Button("Remove", role: .destructive) { removing = d }.buttonStyle(.borderless)
                        Button("Not now") { cloud.keepStaleDevice(d) }.buttonStyle(.borderless)
                    }
                }
            }
        }
        onNowSection
        devicesSection
        sentSection
        keptOfflineSection
        Section {
            Button("New recovery words", systemImage: "key.horizontal") { act { words = try await cloud.replaceRecoveryWords() } }
            Button("Leave on this device", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmLeave = true }
            Button("Delete the account", systemImage: "trash", role: .destructive) { confirmDelete = true }
        } footer: {
            Text("New words replace the old ones, which stop working. Leaving keeps the account and your other devices.")
        }
        .confirmationDialog("Leave Koda Cloud on this device?", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("Leave", role: .destructive) { cloud.leave() }
        }
        .confirmationDialog("Delete your Koda Cloud account?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete for good", role: .destructive) { act { try await cloud.deleteAccount() } }
        } message: {
            Text("Everything the server holds for it goes now, on every device. Your library on each device stays.")
        }
    }

    private func mb(_ bytes: UInt64) -> String { String(format: "%.1f", Double(bytes) / 1_048_576) }

    private func planSection(_ plan: CloudPlan) -> some View {
        Section {
            if !plan.plan.isEmpty { LabeledContent("Plan", value: plan.plan.capitalized) }
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Storage", value: String(localized: "\(mb(plan.syncBytes)) of \(mb(plan.syncBytesLimit)) MB"))
                ProgressView(value: Double(plan.syncBytes), total: Double(max(plan.syncBytesLimit, 1)))
            }
            LabeledContent("Devices", value: "\(plan.devices) / \(plan.deviceLimit)")
            LabeledContent("Restore history", value: String(localized: "\(plan.restoreDays) days"))
            if plan.readOnly {
                Text("This device is past the plan's device limit, so it only receives changes.").font(.footnote).foregroundStyle(.orange)
            }
        } header: { Text("Your plan") }
    }

    @ViewBuilder private var onNowSection: some View {
        let others = live.peers.values.sorted { $0.id < $1.id }
        Section {
            if live.status == .superseded {
                Button("Another install of this device took over. Reconnect", systemImage: "bolt.horizontal") { live.reconnect() }
            } else if others.isEmpty {
                Text(live.status == .connected ? String(localized: "No other device is on now.") : String(localized: "Connecting…")).foregroundStyle(.secondary)
            }
            ForEach(others) { p in
                Button { remote = p.id } label: {
                    HStack {
                        Image(systemName: p.isPlaying ? "speaker.wave.2.fill" : "laptopcomputer.and.iphone")
                        VStack(alignment: .leading) {
                            Text(live.name(of: p.id)).foregroundStyle(.primary)
                            if p.isPlaying, let item = p.presence?.item {
                                Text("\(item.title) · \(item.artist)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            } else {
                                Text("Idle").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            if let f = live.failure { Text(f).font(.footnote).foregroundStyle(.red) }
            if let song = MusicPlayer.shared.current, CloudLibraryMap.travels(song), cloud.devices.contains(where: { $0.active && !$0.thisDevice }) {
                Button("Send what's playing to a device", systemImage: "arrow.up.forward.circle") { sending = CloudLive.item(song) }
            }
        } header: { Text("On now") }
    }

    private var devicesSection: some View {
        Section {
            ForEach(cloud.devices.filter(\.active)) { d in
                HStack {
                    Image(systemName: icon(d.platform))
                    VStack(alignment: .leading) {
                        Text(d.name ?? String(localized: "Unnamed device"))
                        Text(seenText(d)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    if !d.thisDevice { Button("Remove", role: .destructive) { removing = d } }
                    Button("Rename") { renameText = d.name ?? ""; renaming = d }
                }
                .contextMenu {
                    Button("Rename", systemImage: "pencil") { renameText = d.name ?? ""; renaming = d }
                    if !d.thisDevice { Button("Remove", systemImage: "minus.circle", role: .destructive) { removing = d } }
                }
            }
            let atLimit = cloud.plan.map { $0.deviceLimit > 0 && $0.devices >= $0.deviceLimit } ?? false
            Button("Add a device", systemImage: "qrcode") {
                let s = CloudPairingSession(role: .addDevice)
                s.startAddingDevice()
                pairing = s
            }
            .disabled(atLimit || cloud.isRemoved)
            if atLimit { Text("Your plan's device limit is reached. Remove a device you no longer use to add another.").font(.footnote).foregroundStyle(.secondary) }
        } header: { Text("Devices") } footer: {
            Text("Adding a device shows a QR code here. Scan it with the other device, then check that both screens show the same six digits.")
        }
    }

    @ViewBuilder private var sentSection: some View {
        if !live.sent.isEmpty {
            Section("Sent from your devices") {
                ForEach(live.sent) { s in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(s.item.title.isEmpty ? s.item.youtubeId : s.item.title)
                            if let from = s.from { Text("From \(from)").font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        Button("Play") {
                            let item = s.item
                            live.sent.removeAll { $0.id == s.id }
                            live.carryOutSent("play_item", item, from: nil)
                        }.buttonStyle(.borderless)
                    }
                    .swipeActions { Button("Dismiss", role: .destructive) { live.sent.removeAll { $0.id == s.id } } }
                }
            }
        }
    }

    @ViewBuilder private var keptOfflineSection: some View {
        let library = LibraryStore.shared
        let saved = library.data.savedCollections.compactMap { c in CloudLibraryMap.savedKey(c).map { (c.title, $0) } }
        let own = library.data.playlists.map { ($0.name, "own:" + CloudLibraryMap.canonicalUUID($0.id)) }
        if !saved.isEmpty || !own.isEmpty {
            Section {
                ForEach(own + saved, id: \.1) { title, key in
                    Toggle(isOn: Binding(get: { cloud.isKeptOffline(key) }, set: { cloud.setKeptOffline(key, $0) })) {
                        VStack(alignment: .leading) {
                            Text(title)
                            if CloudKeeper.shared.isWaitingForWiFi(key) { Text("Waiting for Wi-Fi").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            } header: {
                Text(cloud.serverKeeps(KodaCloud.keepOffline) ? "Keep offline everywhere" : "Keep offline")
            } footer: {
                Text("Kept songs download on each of your devices, and new songs added later download too. Marks from another device wait for Wi-Fi.")
            }
        }
    }

    private func icon(_ platform: String?) -> String {
        switch platform {
        case "android": "candybarphone"
        case "ios": "iphone"
        case "macos": "laptopcomputer"
        case "windows": "pc"
        default: "questionmark.square.dashed"
        }
    }

    private func seenText(_ d: CloudAccount.DeviceInfo) -> String {
        if d.thisDevice { return String(localized: "This device") }
        guard let seen = cloud.lastSeen(d) else { return "" }
        if seen == 0 { return String(localized: "Not seen yet") }
        let when = Date(timeIntervalSince1970: Double(seen) / 1000).formatted(.relative(presentation: .named))
        return String(localized: "Last seen \(when)")
    }

    private func act(_ body: @escaping () async throws -> Void) {
        busy = true
        Task {
            do { try await body() }
            catch let f as CloudHTTP.Failure { message = f.friendly }
            catch let e as CloudError { message = KodaCloud.describe(e) }
            catch { message = error.localizedDescription }
            busy = false
        }
    }
}

extension CloudPairingSession: Identifiable {
    nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}

/// The 24 recovery words, shown once.
struct CloudWordsSheet: View {
    let words: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Write these words down, in order, and keep them somewhere safe. They're shown only now. Anyone with them can open your account.")
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                        ForEach(Array(words.split(separator: " ").enumerated()), id: \.offset) { i, w in
                            Text("\(i + 1). \(w)").font(.body.monospaced())
                        }
                    }
                    .environment(\.layoutDirection, .leftToRight)
                    .privacySensitive()
                }
                .padding()
            }
            .navigationTitle("Recovery words")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("I wrote them down") { dismiss() } } }
            .interactiveDismissDisabled()
        }
    }
}

/// Joining an account: scan the other device's QR code, or type its code.
struct CloudJoinSheet: View {
    let server: String
    let start: (CloudPairingSession) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var code = ""
    @State private var scanning = true

    var body: some View {
        NavigationStack {
            Form {
                if scanning {
                    Section {
                        CloudQRScanner { link in
                            let s = CloudPairingSession(role: .join)
                            s.startJoining(link: link)
                            dismiss()
                            start(s)
                        }
                        .frame(height: 320)
                        .listRowInsets(EdgeInsets())
                    } footer: {
                        Text("On the other device, open Koda Cloud and choose Add a device, then point the camera at the code it shows.")
                    }
                }
                Section {
                    TextField("8-character code", text: $code)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                        .environment(\.layoutDirection, .leftToRight)
                    Button("Join") {
                        let s = CloudPairingSession(role: .join)
                        s.startJoining(code: code, server: server)
                        dismiss()
                        start(s)
                    }
                    .disabled(code.filter { $0.isLetter || $0.isNumber }.count != 8)
                } header: { Text("No camera? Type the code") } footer: {
                    Text("A typed code joins on \(server).")
                }
            }
            .navigationTitle("Join from another device")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }
}

/// Recovering with the 24 words.
struct CloudRecoverSheet: View {
    @State var server: String
    @Environment(\.dismiss) private var dismiss
    @State private var words = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField("Server", text: $server).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                }
                Section {
                    TextEditor(text: $words)
                        .frame(minHeight: 140)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .environment(\.layoutDirection, .leftToRight)
                        .privacySensitive()
                } header: { Text("Your 24 words") } footer: {
                    Text("This device joins the account and the account moves to new keys. Then remove the devices you lost.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Recover")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if busy { ProgressView() } else {
                        Button("Recover") {
                            busy = true
                            Task {
                                do { try await KodaCloud.shared.recover(server: server, words: words); dismiss() }
                                catch let f as CloudHTTP.Failure { error = f.friendly }
                                catch let e as CloudError { error = KodaCloud.describe(e) }
                                catch { self.error = error.localizedDescription }
                                busy = false
                            }
                        }
                        .disabled(words.split(whereSeparator: \.isWhitespace).count != 24)
                    }
                }
            }
        }
    }
}

/// One pairing attempt on screen: the QR code and code, then the six digits to compare.
struct CloudPairingSheet: View {
    let session: CloudPairingSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                switch session.phase {
                case .starting:
                    ProgressView("Starting…")
                case .showingCode(let code, let link):
                    CloudQRCodeView(text: link).frame(width: 240, height: 240)
                    Text(code).font(.title.monospaced().bold()).environment(\.layoutDirection, .leftToRight).textSelection(.enabled)
                    Text("Scan this with the new device's camera in Koda Cloud, Join from another device, or type the code there.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary)
                case .comparing(let digits):
                    digitsView(digits)
                    Text(session.role == .addDevice ? "Add the device showing these digits?" : "Do both screens show the same digits?")
                        .multilineTextAlignment(.center)
                    HStack {
                        Button("They don't match", role: .destructive) { session.cancel() }.buttonStyle(.bordered)
                        Button("They match") { session.confirm() }.buttonStyle(.borderedProminent)
                    }
                case .waiting(let digits):
                    digitsView(digits)
                    ProgressView("Waiting for the other device…")
                case .finishing:
                    ProgressView("Finishing…")
                case .done:
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 64)).foregroundStyle(.green)
                    Text(session.role == .addDevice ? "The device was added." : "This device is in your Koda Cloud account now.")
                        .multilineTextAlignment(.center)
                case .failed(let reason):
                    Image(systemName: "xmark.octagon.fill").font(.system(size: 64)).foregroundStyle(.red)
                    Text(reason).multilineTextAlignment(.center)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(session.role == .addDevice ? "Add a device" : "Join Koda Cloud")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(session.isFinished ? "Done" : "Cancel") { session.dispose(); dismiss() }
                }
            }
            .interactiveDismissDisabled(!session.isFinished)
        }
    }

    private func digitsView(_ d: String) -> some View {
        Text(String(d.prefix(3)) + " " + String(d.suffix(3)))
            .font(.system(size: 48, weight: .bold, design: .monospaced))
            .environment(\.layoutDirection, .leftToRight)
            .accessibilityLabel(d.map(String.init).joined(separator: " "))
    }
}

/// Another device's controls: what plays there, its progress and transport, and Play here.
struct CloudRemoteSheet: View {
    let peer: String
    @State private var live = CloudLive.shared
    @Environment(\.dismiss) private var dismiss
    @State private var scrub: Double?

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let p = live.peers[peer]?.presence
                let pending = live.pending[peer]
                VStack(spacing: 20) {
                    if let item = p?.item {
                        AsyncImage(url: URL(string: item.artworkURL)) { $0.resizable().scaledToFill() } placeholder: { Color.secondary.opacity(0.2) }
                            .frame(width: 200, height: 200).clipShape(.rect(cornerRadius: 16))
                        Text(item.title).font(.headline)
                        Text(item.artist).foregroundStyle(.secondary)
                        let duration = Double(max(item.durationMs, 1)) / 1000
                        Slider(value: Binding(get: { scrub ?? position(p) }, set: { scrub = $0 }), in: 0...duration) { editing in
                            if !editing, let s = scrub { live.command(.seek, peer: peer, positionMs: Int64(s * 1000)) }
                            if !editing { Task { try? await Task.sleep(for: .seconds(2)); scrub = nil } }
                        }
                        HStack(spacing: 40) {
                            Button { live.command(.previous, peer: peer) } label: { Image(systemName: "backward.fill") }
                            Button { live.command(p?.playing == true ? .pause : .play, peer: peer) } label: {
                                if pending?.action == .play || pending?.action == .pause { ProgressView() }
                                else { Image(systemName: p?.playing == true ? "pause.fill" : "play.fill") }
                            }
                            Button { live.command(.next, peer: peer) } label: { Image(systemName: "forward.fill") }
                        }
                        .font(.title)
                        .environment(\.layoutDirection, .leftToRight)
                        Button("Play here", systemImage: "iphone.radiowaves.left.and.right") { live.playHere(peer); dismiss() }
                            .buttonStyle(.borderedProminent)
                            .disabled(live.takingFrom != nil)
                    } else {
                        Text("Nothing is playing there.").foregroundStyle(.secondary)
                    }
                    if let f = live.failure { Text(f).foregroundStyle(.red).font(.footnote) }
                }
                .padding()
            }
            .navigationTitle(live.name(of: peer))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func position(_ p: CloudLiveCore.Presence?) -> Double {
        guard let p else { return 0 }
        var ms = Double(p.positionMs)
        if p.playing, let a = KodaCloud.shared.account {
            ms += Double(a.serverNow(KodaCloud.nowMs) - p.atServerMs) * Double(p.ratePermille) / 1000
        }
        return max(0, min(ms, Double(p.item?.durationMs ?? 0))) / 1000
    }
}

/// Send a song, video, album, playlist or artist to another of the account's devices, to play or
/// open there. Other screens can show this sheet with the item they offer.
struct CloudSendSheet: View {
    let item: CloudLiveCore.Item
    @State private var cloud = KodaCloud.shared
    @State private var live = CloudLive.shared
    @State private var result: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(cloud.devices.filter { $0.active && !$0.thisDevice }) { d in
                    Section(d.name ?? String(localized: "Unnamed device")) {
                        Button("Play there", systemImage: "play") { send(d.id, play: true) }
                        Button("Open there", systemImage: "arrow.up.forward.app") { send(d.id, play: false) }
                    }
                }
                if let result { Text(result).foregroundStyle(.secondary) }
            }
            .navigationTitle("Send to a device")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func send(_ id: String, play: Bool) {
        Task {
            switch await live.send(item, to: id, play: play) {
            case .sent: dismiss()
            case .queued: result = String(localized: "It's on its way: \(live.name(of: id)) takes it when it next connects.")
            case .unreachable: result = String(localized: "\(live.name(of: id)) can't be reached now.")
            }
        }
    }
}
