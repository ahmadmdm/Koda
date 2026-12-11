import SwiftUI
import AVFoundation
import GoogleCast
import MediaPlayer
import Observation
import UIKit
import os

nonisolated let playbackLog = Logger(subsystem: "com.koda.ios", category: "playback")

enum RepeatMode: String, CaseIterable { case off, all, one
    var icon: String { self == .one ? "repeat.1" : "repeat" }
}

/// The shared music queue and its AVPlayer: play next, add to queue, reorder,
/// remove, shuffle and repeat that survive restarts, radio that extends the
/// queue, speed, sleep timer, volume normalisation, lock-screen controls and
/// play statistics.
@MainActor
@Observable
final class MusicPlayer {
    static let shared = MusicPlayer()

    private(set) var queue: [Song] = [] { didSet { queueChanged = true; syncCurrentId(); scheduleCastSync() } }
    private(set) var index: Int = 0 { didSet { syncCurrentId(); scheduleCastSync() } }
    var current: Song? { queue.indices.contains(index) ? queue[index] : nil }
    /// The current song's id, stored apart from `queue`: song rows compare against it, and reading
    /// `current` would redraw every visible row whenever the queue grows or a duration is filled in.
    private(set) var currentId: String?
    var upNext: [Song] { queue.indices.contains(index + 1) ? Array(queue[(index + 1)...]) : [] }

    private(set) var isPlaying = false
    private(set) var isLoading = false
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    var errorMessage: String?

    var shuffle = UserDefaults.standard.bool(forKey: "shuffle") { didSet { UserDefaults.standard.set(shuffle, forKey: "shuffle") } }
    var repeatMode = RepeatMode(rawValue: UserDefaults.standard.string(forKey: "repeatMode") ?? "off") ?? .off {
        didSet {
            UserDefaults.standard.set(repeatMode.rawValue, forKey: "repeatMode")
            if isCastingMusic, oldValue != repeatMode { CastManager.shared.setRepeatOne(repeatMode == .one); scheduleCastSync() }
        }
    }
    var rate: Float = 1 {
        didSet {
            if isCastingMusic { CastManager.shared.setRate(rate) } else if isPlaying {
                player.rate = rate
                crossfadePlayer?.rate = rate
            }
            updateNowPlaying()
        }
    }
    var radioEnabled = true
    /// When a car (or any Bluetooth audio route) connects, carry on the restored queue.
    var resumeOnBluetooth: Bool {
        UserDefaults.standard.object(forKey: "resumeOnBluetooth") as? Bool ?? true
    }

    var sleepTimerEnd: Date?
    /// Nothing is queued on a Cast receiver after the song while this is on.
    var sleepAtEndOfTrack = false { didSet { if oldValue != sleepAtEndOfTrack { scheduleCastSync() } } }
    @ObservationIgnored private var sleepTask: Task<Void, Never>?

    @ObservationIgnored private(set) var player = AVPlayer()
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var resolved: [String: (url: URL, loudness: Double?, expires: Date)] = [:]
    @ObservationIgnored private var listenedSeconds: Double = 0
    @ObservationIgnored private var playRecordIndex: Int?
    @ObservationIgnored private var lastRecordedSeconds: Double = 0
    @ObservationIgnored private var lastTick: Double = 0
    @ObservationIgnored private var artworkCache: (String, MPMediaItemArtwork)?
    @ObservationIgnored private var radioSeed: String?
    /// The song whose ending (skip or full listen) was already learned, so it is counted once.
    @ObservationIgnored private var learnedId: String?
    /// The song the listener just picked. If it cannot play, say so and stay on it: skipping on
    /// to the radio's next song made it look as if a different song had been chosen.
    @ObservationIgnored private var chosenId: String?
    /// Failed loads per song, for a short automatic recovery before showing an error.
    @ObservationIgnored private var failureCounts: [String: Int] = [:]
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    /// Crossfade: a second player carries the next song in while the current one fades out.
    @ObservationIgnored private var crossfadePlayer: AVPlayer?
    @ObservationIgnored private var crossfadeTask: Task<Void, Never>?
    @ObservationIgnored private var crossfading = false
    @ObservationIgnored private var crossfadeRestoreVolume: Float = 1
    /// The song we already tried to overlap, so a failed attempt doesn't retry every tick.
    @ObservationIgnored private var crossfadeAttemptedId: String?
    /// Bumped whenever a new queue replaces the old one, so radio results for the old one are dropped.
    @ObservationIgnored private var queueGeneration = 0
    /// Whether the listener wants sound: cleared by a pause during loading, so the load doesn't override it.
    @ObservationIgnored private var wantsPlayback = false
    /// The song the AVPlayer's current item was made for.
    @ObservationIgnored private var itemSongId: String?
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var artworkLoadingId: String?
    /// Whether `queue` changed since the session last saved it, and which window of it was saved.
    @ObservationIgnored private var queueChanged = true
    @ObservationIgnored private var savedQueueStart = -1
    @ObservationIgnored private var savedPositionBucket = -1
    /// The songs this app queued on the Cast receiver after the current one, in order.
    @ObservationIgnored private var castQueued: [String] = []
    @ObservationIgnored private var castSyncTask: Task<Void, Never>?

    var library: LibraryStore { .shared }

    /// Seconds of overlap between songs; 0 turns crossfade/AutoMix off.
    var crossfadeSeconds: Double {
        UserDefaults.standard.object(forKey: "crossfadeSeconds") as? Double ?? 4
    }

