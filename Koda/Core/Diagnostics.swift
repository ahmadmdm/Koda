import CryptoKit
import Foundation
import MetricKit
import SwiftUI

/// Crash and hang reports from MetricKit, kept on the device as JSON in
/// Application Support/Diagnostics. Nothing is uploaded: a report leaves the
/// device only when the user shares it from Settings › Diagnostics.
nonisolated final class Diagnostics: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    static let shared = Diagnostics(directory: URL.applicationSupportDirectory.appending(path: "Diagnostics", directoryHint: .isDirectory))

    /// Older reports beyond this count are removed.
    static let keep = 30

    let directory: URL
    private let lock = NSLock()

    init(directory: URL) {
        self.directory = directory
    }

    /// Subscribes to MetricKit and saves any diagnostics delivered before this launch.
    func start() {
        AppLog.launch()
        MXMetricManager.shared.add(self)
        save(MXMetricManager.shared.pastDiagnosticPayloads.map { $0.jsonRepresentation() })
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        save(payloads.map { $0.jsonRepresentation() })
    }

    // MARK: Storage

    /// Writes each payload once (MetricKit can deliver the same payload again on a later launch).
    func save(_ payloads: [Data]) {
        guard !payloads.isEmpty else { return }
        lock.withLock {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for data in payloads {
                let digest = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
                let date = Report.summary(of: data)?.date ?? Date()
                let url = directory.appending(path: "\(Self.fileStamp.string(from: date))-\(digest).json")
                guard !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { continue }
                try? data.write(to: url, options: .atomic)
                AppLog.event(.crash, Report.logLine(of: data))
            }
            prune()
        }
    }

    /// Saved reports, newest first.
    func reports() -> [Report] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }
            .compactMap { url in (try? Data(contentsOf: url)).flatMap { Report.summary(of: $0, url: url) } }
            .sorted { $0.date > $1.date }
    }

    func delete(_ report: Report) {
        lock.withLock { try? FileManager.default.removeItem(at: report.url) }
    }

    private func prune() {
        let urls = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for url in urls.dropFirst(Self.keep) { try? FileManager.default.removeItem(at: url) }
    }

    private static let fileStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    // MARK: Report

    struct Report: Identifiable, Hashable, Sendable {
        var id: URL { url }
        var url: URL
        var date: Date
        var crashes: Int
        var hangs: Int
        /// CPU, disk-write and launch diagnostics.
        var other: Int
        var appVersion: String?

        /// Reads the counts and end date from an `MXDiagnosticPayload.jsonRepresentation()`.
        static func summary(of data: Data, url: URL = URL(filePath: "/")) -> Report? {
            let root = J(data: data)
            guard root.dict.isEmpty == false else { return nil }
            let count = { (key: String) in root[key].array.count }
            let date = root["timeStampEnd"].string.flatMap(parseDate) ?? root["timeStampBegin"].string.flatMap(parseDate) ?? .distantPast
            let version = ["crashDiagnostics", "hangDiagnostics", "cpuExceptionDiagnostics", "diskWriteExceptionDiagnostics", "appLaunchDiagnostics"]
                .lazy.compactMap { root[$0][0].path("diagnosticMetaData.appVersion").string }.first
            return Report(url: url, date: date,
                          crashes: count("crashDiagnostics"), hangs: count("hangDiagnostics"),
                          other: count("cpuExceptionDiagnostics") + count("diskWriteExceptionDiagnostics") + count("appLaunchDiagnostics"),
                          appVersion: version)
        }

        /// One line for the app log: counts, version, and each crash's exception type, signal and
        /// termination reason (no call stacks).
        static func logLine(of data: Data) -> String {
            guard let r = summary(of: data) else { return "MetricKit payload (unreadable)" }
            var line = "MetricKit \(fileStamp.string(from: r.date)) crashes=\(r.crashes) hangs=\(r.hangs) other=\(r.other) version=\(r.appVersion ?? "?")"
            let root = J(data: data)
            for crash in root["crashDiagnostics"].array.prefix(5) {
                let meta = crash["diagnosticMetaData"]
                let fields = [("exc", meta["exceptionType"]), ("code", meta["exceptionCode"]), ("signal", meta["signal"])]
                    .compactMap { name, v in (v.int.map(String.init) ?? v.string).map { "\(name)=\($0)" } }
                var item = " | crash " + fields.joined(separator: " ")
                if let reason = meta["terminationReason"].string { item += " reason=\(reason.prefix(120))" }
                if let os = meta["osVersion"].string { item += " os=\(os)" }
                line += item
            }
            for hang in root["hangDiagnostics"].array.prefix(3) {
                if let d = hang["diagnosticMetaData"]["hangDuration"].string { line += " | hang \(d)" }
            }
            return line
        }

        /// MetricKit writes dates as "2026-11-24 10:15:00 +0000".
        static func parseDate(_ text: String) -> Date? {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            for format in ["yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd'T'HH:mm:ssZ"] {
                f.dateFormat = format
                if let d = f.date(from: text) { return d }
            }
            return ISO8601DateFormatter().date(from: text)
        }
    }
}
