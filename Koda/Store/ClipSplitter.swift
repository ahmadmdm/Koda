import AVFoundation
import CoreMedia
import Foundation
import Observation
import os
import UIKit

nonisolated let clipLog = Logger(subsystem: "com.koda.ios", category: "clips")

// MARK: Plan

/// How a video of a given length is cut into parts of a fixed length: every part is `partLength` long
/// except the last, which is what is left.
nonisolated enum ClipPlan {
    struct Part: Equatable, Sendable {
        /// 1-based.
        var number: Int
        var start: Double
        var duration: Double
        var end: Double { start + duration }
    }

    /// A remainder shorter than this (a few frames of padding at the end) isn't made into its own part.
    static let minimumRemainder = 0.5

    static func parts(duration: Double, partLength: Double, startingAt start: Double = 0) -> [Part] {
        guard duration.isFinite, partLength.isFinite, duration > 0, partLength > 0 else { return [] }
        let from = min(max(start.isFinite ? start : 0, 0), duration)
        let usable = duration - from
        guard usable > 0 else { return [] }
        // The tolerance keeps 120.0000001 s in 60 s parts at two parts rather than two and a sliver.
        let whole = Int(((usable + 1e-6) / partLength).rounded(.down))
        var parts = (0..<whole).map { Part(number: $0 + 1, start: from + Double($0) * partLength, duration: partLength) }
        let remainder = usable - Double(whole) * partLength
        if remainder >= minimumRemainder || (parts.isEmpty && remainder > 0) {
            parts.append(Part(number: whole + 1, start: from + Double(whole) * partLength, duration: remainder))
        }
        // A sliver under `minimumRemainder` gets no part of its own (it would be a blank snap); the
        // last part's export still runs to the asset's exact end (see `timeRange`), so nothing is lost.
        return parts
    }

    static func count(duration: Double, partLength: Double, startingAt start: Double = 0) -> Int {
        parts(duration: duration, partLength: partLength, startingAt: start).count
    }

    /// The asset time range of a part; the last one ends exactly at the asset's end.
    static func timeRange(of part: Part, isLast: Bool, assetDuration: CMTime) -> CMTimeRange {
        let start = CMTime(seconds: part.start, preferredTimescale: 600)
        var end = isLast ? assetDuration : CMTime(seconds: part.end, preferredTimescale: 600)
        if CMTimeCompare(end, assetDuration) > 0 { end = assetDuration }
        return CMTimeRange(start: start, end: end)
    }
}

// MARK: Store

/// One part of a split video, a file in its folder.
nonisolated struct ClipPart: Codable, Hashable, Identifiable, Sendable {
    var id: String { fileName }
    var number: Int
    var fileName: String
    var start: Double
    var duration: Double
    var bytes: Int64
    /// The group the part is in (1-based); nil in a split without groups (and splits from before them).
    var group: Int? = nil
    /// The group's folder inside the split's folder ("Group 01 (1–10)"); nil when the part is at the top.
    var folder: String? = nil
}

/// A video split into parts: one folder in Documents/Clips.
nonisolated struct ClipFolder: Codable, Hashable, Identifiable, Sendable {
    var id: UUID
    var videoId: String
    var title: String
    var channel: String
    var thumbnailURL: URL?
    /// The folder's name in Documents/Clips.
    var folderName: String
    var partLength: Double
    var date: Date
    var parts: [ClipPart]
    /// Clips per group; nil when they're all in one folder (and in splits from before groups).
    var groupSize: Int? = nil
    /// The groups marked as shared, so the user can go through them one upload at a time.
    var sharedGroups: [Int]? = nil

    var url: URL { ClipStore.root.appendingPathComponent(folderName, isDirectory: true) }
    func url(of part: ClipPart) -> URL { ClipGrouping.location(of: part, in: url) }
    var partURLs: [URL] { parts.map(url(of:)) }
    var totalBytes: Int64 { parts.reduce(0) { $0 + $1.bytes } }
}

/// The split videos Koda knows about, kept as JSON in Application Support. The parts themselves live in
/// Documents/Clips, so they also show in the Files app under A!.
@MainActor
@Observable
final class ClipStore {
    static let shared = ClipStore()

    private(set) var folders: [ClipFolder] = [] { didSet { save() } }

