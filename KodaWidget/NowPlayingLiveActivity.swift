import ActivityKit
import AppIntents
import SwiftUI
import UIKit
import WidgetKit

/// The music Live Activity: Lock Screen banner and Dynamic Island (compact, minimal, expanded).
/// Play/pause and next are the app's `AudioPlaybackIntent`s, which run in the app's process.
struct NowPlayingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        // Both closures (and the Dynamic Island's regions) may be called off the main thread: their parameters
        // aren't @MainActor, and a main-actor closure would trap there on Swift's isolation check. @Sendable,
        // they only make view values; the main-actor modifiers sit in `NowPlayingLockScreenRoot`'s body.
        ActivityConfiguration(for: NowPlayingActivityAttributes.self) { @Sendable context in
            NowPlayingLockScreenRoot(state: context.state)
        } dynamicIsland: { @Sendable context in
            let state = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LiveActivityArtwork(state: state, cornerRadius: 12)
                        .frame(width: 52, height: 52)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LiveActivityControls(state: state, size: 36)
                        .frame(maxHeight: .infinity)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.title).font(WidgetFont.headline).lineLimit(1)
                        Text(state.artist).font(WidgetFont.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if state.duration > 0 {
                        LiveActivityProgress(state: state)
                            .padding(.top, 4)
                    }
                }
            } compactLeading: {
                LiveActivityArtwork(state: state, cornerRadius: 6, maxPixels: 72)
                    .frame(width: 24, height: 24)
            } compactTrailing: {
                Image(systemName: state.isPlaying ? "waveform" : "pause.fill")
                    .font(WidgetFont.footnoteBold)
                    .foregroundStyle(.white)
            } minimal: {
                LiveActivityArtwork(state: state, cornerRadius: 12, maxPixels: 72)
                    .frame(width: 24, height: 24)
            }
            .widgetURL(URL(string: "koda://nowplaying"))
            .keylineTint(Color(red: 0.4, green: 0.31, blue: 0.64))
        }
    }
}

/// What the Lock Screen closure returns, from any thread; its body (main actor) adds the activity's modifiers.
nonisolated struct NowPlayingLockScreenRoot: View {
    let state: NowPlayingActivityAttributes.ContentState

    @MainActor var body: some View {
        LiveActivityLockScreen(state: state)
            .activityBackgroundTint(Color(red: 0.12, green: 0.1, blue: 0.2).opacity(0.85))
            .activitySystemActionForegroundColor(.white)
            .widgetURL(URL(string: "koda://nowplaying"))
    }
}

struct LiveActivityLockScreen: View {
    var state: NowPlayingActivityAttributes.ContentState

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                LiveActivityArtwork(state: state, cornerRadius: 12)
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 2) {
                    Text(state.title).font(WidgetFont.headline).lineLimit(1).foregroundStyle(.white)
                    Text(state.artist).font(WidgetFont.subheadline).lineLimit(1).foregroundStyle(.white.opacity(0.75))
                }
                Spacer(minLength: 4)
                LiveActivityControls(state: state, size: 38)
            }
            // A live stream has no length to show progress against.
            if state.duration > 0 { LiveActivityProgress(state: state) }
        }
        .padding(16)
    }
}

/// The small artwork copy in the App Group (the video thumbnail's for a video); a gradient until the
/// app has written this song's.
struct LiveActivityArtwork: View {
    var state: NowPlayingActivityAttributes.ContentState
    var cornerRadius: CGFloat
    /// Largest side in pixels. The Dynamic Island draws a blank placeholder for images over its
    /// small memory budget, so compact and minimal pass a tiny size.
    var maxPixels: CGFloat = 200

    var body: some View {
        Group {
            if state.hasArtwork, let url = state.showsVideo ? NowPlayingSnapshot.videoArtworkURL : NowPlayingSnapshot.artworkURL, let image = UIImage(contentsOfFile: url.path)?
                .preparingThumbnail(of: CGSize(width: maxPixels, height: maxPixels)) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [.purple, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: state.showsVideo ? "play.rectangle.fill" : "music.note").font(.caption.weight(.bold)).foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct LiveActivityControls: View {
    var state: NowPlayingActivityAttributes.ContentState
    var size: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            ControlButton(intent: TogglePlaybackIntent(), systemImage: state.isPlaying ? "pause.fill" : "play.fill",
                          size: size, prominent: true)
            if state.showsNext {
                ControlButton(intent: NextTrackIntent(), systemImage: "forward.fill", size: size * 0.86)
            }
        }
        // Transport keeps its direction in right-to-left languages, as in Apple Music.
        .environment(\.layoutDirection, .leftToRight)
    }
}

struct LiveActivityProgress: View {
    var state: NowPlayingActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if state.isPlaying {
                    Text(timerInterval: state.startDate...state.endDate, countsDown: false)
                } else {
                    Text(Self.format(state.elapsed))
                }
            }
            .frame(width: 44, alignment: .leading)
            Group {
                if state.isPlaying {
                    ProgressView(timerInterval: state.startDate...state.endDate, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                } else {
                    ProgressView(value: state.progress)
                }
            }
            .progressViewStyle(.linear)
            .tint(.white)
            Text(Self.format(state.duration))
                .frame(width: 44, alignment: .trailing)
        }
        .font(WidgetFont.caption2.monospacedDigit())
        .foregroundStyle(.white.opacity(0.7))
        .environment(\.layoutDirection, .leftToRight)
    }

    static func format(_ seconds: Double) -> String {
        // A length that isn't a number (a live stream) must not trap in Int(_:).
        LocaleDigits.duration(seconds.isFinite ? Int(max(0, min(seconds, 86_400 * 7))) : 0)
    }
}
