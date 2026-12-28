import SwiftUI
import UniformTypeIdentifiers

/// A profile's face: its emoji on a disc of its colour.
struct ProfileAvatar: View {
    var profile: KodaProfile
    var size: CGFloat = 32

    var body: some View {
        Text(profile.emoji)
            .font(.system(size: size * 0.55))
            .frame(width: size, height: size)
            .background(Color(hue: profile.hue, saturation: 0.55, brightness: 0.9).gradient, in: Circle())
            .accessibilityHidden(true)
    }
}

/// Settings › Profiles and Settings › Subscriptions (import from NewPipe or Google Takeout).
struct ProfilesSettingsSection: View {
    var query: String
    @Environment(LibraryStore.self) private var library
    @State private var editing: EditTarget?
    @State private var pendingDelete: KodaProfile?
    @State private var showImporter = false
    @State private var importing = false
    @State private var importMessage: String?

    private static let keywords = "profile profiles family switch user person newpipe pipepipe tubular takeout import subscriptions channels follow ملف شخصي ملفات العائلة اشتراكات قنوات استيراد"
    private static let titles: [String.LocalizationValue] = ["Profiles", "Add profile", "Import subscriptions…", "Subscriptions"]

    private var matches: Bool {
        guard !query.isEmpty else { return true }
        let text = Self.keywords + " " + Self.titles.map { String(localized: $0) }.joined(separator: " ")
        return text.localizedStandardContains(query) || query.split(separator: " ").allSatisfy { text.localizedStandardContains($0) }
    }

    enum EditTarget: Identifiable {
        case new, existing(KodaProfile)
        var id: String { if case .existing(let p) = self { p.id.uuidString } else { "new" } }
    }

    var body: some View {
        if matches {
            let profiles = library.profiles
            Section {
                ForEach(profiles.profiles) { p in
                    Button { library.switchProfile(to: p.id) } label: {
                        HStack(spacing: 12) {
                            ProfileAvatar(profile: p, size: 34)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).foregroundStyle(.primary)
                                Text(accountName(p)).font(KodaFont.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if p.id == profiles.activeId {
                                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityLabel("Active profile")
                            }
                        }
                    }
                    .swipeActions {
                        if profiles.profiles.count > 1 {
                            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = p }
                        }
                        Button("Edit", systemImage: "pencil") { editing = .existing(p) }
                    }
                    .contextMenu {
                        Button("Edit", systemImage: "pencil") { editing = .existing(p) }
                        if profiles.profiles.count > 1 {
                            Button("Delete", systemImage: "trash", role: .destructive) { pendingDelete = p }
                        }
                    }
                }
                Button("Add profile", systemImage: "person.crop.circle.badge.plus") { editing = .new }
                    .disabled(profiles.roster == nil)
            } header: { Text("Profiles") } footer: {
                Text("Each profile keeps its own likes, playlists, history, follows and downloads list, and can be signed into its own YouTube account. Settings and downloaded files are shared.")
            }
            Section {
                Button(action: { showImporter = true }) {
                    HStack {
                        Label("Import subscriptions…", systemImage: "square.and.arrow.down")
                        if importing { Spacer(); ProgressView() }
                    }
                }
                .disabled(importing)
            } header: { Text("Subscriptions") } footer: {
                Text("Follow channels without an account, or bring them over from NewPipe: a NewPipe, PipePipe or Tubular export or backup (.json or .zip), or a Google Takeout subscriptions.csv.")
            }
            .fileImporter(isPresented: $showImporter, allowedContentTypes: Self.importTypes) { result in
                if case .success(let url) = result { runImport(url) }
            }
            .sheet(item: $editing) { target in
                ProfileEditor(target: target)
            }
            .confirmationDialog(Text("Delete this profile?"), isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible, presenting: pendingDelete) { p in
                Button("Delete \(p.name)", role: .destructive) { library.deleteProfile(p.id) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Its likes, playlists, history and follows leave this iPhone's list of profiles. Downloaded files other profiles use stay.")
            }
            .alert(Text("Import finished"), isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(importMessage ?? "") }
        }
    }

    static let importTypes: [UTType] = [.json, .commaSeparatedText, .zip, .xml, .plainText, .data]

    private func accountName(_ p: KodaProfile) -> String {
        guard let id = p.accountId, let account = AccountModel.shared.accounts.first(where: { $0.id == id }) else {
            return String(localized: "No YouTube account")
        }
        return account.name ?? account.handle ?? String(localized: "YouTube account")
    }

    private func runImport(_ url: URL) {
        importing = true
        Task {
            defer { importing = false }
            do {
                let summary = try await SubscriptionImporter.run(url, library: library)
                importMessage = Self.message(for: summary)
            } catch {
                importMessage = error.localizedDescription
            }
        }
    }

