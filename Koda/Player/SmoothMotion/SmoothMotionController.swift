import AVFoundation
import AVKit
import CoreMedia
import QuartzCore
import SwiftUI
import UIKit
import os

/// The Smooth motion switch (Settings › Video and the player's menu). Off by default.
enum SmoothMotionSettings {
    static let key = "smoothMotion"
}

/// What Smooth motion is doing for the video on screen, for the status line under its switch.
@MainActor
@Observable
final class SmoothMotionStatus {
    static let shared = SmoothMotionStatus()
    var state: SmoothMotionState = .off
    /// The processor in use, once one has drawn a frame (diagnostics only).
    var engine: String?

    var summary: String {
        switch state {
        case .off: String(localized: "Off. Turn on to smooth out 24 and 30 fps video")
        case .unsupported: String(localized: "Not supported on this iPhone")
        case .lowPower: String(localized: "Paused by Low Power Mode")
        case .hot: String(localized: "Paused while the phone is hot")
        case .elsewhere: String(localized: "Paused while the video plays elsewhere")
        case .paused: String(localized: "Ready for when the video plays")
        case .measuring: String(localized: "Checking this video's frame rate")
        case .notNeeded(let fps): String(localized: "Not needed: this video already plays at \(fps) fps")
        case .cannotKeepUp: String(localized: "Off for this video: your iPhone couldn't keep up. A lower quality may work.")
        case .active(let source, let display): String(localized: "On: \(source) fps shown as \(display) fps")
        }
    }
}

/// The layer the in-between frames are shown on. It sits in the player controller's content overlay,
/// under the captions, so AVKit's controls, captions, full screen and the SwiftUI picture filters on
/// the player view all apply to it as they do to the video. Hidden whenever it isn't drawing, which
/// shows AVKit's own picture underneath, unchanged.
final class SmoothMotionView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        backgroundColor = .clear
        displayLayer.videoGravity = .resizeAspect
    }

    required init?(coder: NSCoder) { fatalError() }
}

/// Smooth motion for the watch page: video frame interpolation, a port of Koda for Android's
/// `FrameInterpolation` onto AVFoundation and VideoToolbox.
///
/// `AVPlayerItemVideoOutput` hands over each decoded frame of the playing item; a display link at
/// the screen's rate (up to 120 Hz on ProMotion) asks the player's clock which item time will be on
/// the glass at the next refresh, finds the two decoded frames around it, and shows the in-between
/// frame nearest that moment, drawn ahead of time by `SmoothMotionEngine` for each pair. The sound
/// is the player's own and is never touched, so the picture follows the sound's clock.
///
/// It only runs while chosen, supported, not in Low Power Mode, not hot (thermal state serious or
/// worse), not in Picture in Picture, AirPlay or Cast, and for sources of 30 fps or less. Whenever it
/// isn't drawing, the output is taken off the item and the overlay hidden, so AVKit plays as before.
@MainActor
final class SmoothMotionController {
    let view = SmoothMotionView()
    var player: AVPlayer { didSet { if player !== oldValue { observePlayer() } } }
    private weak var playerController: AVPlayerViewController?

    private struct Frame { let time: Double; let buffer: CVPixelBuffer }
    private struct Drawn { let phase: Double; let buffer: CVPixelBuffer }

