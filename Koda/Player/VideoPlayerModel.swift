import AVFoundation
import AVKit
import GoogleCast
import MediaPlayer
import Observation
import os
import SwiftUI
import UIKit

nonisolated struct Chapter: Identifiable, Hashable { var id: Double { time }; var time: Double; var title: String }

nonisolated struct CaptionCue: Codable, Hashable { var start: Double; var end: Double; var text: String }

/// One audio rendition of an HLS video: the original or a dubbed language.
nonisolated struct AudioTrackOption: Identifiable, Hashable {
    var id: String { name }
    var name: String
    var language: String?
    var isOriginal: Bool
    var isDubbed: Bool
    var rawName: String = ""
}

nonisolated struct SponsorSegment: Hashable { var start: Double; var end: Double; var category: String }

enum VideoQualityCap: String, CaseIterable, Identifiable {
    case auto, p2160, p1440, p1080, p720, p480, p360
    var id: String { rawValue }
    var title: String { self == .auto ? String(localized: "Auto") : String(rawValue.dropFirst()) + "p" }
    var size: CGSize {
        switch self {
        case .auto: .zero
        case .p2160: CGSize(width: 3840, height: 2160)
        case .p1440: CGSize(width: 2560, height: 1440)
        case .p1080: CGSize(width: 1920, height: 1080)
        case .p720: CGSize(width: 1280, height: 720)
        case .p480: CGSize(width: 854, height: 480)
        case .p360: CGSize(width: 640, height: 360)
        }
    }
}

/// The video surface: HLS playback through AVPlayer (adaptive up to 2160p60,
/// AirPlay and Picture in Picture for free), video queue with autoplay,
/// chapters, SponsorBlock, resume positions and watch history.
///
/// Two queues: `userQueue` holds what the viewer chose (Play Next, Add to Queue, Play all) and always
/// plays first; `queue` is the automatic Up next (the list a video was opened from, else its related
/// videos), which only plays by itself when the autoplay setting allows and the viewer queued nothing.
/// When the viewer's queue runs out, playback stops.
@MainActor
@Observable
final class VideoPlayerModel {
    static let shared = VideoPlayerModel()

    var current: Video?
    var details: WatchDetails?
    var isPresented = false
    var isLoading = false
    var errorMessage: String?
    private(set) var requiresVerification = false
    private(set) var botCheckBlocked = false
    private(set) var removedTitle: String?
    var isPlaying = false
    var chapters: [Chapter] = []
    var segments: [SponsorSegment] = []
    var skippedNotice: String?
    var queue: [Video] = [] { didSet { updateNowPlaying() } }
    /// The viewer's own queue, saved across launches.
    var userQueue: [Video] = VideoPlayerModel.loadUserQueue() {
        didSet { saveUserQueue(); updateNowPlaying() }
    }
    /// The current video came from the viewer's queue (or Play all): when that queue is empty at its
    /// end, playback stops instead of autoplaying a related video.
    private(set) var playingFromUserQueue = false
    var isPictureInPictureActive = false
    var audioTracks: [AudioTrackOption] = []
    var selectedAudio: AudioTrackOption?
    var captionTracks: [CaptionTrack] = []
    var selectedCaption: CaptionTrack? { didSet { Task { await loadCaptions() } } }
    var currentCaption: String?
    @ObservationIgnored private var cues: [CaptionCue] = []
    @ObservationIgnored private var audibleGroup: AVMediaSelectionGroup?
    /// The current video's original audio language, kept for the audio tracks of a fallback item.
    @ObservationIgnored private var originalAudioLanguage: String?
    @ObservationIgnored private var audibleOptions: [String: AVMediaSelectionOption] = [:]
    var quality: VideoQualityCap = VideoQualityCap(rawValue: UserDefaults.standard.string(forKey: "videoQuality") ?? "auto") ?? .auto {
        didSet {
            UserDefaults.standard.set(quality.rawValue, forKey: "videoQuality")
            player.currentItem?.preferredMaximumResolution = quality.size
        }
    }

    /// Replaced after a media services reset, which leaves every AVPlayer made before it dead
    /// (`mediaServicesWereReset`). Observed, so the watch page's player view takes the new one.
    private(set) var player = AVPlayer()
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var rateObservation: NSKeyValueObservation?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var jumpObserver: NSObjectProtocol?
    @ObservationIgnored private var failedToEndObserver: NSObjectProtocol?
    @ObservationIgnored private var itemStatusObservation: NSKeyValueObservation?
    @ObservationIgnored private var speedObservation: NSKeyValueObservation?
    /// The video played to its end and nothing followed it.
    @ObservationIgnored private var stoppedAtEnd = false
    /// The stream's length from the player response, until the item knows its own.
    @ObservationIgnored private var knownDuration: Double = 0
    @ObservationIgnored private var artworkCache: (id: String, artwork: MPMediaItemArtwork)?
    @ObservationIgnored private var artworkLoadingId: String?
    /// The receiver's position while this video is cast.
    private(set) var castPosition: Double = 0
    /// The HLS stream of the current video, for casting it.
    @ObservationIgnored private var castStream: (id: String, url: URL, isLive: Bool)?
    @ObservationIgnored private var castTask: Task<Void, Never>?
    /// The video whose position is being kept: set once it has started where it left off, so a
    /// half-loaded item (at 0) never overwrites the saved position.
    @ObservationIgnored private var trackingId: String?
    /// The position saved for the current video when it was opened.
    @ObservationIgnored private var resumeAt: Double = 0
    @ObservationIgnored private var lastProgressSave = Date.distantPast
    @ObservationIgnored private var lifecycleObservers: [NSObjectProtocol] = []
    /// The SponsorBlock segment just skipped, and when: the seek is asynchronous, so the next ticks
    /// can still fall inside it.
    @ObservationIgnored private var lastSkip: (end: Double, at: Date)?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// Failed loads per video, for a short automatic recovery before showing an error.
    @ObservationIgnored private var failureCounts: [String: Int] = [:]
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// Cache packages that failed to play, so a damaged copy isn't tried again in a loop.
    @ObservationIgnored private var failedCacheIds: Set<String> = []
    /// A muxed MP4 fallback for this video, and whether it already failed.
    @ObservationIgnored private var progressive: (id: String, url: URL)?
    @ObservationIgnored private var failedProgressiveIds: Set<String> = []
    /// A loopback HTTP proxy for HLS: AVPlayer's segments get HTTP 421 on some networks while
    /// URLSession fetches the very same URLs with 200. Used only after a direct HLS item failed.
    @ObservationIgnored private var playbackProxy: CastProxyServer?
    /// Bumped whenever the proxy is stopped: a proxy still starting when that happens (a reload, another
    /// video, a second fallback) is stale and stops itself instead of replacing — and leaking — the new one.
    @ObservationIgnored private var proxyGeneration = 0
    /// `itemFailed`'s move to the proxy or the adaptive stream; a new load cancels it, so it can't put
    /// its item in the player over the new one (or report the new load as failed).
    @ObservationIgnored private var fallbackTask: Task<Void, Never>?
    @ObservationIgnored private var startupTask: Task<Void, Never>?
    @ObservationIgnored private var pendingCache: (item: AVPlayerItem, id: String, title: String, url: URL, start: Double)?
    @ObservationIgnored private var hlsStream: (id: String, url: URL)?
    /// The variant check (`HLSVariantCheck`) running beside the direct item's start, and a failure of
    /// that item that waits for it: the check decides which fallback fits.
    @ObservationIgnored private var variantCheck: (id: String, item: AVPlayerItem, task: Task<Void, Never>)?
    @ObservationIgnored private var deferredFailure: (item: AVPlayerItem, message: String?)?
    /// Videos whose HLS master was checked this session with nothing missing: not checked again.
    @ObservationIgnored private var checkedCompleteIds: Set<String> = []
    @ObservationIgnored private var usingProxyIds: Set<String> = []
    /// The current video's adaptive formats (visionOS), for an HLS stream built on the iPhone
    /// (`AdaptiveHLS`) when YouTube's own HLS can't play; and the videos that already used it.
    @ObservationIgnored private var adaptiveFormats: (id: String, formats: [AdaptiveFormat])?
    @ObservationIgnored private var adaptiveTriedIds: Set<String> = []
    /// The item whose failure `itemFailed` already took up. One failure is reported twice (the
    /// status turning `.failed`, and `failedToPlayToEndTime`), and the second report, arriving while
    /// the proxy fallback was starting, cancelled it or reloaded over the item it then played.
    @ObservationIgnored private weak var reportedFailure: AVPlayerItem?
    /// The last position the player reported, by video: a player dead after a media services reset
    /// may no longer say where it was.
    @ObservationIgnored private var lastTick: (id: String, time: Double)?
    /// A video reloaded after a media services reset while it was paused: it stays paused.
    @ObservationIgnored private var pausedAfterResetId: String?

    var library: LibraryStore { .shared }

