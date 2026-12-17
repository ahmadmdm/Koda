import Foundation
import Observation

/// Song downloads for offline playback. googlevideo paces open-ended requests to
/// the media bitrate, so files are fetched in bounded 4 MB ranges, as Koda does.
@MainActor
@Observable
final class DownloadManager {
    static let shared = DownloadManager()

    enum State: Equatable { case queued, downloading(Double), failed(String) }

    var active: [String: State] = [:]
    var pending: [Song] = []
    /// Each download's task, with a token so a finished task never clears a newer one for the same song.
    @ObservationIgnored private var tasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]

    static let directory: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    var library: LibraryStore { .shared }

    init() {
        // Partials left by a process that was killed mid-download: no task exists to remove them.
        Self.removeStalePartials()
    }

    /// Deletes `*.part` files from the downloads folder (and its older siblings, if any).
    private static func removeStalePartials() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension.lowercased() == "part" {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// A record whose file was removed (by the Files app, or iOS storage cleanup) is not a download:
    /// otherwise the song can never be downloaded again.
    func isDownloaded(_ id: String) -> Bool { localURL(for: id) != nil }

    func localURL(for id: String) -> URL? {
        guard let d = library.data.downloads.first(where: { $0.song.id == id }) else { return nil }
        let url = Self.directory.appendingPathComponent(d.fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func download(_ songs: [Song]) {
        // The profile asking: a switch before a download finishes must not list it in the other one.
        let profile = library.profiles.activeId
        for song in songs where !song.isLocal && !isDownloaded(song.id) && active[song.id] == nil {
            active[song.id] = .queued
            pending.append(song)
            let token = UUID()
            tasks[song.id] = (token, Task { await self.run(song, token: token, profile: profile) })
        }
    }

    func cancel(_ id: String) {
        tasks[id]?.task.cancel(); tasks[id] = nil
        active[id] = nil; pending.removeAll { $0.id == id }
    }

    /// `bySmartDownloads` is false for a removal the listener asked for: smart downloads then
    /// leaves that song alone instead of fetching it again.
    func delete(_ id: String, bySmartDownloads: Bool = false) {
        if !bySmartDownloads { SmartDownloads.shared.userRemoved(id) }
        if let d = library.data.downloads.first(where: { $0.song.id == id }), !library.downloadFileIsKeptByAnotherProfile(d.fileName) {
            try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(d.fileName))
        }
        library.data.downloads.removeAll { $0.song.id == id }
    }

    /// Removes several downloads at once (smart downloads turned off, or trimming its list). Whether
    /// another profile still lists a file is read once for all of them, off the main actor: `delete`
    /// decodes every other profile's whole library for each song, and thirty songs took seconds on
    /// the main thread.
    func delete(_ ids: Set<String>, bySmartDownloads: Bool) async {
        if !bySmartDownloads { for id in ids { SmartDownloads.shared.userRemoved(id) } }
        let removed = library.data.downloads.filter { ids.contains($0.song.id) }
        guard !removed.isEmpty else { return }
        library.data.downloads.removeAll { ids.contains($0.song.id) }
        let others = library.profiles.otherLibraryURLs(than: library.profiles.activeId)
        let keptElsewhere = await Task.detached(priority: .utility) { LibraryStore.downloadFileNames(listedIn: others) }.value
        // Nil: another profile's library can't be read now (locked), and may list any of them.
        guard let keptElsewhere else { return }
        // Listed again meanwhile (downloaded once more, or the library of a profile switched to): kept.
        let files = Self.filesToRemove(removed, keptElsewhere: keptElsewhere, listedNow: Set(library.data.downloads.map(\.fileName)))
        let directory = Self.directory
        await Task.detached(priority: .utility) {
            for name in files { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        }.value
    }

    /// The files of `removed` that nothing lists any more: not another profile, not the library now.
    nonisolated static func filesToRemove(_ removed: [DownloadedSong], keptElsewhere: Set<String>, listedNow: Set<String>) -> [String] {
        var seen = Set<String>()
        return removed.map(\.fileName).filter { !keptElsewhere.contains($0) && !listedNow.contains($0) && seen.insert($0).inserted }
    }

    func retry(_ song: Song) { active[song.id] = nil; pending.removeAll { $0.id == song.id }; download([song]) }

    var totalBytes: Int64 { library.data.downloads.reduce(0) { $0 + $1.bytes } }

    /// A finished file no profile could list (its profile was deleted meanwhile): nothing would
    /// ever show or remove it.
    static func removeUnlisted(_ fileName: String, library: LibraryStore) {
        guard !library.data.downloads.contains(where: { $0.fileName == fileName }),
              !library.downloadFileIsKeptByAnotherProfile(fileName) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(fileName))
    }

    private func run(_ song: Song, token: UUID, profile: UUID?) async {
        if await LosslessDownloads.handled(song, by: self, profile: profile) { if tasks[song.id]?.token == token { tasks[song.id] = nil }; return }
        let fileName = "\(song.id).m4a"
        let target = Self.directory.appendingPathComponent(fileName)
        do {
            let quality = UserDefaults.standard.string(forKey: "downloadQuality") ?? "high"
            let info = try await InnerTube.shared.player(videoId: song.id, purpose: .audioDownload)
            guard let url = quality == "saver" ? (info.lowAudioURL ?? info.audioURL) : info.audioURL else { throw InnerTubeError.noStream }
            let bytes = try await Self.fetchRanged(url, userAgent: InnerTube.userAgent(for: url), progress: { progress in
                Task { @MainActor in if self.active[song.id] != nil { self.active[song.id] = .downloading(progress) } }
            }, to: target)
            // Cancelled (or replaced by a newer download of this song) while the last bytes arrived.
            guard tasks[song.id]?.token == token, !Task.isCancelled else {
                // Remove an orphan file, but never the completed file of a newer download recorded
                // meanwhile (its task cleared itself, so `tasks` alone cannot tell the two apart),
                // nor the file another profile downloaded the same song into.
                if tasks[song.id] == nil, !library.data.downloads.contains(where: { $0.song.id == song.id }),
                   !library.downloadFileIsKeptByAnotherProfile(fileName) {
                    try? FileManager.default.removeItem(at: target)
                }
                return
            }
            var saved = song
            if saved.duration == nil, info.duration > 0 { saved.duration = Int(info.duration) }
            if !library.recordDownload(DownloadedSong(song: saved, fileName: fileName, bytes: bytes, date: .now), for: profile) {
                Self.removeUnlisted(fileName, library: library)
            }
            active[song.id] = nil
            pending.removeAll { $0.id == song.id }
        } catch {
            // A cancelled request throws URLError.cancelled rather than CancellationError.
            let cancelled = Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
            // A newer download of this song (after a cancel and a new start) owns its state now.
            guard tasks[song.id]?.token == token else { return }
            active[song.id] = cancelled ? nil : .failed(error.localizedDescription)
        }
        if tasks[song.id]?.token == token { tasks[song.id] = nil }
    }

    /// `@concurrent`: a plain nonisolated async function runs on its caller's actor (the main one
    /// here), and the 4 MB writes would block it. Each fetch writes its own partial file, removed on
    /// any failure, so a cancelled fetch never deletes the file of a newer one for the same target.
    @concurrent nonisolated static func fetchRanged(_ url: URL, userAgent: String = InnerTube.visionUA, customSource: Bool = false,
                                                   progress: @Sendable @escaping (Double) -> Void, to target: URL) async throws -> Int64 {
        let policy = customSource ? MediaNetwork.custom : MediaNetwork.youtube
        guard policy.allows(url) else { throw URLError(.unsupportedURL) }
        let session = customSource ? LosslessFetcher.session : MediaNetwork.session
        let partial = target.appendingPathExtension("\(UUID().uuidString).part")
        FileManager.default.createFile(atPath: partial.path, contents: nil)
        do {
            return try await fetchRanged(url, session: session, userAgent: userAgent, progress: progress, partial: partial, to: target)
        } catch {
            try? FileManager.default.removeItem(at: partial)
            throw error
        }
    }

    @concurrent nonisolated private static func fetchRanged(_ url: URL, session: URLSession, userAgent: String, progress: @Sendable @escaping (Double) -> Void,
                                                            partial: URL, to target: URL) async throws -> Int64 {
        let handle = try FileHandle(forWritingTo: partial)
        defer { try? handle.close() }
        let chunk: Int64 = 4 * 1024 * 1024
        var offset: Int64 = 0
        var total: Int64? = nil
        repeat {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            // A compressed body would not match Content-Range's byte counts.
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("bytes=\(offset)-\(offset + chunk - 1)", forHTTPHeaderField: "Range")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 206 || http.statusCode == 200 else {
                throw InnerTubeError.http((response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            // A server that ignores Range for a later chunk would append the whole file again.
            guard !(http.statusCode == 200 && offset > 0) else { throw InnerTubeError.http(200) }
            if total == nil, let range = http.value(forHTTPHeaderField: "Content-Range"), let size = range.split(separator: "/").last.flatMap({ Int64($0) }) {
                total = size
            }
            // A short or empty body before the length the server promised is a broken download, not the end.
            if data.isEmpty {
                if offset == 0 || (total.map { offset < $0 } ?? false) { throw InnerTubeError.http(http.statusCode) }
                break
            }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            if http.statusCode == 200 { total = offset }
            progress(Double(offset) / Double(max(total ?? offset, 1)))
            // No Content-Range to go by: a full chunk means there may be more.
            if total == nil, Int64(data.count) < chunk { total = offset }
        } while offset < (total ?? .max)
        if let total, offset < total { throw InnerTubeError.http(206) }
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: partial, to: target)
        return offset
    }
}
