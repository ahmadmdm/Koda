import Foundation
import UIKit

/// Reading a store's file when the app may have started before the first unlock.
///
/// After a reboot iOS can launch A! in the background (CarPlay connecting, a background download's
/// events, audio) while files with the default protection can't be read yet. A store that took such
/// a file for an empty one would later save its near-empty state over the real data. So: a file that
/// is there but can't be read is `locked`, the store doesn't save over it, and it reads it again
/// once it opens (`ProtectedDataRetry`). The same rule `LibraryStore` follows.
nonisolated enum ProtectedFile {
    enum Contents: Equatable, Sendable {
        /// No file: a fresh store.
        case missing
        case data(Data)
        /// There, but not readable now: never to be saved over.
        case locked
    }

    static func read(_ url: URL) -> Contents {
        if let data = try? Data(contentsOf: url) { return .data(data) }
        return FileManager.default.fileExists(atPath: url.path) ? .locked : .missing
    }
}

/// Calls a store back when the files it couldn't read may have opened: at the first unlock
/// (`protectedDataDidBecomeAvailable`) and, should that pass while the app was suspended, when it
/// next becomes active. The callback does nothing unless the store is still waiting.
@MainActor
enum ProtectedDataRetry {
    @discardableResult
    static func observe(_ retry: @escaping @MainActor () -> Void) -> [NSObjectProtocol] {
        [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { retry() }
            }
        }
    }
}