    init() {
        configure(player)
        // Any seek (scrubbing, chapters, SponsorBlock, the Lock Screen) moves the published position.
        jumpObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: nil, queue: .main) { [weak self] note in
            let jumped = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let jumped, let current = self.player.currentItem, jumped == ObjectIdentifier(current) else { return }
                self.updateNowPlaying()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            // Compare identities, so the non-Sendable notification never crosses into the main actor.
            let ended = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let ended, let current = self.player.currentItem, ended == ObjectIdentifier(current) else { return }
                self.ended()
            }
        }
        // A stream that fails after it was ready (a 403 once the link expires, a dropped network)
        // reports here rather than through the API call that resolved it.
        failedToEndObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let failed = (note.object as AnyObject?).map(ObjectIdentifier.init)
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, let failed, let current = self.player.currentItem, failed == ObjectIdentifier(current) else { return }
                self.reportFailure(of: current, message: message)
            }
        }
        // A car's Bluetooth link returning should resume what was playing; a reset audio system
        // needs the stream resolved again.
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                guard let self, reason == .newDeviceAvailable, !self.isCasting, self.isPlaying,
                      self.player.timeControlStatus == .paused else { return }
                self.player.play()
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.mediaServicesWereReset() }
        }
        // Leaving the screen or quitting: keep where the video was, and write it now.
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.willTerminateNotification] {
            lifecycleObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.saveProgress()
                    LibraryStore.shared.flush()
                }
            })
        }
    }

    /// The player's settings and its observers: the first player's, or the one made after a reset.
    private func configure(_ player: AVPlayer) {
        player.allowsExternalPlayback = true
        // Koda chooses the audio rendition itself: the original track unless the viewer picks a dub,
        // rather than AVPlayer's automatic match to the device language.
        player.appliesMediaSelectionCriteriaAutomatically = false
        // Keep the sound going when the app leaves the screen without Picture in Picture.
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.2, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        // A replaced player's last reports, still on their way, say nothing about the new one.
        rateObservation = player.observe(\.timeControlStatus) { @Sendable [weak self] p, _ in
            let id = ObjectIdentifier(p), playing = p.timeControlStatus != .paused
            Task { @MainActor in
                guard let self, ObjectIdentifier(self.player) == id else { return }
                self.playbackStateChanged(playing)
            }
        }
        speedObservation = player.observe(\.rate) { @Sendable [weak self] p, _ in
            let id = ObjectIdentifier(p)
            Task { @MainActor in
                guard let self, ObjectIdentifier(self.player) == id else { return }
                self.updateNowPlaying()
                self.rememberChannelSpeed()
            }
        }
    }

    /// The media server restarted (`mediaServicesWereReset`). Every AVPlayer made before is dead and
    /// the audio session has lost its setup: Apple's answer is a new player and the session set up
    /// again. Reloading into the old player (as before) left the video silent and still. The new
    /// player gets the old one's speed and mute, the page's player view follows it, and the video is
    /// loaded where it was, paused if it was paused.
    private func mediaServicesWereReset() {
        playbackLog.error("media services were reset: new video player")
        AppLog.event(.video, "media services were reset")
        let old = player
        let wasPlaying = isPlaying
        let position: Double? = current.flatMap { video in
            let t = elapsed
            if t > 0 { return t }
            return lastTick?.id == video.id ? lastTick?.time : nil
        }
        if let timeObserver { old.removeTimeObserver(timeObserver) }
        timeObserver = nil
        rateObservation = nil
        speedObservation = nil
        itemStatusObservation = nil
        old.pause()
        old.replaceCurrentItem(with: nil)
        let fresh = AVPlayer()
        fresh.defaultRate = old.defaultRate
        fresh.isMuted = old.isMuted
        player = fresh
        configure(fresh)
        if NowPlayingOwner.isVideo { try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback) }
        guard let video = current else { return }
        // The receiver plays on while cast; `castEnded` brings it back here.
        guard !isCasting else { return }
        // Where it was, for the reload to start from (as `itemFailed` does before its reload).
        if let position, trackingId == video.id, !video.isLive, !IncognitoMode.isOn {
            library.savePosition(video.id, position, duration: duration)
        }
        trackingId = nil
        pausedAfterResetId = wasPlaying || isLoading ? nil : video.id
        retry(automatic: true)
    }

    func open(_ video: Video, queue: [Video] = []) {
        open(video, queue: queue, fromUserQueue: false)
    }

    /// Reloads the current video after an error, keeping whether it came from the user's queue.
    /// `automatic` when the viewer didn't ask for it (see `reload`).
    func retry(automatic: Bool = false) {
        guard let video = current else { return }
        failureCounts[video.id] = 0
        failedCacheIds.remove(video.id)
        failedProgressiveIds.remove(video.id)
        usingProxyIds.remove(video.id)
        adaptiveTriedIds.remove(video.id)
        stopPlaybackProxy()
        retryTask?.cancel()
        reload(video, queue: queue, fromUserQueue: playingFromUserQueue, automatic: automatic)
    }

    /// Starts a loopback proxy for `upstream`, or returns nil when it can't listen. `checkedMissing`
    /// is what the app's own check of the master found, so the proxy doesn't check it again.
    private func loopbackPlaybackURL(for upstream: URL, checkedMissing: Set<String>? = nil) async -> URL? {
        stopPlaybackProxy()
        let generation = proxyGeneration
        let proxy = CastProxyServer(filtersForCast: false)
        if let checkedMissing { proxy.useCheckedMissing(checkedMissing, forMaster: upstream) }
        do {
            let port = try await proxy.start()
            guard generation == proxyGeneration else { proxy.stop(); return nil }
            playbackProxy = proxy
            return proxy.playlistURL(for: upstream, host: "127.0.0.1", port: port)
        } catch {
            proxy.stop()
            return nil
        }
    }

    private func stopPlaybackProxy() {
        proxyGeneration += 1
        playbackProxy?.stop()
        playbackProxy = nil
    }

    /// Builds an HLS stream from the video's adaptive formats on a new loopback proxy (`AdaptiveHLS`),
    /// or returns nil when it can't. Marks the video as having used it, so a failure moves on.
    private func adaptivePlaybackURL(for videoId: String, prepareFallback: Bool = true) async -> URL? {
        guard let adaptive = adaptiveFormats, adaptive.id == videoId, !adaptiveTriedIds.contains(videoId) else { return nil }
        adaptiveTriedIds.insert(videoId)
        stopPlaybackProxy()
        let generation = proxyGeneration
        let proxy = CastProxyServer(filtersForCast: false)
        do {
            let port = try await proxy.start()
            let url = try await AdaptiveHLS.publish(adaptive.formats, on: proxy, port: port)
            guard !Task.isCancelled, current?.id == videoId, generation == proxyGeneration else { proxy.stop(); return nil }
            playbackProxy = proxy
            playbackLog.info("video \(videoId, privacy: .public): playing adaptive HLS")
            AppLog.event(.video, "\(videoId): path adaptive HLS (\(adaptive.formats.count) formats)")
            // The muxed MP4 stays the last resort, should this stream fail too: resolve it now, off the
            // critical path, so `itemFailed` finds it.
            if prepareFallback && progressive?.id != videoId {
                Task {
                    guard let mp4 = await InnerTube.shared.progressiveStream(videoId: videoId),
                          current?.id == videoId, progressive == nil else { return }
                    progressive = (videoId, mp4)
                }
            }
            return url
        } catch {
            playbackLog.error("video \(videoId, privacy: .public): adaptive HLS failed: \(String(describing: error), privacy: .public)")
            AppLog.error(.video, "\(videoId): adaptive HLS failed", error)
            proxy.stop()
            return nil
        }
    }

    /// Opens the same video again without closing the watch page (the public `open` is a no-op
    /// while the video is current, and a full close would dismiss and re-present the page).
    /// An automatic retry leaves things as they were: a minimized video isn't opened full screen,
    /// and music the listener started meanwhile keeps playing while the video loads and waits.
    private func reload(_ video: Video, queue: [Video], fromUserQueue: Bool, automatic: Bool = false) {
        let presented = isPresented
        current = nil
        open(video, queue: queue, fromUserQueue: fromUserQueue, isReload: true,
             takesOver: !automatic || NowPlayingOwner.isVideo)
        if automatic { isPresented = presented }
    }

    private func open(_ video: Video, queue: [Video], fromUserQueue: Bool, isReload: Bool = false, takesOver: Bool = true) {
        if takesOver {
            NowPlayingOwner.claim(.video)
            MusicPlayer.shared.pause()
        }
        if current?.id == video.id { isPresented = true; return }
        if !isReload {
            pausedAfterResetId = nil
            // A video opened again starts with a clean slate: what failed the last time it played
            // (the proxy already used, the MP4 already tried, the retries spent) must not make this
            // load skip its recovery, or leave its spinner up when the stream can't be resolved.
            failureCounts[video.id] = nil
            failedCacheIds.remove(video.id)
            failedProgressiveIds.remove(video.id)
            usingProxyIds.remove(video.id)
            adaptiveTriedIds.remove(video.id)
        }
        saveProgress()
        trackingId = nil
        playingFromUserQueue = fromUserQueue
        stoppedAtEnd = false
        knownDuration = video.durationText?.durationSeconds.map(Double.init) ?? 0
        current = video
        applyChannelSpeed()
        details = nil
        chapters = []
        segments = []
        removedTitle = nil
        requiresVerification = false
        botCheckBlocked = false
        errorMessage = nil
        audioTracks = []
        selectedAudio = nil
        // The previous video's renditions and subtitles belong to its item, not this one's.
        audibleGroup = nil
        originalAudioLanguage = nil
        audibleOptions = [:]
        captionTracks = []
        if selectedCaption != nil { selectedCaption = nil }
        lastSkip = nil
        progressive = nil
        adaptiveFormats = nil
        cues = []
        currentCaption = nil
        // The automatic Up next belongs to the list this video was opened from. Opening it from a
        // Short, a link or the history (no queue) must not inherit the previous video's list.
        self.queue = queue.filter { $0.id != video.id }
        isPresented = true
        resumeAt = library.data.videoHistory.first { $0.video.id == video.id }?.position ?? 0

        load(video, isReload: isReload)
        updateNowPlaying()
    }

    func close() {
        startupTask?.cancel()
        pendingCache = nil
        saveProgress()
        cancelVariantCheck()
        fallbackTask?.cancel()
        stopPlaybackProxy()
        trackingId = nil
        if isCasting { CastManager.shared.stopMedia() }
        castTask?.cancel()
        // A load still running would otherwise put the closed video's item back in the player, and a
        // retry still waiting would reload the same video if it is opened again within its wait.
        loadTask?.cancel()
        retryTask?.cancel()
        itemStatusObservation = nil
        isLoading = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        details = nil
        isPresented = false
        playingFromUserQueue = false
        stoppedAtEnd = false
        // Now Playing and the Live Activity go back to the music, or away if there is none.
        updateNowPlaying()
        NowPlayingOwner.claim(.music)
        MusicPlayer.shared.updateNowPlaying()
    }

    // MARK: Transport

    func play() {
        guard current != nil else { return }
        NowPlayingOwner.claim(.video)
        if MusicPlayer.shared.isPlaying { MusicPlayer.shared.pause() }
        if CastManager.shared.isConnected {
            if isCasting, CastManager.shared.lastStatus?.state != .idle {
                CastManager.shared.play()
                isPlaying = true
                updateNowPlaying()
            } else {
                castCurrent(at: stoppedAtEnd ? 0 : elapsed, autoplay: true)
            }
            stoppedAtEnd = false
            return
        }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        if player.currentItem?.status == .failed { retry(); return }
        if stoppedAtEnd { stoppedAtEnd = false; seek(to: 0); trackingId = current?.id }
        player.play()
    }

    func pause() {
        startupTask?.cancel()
        player.pause()
        if isCasting { CastManager.shared.pause(); isPlaying = false; updateNowPlaying() }
    }

    func togglePlay() { isPlaying ? pause() : play() }

    func setRate(_ rate: Float) {
        player.defaultRate = rate
        if isCasting { CastManager.shared.setRate(rate); return }
        if isPlaying { player.rate = rate }
    }

    /// Widget, Live Activity and Control Center buttons while the video owns Now Playing.
    func handle(_ command: PlaybackCommand) {
        switch command {
        case .toggle: togglePlay()
        case .next: if hasNext { playNext() }
        case .previous: seek(to: 0)
        case .like: if let current { library.toggleVideoLike(current) }
        }
    }

    private func playbackStateChanged(_ playing: Bool) {
        // While cast, the paused local player says nothing about playback.
        guard !isCasting else { return }
        isPlaying = playing
        if !playing { saveProgress() }
        if playing, !NowPlayingOwner.isVideo, current != nil {
            // Started from the video's own controls while music had Now Playing.
            NowPlayingOwner.claim(.video)
            if MusicPlayer.shared.isPlaying { MusicPlayer.shared.pause() }
        }
        updateNowPlaying()
    }

    private func load(_ video: Video, isReload: Bool) {
        startupTask?.cancel()
        loadTask?.cancel()
        cancelVariantCheck()
        fallbackTask?.cancel()
        stopPlaybackProxy()
        itemStatusObservation = nil
        pendingCache = nil
        hlsStream = nil
        adaptiveFormats = nil
        // A watch page opened offline still has its title, chapters, channel and related videos.
        if details == nil, let cached = OfflineStore.shared.watch(id: video.id) {
            details = cached
            chapters = Self.parseChapters(cached.description)
            if queue.isEmpty { queue = library.filtered(cached.related).withoutShorts() }
        }
        isLoading = true
        trackingId = nil
        player.replaceCurrentItem(with: nil)
        // Not under music that owns playback (an automatic retry): `play()` sets it when the video plays.
        if NowPlayingOwner.isVideo { try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback) }
        AppLog.event(.video, "load \(video.id)")
        // Shared links may refer to removed videos. Record only after finding a source.
        let recordHistory = !IncognitoMode.isOn
        loadTask = Task {
            guard !Task.isCancelled, current?.id == video.id else { return }
            async let detailsTask = try? VideoAPI.watch(video.id)
            async let segmentsTask = Self.sponsorSegments(video.id)
            // An item that failed is `itemFailed`'s to recover (cached copy, MP4, loopback proxy,
            // retries): this load neither retries it too nor stops before the watch page's details.
            var itemFailure = false
            playback: do {
                // A downloaded video plays from its file, without the network; subtitles still come
                // from YouTube when there is a connection. A cached copy that already failed is skipped.
                let cached = failedCacheIds.contains(video.id) ? nil : VideoPlaybackCache.shared.localURL(for: video.id)
                if let local = VideoDownloadManager.shared.localURL(for: video.id) ?? cached {
                    if recordHistory, !IncognitoMode.isOn { library.recordWatch(video) }
                    let asset = AVURLAsset(url: local)
                    let item = AVPlayerItem(asset: asset)
                    item.externalMetadata = Self.metadata(title: video.title, artist: video.channel)
                    guard !Task.isCancelled, current?.id == video.id else { return }
                    AppLog.event(.video, "\(video.id): path local file")
                    player.replaceCurrentItem(with: item)
                    watchItem(item, for: video)
                    await loadAudioTracks(item, originalLanguage: nil)
                    let duration = (try? await asset.load(.duration).seconds) ?? 0
                    // Not over the length of a video opened meanwhile.
                    if duration.isFinite, duration > 0, current?.id == video.id { knownDuration = duration }
                    let start = await resumePosition(item, videoId: video.id, isLive: false)
                    guard !Task.isCancelled, current?.id == video.id else { return }
                    guard player.currentItem === item else { break playback }
                    if item.status == .failed { itemFailure = true; throw item.error ?? InnerTubeError.noStream }
                    // Music started while this loaded: it keeps playing, and the video waits.
                    startPlayback(at: start)
                    trackingId = video.id
                    isLoading = false
                    errorMessage = nil
                    if let info = try? await InnerTube.shared.player(videoId: video.id, quick: true), current?.id == video.id {
                        applyCaptions(info.captions)
                        fillIn(title: info.title, channel: info.author, thumbnail: info.thumbnail, duration: info.duration)
                    }
                } else {
                    // An MP4 failure still leaves direct HLS and separate audio/video tracks.
                    let purpose: InnerTube.StreamPurpose = failedProgressiveIds.contains(video.id) ? .videoAfterMP4 : .video
                    let info = try await InnerTube.shared.watchStream(videoId: video.id, purpose: purpose, fresh: isReload)
                    guard !Task.isCancelled, current?.id == video.id else { return }
                    if recordHistory, !IncognitoMode.isOn {
                        RemovedVideoStore.shared.restore(video.id)
                        library.recordWatch(video)
                    }
                    guard let url = info.hlsURL else {
                        adaptiveFormats = info.adaptiveFormats.isEmpty ? nil : (video.id, info.adaptiveFormats)
                        originalAudioLanguage = info.originalAudioLanguage
                        if info.duration > 0 { knownDuration = Double(info.duration) }
                        fillIn(title: info.title, channel: info.author, thumbnail: info.thumbnail,
                               duration: info.isLive ? nil : info.duration, isLive: info.isLive)
                        applyCaptions(info.captions)
                        let start = info.isLive ? 0 : WatchProgress.resumePosition(saved: resumeAt, duration: knownDuration) ?? 0
                        if let mp4 = info.progressiveURL, !failedProgressiveIds.contains(video.id) {
                            playProgressive(video, at: start, url: mp4)
                        } else {
                            // A reload has resolved fresh URLs. Allow one index fetch for this response.
                            adaptiveTriedIds.remove(video.id)
                            let local = await adaptivePlaybackURL(for: video.id, prepareFallback: false)
                            guard !Task.isCancelled, current?.id == video.id else { return }
                            guard let local else { throw InnerTubeError.noStream }
                            usingProxyIds.insert(video.id)
                            playProxied(video, at: start, url: local)
                        }
                        break playback
                    }
                    castStream = (video.id, url, info.isLive)
                    progressive = info.progressiveURL.map { (video.id, $0) }
                    if info.duration > 0 { knownDuration = Double(info.duration) }
                    // A link opens with only the video's id: name it in the history now.
                    fillIn(title: info.title, channel: info.author, thumbnail: info.thumbnail,
                           duration: info.isLive ? nil : info.duration, isLive: info.isLive)
                    hlsStream = (video.id, url)
                    adaptiveFormats = info.adaptiveFormats.isEmpty ? nil : (video.id, info.adaptiveFormats)
                    // A fresh upload can list qualities whose playlists still answer 404; AVPlayer
                    // stalls on the first of them. The check of every playlist (a second or more)
                    // runs beside the item's start instead of before it: when it finds some missing,
                    // `applyVariantCheck` moves playback to the loopback proxy (which serves the
                    // master without them) or, with nothing playable, to a stream built here.
                    let checksVariants = !info.isLive && !usingProxyIds.contains(video.id) && !checkedCompleteIds.contains(video.id)
                    // The HLS URL is bound to the client that resolved it: without this User-Agent
                    // a device's AVPlayer gets HTTP 403 and reports "the resource is unavailable".
                    let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": [
                        "User-Agent": InnerTube.userAgent(for: url),
                        "Referer": "https://www.youtube.com/",
                        "Origin": "https://www.youtube.com",
                    ]])
                    let item = AVPlayerItem(asset: asset)
                    item.preferredMaximumResolution = quality.size
                    item.externalMetadata = Self.metadata(title: info.title, artist: info.author)
                    player.replaceCurrentItem(with: item)
                    watchItem(item, for: video)
                    AppLog.event(.video, "\(video.id): path direct HLS host=\(AppLog.host(url)) live=\(info.isLive) variantCheck=\(checksVariants)")
                    if checksVariants { startVariantCheck(video, item: item, master: url) }
                    applyCaptions(info.captions)
                    originalAudioLanguage = info.originalAudioLanguage
                    // Discover renditions while AVPlayer prepares the item. Selection
                    // is guarded by item identity inside loadAudioTracks.
                    async let tracks: Void = loadAudioTracks(item, originalLanguage: info.originalAudioLanguage)
                    let start = await resumePosition(item, videoId: video.id, isLive: info.isLive || video.isLive)
                    guard !Task.isCancelled, current?.id == video.id else { return }
                    // A fallback (cached copy, MP4, loopback proxy) may have replaced this item while
                    // a seek was waiting: its own path owns playback now, and the details still load.
                    guard player.currentItem === item else { break playback }
                    if item.status == .failed { itemFailure = true; throw item.error ?? InnerTubeError.noStream }
                    if !info.isLive && !video.isLive {
                        pendingCache = (item, video.id, info.title, url, start)
                    }
                    startPlayback(at: start)
                    trackingId = video.id
                    isLoading = false
                    errorMessage = nil
                    if !info.isLive, !video.isLive {
                        monitorStartup(video, item: item, start: start)
                    }
                    await tracks
                }
            } catch {
                // A superseded load fails with a cancellation error: it belongs to the old video.
                guard !Task.isCancelled, current?.id == video.id else { return }
                let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled
                if cancelled { isLoading = false; return }
                AppLog.error(.video, "\(video.id): load failed (itemFailure=\(itemFailure), attempts=\(failureCounts[video.id, default: 0]))", error)
                // The direct item failing is exactly what starts the proxy fallback; reloading here
                // would stop that proxy before it can play.
                if itemFailure { break playback }
                // A stream URL that could not be resolved (a lost connection, an expired link) gets
                // a fresh link before the watch page reports an error.
                let attempts = failureCounts[video.id, default: 0]
                if error is RemovedVideo {
                    if recordHistory, !IncognitoMode.isOn { RemovedVideoStore.shared.remember(video.id) }
                    isLoading = false
                    isPlaying = false
                    errorMessage = error.localizedDescription
                    removedTitle = video.title.isEmpty ? (details?.title ?? "") : video.title
                    details = nil
                    chapters = []
                    queue = []
                    updateNowPlaying()
                    return
                }
                requiresVerification = error is PlaybackVerification
                botCheckBlocked = (error as? PlaybackVerification)?.isBotCheck == true
                if !requiresVerification, attempts < 2, !isCasting {
                    failureCounts[video.id] = attempts + 1
                    errorMessage = nil
                    isLoading = true
                    isPlaying = false
                    let fromUserQueue = playingFromUserQueue
                    let autoQueue = queue
                    retryTask?.cancel()
                    retryTask = Task {
                        try? await Task.sleep(for: .seconds(1.5 + Double(attempts) * 1.5))
                        guard !Task.isCancelled, current?.id == video.id else { return }
                        reload(video, queue: autoQueue, fromUserQueue: fromUserQueue, automatic: true)
                        retryTask = nil
                    }
                    updateNowPlaying()
                    return
                }
                isLoading = false
                errorMessage = error.localizedDescription
            }
            let d = await detailsTask
            let s = await segmentsTask
            guard !Task.isCancelled, current?.id == video.id else { return }
            if let d {
                details = d
                chapters = Self.parseChapters(d.description)
                fillIn(title: d.title, channel: d.channel.name, channelId: d.channel.id, avatar: d.channel.avatar)
                if queue.isEmpty { queue = library.filtered(d.related).withoutShorts() }
                OfflineStore.shared.saveWatch(d)
            }
            segments = s
            updateNowPlaying()
        }
    }

    /// A CDN can keep AVPlayer waiting indefinitely without marking the item
    /// failed (for example DNS failures on individual HLS segments). Keep the
    /// original item until a local playlist backed by direct formats is ready.
    private func monitorStartup(_ video: Video, item: AVPlayerItem, start: Double) {
        startupTask?.cancel()
        startupTask = Task { [weak self, weak item] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self, let item else { return }
            @MainActor func stillWaiting() -> Bool {
                !Task.isCancelled && self.current?.id == video.id && self.player.currentItem === item
                    && !self.isCasting && NowPlayingOwner.isVideo && item.status != .failed
                    && self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    && abs(self.player.currentTime().seconds - start) < 0.1
                    && !self.usingProxyIds.contains(video.id)
            }
            while self.variantCheck?.item === item && stillWaiting() {
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard stillWaiting(), self.deferredFailure == nil,
                  self.variantCheck == nil, !self.adaptiveTriedIds.contains(video.id) else { return }
            guard let url = await self.adaptivePlaybackURL(for: video.id) else {
                // Some uploads have no compatible indexed tracks. Try a muxed
                // MP4 once, without interrupting HLS if it has since started.
                guard stillWaiting(), !self.failedProgressiveIds.contains(video.id) else { return }
                var mp4 = self.progressive?.url
                if mp4 == nil { mp4 = await InnerTube.shared.progressiveStream(videoId: video.id) }
                guard let mp4, stillWaiting(), MediaNetwork.isYouTube(mp4) else { return }
                var request = URLRequest(url: mp4, timeoutInterval: 4)
                request.setValue("bytes=0-31", forHTTPHeaderField: "Range")
                request.setValue(InnerTube.userAgent(for: mp4), forHTTPHeaderField: "User-Agent")
                guard let (bytes, response) = try? await MediaNetwork.session.bytes(for: request) else { return }
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse, (200...206).contains(http.statusCode),
                      stillWaiting() else { return }
                self.pendingCache = nil
                self.playProgressive(video, at: start, url: mp4)
                return
            }
            guard stillWaiting() else {
                if self.player.currentItem === item { self.stopPlaybackProxy() }
                return
            }
            self.pendingCache = nil
            self.usingProxyIds.insert(video.id)
            self.playProxied(video, at: start, url: url)
        }
    }

    private func cancelVariantCheck() {
        variantCheck?.task.cancel()
        variantCheck = nil
        deferredFailure = nil
    }

    private func startVariantCheck(_ video: Video, item: AVPlayerItem, master: URL) {
        cancelVariantCheck()
        let task = Task {
            let check = await HLSVariantCheck.check(master: master)
            guard !Task.isCancelled, variantCheck?.item === item else { return }
            // Still marked as running while the fallback starts: a failure meanwhile waits for it.
            await applyVariantCheck(check, video: video, item: item, master: master)
            guard !Task.isCancelled, variantCheck?.item === item else { return }
            variantCheck = nil
            let failure = deferredFailure?.item === item ? deferredFailure : nil
            deferredFailure = nil
            // The item failed while this ran and nothing replaced it: the usual recovery takes over.
            if let failure, current?.id == video.id, player.currentItem === item { itemFailed(failure.message) }
        }
        variantCheck = (video.id, item, task)
    }

    /// The check of the direct item's master finished. Nothing missing: playback goes on untouched.
    /// Some missing: the loopback proxy plays the master without them; none playable: the adaptive
    /// stream, else the muxed MP4.
    private func applyVariantCheck(_ check: HLSVariantCheck.Result, video: Video, item: AVPlayerItem, master: URL) async {
        guard current?.id == video.id else { return }
        if check.verified, check.missing.isEmpty { checkedCompleteIds.insert(video.id) }
        // A fallback (cached copy, MP4, proxy) already replaced the item, or the video is cast.
        guard player.currentItem === item, !usingProxyIds.contains(video.id), !isCasting else { return }
        guard !check.missing.isEmpty else { return }
        playbackLog.info("video \(video.id, privacy: .public): \(check.missing.count) HLS playlist(s) missing, playable=\(check.playable)")
        AppLog.event(.video, "\(video.id): variant check \(check.missing.count) missing, playable=\(check.playable)")
        let now = player.currentTime().seconds
        let position = now.isFinite && now > 1 ? now : (WatchProgress.resumePosition(saved: resumeAt, duration: knownDuration) ?? 0)
        if !check.playable {
            // Nothing playable yet (every variant or every audio track still 404): an HLS stream built
            // here from the adaptive formats plays the whole video in every quality.
            if let adaptive = await adaptivePlaybackURL(for: video.id) {
                guard current?.id == video.id, player.currentItem === item else { return }
                // YouTube's HLS has nothing to offer the loopback proxy fallback.
                usingProxyIds.insert(video.id)
                playProxied(video, at: position, url: adaptive)
                return
            }
            // Last resort: the 360p MP4 (googlevideo may stop it after the first megabytes).
            var mp4 = progressive?.id == video.id ? progressive?.url : nil
            if mp4 == nil { mp4 = await InnerTube.shared.progressiveStream(videoId: video.id) }
            guard current?.id == video.id, player.currentItem === item else { return }
            if let mp4, !failedProgressiveIds.contains(video.id) {
                progressive = (video.id, mp4)
                playProgressive(video, at: position, url: mp4)
                return
            }
        }
        if let local = await loopbackPlaybackURL(for: master, checkedMissing: check.missing) {
            guard current?.id == video.id, player.currentItem === item else { return }
            usingProxyIds.insert(video.id)
            playProxied(video, at: position, url: local)
        }
    }

    /// Waits until the item can seek (a seek sent earlier can be dropped), then moves to where the
    /// video was left. Returns the position it starts from.
    private func resumePosition(_ item: AVPlayerItem, videoId: String, isLive: Bool) async -> Double {
        guard !isLive, resumeAt > 0 else { return 0 }
        var waited = 0
        while item.status == .unknown, waited < 300, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(50))
            waited += 1
        }
        guard !Task.isCancelled, current?.id == videoId, player.currentItem === item,
              let target = WatchProgress.resumePosition(saved: resumeAt, duration: duration) else { return 0 }
        if item.status == .readyToPlay {
            await player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        }
        return target
    }

    /// Fills in what the current video was opened without (a link has only its id), here and in
    /// the history.
    private func fillIn(title: String?, channel: String?, channelId: String? = nil, avatar: String? = nil,
                        thumbnail: String? = nil, duration: Double? = nil, isLive: Bool = false) {
        guard var v = current else { return }
        let old = v
        if v.title.isEmpty, let title, !title.isEmpty { v.title = title }
        if v.channel.isEmpty, let channel, !channel.isEmpty { v.channel = channel }
        if v.channelId == nil { v.channelId = channelId }
        if v.channelAvatar == nil { v.channelAvatar = avatar }
        if v.thumbnail == nil { v.thumbnail = thumbnail }
        if v.durationText == nil, let duration { v.durationText = WatchProgress.durationText(duration) }
        // A link opens with `isLive` false; the player knows better. Never the other way round.
        if isLive, !v.isLive { v.isLive = true }
        guard v != old else { return }
        current = v
        library.updateWatchedVideo(v)
    }

    /// The item failed after the API answered (an expired link, a dropped network, a damaged file):
    /// try a fresh stream at the same position first, and only then show the Retry message.
    private func itemFailed(_ message: String?) {
        startupTask?.cancel()
        guard let video = current else { return }
        itemStatusObservation = nil
        // The variant check of this item is still running: what it finds decides the fallback
        // (a proxy without the missing playlists rather than the 360p MP4).
        if let check = variantCheck, check.id == video.id, let item = player.currentItem, check.item === item {
            deferredFailure = (item, message)
            isLoading = true
            isPlaying = false
            errorMessage = nil
            return
        }
        isLoading = false
        isPlaying = false
        trackingId = nil
        // A completed offline copy plays even with the network gone.
        if !failedCacheIds.contains(video.id), let local = VideoPlaybackCache.shared.localURL(for: video.id) {
            if (player.currentItem?.asset as? AVURLAsset)?.url.standardizedFileURL == local.standardizedFileURL {
                // The cached copy is what failed: replaying it would fail again, and every reload
                // would pick it before the stream. Drop the damaged package and stream instead.
                failedCacheIds.insert(video.id)
                VideoPlaybackCache.shared.remove(video.id)
            } else if playCached(video, at: elapsed, url: local) {
                return
            }
        }
        // Some networks/CDNs answer every HLS segment with HTTP 421. A muxed 360p MP4 uses one
        // URL on one host and still plays; use it before spending the HLS retries.
        if let fallback = progressive, fallback.id == video.id, !failedProgressiveIds.contains(video.id),
           playProgressive(video, at: elapsed, url: fallback.url) {
            return
        }
        // URLSession fetches the same segment URLs with 200 while AVPlayer gets 421: relay the
        // rest of the video through the loopback proxy, keeping the position.
        if let hls = hlsStream, hls.id == video.id, !usingProxyIds.contains(video.id) {
            AppLog.event(.video, "\(video.id): fallback loopback proxy")
            usingProxyIds.insert(video.id)
            isLoading = true
            errorMessage = nil
            let position = elapsed
            fallbackTask?.cancel()
            // A master the app checked with nothing missing needs no second check in the proxy.
            let checked: Set<String>? = checkedCompleteIds.contains(video.id) ? [] : nil
            fallbackTask = Task {
                let proxied = await loopbackPlaybackURL(for: hls.url, checkedMissing: checked)
                guard !Task.isCancelled else { return }
                guard current?.id == video.id else {
                    usingProxyIds.remove(video.id)
                    return
                }
                // The proxy couldn't listen: go on to the next way to play it (the video stays in
                // `usingProxyIds`, so this isn't tried again) rather than spin with no error.
                guard let proxied else { itemFailed(message); return }
                playProxied(video, at: position, url: proxied)
            }
            return
        }
        // The proxy couldn't fix YouTube's HLS either (its playlists still answer 404): build the
        // stream from the adaptive formats, at the same position.
        if let adaptive = adaptiveFormats, adaptive.id == video.id, !adaptiveTriedIds.contains(video.id) {
            AppLog.event(.video, "\(video.id): fallback adaptive (\(adaptive.formats.count) formats)")
            isLoading = true
            errorMessage = nil
            let position = elapsed
            fallbackTask?.cancel()
            fallbackTask = Task {
                let url = await adaptivePlaybackURL(for: video.id)
                guard !Task.isCancelled else { return }
                if let url, current?.id == video.id {
                    playProxied(video, at: position, url: url)
                } else if current?.id == video.id {
                    itemFailed(message)
                }
            }
            return
        }
        let attempts = failureCounts[video.id, default: 0]
        if attempts < 2, !isCasting {
            failureCounts[video.id] = attempts + 1
            let position = elapsed
            if position.isFinite, position > 0, !IncognitoMode.isOn {
                library.savePosition(video.id, position, duration: duration)
            }
            player.pause()
            player.replaceCurrentItem(with: nil)
            errorMessage = nil
            isLoading = true
            let fromUserQueue = playingFromUserQueue
            let autoQueue = queue
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5 + Double(attempts) * 1.5))
                guard let self, !Task.isCancelled, self.current?.id == video.id else { return }
                self.reload(video, queue: autoQueue, fromUserQueue: fromUserQueue, automatic: true)
                self.retryTask = nil
            }
            updateNowPlaying()
            return
        }
        errorMessage = message ?? String(localized: "Playback failed")
        AppLog.event(.video, "\(video.id): gave up after \(attempts) retries")
        updateNowPlaying()
    }

    /// Plays the rest of the video through the loopback HLS proxy, at the same position.
    @discardableResult
    private func playProxied(_ video: Video, at position: Double, url: URL) -> Bool {
        AppLog.event(.video, "\(video.id): path proxied HLS at \(Int(position))s")
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.preferredMaximumResolution = quality.size
        item.externalMetadata = Self.metadata(title: video.title, artist: video.channel)
        player.replaceCurrentItem(with: item)
        watchItem(item, for: video)
        refreshAudioTracks(for: item, video: video)
        trackingId = video.id
        isLoading = false
        isPlaying = false
        errorMessage = nil
        Task {
            if position > 1 { await player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
            // Music started meanwhile (like `startPlayback`): it keeps playing, and the video waits.
            guard current?.id == video.id, !Task.isCancelled, NowPlayingOwner.isVideo else { return }
            player.play()
            isPlaying = true
            updateNowPlaying()
        }
        return true
    }

    /// A muxed MP4 fallback (normally 360p) for a network that refuses HLS segments.
    @discardableResult
    private func playProgressive(_ video: Video, at position: Double, url: URL) -> Bool {
        AppLog.event(.video, "\(video.id): path MP4 host=\(AppLog.host(url)) at \(Int(position))s")
        failedProgressiveIds.insert(video.id)
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": [
            "User-Agent": InnerTube.userAgent(for: url),
            "Referer": "https://www.youtube.com/",
            "Origin": "https://www.youtube.com",
        ]])
        let item = AVPlayerItem(asset: asset)
        item.externalMetadata = Self.metadata(title: video.title, artist: video.channel)
        player.replaceCurrentItem(with: item)
        watchItem(item, for: video)
        refreshAudioTracks(for: item, video: video)
        trackingId = video.id
        isLoading = false
        isPlaying = false
        errorMessage = nil
        Task {
            if position > 1 { await player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
            // Music started meanwhile (like `startPlayback`): it keeps playing, and the video waits.
            guard current?.id == video.id, !Task.isCancelled, NowPlayingOwner.isVideo else { return }
            player.play()
            isPlaying = true
            updateNowPlaying()
        }
        return true
    }

    /// Replaces the failed remote item with the cached offline package at the same position.
    @discardableResult
    private func playCached(_ video: Video, at position: Double, url: URL) -> Bool {
        AppLog.event(.video, "\(video.id): path cached copy at \(Int(position))s")
        failedCacheIds.insert(video.id)
        let item = AVPlayerItem(asset: AVURLAsset(url: url))
        item.externalMetadata = Self.metadata(title: video.title, artist: video.channel)
        player.replaceCurrentItem(with: item)
        watchItem(item, for: video)
        refreshAudioTracks(for: item, video: video)
        trackingId = video.id
        isLoading = false
        isPlaying = false
        errorMessage = nil
        Task {
            if position > 1 { await player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
            // Music started meanwhile (like `startPlayback`): it keeps playing, and the video waits.
            guard current?.id == video.id, !Task.isCancelled, NowPlayingOwner.isVideo else { return }
            player.play()
            isPlaying = true
            updateNowPlaying()
        }
        return true
    }

    /// A fallback item (cached copy, MP4, loopback proxy) has its own audio renditions, or none:
    /// the menu must list those, keeping the language the viewer had picked when the new item has it.
    private func refreshAudioTracks(for item: AVPlayerItem, video: Video) {
        let previous = selectedAudio?.language
        audioTracks = []
        selectedAudio = nil
        audibleGroup = nil
        audibleOptions = [:]
        Task {
            await loadAudioTracks(item, originalLanguage: originalAudioLanguage)
            guard current?.id == video.id, player.currentItem === item else { return }
            if let previous, let match = audioTracks.first(where: { $0.language == previous }) { selectAudio(match) }
        }
    }

    private func watchItem(_ item: AVPlayerItem, for video: Video) {
        startupTask?.cancel()
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
            guard item.status == .failed else { return }
            let message = item.error?.localizedDescription
            Task { @MainActor in
                guard let self, self.current?.id == video.id, self.player.currentItem === item else { return }
                self.reportFailure(of: item, message: message)
            }
        }
    }

    /// The player's item failed: recover once per item, however many ways AVFoundation says so.
    private func reportFailure(of item: AVPlayerItem, message: String?) {
        guard reportedFailure !== item else { return }
        reportedFailure = item
        AppLog.playerItemFailed(.video, "\(current?.id ?? "-"): item failed", item: item)
        itemFailed(message)
    }

    private func applyCaptions(_ captions: [CaptionTrack]) {
        let preferredLanguage = Locale.current.language.languageCode?.identifier ?? "en"
        captionTracks = captions.sorted { a, b in
            let ra = (a.language.hasPrefix(preferredLanguage) ? 0 : 2) + (a.isAutoGenerated ? 1 : 0)
            let rb = (b.language.hasPrefix(preferredLanguage) ? 0 : 2) + (b.isAutoGenerated ? 1 : 0)
            return ra < rb
        }
        // Subtitles start off unless the viewer asked for them to turn on by themselves.
        if UserDefaults.standard.bool(forKey: "autoSubtitles"),
           let preferred = UserDefaults.standard.string(forKey: "captionLanguage"),
           let track = captions.first(where: { $0.language == preferred && !$0.isAutoGenerated })
            ?? captions.first(where: { $0.language == preferred }) {
            selectedCaption = track
        } else {
            selectedCaption = nil
        }
    }

    private func tick(_ t: Double) {
        guard t.isFinite, !isCasting else { return }
        // Give playback priority over a second HLS transfer, and skip caching
        // videos closed before they actually play.
        if let pending = pendingCache {
            if player.currentItem !== pending.item || current?.id != pending.id {
                pendingCache = nil
            } else if t >= pending.start + 2, player.timeControlStatus == .playing {
                startupTask?.cancel()
                pendingCache = nil
                VideoPlaybackCache.shared.start(id: pending.id, title: pending.title, hlsURL: pending.url)
            }
        }
        if let id = current?.id, trackingId == id { lastTick = (id, t) }
        updateCaption(t)
        skipSponsorSegment(at: t)
        saveProgressPeriodically()
    }

    private func skipSponsorSegment(at t: Double) {
        guard !segments.isEmpty, UserDefaults.standard.object(forKey: "sponsorBlock") as? Bool ?? true else { return }
        if let seg = segments.first(where: { t >= $0.start && t < $0.end - 0.5 }) {
            // The seek to this segment's end is still under way: don't seek and announce it again.
            if let last = lastSkip, last.end == seg.end, Date.now.timeIntervalSince(last.at) < 2 { return }
            lastSkip = (seg.end, .now)
            seek(to: seg.end)
            skippedNotice = String(localized: "Skipped \(seg.category.replacingOccurrences(of: "_", with: " "))")
            // Only the newest notice clears it, so a second skip's notice shows its full time.
            noticeTask?.cancel()
            noticeTask = Task {
                try? await Task.sleep(for: .seconds(2.5))
                guard !Task.isCancelled else { return }
                skippedNotice = nil
            }
        }
    }

    private func ended() {
        saveProgress(finished: true)
        // Watched to the end: nothing more to keep for it, until it plays again.
        trackingId = nil
        // The viewer's queue plays whatever the autoplay setting says.
        if !userQueue.isEmpty { playNext(); return }
        // It ran out: stop, rather than carry on with a related video.
        guard !playingFromUserQueue, UserDefaults.standard.object(forKey: "videoAutoplay") as? Bool ?? true, !queue.isEmpty else {
            stoppedAtEnd = true
            updateNowPlaying()
            return
        }
        playNext()
    }

    /// Whether next has something to play: the viewer's queue, else (unless that queue just ran out) Up next.
    var hasNext: Bool { !userQueue.isEmpty || (!playingFromUserQueue && !queue.isEmpty) }

    /// The automatic Up next, when it is what plays after this video.
    var autoNext: Video? { userQueue.isEmpty && !playingFromUserQueue ? queue.first : nil }

    func playNext() {
        // Keep the position of the video being left: `current` is cleared below.
        saveProgress()
        if !userQueue.isEmpty {
            playFromUserQueue(userQueue.removeFirst())
            return
        }
        guard !queue.isEmpty else { return }
        let next = queue.removeFirst()
        let rest = queue
        current = nil
        open(next, queue: rest)
    }

    // MARK: The viewer's queue

    /// Whether queueing a video starts it right away: nothing is playing, or the last video finished.
    var queueStartsNow: Bool { current == nil || stoppedAtEnd }

    /// True when the video was queued, false when it started playing because nothing else was.
    @discardableResult func addToQueue(_ video: Video) -> Bool { enqueue(video, next: false) }

    @discardableResult func playNextInQueue(_ video: Video) -> Bool { enqueue(video, next: true) }

    /// Nothing to wait for (no video, or the last one finished): the queue starts now.
    private func enqueue(_ video: Video, next: Bool) -> Bool {
        if queueStartsNow {
            if next || userQueue.isEmpty { playFromUserQueue(video); return false }
            userQueue.removeAll { $0.id == video.id }
            userQueue.append(video)
            playNext()
            return false
        }
        guard video.id != current?.id else { return true }
        userQueue.removeAll { $0.id == video.id }
        if next { userQueue.insert(video, at: 0) } else { userQueue.append(video) }
        return true
    }

    /// Play all: the first video now, the rest in the viewer's queue, then stop.
    func playAll(_ videos: [Video]) {
        guard let first = videos.first else { return }
        var seen: Set<String> = [first.id]
        userQueue = videos.dropFirst().filter { seen.insert($0.id).inserted }
        playFromUserQueue(first)
    }

    func playQueued(at index: Int) {
        guard userQueue.indices.contains(index) else { return }
        playFromUserQueue(userQueue.remove(at: index))
    }

    /// The row that asked may have been built before autoplay took the first video off the queue:
    /// `move` traps on an index that is no longer there, so every offset is checked here.
    func moveQueue(from source: IndexSet, to destination: Int) {
        guard !source.isEmpty, source.allSatisfy({ userQueue.indices.contains($0) }),
              destination >= 0, destination <= userQueue.count else { return }
        userQueue.move(fromOffsets: source, toOffset: destination)
    }

    func removeFromQueue(at offsets: IndexSet) {
        guard offsets.allSatisfy({ userQueue.indices.contains($0) }) else { return }
        userQueue.remove(atOffsets: offsets)
    }

    /// Actions from a row act on the video's id, not the index it was drawn with.
    func playQueued(id: String) {
        guard let index = userQueue.firstIndex(where: { $0.id == id }) else { return }
        playQueued(at: index)
    }

    func removeFromQueue(id: String) {
        guard let index = userQueue.firstIndex(where: { $0.id == id }) else { return }
        userQueue.remove(at: index)
    }

    /// `delta` is -1 for Move Up and +1 for Move Down.
    func moveQueue(id: String, by delta: Int) {
        guard let index = userQueue.firstIndex(where: { $0.id == id }) else { return }
        let target = index + delta
        guard userQueue.indices.contains(target) else { return }
        userQueue.move(fromOffsets: IndexSet(integer: index), toOffset: delta > 0 ? target + 1 : target)
    }

    func clearQueue() { userQueue = [] }

    private func playFromUserQueue(_ video: Video) {
        // Up next is rebuilt from this video's related videos.
        queue = []
        saveProgress()
        if current?.id == video.id { current = nil }
        open(video, queue: [], fromUserQueue: true)
    }

    private static let userQueueKey = "videoUserQueue"

    private static func loadUserQueue() -> [Video] {
        guard let data = UserDefaults.standard.data(forKey: userQueueKey) else { return [] }
        return (try? JSONDecoder().decode([Video].self, from: data)) ?? []
    }

    private func saveUserQueue() {
        UserDefaults.standard.set(try? JSONEncoder().encode(userQueue), forKey: Self.userQueueKey)
    }

    // MARK: Now Playing

    var nowPlayingTitle: String { details?.title ?? current?.title ?? "" }
    var nowPlayingChannel: String { details?.channel.name ?? current?.channel ?? "" }

    var elapsed: Double {
        if isCasting { return castPosition }
        let t = player.currentTime().seconds
        return t.isFinite ? max(t, 0) : 0
    }

    var duration: Double {
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 { return d }
        return knownDuration
    }

    /// Publishes the video to the Lock Screen, Control Center and the Live Activity while it owns them.
    func updateNowPlaying() {
        guard NowPlayingOwner.isVideo else { return }
        let commands = MPRemoteCommandCenter.shared()
        commands.nextTrackCommand.isEnabled = hasNext
        commands.previousTrackCommand.isEnabled = current != nil
        defer { LiveActivitySync.updateVideo(self) }
        guard let video = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            MPNowPlayingInfoCenter.default().playbackState = .stopped
            return
        }
        let isLive = video.isLive || (player.currentItem?.duration.isIndefinite ?? false)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: nowPlayingTitle,
            MPMediaItemPropertyArtist: nowPlayingChannel,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(player.rate == 0 ? player.defaultRate : player.rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(player.defaultRate),
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: isLive,
        ]
        if !isLive { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let cached = artworkCache, cached.id == video.id {
            info[MPMediaItemPropertyArtwork] = cached.artwork
        } else if let url = video.thumbnailURL, artworkLoadingId != video.id {
            artworkLoadingId = video.id
            Task {
                // Through the artwork loader's disk cache: the watch page has usually downloaded this thumbnail already.
                let image = await ArtworkLoader.shared.fullImage(url).map(Self.removingLetterbox)
                if self.artworkLoadingId == video.id { self.artworkLoadingId = nil }
                // The video may have changed while the thumbnail loaded.
                guard let image, self.current?.id == video.id else { return }
                self.artworkCache = (video.id, Self.artwork(image))
                LiveActivitySync.saveVideoArtwork(image, videoId: video.id)
                self.updateNowPlaying()
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
    }

    /// MediaPlayer asks for the image on its own queue, so the closure must not be main-actor isolated.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    /// YouTube's hqdefault thumbnails are 4:3 with black bars around a 16:9 picture: keep the picture.
    nonisolated static func removingLetterbox(_ image: UIImage) -> UIImage {
        guard let cg = image.cgImage, abs(Double(cg.width) / Double(max(cg.height, 1)) - 4.0 / 3.0) < 0.05 else { return image }
        let bar = Int(Double(cg.height) * 0.125)
        guard let cropped = cg.cropping(to: CGRect(x: 0, y: bar, width: cg.width, height: cg.height - 2 * bar)) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }

    // MARK: Audio tracks (dubbing)

    private func loadAudioTracks(_ item: AVPlayerItem, originalLanguage: String?) async {
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible), group.options.count > 1 else { return }
        var found: [String: AVMediaSelectionOption] = [:]
        var options: [AudioTrackOption] = []
        for option in group.options {
            // The HLS NAME ("العربية - dubbed", "American English - original") is the option's title metadata;
            // displayName is only the localized language.
            var title = ""
            if let item = AVMetadataItem.metadataItems(from: option.commonMetadata, filteredByIdentifier: .commonIdentifierTitle).first,
               let value = try? await item.load(.stringValue) {
                title = value
            }
            let tag = option.extendedLanguageTag ?? option.locale?.identifier
            let lowerTitle = title.lowercased()
            let isOriginal = lowerTitle.contains("original")
                || (!lowerTitle.contains("dubbed") && tag != nil && tag == originalLanguage)
            let name = tag.flatMap { Locale.current.localizedString(forIdentifier: $0) } ?? option.displayName
            guard found[name] == nil else { continue }
            found[name] = option
            var track = AudioTrackOption(name: name, language: tag, isOriginal: isOriginal, isDubbed: lowerTitle.contains("dubbed"))
            track.rawName = name
            options.append(track)
        }
        // Another video (or a fallback item) replaced this one while its renditions loaded: they
        // aren't the player's, and selecting one would hand the new item another asset's group.
        guard player.currentItem === item else { return }
        audibleGroup = group
        audibleOptions = found
        audioTracks = options.sorted { $0.isOriginal && !$1.isOriginal }
        if let original = audioTracks.first(where: \.isOriginal) ?? audioTracks.first { selectAudio(original) }
    }

    func selectAudio(_ track: AudioTrackOption) {
        guard let group = audibleGroup, let option = audibleOptions[track.rawName] else { return }
        player.currentItem?.select(option, in: group)
        selectedAudio = track
    }

    // MARK: Captions

    /// The C key: subtitles off when on; otherwise the viewer's last language, else the device's.
    func toggleCaptions() {
        if selectedCaption != nil { selectCaption(nil); return }
        let preferred = UserDefaults.standard.string(forKey: "captionLanguage")
            ?? Locale.current.language.languageCode?.identifier ?? "en"
        let track = captionTracks.first(where: { $0.language == preferred })
            ?? captionTracks.first(where: { $0.language.hasPrefix(preferred) && !$0.isAutoGenerated })
            ?? captionTracks.first(where: { $0.language.hasPrefix(preferred) })
            ?? captionTracks.first
        if let track { selectCaption(track) }
    }

    func selectCaption(_ track: CaptionTrack?) {
        selectedCaption = track
        UserDefaults.standard.set(track?.language, forKey: "captionLanguage")
    }

    private func loadCaptions() async {
        cues = []
        currentCaption = nil
        guard let track = selectedCaption,
              let (data, _) = try? await MediaNetwork.session.data(from: track.url),
              let text = String(data: data, encoding: .utf8), selectedCaption == track else { return }
        // A long auto-generated track is thousands of cues with a regex each: parse it off the main thread.
        let parsed = await Task.detached(priority: .userInitiated) { Self.parseVTT(text) }.value
        guard selectedCaption == track else { return }
        cues = parsed
        updateCaption(player.currentTime().seconds)
    }

    private func updateCaption(_ t: Double) {
        guard !cues.isEmpty else { if currentCaption != nil { currentCaption = nil }; return }
        let text = cues.last { t >= $0.start && t < $0.end }?.text
        if text != currentCaption { currentCaption = text }
    }

    /// The whole subtitle track, for transcript search and for reading without playing. Cached in
    /// the OfflineStore so a video opened without a connection still has its transcript.
    func transcript() async -> [CaptionCue] {
        guard let video = current else { return [] }
        if let saved = OfflineStore.shared.transcript(id: video.id), !saved.isEmpty { return saved }
        if captionTracks.isEmpty,
           let info = try? await InnerTube.shared.player(videoId: video.id, quick: true), current?.id == video.id {
            applyCaptions(info.captions)
        }
        let preferred = Locale.current.language.languageCode?.identifier ?? "en"
        guard let track = captionTracks.first(where: { $0.language.hasPrefix(preferred) && !$0.isAutoGenerated })
                ?? captionTracks.first(where: { $0.language.hasPrefix(preferred) })
                ?? captionTracks.first else { return [] }
        var request = URLRequest(url: track.url)
        request.setValue(InnerTube.userAgent(for: track.url), forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await MediaNetwork.session.data(for: request),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let parsed = await Task.detached(priority: .userInitiated) { Self.parseVTT(text) }.value
        guard !parsed.isEmpty, current?.id == video.id else { return [] }
        OfflineStore.shared.saveTranscript(parsed, id: video.id)
        return parsed
    }

    nonisolated static func parseVTT(_ text: String) -> [CaptionCue] {
        func seconds(_ s: Substring) -> Double? {
            let parts = s.split(separator: ":").map { Double($0.replacingOccurrences(of: ",", with: ".")) }
            guard !parts.contains(where: { $0 == nil }) else { return nil }
            return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        }
        var cues: [CaptionCue] = []
        let blocks = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: true)
            guard let timing = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let ends = lines[timing].components(separatedBy: "-->")
            guard ends.count == 2,
                  let start = seconds(Substring(ends[0].trimmingCharacters(in: .whitespaces))),
                  let end = seconds(Substring(ends[1].trimmingCharacters(in: .whitespaces).split(separator: " ").first ?? "")) else { continue }
            let body = lines[(timing + 1)...].joined(separator: "\n")
                .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .decodingHTMLEntities
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            // Auto-generated tracks repeat the previous line as a rolling window; keep the newest line only.
            if let last = cues.last, body.hasPrefix(last.text), end - start < 0.05 { continue }
            cues.append(CaptionCue(start: start, end: end, text: body))
        }
        return cues
    }

    func seek(to seconds: Double) {
        startupTask?.cancel()
        if isCasting {
            CastManager.shared.seek(to: seconds)
            castPosition = seconds
            updateNowPlaying()
            return
        }
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600))
    }

    /// Keeps where the current video is. A finished video starts over next time.
    func saveProgress(finished: Bool = false) {
        guard !IncognitoMode.isOn else { return } // Incognito: nothing is recorded.
        guard let video = current else { return }
        if finished || stoppedAtEnd { library.savePosition(video.id, 0); return }
        // Before the video has started where it was, its position is 0 and says nothing.
        guard trackingId == video.id, !video.isLive, player.currentItem?.duration.isIndefinite != true || isCasting else { return }
        lastProgressSave = .now
        let t = elapsed
        guard t.isFinite else { return }
        library.savePosition(video.id, t, duration: duration)
    }

    /// While playing, the position is written every few seconds, so it survives a crash.
    private func saveProgressPeriodically() {
        guard isPlaying, Date.now.timeIntervalSince(lastProgressSave) >= WatchProgress.saveInterval else { return }
        saveProgress()
    }

    private static func metadata(title: String, artist: String) -> [AVMetadataItem] {
        func item(_ id: AVMetadataIdentifier, _ value: String) -> AVMetadataItem {
            let m = AVMutableMetadataItem(); m.identifier = id; m.value = value as NSString; m.extendedLanguageTag = "und"; return m
        }
        return [item(.commonIdentifierTitle, title), item(.commonIdentifierArtist, artist)]
    }

    static func parseChapters(_ description: String) -> [Chapter] {
        let regex = try! NSRegularExpression(pattern: #"^\s*[\(\[]?((?:\d{1,2}:)?\d{1,2}:\d{2})[\)\]]?\s*[-–—:]?\s*(.+)$"#, options: .anchorsMatchLines)
        let ns = description as NSString
        let chapters = regex.matches(in: description, range: NSRange(location: 0, length: ns.length)).compactMap { m -> Chapter? in
            guard let t = ns.substring(with: m.range(at: 1)).durationSeconds else { return nil }
            return Chapter(time: Double(t), title: ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces))
        }
        guard chapters.count >= 3, chapters.first?.time == 0 else { return [] }
        return chapters
    }

    nonisolated static func sponsorSegments(_ videoId: String) async -> [SponsorSegment] {
        let categories = #"["sponsor","selfpromo","interaction","intro","outro","music_offtopic"]"#
        guard let cats = categories.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://sponsor.ajay.app/api/skipSegments?videoID=\(videoId)&categories=\(cats)"),
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
        return J(data: data).array.compactMap { s in
            let seg = s["segment"].array
            guard seg.count == 2, let a = seg[0].double, let b = seg[1].double, b > a else { return nil }
            return SponsorSegment(start: a, end: b, category: s["category"].string ?? "sponsor")
        }
    }
}

