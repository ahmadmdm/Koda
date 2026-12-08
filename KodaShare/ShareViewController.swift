import UIKit
import UniformTypeIdentifiers

/// The "Share to A!" target. It stores the shared YouTube link in the App Group and asks the app to
/// pick it up the next time it opens; the host decides whether it is a song, video, Short or playlist.
final class ShareViewController: UIViewController {
    private let status = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        status.translatesAutoresizingMaskIntoConstraints = false
        status.font = .preferredFont(forTextStyle: .headline)
        status.textAlignment = .center
        status.numberOfLines = 0
        status.text = "Adding to A!…"
        view.addSubview(status)
        NSLayoutConstraint.activate([
            status.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            status.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            status.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            status.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
        ])
        readLink()
    }

    private func readLink() {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        for item in items {
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    provider.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil) { [weak self] value, _ in
                        let url = (value as? URL) ?? (value as? NSURL).map { $0 as URL }
                        DispatchQueue.main.async { self?.finish(url) }
                    }
                    return
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    provider.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil) { [weak self] value, _ in
                        let text = value as? String
                        let url = text.flatMap(Self.link(in:))
                        DispatchQueue.main.async { self?.finish(url) }
                    }
                    return
                }
            }
        }
        finish(nil)
    }

    nonisolated private static func link(in text: String) -> URL? {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.firstMatch(in: text, range: range)?.url
    }

    private func finish(_ url: URL?) {
        guard let url, let defaults = UserDefaults(suiteName: Self.appGroup) else {
            status.text = "A! couldn't read this link."
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.extensionContext?.cancelRequest(withError: NSError(domain: "KodaShare", code: 1)) }
            return
        }
        defaults.set(url.absoluteString, forKey: "pendingShareURL")
        defaults.synchronize()
        status.text = "Added to A!. Open A! to play or queue it."
        // Try to bring the app forward; iOS may decline, in which case the link waits in the App Group.
        extensionContext?.open(URL(string: "koda://share")!) { _ in }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            self.extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private static var appGroup: String {
        Bundle.main.object(forInfoDictionaryKey: "KodaAppGroup") as? String ?? "group.com.koda.ios"
    }
}
