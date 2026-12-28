import SwiftUI

/// Search the spoken words and the chapters of a long video, then jump straight to the moment.
struct TranscriptView: View {
    @StoredVideoTheme private var theme
    @Environment(VideoPlayerModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var cues: [CaptionCue] = []
    @State private var loading = true
    @State private var query = ""

    private var matches: [CaptionCue] {
        guard !query.isEmpty else { return cues }
        return cues.filter { $0.text.localizedStandardContains(query) }
    }

    private var chapterMatches: [Chapter] {
        guard !query.isEmpty else { return [] }
        return model.chapters.filter { $0.title.localizedStandardContains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !chapterMatches.isEmpty {
                    Section("Chapters") {
                        ForEach(chapterMatches) { chapter in
                            Button { model.seek(to: chapter.time); dismiss() } label: {
                                HStack {
                                    Text(chapter.title).foregroundStyle(.primary).lineLimit(1)
                                    Spacer()
                                    Text(chapter.time.formattedDuration).font(theme.font.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section {
                    if loading {
                        ProgressView().frame(maxWidth: .infinity)
                    } else if matches.isEmpty {
                        EmptyState(query.isEmpty ? "No transcript" : "No matches",
                                               systemImage: "captions.bubble",
                                               description: Text(query.isEmpty ? "This video has no captions to search." : "Try a different word."))
                    } else {
                        ForEach(Array(matches.enumerated()), id: \.offset) { _, cue in
                            Button { model.seek(to: cue.start); dismiss() } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    Text(cue.start.formattedDuration)
                                        .font(theme.font.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 48, alignment: .leading)
                                    Text(cue.text).foregroundStyle(.primary).multilineTextAlignment(.leading)
                                }
                            }
                        }
                    }
                } header: {
                    Text("Transcript")
                }
            }
            .listStyle(.plain)
            .m3ListBackground()
            .navigationTitle("Search transcript")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "Search what was said")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                cues = await model.transcript()
                loading = false
            }
        }
    }
}