// MARK: Google Cast

extension VideoPlayerModel {
    /// The receiver plays this video: transport goes there.
    var isCasting: Bool { CastManager.shared.isCastingVideo(current?.id) }

    /// The loaded video starts: on the receiver while a Cast session is up, else here.
    fileprivate func startPlayback(at start: Double) {
        guard NowPlayingOwner.isVideo else { return }
        // Reloaded after a media services reset while it was paused: it stays paused, ready.
        if let held = pausedAfterResetId, held == current?.id {
            pausedAfterResetId = nil
            return
        }
        if CastManager.shared.isConnected {
            let t = player.currentTime().seconds
            castCurrent(at: max(start, t.isFinite ? t : 0), autoplay: true)
        } else {
            player.play()
        }
    }

    /// Plays the current video on the receiver, through the proxy (googlevideo's HLS has no CORS
    /// headers), from `position` or where it is here.
    func castCurrent(at position: Double? = nil, autoplay: Bool? = nil) {
        guard let video = current else { return }
        let start = position ?? elapsed
        let play = autoplay ?? (isPlaying || player.timeControlStatus != .paused)
        player.pause()
        castTask?.cancel()
        castTask = Task {
            do {
                let stream: (id: String, url: URL, isLive: Bool)
                if let known = castStream, known.id == video.id {
                    stream = known
                } else {
                    // A downloaded video plays from its file here; the receiver streams it from YouTube.
                    let info = try await InnerTube.shared.player(videoId: video.id, purpose: .hls)
                    guard let url = info.hlsURL else { throw InnerTubeError.noStream }
                    stream = (video.id, url, info.isLive)
                    castStream = stream
                }
                let endpoint = try await CastManager.shared.proxyEndpoint()
                guard !Task.isCancelled, current?.id == video.id, CastManager.shared.isConnected else { return }
                let url = CastProxyServer.shared.playlistURL(for: stream.url, host: endpoint.host, port: endpoint.port)
                let isLive = stream.isLive || video.isLive
                // YouTube's HLS: MPEG-TS video segments with separate packed-AAC audio renditions
                // (checked with curl); live streams mux the audio into the TS segments.
                let item = CastItem(id: video.id, url: url, contentType: "application/x-mpegurl", title: nowPlayingTitle,
                                    subtitle: nowPlayingChannel, artwork: video.thumbnailURL, duration: duration,
                                    isVideo: true, isLive: isLive,
                                    hlsSegmentFormat: isLive ? .TS : .AAC, hlsVideoSegmentFormat: .MPEG2_TS)
                CastManager.shared.loadVideo(item, position: start, autoplay: play, rate: player.defaultRate)
                castPosition = start
                trackingId = video.id
                isPlaying = play
                isLoading = false
                updateNowPlaying()
            } catch {
                guard !Task.isCancelled, (error as? URLError)?.code != .cancelled else { return }
                castLog.error("video cast failed: \(String(describing: error), privacy: .public)")
                AppState.current?.showToast("Couldn't cast this video: \(error.localizedDescription)")
            }
        }
    }