    private var engine: (any SmoothMotionEngine)?
    private var output: AVPlayerItemVideoOutput?
    private weak var outputItem: AVPlayerItem?
    private var link: CADisplayLink?
    private var frames: [Frame] = []
    private var drawn: [Int64: [Drawn]] = [:]
    private var inFlight = false
    /// Bumped on every flush, so a pair drawn for the old timeline is thrown away.
    private var generation = 0
    private var lastTarget: Double?
    private var sourceFPS: Double?
    private var displayFPS: Double = 60
    private var lastShown: CVPixelBuffer?
    private var formatDescription: CMVideoFormatDescription?
    /// Extra item-time delay when the output doesn't hand over frames ahead of the clock (see `tick`).
    private var delay: Double = 0
    private var aheadMisses = 0, aheadChecks = 0
    /// Pairs drawn too late to be shown, and failures, for the "couldn't keep up" judgement.
    private var latePairs = 0, drawnPairs = 0, failures = 0
    /// When the pair being drawn was started, and how long pairs take (smoothed), in seconds.
    private var drawStarted: Double = 0
    private var drawTime: Double = 0
    /// The item this was judged not needed or too slow for; it stays off until the next item.
    private weak var offItem: AVPlayerItem?
    private var offState: SmoothMotionState?
    /// The page went to the background and the player was taken off the controller.
    private var suspended = false
    private var observations: [NSKeyValueObservation] = []
    private var notes: [NSObjectProtocol] = []
    private let log = Logger(subsystem: "app.koda", category: "SmoothMotion")

