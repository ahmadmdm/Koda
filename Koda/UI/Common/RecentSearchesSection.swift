import SwiftUI

/// The recent searches shown while the search field is empty (music and video search). Tapping a
/// row searches again, the arrow puts the query into the field to refine it, a swipe deletes one,
/// and "Clear All" asks first. `font` is the video theme's fonts (Classic: the system font); music
/// passes the default.
struct RecentSearchesSection: View {
    var searches: [String]
    var font = VideoFonts(classic: false)
    var run: (String) -> Void
    var fill: (String) -> Void
    var delete: (String) -> Void
    var clearAll: () -> Void

    @State private var confirmClear = false

    var body: some View {
        Section {
            ForEach(searches, id: \.self) { query in
                SearchTermRow(query: query, recent: true, font: font, run: run, fill: fill)
                    .accessibilityAction(named: Text("Delete")) { delete(query) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) { withAnimation { delete(query) } } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
            }
        } header: {
            HStack(alignment: .firstTextBaseline) {
                Text("Recent Searches")
                    .font(font.headline)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Spacing.xs)
                Button("Clear All") { confirmClear = true }
                    .font(font.subheadline)
                    .buttonStyle(.borderless)
                    .confirmationDialog("Clear recent searches?", isPresented: $confirmClear, titleVisibility: .visible) {
                        Button("Clear All", role: .destructive) { withAnimation { clearAll() } }
                    } message: {
                        Text("Recent searches in this profile are removed from this iPhone.")
                    }
            }
            .textCase(nil)
        }
    }
}

struct SearchTermRow: View {
    let query: String
    let recent: Bool
    let font: VideoFonts
    let run: (String) -> Void
    let fill: (String) -> Void
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        HStack(spacing: Spacing.xs) {
            Button { run(query) } label: {
                HStack(spacing: 12) {
                    Image(systemName: recent ? "clock.arrow.circlepath" : "magnifyingglass")
                        .font(font.body)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text(query)
                        .font(font.body)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recent ? Text("Previous search: \(query)") : Text(query))
            .accessibilityHint(recent ? Text("Searches again") : Text("Search"))

            Button { fill(query) } label: {
                Image(systemName: direction == .rightToLeft ? "arrow.up.right" : "arrow.up.left")
                    .font(font.body)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Edit search: \(query)"))
        }
    }
}
