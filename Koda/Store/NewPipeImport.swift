import Compression
import Foundation
import os
import SQLite3

/// One channel read out of an import file. A handle or vanity URL has no channel id yet:
/// `unresolvedPath` ("@name", "c/name", "user/name") is resolved over the network.
nonisolated struct ImportedChannel: Hashable, Sendable {
    var id: String?
    var name: String
    var avatar: String? = nil
    var unresolvedPath: String? = nil
}

/// Everything one picked file yielded.
nonisolated struct ImportedSubscriptions: Sendable {
    var channels: [ImportedChannel] = []
    /// Entries from services A! can't play (SoundCloud, PeerTube, BiliBili...), skipped.
    var foreignServiceEntries = 0
}

/// Reads the subscription lists people have on hand, as Koda for Android's `SubscriptionTransfer`:
/// - NewPipe / PipePipe / Tubular `subscriptions.json`
///   (`{"app_version":…,"subscriptions":[{"service_id":0,"url":…,"name":…}]}`, or a bare array);
/// - a NewPipe-family backup archive (`NewPipeData-*.zip`, the app's whole SQLite database), or
///   that database picked on its own;
/// - Google Takeout `subscriptions.csv` (`Channel Id,Channel Url,Channel Title`);
/// - OPML, from RSS readers and the old YouTube subscription manager.
/// The format is sniffed, not asked for.
nonisolated enum SubscriptionImport {
    /// NewPipe's service id for YouTube.
    static let youTubeService = 0
    /// A real export is a few MB; these only bound a hostile file.
    static let maxFileBytes = 256 * 1024 * 1024
    static let maxTextBytes = 16 * 1024 * 1024
    static let maxDatabaseBytes = 128 * 1024 * 1024

    private static let log = Logger(subsystem: "Koda", category: "SubscriptionImport")

    enum ImportError: LocalizedError {
        case tooLarge
        /// Another profile became active while the handles were resolved.
        case profileChanged
        var errorDescription: String? {
            switch self {
            case .tooLarge: String(localized: "That file is too large to be a subscriptions export.")
            case .profileChanged: String(localized: "The profile changed while importing, so no channels were followed. Import the file again.")
            }
        }
    }

    /// Reads whichever export the file at `url` is.
    static func read(contentsOf url: URL) throws -> ImportedSubscriptions {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size <= maxFileBytes else { throw ImportError.tooLarge }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        return try read(bytes)
    }

    static func read(_ bytes: Data) throws -> ImportedSubscriptions {
        if looksLikeZip(bytes) {
            guard let db = ZipArchive.firstEntry(in: bytes, where: { $0.lowercased().hasSuffix(".db") }, maxBytes: maxDatabaseBytes)
            else { return ImportedSubscriptions() }
            return readDatabase(db)
        }
        // Someone who unzipped the backup by hand and picked the database itself.
        if looksLikeSQLite(bytes) { return readDatabase(bytes) }
        guard bytes.count <= maxTextBytes else { throw ImportError.tooLarge }
        let text = String(decoding: bytes, as: UTF8.self)
        return ImportedSubscriptions(channels: parse(text), foreignServiceEntries: countForeignServiceEntries(text))
    }

    static func looksLikeZip(_ bytes: Data) -> Bool { bytes.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]) }
    static func looksLikeSQLite(_ bytes: Data) -> Bool { bytes.prefix(16) == Data("SQLite format 3\0".utf8) }

    /// Any of the text formats, by its first character.
    static func parse(_ text: String) -> [ImportedChannel] {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \n\r\t"))
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return parseNewPipeJSON(trimmed) }
        if trimmed.hasPrefix("<") { return parseOPML(trimmed) }
        return parseCSV(trimmed)
    }

    // MARK: NewPipe JSON

    private static func subscriptionArray(_ text: String) -> [Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return nil }
        if let array = root as? [Any] { return array }
        return (root as? [String: Any])?["subscriptions"] as? [Any]
    }

    private static func serviceId(_ object: [String: Any]) -> Int {
        (object["service_id"] as? NSNumber)?.intValue ?? youTubeService
    }

    static func parseNewPipeJSON(_ text: String) -> [ImportedChannel] {
        guard let array = subscriptionArray(text) else { return [] }
        return array.compactMap { item in
            guard let o = item as? [String: Any], serviceId(o) == youTubeService,
                  let url = (o["url"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) else { return nil }
            return fromURL(url, name: (o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    static func countForeignServiceEntries(_ text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF} \n\r\t"))
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["), let array = subscriptionArray(trimmed) else { return 0 }
        return array.count { ($0 as? [String: Any]).map { $0["service_id"] != nil && serviceId($0) != youTubeService } ?? false }
    }

    // MARK: Google Takeout CSV

    /// Columns are found by header (its casing has changed across Takeout revisions), falling back
    /// to Takeout's fixed order when there is no header at all.
    static func parseCSV(_ text: String) -> [ImportedChannel] {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard let first = lines.first else { return [] }
        let header = splitCSVLine(first).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        // A data row also says "channel" (in its URL): a header has no id or link in it.
        let hasHeader = header.contains { $0.contains("channel") }
            && !header.contains { ($0.hasPrefix("uc") && $0.count >= 20) || $0.contains("youtube.com") }
        var idIndex = header.firstIndex { $0.contains("id") } ?? -1
        var urlIndex = header.firstIndex { $0.contains("url") } ?? -1
        var nameIndex = header.firstIndex { $0.contains("title") || $0.contains("name") } ?? -1
        if !hasHeader { idIndex = 0; urlIndex = 1; nameIndex = 2 }
        return (hasHeader ? Array(lines.dropFirst()) : lines).compactMap { line in
            let cells = splitCSVLine(line)
            func cell(_ i: Int) -> String? {
                guard i >= 0, i < cells.count else { return nil }
                let v = cells[i].trimmingCharacters(in: .whitespaces)
                return v.isEmpty ? nil : v
            }
            let name = cell(nameIndex)
            if let id = cell(idIndex), id.hasPrefix("UC"), id.count >= 20 { return ImportedChannel(id: id, name: name ?? id) }
            guard let url = cell(urlIndex) else { return nil }
            return fromURL(url, name: name)
        }
    }

    /// One CSV row, with quoted cells and the `""` escape: channel titles often contain commas.
    static func splitCSVLine(_ line: String) -> [String] {
        var cells: [String] = [], current = "", quoted = false
        var chars = Array(line)[...]
        while let c = chars.popFirst() {
            if c == "\"" {
                if quoted, chars.first == "\"" { current.append("\""); chars.removeFirst() } else { quoted.toggle() }
            } else if c == ",", !quoted {
                cells.append(current); current = ""
            } else {
                current.append(c)
            }
        }
        cells.append(current)
        return cells
    }

    // MARK: OPML

    static func parseOPML(_ text: String) -> [ImportedChannel] {
        guard let outline = try? NSRegularExpression(pattern: "<outline\\s+([^>]*?)/?>", options: .caseInsensitive) else { return [] }
        let ns = text as NSString
        return outline.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            let attrs = ns.substring(with: match.range(at: 1))
            let name = attribute(attrs, "text") ?? attribute(attrs, "title")
            guard let url = attribute(attrs, "xmlUrl") ?? attribute(attrs, "htmlUrl") else { return nil }
            return fromURL(unescapeXML(url), name: name.map(unescapeXML))
        }
    }

    private static func attribute(_ attrs: String, _ name: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "\\b\(name)\\s*=\\s*\"([^\"]*)\"", options: .caseInsensitive),
              let m = re.firstMatch(in: attrs, range: NSRange(attrs.startIndex..., in: attrs)),
              let r = Range(m.range(at: 1), in: attrs) else { return nil }
        let value = String(attrs[r])
        return value.isEmpty ? nil : value
    }

    private static func unescapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: URL -> channel

    private static func firstGroup(_ pattern: String, in s: String, groups: Int = 1) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (1...groups).compactMap { Range(m.range(at: $0), in: s).map { String(s[$0]) } }
    }

    /// The UC id in `url` when it has one, else the handle or vanity path to resolve. Nil for
    /// anything that is not a channel reference.
    static func fromURL(_ url: String, name: String?) -> ImportedChannel? {
        var cleaned = url.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") { cleaned.removeLast() }
        guard !cleaned.isEmpty else { return nil }
        if let id = firstGroup("(?:channel/|channel_id=)(UC[\\w-]{20,})", in: cleaned)?.first {
            return ImportedChannel(id: id, name: name ?? id)
        }
        if firstGroup("^(UC[\\w-]{20,})$", in: cleaned) != nil { return ImportedChannel(id: cleaned, name: name ?? cleaned) }
        if let handle = firstGroup("youtube\\.com/@([\\w.\\-]+)", in: cleaned)?.first {
            return ImportedChannel(id: nil, name: name ?? "@" + handle, unresolvedPath: "@" + handle)
        }
        if let parts = firstGroup("youtube\\.com/(c|user)/([\\w.\\-]+)", in: cleaned, groups: 2), parts.count == 2 {
            return ImportedChannel(id: nil, name: name ?? parts[1], unresolvedPath: parts[0] + "/" + parts[1])
        }
        if cleaned.hasPrefix("@"), cleaned.count > 1, !cleaned.contains("/") {
            return ImportedChannel(id: nil, name: name ?? cleaned, unresolvedPath: cleaned)
        }
        return nil
    }

    // MARK: NewPipe database

    /// NewPipe's Room schema: `subscriptions(uid, service_id, url, name, avatar_url, …)`. Columns
    /// are found by name, all but `url` optional: the forks are not on the same revision. The
    /// database carries avatars, which the JSON export can't.
    static func readDatabase(_ bytes: Data) -> ImportedSubscriptions {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("subscriptions-import-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: scratch) }
        do { try bytes.write(to: scratch) } catch { return ImportedSubscriptions() }
        var db: OpaquePointer?
        guard sqlite3_open_v2(scratch.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            sqlite3_close(db)
            return ImportedSubscriptions()
        }
        defer { sqlite3_close(db) }

        var columns = Set<String>()
        var info: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA table_info(subscriptions)", -1, &info, nil) == SQLITE_OK {
            while sqlite3_step(info) == SQLITE_ROW {
                if let name = sqlite3_column_text(info, 1) { columns.insert(String(cString: name).lowercased()) }
            }
        }
        sqlite3_finalize(info)
        guard columns.contains("url") else {
            log.notice("No subscriptions table in that database")
            return ImportedSubscriptions()
        }
        let wanted = ["url", "service_id", "name", "avatar_url"].filter(columns.contains)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT \(wanted.joined(separator: ", ")) FROM subscriptions", -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            return ImportedSubscriptions()
        }
        defer { sqlite3_finalize(statement) }
        func text(_ column: String) -> String? {
            guard let i = wanted.firstIndex(of: column), let c = sqlite3_column_text(statement, Int32(i)) else { return nil }
            let s = String(cString: c)
            return s.isEmpty ? nil : s
        }
        var result = ImportedSubscriptions()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let i = wanted.firstIndex(of: "service_id"), sqlite3_column_type(statement, Int32(i)) != SQLITE_NULL,
               Int(sqlite3_column_int(statement, Int32(i))) != youTubeService {
                result.foreignServiceEntries += 1
                continue
            }
            guard let url = text("url"), var channel = fromURL(url, name: text("name")) else { continue }
            channel.avatar = text("avatar_url")
            result.channels.append(channel)
        }
        return result
    }
}