    init() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
        installTimeObserver(on: player)
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            // Compare identities, so the non-Sendable notification never crosses into the main actor.
            let ended = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let ended, let current = self.player.currentItem, ended == ObjectIdentifier(current) else { return }
                self.trackEnded()
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init)
            MainActor.assumeIsolated {
                // A call on the iPhone doesn't stop what plays on the TV; the keeper loop carries on.
                if type == .ended { CastBackgroundKeeper.resumeIfNeeded() }
                guard let self, !self.isCasting else { return }
                if type == .began {
                    self.wasPlayingBeforeInterruption = self.isPlaying
                    self.isPlaying = false
                    self.updateNowPlaying()
                } else if type == .ended {
                    // Resume only what the interruption stopped, not music the listener had paused.
                    if options?.contains(.shouldResume) == true, self.wasPlayingBeforeInterruption { self.play() }
                    self.wasPlayingBeforeInterruption = false
                }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] note in
            let reason = (note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                guard let self, !self.isCasting else { return }
                switch reason {
                case .oldDeviceUnavailable:
                    // Headphones unplugged or a car left: AVPlayer pauses, so say so everywhere.
                    if self.isPlaying || self.wantsPlayback { self.stopPlayback() }
                case .newDeviceAvailable:
                    // A car's Bluetooth link came back: resume what the listener was hearing.
                    let shouldResume = self.wantsPlayback
                        || (self.resumeOnBluetooth && self.current != nil && self.currentTime > 5)
                    if shouldResume, !self.isPlaying, self.player.currentItem?.status == .readyToPlay {
                        self.wantsPlayback = true
                        self.player.playImmediately(atRate: self.rate)
                        self.isPlaying = true
                        self.updateNowPlaying()
                    }
                default:
                    break
                }
            }
        }
        NotificationCenter.default.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.current != nil, !self.isCasting else { return }
                let position = self.currentTime
                self.resolved.removeAll()
                self.load(autoplay: self.wantsPlayback, resumeAt: position)
            }
        }
        // Going to the background, keep the play record's listened time current, which is otherwise
        // written every 30 seconds.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flushPlayRecord() }
        }
        setupRemoteCommands()
        restoreSession()
        // The widgets and Live Activity may still show the previous run playing: show it paused.
        Task { WidgetSync.update(self) }
        PlaybackCommandCenter.handler = { [weak self] command in
            guard let self else { return }
            // Widget and Live Activity buttons act on whichever player owns Now Playing.
            if NowPlayingOwner.isVideo { VideoPlayerModel.shared.handle(command); return }
            switch command {
            case .toggle: self.togglePlay()
            case .next: self.next()
            case .previous: self.previous()
            case .like: if let song = self.current { self.library.toggleLike(song); self.updateNowPlaying() }
            }
        }
    }

    // MARK: Queue control

    func play(_ songs: [Song], startAt requested: Int = 0, shuffled: Bool = false, radio: Bool = false) {
        guard !songs.isEmpty else { return }
        // An index from a list that changed meanwhile must not crash the player.
        let startAt = min(max(requested, 0), songs.count - 1)
        playbackLog.info("play \(songs[startAt].id, privacy: .public) \(songs[startAt].title, privacy: .public) radio=\(radio)")
        retryTask?.cancel()
        failureCounts.removeAll()
        commitListening()
        // "Don't play this again": a blocked song is left out of what plays after the one picked.
        let blocked = AffinityStore.shared.blockedIds
        var list = songs
        var start = startAt
        if !blocked.isEmpty {
            let chosen = songs[startAt].id
            let before = songs[..<startAt].filter { !blocked.contains($0.id) }
            list = before + [songs[startAt]] + songs[(startAt + 1)...].filter { !blocked.contains($0.id) && $0.id != chosen }
            start = before.count
        }
        if shuffled {
            let first = list.remove(at: start)
            list.shuffle()
            list.insert(first, at: 0)
            start = 0
            shuffle = true
        }
        queue = list
        index = min(start, list.count - 1)
        queueGeneration += 1
        let radio = radio && !songs[startAt].isLocal
        radioSeed = radio ? songs[startAt].id : nil
        chosenId = songs[startAt].id
        load(autoplay: true)
        if radio { Task { await extendWithRadio(seed: songs[startAt].id) } }
        saveSession()
        SmartSuggestions.donatePlay(songs[startAt])
    }

    func startRadio(from song: Song) {
        guard !song.isLocal else { return }
        play([song], radio: true)
    }

    func playNext(_ songs: [Song]) {
        guard current != nil else { play(songs); return }
        let ids = Set(songs.map(\.id))
        var rest = queue.enumerated().filter { $0.offset <= index || !ids.contains($0.element.id) }.map(\.element)
        let insertAt = min(index + 1, rest.count)
        rest.insert(contentsOf: songs.filter { $0.id != current?.id }, at: insertAt)
        queue = rest
        saveSession()
    }

    func addToQueue(_ songs: [Song]) {
        guard current != nil else { play(songs); return }
        let existing = Set(queue.map(\.id))
        queue += songs.filter { !existing.contains($0.id) }
        saveSession()
    }

    func move(from source: IndexSet, to destination: Int) {
        guard current != nil else { return }
        // Offsets are relative to `upNext`.
        var next = upNext
        next.move(fromOffsets: source, toOffset: destination)
        queue = Array(queue[...index]) + next
        saveSession()
    }

    func removeFromUpNext(at offsets: IndexSet) {
        guard current != nil else { return }
        var next = upNext
        next.remove(atOffsets: offsets)
        queue = Array(queue[...index]) + next
        saveSession()
    }

    func jump(toUpNext offset: Int) {
        let target = index + 1 + offset
        guard offset >= 0, queue.indices.contains(target) else { return }
        commitListening()
        index = target
        load(autoplay: true)
        saveSession()
    }

    func clearUpNext() {
        guard current != nil else { return }
        queue = Array(queue[...index])
        saveSession()
    }

    // MARK: Transport

    func togglePlay() { isPlaying ? pause() : play() }

    func play() {
        guard let song = current else { return }
        // A deliberate Play after the automatic recovery gave up gets a fresh set of attempts.
        if player.currentItem == nil {
            failureCounts[song.id] = 0
            retryTask?.cancel()
        }
        wantsPlayback = true
        claimAudio()
        if isCasting {
            // On the receiver already: resume it; otherwise (a video was cast since, or it finished) load it there.
            let cast = CastManager.shared
            if cast.isCastingMusic, cast.lastStatus?.contentID == song.id, cast.lastStatus?.state != .idle {
                cast.play()
                isPlaying = true
                updateNowPlaying()
            } else if isLoading {
                isPlaying = true
            } else {
                load(autoplay: true, resumeAt: currentTime)
            }
            return
        }
        // A stream that failed twice is still installed: never let Play report a failed item as playing.
        if player.currentItem?.status == .failed {
            load(autoplay: true, resumeAt: currentTime)
            return
        }
        if player.currentItem == nil || itemSongId != song.id {
            // The player holds nothing, or still the previous song: let the running load start this
            // one, or load it at the saved position.
            if isLoading { isPlaying = true; updateNowPlaying() } else { load(autoplay: true, resumeAt: currentTime) }
            return
        }
        player.playImmediately(atRate: rate)
        isPlaying = true
        updateNowPlaying()
        haptic()
    }

    func pause() {
        stopPlayback()
        haptic()
    }

    private func stopPlayback() {
        cancelCrossfade()
        wantsPlayback = false
        player.pause()
        if isCastingMusic { CastManager.shared.pause() }
        isPlaying = false
        updateNowPlaying()
        saveSession()
    }

    /// A minimized or Picture in Picture video would play over the music, and it leaves the
    /// session set up for movies.
    private func claimAudio() {
        NowPlayingOwner.claim(.music)
        VideoPlayerModel.shared.player.pause()
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
    }

    func next() {
        cancelCrossfade()
        learnOutcome(ended: false)
        // Repeat one applies to the song that is playing, not to the Next button: skipping keeps it.
        guard index + 1 < queue.count || repeatMode == .all else {
            // The end of the queue: the radio may add songs, and only then does the song change.
            Task { await extendWithRadio(seed: current?.id, thenAdvance: true) }
            return
        }
        // A play is counted per song: commit only once the listener is really leaving this one.
        commitListening()
        index = index + 1 < queue.count ? index + 1 : 0
        load(autoplay: true)
        saveSession()
        haptic()
    }

    func previous() {
        cancelCrossfade()
        if currentTime > 3 { seek(to: 0); return }
        guard index > 0 else { seek(to: 0); return }
        commitListening()
        index -= 1
        load(autoplay: true)
        saveSession()
        haptic()
    }

    func seek(to seconds: Double) {
        cancelCrossfade()
        crossfadeAttemptedId = nil
        if isCastingMusic {
            CastManager.shared.seek(to: seconds)
            currentTime = seconds
            lastTick = seconds
            updateNowPlaying()
            return
        }
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
        lastTick = seconds
        updateNowPlaying()
    }

    func skip(by seconds: Double) { seek(to: min(max(0, currentTime + seconds), duration)) }

    func toggleShuffle() {
        shuffle.toggle()
        if shuffle, queue.count > index + 2 {
            queue = Array(queue[...index]) + upNext.shuffled()
            saveSession()
        }
        haptic()
    }

    func cycleRepeat() {
        let all = RepeatMode.allCases
        repeatMode = all[(all.firstIndex(of: repeatMode)! + 1) % all.count]
        updateNowPlaying()
        haptic()
    }

    // MARK: Sleep timer

    func setSleepTimer(minutes: Int?) {
        guard let minutes else {
            sleepTask?.cancel()
            sleepAtEndOfTrack = false
            sleepTimerEnd = nil
            return
        }
        setSleepTimer(until: Date().addingTimeInterval(Double(minutes) * 60))
    }

    /// Stops the music at a clock time: the next time the clock shows `hour:minute`, today or
    /// tomorrow (see `SleepTimerMath.nextEnd`).
    func setSleepTimer(atHour hour: Int, minute: Int) {
        setSleepTimer(until: SleepTimerMath.nextEnd(hour: hour, minute: minute, after: Date()))
    }

    func setSleepTimer(until end: Date) {
        sleepTask?.cancel()
        sleepAtEndOfTrack = false
        sleepTimerEnd = end
        let seconds = max(0, end.timeIntervalSinceNow)
        sleepTask = Task {
            try? await Task.sleep(until: .now + .seconds(seconds))
            guard !Task.isCancelled else { return }
            self.pause()
            self.sleepTimerEnd = nil
        }
    }

    func sleepAtEnd() { sleepTask?.cancel(); sleepTimerEnd = nil; sleepAtEndOfTrack = true }

    // MARK: Loading

    private func load(autoplay: Bool, resumeAt: Double = 0) {
        guard let song = current else { return }
        loadTask?.cancel()
        learnedId = nil
        statusObservation = nil
        wantsPlayback = autoplay
        if autoplay { claimAudio() }
        errorMessage = nil
        isLoading = true
        currentTime = resumeAt
        lastTick = resumeAt
        playRecordIndex = nil
        lastRecordedSeconds = 0
        listenedSeconds = 0
        duration = Double(song.duration ?? 0)
        player.pause()
        updateNowPlaying()
        loadTask = Task { [self] in
            do {
                let (url, loudness) = try await streamURL(for: song)
                guard !Task.isCancelled, self.current?.id == song.id else { return }
                if CastManager.shared.isConnected {
                    try await self.castLoad(song, url: url, resumeAt: resumeAt)
                    return
                }
                let asset = AVURLAsset(url: url, options: url.isFileURL ? nil : ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": InnerTube.userAgent(for: url)]])
                let item = AVPlayerItem(asset: asset)
                item.audioTimePitchAlgorithm = .timeDomain
                item.preferredForwardBufferDuration = 30
                // Observe before the item is in the player, with its current status, so a quick
                // readyToPlay or failure is never missed.
                self.statusObservation = item.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
                    Task { @MainActor in
                        guard let self, self.current?.id == song.id else { return }
                        if item.status == .readyToPlay {
                            self.isLoading = false
                            // YouTube's length is authoritative: AVPlayer misreads fragmented m4a.
                            let d = item.duration.seconds
                            if (self.current?.duration ?? 0) == 0, d.isFinite, d > 0 { self.duration = d }
                            self.updateNowPlaying()
                        } else if item.status == .failed {
                            self.handleFailure(song, error: item.error)
                        }
                    }
                }
                self.player.replaceCurrentItem(with: item)
                self.itemSongId = song.id
                self.applyNormalization(loudness)
                if resumeAt > 1 { await self.player.seek(to: CMTime(seconds: resumeAt, preferredTimescale: 600)) }
                guard !Task.isCancelled else { return }
                // A pause while loading wins over the autoplay this load started with.
                if self.wantsPlayback {
                    self.player.playImmediately(atRate: self.rate)
                    self.isPlaying = true
                } else {
                    self.isLoading = false
                }
                self.updateNowPlaying()
                self.prefetchNext()
            } catch {
                // A superseded load ends in URLError.cancelled, not CancellationError: not a failure.
                guard !Task.isCancelled else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    if self.current?.id == song.id { self.isLoading = false }
                    return
                }
                playbackLog.error("stream failed \(song.id, privacy: .public): \(String(describing: error), privacy: .public)")
                guard self.current?.id == song.id else { return }
                // A lost connection, a tunnel or a car's hand-off can make the resolve fail too:
                // retry the same song at its position before showing an error or skipping it.
                let attempts = self.failureCounts[song.id, default: 0]
                if attempts < 3, !self.isCasting {
                    self.failureCounts[song.id] = attempts + 1
                    self.resolved[song.id] = nil
                    UserDefaults.standard.removeObject(forKey: "visitorDataAt")
                    self.isLoading = true
                    self.isPlaying = false
                    self.errorMessage = nil
                    let resume = self.currentTime
                    self.retryTask?.cancel()
                    self.retryTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(1.0 + Double(attempts)))
                        guard let self, !Task.isCancelled, self.current?.id == song.id else { return }
                        self.load(autoplay: self.wantsPlayback, resumeAt: resume)
                    }
                    self.updateNowPlaying()
                    return
                }
                self.isLoading = false
                self.isPlaying = false
                self.errorMessage = error.localizedDescription
                if song.id == self.chosenId {
                    AppState.current?.showToast("Couldn't play \(song.title): \(error.localizedDescription)")
                    return
                }
                // Skip what cannot play further down the queue, as the Android player does.
                if self.index + 1 < self.queue.count {
                    try? await Task.sleep(for: .seconds(1.5))
                    if !Task.isCancelled, self.current?.id == song.id { self.next() }
                }
            }
        }
    }

    private func handleFailure(_ song: Song, error: Error?) {
        playbackLog.error("item failed \(song.id, privacy: .public): \(String(describing: error), privacy: .public)")
        LosslessStreamSource.shared.playbackFailed(song.id)
        guard current?.id == song.id else { return }
        let attempts = failureCounts[song.id, default: 0]
        // A refused URL is usually an expired link or visitor token. Cars lose and regain the
        // Bluetooth link constantly, so try a few times with fresh links before giving up.
        if attempts < 3, !isCasting {
            failureCounts[song.id] = attempts + 1
            resolved[song.id] = nil
            UserDefaults.standard.removeObject(forKey: "visitorDataAt")
            statusObservation = nil
            player.replaceCurrentItem(with: nil)
            itemSongId = nil
            isLoading = true
            isPlaying = false
            errorMessage = nil
            let resume = currentTime
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.0 + Double(attempts)))
                guard let self, !Task.isCancelled, self.current?.id == song.id else { return }
                self.load(autoplay: self.wantsPlayback, resumeAt: resume)
                self.retryTask = nil
            }
            updateNowPlaying()
            return
        }
        // Nothing more will come from this item: remove it, so Play starts a fresh load.
        statusObservation = nil
        player.replaceCurrentItem(with: nil)
        itemSongId = nil
        isLoading = false
        isPlaying = false
        errorMessage = error?.localizedDescription ?? String(localized: "Playback failed")
        updateNowPlaying()
    }

    private func streamURL(for song: Song, cacheWait: Double = 8) async throws -> (URL, Double?) {
        if song.isLocal {
            guard let file = LocalMusicLibrary.fileURL(for: song.id) else { throw CocoaError(.fileNoSuchFile) }
            return (file, nil)
        }
        if let local = DownloadManager.shared.localURL(for: song.id) { return (local, nil) }
        if !isCasting, let lossless = await LosslessStreamSource.shared.url(for: song) { return (lossless, nil) }
        // A song played before: its copy survives a dead connection.
        if let cached = PlaybackCache.shared.localURL(for: song.id) { return (cached, nil) }
        if let cached = resolved[song.id], cached.expires > .now { return (cached.url, cached.loudness) }
        let info: StreamInfo
        do {
            info = try await InnerTube.shared.player(videoId: song.id)
        } catch InnerTubeError.unplayable(let reason) {
            // A label can block one upload on some networks while another upload of the same
            // song plays: YouTube Music falls back to the song's other versions the same way.
            guard let alternate = await Self.alternateStream(for: song) else { throw InnerTubeError.unplayable(reason) }
            info = alternate
        }
        let low = UserDefaults.standard.string(forKey: "musicQuality") == "low"
        guard let url = (low ? info.lowAudioURL : info.audioURL) ?? info.audioURL ?? info.hlsURL else { throw InnerTubeError.noStream }
        // Expired URLs are never used again: drop them, so a long radio session doesn't keep them all.
        if resolved.count > 50 { resolved = resolved.filter { $0.value.expires > .now } }
        resolved[song.id] = (url, info.loudnessDb, Date().addingTimeInterval(5 * 3600))
        // Keep the audio locally so a dropped connection (a car's Bluetooth link, a tunnel) does
        // not end the song. Wait briefly for the first play, then fall back to streaming while
        // the copy finishes in the background.
        if let local = await PlaybackCache.shared.prepare(url: url, song: song, wait: cacheWait) {
            return (local, info.loudnessDb)
        }
        // Only when it differs: writing `queue` re-saves the session and redraws Up Next.
        if let i = queue.firstIndex(where: { $0.id == song.id }), info.duration > 0, queue[i].duration != Int(info.duration) {
            queue[i].duration = Int(info.duration)
            if current?.id == song.id { duration = info.duration }
        }
        return (url, info.loudnessDb)
    }

    /// Another upload of the same song (its music video, a lyric video, a re-release) when the
    /// one picked is unavailable here. Matches on title and artist so a different song never plays.
    private static func alternateStream(for song: Song) async -> StreamInfo? {
        let query = "\(song.title) \(song.artist)"
        let songs = (try? await MusicAPI.search(query, filter: .songs).0) ?? []
        let videos = (try? await MusicAPI.search(query, filter: .videos).0) ?? []
        let wanted = normalized(song.title)
        let candidates = (songs + videos).compactMap(\.song).filter { candidate in
            candidate.id != song.id && !wanted.isEmpty
                && (normalized(candidate.title).contains(wanted) || wanted.contains(normalized(candidate.title)))
                && (song.artist.isEmpty || candidate.artist.localizedCaseInsensitiveContains(song.artist.components(separatedBy: ",")[0])
                    || song.artist.localizedCaseInsensitiveContains(candidate.artist))
        }
        for candidate in candidates.prefix(6) {
            if let info = try? await InnerTube.shared.player(videoId: candidate.id, quick: true) {
                playbackLog.info("alternate \(candidate.id, privacy: .public) for \(song.id, privacy: .public)")
                return info
            }
        }
        return nil
    }

    /// Title without diacritics, punctuation and brackets, for matching uploads of one song.
    private static func normalized(_ title: String) -> String {
        let base = title.components(separatedBy: CharacterSet(charactersIn: "([")).first ?? title
        return base.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .unicodeScalars.filter { CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0) }
            .map(String.init).joined()
    }

    private func prefetchNext() {
        guard UserDefaults.standard.object(forKey: "preload") as? Bool ?? true else { return }
        let upcoming = upNext.prefix(2)
        Task {
            for song in upcoming where resolved[song.id] == nil
                && DownloadManager.shared.localURL(for: song.id) == nil
                && PlaybackCache.shared.localURL(for: song.id) == nil {
                // Resolve now and cache ahead without delaying the current song.
                _ = try? await streamURL(for: song, cacheWait: 0)
            }
        }
    }

    private func installTimeObserver(on player: AVPlayer) {
        player.automaticallyWaitsToMinimizeStalling = true
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            // While casting, the position comes from the receiver (`castTick`).
            MainActor.assumeIsolated { if self?.isCasting == false { self?.tick(time.seconds) } }
        }
    }

    private func removeTimeObserver(from player: AVPlayer) {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
    }

    private func normalizedVolume(_ loudness: Double?) -> Float {
        guard UserDefaults.standard.bool(forKey: "normalize"), let loudness, loudness > 0 else { return 1 }
        return Float(min(1, pow(10, -loudness / 20)))
    }

    private func applyNormalization(_ loudness: Double?) {
        guard UserDefaults.standard.bool(forKey: "normalize"), let loudness, loudness > 0 else { player.volume = 1; return }
        // loudnessDb is how far above the reference the track is; attenuate by that much.
        player.volume = Float(min(1, pow(10, -loudness / 20)))
    }

    /// True when it added songs to the queue.
    @discardableResult
    private func extendWithRadio(seed: String?, thenAdvance: Bool = false) async -> Bool {
        guard radioEnabled, let seed, !seed.hasPrefix(LocalMusicLibrary.idPrefix) else { return false }
        let generation = queueGeneration
        guard let songs = try? await MusicAPI.radio(for: seed) else { return false }
        // The listener may have picked something else, or moved on, while the radio loaded.
        guard generation == queueGeneration, current?.id == seed else { return false }
        if thenAdvance, index != queue.count - 1 { return false }
        let existing = Set(queue.map(\.id))
        // What the listener keeps skipping (or said not to play) is left out or moved to the end.
        var fresh = AffinityStore.shared.arrangeForAutoplay(songs.filter { !existing.contains($0.id) })
        // "Skip songs you just heard": radio leaves out what played in the last day. If that leaves
        // nothing, the radio keeps them rather than ending the music.
        if UserDefaults.standard.bool(forKey: RecentlyHeard.settingKey) {
            let heard = RecentlyHeard.ids(in: library.data.plays, now: .now)
            let unheard = fresh.filter { !heard.contains($0.id) }
            if !unheard.isEmpty { fresh = unheard }
        }
        guard !fresh.isEmpty else { return false }
        queue += fresh
        if thenAdvance {
            // A pause or a video that started while the radio loaded wins: load the next song,
            // but silently, without taking the audio session back.
            let play = wantsPlayback && !NowPlayingOwner.isVideo
            commitListening()
            index += 1
            load(autoplay: play)
        }
        saveSession()
        return true
    }

    /// The song that would play next, and its queue index, when an overlap is possible.
    private func crossfadeNext() -> (Song, Int)? {
        guard !queue.isEmpty else { return nil }
        if repeatMode == .one { return nil }
        if index + 1 < queue.count { return (queue[index + 1], index + 1) }
        if repeatMode == .all, let first = queue.first, first.id != current?.id { return (first, 0) }
        return nil
    }

    /// Crossfade/AutoMix: both songs play for a few seconds, one rising as the other falls.
    private func startCrossfade() {
        guard !crossfading, !isCasting, crossfadeSeconds >= 2,
              let outgoingSong = current, let (next, nextIndex) = crossfadeNext() else { return }
        crossfading = true
        crossfadeAttemptedId = outgoingSong.id
        crossfadeRestoreVolume = player.volume
        let outgoing = player
        let fade = crossfadeSeconds
        playbackLog.info("crossfade \(outgoingSong.id, privacy: .public) -> \(next.id, privacy: .public) over \(fade)s")
        crossfadeTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (url, loudness) = try await streamURL(for: next, cacheWait: 0)
                guard !Task.isCancelled, crossfading, current?.id == outgoingSong.id else { cancelCrossfade(); return }
                let item = AVPlayerItem(asset: AVURLAsset(url: url, options: url.isFileURL ? nil : [
                    "AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": InnerTube.userAgent(for: url)],
                ]))
                item.audioTimePitchAlgorithm = .timeDomain
                item.preferredForwardBufferDuration = 30
                let incoming = AVPlayer(playerItem: item)
                incoming.automaticallyWaitsToMinimizeStalling = true
                incoming.volume = 0
                crossfadePlayer = incoming
                incoming.playImmediately(atRate: rate)
                // Wait for the incoming item (usually cached/prefetched) before moving the volume.
                for _ in 0..<25 {
                    if item.status == .readyToPlay { break }
                    if item.status == .failed || !crossfading { cancelCrossfade(); return }
                    try? await Task.sleep(for: .milliseconds(80))
                }
                guard item.status == .readyToPlay, !Task.isCancelled, crossfading else { cancelCrossfade(); return }
                let target = normalizedVolume(loudness)
                let steps = 30
                for step in 1...steps {
                    try? await Task.sleep(for: .seconds(fade / Double(steps)))
                    guard crossfading, !Task.isCancelled else { cancelCrossfade(); return }
                    let progress = Float(step) / Float(steps)
                    outgoing.volume = crossfadeRestoreVolume * (1 - progress)
                    incoming.volume = target * progress
                }
                finishCrossfade(next, index: nextIndex, incoming: incoming, loudness: loudness, outgoing: outgoing)
            } catch {
                cancelCrossfade()
            }
        }
    }

    private func finishCrossfade(_ song: Song, index nextIndex: Int, incoming: AVPlayer,
                                 loudness: Double?, outgoing: AVPlayer) {
        guard crossfading, queue.indices.contains(nextIndex), queue[nextIndex].id == song.id else {
            incoming.pause()
            cancelCrossfade()
            return
        }
        crossfading = false
        crossfadeTask = nil
        crossfadePlayer = nil
        playbackLog.info("crossfade finished \(song.id, privacy: .public) at \(incoming.currentTime().seconds)")
        learnOutcome(ended: true)
        commitListening()
        removeTimeObserver(from: outgoing)
        outgoing.pause()
        outgoing.replaceCurrentItem(with: nil)
        player = incoming
        installTimeObserver(on: incoming)
        index = nextIndex
        itemSongId = song.id
        currentTime = incoming.currentTime().seconds
        duration = Double(song.duration ?? 0)
        isLoading = false
        isPlaying = true
        wantsPlayback = true
        errorMessage = nil
        listenedSeconds = 0
        learnedId = nil
        lastTick = currentTime
        player.volume = normalizedVolume(loudness)
        observeItemStatus(incoming.currentItem, song: song)
        saveSession()
        updateNowPlaying()
        prefetchNext()
    }

    private func observeItemStatus(_ item: AVPlayerItem?, song: Song) {
        statusObservation = item?.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.current?.id == song.id, self.player.currentItem === item else { return }
                if item.status == .readyToPlay {
                    self.isLoading = false
                    let d = item.duration.seconds
                    if (self.current?.duration ?? 0) == 0, d.isFinite, d > 0 { self.duration = d }
                    self.updateNowPlaying()
                } else if item.status == .failed {
                    self.handleFailure(song, error: item.error)
                }
            }
        }
    }

    /// Stop the overlap and put the current song's volume back; called by every transport action.
    private func cancelCrossfade() {
        guard crossfading || crossfadePlayer != nil else { return }
        crossfading = false
        crossfadeTask?.cancel()
        crossfadeTask = nil
        crossfadePlayer?.pause()
        crossfadePlayer?.replaceCurrentItem(with: nil)
        crossfadePlayer = nil
        player.volume = crossfadeRestoreVolume
    }

    private func trackEnded() {
        guard !crossfading else { return }
        playbackLog.info("ended \(self.current?.id ?? "-", privacy: .public) at \(self.currentTime) of \(self.duration)")
        learnOutcome(ended: true)
        commitListening()
        if sleepAtEndOfTrack { sleepAtEndOfTrack = false; pause(); seek(to: 0); return }
        if repeatMode == .one {
            seek(to: 0)
            if isCastingMusic { CastManager.shared.play() } else { player.playImmediately(atRate: rate) }
            return
        }
        if index + 1 >= queue.count, repeatMode != .all {
            // The end of the queue: stop here (a file running past its stated length would otherwise
            // keep playing and end the track again on every tick), and go on only if the radio adds more.
            if !isCasting { player.pause() }
            let endedId = current?.id
            Task {
                guard !(await extendWithRadio(seed: endedId, thenAdvance: true)), current?.id == endedId, !isLoading else { return }
                isPlaying = false
                wantsPlayback = false
                updateNowPlaying()
            }
            return
        }
        next()
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite else { return }
        if isPlaying, seconds > lastTick, seconds - lastTick < 2 { listenedSeconds += seconds - lastTick; updatePlayRecord() }
        lastTick = seconds
        currentTime = seconds
        if isCasting {
            if let known = current?.duration, known > 0, duration != Double(known) { duration = Double(known) }
        } else if (current?.duration ?? 0) == 0, let d = player.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - duration) > 0.5 { duration = d }
        else if let known = current?.duration, known > 0, duration != Double(known) { duration = Double(known) }
        // Start the overlap just before the end; if no next song or no crossfade, trackEnded handles it.
        if !isCasting, !player.isExternalPlaybackActive, isPlaying, !isLoading, !crossfading,
           !sleepAtEndOfTrack, crossfadeSeconds >= 2, crossfadeAttemptedId != current?.id,
           duration > crossfadeSeconds + 2, seconds >= duration - crossfadeSeconds {
            startCrossfade()
        }
        // Should the file run past YouTube's stated length, end the track there.
        if !isCasting, duration > 0, isPlaying, !isLoading, !crossfading, seconds >= duration + 1 { trackEnded() }
        if !isCasting && isPlaying && player.timeControlStatus == .paused && player.currentItem?.status == .readyToPlay && player.rate == 0 && !isLoading {
            // Paused by the system (route change, another app).
            isPlaying = false
            updateNowPlaying()
        }
        // Once every 10 seconds, not on each of the four ticks within that second.
        let bucket = Int(seconds) / 10
        if bucket != savedPositionBucket {
            savedPositionBucket = bucket
            UserDefaults.standard.set(seconds, forKey: "sessionPosition")
        }
    }

    /// A play is recorded once 10 seconds have been heard, then its listened time is kept
    /// current, so plays survive the app being closed mid-song. Each update rewrites the whole
    /// library file and redraws every view of the library, so it happens every 30 seconds (and when
    /// the app goes to the background), not every few.
    private func updatePlayRecord() {
        guard !IncognitoMode.isOn else { return } // Incognito: nothing is recorded.
        guard let song = current, listenedSeconds >= 10 else { return }
        if let i = playRecordIndex, library.data.plays.indices.contains(i), library.data.plays[i].song.id == song.id {
            guard listenedSeconds - lastRecordedSeconds >= 30 else { return }
            library.data.plays[i].seconds = listenedSeconds
        } else {
            library.recordPlay(song, seconds: listenedSeconds)
            playRecordIndex = library.data.plays.count - 1
        }
        lastRecordedSeconds = listenedSeconds
    }

    private func flushPlayRecord() {
        guard let song = current, let i = playRecordIndex, listenedSeconds > lastRecordedSeconds,
              library.data.plays.indices.contains(i), library.data.plays[i].song.id == song.id else { return }
        library.data.plays[i].seconds = listenedSeconds
        lastRecordedSeconds = listenedSeconds
    }

    /// Learns from how the current song is left: a skip (Next early on) or a full listen. Only a song
    /// that actually played counts, not one that failed or was skipped past while still loading.
    private func learnOutcome(ended: Bool) {
        guard let song = current, learnedId != song.id, errorMessage == nil,
              listenedSeconds > 0 || !isLoading else { return }
        learnedId = song.id
        let length = duration > 0 ? duration : Double(song.duration ?? 0)
        let outcome = SkipRule.outcome(listened: listenedSeconds, duration: length, ended: ended)
        playbackLog.info("learned \(outcome.rawValue, privacy: .public) \(song.id, privacy: .public) after \(self.listenedSeconds)s")
        AffinityStore.shared.record(outcome, for: song)
    }

    /// "Don't play this again": remembered for radio and mixes, taken out of Up next, and skipped
    /// now if it is the song playing.
    func neverPlayAgain(_ song: Song) {
        AffinityStore.shared.block(song)
        let upcoming = queue.indices.filter { $0 > index && queue[$0].id == song.id }
        if !upcoming.isEmpty { removeFromUpNext(at: IndexSet(upcoming.map { $0 - index - 1 })) }
        if current?.id == song.id {
            learnedId = song.id // Not a skip to learn from: it's already blocked.
            if index + 1 < queue.count || repeatMode == .all { next() } else { Task { await extendWithRadio(seed: song.id, thenAdvance: true) } }
        }
    }

    private func commitListening() {
        if let i = playRecordIndex, library.data.plays.indices.contains(i), library.data.plays[i].song.id == current?.id {
            library.data.plays[i].seconds = listenedSeconds
        }
        playRecordIndex = nil
        lastRecordedSeconds = 0
        listenedSeconds = 0
    }

    // MARK: Session restoration

    private func saveSession() {
        WidgetSync.update(self)
        // Keep at most 300 songs, around the current one so it is always among them.
        let start = queue.count > 300 ? min(max(0, index - 50), queue.count - 300) : 0
        // Play, pause and skipping within the saved window leave the saved songs as they are: encode
        // them again only when they change.
        if queueChanged || start != savedQueueStart {
            if let data = try? JSONEncoder().encode(Array(queue[start...].prefix(300))) { UserDefaults.standard.set(data, forKey: "sessionQueue") }
            queueChanged = false
            savedQueueStart = start
        }
        UserDefaults.standard.set(index - start, forKey: "sessionIndex")
        UserDefaults.standard.set(currentTime, forKey: "sessionPosition")
    }

    private func restoreSession() {
        guard let data = UserDefaults.standard.data(forKey: "sessionQueue"),
              let saved = try? JSONDecoder().decode([Song].self, from: data), !saved.isEmpty else { return }
        queue = saved
        index = min(max(UserDefaults.standard.integer(forKey: "sessionIndex"), 0), saved.count - 1)
        currentTime = UserDefaults.standard.double(forKey: "sessionPosition")
        duration = Double(current?.duration ?? 0)
        syncCurrentId()
        // What was just read is what is saved.
        queueChanged = false
        savedQueueStart = 0
    }

    private func syncCurrentId() {
        let id = current?.id
        if id != currentId { currentId = id }
    }

    /// Restore the previous session's player item without starting playback.
    func prepareRestoredSession() {
        guard current != nil, player.currentItem == nil else { return }
        // In the car, the queue should carry on without reaching for the phone.
        load(autoplay: resumeOnBluetooth && isBluetoothOrCarRoute, resumeAt: currentTime)
    }

    private var isBluetoothOrCarRoute: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP || $0.portType == .carAudio
        }
    }

    func stop() {
        cancelCrossfade()
        retryTask?.cancel()
        failureCounts.removeAll()
        if isCastingMusic { CastManager.shared.stopMedia() }
        commitListening()
        player.replaceCurrentItem(with: nil)
        itemSongId = nil
        wantsPlayback = false
        queueGeneration += 1
        queue = []; index = 0; isPlaying = false
        saveSession()
        if !NowPlayingOwner.isVideo { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil }
    }

    // MARK: Now playing / remote

    /// The targets are registered once; while a video owns Now Playing they forward to it.
    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { if NowPlayingOwner.isVideo { VideoPlayerModel.shared.play() } else { self?.play() } }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { if NowPlayingOwner.isVideo { VideoPlayerModel.shared.pause() } else { self?.pause() } }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { if NowPlayingOwner.isVideo { VideoPlayerModel.shared.handle(.toggle) } else { self?.togglePlay() } }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { if NowPlayingOwner.isVideo { VideoPlayerModel.shared.handle(.next) } else { self?.next() } }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated { if NowPlayingOwner.isVideo { VideoPlayerModel.shared.handle(.previous) } else { self?.previous() } }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                MainActor.assumeIsolated {
                    if NowPlayingOwner.isVideo { VideoPlayerModel.shared.seek(to: e.positionTime) } else { self?.seek(to: e.positionTime) }
                }
            }
            return .success
        }
        center.changeShuffleModeCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { if (e.shuffleType != .off) != self?.shuffle { self?.toggleShuffle() } }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { self?.repeatMode = e.repeatType == .one ? .one : e.repeatType == .all ? .all : .off; self?.updateNowPlaying() }
            return .success
        }
        center.changePlaybackRateCommand.supportedPlaybackRates = [0.75, 1, 1.25, 1.5, 2]
        center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            MainActor.assumeIsolated { if NowPlayingOwner.isVideo { VideoPlayerModel.shared.setRate(e.playbackRate) } else { self?.rate = e.playbackRate } }
            return .success
        }
        center.likeCommand.localizedTitle = String(localized: "Like")
        center.likeCommand.addTarget { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let song = self.current else { return }
                self.library.toggleLike(song)
                self.updateNowPlaying()
            }
            return .success
        }
    }

    /// MediaPlayer asks for the image on its own queue, so the closure must not be main-actor isolated.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image }
    }

    func updateNowPlaying() {
        // A video owns the system's Now Playing: leave it alone, but keep the widgets current.
        guard !NowPlayingOwner.isVideo else { WidgetSync.update(self); return }
        guard let song = current else { MPNowPlayingInfoCenter.default().nowPlayingInfo = nil; return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if let album = song.album { info[MPMediaItemPropertyAlbumTitle] = album }
        if let cached = artworkCache, cached.0 == song.id { info[MPMediaItemPropertyArtwork] = cached.1 }
        else if let url = song.artwork, artworkLoadingId != song.id {
            artworkLoadingId = song.id
            Task {
                // Shared with the artwork tint, which asks for the same cover at the same moment.
                let image = await ArtworkLoader.shared.fullImage(url)
                if self.artworkLoadingId == song.id { self.artworkLoadingId = nil }
                // The song may have changed while the artwork loaded: never show it on the next one.
                guard let image, self.current?.id == song.id else { return }
                let artwork = Self.artwork(image)
                self.artworkCache = (song.id, artwork)
                WidgetSync.saveArtwork(image, songId: song.id)
                self.updateNowPlaying()
            }
        }
        info[MPNowPlayingInfoPropertyPlaybackQueueIndex] = index
        info[MPNowPlayingInfoPropertyPlaybackQueueCount] = queue.count
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused
        MPRemoteCommandCenter.shared().likeCommand.isActive = library.isLiked(song)
        MPRemoteCommandCenter.shared().changeShuffleModeCommand.currentShuffleType = shuffle ? .items : .off
        MPRemoteCommandCenter.shared().changeRepeatModeCommand.currentRepeatType = repeatMode == .one ? .one : repeatMode == .all ? .all : .off
        WidgetSync.update(self)
    }

    private func haptic() {
        let level = UserDefaults.standard.string(forKey: "haptics") ?? "balanced"
        guard level != "off" else { return }
        let style: UIImpactFeedbackGenerator.FeedbackStyle = level == "subtle" ? .soft : level == "rich" ? .rigid : .light
        UIImpactFeedbackGenerator(style: style).impactOccurred()
    }
}

