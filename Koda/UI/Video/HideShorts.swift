import Foundation

/// "Hide Shorts" (Settings › Video), after Koda for Android's "Fully block Shorts": when on, the Shorts
/// shelves, Shorts inside feeds, related videos, search and channel pages, and the Shorts pager are gone.
/// A shared Shorts link still opens, on the ordinary watch page. Views read the key with `@AppStorage`
/// so turning it off brings everything back at once; items are filtered when shown, never dropped.
nonisolated enum HideShorts {
    static let key = "hideShorts"

    static var isOn: Bool { UserDefaults.standard.bool(forKey: key) }
}

nonisolated extension Array where Element == Video {
    /// The list without Shorts when `hide` is on (by default, the stored setting).
    func withoutShorts(_ hide: Bool = HideShorts.isOn) -> [Video] {
        hide ? filter { !$0.isShort } : self
    }
}

nonisolated extension Array where Element == VideoSearchResult {
    func withoutShorts(_ hide: Bool = HideShorts.isOn) -> [VideoSearchResult] {
        guard hide else { return self }
        return filter { if case .video(let v) = $0 { !v.isShort } else { true } }
    }
}
