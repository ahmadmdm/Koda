import SwiftUI

/// "Updated 5 minutes ago" beside a refresh control, shared by Home and Subscriptions. The cached
/// content stays on screen while a refresh runs; `font` and `tint` let the Classic video theme keep
/// its flat look and red accent.
struct RefreshStatusBar<Accessory: View>: View {
    var updated: Date?
    var loading: Bool
    var font: Font
    var tint: Color
    var onRefresh: () -> Void
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(spacing: 10) {
            if let updated {
                Text("Updated \(Self.relativeLabel(since: updated))")
                    .font(font)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            accessory()
            Button(action: onRefresh) {
                Group {
                    if loading { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise").font(.footnote.bold()) }
                }
                .frame(width: 32, height: 32)
                .background(tint.opacity(0.10), in: Circle())
                .foregroundStyle(tint)
            }
            .buttonStyle(.plain)
            .disabled(loading)
            .accessibilityLabel("Refresh")
        }
    }

    /// How long ago `date` was, in the viewer's language and digits.
    static func relativeLabel(since date: Date, now: Date = .now) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale.current
        formatter.dateTimeStyle = .numeric
        return LocaleDigits.localize(formatter.localizedString(for: date, relativeTo: now))
    }
}

extension RefreshStatusBar where Accessory == EmptyView {
    init(updated: Date?, loading: Bool, font: Font = KodaFont.caption, tint: Color = .accentColor,
         onRefresh: @escaping () -> Void) {
        self.init(updated: updated, loading: loading, font: font, tint: tint, onRefresh: onRefresh, accessory: { EmptyView() })
    }
}