// MARK: Google Cast

extension MusicPlayer {
    /// A Cast session is up: loads go to the receiver, whatever it plays now.
    var isCasting: Bool { CastManager.shared.isConnected }
    /// The receiver plays this queue: transport goes there.
    var isCastingMusic: Bool { CastManager.shared.isCastingMusic }

    /// A session just started: move the current song there, at its position, playing if it played.
    func castCurrent() {
        guard current != nil else { return }
        let local = player.currentTime().seconds
        let position = itemSongId == current?.id && local.isFinite && local > 0 ? local : currentTime
        let playing = isPlaying || wantsPlayback
        player.pause()
        castQueued = []
        load(autoplay: playing, resumeAt: position)
    }

    /// The session ended: carry on here from where the receiver was.
    func castEnded(at position: Double, wasPlaying: Bool) {
        castSyncTask?.cancel()
        castQueued = []
        guard current != nil else { return }
        currentTime = position
        load(autoplay: wasPlaying, resumeAt: position)
    }

    func castLoadFailed() {
        isLoading = false
        isPlaying = false
        wantsPlayback = false
        updateNowPlaying()
    }

    /// Loads `song` on the receiver, with the songs after it whose streams are already known; the
    /// rest are queued by `syncCastUpcoming` once resolved.
    fileprivate func castLoad(_ song: Song, url: URL, resumeAt: Double) async throws {
        let cast = CastManager.shared
        player.pause()
        // Skipping to a song the receiver already has queued: jump there, it may be preloaded.
        if cast.isCastingMusic, wantsPlayback, resumeAt < 1, castQueued.contains(song.id), cast.jump(to: song.id) {
            castQueued = Array(castQueued.drop { $0 != song.id }.dropFirst())
            isPlaying = true
            updateNowPlaying()
            scheduleCastSync()
            return
        }
        let first = try await castItem(song, url: url)
        var items = [first]
        for next in castUpcomingSongs() {
            guard let known = knownStreamURL(for: next), let item = try? await castItem(next, url: known) else { break }
            items.append(item)
        }
        guard !Task.isCancelled, current?.id == song.id else { return }
        guard cast.isConnected else {
            // The session ended while the item was prepared: carry on here rather than stay loading.
            load(autoplay: wantsPlayback, resumeAt: resumeAt)
            return
        }
        playbackLog.info("cast load \(song.id, privacy: .public) at \(resumeAt) with \(items.count - 1) queued")
        cast.loadMusic(items, position: resumeAt, autoplay: wantsPlayback, repeatOne: repeatMode == .one, rate: rate)
        castQueued = items.dropFirst().map(\.id)
        isPlaying = wantsPlayback
        if !wantsPlayback { isLoading = false }
        updateNowPlaying()
        scheduleCastSync()
    }

