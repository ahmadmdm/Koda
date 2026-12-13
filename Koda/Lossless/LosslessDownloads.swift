import os
import Foundation

/// Lossless downloads: the song saved as FLAC (or ALAC in `.m4a`) from the listener's servers,
/// beside the other downloads (port of the lossless branch of upstream `DownloadRepository.kt`).
///
/// `DownloadManager.run` asks `handled(_:by:)` first. False means "not mine": lossless downloads
/// are off, or no server has the song and the listener chose to save it from YouTube instead, and
/// the normal YouTube download goes ahead exactly as before.
@MainActor
enum LosslessDownloads {
    private static let infoKey = "lossless.downloadInfo"

    /// What each lossless download holds, by song id, for the pill in Downloads.
    static func info(for songId: String) -> LosslessAudioInfo? { infos()[songId] }

    /// Whether `songId`'s download is a lossless one.
    static func isLossless(_ songId: String) -> Bool {
        guard let file = DownloadManager.shared.localURL(for: songId) else { return false }
        return file.pathExtension.lowercased() == "flac" || infos()[songId] != nil
    }

    private static func infos() -> [String: LosslessAudioInfo] {
        UserDefaults.standard.data(forKey: infoKey).flatMap { try? JSONDecoder().decode([String: LosslessAudioInfo].self, from: $0) } ?? [:]
    }

    private static func save(_ info: LosslessAudioInfo?, for songId: String) {
        var all = infos()
        all[songId] = info
        // Only songs still downloaded are worth remembering: by any profile (the files are shared),
        // not only the active one, whose list would drop the other profiles' lossless downloads.
        all = all.filter { $0.key == songId || isOnDisk($0.key) }
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: infoKey)
    }

    private static func isOnDisk(_ songId: String) -> Bool {
        ["flac", "m4a"].contains { FileManager.default.fileExists(atPath: DownloadManager.directory.appendingPathComponent("\(songId).\($0)").path) }
    }

    /// Downloads `song` from a lossless server into the downloads folder and records it in the
    /// library of `profile`, the one that asked. True when it took care of the song (saved, failed
    /// without a fallback, or cancelled).
    static func handled(_ song: Song, by manager: DownloadManager, profile: UUID?) async -> Bool {
        let config = LosslessSettings.shared.read()
        guard config.offersDownloads, !song.isLocal else { return false }
        let quality = config.downloadQuality
        let directory = DownloadManager.directory
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("lossless-downloads", isDirectory: true)
        let progress: @Sendable (Double) -> Void = { value in
            Task { @MainActor in if manager.active[song.id] != nil { manager.active[song.id] = .downloading(value) } }
        }
        do {
            let fetched: LosslessAudioFile
            if let kept = LosslessKeptCache.shared.file(for: song.id, quality: quality) {
                // Played before: a copy, not a transfer.
                try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                let copy = staging.appendingPathComponent("\(UUID().uuidString).\(kept.pathExtension)")
                try FileManager.default.copyItem(at: kept, to: copy)
                fetched = LosslessAudioFile(url: copy, fileExtension: kept.pathExtension,
                                            info: kept.pathExtension == "flac" ? LosslessAudioFiles.readFlacInfo(copy) : nil)
            } else {
                let chain = LosslessServerChain.forSong(config: config, title: song.title, artist: song.artist,
                                                        durationMs: (song.duration ?? 0) * 1000, quality: quality)
                guard let hit = await chain.resolve(budget: .seconds(30)), let source = hit.source else {
                    if Task.isCancelled { return true }
                    if config.downloadFallback { return false }
                    manager.active[song.id] = .failed(String(localized: "Not on any of your servers"))
                    return true
                }
                fetched = try await LosslessFetcher.fetch(source, into: staging, progress: progress)
            }
            guard !Task.isCancelled, manager.active[song.id] != nil else {
                try? FileManager.default.removeItem(at: fetched.url)
                return true
            }
            let fileName = "\(song.id).\(fetched.fileExtension)"
            let target = directory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: fetched.url, to: target)
            let bytes = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? Int64) ?? 0
            let library = LibraryStore.shared
            if !library.recordDownload(DownloadedSong(song: song, fileName: fileName, bytes: bytes, date: .now), for: profile) {
                DownloadManager.removeUnlisted(fileName, library: library)
            }
            save(fetched.info ?? LosslessAudioInfo(sampleRate: 0, bitsPerSample: 0, channels: 0), for: song.id)
            manager.active[song.id] = nil
            manager.pending.removeAll { $0.id == song.id }
            return true
        } catch {
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            if cancelled { return true }
            losslessLog.error("lossless download \(song.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            if config.downloadFallback { return false }
            manager.active[song.id] = .failed(error.localizedDescription)
            return true
        }
    }
}