    func castStatusChanged(_ status: CastStatus, id: String) {
        guard isCasting, id == current?.id else { return }
        switch status.state {
        case .playing: isPlaying = true
        case .paused: isPlaying = false
        case .buffering: break
        case .idle:
            isPlaying = false
            if status.idleReason == .finished {
                castPosition = 0
                ended()
                return
            }
        }
        if status.state != .idle, status.position.isFinite { castPosition = status.position }
        if status.state == .paused { saveProgress() }
        updateNowPlaying()
    }

    func castTick(_ position: Double, id: String) {
        guard isCasting, id == current?.id, isPlaying else { return }
        castPosition = position
        skipSponsorSegment(at: position)
        saveProgressPeriodically()
    }

    func castLoadFailed(id: String) {
        guard id == current?.id else { return }
        isPlaying = false
        updateNowPlaying()
    }

    /// The session ended: the video continues here where the receiver was.
    func castEnded(id: String, at position: Double, wasPlaying: Bool) {
        guard id == current?.id else { return }
        castPosition = 0
        if position > 0, trackingId == id, !IncognitoMode.isOn { library.savePosition(id, position, duration: duration) }
        if position > 0 { player.seek(to: CMTime(seconds: position, preferredTimescale: 600)) }
        if wasPlaying, NowPlayingOwner.isVideo { player.play() } else { isPlaying = false }
        updateNowPlaying()
    }
}

