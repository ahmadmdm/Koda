import Foundation

/// The hand-off between the Share Extension and the app, through the App Group.
enum ShareInbox {
    private static let key = "pendingShareURL"

    static var defaults: UserDefaults? {
        let group = Bundle.main.object(forInfoDictionaryKey: "KodaAppGroup") as? String ?? "group.com.koda.ios"
        return UserDefaults(suiteName: group)
    }

    static func take() -> URL? {
        guard let defaults, let text = defaults.string(forKey: key) else { return nil }
        defaults.removeObject(forKey: key)
        return URL(string: text)
    }
}
