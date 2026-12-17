import SwiftUI

/// Search history is only shown before typing. While editing, the first row
/// always searches the literal input, including when suggestions are offline.
struct SearchStart: View {
    let mode: AppMode
    let query: String
    let suggestions: [String]
    var theme: VideoTheme = .standard
    let run: (String) -> Void
    let fill: (String) -> Void

    @Environment(AppState.self) private var app
    @Environment(LibraryStore.self) private var library
    @AppStorage(RecentSearches.enabledKey) private var saveSearches = true
    @AppStorage("contentRegion") private var region = Locale.current.region?.identifier ?? "US"
    @ScaledMetric(relativeTo: .headline) private var tileHeight = 106.0
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let text = RecentSearches.cleaned(query) {
            Button { run(text) } label: {
                Label("Search for “\(text)”", systemImage: "magnifyingglass")
                    .font(theme.font.headline).multilineTextAlignment(.leading).lineLimit(2)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            let matches = RecentSearches.deduplicated(suggestions).filter { RecentSearches.matchKey($0) != RecentSearches.matchKey(text) }
            if !matches.isEmpty {
                Section("Suggestions") {
                    ForEach(matches, id: \.self) { suggestion in
                        SearchTermRow(query: suggestion, recent: false, font: theme.font, run: run, fill: fill)
                    }
                }
            }
        } else {
            let recent = saveSearches && !IncognitoMode.isOn ? library.recentSearches(mode) : []
            if !recent.isEmpty {
                RecentSearchesSection(searches: recent, font: theme.font, run: run, fill: fill,
                                      delete: { library.removeSearch($0, mode: mode) },
                                      clearAll: { library.clearSearches(mode) })
            }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 270 : 148), spacing: Spacing.s)],
                          spacing: Spacing.s) {
                    if mode == .music {
                        ForEach(RegionalCatalog.categories(for: region)) { category in
                            // Multiple NavigationLinks in one List row can all activate together.
                            Button {
                                let route = RegionalCategoryRoute(category: category, region: region)
                                app.paths[.search, default: NavigationPath()].append(route)
                            } label: {
                                CategoryTile(category: category, covers: []).frame(height: tileHeight)
                            }
                            .buttonStyle(CategoryCardButtonStyle())
                        }
                    } else {
                        ForEach(VideoTopic.all.filter { $0.source != .forYou }) { topic in
                            videoTopic(topic.title, icon: topic.icon, color: topicColor(topic.key))
                        }
                        videoTopic(String(localized: "Podcasts"), icon: "mic.fill", color: .indigo)
                    }
                }
                .padding(.bottom, Spacing.l)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.clear)
            } header: {
                Text("Explore").font(theme.font.title3Bold).foregroundStyle(Color.primary).textCase(nil)
            }
        }
    }

    private func topicColor(_ key: String) -> Color {
        switch key {
        case "Hype": .orange
        case "Music": .purple
        case "Gaming": .indigo
        case "News": .blue
        case "Sports": .green
        case "Live": .red
        case "Tech": .teal
        case "Learning": .cyan
        case "Fashion & Beauty": .pink
        default: .accentColor
        }
    }

    private func videoTopic(_ title: String, icon: String, color: Color) -> some View {
        Button { run(title) } label: {
            HStack(spacing: Spacing.xs) {
                Image(systemName: icon)
                    .font(theme.font.title3)
                    .foregroundStyle(theme.isClassic ? ClassicPalette.red : color)
                    .frame(width: 30)
                    .accessibilityHidden(true)
                Text(title).font(theme.font.headline).multilineTextAlignment(.leading)
            }
            .padding(Spacing.s)
            .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
            .background {
                let shape = RoundedRectangle(cornerRadius: Radius.thumbnail)
                if theme.isClassic {
                    shape.fill(ClassicPalette.surface)
                } else {
                    shape.fill(Color(.secondarySystemBackground))
                        .overlay(shape.fill(.linearGradient(colors: [color.opacity(0.2), color.opacity(0.035)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing)))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct SearchPageFooter: View {
    var failed: Bool
    var online: Bool
    var retry: () -> Void
    var load: () async -> Void

    var body: some View {
        Group {
            if !online {
                Label("No connection", systemImage: "wifi.slash").foregroundStyle(.secondary)
            } else if failed {
                VStack(spacing: Spacing.xs) {
                    Text("Couldn’t load more results.").foregroundStyle(.secondary)
                    Button("Retry", action: retry).buttonStyle(.bordered)
                }
            } else {
                ProgressView().accessibilityLabel("Loading…").task { await load() }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .listRowSeparator(.hidden)
    }
}
