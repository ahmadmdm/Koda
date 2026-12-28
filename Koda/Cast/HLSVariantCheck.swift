import Foundation

/// Finds the renditions of a YouTube HLS master playlist that don't exist yet.
///
/// A freshly uploaded video can list H.264 variants (and an audio track) whose playlists still answer
/// HTTP 404 while YouTube finishes processing them; only some qualities (e.g. 720p, the VP9 ones) are
/// ready. AVPlayer picks one of the missing H.264 variants, stalls on the 404 and never tries another,
/// so the watch page spins or fails. The fix is to check the playlists first and hand AVPlayer a master
/// without the missing ones (through the loopback proxy, which serves the filtered copy).
nonisolated enum HLSVariantCheck {
    /// The playlist's lines. CRLF counts as one break: split on every newline character it would
    /// leave an empty line after each `#EXT-X-STREAM-INF`, read as the variant's URI (the master itself).
    static func lines(of playlist: String) -> [String] {
        playlist.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
    }

    /// The absolute URIs of the master's variant and rendition playlists.
    static func playlistURIs(in master: String, base: URL) -> [URL] {
        var result: [URL] = []
        let lines = Self.lines(of: master).map { $0.trimmingCharacters(in: .whitespaces) }
        for (i, line) in lines.enumerated() {
            if line.hasPrefix("#EXT-X-STREAM-INF:"), i + 1 < lines.count, !lines[i + 1].hasPrefix("#"),
               let url = URL(string: lines[i + 1], relativeTo: base)?.absoluteURL {
                result.append(url)
            } else if line.hasPrefix("#EXT-X-MEDIA:") || line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:"),
                      let uri = HLSPlaylistRewriter.attributes(of: line)["URI"],
                      let url = URL(string: uri, relativeTo: base)?.absoluteURL {
                result.append(url)
            }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.absoluteString).inserted }
    }

    /// The playlists that answer 404/410 (missing). Anything else — 200, a timeout, a 403 — counts
    /// as present, so a flaky network never strips a working stream.
    static func missing(in master: String, base: URL, session: URLSession = MediaNetwork.session, timeout: TimeInterval = 4) async -> Set<String> {
        let uris = playlistURIs(in: master, base: base)
        guard !uris.isEmpty else { return [] }
        return await withTaskGroup(of: String?.self) { group in
            for url in uris {
                group.addTask {
                    guard MediaNetwork.isYouTube(url) else { return url.absoluteString }
                    var request = URLRequest(url: url, timeoutInterval: timeout)
                    request.setValue(InnerTube.userAgent(for: url), forHTTPHeaderField: "User-Agent")
                    guard let (_, response) = try? await session.data(for: request),
                          let status = (response as? HTTPURLResponse)?.statusCode else { return nil }
                    return status == 404 || status == 410 ? url.absoluteString : nil
                }
            }
            var missing = Set<String>()
            for await uri in group { if let uri { missing.insert(uri) } }
            return missing
        }
    }

    struct Result: Sendable {
        /// Absolute URIs of the playlists that answered 404/410.
        var missing: Set<String>
        /// At least one variant whose own playlist and audio track (if it names a group) exist.
        var playable: Bool
        /// False when the master itself couldn't be read: nothing was really checked.
        var verified = true
    }

    /// Fetches the master and checks it. When the master can't be read the stream counts as
    /// playable with nothing missing, so the normal path runs and reports whatever is wrong.
    static func check(master url: URL, session: URLSession = MediaNetwork.session) async -> Result {
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.setValue(InnerTube.userAgent(for: url), forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8), HLSPlaylistRewriter.isMasterPlaylist(text)
        else { return Result(missing: [], playable: true, verified: false) }
        let base = http.url ?? url
        let missing = await missing(in: text, base: base, session: session)
        return Result(missing: missing, playable: hasPlayableVariant(text, base: base, missing: missing))
    }

    static func missing(master url: URL, session: URLSession = MediaNetwork.session) async -> Set<String> {
        await check(master: url, session: session).missing
    }

    /// Whether filtering out `missing` leaves at least one variant.
    static func hasPlayableVariant(_ master: String, base: URL, missing: Set<String>) -> Bool {
        guard !missing.isEmpty else { return true }
        let filtered = removingMissing(master, base: base, missing: missing)
        // removingMissing returns the master unchanged when nothing would be left.
        return filtered != master || !playlistURIs(in: master, base: base).contains { missing.contains($0.absoluteString) }
    }

    /// The master without the missing playlists: a variant whose own URI is missing goes, a rendition
    /// whose URI is missing goes, and a variant whose audio group lost every rendition goes too.
    /// When nothing playable would be left, the master is returned unchanged.
    static func removingMissing(_ master: String, base: URL, missing: Set<String>) -> String {
        guard !missing.isEmpty else { return master }
        let lines = Self.lines(of: master)
        func absolute(_ uri: String) -> String { URL(string: uri, relativeTo: base)?.absoluteURL.absoluteString ?? uri }

        // Audio (and other) groups that keep at least one rendition.
        var groupsWithRenditions = Set<String>(), keptGroups = Set<String>()
        for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
            let a = HLSPlaylistRewriter.attributes(of: line)
            guard let group = a["GROUP-ID"] else { continue }
            groupsWithRenditions.insert(group)
            if let uri = a["URI"], missing.contains(absolute(uri)) { continue }
            keptGroups.insert(group)
        }

        var out: [String] = []
        var variantsKept = 0
        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#EXT-X-STREAM-INF:") {
                let next = i + 1 < lines.count ? lines[i + 1].trimmingCharacters(in: .whitespaces) : ""
                let a = HLSPlaylistRewriter.attributes(of: trimmed)
                let audioGone = a["AUDIO"].map { groupsWithRenditions.contains($0) && !keptGroups.contains($0) } ?? false
                if missing.contains(absolute(next)) || audioGone {
                    i += 2
                    continue
                }
                out.append(line)
                if i + 1 < lines.count { out.append(lines[i + 1]) }
                variantsKept += 1
                i += 2
                continue
            }
            if trimmed.hasPrefix("#EXT-X-MEDIA:") || trimmed.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:"),
               let uri = HLSPlaylistRewriter.attributes(of: trimmed)["URI"], missing.contains(absolute(uri)) {
                i += 1
                continue
            }
            out.append(line)
            i += 1
        }
        return variantsKept > 0 ? out.joined(separator: "\n") : master
    }
}

