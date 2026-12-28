import SwiftUI

/// Settings › Diagnostics: the app log (`AppLog`) — its last lines, searchable, shareable as a .txt
/// file and clearable — and the crash and hang reports MetricKit delivered (`Diagnostics`).
struct DiagnosticsView: View {
    /// Lines shown at most; a search looks through more of the log.
    static let shownLines = 200
    static let searchedLines = 3000

    @State private var lines: [String] = []
    @State private var query = ""
    @State private var shareURL: URL?
    @State private var confirmClear = false

    private var shown: [String] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let matching = q.isEmpty ? lines : lines.filter { $0.localizedCaseInsensitiveContains(q) }
        return Array(matching.suffix(Self.shownLines))
    }

    var body: some View {
        List {
            Section {
                NavigationLink { CrashReportsView() } label: { Label("Crash reports", systemImage: "exclamationmark.triangle") }
                if let shareURL {
                    ShareLink(item: shareURL) { Label("Share log", systemImage: "square.and.arrow.up") }
                }
                Button("Clear log", systemImage: "trash", role: .destructive) { confirmClear = true }
                    .disabled(lines.isEmpty)
            } footer: {
                Text("The log stays on this iPhone and holds no account details, links or cookies. Share it to send it with a bug report.")
            }
            Section {
                let shown = shown
                if shown.isEmpty {
                    Text("No log entries").foregroundStyle(.secondary)
                } else {
                    ForEach(Array(shown.enumerated().reversed()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.system(.caption2, design: .monospaced))
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                }
            } header: {
                Text("Newest first")
            }
        }
        .navigationTitle("Diagnostics")
        .m3ListBackground()
        .searchable(text: $query)
        .confirmationDialog("Clear log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear log", role: .destructive) {
                Task {
                    await Task.detached(priority: .userInitiated) { AppLogStore.shared.clear() }.value
                    await reload()
                }
            }
        }
        .task { await reload() }
        .refreshable { await reload() }
    }

    /// Reads the log and writes the file to share, off the main thread.
    private func reload() async {
        let count = Self.searchedLines
        let (lines, url) = await Task.detached(priority: .userInitiated) { () -> ([String], URL?) in
            let (lines, export) = AppLogStore.shared.linesAndExport(last: count)
            return (lines, Self.writeExport(export))
        }.value
        self.lines = lines
        self.shareURL = url
    }

    /// A-log-2026-12-17.txt in the temporary folder (the share sheet names the file after it).
    nonisolated static func writeExport(_ text: String) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let url = URL.temporaryDirectory.appending(path: "A-log-\(f.string(from: Date())).txt")
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }
}

/// The saved crash and hang reports, each shareable as its JSON file.
struct CrashReportsView: View {
    @State private var reports: [Diagnostics.Report] = []

    var body: some View {
        List {
            if reports.isEmpty {
                ContentUnavailableView("No reports", systemImage: "checkmark.seal",
                                       description: Text("When iOS reports a crash or a hang, it appears here, usually a day later."))
            } else {
                Section {
                    ForEach(reports) { report in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(report.date, format: .dateTime.day().month().year().hour().minute())
                                Text(summary(report)).font(KodaFont.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ShareLink(item: report.url) { Image(systemName: "square.and.arrow.up") }
                                .accessibilityLabel("Export report")
                        }
                    }
                    .onDelete { offsets in
                        for i in offsets { Diagnostics.shared.delete(reports[i]) }
                        reports.remove(atOffsets: offsets)
                    }
                } footer: {
                    Text("Reports stay on this iPhone. Share one to send it with a bug report.")
                }
            }
        }
        .navigationTitle("Crash reports")
        .m3ListBackground()
        .task { reports = await Self.load() }
        .refreshable { reports = await Self.load() }
    }

    private static func load() async -> [Diagnostics.Report] {
        await Task.detached(priority: .userInitiated) { Diagnostics.shared.reports() }.value
    }

    private func summary(_ r: Diagnostics.Report) -> String {
        var parts: [String] = []
        if r.crashes > 0 { parts.append(String(localized: "\(r.crashes) crashes")) }
        if r.hangs > 0 { parts.append(String(localized: "\(r.hangs) hangs")) }
        if r.other > 0 { parts.append(String(localized: "\(r.other) other")) }
        if let v = r.appVersion { parts.append(String(localized: "version \(v)")) }
        return parts.joined(separator: " · ")
    }
}
