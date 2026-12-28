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
    /// Whether some UI shows the position (the app is in the foreground): see `PlayerTickPolicy`.
    @ObservationIgnored private var uiShowsTime = true
    /// The exact-moment observer used while the position is read only once a second, and its times.
    @ObservationIgnored private var boundaryObserver: Any?
    @ObservationIgnored private var boundaryTimes: [Double] = []
    @ObservationIgnored private var endObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var resolved: [String: (url: URL, loudness: Double?, expires: Date, scope: InnerTube.StreamScope)] = [:]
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
    /// Songs whose playback-cache copy failed to play: it was removed, and they stream from now on
    /// rather than being cached again into the same failure (as `VideoPlayerModel` does).
    @ObservationIgnored private var failedCacheIds: Set<String> = []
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

    var currentAssetURL: URL? {
        guard let itemSongId, itemSongId == current?.id else { return nil }
        return (player.currentItem?.asset as? AVURLAsset)?.url
    }
    @ObservationIgnored private var wasPlayingBeforeInterruption = false
    @ObservationIgnored private var artworkLoadingId: String?
    /// Whether `queue` changed since the session last saved it, and which window of it was saved.
    @ObservationIgnored private var queueChanged = true
    @ObservationIgnored private var savedQueueStart = -1
    @ObservationIgnored private var savedPositionBucket = -1
    /// The songs this app queued on the Cast receiver after the current one, in order.
    @ObservationIgnored private var castQueued: [String] = []
    @ObservationIgnored private var castSyncTask: Task<Void, Never>?
    /// The lengths known for the song playing; `duration` and the end of the song follow them.
    @ObservationIgnored private var timing = TrackTiming()
    @ObservationIgnored private var timingTask: Task<Void, Never>?
    /// `lengthSeconds` of each stream resolved, by song.
    @ObservationIgnored private var streamLengths: [String: Double] = [:]
    /// Tells Now Playing when the player stalls or resumes, so the car's elapsed time stays true.
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?

    var library: LibraryStore { .shared }

    /// Seconds of overlap between songs; 0 turns crossfade/AutoMix off.
    var crossfadeSeconds: Double {
        UserDefaults.standard.object(forKey: "crossfadeSeconds") as? Double ?? 4
    }

    init() {
        // A blocking call to the audio server (40–130 ms of the first frame in the simulator): made off the main
        // thread, as nothing plays before the listener asks. A video opened by a link in the meantime
        // has set its own mode, which this must not replace.
        Task.detached(priority: .userInitiated) {
            let session = AVAudioSession.sharedInstance()
            guard session.mode != .moviePlayback else { return }
            try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        }
        installTimeObserver(on: player)
        EqualizerStore.shared.activationChanged = { [weak self] active in self?.equalizerActivationChanged(active) }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            // Compare identities, so the non-Sendable notification never crosses into the main actor.
            let ended = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let ended, let current = self.player.currentItem, ended == ObjectIdentifier(current) else { return }
                self.itemReachedEnd(at: current.currentTime().seconds)
            }
        }
        NotificationCenter.default.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let failed = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                // A stream that broke off mid-song (a tunnel, a car's hand-off): retry it at its position.
                guard let self, let failed, let current = self.player.currentItem, failed == ObjectIdentifier(current),
                      let song = self.current, self.itemSongId == song.id, !self.isCasting else { return }
                self.handleFailure(song, error: current.error)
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
                    let shouldResume = Self.resumesOnNewRoute(
                        wantsPlayback: self.wantsPlayback, resumeOnBluetooth: self.resumeOnBluetooth,
                        hasSong: self.current != nil, position: self.currentTime,
                        isBluetoothOrCar: self.isBluetoothOrCarRoute, videoOwnsPlayback: NowPlayingOwner.isVideo)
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
            MainActor.assumeIsolated { self?.mediaServicesWereReset() }
        }
        // Going to the background, keep the play record's listened time current, which is otherwise
        // written every 30 seconds.
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushPlayRecord()
                // Locked or in the background, nothing shows the position: read it once a second.
                self?.setUIShowsTime(false)
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.setUIShowsTime(true) }
        }
        // Launched in the background (CarPlay, a background task, a download's events): no UI yet.
        Task { [weak self] in
            if UIApplication.shared.applicationState == .background { self?.setUIShowsTime(false) }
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
        failedCacheIds.removeAll()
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

    /// Adds the song playing's radio to Up next without interrupting it (CarPlay's Up Next screen,
    /// when nothing follows). Asked for by the listener, so it works with autoplay radio off too.
    /// False for a song on this iPhone, with nothing playing, or when the radio can't be reached.
    @discardableResult
    func continueWithRadio() async -> Bool {
        guard let song = current, !song.isLocal else { return false }
        return await extendWithRadio(seed: song.id, force: true)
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
        // `seen` grows with each accepted song, so a repeated id inside `songs` is added once.
        var seen = Set(queue.map(\.id))
        queue += songs.filter { seen.insert($0.id).inserted }
        saveSession()
    }

    func move(from source: IndexSet, to destination: Int) {
        // Offsets are relative to `upNext`.
        guard current != nil, let next = Self.moving(upNext, from: source, to: destination) else { return }
        queue = Array(queue[...index]) + next
        saveSession()
    }

    /// `upNext` with the rows at `source` moved to `destination`, or nil when an offset isn't in it
    /// (a command from another device, a row drawn before the song changed): `move(fromOffsets:)`
    /// traps on a destination past the end.
    nonisolated static func moving(_ upNext: [Song], from source: IndexSet, to destination: Int) -> [Song]? {
        guard !source.isEmpty, source.allSatisfy({ upNext.indices.contains($0) }),
              (0...upNext.count).contains(destination) else { return nil }
        var next = upNext
        next.move(fromOffsets: source, toOffset: destination)
        return next
    }

    func removeFromUpNext(at offsets: IndexSet) {
        guard current != nil else { return }
        var next = upNext
        // Same guard as `move`: the rows may have shifted (the song advanced, radio added songs,
        // another device edited the queue) since the list drew them, and `remove(atOffsets:)`
        // traps on an offset past the end.
        guard !offsets.isEmpty, offsets.allSatisfy({ next.indices.contains($0) }) else { return }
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
        // A deliberate Play after the automatic recovery gave up gets a fresh set of attempts. One
        // during a retry's wait loads now: the retry is cancelled here, and `isLoading` (still up
        // from the failure) no longer means a load is running; waiting for it left the spinner up.
        var cancelledRetry = false
        if player.currentItem == nil {
            failureCounts[song.id] = 0
            cancelledRetry = retryTask.map { !$0.isCancelled } ?? false
            retryTask?.cancel()
            retryTask = nil
        }
        let loadRunning = isLoading && !cancelledRetry
        wantsPlayback = true
        claimAudio()
        if isCasting {
            // On the receiver already: resume it; otherwise (a video was cast since, or it finished) load it there.
            let cast = CastManager.shared
            if cast.isCastingMusic, cast.lastStatus?.contentID == song.id, cast.lastStatus?.state != .idle {
                cast.play()
                isPlaying = true
                updateNowPlaying()
            } else if loadRunning {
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
            if loadRunning { isPlaying = true; updateNowPlaying() } else { load(autoplay: true, resumeAt: currentTime) }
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

    func skip(by seconds: Double) {
        // Before a song's length is known (right after a switch, or with a failed length read) the
        // upper bound is 0: seeking would jump to the start instead of moving by `seconds`.
        guard duration.isFinite, duration > 0 else { return }
        seek(to: min(max(0, currentTime + seconds), duration))
    }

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
        // A song picked (or a cast started) during an overlap: the overlap would fade this load's
        // song out on the shared player and swap in the old queue's next song when it finished.
        cancelCrossfade()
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
        resetTiming(for: song)
        player.pause()
        updateNowPlaying()
        loadTask = Task { [self] in
            do {
                let (url, loudness) = try await streamURL(for: song)
                guard !Task.isCancelled, self.current?.id == song.id else { return }
                AppLog.event(.music, "\(song.id): load host=\(AppLog.host(url)) client=\(AppLog.client(of: url)) attempt=\(self.failureCounts[song.id, default: 0])")
                if CastManager.shared.isConnected {
                    try await self.castLoad(song, url: url, resumeAt: resumeAt)
                    return
                }
                self.measureTiming(of: url, for: song)
                let asset = AVURLAsset(url: url, options: url.isFileURL ? nil : ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": InnerTube.userAgent(for: url)]])
                let item = AVPlayerItem(asset: asset)
                item.audioTimePitchAlgorithm = .timeDomain
                item.preferredForwardBufferDuration = 30
                await self.attachEqualizer(to: item, url: url, songId: song.id, rampIn: false)
                guard !Task.isCancelled, self.current?.id == song.id else { return }
                // Observe before the item is in the player, with its current status, so a quick
                // readyToPlay or failure is never missed.
                self.statusObservation = item.observe(\.status, options: [.initial, .new]) { @Sendable [weak self] item, _ in
                    Task { @MainActor in
                        // Only while it's the player's item: a failure also posts `failedToPlayToEndTime`,
                        // and handling it twice spent two of the three retries on one failure.
                        guard let self, self.current?.id == song.id, self.player.currentItem === item else { return }
                        if item.status == .readyToPlay {
                            self.isLoading = false
                            // Kept apart from the exact length: AVPlayer misreads fragmented m4a (see TrackTiming).
                            self.timing.asset = TrackTiming.valid(item.duration.seconds)
                            self.applyTiming()
                            self.updateNowPlaying()
                        } else if item.status == .failed {
                            self.handleFailure(song, error: item.error)
                        }
                    }
                }
                self.player.replaceCurrentItem(with: item)
                self.refreshEqualizerNote()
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
                AppLog.error(.music, "\(song.id): resolve failed attempt=\(self.failureCounts[song.id, default: 0])", error)
                guard self.current?.id == song.id else { return }
                // A lost connection, a tunnel or a car's hand-off can make the resolve fail too:
                // retry the same song at its position before showing an error or skipping it.
                let attempts = self.failureCounts[song.id, default: 0]
                if !(error is PlaybackVerification), !(error is RemovedVideo), attempts < 3, !self.isCasting {
                    self.failureCounts[song.id] = attempts + 1
                    self.resolved[song.id] = nil
                    InnerTube.shared.invalidateVisitor()
                    self.isLoading = true
                    self.isPlaying = false
                    self.errorMessage = nil
                    let resume = self.currentTime
                    self.retryTask?.cancel()
                    self.retryTask = Task { [weak self] in
                        try? await Task.sleep(for: .seconds(1.0 + Double(attempts)))
                        // Not cancelled, so still `retryTask`: no longer waiting (see `play()`).
                        guard let self, !Task.isCancelled else { return }
                        self.retryTask = nil
                        guard self.current?.id == song.id else { return }
                        self.load(autoplay: self.wantsPlayback, resumeAt: resume)
                    }
                    self.updateNowPlaying()
                    return
                }
                self.isLoading = false
                self.isPlaying = false
                self.errorMessage = error.localizedDescription
                if error is PlaybackVerification || song.id == self.chosenId {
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
        AppLog.error(.music, "\(song.id): item failed attempt=\(failureCounts[song.id, default: 0])", error)
        LosslessStreamSource.shared.playbackFailed(song.id)
        guard current?.id == song.id else { return }
        // The playback cache's copy is what failed (or ended early): a damaged file fails the same way
        // every time, and every retry and every later play picked it before the stream. Remove it and
        // stream instead.
        if Self.failedFromCache(playing: (player.currentItem?.asset as? AVURLAsset)?.url,
                                cached: PlaybackCache.shared.localURL(for: song.id), error: error) {
            playbackLog.error("cached copy of \(song.id, privacy: .public) failed: removed, streaming instead")
            failedCacheIds.insert(song.id)
            PlaybackCache.shared.remove(song.id)
        }
        let attempts = failureCounts[song.id, default: 0]
        // A refused URL is usually an expired link or visitor token. Cars lose and regain the
        // Bluetooth link constantly, so try a few times with fresh links before giving up. While
        // YouTube's bot check is holding the address, silent retries would only repeat the refusal.
        if attempts < 3, !isCasting, !BotCheckVerdict.isActive() {
            failureCounts[song.id] = attempts + 1
            resolved[song.id] = nil
            InnerTube.shared.invalidateVisitor()
            statusObservation = nil
            player.replaceCurrentItem(with: nil)
            refreshEqualizerNote()
            itemSongId = nil
            isLoading = true
            isPlaying = false
            errorMessage = nil
            let resume = currentTime
            retryTask?.cancel()
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.0 + Double(attempts)))
                // Not cancelled, so still `retryTask`: no longer waiting (see `play()`).
                guard let self, !Task.isCancelled else { return }
                self.retryTask = nil
                guard self.current?.id == song.id else { return }
                self.load(autoplay: self.wantsPlayback, resumeAt: resume)
            }
            updateNowPlaying()
            return
        }
        // Nothing more will come from this item: remove it, so Play starts a fresh load.
        statusObservation = nil
        player.replaceCurrentItem(with: nil)
        refreshEqualizerNote()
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
        // A song played before: its copy survives a dead connection. Its loudness goes with it, or
        // volume normalisation skipped every cached song, and so nearly every song after the first
        // (the next ones are cached ahead).
        let useCache = !failedCacheIds.contains(song.id)
        if useCache, let cached = PlaybackCache.shared.localURL(for: song.id) {
            return (cached, PlaybackCache.shared.loudness(for: song.id) ?? resolved[song.id]?.loudness)
        }
        let scope = InnerTube.shared.streamScope
        if !IncognitoMode.isOn, let cached = resolved[song.id], cached.scope == scope, cached.expires > .now { return (cached.url, cached.loudness) }
        let info: StreamInfo
        do {
            info = try await InnerTube.shared.playbackStream(videoId: song.id, purpose: .audio, fresh: failureCounts[song.id, default: 0] > 0)
        } catch InnerTubeError.unplayable(let reason) {
            // A label can block one upload on some networks while another upload of the same
            // song plays: YouTube Music falls back to the song's other versions the same way.
            guard let alternate = await Self.alternateStream(for: song) else { throw InnerTubeError.unplayable(reason) }
            info = alternate
        }
        let low = UserDefaults.standard.string(forKey: "musicQuality") == "low"
        let preferSegments = !isCasting && failureCounts[song.id, default: 0] == 0
        guard let url = await HLSVariantCheck.audioPlaybackURL(info, low: low, preferSegments: preferSegments) else { throw InnerTubeError.noStream }
        try Task.checkCancellation()
        // Expired URLs are never used again: drop them, so a long radio session doesn't keep them all.
        let now = Date.now
        let expiry = PlaybackExpiry.deadline(url, now: now, lifetime: 4 * 3600)
        if expiry > now, scope == InnerTube.shared.streamScope, !IncognitoMode.isOn {
            resolved[song.id] = (url, info.loudnessDb, expiry, scope)
            if resolved.count > 50 {
                resolved = resolved.filter { $0.value.expires > now && $0.value.scope == scope }
                if resolved.count > 50, let oldest = resolved.min(by: { $0.value.expires < $1.value.expires }) {
                    resolved[oldest.key] = nil
                }
            }
        }
        // The length of the upload that plays (another one's, when an alternate stands in), kept
        // whether the audio then plays from the cache or the stream.
        if info.duration > 0 {
            if streamLengths.count > 200 { streamLengths.removeAll() }
            streamLengths[song.id] = info.duration
            if current?.id == song.id { timing.stream = info.duration; applyTiming() }
        }
        // Keep the audio locally so a dropped connection (a car's Bluetooth link, a tunnel) does
        // not end the song. Wait briefly for the first play, then fall back to streaming while
        // the copy finishes in the background.
        if useCache, let local = await PlaybackCache.shared.prepare(url: url, song: song, loudness: info.loudnessDb, wait: cacheWait) {
            return (local, info.loudnessDb)
        }
        // Only when it differs: writing `queue` re-saves the session and redraws Up Next. The length
        // comes off the network: `Int(_:)` traps on an infinite or out-of-range value.
        if let i = queue.firstIndex(where: { $0.id == song.id }), info.duration > 0,
           let seconds = Int(exactly: info.duration.rounded(.down)), queue[i].duration != seconds {
            queue[i].duration = seconds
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
        guard !IncognitoMode.isOn, UserDefaults.standard.object(forKey: "preload") as? Bool ?? true else { return }
        let upcoming = upNext.prefix(2)
        Task {
            for song in upcoming where (resolved[song.id]?.scope != InnerTube.shared.streamScope || (resolved[song.id]?.expires ?? .distantPast) <= .now)
                && DownloadManager.shared.localURL(for: song.id) == nil
                && PlaybackCache.shared.localURL(for: song.id) == nil {
                // Resolve now and cache ahead without delaying the current song.
                _ = try? await streamURL(for: song, cacheWait: 0)
            }
        }
    }

    private func installTimeObserver(on player: AVPlayer) {
        player.automaticallyWaitsToMinimizeStalling = true
        addPeriodicObserver(on: player)
        // A stall (a weak signal in the car) keeps `isPlaying` but stops the audio: Now Playing
        // must stop counting too, or the car's elapsed time runs ahead of the song.
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { @Sendable [weak self] observed, _ in
            let id = ObjectIdentifier(observed)
            Task { @MainActor in
                guard let self, ObjectIdentifier(self.player) == id, !self.isCasting, self.isPlaying else { return }
                self.updateNowPlaying()
            }
        }
    }

    /// Four reads a second with the UI up, one in the background (`PlayerTickPolicy`).
    private func addPeriodicObserver(on player: AVPlayer) {
        let interval = PlayerTickPolicy.interval(uiVisible: uiShowsTime)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: interval, preferredTimescale: 600), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                // While casting, the position comes from the receiver (`castTick`). The previous song's
                // item, still in the player while the next song loads, reports its time once more when
                // `load` pauses it: taken as the new song's position, a retried load resumed there.
                guard let self, !self.isCasting, self.itemSongId == self.current?.id else { return }
                self.tick(time.seconds)
            }
        }
    }

    private func removeTimeObserver(from player: AVPlayer) {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        removeBoundaryObserver(from: player)
    }

    private func removeBoundaryObserver(from player: AVPlayer) {
        if let boundaryObserver { player.removeTimeObserver(boundaryObserver) }
        boundaryObserver = nil
        boundaryTimes = []
    }

    /// The app went to the background (`false`) or came back: the periodic observer is made again at
    /// the new rate. Now Playing needs nothing: it counts on from elapsed time and rate.
    func setUIShowsTime(_ visible: Bool) {
        guard visible != uiShowsTime else { return }
        uiShowsTime = visible
        guard timeObserver != nil else { return }
        player.removeTimeObserver(timeObserver!)
        timeObserver = nil
        addPeriodicObserver(on: player)
        if visible {
            removeBoundaryObserver(from: player)
            // The bar shows the true position at once, not up to a second old.
            let now = player.currentTime().seconds
            if !isCasting, itemSongId == current?.id, now.isFinite { tick(now) }
        } else {
            updateBoundaryObserver(position: currentTime)
        }
    }

    /// When to start the crossfade, in the song's time (the fade is longer at a faster rate).
    private var crossfadeStartTime: Double? {
        timing.crossfadeStart(fade: crossfadeSeconds * Double(max(rate, 0.25)))
    }

    /// With one read a second, the crossfade's start and the end of a song that plays on in silence
    /// would come up to a second late: a boundary observer reads the position exactly then. Made
    /// again only when those times change (the length becoming known, the rate, the setting).
    private func updateBoundaryObserver(position: Double) {
        let wanted = PlayerTickPolicy.boundaryTimes(
            uiVisible: uiShowsTime || isCasting,
            crossfadeStart: crossfadeSeconds >= 2 && !sleepAtEndOfTrack ? crossfadeStartTime : nil,
            endLimit: timing.endLimit, position: position)
        guard wanted != boundaryTimes else { return }
        removeBoundaryObserver(from: player)
        guard !wanted.isEmpty else { return }
        boundaryTimes = wanted
        let observed = ObjectIdentifier(player)
        boundaryObserver = player.addBoundaryTimeObserver(
            forTimes: wanted.map { NSValue(time: CMTime(seconds: $0, preferredTimescale: 600)) }, queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, ObjectIdentifier(self.player) == observed, !self.isCasting,
                      self.itemSongId == self.current?.id else { return }
                let now = self.player.currentTime().seconds
                playbackLog.info("boundary tick at \(now)")
                self.tick(now)
            }
        }
    }

    /// Whether a failed item was playing the playback cache's copy of its song, which is then damaged.
    /// Not when it streamed or played a download, nor when the media server restarted: that fails
    /// every item, the file is fine.
    nonisolated static func failedFromCache(playing: URL?, cached: URL?, error: (any Error)?) -> Bool {
        guard let playing, let cached, playing.isFileURL else { return false }
        if let error = error as NSError?, error.domain == AVFoundationErrorDomain,
           error.code == AVError.Code.mediaServicesWereReset.rawValue { return false }
        return playing.standardizedFileURL == cached.standardizedFileURL
    }

    /// The media server restarted (`mediaServicesWereReset`). Every AVPlayer made before is dead and
    /// the audio session has lost its setup: Apple's answer is a new player and the session set up
    /// again, not a new item in the old player (which stayed silent). The song is loaded into the new
    /// one where it was, playing only if the listener wanted it to.
    private func mediaServicesWereReset() {
        playbackLog.error("media services were reset: new player")
        let position = currentTime
        cancelCrossfade()
        loadTask?.cancel()
        retryTask?.cancel()
        retryTask = nil
        statusObservation = nil
        removeTimeObserver(from: player)
        player.replaceCurrentItem(with: nil)
        refreshEqualizerNote()
        player = AVPlayer()
        installTimeObserver(on: player)
        itemSongId = nil
        if !NowPlayingOwner.isVideo {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
        }
        // Casting: the receiver plays on; the silent loop that keeps A! running died with the server.
        if isCasting {
            CastBackgroundKeeper.restartAfterReset()
            return
        }
        guard current != nil else {
            isPlaying = false
            isLoading = false
            updateNowPlaying()
            return
        }
        resolved.removeAll()
        load(autoplay: wantsPlayback && !NowPlayingOwner.isVideo, resumeAt: position)
    }

    // MARK: Equalizer

    /// Puts the equalizer's tap on `item` when the equalizer is on. Flat installs nothing. An HLS
    /// stream (lossless streaming, YouTube's HLS fallback) has no audio track a tap can sit on: it
    /// plays as it is, and the Equalizer screen says so. Volume (normalisation, crossfade) stays
    /// the player's, after the tap.
    private func attachEqualizer(to item: AVPlayerItem, url: URL, songId: String, rampIn: Bool) async {
        guard EqualizerStore.shared.isActive else {
            item.audioMix = nil
            equalizerUnsupported.remove(item)
            playbackLog.info("eq: flat, no tap for \(songId, privacy: .public)")
            refreshEqualizerNote()
            return
        }
        let track: AVAssetTrack?
        if url.pathExtension.lowercased() == "m3u8" {
            track = nil
        } else {
            track = try? await item.asset.loadTracks(withMediaType: .audio).first
        }
        // Turned off while the tracks loaded.
        guard EqualizerStore.shared.isActive else { return }
        if let track, let mix = EqualizerTap.audioMix(for: track, rampIn: rampIn) {
            item.audioMix = mix
            equalizerUnsupported.remove(item)
            playbackLog.info("eq: tap installed on \(songId, privacy: .public) preset=\(EqualizerStore.shared.preset.rawValue, privacy: .public) ramp=\(rampIn)")
        } else {
            equalizerUnsupported.add(item)
            playbackLog.info("eq: not applicable to \(songId, privacy: .public) (HLS or no audio track): plays unequalized")
        }
        refreshEqualizerNote()
    }

    /// Items the equalizer could not be put on.
    @ObservationIgnored private let equalizerUnsupported = NSHashTable<AVPlayerItem>.weakObjects()
    @ObservationIgnored private var equalizerOffTask: Task<Void, Never>?

    private func refreshEqualizerNote() {
        let unsupported = EqualizerStore.shared.isActive && player.currentItem.map(equalizerUnsupported.contains) == true
        if EqualizerStore.shared.currentStreamUnsupported != unsupported { EqualizerStore.shared.currentStreamUnsupported = unsupported }
    }

    /// The equalizer was turned on or off while songs may be playing: on adds the tap to what
    /// plays (gliding in from flat); off lets the taps glide to flat, then removes them.
    private func equalizerActivationChanged(_ active: Bool) {
        equalizerOffTask?.cancel()
        equalizerOffTask = nil
        let items = [player.currentItem, crossfadePlayer?.currentItem].compactMap { $0 }
        if active {
            for item in items where item.audioMix == nil {
                guard let url = (item.asset as? AVURLAsset)?.url else { continue }
                Task { await self.attachEqualizer(to: item, url: url, songId: self.itemSongId ?? "?", rampIn: true) }
            }
        } else {
            equalizerOffTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(400))
                guard let self, !Task.isCancelled, !EqualizerStore.shared.isActive else { return }
                for item in [self.player.currentItem, self.crossfadePlayer?.currentItem].compactMap({ $0 }) where item.audioMix != nil {
                    item.audioMix = nil
                }
                playbackLog.info("eq: turned off, taps removed")
                self.refreshEqualizerNote()
            }
        }
        refreshEqualizerNote()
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
    private func extendWithRadio(seed: String?, thenAdvance: Bool = false, force: Bool = false) async -> Bool {
        guard radioEnabled || force, let seed, !seed.hasPrefix(LocalMusicLibrary.idPrefix) else { return false }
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
        guard !crossfading, !isCasting, crossfadeSeconds >= 2, let songEnd = timing.exact,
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
                await attachEqualizer(to: item, url: url, songId: next.id, rampIn: false)
                guard !Task.isCancelled, crossfading, current?.id == outgoingSong.id else { cancelCrossfade(); return }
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
                // The incoming song took a moment to be ready: fade over what is left of the
                // outgoing one (at the playback speed), so it is never cut while still loud.
                let left = (songEnd - outgoing.currentTime().seconds) / Double(max(rate, 0.25))
                let span = left.isFinite ? min(fade, max(0.5, left)) : fade
                let steps = 30
                for step in 1...steps {
                    try? await Task.sleep(for: .seconds(span / Double(steps)))
                    guard crossfading, !Task.isCancelled else { cancelCrossfade(); return }
                    let progress = Float(step) / Float(steps)
                    outgoing.volume = crossfadeRestoreVolume * (1 - progress)
                    incoming.volume = target * progress
                }
                finishCrossfade(next, index: nextIndex, incoming: incoming, url: url, loudness: loudness, outgoing: outgoing)
            } catch {
                cancelCrossfade()
            }
        }
    }

    private func finishCrossfade(_ song: Song, index nextIndex: Int, incoming: AVPlayer, url: URL,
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
        resetTiming(for: song)
        timing.asset = TrackTiming.valid(incoming.currentItem?.duration.seconds)
        measureTiming(of: url, for: song)
        applyTiming()
        isLoading = false
        isPlaying = true
        wantsPlayback = true
        errorMessage = nil
        listenedSeconds = 0
        learnedId = nil
        lastTick = currentTime
        player.volume = normalizedVolume(loudness)
        refreshEqualizerNote()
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
                    self.timing.asset = TrackTiming.valid(item.duration.seconds)
                    self.applyTiming()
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

    // MARK: Song length

    /// A new song: only the lengths known before its audio is opened.
    private func resetTiming(for song: Song) {
        timingTask?.cancel()
        timing = TrackTiming(listed: song.duration.map(Double.init), stream: streamLengths[song.id])
        applyTiming()
    }

    /// Reads the real length from the header of what plays (a file, or the first bytes of the
    /// stream), and whether AVPlayer's own length can be believed for it.
    private func measureTiming(of url: URL, for song: Song) {
        let local = url.isFileURL || url.host == "127.0.0.1" || url.host == "localhost" || url.host == "::1"
        timingTask?.cancel()
        // Lossless HLS from the playlist server: AVPlayer is right.
        let isPlaylist = url.pathExtension.lowercased() == "m3u8"
        timing.assetTrusted = local && isPlaylist
        guard !isPlaylist else { applyTiming(); return }
        let agent = url.isFileURL ? nil : InnerTube.userAgent(for: url)
        timingTask = Task { [weak self] in
            let info = await MP4Duration.measure(url, userAgent: agent)
            guard let self, !Task.isCancelled, self.current?.id == song.id else { return }
            // A file on this iPhone (an imported MP3, a FLAC, an unfragmented m4a) reports its length
            // correctly, a fragmented MP4 (YouTube's cached m4a) doesn't. Only trusted once the header
            // was read: trusting it up front let the doubled length show (and end the song) if the
            // item was ready before the header.
            self.timing.assetTrusted = local && !(info?.fragmented ?? false)
            if let length = info?.duration { self.timing.container = length }
            playbackLog.info("length \(song.id, privacy: .public) listed=\(self.timing.listed ?? -1) stream=\(self.timing.stream ?? -1) container=\(self.timing.container ?? -1) asset=\(self.timing.asset ?? -1)")
            self.applyTiming()
        }
    }

    /// `duration` follows the best length known; Now Playing (the car's progress bar) with it.
    private func applyTiming() {
        // On a Cast receiver the song is the receiver's to end; its length is the list's (or the
        // receiver's, see `castStatusChanged`).
        let best = isCasting ? TrackTiming.valid(timing.listed) ?? 0 : timing.display
        guard abs(best - duration) > 0.05 else { return }
        duration = best
        updateNowPlaying()
    }

    /// AVPlayer says the item ended: the end of the song, unless far too early for its length,
    /// which is a stream that broke off; that is retried at its position like a failure.
    private func itemReachedEnd(at position: Double) {
        if let song = current, itemSongId == song.id, !isCasting, timing.isPrematureEnd(at: position),
           failureCounts[song.id, default: 0] < 3 {
            playbackLog.error("ended early \(song.id, privacy: .public) at \(position) of \(self.timing.display)")
            currentTime = position
            handleFailure(song, error: nil)
            return
        }
        trackEnded()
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
        let maxStep = PlayerTickPolicy.maxListenStep(interval: PlayerTickPolicy.hiddenInterval, rate: rate)
        if isPlaying, seconds > lastTick, seconds - lastTick < maxStep { listenedSeconds += seconds - lastTick; updatePlayRecord() }
        lastTick = seconds
        currentTime = seconds
        if isCasting {
            if let known = current?.duration, known > 0, duration != Double(known) { duration = Double(known) }
        } else if itemSongId == current?.id, let d = TrackTiming.valid(player.currentItem?.duration.seconds), d != timing.asset {
            // An HLS stream's length can arrive after readyToPlay.
            timing.asset = d
            applyTiming()
        }
        // Start the overlap just before the real end (never from a list's length); without a
        // next song or crossfade, the end below handles it.
        if !isCasting, !player.isExternalPlaybackActive, isPlaying, !isLoading, !crossfading,
           !sleepAtEndOfTrack, crossfadeSeconds >= 2, crossfadeAttemptedId != current?.id,
           let start = crossfadeStartTime, seconds >= start {
            startCrossfade()
        }
        // YouTube's m4a plays on in silence past its real end without AVPlayer saying so: end it
        // there, or (length unknown) only after the longest stated length.
        if !isCasting, isPlaying, !isLoading, !crossfading, itemSongId == current?.id,
           let limit = timing.endLimit, seconds >= limit { trackEnded() }
        if !isCasting && isPlaying && player.timeControlStatus == .paused && player.currentItem?.status == .readyToPlay && player.rate == 0 && !isLoading {
            // Paused by the system (route change, another app).
            isPlaying = false
            updateNowPlaying()
        }
        if !uiShowsTime, !isCasting { updateBoundaryObserver(position: seconds) }
        // Once every 10 seconds, not on each of the four ticks within that second.
        let bucket = Int(seconds) / 10
        if bucket != savedPositionBucket {
            savedPositionBucket = bucket
            UserDefaults.standard.set(seconds, forKey: SessionKey.position)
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
            if index + 1 < queue.count || (repeatMode == .all && queue.count > 1) {
                next()
            } else {
                // Last song of the queue with repeat off: the radio may add what follows. Stop it
                // at once, and stay stopped if the radio adds nothing (radio off, offline, or
                // nothing new) — the blocked song must never keep playing.
                player.pause()
                isPlaying = false
                updateNowPlaying()
                Task { [weak self] in
                    guard let self else { return }
                    let added = await self.extendWithRadio(seed: song.id, thenAdvance: true)
                    if !added, self.current?.id == song.id {
                        self.wantsPlayback = false
                        self.isPlaying = false
                        self.updateNowPlaying()
                    }
                }
            }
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

    /// Where the queue, its position and the song's time are kept between launches.
    private enum SessionKey {
        static let queue = "sessionQueue"
        static let index = "sessionIndex"
        static let position = "sessionPosition"
    }

    private func saveSession() {
        WidgetSync.update(self)
        // Keep at most 300 songs, around the current one so it is always among them.
        let start = queue.count > 300 ? min(max(0, index - 50), queue.count - 300) : 0
        // Play, pause and skipping within the saved window leave the saved songs as they are: encode
        // them again only when they change.
        if queueChanged || start != savedQueueStart {
            if let data = try? JSONEncoder().encode(Array(queue[start...].prefix(300))) { UserDefaults.standard.set(data, forKey: SessionKey.queue) }
            queueChanged = false
            savedQueueStart = start
        }
        UserDefaults.standard.set(index - start, forKey: SessionKey.index)
        UserDefaults.standard.set(currentTime, forKey: SessionKey.position)
    }

    private func restoreSession() {
        guard let data = UserDefaults.standard.data(forKey: SessionKey.queue),
              let saved = try? JSONDecoder().decode([Song].self, from: data), !saved.isEmpty else { return }
        queue = saved
        index = min(max(UserDefaults.standard.integer(forKey: SessionKey.index), 0), saved.count - 1)
        currentTime = UserDefaults.standard.double(forKey: SessionKey.position)
        // Not `resetTiming`: nothing is announced to Now Playing before the listener plays.
        timing = TrackTiming(listed: current?.duration.map(Double.init))
        duration = timing.display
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

    /// Whether an output that just appeared carries the music on: what the listener wanted to hear,
    /// or with "Resume when Bluetooth connects" the paused song on a Bluetooth or car route. Never
    /// while a video owns playback (it started over the video), nor for wired headphones plugged
    /// in while paused.
    nonisolated static func resumesOnNewRoute(wantsPlayback: Bool, resumeOnBluetooth: Bool, hasSong: Bool,
                                              position: Double, isBluetoothOrCar: Bool, videoOwnsPlayback: Bool) -> Bool {
        guard !videoOwnsPlayback else { return false }
        return wantsPlayback || (resumeOnBluetooth && isBluetoothOrCar && hasSong && position > 5)
    }

    func stop() {
        cancelCrossfade()
        loadTask?.cancel()
        statusObservation = nil
        isLoading = false
        retryTask?.cancel()
        failureCounts.removeAll()
        if isCastingMusic { CastManager.shared.stopMedia() }
        commitListening()
        player.replaceCurrentItem(with: nil)
        refreshEqualizerNote()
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
        // The system (and the car) count the elapsed time on from here at this rate: give the
        // player's own position, and rate 0 while it waits for data.
        var elapsed = currentTime
        var audible = isPlaying
        if !isCasting, itemSongId == song.id, player.currentItem != nil {
            let now = player.currentTime().seconds
            if now.isFinite, !isLoading { elapsed = now }
            if player.timeControlStatus == .waitingToPlayAtSpecifiedRate { audible = false }
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: audible ? Double(rate) : 0,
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
        if !IncognitoMode.isOn, let cached = resolved[song.id], cached.scope == InnerTube.shared.streamScope, cached.expires > .now { return cached.url }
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

/// The lengths known for the song playing, and the end-of-track decisions taken from them, apart
/// from the player so they can be tested.
///
/// Why not simply `AVPlayerItem.duration`: YouTube's audio is a fragmented (DASH) m4a, and
/// AVFoundation reports twice its real length for it (213.04 s of audio read as 426.13 s), and
/// then plays silence past the real end without posting `didPlayToEndTime`. The song has to be
/// ended by the player, at its real length. The list's length is not that either: it is whole
/// seconds, sometimes shorter than the audio, and belongs to another recording when another
/// upload or a lossless master plays. Ending there cut songs short, most noticeably in the car.
nonisolated struct TrackTiming: Equatable, Sendable {
    /// From the list the song came from.
    var listed: Double?
    /// `lengthSeconds` from the player response of the stream that plays.
    var stream: Double?
    /// Read from the file's own header (`mvhd`/`sidx`): exact.
    var container: Double?
    /// `AVPlayerItem.duration`.
    var asset: Double?
    /// Whether `asset` can be believed: not for fragmented MP4, see above. A lossless HLS stream,
    /// a FLAC file or an imported MP3 report their length correctly.
    var assetTrusted = false

    static func valid(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    /// The audio's real length, when something exact is known.
    var exact: Double? { Self.valid(container) ?? (assetTrusted ? Self.valid(asset) : nil) }

    /// The best length to show (player, Lock Screen, CarPlay) and report to Now Playing.
    var display: Double { exact ?? Self.valid(stream) ?? Self.valid(listed) ?? 0 }

    /// When the player ends the song itself, for audio that runs on past its end without
    /// AVPlayer saying so. Right after the real end when it is known; otherwise after the longest
    /// length anyone gives, so a rounded or wrong list length never cuts the song.
    var endLimit: Double? {
        if let exact = Self.valid(container) { return exact + 0.3 }
        if assetTrusted, let asset = Self.valid(asset) { return asset + 1.5 }
        return [listed, stream].compactMap(Self.valid).max().map { $0 + 1.5 }
    }

    /// When to start a crossfade lasting `fade` seconds of the song's time: only from an exact
    /// length, never from a list's.
    func crossfadeStart(fade: Double) -> Double? {
        guard fade >= 2, let exact, exact > fade + 2 else { return nil }
        return exact - fade
    }

    /// AVPlayer said the item ended at `position`, well before its real end: the stream broke off.
    func isPrematureEnd(at position: Double) -> Bool {
        guard position.isFinite, let exact else { return false }
        return position < exact - max(5, exact * 0.03)
    }
}

/// The length of an MP4 from its header: `sidx` (what DASH segments add up to), else `mvhd`.
nonisolated enum MP4Duration {
    struct Info: Equatable, Sendable {
        var duration: Double?
        /// A fragmented MP4 (`mvex`, or a `dash` brand): AVFoundation misreads its length.
        var fragmented: Bool
    }

    /// Parses the boxes at the start of a file; nil when it isn't an MP4.
    static func parse(_ data: Data) -> Info? {
        let bytes = [UInt8](data)
        func u32(_ at: Int) -> UInt64? {
            guard at >= 0, at + 4 <= bytes.count else { return nil }
            return bytes[at..<at + 4].reduce(0) { $0 << 8 | UInt64($1) }
        }
        func u64(_ at: Int) -> UInt64? {
            guard let high = u32(at), let low = u32(at + 4) else { return nil }
            return high << 32 | low
        }
        func type(_ at: Int) -> String {
            guard at + 4 <= bytes.count else { return "" }
            return String(decoding: bytes[at..<at + 4], as: UTF8.self)
        }
        /// Boxes in [start, end): (type, payload start, box end).
        func boxes(_ start: Int, _ end: Int) -> [(String, Int, Int)] {
            var result: [(String, Int, Int)] = []
            var offset = start
            while offset + 8 <= end, let size32 = u32(offset) {
                var size = Int(size32), header = 8
                if size32 == 1, let large = u64(offset + 8) { size = Int(clamping: large); header = 16 }
                if size32 == 0 { size = end - offset }
                guard size >= header else { break }
                // A box running past what was read (the 64 KB head of a stream) or a bogus 64-bit size:
                // stop at the end, so `offset + size` can never overflow.
                size = min(size, end - offset)
                result.append((type(offset + 4), offset + header, offset + size))
                offset += size
            }
            return result
        }
        let top = boxes(0, bytes.count)
        guard let first = top.first, first.0 == "ftyp" else { return nil }
        var fragmented = type(first.1) == "dash"
        var movie: Double?
        var segments: Double?
        for (name, payload, end) in top {
            if name == "moov" {
                for (child, start, _) in boxes(payload, min(end, bytes.count)) {
                    if child == "mvex" { fragmented = true }
                    if child == "mvhd", start < bytes.count {
                        let version = bytes[start]
                        let scale = version == 1 ? u32(start + 20) : u32(start + 12)
                        let length = version == 1 ? u64(start + 24) : u32(start + 16)
                        if let scale, let length, scale > 0, length > 0, length != 0xFFFF_FFFF {
                            movie = Double(length) / Double(scale)
                        }
                    }
                }
            } else if name == "sidx", segments == nil, payload < bytes.count {
                let version = bytes[payload]
                guard let scale = u32(payload + 8), scale > 0 else { continue }
                var at = payload + 12
                let earliest = version == 0 ? u32(at) : u64(at)
                at += version == 0 ? 8 : 16
                guard let earliest, let count = u32(at).map({ Int($0 & 0xFFFF) }) else { continue }
                at += 4
                var total = earliest
                for i in 0..<count {
                    // A bogus earliest time near 2^64 (it comes off the network) must not trap.
                    guard let length = u32(at + i * 12 + 4) else { total = 0; break }
                    let (sum, overflow) = total.addingReportingOverflow(length)
                    guard !overflow else { total = 0; break }
                    total = sum
                }
                if total > 0 { segments = (segments ?? 0) + Double(total) / Double(scale) }
            }
        }
        return Info(duration: segments ?? movie, fragmented: fragmented)
    }

    /// The header of a file, or of a remote stream (a 64 KB range).
    @concurrent static func measure(_ url: URL, userAgent: String? = nil) async -> Info? {
        let head = 64 * 1024
        if url.isFileURL {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            return (try? handle.read(upToCount: head)).flatMap(parse)
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("bytes=0-\(head - 1)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return nil }
        return parse(data)
    }
}