    init(player: AVPlayer, playerController: AVPlayerViewController) {
        self.player = player
        self.playerController = playerController
        let center = NotificationCenter.default
        for name in [UserDefaults.didChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange,
                     ProcessInfo.thermalStateDidChangeNotification] {
            notes.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            })
        }
        observePlayer()
        observeModel()
        update()
    }

    isolated deinit {
        link?.invalidate()
        if let output, let item = outputItem { item.remove(output) }
        notes.forEach(NotificationCenter.default.removeObserver)
    }

    /// Background detach and foreground reattach, from the watch page's coordinator.
    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        flush()
        update()
    }

    private func observePlayer() {
        observations = [
            player.observe(\.currentItem, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.itemChanged() }
            },
            player.observe(\.rate, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.update() }
            },
            player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self] _, _ in
                Task { @MainActor in self?.update() }
            },
        ]
        itemChanged()
    }

    /// Picture in Picture and Cast live on the video model; follow them as they change.
    private func observeModel() {
        withObservationTracking {
            _ = VideoPlayerModel.shared.isPictureInPictureActive
            _ = VideoPlayerModel.shared.isCasting
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.update()
                self?.observeModel()
            }
        }
    }

    private func itemChanged() {
        detachOutput()
        offItem = nil
        offState = nil
        sourceFPS = nil
        delay = 0
        aheadMisses = 0; aheadChecks = 0
        latePairs = 0; drawnPairs = 0; failures = 0
        update()
    }

    // MARK: - Running or not

    private var isEnabled: Bool { UserDefaults.standard.bool(forKey: SmoothMotionSettings.key) }

    private var isElsewhere: Bool {
        suspended || player.isExternalPlaybackActive || VideoPlayerModel.shared.isPictureInPictureActive
            || VideoPlayerModel.shared.isCasting
    }

    private func currentState() -> SmoothMotionState {
        if let offItem, offItem === player.currentItem, let offState, isEnabled { return offState }
        return SmoothMotionGate.state(enabled: isEnabled, supported: SmoothMotionEngines.isSupported,
                                      lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled,
                                      thermal: ProcessInfo.processInfo.thermalState,
                                      elsewhere: isElsewhere, rate: Double(player.rate),
                                      sourceFPS: sourceFPS, displayFPS: displayFPS)
    }

    /// Attaches or removes the output and the display link to match the current state.
    func update() {
        let state = currentState()
        publish(state)
        let wantsFrames: Bool
        switch state {
        case .measuring, .active, .paused: wantsFrames = player.currentItem != nil
        case .notNeeded: wantsFrames = !(offItem != nil && offItem === player.currentItem) && player.currentItem != nil
        default: wantsFrames = false
        }
        if wantsFrames {
            if engine == nil { engine = SmoothMotionEngines.make() }
            guard engine != nil else { publish(.unsupported); stop(); return }
            attachOutput()
            // Paused: nothing moves, so AVKit's own frame (and its seeking while paused) shows.
            if player.rate == 0 { stopLink(); hide() } else { startLink() }
        } else {
            stop()
        }
    }

    private func publish(_ state: SmoothMotionState) {
        let status = SmoothMotionStatus.shared
        if status.state != state {
            log.info("state \(String(describing: state), privacy: .public) engine \(self.engine?.name ?? "-", privacy: .public) delay \(Int(self.delay * 1000)) ms")
            status.state = state
        }
        if state.isActive, status.engine != engine?.name { status.engine = engine?.name }
    }

    private func stop() {
        stopLink()
        detachOutput()
        hide()
    }

    private func hide() {
        if !view.isHidden { view.isHidden = true }
        if lastShown != nil {
            lastShown = nil
            view.displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        }
    }

    private func attachOutput() {
        guard let item = player.currentItem, let engine else { return }
        if let output, outputItem === item, item.outputs.contains(output) { return }
        detachOutput()
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: engine.sourceAttributes)
        item.add(output)
        self.output = output
        outputItem = item
    }

    private func detachOutput() {
        if let output, let item = outputItem, item.outputs.contains(output) { item.remove(output) }
        output = nil
        outputItem = nil
        flush()
    }

    private func flush() {
        frames.removeAll()
        drawn.removeAll()
        generation += 1
        inFlight = false
        lastTarget = nil
    }

    private func startLink() {
        guard link == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick(_:)))
        let maxFPS = Float(view.window?.windowScene?.screen.maximumFramesPerSecond ?? 60)
        displayFPS = Double(maxFPS)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maxFPS), maximum: maxFPS, preferred: maxFPS)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    // MARK: - Every refresh

    fileprivate func tick(_ link: CADisplayLink) {
        guard let output, let item = player.currentItem, item === outputItem else { update(); return }
        // The refresh rate the screen really gave us (ProMotion may hold 60 or 80 for a while).
        let interval = link.targetTimestamp - link.timestamp
        if interval > 0.003 { displayFPS += (min(240, max(30, 1 / interval)) - displayFPS) * 0.1 }
        if let controller = playerController, view.displayLayer.videoGravity != controller.videoGravity {
            view.displayLayer.videoGravity = controller.videoGravity
        }

        let rate = Double(player.rate)
        let hostNow = CACurrentMediaTime()
        let itemNow = output.itemTime(forHostTime: hostNow)
        guard itemNow.isValid, itemNow.seconds.isFinite else { return }
        let frameInterval = 1 / (sourceFPS ?? 30)
        let target = SmoothMotionTiming.itemTime(atHost: link.targetTimestamp, anchorHost: hostNow,
                                                 anchorItem: itemNow.seconds, rate: rate) - delay * rate
        if SmoothMotionTiming.isDiscontinuity(previous: lastTarget, now: target, frameInterval: frameInterval) { flush() }
        lastTarget = target

        pullFrames(from: output, target: target, frameInterval: frameInterval, rate: rate)
        if let fps = SmoothMotionTiming.frameRate(frames.map(\.time)) {
            // Settle on a rate; small wobbles of a variable-rate file don't restart anything.
            if sourceFPS == nil || abs(fps - sourceFPS!) / fps > 0.03 { sourceFPS = fps }
        }

        let state = currentState()
        publish(state)
        if case .notNeeded = state, (sourceFPS ?? 0) > SmoothMotionGate.maxSourceFPS {
            // Already smooth: off for the rest of this item.
            offItem = item; offState = state
            log.info("source \(self.sourceFPS ?? 0, format: .fixed(precision: 1)) fps, not needed")
            update()
            return
        }
        guard state.isActive else { hide(); return }

        checkFramesAhead(target: target, frameInterval: frameInterval)
        schedule(target: target, frameInterval: frameInterval, rate: rate)
        show(target: target, frameInterval: frameInterval)
    }

    /// Takes every decoded frame up to a little past the target, one by one: asking for a time
    /// returns the latest frame at or before it and drops the ones before, so each request is for
    /// just past the next frame's expected time.
    private func pullFrames(from output: AVPlayerItemVideoOutput, target: Double, frameInterval: Double, rate: Double) {
        let lookahead = max(2.5 * frameInterval, 0.1) * max(abs(rate), 1)
        for _ in 0..<8 {
            let request = frames.last.map { $0.time + frameInterval * 1.25 } ?? target
            guard request <= target + lookahead else { break }
            let time = CMTime(seconds: request, preferredTimescale: 90_000)
            guard output.hasNewPixelBuffer(forItemTime: time) else { break }
            var shown = CMTime.invalid
            guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &shown),
                  shown.isValid, shown.seconds.isFinite else { break }
            let t = shown.seconds
            if let last = frames.last, t <= last.time + 0.0005 { break }
            frames.append(Frame(time: t, buffer: buffer))
        }
        // Keep what the bracket and the drawing need: a few frames behind the target at most.
        while frames.count > 3, frames[1].time < target - 0.25 { frames.removeFirst() }
        if frames.count > 16 { frames.removeFirst(frames.count - 16) }
        if let first = frames.first?.time { drawn = drawn.filter { Double($0.key) / 1e6 >= first - 0.001 } }
    }

    /// Interpolation needs the frame after the target before the target is shown. If the output
    /// rarely has it (it only hands frames over on time), show the picture one frame late instead,
    /// which keeps it within a frame of the sound rather than never drawing anything.
    private func checkFramesAhead(target: Double, frameInterval: Double) {
        guard delay == 0, let last = frames.last?.time else { return }
        aheadChecks += 1
        if last <= target { aheadMisses += 1 }
        guard aheadChecks >= 240 else { return }
        if Double(aheadMisses) / Double(aheadChecks) > 0.6 {
            // One frame, plus the time a pair takes to draw, so each pair is ready before its first refresh.
            delay = frameInterval + min(drawTime, frameInterval)
            // Pairs judged before the delay don't count against it.
            latePairs = 0; drawnPairs = 0
            log.notice("output gives no frames ahead of the clock; showing \(Int(frameInterval * 1000)) ms late")
        }
        aheadChecks = 0; aheadMisses = 0
    }

    private static func key(_ time: Double) -> Int64 { Int64((time * 1e6).rounded()) }

    /// Starts drawing the next pair that will still be on screen, one pair at a time.
    private func schedule(target: Double, frameInterval: Double, rate: Double) {
        guard !inFlight, let engine, let sourceFPS, frames.count >= 2 else { return }
        let steps = SmoothMotionTiming.phaseSteps(sourceFPS: sourceFPS, displayFPS: displayFPS, rate: rate)
        let grid = SmoothMotionTiming.phases(steps: steps)
        guard !grid.isEmpty else { return }
        let tickStep = abs(rate) / displayFPS
        for i in 0..<(frames.count - 1) {
            let a = frames[i], b = frames[i + 1]
            guard b.time > target, drawn[Self.key(a.time)] == nil else { continue }
            // A gap (a dropped frame) or a size change (a new quality) isn't a pair to draw.
            guard b.time - a.time < frameInterval * 1.6,
                  CVPixelBufferGetWidth(a.buffer) == CVPixelBufferGetWidth(b.buffer),
                  CVPixelBufferGetHeight(a.buffer) == CVPixelBufferGetHeight(b.buffer) else { continue }
            // Only the phases the coming refreshes land on.
            let phases = engine.drawablePhases(for: SmoothMotionTiming.tickPhases(a: a.time, b: b.time, nextTick: target,
                                                                                   tickStep: tickStep, grid: grid))
            guard !phases.isEmpty else { drawn[Self.key(a.time)] = []; continue }
            inFlight = true
            drawStarted = CACurrentMediaTime()
            let generation = generation
            let key = Self.key(a.time)
            let endTime = b.time
            let pair = PixelBuffers([a.buffer, b.buffer])
            Task { [weak self, engine] in
                let result: Result<[CVPixelBuffer], any Error>
                do { result = .success(try await Self.draw(engine, pair, phases: phases).buffers) }
                catch { result = .failure(error) }
                self?.finished(result, key: key, phases: phases, endTime: endTime, generation: generation)
            }
            return
        }
    }

    /// Off the main actor. Decoded frames are read-only once handed over (the output never reuses a
    /// buffer it gave out), so passing them across is safe; CVPixelBuffer just isn't marked Sendable.
    @concurrent private nonisolated static func draw(_ engine: any SmoothMotionEngine, _ pair: PixelBuffers,
                                                     phases: [Double]) async throws -> PixelBuffers {
        PixelBuffers(try await engine.interpolate(pair.buffers[0], pair.buffers[1], phases: phases))
    }

    private func finished(_ result: Result<[CVPixelBuffer], any Error>, key: Int64, phases: [Double], endTime: Double, generation: Int) {
        guard generation == self.generation else { return }
        inFlight = false
        switch result {
        case .success(let buffers):
            failures = 0
            let took = CACurrentMediaTime() - drawStarted
            drawTime = drawTime == 0 ? took : drawTime * 0.9 + took * 0.1
            drawn[key] = zip(phases, buffers).map { Drawn(phase: $0, buffer: $1) }
            drawnPairs += 1
            // Too late if the pair it was for has already gone by.
            if let lastTarget, lastTarget > endTime { latePairs += 1 }
        case .failure(let error):
            failures += 1
            drawn[key] = []
            log.error("interpolation failed: \(error.localizedDescription, privacy: .public)")
        }
        // Like Android's FrameDropWatch: judged over a sustained window, not one hiccup.
        if failures >= 5 || (drawnPairs >= 120 && Double(latePairs) / Double(drawnPairs) > 0.25) {
            log.notice("cannot keep up: \(self.latePairs)/\(self.drawnPairs) late, \(self.failures) failures")
            offItem = player.currentItem
            offState = .cannotKeepUp
            update()
        } else if drawnPairs >= 240 {
            drawnPairs = 0; latePairs = 0
        }
    }

    private func show(target: Double, frameInterval: Double) {
        let times = frames.map(\.time)
        let buffer: CVPixelBuffer
        if let (ia, ib) = SmoothMotionTiming.bracket(times, at: target) {
            let a = frames[ia], b = frames[ib]
            let f = SmoothMotionTiming.factor(a: a.time, b: b.time, t: target)
            let ready = drawn[Self.key(a.time)] ?? []
            let phase = SmoothMotionTiming.nearestPhase(f, available: ready.map(\.phase))
            if phase == 0 { buffer = a.buffer }
            else if phase == 1 { buffer = b.buffer }
            else { buffer = ready.first { $0.phase == phase }?.buffer ?? a.buffer }
        } else if let last = frames.last(where: { $0.time <= target }) {
            buffer = last.buffer
        } else {
            hide()
            return
        }
        if buffer !== lastShown { enqueue(buffer) }
        if view.isHidden, lastShown != nil { view.isHidden = false }
    }

    private func enqueue(_ buffer: CVPixelBuffer) {
        if formatDescription == nil || !CMVideoFormatDescriptionMatchesImageBuffer(formatDescription!, imageBuffer: buffer) {
            formatDescription = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &formatDescription)
        }
        guard let formatDescription else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: formatDescription,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = view.displayLayer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
        renderer.enqueue(sample)
        lastShown = buffer
    }
}

/// Frames passed between the main actor and the engine (see `SmoothMotionController.draw`).
nonisolated private struct PixelBuffers: @unchecked Sendable {
    let buffers: [CVPixelBuffer]
    nonisolated init(_ buffers: [CVPixelBuffer]) { self.buffers = buffers }
}

/// CADisplayLink holds its target strongly; this keeps the controller free to go.
private final class DisplayLinkProxy: NSObject {
    weak var controller: SmoothMotionController?
    init(_ controller: SmoothMotionController) { self.controller = controller }
    @objc func tick(_ link: CADisplayLink) {
        guard let controller else { link.invalidate(); return }
        controller.tick(link)
    }
}
