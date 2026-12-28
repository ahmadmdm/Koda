import SwiftUI
import UIKit

/// Share › a song's links on Spotify, Apple Music, Deezer, YouTube Music, YouTube, Tidal and Amazon
/// Music, looked up from the phone (`SongLinkFinder`). Only services where that exact song was
/// found are listed as links; a Spotify search is labelled as one.
struct SongShareSheet: View {
    var song: Song
    @Environment(\.dismiss) private var dismiss
    @State private var copied: MusicLinkService?
    @State private var links: [MusicLinkService: ServiceLink] = [:]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        Artwork(url: song.artwork, cornerRadius: 8).frame(width: 56, height: 56)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title).font(KodaFont.headline).lineLimit(2)
                            Text(song.artist).font(KodaFont.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                Section {
                    ForEach(MusicLinkService.allCases) { service in
                        if let link = links[service] { row(service, link) }
                    }
                } footer: {
                    Text("Koda looks the song up on each service from this iPhone and lists only the services where it found this exact song.")
                }
                if !foundLinks.isEmpty {
                    Section {
                        ShareLink(item: allLinksText) {
                            Label("Share All Links", systemImage: "square.and.arrow.up.on.square")
                        }
                    }
                }
            }
            .navigationTitle("Share Song")
            .m3ListBackground()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close", systemImage: "xmark") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task(id: song.id) {
            await SongLinkFinder.find(song) { links = $0 }
        }
    }

    @ViewBuilder private func row(_ service: MusicLinkService, _ link: ServiceLink) -> some View {
        HStack(spacing: 12) {
            Image(systemName: service.symbol).frame(width: 28).foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name)
                switch link {
                case .loading: Text("Looking…").font(KodaFont.caption).foregroundStyle(.secondary)
                case .missing: Text("Not found").font(KodaFont.caption).foregroundStyle(.secondary)
                case .found(_, let detail, let isSearch):
                    if isSearch {
                        Text("Search on \(service.name)").font(KodaFont.caption).foregroundStyle(.secondary)
                    } else if let detail {
                        Text(detail).font(KodaFont.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
            switch link {
            case .loading: ProgressView()
            case .missing: EmptyView()
            case .found(let url, _, _):
                if let target = URL(string: url) {
                    Button("Copy Link", systemImage: copied == service ? "checkmark" : "doc.on.doc") {
                        UIPasteboard.general.url = target
                        copied = service
                    }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    ShareLink(item: target) { Image(systemName: "square.and.arrow.up") }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Share")
                }
            }
        }
        .opacity(link == .missing ? 0.5 : 1)
    }

    private var foundLinks: [(MusicLinkService, String)] {
        MusicLinkService.allCases.compactMap { service in
            if case .found(let url, _, false) = links[service] { return (service, url) }
            return nil
        }
    }

    private var allLinksText: String {
        ([song.artist.isEmpty ? song.title : "\(song.title) — \(song.artist)"] + foundLinks.map { "\($0.0.name): \($0.1)" })
            .joined(separator: "\n")
    }
}
