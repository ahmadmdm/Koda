import Foundation
import Observation

/// A submission owns its rows, retry state and pagination. A new identity also
/// invalidates an old page when the user runs the very same query twice.
@MainActor @Observable
final class SearchSession<Item: Identifiable & Codable & Sendable> {
    private(set) var id = UUID()
    private(set) var submitted = ""
    private(set) var items: [Item] = []
    private(set) var continuation: String?
    private(set) var loading = false
    private(set) var error: String?
    private(set) var saved = false
    private(set) var pageFailed = false
    @ObservationIgnored private var seen = Set<Item.ID>()
    @ObservationIgnored private var consumed = Set<String>()
    @ObservationIgnored private var canSave = false

    func begin(_ query: String) {
        id = UUID()
        submitted = query
        loading = !query.isEmpty
        items = []
        seen = []
        consumed = []
        continuation = nil
        pageFailed = false
        saved = false
        error = nil
        canSave = !IncognitoMode.isOn && RecentSearches.isEnabled()
    }

    func edit(_ text: String) {
        if !submitted.isEmpty && RecentSearches.cleaned(text) != submitted { begin("") }
    }

    /// Owned by the view's task. Leaving mid-load cancels it and returning resumes it.
    func load(key: String, online: Bool, offline: OfflineStore,
              fetch: () async throws -> ([Item], String?)) async {
        guard loading, !Task.isCancelled else { return }
        let request = id
        var message = String(localized: "No connection. Search results you have opened before appear here.")
        if online {
            do {
                let (rows, next) = try await fetch()
                guard request == id, !Task.isCancelled else { return }
                accept(rows, next: next)
                if canSave, !IncognitoMode.isOn, RecentSearches.isEnabled() {
                    await offline.saveSearchInBackground(items, key: key)
                }
                return
            } catch {
                guard request == id, !Task.isCancelled else { return }
                message = error.localizedDescription
            }
        }
        let cached = await offline.searchInBackground([Item].self, key: key)
        guard request == id, !Task.isCancelled else { return }
        if let cached {
            saved = true
            accept(cached, next: nil)
        } else {
            error = message
            loading = false
        }
    }

    func loadMore(_ token: String, fetch: () async throws -> ([Item], String?)) async {
        guard continuation == token, !Task.isCancelled else { return }
        let request = id
        do {
            let (rows, next) = try await fetch()
            guard request == id, continuation == token, !Task.isCancelled else { return }
            consumed.insert(token)
            accept(rows, next: next)
        } catch {
            guard request == id, continuation == token, !Task.isCancelled else { return }
            pageFailed = true
        }
    }

    func retryPage() { pageFailed = false }

    private func accept(_ rows: [Item], next: String?) {
        let oldCount = items.count
        for row in rows where seen.insert(row.id).inserted { items.append(row) }
        continuation = next.flatMap { !$0.isEmpty && items.count > oldCount && !consumed.contains($0) ? $0 : nil }
        loading = false
        pageFailed = false
    }
}

extension Array where Element == VideoSearchResult {
    /// Filter once, before deriving both the visible rows and their playback queue.
    func visibleResults(hideShorts: Bool, isHidden: (Video) -> Bool) -> Self {
        filter {
            guard case .video(let video) = $0 else { return true }
            return !(hideShorts && video.isShort) && !isHidden(video)
        }
    }
}
