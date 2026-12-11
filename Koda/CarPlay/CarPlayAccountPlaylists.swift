import Foundation

/// The signed-in account's YouTube Music playlists for the car: the last list is kept on disk per
/// account, so the Playlists tab shows it at once (even without a signal), then refreshed in the
/// background. Remote playlists opened in the car keep their first page in memory as well.
@MainActor
final class CarPlayAccountPlaylists {
    static let shared = CarPlayAccountPlaylists()

    private(set) var playlists: [MusicCard] = []
    private(set) var state = CarPlayAccountState.signedOut
    private var accountId: UUID?
    private var lastLoad: Date?
    private var task: Task<Void, Never>?
    /// Called on the main actor whenever `playlists` or `state` changes.
    var onChange: (() -> Void)?

    /// Opened remote playlists, by browse id: shown at once when opened again.
    private var pages: [String: CollectionPage] = [:]

    private static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "CarPlay", directoryHint: .isDirectory)
    }

    private static func file(for account: UUID) -> URL {
        directory.appending(path: "account-playlists-\(account.uuidString).json")
    }

    /// Brings the list in line with the active account and the connection. Reloads when the
    /// account changed, when `force` is set, or when the last load is older than a few minutes.
    func refresh(force: Bool = false) {
        guard let account = AccountSession.shared.active?.id else {
            task?.cancel(); task = nil
            accountId = nil; lastLoad = nil
            set([], .signedOut)
            return
        }
        if account != accountId {
            task?.cancel(); task = nil
            accountId = account
            lastLoad = nil
            // Another account's playlists must never show under this one.
            playlists = Self.read(account)
        }
        guard NetworkStatus.shared.isOnline else {
            if task == nil { set(playlists, playlists.isEmpty ? .offline : .loaded) }
            return
        }
        if !force, task != nil { return }
        if !force, let lastLoad, Date.now.timeIntervalSince(lastLoad) < 300, state == .loaded { return }
        task?.cancel()
        set(playlists, playlists.isEmpty ? .loading : .loaded)
        task = Task { [weak self] in
            let result = try? await AccountAPI.libraryPlaylists()
            guard let self, !Task.isCancelled, self.accountId == account else { return }
            self.task = nil
            if let result {
                self.lastLoad = .now
                Self.write(result, for: account)
                self.set(result, .loaded)
            } else {
                self.set(self.playlists, self.playlists.isEmpty ? (NetworkStatus.shared.isOnline ? .failed : .offline) : .loaded)
            }
        }
    }

    private func set(_ playlists: [MusicCard], _ state: CarPlayAccountState) {
        guard playlists != self.playlists || state != self.state else { return }
        self.playlists = playlists
        self.state = state
        onChange?()
    }

    // MARK: Opened playlists

    func page(_ id: String) -> CollectionPage? { pages[CarPlayPlaylistSource.normalized(id)] }

    func store(_ page: CollectionPage, for id: String) {
        if pages.count > 30 { pages.removeAll() }
        pages[CarPlayPlaylistSource.normalized(id)] = page
    }

    // MARK: Disk

    private static func read(_ account: UUID) -> [MusicCard] {
        guard let data = try? Data(contentsOf: file(for: account)) else { return [] }
        return (try? JSONDecoder().decode([MusicCard].self, from: data)) ?? []
    }

    private static func write(_ playlists: [MusicCard], for account: UUID) {
        let url = file(for: account)
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(playlists) { try? data.write(to: url, options: .atomic) }
        }
    }
}