nonisolated extension HLSVariantCheck {
    /// Long fragmented MP4 files can stall in AVPlayer even after a successful HTTP range request.
    /// Use the master's default audio playlist, never a video variant or an arbitrary dub.
    static func defaultAudio(in text: String, base: URL) -> URL? {
        for line in lines(of: text) where line.hasPrefix("#EXT-X-MEDIA:") {
            let attributes = HLSPlaylistRewriter.attributes(of: line)
            guard attributes["TYPE"] == "AUDIO", attributes["DEFAULT"] == "YES",
                  let uri = attributes["URI"], !uri.isEmpty,
                  let url = URL(string: uri, relativeTo: base)?.absoluteURL,
                  url != base, MediaNetwork.isYouTube(url) else { continue }
            return url
        }
        return nil
    }

    static func audioPlaybackURL(_ info: StreamInfo, low: Bool, preferSegments: Bool) async -> URL? {
        let fallback = (low ? info.lowAudioURL : nil) ?? info.audioURL ?? info.hlsURL
        guard preferSegments, !low, !info.isLive, info.duration >= 1800,
              let master = info.hlsURL, MediaNetwork.isYouTube(master) else { return fallback }
        var request = URLRequest(url: master, timeoutInterval: 4)
        request.setValue(InnerTube.userAgent(for: master), forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await MediaNetwork.session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let base = response.url, MediaNetwork.isYouTube(base),
              let text = String(data: data, encoding: .utf8) else { return fallback }
        return defaultAudio(in: text, base: base) ?? fallback
    }
}