    nonisolated static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Clips", isDirectory: true)
    }

    nonisolated private static let storeURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("clips.json")
    }()

    @ObservationIgnored private var loading = true
    /// clips.json is there but couldn't be read (locked: launched before the first unlock after a
    /// reboot). Saving would replace the list of every split video with an empty one; it is read
    /// again once it opens (`retryLockedLoad`).
    @ObservationIgnored private var isWaitingForFile = false

    private init() {
        switch ProtectedFile.read(Self.storeURL) {
        case .missing: break
        case .locked: isWaitingForFile = true
        case .data(let data):
            if let stored = try? JSONDecoder().decode([ClipFolder].self, from: data) { folders = stored }
        }
        loading = false
        reconcile()
        ProtectedDataRetry.observe { [weak self] in self?.retryLockedLoad() }
    }

    /// Reads clips.json once it opens; a video split meanwhile stays in the list with the others.
    func retryLockedLoad() {
        guard isWaitingForFile else { return }
        let read = ProtectedFile.read(Self.storeURL)
        guard read != .locked else { return }
        isWaitingForFile = false
        var stored: [ClipFolder] = []
        if case .data(let data) = read { stored = (try? JSONDecoder().decode([ClipFolder].self, from: data)) ?? [] }
        let storedIds = Set(stored.map(\.id))
        folders = folders.filter { !storedIds.contains($0.id) } + stored
        reconcile()
    }

    /// The folder names clips.json lists, read without the store (for the launch clean-up, off the
    /// main actor). Nil when it can't be read or decoded: which folders are listed isn't known then.
    nonisolated static func storedFolderNames() -> Set<String>? {
        switch ProtectedFile.read(storeURL) {
        case .missing: return []
        case .locked: return nil
        case .data(let data): return (try? JSONDecoder().decode([ClipFolder].self, from: data)).map { Set($0.map(\.folderName)) }
        }
    }

    /// Drops parts (and folders) deleted outside Koda, in the Files app say.
    func reconcile() {
        let fm = FileManager.default
        let checked = folders.compactMap { folder -> ClipFolder? in
            var folder = folder
            folder.parts = folder.parts.filter { fm.fileExists(atPath: folder.url(of: $0).path) }
            return folder.parts.isEmpty ? nil : folder
        }
        if checked != folders { folders = checked }
    }

    func folder(_ id: UUID) -> ClipFolder? { folders.first { $0.id == id } }

    func add(_ folder: ClipFolder) { folders.insert(folder, at: 0) }

    func delete(_ folder: ClipFolder) {
        try? FileManager.default.removeItem(at: folder.url)
        folders.removeAll { $0.id == folder.id }
    }

    func delete(_ parts: Set<String>, in folderID: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        let folder = folders[index]
        for part in folder.parts where parts.contains(part.id) {
            try? FileManager.default.removeItem(at: folder.url(of: part))
        }
        let left = folder.parts.filter { !parts.contains($0.id) }
        for name in Set(folder.parts.compactMap(\.folder)).subtracting(left.compactMap(\.folder)) {
            ClipGrouping.removeIfEmpty(folder.url.appendingPathComponent(name, isDirectory: true))
        }
        if left.isEmpty { delete(folder) } else { folders[index].parts = left }
    }

    /// Marks a group as shared (or not), for "Share Next Group".
    func setShared(_ shared: Bool, group: Int, in folderID: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        var marks = Set(folders[index].sharedGroups ?? [])
        if shared { marks.insert(group) } else { marks.remove(group) }
        folders[index].sharedGroups = marks.sorted()
    }

    func resetShared(in folderID: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        folders[index].sharedGroups = []
    }

    /// Puts a split's parts into groups of `size` (nil: one folder) by moving the files, without
    /// re-encoding anything. The shared marks start over, since the groups are new.
    func regroup(_ folderID: UUID, size: Int?) async {
        guard let folder = folder(folderID) else { return }
        let target = ClipGrouping.assign(folder.parts, size: size)
        let base = folder.url
        let old = folder.parts
        let moved = await Task.detached(priority: .userInitiated) {
            ClipGrouping.move(from: old, to: target, in: base)
        }.value
        guard let index = folders.firstIndex(where: { $0.id == folderID }) else { return }
        // Parts deleted while the files moved stay deleted.
        let still = Set(folders[index].parts.map(\.id))
        folders[index].parts = moved.filter { still.contains($0.id) }
        folders[index].groupSize = size
        folders[index].sharedGroups = []
    }

    /// A folder name from the title that isn't taken yet: "Title", "Title (2)", …
    nonisolated static func uniqueFolderName(for title: String, in root: URL = root) -> String {
        let base = sanitize(title, fallback: "Video")
        var name = base
        var n = 2
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(name).path) {
            name = "\(base) (\(n))"; n += 1
        }
        return name
    }

    /// A name Files accepts: no path or reserved characters, no leading dot, not too long.
    nonisolated static func sanitize(_ title: String, fallback: String, maxLength: Int = 80) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters).union(.newlines)
        var name = title.components(separatedBy: forbidden).joined(separator: " ")
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
        while name.hasPrefix(".") { name.removeFirst() }
        if name.count > maxLength { name = String(name.prefix(maxLength)).trimmingCharacters(in: .whitespaces) }
        return name.isEmpty ? fallback : name
    }

    private func save() {
        guard !loading, !isWaitingForFile else { return }
        do {
            try JSONEncoder().encode(folders).write(to: Self.storeURL, options: .atomic)
        } catch {
            clipLog.error("couldn't save clips: \(error.localizedDescription, privacy: .public)")
        }
    }
}

