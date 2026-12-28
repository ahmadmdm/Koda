import SwiftUI

/// The playback cache: how much audio to keep, what is in it, and one place to clear it.
struct PlaybackCacheView: View {
    @Environment(PlaybackCache.self) private var cache
    @Environment(VideoPlaybackCache.self) private var videoCache
    @AppStorage(PlaybackCache.enabledKey) private var enabled = true
    @AppStorage(PlaybackCache.limitKey) private var limitMB = PlaybackCache.defaultLimitMB
    @AppStorage(VideoPlaybackCache.enabledKey) private var videoEnabled = true
    @AppStorage(VideoPlaybackCache.limitKey) private var videoLimitMB = VideoPlaybackCache.defaultLimitMB
    @State private var confirmClear = false
    @State private var confirmVideoClear = false

    private var total: String {
        ByteCountFormatter.string(fromByteCount: cache.totalBytes, countStyle: .file)
    }

    private var videoTotal: String {
        ByteCountFormatter.string(fromByteCount: videoCache.totalBytes, countStyle: .file)
    }

    var body: some View {
        List {
            Section {
                Toggle("Cache played audio", isOn: $enabled)
                    .onChange(of: enabled) { _, value in cache.setEnabled(value) }
                Picker("Cache limit", selection: $limitMB) {
                    ForEach([256, 512, 1024, 2048, 4096], id: \.self) { mb in
                        Text(mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                    }
                }
                .onChange(of: limitMB) { _, value in cache.setLimitMB(value) }
                LabeledContent("Used", value: total)
                Button("Clear playback cache", role: .destructive) { confirmClear = true }
                    .disabled(cache.entries.isEmpty)
            } header: {
                Text("Playback cache")
            } footer: {
                Text("Audio you play is kept on this iPhone, so a lost connection doesn't stop the queue. Old songs are removed when the limit is reached.")
            }

            Section {
                Toggle("Cache played videos", isOn: $videoEnabled)
                    .onChange(of: videoEnabled) { _, value in videoCache.setEnabled(value) }
                Picker("Video cache limit", selection: $videoLimitMB) {
                    ForEach(VideoPlaybackCache.limitsMB, id: \.self) { mb in
                        Text(mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                    }
                }
                .onChange(of: videoLimitMB) { _, value in videoCache.setLimitMB(value) }
                LabeledContent("Video cache used", value: videoTotal)
                Button("Clear video cache", role: .destructive) { confirmVideoClear = true }
                    .disabled(videoCache.entries.isEmpty)
            } header: {
                Text("Video cache")
            } footer: {
                Text("Watched videos are kept as offline copies at up to 720p, so a dropped connection doesn't stop them. Old videos are removed when the limit is reached.")
            }

            Section("Cached songs") {
                if cache.sortedEntries.isEmpty {
                    Text("No cached audio yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(cache.sortedEntries) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.title).font(KodaFont.sans(16, .medium, .body)).lineLimit(1)
                            HStack(spacing: 6) {
                                if !entry.artist.isEmpty { Text(entry.artist).lineLimit(1) }
                                Text("·")
                                Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file))
                                Text("·")
                                Text(entry.date, format: .dateTime.month(.abbreviated).day())
                            }
                            .font(KodaFont.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets where cache.sortedEntries.indices.contains(index) {
                            cache.remove(cache.sortedEntries[index].id)
                        }
                    }
                }
            }

            Section("Cached videos") {
                if videoCache.sortedEntries.isEmpty {
                    Text("No cached videos yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(videoCache.sortedEntries) { entry in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.title).font(KodaFont.sans(16, .medium, .body)).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file))
                                Text("·")
                                Text(entry.date, format: .dateTime.month(.abbreviated).day())
                            }
                            .font(KodaFont.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                    .onDelete { offsets in
                        for index in offsets where videoCache.sortedEntries.indices.contains(index) {
                            videoCache.remove(videoCache.sortedEntries[index].id)
                        }
                    }
                }
            }
        }
        .navigationTitle("Playback cache")
        .m3ListBackground()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) { confirmClear = true } label: { Text("Clear") }
                    .disabled(cache.entries.isEmpty)
            }
        }
        .confirmationDialog("Clear the playback cache?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear playback cache", role: .destructive) { cache.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Songs kept for offline playback will be downloaded again when you play them.")
        }
        .confirmationDialog("Clear the video cache?", isPresented: $confirmVideoClear, titleVisibility: .visible) {
            Button("Clear video cache", role: .destructive) { videoCache.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Videos kept for offline playback will be downloaded again when you play them.")
        }
    }
}
