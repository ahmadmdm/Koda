import SwiftUI

/// The app icons the listener can choose: the default and three recoloured variants of it, made from
/// the same artwork (Assets.xcassets AppIcon-Gold, -Dark, -Vivid).
///
/// Alternate icons only end up in the app when the build passes
/// `ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES` (build-ipa.sh and install-on-iphone.sh do); other
/// builds have none listed in their Info.plist and the picker hides itself.
enum AppIconChoice: String, CaseIterable, Identifiable {
    case standard
    case gold = "AppIcon-Gold"
    case dark = "AppIcon-Dark"
    case vivid = "AppIcon-Vivid"

    var id: String { rawValue }

    /// The name `setAlternateIconName` takes: nil for the default icon.
    var iconName: String? { self == .standard ? nil : rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "Default"
        case .gold: "Gold"
        case .dark: "Dark"
        case .vivid: "Colourful"
        }
    }

    var preview: String {
        switch self {
        case .standard: "IconPreview-Default"
        case .gold: "IconPreview-Gold"
        case .dark: "IconPreview-Dark"
        case .vivid: "IconPreview-Vivid"
        }
    }

    init(iconName: String?) { self = iconName.flatMap(AppIconChoice.init(rawValue:)) ?? .standard }

    /// The alternate icon names an Info.plist lists (CFBundleIcons › CFBundleAlternateIcons). Pure, for the tests.
    static func alternateNames(in info: [String: Any]?) -> Set<String> {
        guard let icons = info?["CFBundleIcons"] as? [String: Any],
              let alternates = icons["CFBundleAlternateIcons"] as? [String: Any] else { return [] }
        return Set(alternates.keys)
    }

    /// The choices this build can show: the default plus the alternates actually in the bundle. Empty
    /// (no picker) when there are none or the system can't change the icon.
    static func available(info: [String: Any]?, supportsAlternateIcons: Bool) -> [AppIconChoice] {
        guard supportsAlternateIcons else { return [] }
        let names = alternateNames(in: info)
        let alternates = allCases.filter { $0 != .standard && names.contains($0.rawValue) }
        return alternates.isEmpty ? [] : [.standard] + alternates
    }
}

/// A row of icon previews in Settings › Appearance; hidden when this build has no alternate icons.
struct AppIconPicker: View {
    @State private var current = AppIconChoice(iconName: UIApplication.shared.alternateIconName)
    @State private var choices = AppIconChoice.available(info: Bundle.main.infoDictionary,
                                                        supportsAlternateIcons: UIApplication.shared.supportsAlternateIcons)

    var body: some View {
        if !choices.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("App icon")
                HStack(spacing: 14) {
                    ForEach(choices) { choice in
                        Button { select(choice) } label: {
                            VStack(spacing: 6) {
                                Image(choice.preview)
                                    .resizable()
                                    .frame(width: 56, height: 56)
                                    .clipShape(.rect(cornerRadius: 13, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(.primary.opacity(0.12), lineWidth: 0.5))
                                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .stroke(.tint, lineWidth: current == choice ? 3 : 0).padding(-4))
                                Text(choice.title).font(KodaFont.caption2)
                                    .foregroundStyle(current == choice ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(current == choice ? .isSelected : [])
                    }
                }
                .padding(.vertical, 6)
            }
        }
    }

    private func select(_ choice: AppIconChoice) {
        guard choice != current else { return }
        current = choice
        Task {
            do {
                try await UIApplication.shared.setAlternateIconName(choice.iconName)
            } catch {
                AppLog.error(.app, "app icon \(choice.rawValue) not set", error)
                // Show the icon iOS actually has: with two quick taps, the one remembered before this
                // tap may itself have been replaced already.
                if current == choice { current = AppIconChoice(iconName: UIApplication.shared.alternateIconName) }
            }
        }
    }
}