// MARK: Splitting

/// Splits a downloaded video into parts of a chosen length, one at a time, off the main thread.
@MainActor
@Observable
final class ClipSplitter {
    static let shared = ClipSplitter()

    struct Job: Equatable {
        enum Phase: Equatable {
            /// Writing the offline HLS package out as an `.mp4` first.
            case preparing(Double)
            case splitting
            case done(UUID)
            case failed(String)
        }
        var videoId: String
        var title: String
        var phase: Phase
        var partCount = 0
        /// 1-based, the part being written.
        var currentPart = 0
        var partProgress = 0.0
        var needsPreparing: Bool

        var isRunning: Bool {
            switch phase { case .preparing, .splitting: true; default: false }
        }

        /// 0...1 across preparing and all the parts.
        var overall: Double {
            let split = partCount > 0 ? (Double(max(currentPart - 1, 0)) + partProgress) / Double(partCount) : 0
            switch phase {
            case .preparing(let p): return needsPreparing ? 0.35 * p : 0
            case .splitting: return needsPreparing ? 0.35 + 0.65 * split : split
            case .done: return 1
            case .failed: return 0
            }
        }
    }

    enum SplitError: LocalizedError {
        case noVideo, tooShort, badOutput(Int), backgroundExpired
        var errorDescription: String? {
            switch self {
            case .noVideo: String(localized: "This download has no picture to split.")
            case .tooShort: String(localized: "The video is too short to split.")
            case .badOutput(let n): String(localized: "Part \(n) couldn't be written correctly.")
            case .backgroundExpired: String(localized: "Splitting stopped because A! was in the background too long. Try again with A! open.")
            }
        }
    }

    private(set) var job: Job?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var expired = false

    private init() {
        try? FileManager.default.removeItem(at: Self.workRoot)
    }

