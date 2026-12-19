import SwiftUI

nonisolated extension Video {
    func publicationLabel(now: Date = .now, locale: Locale = .current) -> String? {
        guard !isLive else { return nil }
        if let publishedDate, publishedDate <= now {
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = locale
            formatter.dateTimeStyle = .numeric
            return LocaleDigits.localize(formatter.localizedString(for: publishedDate, relativeTo: now))
        }
        guard let label = published?.trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty else { return nil }
        return LocaleDigits.localize(label)
    }
}

/// Reserve the age before allocating space to channel names and counts.
/// Keep the time separate so an RTL title or English channel cannot reorder it.
struct VideoMetadataLine: View {
    let video: Video
    var includeChannel = false
    var caption: String?
    var ageColor: Color = .primary
    var separator = " • "
    @Environment(\.locale) private var locale

    var body: some View {
        let age = video.publicationLabel(locale: locale)
        let secondary = caption ?? [includeChannel ? video.channel : "", LocaleDigits.localize(video.views ?? "")]
            .filter { !$0.isEmpty }.joined(separator: separator)
        if let age {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    Text(verbatim: age).fontWeight(.semibold).foregroundStyle(ageColor).fixedSize().layoutPriority(2)
                    if !secondary.isEmpty {
                        Text(verbatim: separator)
                        Text(verbatim: secondary).lineLimit(1)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: age).fontWeight(.semibold).foregroundStyle(ageColor).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    if !secondary.isEmpty { Text(verbatim: secondary).lineLimit(1) }
                }
            }
            .layoutPriority(1)
        } else if !secondary.isEmpty {
            Text(verbatim: secondary).lineLimit(1)
        }
    }
}
