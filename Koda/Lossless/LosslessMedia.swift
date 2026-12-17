import os
import Foundation

/// Fetches what a lossless server handed out into one file on this device: a single file as it
/// is, or a DASH manifest's segments joined into one fragmented MP4, then made into a FLAC (or an
/// `.m4a` for ALAC) by `LosslessAudioFiles`. Used by downloads and by the kept-songs cache.
nonisolated enum LosslessFetcher {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSession(configuration: config, delegate: MediaNetwork.custom, delegateQueue: nil)
    }()

    @concurrent static func fetch(_ source: LosslessSource, into directory: URL,
                                  progress: @Sendable @escaping (Double) -> Void = { _ in }) async throws -> LosslessAudioFile {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let raw = directory.appendingPathComponent("koda_lossless_\(UUID().uuidString).bin")
        do {
            switch source {
            case .file(let url):
                _ = try await DownloadManager.fetchRanged(url, userAgent: LosslessClient.userAgent, customSource: true, progress: progress, to: raw)
            case .dash(let url, let manifest):
                let segments = try DashManifest.parse(manifest, manifestURL: url)
                try await join(segments, to: raw, progress: progress)
            }
            return try LosslessAudioFiles.finish(raw, in: directory)
        } catch {
            try? FileManager.default.removeItem(at: raw)
            throw error
        }
    }

    /// The init segment and every media segment, end to end: one playable fragmented MP4.
    private static func join(_ segments: DashSegments, to target: URL, progress: @Sendable (Double) -> Void) async throws {
        FileManager.default.createFile(atPath: target.path, contents: nil)
        let handle = try FileHandle(forWritingTo: target)
        defer { try? handle.close() }
        let urls = (segments.initURL.map { [$0] } ?? []) + segments.mediaURLs
        for (index, url) in urls.enumerated() {
            try Task.checkCancellation()
            var request = URLRequest(url: url)
            request.setValue(LosslessClient.userAgent, forHTTPHeaderField: "User-Agent")
            var lastError: Error?
            var data: Data?
            // A segment that fails once is asked for again before the whole download is given up.
            for _ in 0..<3 where data == nil {
                do {
                    let (body, response) = try await session.data(for: request)
                    let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard (200..<300).contains(code), !body.isEmpty else { throw LosslessError.http(code) }
                    data = body
                } catch {
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                    lastError = error
                }
            }
            guard let data else { throw lastError ?? LosslessError.http(0) }
            try handle.write(contentsOf: data)
            progress(Double(index + 1) / Double(urls.count))
        }
    }
}

/// Where a lossless song being played came from, for the quality sheet's Source line.
nonisolated enum LosslessOrigin: Sendable { case server, kept }

nonisolated struct LosslessOriginInfo: Sendable {
    let origin: LosslessOrigin
    let serverId: String?
    /// The name at the time, so the sheet still says it after a rename or removal.
    let serverName: String?
}

/// Played lossless songs, kept so they are never fetched twice (the iOS side of upstream
/// `LosslessCache.kt`).
///
/// AVPlayer can't write its stream into a cache of ours, so a song that starts playing from a
/// server is also fetched into `Caches/Lossless/<quality>/` in the background, and a song found
/// whole here plays from disk: no server, no network. The least recently played make room when the
/// listener's limit is reached. Caches, so iOS may also clear it under storage pressure.
nonisolated final class LosslessKeptCache: @unchecked Sendable {
    static let shared = LosslessKeptCache()

    let root: URL
    private let lock = NSLock()
    private var running: [String: Task<Void, Never>] = [:]

    init(root: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Lossless", isDirectory: true)) {
        self.root = root
        // A fetch cut off by the process ending leaves a whole song in `partial`, which `trim`
        // doesn't count and nothing else removes. None of this instance's fetches has begun yet.
        for quality in LosslessQuality.allCases {
            try? FileManager.default.removeItem(at: directory(quality).appendingPathComponent("partial", isDirectory: true))
        }
    }

    private func directory(_ quality: LosslessQuality) -> URL { root.appendingPathComponent(quality.rawValue, isDirectory: true) }

    private static func fileStem(_ songId: String) -> String {
        songId.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
    }

    /// The kept file for `songId` at `quality`, touched so it counts as recently played.
    func file(for songId: String, quality: LosslessQuality) -> URL? {
        let stem = Self.fileStem(songId)
        for ext in ["flac", "m4a"] {
            let url = directory(quality).appendingPathComponent("\(stem).\(ext)")
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                return url
            }
        }
        return nil
    }

    /// Fetches `source` into the cache in the background, once per song at a time.
    func keep(_ songId: String, quality: LosslessQuality, source: LosslessSource, limit: Int64) {
        let key = "\(quality.rawValue)|\(songId)"
        lock.withLock {
            guard running[key] == nil else { return }
            running[key] = Task.detached(priority: .utility) { [self] in
                defer { _ = lock.withLock { running.removeValue(forKey: key) } }
                guard file(for: songId, quality: quality) == nil else { return }
                let dir = directory(quality)
                do {
                    let fetched = try await LosslessFetcher.fetch(source, into: dir.appendingPathComponent("partial", isDirectory: true))
                    let target = dir.appendingPathComponent("\(Self.fileStem(songId)).\(fetched.fileExtension)")
                    try? FileManager.default.removeItem(at: target)
                    try FileManager.default.moveItem(at: fetched.url, to: target)
                    trim(to: limit)
                } catch {
                    losslessLog.info("keeping \(songId, privacy: .public) failed: \(String(describing: type(of: error)), privacy: .public)")
                }
            }
        }
    }

    /// Bytes the kept songs take.
    func size() -> Int64 { files().reduce(0) { $0 + $1.size } }

    func clear() {
        lock.withLock {
            for task in running.values { task.cancel() }
            running.removeAll()
        }
        try? FileManager.default.removeItem(at: root)
    }

    /// Removes the least recently played until the rest fit in `limit`.
    func trim(to limit: Int64) {
        var all = files().sorted { $0.date < $1.date }
        var total = all.reduce(0) { $0 + $1.size }
        while total > limit, !all.isEmpty {
            let oldest = all.removeFirst()
            try? FileManager.default.removeItem(at: oldest.url)
            total -= oldest.size
        }
    }

    private func files() -> [(url: URL, size: Int64, date: Date)] {
        LosslessQuality.allCases.flatMap { quality -> [(url: URL, size: Int64, date: Date)] in
            let urls = (try? FileManager.default.contentsOfDirectory(at: directory(quality), includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
            return urls.compactMap { url in
                guard ["flac", "m4a"].contains(url.pathExtension),
                      let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
                return (url, Int64(values.fileSize ?? 0), values.contentModificationDate ?? .distantPast)
            }
        }
    }
}