/// Just enough ZIP to take one file out of a NewPipe backup. Entries are found through the central
/// directory, since Java's `ZipOutputStream` writes deflated entries with their sizes after the
/// data. Entry names only choose the entry; nothing is written by name.
nonisolated enum ZipArchive {
    static func firstEntry(in zip: Data, where matches: (String) -> Bool, maxBytes: Int) -> Data? {
        let bytes = [UInt8](zip)
        func u16(_ o: Int) -> Int { o + 2 <= bytes.count ? Int(bytes[o]) | Int(bytes[o + 1]) << 8 : 0 }
        func u32(_ o: Int) -> Int { o + 4 <= bytes.count ? u16(o) | u16(o + 2) << 16 : 0 }
        // End of central directory: the last "PK\5\6" within the final 64 KB + 22 bytes.
        guard bytes.count >= 22 else { return nil }
        var eocd = -1
        var o = bytes.count - 22
        let floor = max(0, bytes.count - 22 - 65_535)
        while o >= floor {
            if bytes[o] == 0x50, bytes[o + 1] == 0x4B, bytes[o + 2] == 0x05, bytes[o + 3] == 0x06 { eocd = o; break }
            o -= 1
        }
        guard eocd >= 0 else { return nil }
        let count = u16(eocd + 10)
        var p = u32(eocd + 16)
        for _ in 0..<count {
            guard p + 46 <= bytes.count, u32(p) == 0x0201_4B50 else { return nil }
            let method = u16(p + 10)
            let compressed = u32(p + 20), size = u32(p + 24)
            let nameLength = u16(p + 28), extraLength = u16(p + 30), commentLength = u16(p + 32)
            let local = u32(p + 42)
            guard p + 46 + nameLength <= bytes.count else { return nil }
            let name = String(decoding: bytes[(p + 46)..<(p + 46 + nameLength)], as: UTF8.self)
            p += 46 + nameLength + extraLength + commentLength
            guard !name.hasSuffix("/"), matches((name as NSString).lastPathComponent) else { continue }
            guard size <= maxBytes, local + 30 <= bytes.count, u32(local) == 0x0403_4B50 else { return nil }
            let start = local + 30 + u16(local + 26) + u16(local + 28)
            guard start + compressed <= bytes.count else { return nil }
            let payload = bytes[start..<(start + compressed)]
            switch method {
            case 0: return Data(payload)
            case 8: return inflate(Array(payload), size: size)
            default: return nil
            }
        }
        return nil
    }

    /// Raw DEFLATE (Apple's `COMPRESSION_ZLIB` is RFC 1951 with no zlib header, as ZIP stores it).
    static func inflate(_ source: [UInt8], size: Int) -> Data? {
        guard size > 0 else { return Data() }
        var out = [UInt8](repeating: 0, count: size)
        let written = source.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                compression_decode_buffer(dst.baseAddress!, size, src.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? Data(out) : nil
    }
}

/// Following an imported list: read the file, resolve handles, follow on the device, then fetch
/// the missing pictures in the background.
@MainActor
enum SubscriptionImporter {
    struct Summary: Sendable, Equatable {
        var added = 0
        var existing = 0
        var foreign = 0
        var unresolved = 0
    }

    private static let log = Logger(subsystem: "Koda", category: "SubscriptionImport")

    /// Resolving a handle is one request each: an import full of them is bounded.
    static let maxResolved = 100

    static func run(_ url: URL, library: LibraryStore = .shared) async throws -> Summary {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        // The profile the list is for: the profiles stay switchable while handles resolve.
        let profile = library.profiles.activeId
        let file = try await Task.detached(priority: .userInitiated) { try SubscriptionImport.read(contentsOf: url) }.value
        var summary = Summary(foreign: file.foreignServiceEntries)
        var channels: [ChannelSummary] = []
        var resolved = 0
        for item in file.channels {
            if let id = item.id {
                channels.append(ChannelSummary(id: id, name: item.name, avatar: item.avatar))
            } else if let path = item.unresolvedPath, resolved < maxResolved, let id = await resolve(path) {
                resolved += 1
                channels.append(ChannelSummary(id: id, name: item.name, avatar: item.avatar))
            } else {
                summary.unresolved += 1
            }
        }
        guard library.profiles.activeId == profile else { throw SubscriptionImport.ImportError.profileChanged }
        let outcome = library.followOnDevice(channels)
        summary.added = outcome.added.count
        summary.existing = outcome.existing
        let needPictures = channels.filter { $0.avatar == nil && outcome.added.contains($0.id) }.map(\.id)
        if !needPictures.isEmpty { Task(priority: .utility) { await fillDetails(needPictures, library: library) } }
        return summary
    }

    /// "@name", "c/name" or "user/name" to a UC channel id.
    private static func resolve(_ path: String) async -> String? {
        let root = try? await InnerTube.shared.web("navigation/resolve_url", ["url": "https://www.youtube.com/\(path)"])
        guard let id = root?.path("endpoint.browseEndpoint.browseId").string, id.hasPrefix("UC") else { return nil }
        return id
    }

    /// Pictures (and names, where the file had none) for channels followed by an import, one
    /// channel at a time so a long list doesn't flood YouTube.
    private static func fillDetails(_ ids: [String], library: LibraryStore) async {
        for id in ids.prefix(300) {
            guard !Task.isCancelled else { return }
            guard let root = try? await InnerTube.shared.web("browse", ["browseId": id]) else { continue }
            let page = VideoAPI.parseChannel(root, channelId: id)
            library.updateFollowedChannel(id, name: page.name, avatar: page.avatar)
            try? await Task.sleep(for: .milliseconds(250))
        }
        log.info("Filled in \(ids.count) imported channels")
    }
}
