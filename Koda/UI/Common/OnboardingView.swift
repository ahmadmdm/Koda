import SwiftUI

/// First-run flow: three short pages (music, video, smart and CarPlay) over the app's own artwork, then
/// tell Koda your taste once. Every step can be skipped.
struct OnboardingView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var page = 0
    @State private var picked: Set<String> = []

    init(startPage: Int = 0) { _page = State(initialValue: startPage) }

    /// One introduction page.
    struct Intro: Identifiable {
        let id: Int
        let art: String
        let symbol: String
        let title: LocalizedStringKey
        let message: LocalizedStringKey
    }

    static let intros: [Intro] = [
        Intro(id: 0, art: "cat-khaleeji", symbol: "music.note",
              title: "All your music",
              message: "Songs, albums and mixes made for you, with synced lyrics and downloads for when you're offline."),
        Intro(id: 1, art: "cat-dance", symbol: "play.rectangle.fill",
              title: "Videos and Shorts",
              message: "Watch videos and Shorts with Picture in Picture, SponsorBlock and downloads — no account needed."),
        Intro(id: 2, art: "time-night", symbol: "car.fill",
              title: "Smart, even in the car",
              message: "A! learns what suits each time of day, and plays in CarPlay with your queue and mixes."),
    ]

    private var tastePage: Int { Self.intros.count }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            if page < tastePage {
                TabView(selection: $page) {
                    ForEach(Self.intros) { intro in
                        IntroPage(intro: intro).tag(intro.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea(edges: .top)
                .overlay(alignment: .bottom) { introControls }
                .overlay(alignment: .topTrailing) {
                    Button("Skip") { withAnimation(.smooth) { page = tastePage } }
                        .buttonStyle(.glass)
                        .padding(.horizontal, 20).padding(.top, 16)
                }
                .transition(.opacity)
            } else {
                tasteView.transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.35), value: page >= tastePage)
        .interactiveDismissDisabled()
    }

    private var introControls: some View {
        VStack(spacing: 18) {
            HStack(spacing: 8) {
                ForEach(Self.intros) { intro in
                    Capsule()
                        .fill(intro.id == page ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary.opacity(0.35)))
                        .frame(width: intro.id == page ? 22 : 8, height: 8)
                }
            }
            .animation(.smooth, value: page)
            .accessibilityElement()
            .accessibilityLabel(Text("\(page + 1) / \(Self.intros.count)"))
            Button {
                withAnimation(.smooth) { page += 1 }
            } label: {
                Text(page == Self.intros.count - 1 ? "Get Started" : "Next").frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent).controlSize(.extraLarge)
        }
        .padding(.horizontal, 28).padding(.bottom, 20)
    }

    private let artists = ["Taylor Swift", "The Weeknd", "Drake", "Billie Eilish", "Coldplay", "Dua Lipa", "Ed Sheeran", "Bad Bunny",
                           "BTS", "Adele", "Kendrick Lamar", "Arctic Monkeys", "Amr Diab", "Fairuz", "Mohammed Abdu", "Elissa",
                           "Hans Zimmer", "Daft Punk", "Imagine Dragons", "Rihanna", "Bruno Mars", "Lana Del Rey", "Travis Scott", "SZA"]

    private var tasteView: some View {
        VStack(spacing: 24) {
            Text("Who do you listen to?").font(KodaFont.title).padding(.top, 30)
            Text("Pick a few artists and Koda will shape your recommendations.").foregroundStyle(.secondary).multilineTextAlignment(.center)
            ScrollView {
                FlowLayout(spacing: 10) {
                    ForEach(artists, id: \.self) { a in
                        Button { if picked.contains(a) { picked.remove(a) } else { picked.insert(a) } } label: {
                            Text(a).font(KodaFont.sans(15, .medium, .subheadline)).padding(.horizontal, 6)
                        }
                        .buttonStyle(picked.contains(a) ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
                    }
                }
            }
            Button {
                library.data.tasteArtists = Array(picked)
                dismiss()
            } label: { Text(picked.isEmpty ? "Skip" : "Continue with \(picked.count)").frame(maxWidth: .infinity) }
            .buttonStyle(.glassProminent).controlSize(.extraLarge)
        }
        .padding(28)
    }
}

/// The artwork filling the top of the page and fading into the background, a glass badge, then the text.
private struct IntroPage: View {
    let intro: OnboardingView.Intro

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                Image("Art/" + intro.art)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height * 0.58)
                    .clipped()
                    .overlay {
                        LinearGradient(stops: [.init(color: .clear, location: 0.45), .init(color: Color(.systemBackground), location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                    .accessibilityHidden(true)
                VStack(spacing: 14) {
                    Image(systemName: intro.symbol)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.tint)
                        .frame(width: 64, height: 64)
                        .glassEffect(.regular, in: .circle)
                        .offset(y: -32)
                        .padding(.bottom, -32)
                        .accessibilityHidden(true)
                    Text(intro.title).font(KodaFont.largeTitle).multilineTextAlignment(.center)
                    Text(intro.message)
                        .font(KodaFont.body).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 32)
                Spacer(minLength: 0)
            }
        }
        // The artwork runs up under the status bar (or the sheet's top edge).
        .ignoresSafeArea(edges: .top)
    }
}