    static func message(for s: SubscriptionImporter.Summary) -> String {
        if s.added == 0 && s.existing == 0 && s.unresolved == 0 && s.foreign == 0 {
            return String(localized: "No channels were found in that file. Pick a NewPipe export or backup, or a Google Takeout subscriptions.csv.")
        }
        var lines = [String(localized: "Added \(s.added) channels, \(s.existing) already followed.")]
        if s.unresolved > 0 { lines.append(String(localized: "\(s.unresolved) channels couldn't be found.")) }
        if s.foreign > 0 { lines.append(String(localized: "Channels from other services were skipped: A! only plays YouTube.")) }
        return lines.joined(separator: "\n")
    }
}

/// New profile, or editing one: name, emoji, colour and YouTube account.
struct ProfileEditor: View {
    var target: ProfilesSettingsSection.EditTarget
    @Environment(LibraryStore.self) private var library
    @Environment(AccountModel.self) private var accounts
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var emoji = KodaProfile.emojis[0]
    @State private var colour = 0
    @State private var accountId: UUID?
    @State private var loaded = false

    private var existing: KodaProfile? { if case .existing(let p) = target { p } else { nil } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        ProfileAvatar(profile: KodaProfile(name: name, emoji: emoji, colour: colour), size: 84)
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    TextField("Name", text: $name)
                }
                Section("Emoji") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 8), spacing: 10) {
                        ForEach(KodaProfile.emojis, id: \.self) { e in
                            Button { emoji = e } label: {
                                Text(e).font(.title2).frame(width: 36, height: 36)
                                    .background(emoji == e ? Color.accentColor.opacity(0.25) : .clear, in: Circle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                Section("Colour") {
                    HStack {
                        ForEach(KodaProfile.colours.indices, id: \.self) { i in
                            Button { colour = i } label: {
                                Circle().fill(Color(hue: KodaProfile.colours[i], saturation: 0.55, brightness: 0.9).gradient)
                                    .frame(width: 30, height: 30)
                                    .overlay { if colour == i { Image(systemName: "checkmark").font(.caption.bold()).foregroundStyle(.white) } }
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                        }
                    }
                }
                Section {
                    Picker("YouTube account", selection: $accountId) {
                        Text("None").tag(UUID?.none)
                        ForEach(accounts.accounts) { a in
                            Text(a.name ?? a.handle ?? String(localized: "YouTube account")).tag(UUID?.some(a.id))
                        }
                    }
                } footer: {
                    Text("Switching to this profile signs into this account, or signs out with None. Add accounts in Settings › Account.")
                }
            }
            .navigationTitle(existing == nil ? Text("New profile") : Text("Edit profile"))
            .m3ListBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "Create" : "Save") { save() }
                }
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                if let p = existing {
                    name = p.name; emoji = p.emoji; colour = p.colour; accountId = p.accountId
                } else {
                    colour = library.profiles.profiles.count % KodaProfile.colours.count
                    emoji = KodaProfile.emojis[library.profiles.profiles.count % KodaProfile.emojis.count]
                }
            }
        }
    }

    private func save() {
        if var p = existing {
            let accountChanged = p.accountId != accountId
            p.name = name; p.emoji = emoji; p.colour = colour; p.accountId = accountId
            library.profiles.update(p)
            // The active profile's account changed here: sign into it now.
            if accountChanged, p.id == library.profiles.activeId, AccountSession.shared.active?.id != accountId {
                AccountSession.shared.switchTo(accountId)
            }
        } else {
            library.createProfile(name: name, emoji: emoji, colour: colour, accountId: accountId)
        }
        dismiss()
    }
}

/// The Library's profile button: the active profile's face, a menu to switch, add or manage.
struct ProfileSwitcherMenu: View {
    @Environment(LibraryStore.self) private var library
    @State private var adding = false

    var body: some View {
        let profiles = library.profiles
        if let active = profiles.active {
            Menu {
                Section(active.name) {
                    ForEach(profiles.profiles) { p in
                        Button { library.switchProfile(to: p.id) } label: {
                            if p.id == active.id {
                                Label { Text(verbatim: "\(p.emoji) \(p.name)") } icon: { Image(systemName: "checkmark") }
                            } else {
                                Text(verbatim: "\(p.emoji) \(p.name)")
                            }
                        }
                    }
                }
                Button("Add profile", systemImage: "person.crop.circle.badge.plus") { adding = true }
            } label: {
                ProfileAvatar(profile: active, size: 28)
            }
            .accessibilityLabel(Text("Profile: \(active.name)"))
            .sheet(isPresented: $adding) { ProfileEditor(target: .new) }
        }
    }
}

extension View {
    /// The profile switcher in the navigation bar, for the Library tab.
    func profileSwitcherToolbar() -> some View {
        toolbar { ToolbarItem(placement: .topBarLeading) { ProfileSwitcherMenu() } }
    }
}
