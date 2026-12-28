import SwiftUI

/// Everything that plays without a connection: audio downloads and the playback cache, then video
/// downloads and the video cache. One place to start them when the network is gone.
struct OfflineLibraryView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlaybackCache.self) private var audioCache
    @Environment(VideoPlaybackCache.self) private var videoCache
    @Environment(MusicPlayer.self) private var player
    @Environment(VideoPlayerModel.self) private var video

    private var songs: [Song] {
        var seen = Set<String>()
        let downloaded = library.data.downloads.map(\.song)
        let cached = audioCache.sortedEntries.map {
            Song(id: $0.id, title: $0.title, artist: $0.artist,
                 thumbnail: "https://i.ytimg.com/vi/\($0.id)/hqdefault.jpg")
        }
        return (downloaded + cached).filter { seen.insert($0.id).inserted }
    }

    private var videos: [Video] {
        var seen = Set<String>()
        let downloaded = VideoDownloadManager.shared.items.map(\.video)
        let cached = videoCache.sortedEntries.map { Video(id: $0.id, title: $0.title, channel: "") }
        return (downloaded + cached).filter { seen.insert($0.id).inserted }
    }

    var body: some View {
        List {
            Section {
                if songs.isEmpty {
                    Text("No music is available offline yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(songs.enumerated()), id: \.element.id) { index, song in
                        SongRow(song: song, index: index + 1, showArtwork: true) {
                            player.play(songs, startAt: index)
                        }
                    }
                }
            } header: {
                Text("Music")
            } footer: {
                Text("Downloaded songs and the playback cache. Cached songs stay until the cache limit is reached.")
            }

            Section {
                if videos.isEmpty {
                    Text("No videos are available offline yet.").foregroundStyle(.secondary)
                } else {
                    ForEach(videos) { v in
                        VideoCard(video: v, compact: true, queue: videos)
                    }
                }
            } header: {
                Text("Video")
            } footer: {
                Text("Downloaded videos and the offline copies kept for the videos you watched.")
            }
        }
        .listStyle(.insetGrouped)
        .m3ListBackground()
        .navigationTitle("Available offline")
        .navigationBarTitleDisplayMode(.inline)
    }
}
