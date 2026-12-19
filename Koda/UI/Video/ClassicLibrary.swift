import SwiftUI

struct ClassicLibrary: View {
    @Environment(AccountModel.self) private var account
    @Environment(LibraryStore.self) private var library
    @Environment(AppState.self) private var app
    @Environment(VideoPlayerModel.self) private var player
    @Environment(\.colorScheme) private var scheme
    @State private var category = "Recents"
    private var history: [Video] { library.filtered(library.data.videoHistory.prefix(12).map(\.video)) }
    private var gold: Color { scheme == .dark ? Color(red: 0.98, green: 0.93, blue: 0.79) : Color(red: 0.32, green: 0.23, blue: 0.07) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 21) {
                ClassicHeader(profile: true)
                HStack(spacing: 16) {
                    if let avatar = account.active?.avatar {
                        Artwork(url: URL(string: avatar), cornerRadius: 36, placeholderIcon: "person.fill").frame(width: 72, height: 72)
                    } else if let active = library.activeProfile {
                        ProfileAvatar(profile: active, size: 72)
                    } else {
                        Image(systemName: "person.crop.circle.fill").font(.system(size: 64)).foregroundStyle(gold)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: account.active?.name ?? library.activeProfile?.name ?? "A!")
                            .font(.title.bold()).fontWidth(.condensed).lineLimit(2)
                        if let handle = account.active?.handle, handle.hasPrefix("@") {
                            Text(verbatim: handle).font(.subheadline).foregroundStyle(gold).lineLimit(1)
                        }
                    }
                    Spacer()
                    if account.isSignedIn || library.profiles.profiles.count > 1 { ProfileSwitcherMenu() }
                }.padding(.horizontal)
                Button {
                    if let handle = account.active?.handle, handle.hasPrefix("@"),
                       let url = URL(string: "https://www.youtube.com/" + handle) {
                        UIApplication.shared.open(url)
                    } else if account.isSignedIn { app.tab = .settings }
                    else { account.showSignIn = true }
                } label: {
                    Text(account.isSignedIn ? (account.active?.handle?.hasPrefix("@") == true ? "View channel" : "Accounts") : "Sign in")
                        .font(.headline).frame(maxWidth: .infinity, minHeight: 42).foregroundStyle(ClassicPalette.background)
                        .background(gold, in: Capsule())
                }.padding(.horizontal)
                NavigationLink(value: Route.videoHistory) {
                    HStack { Text("History"); Image(systemName: "chevron.forward").font(.headline).foregroundStyle(.secondary) }
                }.font(.title2.bold()).fontWidth(.condensed).padding(.horizontal)
                if !history.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 16) {
                            ForEach(history) { v in historyCard(v) }
                        }.padding(.horizontal)
                    }
                }
                Text("Library").font(.title2.bold()).fontWidth(.condensed).padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(["Recents", "Playlists", "Music", "Downloads"], id: \.self) { name in
                            Button {
                                if name == "Music" { app.mode = .music } else { category = name }
                            } label: {
                                Text(String(localized: String.LocalizationValue(name))).font(.subheadline.bold())
                                    .padding(.horizontal, 13).frame(minHeight: 35)
                                    .background(.primary.opacity(category == name ? 0.17 : 0.09), in: RoundedRectangle(cornerRadius: 9))
                            }.accessibilityAddTraits(category == name ? .isSelected : [])
                        }
                    }.padding(.horizontal)
                }
                rows.padding(.horizontal)
            }
            .padding(.bottom, 24)
        }
        .buttonStyle(.plain)
        .background {
            LinearGradient(colors: [gold.opacity(scheme == .dark ? 0.02 : 0.05), .clear],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            RadialGradient(colors: [Color(red: 0.76, green: 0.54, blue: 0.06).opacity(scheme == .dark ? 0.24 : 0.18), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 540).ignoresSafeArea()
        }
        .videoPageBackground(.classic)
        .toolbar(.hidden, for: .navigationBar)
    }

    @ViewBuilder private var rows: some View {
        if category != "Playlists" {
            row(.videoDownloads, "Downloads", "arrow.down.circle", .indigo, VideoDownloadManager.shared.items.first?.video)
            row(.offline, "Available offline", "internaldrive", .teal)
        }
        if category != "Downloads" {
            row(.watchLater, "Watch Later", "clock", .blue, library.data.watchLater.first?.video)
            row(.likedVideos, "Liked videos", "hand.thumbsup", .pink, library.data.likedVideos.first?.video)
            if account.isSignedIn {
                row(.videoPlaylist("WL", String(localized: "Watch Later")), "YouTube · Watch Later", "play.rectangle", .red)
                row(.videoPlaylist("LL", String(localized: "Liked videos")), "YouTube · Liked videos", "heart", .red)
                row(.accountHistory, "Watch history", "clock.arrow.circlepath", .orange)
            }
            if category == "Recents" {
                row(.subscriptionsManage, "Subscriptions", "person.2", .green)
                row(.hidden, "Hidden & blocked", "eye.slash", .gray)
            }
        }
    }

    private func row(_ route: Route, _ title: LocalizedStringKey, _ icon: String, _ color: Color, _ video: Video? = nil) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.36))
                    if let video { Artwork(url: video.thumbnailURL, cornerRadius: 10).opacity(0.55) }
                    Image(systemName: icon).font(.title2).foregroundStyle(.white).shadow(radius: 4)
                }
                .frame(width: 132, height: 74).background(Color.black, in: RoundedRectangle(cornerRadius: 10))
                .background { RoundedRectangle(cornerRadius: 10).fill(color.opacity(0.7)).padding(.horizontal, 8).offset(y: -6) }
                Text(title).font(.headline).multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }
    }

    private func historyCard(_ v: Video) -> some View {
        Button { player.open(v, queue: history) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Artwork(url: v.thumbnailURL, cornerRadius: 8).frame(width: 148, height: 83)
                    .overlay(alignment: .bottomTrailing) {
                        if let time = v.durationText {
                            Text(LocaleDigits.localize(time)).font(.caption.bold()).foregroundStyle(.white)
                                .padding(.horizontal, 6).background(.black.opacity(0.76), in: Capsule()).padding(5)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let entry = library.data.videoHistory.first(where: { $0.id == v.id }),
                           let fraction = WatchProgress.fraction(of: entry) {
                            ProgressView(value: fraction).tint(ClassicPalette.red).environment(\.layoutDirection, .leftToRight)
                        }
                    }.clipShape(RoundedRectangle(cornerRadius: 8))
                Text(v.title).font(.subheadline.bold()).lineLimit(2)
                VideoMetadataLine(video: v, caption: v.channel).font(.caption).foregroundStyle(.secondary)
            }.multilineTextAlignment(.leading).frame(width: 148, alignment: .leading)
        }.contextMenu {
            Button("Watch Later", systemImage: "bookmark") { library.toggleWatchLater(v) }
            Button("Play as Audio", systemImage: "headphones") { MusicPlayer.shared.play([v.asSong], radio: true) }
        }
    }
}
