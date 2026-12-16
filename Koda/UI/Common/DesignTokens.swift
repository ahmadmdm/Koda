import SwiftUI

/// Spacing on a 4/8-point grid. New and touched layouts use these instead of loose numbers.
enum Spacing {
    static let xxs: CGFloat = 4
    static let xs: CGFloat = 8
    static let s: CGFloat = 12
    static let m: CGFloat = 16
    static let l: CGFloat = 20
    static let xl: CGFloat = 24
    static let xxl: CGFloat = 32
}

/// Corner radii, from row artwork up to hero cards. Nested shapes use the outer radius minus the inset.
enum Radius {
    /// Row artwork (44–56pt) and small badges.
    static let small: CGFloat = 6
    /// Grid tiles and compact thumbnails.
    static let medium: CGFloat = 12
    /// Cards and large artwork.
    static let large: CGFloat = 20
    /// Hero artwork and full-width cards.
    static let xLarge: CGFloat = 28
    /// Video thumbnails in feeds (compact rows use `medium`).
    static let thumbnail: CGFloat = 16
    /// Duration, LIVE and download badges over a thumbnail.
    static let badge: CGFloat = 4
}

/// Shared animation curves, so state changes (loading → content, selection, panels) move alike.
enum Motion {
    /// Loading placeholders giving way to content.
    static let reveal = Animation.easeOut(duration: 0.3)
    /// Selection and toggle changes.
    static let select = Animation.snappy(duration: 0.25)
}

/// Sizes of the round glass controls floating over the player, the watch page and Shorts.
enum GlassControl {
    /// The glyph frame of a round glass button; the glass adds its own padding around it.
    static let glassIcon: CGFloat = 44
}

extension View {
    /// A round Liquid Glass button for the controls layer over media: the glyph stays monochrome
    /// (primary), as system bar buttons are, so it reads on any artwork; colour is kept for state.
    func glassIconButton() -> some View {
        buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .tint(.primary)
    }

    /// A chip in a row of filters: prominent glass when selected, plain glass with a primary label otherwise.
    func filterChip(selected: Bool) -> some View {
        buttonStyle(selected ? AnyPrimitiveButtonStyle(.glassProminent) : AnyPrimitiveButtonStyle(.glass))
            .tint(selected ? nil : Color.primary)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }
}


/// The app's typeface: Thmanyah Sans for UI text and Thmanyah Serif Display for large editorial
/// titles, with Thmanyah Serif Text for long reading (lyrics and descriptions). Every font is
/// requested through `Font.custom(_:size:relativeTo:)`, so Dynamic Type and the user's text size
/// keep working.
enum KodaFont {
    enum Family { case sans, display, text }

    private static func psName(_ family: Family, _ weight: Font.Weight) -> String {
        let stem: String
        switch weight {
        case .ultraLight, .thin, .light: stem = "Light"
        case .medium: stem = "Medium"
        case .semibold, .bold: stem = "Bold"
        case .heavy, .black: stem = "Black"
        default: stem = "Regular"
        }
        switch family {
        case .sans: return "thmanyahsans-\(stem)"
        case .display: return "thmanyahserifdisplay-\(stem)"
        case .text: return "thmanyahseriftext-\(stem)"
        }
    }

    static func sans(_ size: CGFloat, _ weight: Font.Weight = .regular, _ style: Font.TextStyle = .body) -> Font {
        .custom(psName(.sans, weight), size: size, relativeTo: style)
    }

    static func display(_ size: CGFloat, _ weight: Font.Weight = .medium, _ style: Font.TextStyle = .title) -> Font {
        .custom(psName(.display, weight), size: size, relativeTo: style)
    }

    static func text(_ size: CGFloat, _ weight: Font.Weight = .regular, _ style: Font.TextStyle = .body) -> Font {
        .custom(psName(.text, weight), size: size, relativeTo: style)
    }

    /// Editorial sizes use the display face; UI sizes use the sans face.
    static let largeTitle = display(34, .bold, .largeTitle)
    static let title = display(28, .bold, .title)
    static let title2 = display(22, .bold, .title2)
    static let title3 = sans(20, .semibold, .title3)
    static let title3Bold = sans(20, .bold, .title3)

    static let headline = sans(17, .bold, .headline)
    static let body = sans(17, .regular, .body)
    static let callout = sans(16, .regular, .callout)
    static let subheadline = sans(15, .regular, .subheadline)
    static let footnote = sans(13, .regular, .footnote)
    static let caption = sans(12, .regular, .caption)
    static let caption2 = sans(11, .regular, .caption2)

    /// Empty states (`EmptyState`, `IllustratedEmptyState`).
    static let emptyTitle = sans(20, .bold, .title3)
    static let emptyMessage = sans(15, .regular, .subheadline)
    /// Duration and LIVE badges over thumbnails.
    static let badge = sans(11, .bold, .caption2).monospacedDigit()
}