    /// The receiver's copy of a song: its stream URL, or for a file on this iPhone (imported or
    /// downloaded) the proxy's URL for it.
    private func castItem(_ song: Song, url known: URL? = nil) async throws -> CastItem {
        var url: URL
        if let known { url = known } else { url = try await streamURL(for: song, cacheWait: 0).0 }
        var type = "audio/mp4"
        var hls = false
        if url.isFileURL {
            let endpoint = try await CastManager.shared.proxyEndpoint()
            type = CastProxyServer.contentType(forExtension: url.pathExtension)
            url = CastProxyServer.shared.fileURL(for: url, host: endpoint.host, port: endpoint.port)
        } else if url.host?.hasPrefix("manifest.") == true {
            // No progressive audio, only HLS (rare): through the proxy for CORS.
            let endpoint = try await CastManager.shared.proxyEndpoint()
            type = "application/x-mpegurl"
            hls = true
            url = CastProxyServer.shared.playlistURL(for: url, host: endpoint.host, port: endpoint.port)
        } else {
            // googlevideo URLs are bound to the address that resolved them: a TV reaching YouTube by
            // another route (IPv6, a different gateway) gets "error" from the receiver. Tested on a Mi TV:
            // the direct URL failed, the same stream relayed through the iPhone played at once.
            let endpoint = try await CastManager.shared.proxyEndpoint()
            url = CastProxyServer.shared.proxyURL(url, resource: .segment, host: endpoint.host, port: endpoint.port)
        }
        var item = CastItem(id: song.id, url: url, contentType: type, title: song.title, subtitle: song.artist,
                            album: song.album, artwork: song.largeArtwork ?? song.artwork, duration: Double(song.duration ?? 0))
        if hls {
            item.hlsSegmentFormat = .AAC
            item.hlsVideoSegmentFormat = .MPEG2_TS
        }
        return item
    }

