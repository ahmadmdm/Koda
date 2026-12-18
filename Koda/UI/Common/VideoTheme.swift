import SwiftUI
import UIKit

/// The look of the video screens. The default is the app's own Liquid Glass look; Classic follows the
/// familiar video-app conventions instead: flat white / near-black pages, edge-to-edge thumbnails, flat
/// pills, a red accent and the system font. Music mode never reads it.
nonisolated enum VideoTheme: String, CaseIterable, Identifiable, Sendable {
    case standard = "default"
    case classic

    /// The `@AppStorage` / `UserDefaults` key the choice is stored under.
    static let storageKey = "videoTheme"

    var id: String { rawValue }

    /// The stored value, falling back to the default for nothing stored or an unknown value.
    init(stored: String?) {
        self = stored.flatMap(VideoTheme.init(rawValue:)) ?? .standard
    }

    /// The theme stored in `defaults` (the standard defaults unless a test passes its own).
    static func current(in defaults: UserDefaults = .standard) -> VideoTheme {
        VideoTheme(stored: defaults.string(forKey: storageKey))
    }

    var isClassic: Bool { self == .classic }

    var title: LocalizedStringKey {
        switch self {
        case .standard: "A! (Default)"
        case .classic: "Classic"
        }
    }

    /// Fonts for this theme: Thmanyah for the default, the system font (SF) for Classic.
    @MainActor var font: VideoFonts { VideoFonts(classic: isClassic) }

    /// The line under a feed card's title. Classic joins channel, views and age with a middle dot.
    static func classicMetaLine(channel: String, views: String?, published: String?) -> String {
        [channel, LocaleDigits.localize(views ?? ""), LocaleDigits.localize(published ?? "")].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension EnvironmentValues {
    /// The video screens' theme. Each video screen root reads the stored choice and sets this, so a change
    /// in Settings applies at once, without a restart.
    @Entry var videoTheme: VideoTheme = .standard
}

/// Fonts that follow the video theme. The names mirror `KodaFont`; Classic maps each to the system font
/// at the same text style, so Dynamic Type keeps working.
struct VideoFonts {
    var classic: Bool

    func sans(_ size: CGFloat, _ weight: Font.Weight = .regular, _ style: Font.TextStyle = .body) -> Font {
        classic ? .system(style, weight: weight) : KodaFont.sans(size, weight, style)
    }

    func display(_ size: CGFloat, _ weight: Font.Weight = .medium, _ style: Font.TextStyle = .title) -> Font {
        classic ? .system(style, weight: weight) : KodaFont.display(size, weight, style)
    }

    func text(_ size: CGFloat, _ weight: Font.Weight = .regular, _ style: Font.TextStyle = .body) -> Font {
        classic ? .system(style, weight: weight) : KodaFont.text(size, weight, style)
    }

    var largeTitle: Font { classic ? .system(.largeTitle, weight: .bold) : KodaFont.largeTitle }
    var title: Font { classic ? .system(.title, weight: .bold) : KodaFont.title }
    var title2: Font { classic ? .system(.title2, weight: .bold) : KodaFont.title2 }
    var title3: Font { classic ? .system(.title3, weight: .semibold) : KodaFont.title3 }
    var title3Bold: Font { classic ? .system(.title3, weight: .bold) : KodaFont.title3Bold }
    var headline: Font { classic ? .system(.headline) : KodaFont.headline }
    var body: Font { classic ? .system(.body) : KodaFont.body }
    var callout: Font { classic ? .system(.callout) : KodaFont.callout }
    var subheadline: Font { classic ? .system(.subheadline) : KodaFont.subheadline }
    var footnote: Font { classic ? .system(.footnote) : KodaFont.footnote }
    var caption: Font { classic ? .system(.caption) : KodaFont.caption }
    var caption2: Font { classic ? .system(.caption2) : KodaFont.caption2 }
    var badge: Font { classic ? .system(.caption2, weight: .semibold).monospacedDigit() : KodaFont.badge }
}

/// Classic's colours. Dynamic colours resolve on whatever thread renders, so the providers are
/// `@Sendable` and nonisolated (a main-actor provider traps off the main thread).
nonisolated enum ClassicPalette {
    /// The accent for progress bars, the subscribe pill and LIVE badges. White text on it is 5.9:1
    /// (light, #CC0000) and 4.6:1 (dark, #E3242B); as a fill it is 5.9:1 on white and 4.2:1 on #0F0F0F.
    static let red = dynamic(light: 0xCC0000, dark: 0xE3242B)
    /// The page: pure white, or near-black #0F0F0F.
    static let background = dynamic(light: 0xFFFFFF, dark: 0x0F0F0F)
    /// Flat pills, unselected chips and the description and comments boxes.
    static let surface = dynamic(light: 0xF2F2F2, dark: 0x272727)
    /// The selected chip: inverted colours (near-black on light, white on dark).
    static let inverted = dynamic(light: 0x0F0F0F, dark: 0xF1F1F1)
    /// Text on `inverted`.
    static let onInverted = dynamic(light: 0xFFFFFF, dark: 0x0F0F0F)

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { @Sendable traits in
            rgb(traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// A flat rounded pill: Classic's chips (inverted when selected) and the watch page's action buttons.
struct ClassicPillStyle: ButtonStyle {
    var selected = false
    var prominent = false
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(ClassicPillLabel())
            .font(.system(.subheadline, weight: .medium))
            .lineLimit(1)
            .padding(.horizontal, compact ? 12 : 14)
            .frame(minHeight: compact ? 32 : 36)
            .foregroundStyle(prominent ? AnyShapeStyle(Color.white) : selected ? AnyShapeStyle(ClassicPalette.onInverted) : AnyShapeStyle(.primary))
            .background(prominent ? ClassicPalette.red : selected ? ClassicPalette.inverted : ClassicPalette.surface, in: Capsule())
            .opacity(configuration.isPressed ? 0.7 : 1)
            .contentShape(Capsule())
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Icon and title close together, as in a pill.
struct ClassicPillLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon; configuration.title }
    }
}

extension View {
    /// A video screen's page background: Classic's flat white / #0F0F0F, nothing for the default theme.
    @ViewBuilder func videoPageBackground(_ theme: VideoTheme) -> some View {
        if theme.isClassic {
            background(ClassicPalette.background.ignoresSafeArea())
        } else {
            self
        }
    }

    /// A plain list's background on a video screen: Classic's flat page colour behind the rows.
    @ViewBuilder func videoListBackground(_ theme: VideoTheme) -> some View {
        if theme.isClassic {
            scrollContentBackground(.hidden).background(ClassicPalette.background.ignoresSafeArea())
        } else {
            self
        }
    }

    /// A row of chips: Classic's flat pills, else the app's glass chips.
    @ViewBuilder func videoChip(selected: Bool, theme: VideoTheme) -> some View {
        if theme.isClassic {
            buttonStyle(ClassicPillStyle(selected: selected, compact: true))
        } else {
            filterChip(selected: selected)
        }
    }
}

/// The video theme picker for Settings › Appearance.
struct VideoThemePickerRow: View {
    @AppStorage("classicWiFiPreviews") private var previews = true
    @AppStorage(VideoTheme.storageKey) private var raw = VideoTheme.standard.rawValue

    var body: some View {
        Picker("Video theme", selection: Binding(get: { VideoTheme(stored: raw) }, set: { raw = $0.rawValue })) {
            ForEach(VideoTheme.allCases) { Text($0.title).tag($0) }
        }
        if VideoTheme(stored: raw).isClassic && UIDevice.current.userInterfaceIdiom == .phone {
            Toggle("Muted previews on Wi-Fi", isOn: $previews)
        }
    }
}

/// The stored video theme, for a video screen's root (it sets `\.videoTheme` for everything inside
/// with `videoThemeRoot(_:)`). Reading `@AppStorage` makes a change in Settings apply at once.
@propertyWrapper struct StoredVideoTheme: DynamicProperty {
    @AppStorage(VideoTheme.storageKey) private var raw = VideoTheme.standard.rawValue
    var wrappedValue: VideoTheme { VideoTheme(stored: raw) }
}

extension View {
    /// Sets a video screen's theme for its content, and Classic's system font for text without its own.
    @ViewBuilder func videoThemeRoot(_ theme: VideoTheme) -> some View {
        if theme.isClassic {
            environment(\.videoTheme, theme).font(theme.font.body)
        } else {
            environment(\.videoTheme, theme)
        }
    }
}
