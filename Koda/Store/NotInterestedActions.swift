import Foundation

/// The one place that decides what "Not interested" and "Block channel" mean: the local hide
/// happens at once (it works signed out and takes effect on the next frame), and the toast carries
/// Undo for five seconds. Every screen and menu routes through here so the meaning cannot drift
/// between them.
///
/// Forwarding a dismissal to a signed-in YouTube account also needs the single-use feedback token
/// that came with the item; the app's parsers do not keep those tokens yet, so this is local-only
/// for now.
@MainActor
enum NotInterestedActions {
    /// Hides one video from every recommendation feed.
    static func hide(_ video: Video, library: LibraryStore, app: AppState) {
        guard library.hideVideo(video.id) else { return }
        app.showUndoToast("Hidden") { library.unhideVideo(video.id) }
    }

    /// Stops recommending the video's channel. The channel's id and picture are kept for the
    /// block list; Undo removes it again.
    static func block(_ video: Video, library: LibraryStore, app: AppState) {
        guard let id = video.channelId, !id.isEmpty else { return }
        let channel = ChannelSummary(id: id, name: video.channel, avatar: video.channelAvatar)
        guard library.hideChannel(channel) else { return }
        app.showUndoToast("Blocked \(video.channel)") { library.unhideChannel(id) }
    }
}
