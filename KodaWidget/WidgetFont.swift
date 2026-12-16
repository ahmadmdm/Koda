import SwiftUI

/// Thmanyah Sans in the widgets and Live Activities, as in the app. Only two weights ship with the
/// extension (subset to Latin and Arabic, about 170 KB each); anything semibold or heavier uses Bold.
nonisolated enum WidgetFont {
    static func sans(_ size: CGFloat, bold: Bool = false, _ style: Font.TextStyle = .body) -> Font {
        .custom(bold ? "thmanyahsans-Bold" : "thmanyahsans-Regular", size: size, relativeTo: style)
    }

    static let title3Bold = sans(20, bold: true, .title3)
    static let headline = sans(17, bold: true, .headline)
    static let subheadline = sans(15, .subheadline)
    static let subheadlineBold = sans(15, bold: true, .subheadline)
    static let footnote = sans(13, .footnote)
    static let footnoteBold = sans(13, bold: true, .footnote)
    static let caption = sans(12, .caption)
    static let captionBold = sans(12, bold: true, .caption)
    static let caption2 = sans(11, .caption2)
}