    /// A stream URL that needs no request: a file, or one resolved recently.
    private func knownStreamURL(for song: Song) -> URL? {
        if song.isLocal { return LocalMusicLibrary.fileURL(for: song.id) }
        if let local = DownloadManager.shared.localURL(for: song.id) { return local }
        if let cached = resolved[song.id], cached.expires > .now { return cached.url }
        return nil
    }

    /// What the receiver should have queued after the current song: up to three, wrapping with repeat
    /// all, none with repeat one (the receiver repeats the song) or when sleeping at the end of it.
    private func castUpcomingSongs() -> [Song] {
        guard repeatMode != .one, !sleepAtEndOfTrack, queue.indices.contains(index) else { return [] }
        var result: [Song] = []
        var i = index + 1
        while result.count < 3 {
            if i >= queue.count {
                guard repeatMode == .all else { break }
                i = 0
            }
            if i == index { break }
            result.append(queue[i])
            i += 1
        }
        return result
    }

    /// Brings the receiver's queue after the current song in line with Up Next, a moment after the
    /// queue (or repeat, or the sleep timer) changes.
    fileprivate func scheduleCastSync() {
        guard isCastingMusic else { return }
        castSyncTask?.cancel()
        castSyncTask = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            await syncCastUpcoming()
        }
    }

    private func syncCastUpcoming() async {
        let cast = CastManager.shared
        guard cast.isCastingMusic, let songId = current?.id, cast.lastStatus?.contentID == songId else { return }
        let wanted = castUpcomingSongs()
        guard wanted.map(\.id) != castQueued else { return }
        var items: [CastItem] = []
        for song in wanted {
            guard let item = try? await castItem(song) else { break }
            items.append(item)
        }
        guard !Task.isCancelled, cast.isCastingMusic, current?.id == songId, cast.lastStatus?.contentID == songId,
              items.map(\.id) != castQueued else { return }
        cast.replaceUpcoming(items)
        castQueued = items.map(\.id)
    }

    /// The receiver's status changed: follow it.
    func castStatusChanged(_ status: CastStatus) {
        guard isCastingMusic else { return }
        if let id = status.contentID, id != current?.id {
            // The receiver went on to a song queued after this one (by itself, or from another sender).
            // Anything else (or anything while the app loads a song itself) is a stale status from
            // before the app's own change.
            guard !isLoading, castQueued.contains(id) else { return }
            let later = queue.indices.first { $0 > index && queue[$0].id == id }
            guard let target = later ?? queue.firstIndex(where: { $0.id == id }) else { return }
            playbackLog.info("cast advanced to \(id, privacy: .public)")
            commitListening()
            castQueued = Array(castQueued.drop { $0 != id }.dropFirst())
            index = target
            duration = Double(current?.duration ?? 0)
            currentTime = status.position
            lastTick = status.position
            errorMessage = nil
            saveSession()
        }
        switch status.state {
        case .playing:
            isPlaying = true
            isLoading = false
        case .paused:
            isPlaying = false
            isLoading = false
            wantsPlayback = false
        case .buffering:
            break
        case .idle:
            switch status.idleReason {
            case .finished:
                // With more queued there, the receiver goes on by itself and says so next.
                guard status.contentID == nil || status.contentID == current?.id, isPlaying || !isLoading,
                      status.upcoming.isEmpty || castQueued.isEmpty else { break }
                isLoading = false
                isPlaying = false
                trackEnded()
                return
            case .error, .cancelled:
                // Failed (the toast says so), or stopped on the TV or by another sender.
                isLoading = false
                isPlaying = false
                wantsPlayback = false
            default:
                break
            }
        }
        if status.state != .idle, status.position.isFinite {
            currentTime = status.position
            lastTick = status.position
        }
        if (current?.duration ?? 0) == 0, status.duration > 0 { duration = status.duration }
        updateNowPlaying()
    }

    /// The position between status updates, twice a second.
    func castTick(_ position: Double) {
        guard isCastingMusic, CastManager.shared.lastStatus?.contentID == current?.id, !isLoading else { return }
        if isPlaying { tick(position) } else { currentTime = position; lastTick = position }
    }
}

/// The clock-time sleep timer's arithmetic, apart from the player so it can be tested.
nonisolated enum SleepTimerMath {
    /// The next moment the clock shows `hour:minute` after `now`: today if that is still ahead,
    /// otherwise tomorrow. Built from calendar components, so a daylight-saving change in between
    /// still lands on the wall-clock time.
    static func nextEnd(hour: Int, minute: Int, after now: Date, calendar: Calendar = .current) -> Date {
        let match = DateComponents(hour: hour, minute: minute, second: 0)
        return calendar.nextDate(after: now, matching: match, matchingPolicy: .nextTime, direction: .forward)
            ?? now.addingTimeInterval(24 * 3600)
    }
}

/// Songs played in the last day, for radio to leave out when "Skip songs you just heard" is on.
nonisolated enum RecentlyHeard {
    static let settingKey = "queueSkipRecent"
    static let window: TimeInterval = 24 * 3600

    static func ids(in plays: [PlayRecord], now: Date) -> Set<String> {
        let since = now.addingTimeInterval(-window)
        var ids = Set<String>()
        for play in plays.reversed() {
            guard play.date >= since else { break }
            ids.insert(play.song.id)
        }
        return ids
    }
}
