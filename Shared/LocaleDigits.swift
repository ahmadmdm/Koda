import Foundation
import os

/// Numbers written by hand ("4:27", "1.2M views" from YouTube) in the digits the iPhone is set to use, so
/// they match the numbers SwiftUI formats itself: Arabic-Indic (٤:٢٧) for Arabic with the default
/// numbering, Western when the iPhone's Numbers setting (or the language) says so.
///
/// Only for text on screen: file names, URLs and anything parsed back stay Western.
nonisolated enum LocaleDigits {
    private static let cache = OSAllocatedUnfairLock<[String: [Character]]>(initialState: [:])

    /// The ten digits the locale writes, 0 to 9 (Western when it uses them).
    static func digits(for locale: Locale) -> [Character] {
        let key = locale.identifier
        if let known = cache.withLock({ $0[key] }) { return known }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.usesGroupingSeparator = false
        let found = (0...9).compactMap { formatter.string(from: NSNumber(value: $0))?.last }
        let digits = found.count == 10 ? found : Array("0123456789")
        cache.withLock { $0[key] = digits }
        return digits
    }

    /// Whether the locale writes Western digits (nothing to change).
    static func usesWesternDigits(_ locale: Locale) -> Bool { digits(for: locale).first == "0" }

    /// `text` with its Western digits (0–9) written in the locale's digits. Other characters are kept.
    /// A "," or "." between two digits ("1,847,400" or "4.57") becomes the locale's own grouping or
    /// decimal sign (١٬٨٤٧٬٤٠٠, ٤٫٥٧), so a number doesn't mix Arabic-Indic digits with Western marks.
    static func localize(_ text: String, locale: Locale = .autoupdatingCurrent) -> String {
        let digits = digits(for: locale)
        guard digits.first != "0", text.contains(where: { $0.isASCII && $0.isNumber }) else { return text }
        let marks = separators(for: locale)
        let chars = Array(text)
        var out = ""
        out.reserveCapacity(chars.count)
        for (i, ch) in chars.enumerated() {
            if let ascii = ch.asciiValue, ascii >= 48, ascii <= 57 {
                out.append(digits[Int(ascii - 48)])
            } else if ch == "," || ch == ".", i > 0, i + 1 < chars.count,
                      isASCIIDigit(chars[i - 1]), isASCIIDigit(chars[i + 1]) {
                out.append(ch == "," ? marks.grouping : marks.decimal)
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func isASCIIDigit(_ c: Character) -> Bool { c.asciiValue.map { $0 >= 48 && $0 <= 57 } ?? false }

    private static let separatorCache = OSAllocatedUnfairLock<[String: (grouping: String, decimal: String)]>(initialState: [:])

    /// The locale's grouping and decimal signs (Arabic: "٬" and "٫").
    static func separators(for locale: Locale) -> (grouping: String, decimal: String) {
        let key = locale.identifier
        if let known = separatorCache.withLock({ $0[key] }) { return known }
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        // Some locales use a space-like or directional mark; keep only a visible sign, else the Western one.
        func visible(_ s: String?, fallback: String) -> String {
            let cleaned = (s ?? "").unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint && !$0.properties.isWhitespace }
            return cleaned.isEmpty ? fallback : String(String.UnicodeScalarView(cleaned))
        }
        let marks = (grouping: visible(formatter.groupingSeparator, fallback: ","), decimal: visible(formatter.decimalSeparator, fallback: "."))
        separatorCache.withLock { $0[key] = marks }
        return marks
    }

    /// "4:27" or "1:02:03" in the locale's digits.
    static func duration(_ seconds: Int, locale: Locale = .autoupdatingCurrent) -> String {
        let s = max(0, seconds)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        let western = h > 0 ? "\(h):\(pad(m)):\(pad(sec))" : "\(m):\(pad(sec))"
        return localize(western, locale: locale)
    }

    /// The time left, "-1:05", kept left to right with its minus sign first inside right-to-left text.
    static func remaining(_ seconds: Int, locale: Locale = .autoupdatingCurrent) -> String {
        "\u{2066}-" + duration(seconds, locale: locale) + "\u{2069}"
    }

    private static func pad(_ n: Int) -> String { n < 10 ? "0\(n)" : "\(n)" }
}