    nonisolated static var workRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("ClipWork", isDirectory: true)
    }

    // MARK: Unfinished splits

    /// The parts are written into a hidden folder in Documents/Clips named with this prefix, and the
    /// folder takes the video's name only once every part is in it.
    nonisolated static let stagingPrefix = ".splitting-"
    /// This run's mark on its hidden folders, so the launch clean-up never takes one a split started
    /// in this run is writing.
    nonisolated static let launchToken = String(UUID().uuidString.prefix(8))

    /// Removes what splits cut off in an earlier run (A! killed, the phone restarting) left in
    /// Documents/Clips, which nothing lists or removes: their hidden folders, and folders from
    /// builds that wrote straight into the named folder (`isUnfinishedLegacySplit`) when the clips
    /// list doesn't hold them. Finished clips and anything else in the folder are left alone.
    /// `listed` is nil when the clips list can't be read: those older folders then wait.
    nonisolated static func removeUnfinishedSplits(in root: URL = ClipStore.root, listed: Set<String>?,
                                                   currentToken: String = launchToken) {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            let name = entry.lastPathComponent
            if name.hasPrefix(stagingPrefix) {
                guard !name.hasPrefix(stagingPrefix + currentToken + "-") else { continue }
                try? fm.removeItem(at: entry)
                clipLog.info("removed an unfinished split")
            } else if let listed, !listed.contains(name), isUnfinishedLegacySplit(entry) {
                try? fm.removeItem(at: entry)
                clipLog.info("removed an unfinished split from an older build")
            }
        }
    }

    /// A folder only an interrupted split leaves: a part still being written (`.part-3.mp4`, which a
    /// finished or failed split never leaves behind) and nothing but the split's own parts beside it.
    nonisolated static func isUnfinishedLegacySplit(_ folder: URL) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        guard files.contains(where: isPartBeingWritten) else { return false }
        return files.allSatisfy { isPartBeingWritten($0) || isPartFile($0) }
    }

    nonisolated static func isPartBeingWritten(_ name: String) -> Bool { name.wholeMatch(of: /\.part-\d+\.mp4/) != nil }

    /// "<title> - Part 03 of 12.mp4", in the language the split was made in ("… - جزء 03 من 12.mp4").
    nonisolated static func isPartFile(_ name: String) -> Bool { name.wholeMatch(of: /.+ - \S+ \d+ \S+ \d+\.mp4/) != nil }

    var isRunning: Bool { job?.isRunning == true }

    /// Clears a finished or failed job once its result has been seen.
    func dismissResult() {
        if job?.isRunning == false { job = nil }
    }

    func cancel() { task?.cancel() }

    /// The name of a part's file: "<title> - Part 01 of 12.mp4" (in Arabic "… - جزء 01 من 12").
    /// The numbers are always Western digits, zero-padded to the count's width: localized digits
    /// (١٢) sort out of order in Files, Finder, Windows and chat apps' file pickers, and part 10
    /// must never sort before part 2.
    nonisolated static func partFileName(title: String, number: Int, count: Int) -> String {
        let base = ClipStore.sanitize(title, fallback: String(localized: "Video"))
        let total = String(max(count, number))
        let part = String(number)
        let padded = String(repeating: "0", count: max(0, total.count - part.count)) + part
        let name = ClipStore.sanitize(String(localized: "\(base) - Part \(padded) of \(total)"), fallback: "Clip \(padded)", maxLength: 120)
        return name + ".mp4"
    }

    func start(_ download: DownloadedVideo, partLength: Double, startAt: Double = 0, groupSize: Int? = nil) {
        guard !isRunning else { AppState.current?.showToast("Another video is being split."); return }
        guard !download.isAudioOnly else { return }
        guard let source = VideoDownloadManager.shared.localURL(for: download.id) else {
            AppState.current?.showToast("The download couldn't be found.")
            return
        }
        let video = download.video
        let needsPreparing = source.pathExtension.lowercased() == "movpkg"
        job = Job(videoId: video.id, title: video.title, phase: needsPreparing ? .preparing(0) : .splitting, needsPreparing: needsPreparing)
        expired = false
        beginBackgroundTask()
        task = Task {
            let work = Self.workRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer {
                try? FileManager.default.removeItem(at: work)
                endBackgroundTask()
                task = nil
            }
            do {
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                var input = source
                if needsPreparing {
                    input = work.appendingPathComponent("source.mp4")
                    try await MediaExporter.exportPackage(source, to: input) { p in
                        Task { @MainActor in
                            let splitter = ClipSplitter.shared
                            if case .preparing = splitter.job?.phase { splitter.job?.phase = .preparing(p) }
                        }
                    }
                }
                try Task.checkCancellation()
                let duration = try await AVURLAsset(url: input).load(.duration).seconds
                let plan = ClipPlan.parts(duration: duration, partLength: partLength, startingAt: startAt)
                guard !plan.isEmpty else { throw SplitError.tooShort }
                job?.phase = .splitting
                job?.partCount = plan.count
                job?.currentPart = 1

                let written = try await Self.writeSplit(of: input, plan: plan, title: video.title, groupSize: groupSize,
                                                        root: ClipStore.root) { number, p in
                    Task { @MainActor in
                        let splitter = ClipSplitter.shared
                        guard splitter.job?.phase == .splitting else { return }
                        splitter.job?.currentPart = number
                        splitter.job?.partProgress = p
                    }
                }
                let folderName = written.folderName
                let parts = written.parts
                let record = ClipFolder(id: UUID(), videoId: video.id, title: video.title, channel: video.channel,
                                        thumbnailURL: video.thumbnailURL, folderName: folderName, partLength: partLength,
                                        date: .now, parts: parts, groupSize: groupSize, sharedGroups: [])
                ClipStore.shared.add(record)
                job?.phase = .done(record.id)
                AppState.current?.showToast("Split into \(parts.count) clips")
            } catch {
                let cancelled = error is CancellationError || Task.isCancelled
                if expired {
                    job?.phase = .failed(SplitError.backgroundExpired.localizedDescription)
                } else if cancelled {
                    job = nil
                } else {
                    clipLog.error("split failed: \(String(describing: error), privacy: .public)")
                    job?.phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    // MARK: Background time

    private func beginBackgroundTask() {
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Split video into clips") {
            // Out of background time: stop cleanly rather than be suspended mid-file.
            MainActor.assumeIsolated {
                let splitter = ClipSplitter.shared
                splitter.expired = true
                splitter.task?.cancel()
                splitter.endBackgroundTask()
            }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: Export

    /// Writes the parts of `plan` into a hidden folder in `root`, puts them in groups of `groupSize`
    /// (nil: all in one folder), and gives the folder the video's name once every part is in it: a
    /// split cut off (A! killed, the phone restarting) used to leave a half folder that nothing listed
    /// or removed. The next launch removes a hidden one instead. Returns the folder's name and parts.
    @concurrent nonisolated static func writeSplit(of input: URL, plan: [ClipPlan.Part], title: String, groupSize: Int?, root: URL,
                                                    progress: @escaping @Sendable (_ part: Int, _ fraction: Double) -> Void) async throws -> (folderName: String, parts: [ClipPart]) {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let staging = root.appendingPathComponent("\(stagingPrefix)\(launchToken)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            let names = plan.map { partFileName(title: title, number: $0.number, count: plan.count) }
            let written = try await exportParts(of: input, plan: plan, names: names, into: staging, progress: progress)
            try Task.checkCancellation()
            let parts = ClipGrouping.move(from: written, to: ClipGrouping.assign(written, size: groupSize), in: staging)
            let folderName = ClipStore.uniqueFolderName(for: title, in: root)
            try fm.moveItem(at: staging, to: root.appendingPathComponent(folderName, isDirectory: true))
            return (folderName, parts)
        } catch {
            try? fm.removeItem(at: staging)
            throw error
        }
    }

    nonisolated private struct SessionBox: @unchecked Sendable { let session: AVAssetExportSession }

    /// Writes each part of `plan` from `source` into `folder` as an `.mp4` (passthrough when the source
    /// allows it, re-encoded otherwise), checks it, and returns the parts written.
    @concurrent nonisolated static func exportParts(of source: URL, plan: [ClipPlan.Part], names: [String], into folder: URL,
                                                     progress: @escaping @Sendable (_ part: Int, _ fraction: Double) -> Void) async throws -> [ClipPart] {
        let asset = AVURLAsset(url: source)
        let assetDuration = try await asset.load(.duration)
        let sourceHasVideo = try await !asset.loadTracks(withMediaType: .video).isEmpty
        let sourceHasAudio = try await !asset.loadTracks(withMediaType: .audio).isEmpty
        guard sourceHasVideo else { throw SplitError.noVideo }
        let presets = await AVAssetExportSession.compatibility(ofExportPreset: AVAssetExportPresetPassthrough, with: asset, outputFileType: .mp4)
            ? [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
            : [AVAssetExportPresetHighestQuality]

        var written: [ClipPart] = []
        for (index, part) in plan.enumerated() {
            try Task.checkCancellation()
            progress(part.number, 0)
            let range = ClipPlan.timeRange(of: part, isLast: index == plan.count - 1, assetDuration: assetDuration)
            let output = folder.appendingPathComponent(names[index])
            let partial = folder.appendingPathComponent(".part-\(part.number).mp4")
            var lastError: (any Error)?
            var done = false
            for preset in presets where !done {
                guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
                session.timeRange = range
                session.shouldOptimizeForNetworkUse = true
                try? FileManager.default.removeItem(at: partial)
                let box = SessionBox(session: session)
                let monitor = Task {
                    for await state in box.session.states(updateInterval: 0.25) {
                        if case .exporting(let p) = state { progress(part.number, p.fractionCompleted) }
                    }
                }
                do {
                    try await session.export(to: partial, as: .mp4)
                    monitor.cancel()
                    let check = AVURLAsset(url: partial)
                    let hasVideo = try await !check.loadTracks(withMediaType: .video).isEmpty
                    let hasAudio = try await !check.loadTracks(withMediaType: .audio).isEmpty
                    let length = try await check.load(.duration).seconds
                    guard hasVideo, hasAudio || !sourceHasAudio, length > 0 else { throw SplitError.badOutput(part.number) }
                    try? FileManager.default.removeItem(at: output)
                    try FileManager.default.moveItem(at: partial, to: output)
                    let bytes = (try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    written.append(ClipPart(number: part.number, fileName: names[index], start: part.start, duration: length, bytes: bytes))
                    done = true
                } catch {
                    monitor.cancel()
                    try? FileManager.default.removeItem(at: partial)
                    if Task.isCancelled || error is CancellationError { throw CancellationError() }
                    clipLog.error("part \(part.number) with \(preset, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                    lastError = error
                }
            }
            guard done else { throw lastError ?? SplitError.badOutput(part.number) }
            progress(part.number, 1)
        }
        return written
    }
}
