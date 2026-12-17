import AVFoundation
import Darwin
import Foundation
import os

/// A small, privacy-safe diagnostics log: one line per event, kept on the device in
/// Application Support/Diagnostics/app-log.txt (the last 2 MB, at most 7 days) and mirrored to the
/// unified log. It leaves the device only when the user shares it from Settings › Diagnostics.
///
/// Every message goes through `redact` before it is stored or logged: URLs keep only their host and
/// first path components (no query strings, no signatures, no IPs), and cookies, auth headers,
/// token-like parameters and email addresses are replaced. Callers still must not log account
/// names or titles; ids of videos and songs are fine.
nonisolated enum AppLog {
    enum Category: String, Sendable, CaseIterable {
        case app, video, music, player, browse, network, crash
    }

    /// Records one event. The caller only hands the text over: redacting it (half a dozen regular
    /// expressions, ~35 µs) and writing it happen on the log's own queue, in order.
    static func event(_ category: Category, _ message: String) {
        AppLogStore.shared.append(category: category.rawValue, date: Date()) {
            let clean = redact(message)
            loggers[category]?.log("\(clean, privacy: .public)")
            return clean
        }
    }

    /// An event with the error's domain, code, HTTP status and host (never its full URL).
    static func error(_ category: Category, _ message: String, _ error: (any Error)?) {
        event(category, error.map { "\(message): \(describe($0))" } ?? message)
    }

    /// Writes the launch line (version, build, iOS, device, locale).
    static func launch() {
        event(.app, "launch · " + deviceSummary)
    }

    /// The host of a URL, for messages: "rr3---sn-xyz.googlevideo.com", "127.0.0.1", "file".
    static func host(_ url: URL?) -> String {
        guard let url else { return "-" }
        if url.isFileURL { return "file" }
        return url.host() ?? "-"
    }

    /// The InnerTube client a googlevideo URL is bound to (its `c=`), e.g. "IOS", or "-".
    static func client(of url: URL) -> String {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "c" }?.value ?? "-"
    }

    // MARK: Errors

    /// "NSURLErrorDomain -1001 host=… ← …" with up to three underlying errors, and "HTTP 403" for
    /// InnerTube's HTTP errors. Free text that comes with an error is redacted and shortened.
    static func describe(_ error: any Error) -> String {
        if let inner = error as? InnerTubeError {
            switch inner {
            case .http(let code): return "HTTP \(code)"
            case .unplayable(let reason): return "unplayable: " + String(reason.prefix(120)).replacingOccurrences(of: "\n", with: " ")
            case .noStream: return "noStream"
            case .empty: return "empty"
            }
        }
        var parts: [String] = []
        var current: NSError? = error as NSError
        var depth = 0
        while let ns = current, depth < 4 {
            var part = "\(ns.domain) \(ns.code)"
            if let failing = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
                part += " host=\(host(failing))"
            }
            if let status = ns.userInfo["HTTPStatusCode"] as? Int ?? ns.userInfo["NSHTTPStatusCode"] as? Int {
                part += " HTTP \(status)"
            }
            parts.append(part)
            current = ns.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return parts.joined(separator: " ← ")
    }

    /// The failure of an AVPlayerItem: its error chain, and the last entry of its error log (the
    /// HTTP status of a refused segment, e.g. "-12938 HTTP 404", and the host it came from).
    @MainActor static func playerItemFailed(_ category: Category, _ context: String, item: AVPlayerItem) {
        var message = context
        if let error = item.error { message += ": " + describe(error) }
        if let last = item.errorLog()?.events.last {
            message += " | log \(last.errorDomain) \(last.errorStatusCode)"
            if let comment = last.errorComment { message += " \"\(comment.prefix(80))\"" }
            if let uri = last.uri { message += " host=\(host(URL(string: uri)))" }
        }
        event(category, message)
    }

    // MARK: Redaction

    /// Makes a message safe to keep and share. See the type's comment.
    static func redact(_ text: String) -> String {
        var s = text.replacingOccurrences(of: "\r\n", with: " ⏎ ").replacingOccurrences(of: "\n", with: " ⏎ ")
        // Whole headers: everything after "Cookie:" / "Authorization:" goes.
        s = headerPattern.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1: <redacted>")
        // URLs keep their scheme, host and first path components.
        s = replace(urlPattern, in: s) { sanitizeURL($0) }
        // Cookie pairs and token-like parameters outside a URL.
        s = cookiePattern.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1=<redacted>")
        s = paramPattern.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1=<redacted>")
        s = bearerPattern.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "Bearer <redacted>")
        s = emailPattern.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "<email>")
        if s.count > 600 { s = String(s.prefix(600)) + "…" }
        return s
    }

    /// "https://host/a/b/…?…": the scheme, host and port, at most three short path components; the
    /// rest of the path (googlevideo puts the signature, expiry and the viewer's IP there) and the
    /// whole query are dropped. Files keep only their extension.
    static func sanitizeURL(_ text: String) -> String {
        guard let components = URLComponents(string: text), let scheme = components.scheme else { return "<url>" }
        if scheme == "file" {
            let ext = (components.path as NSString).pathExtension
            return ext.isEmpty ? "file:…" : "file:….\(ext)"
        }
        guard let host = components.host else { return "\(scheme):…" }
        var out = "\(scheme)://\(host)"
        if let port = components.port { out += ":\(port)" }
        let path = components.path.split(separator: "/", omittingEmptySubsequences: true)
        var kept = 0
        for part in path.prefix(3) {
            guard part.count <= 32, !part.contains("@"), !part.contains("="), !part.contains(";") else { break }
            out += "/" + part
            kept += 1
        }
        if path.count > kept { out += "/…" }
        if components.percentEncodedQuery != nil || components.percentEncodedFragment != nil { out += "?…" }
        return out
    }

    private static func replace(_ regex: NSRegularExpression, in s: String, with transform: (String) -> String) -> String {
        let ns = s as NSString
        var out = ""
        var last = 0
        for match in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: match.range.location - last))
            out += transform(ns.substring(with: match.range))
            last = match.range.location + match.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    private static let headerPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(set-cookie|cookie|authorization|x-goog-visitor-id|x-goog-authuser)\b\s*[:=].*"#)
    private static let urlPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:https?|wss?|file)://[^\s"'<>\]\)]+"#)
    private static let cookiePattern = try! NSRegularExpression(
        pattern: #"(?i)\b(__Secure-[\w-]+|__Host-[\w-]+|SAPISID|APISID|SSID|HSID|SID|SIDCC|LOGIN_INFO|VISITOR_INFO1_LIVE|VISITOR_PRIVACY_METADATA|YSC|PREF|visitorData)=[^;\s,]+"#)
    private static let paramPattern = try! NSRegularExpression(
        pattern: #"(?i)(?<![\w-])(k|t|g|n|key|apikey|api_key|token|access_token|refresh_token|id_token|sig|lsig|signature|auth|pot|ip|password|secret|cpn|ei)=[^&\s"';,]+"#)
    private static let bearerPattern = try! NSRegularExpression(pattern: #"(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+"#)
    private static let emailPattern = try! NSRegularExpression(
        pattern: #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#, options: .caseInsensitive)

    private static let loggers: [Category: Logger] = Dictionary(uniqueKeysWithValues: Category.allCases.map {
        ($0, Logger(subsystem: "com.koda.ios", category: "log.\($0.rawValue)"))
    })

    // MARK: Device

    /// "A! 5.4 (512) · iOS 27.2.0 · iPhone17,1 · ar_SA [ar-SA] · Asia/Riyadh"
    static var deviceSummary: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let language = Locale.preferredLanguages.first ?? "-"
        return "A! \(version) (\(build)) · iOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) · \(deviceModel) · \(Locale.current.identifier) [\(language)] · \(TimeZone.current.identifier)"
    }

    /// The hardware identifier ("iPhone17,1"), or the simulated one in the simulator.
    static var deviceModel: String {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return simulated + " (sim)" }
        var size = 0
        sysctlbyname("hw.machine", nil, &size, nil, 0)
        guard size > 0 else { return "?" }
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.machine", &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// The file behind `AppLog`: appends on its own serial queue, trims to `maxBytes` (to three
/// quarters of it, so it doesn't rewrite on every line) and drops lines older than `maxAge` at the
/// first write of each launch.
nonisolated final class AppLogStore: @unchecked Sendable {
    static let shared = AppLogStore(
        url: URL.applicationSupportDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory).appending(path: "app-log.txt"))

    let url: URL
    let maxBytes: Int
    let maxAge: TimeInterval

    private let queue = DispatchQueue(label: "com.koda.applog", qos: .utility)
    // Only touched on `queue`.
    private var handle: FileHandle?
    private var size = 0
    private let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    init(url: URL, maxBytes: Int = 2_000_000, maxAge: TimeInterval = 7 * 86_400) {
        self.url = url
        self.maxBytes = maxBytes
        self.maxAge = maxAge
    }

    func append(category: String, message: String, date: Date = Date()) {
        append(category: category, date: date) { message }
    }

    /// `message` is made on the queue, so costly work on the text (redaction) stays off the caller.
    func append(category: String, date: Date, message: @escaping @Sendable () -> String) {
        queue.async { [self] in
            write(Data("\(stamp.string(from: date)) [\(category)] \(message())\n".utf8), now: date)
        }
    }

    /// The last `count` lines, oldest first.
    func lines(last count: Int) -> [String] {
        Self.lastLines(read(), count)
    }

    /// The whole log, after a header naming this device and app version.
    func export() -> String {
        exportText(read())
    }

    /// `lines(last:)` and `export()` from one read of the file (the Diagnostics screen wants both).
    func linesAndExport(last count: Int) -> (lines: [String], export: String) {
        let text = read()
        return (Self.lastLines(text, count), exportText(text))
    }

    private func read() -> String {
        queue.sync { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    }

    private static func lastLines(_ text: String, _ count: Int) -> [String] {
        Array(text.split(separator: "\n", omittingEmptySubsequences: true).suffix(count).map(String.init))
    }

    private func exportText(_ body: String) -> String {
        "A! diagnostics log · exported \(stamp.string(from: Date())) UTC\n\(AppLog.deviceSummary)\n\n" + body
    }

    func clear() {
        queue.sync {
            try? handle?.close()
            handle = nil
            try? FileManager.default.removeItem(at: url)
            size = 0
        }
    }

    /// Waits for the lines appended so far (tests).
    func flush() { queue.sync {} }

    var byteCount: Int { queue.sync { size } }

    // MARK: On the queue

    private func write(_ data: Data, now: Date) {
        if handle == nil { open(now: now) }
        if size + data.count > maxBytes { rewrite(now: now, extra: data.count) }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            size += data.count
        } catch {
            try? handle.close()
            self.handle = nil
        }
    }

    private func open(now: Date) {
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path(percentEncoded: false)) {
            fm.createFile(atPath: url.path(percentEncoded: false), contents: nil,
                          attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
        guard let h = try? FileHandle(forUpdating: url) else { return }
        handle = h
        size = Int((try? h.seekToEnd()) ?? 0)
        // Once per launch: lines past their age go even when the file is small.
        rewrite(now: now, extra: 0)
    }

    /// Rewrites the file with what `trimmed` keeps.
    private func rewrite(now: Date, extra: Int) {
        guard let data = try? Data(contentsOf: url) else { return }
        let text = String(decoding: data, as: UTF8.self)
        let kept = Self.trimmed(text, budget: max(0, maxBytes * 3 / 4 - extra), cutoff: stamp.string(from: now.addingTimeInterval(-maxAge)))
        guard kept.utf8.count != data.count else { return }
        try? handle?.close()
        handle = nil
        try? Data(kept.utf8).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        guard let h = try? FileHandle(forUpdating: url) else { size = 0; return }
        handle = h
        size = Int((try? h.seekToEnd()) ?? 0)
    }

    /// Lines newer than `cutoff` (compared as text: the stamps sort as text), then the newest that
    /// fit in `budget` bytes. Keeps whole lines only.
    static func trimmed(_ text: String, budget: Int, cutoff: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var keptReversed: [Substring] = []
        var bytes = 0
        for line in lines.reversed() {
            if line.prefix(cutoff.count) < cutoff { break }
            let cost = line.utf8.count + 1
            if bytes + cost > budget { break }
            bytes += cost
            keptReversed.append(line)
        }
        return keptReversed.reversed().map { $0 + "\n" }.joined()
    }
}
