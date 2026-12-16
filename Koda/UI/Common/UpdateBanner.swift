import SwiftUI

/// A small, polite note at the top of both Home screens when the install server has a newer build
/// (see `UpdateChecker`). "Update" opens the itms-services link (iOS asks to install); × hides this
/// build's banner until a newer one is published. Creating `UpdateChecker.shared` (here, as Home
/// appears) runs the launch check; it then re-checks whenever the app becomes active.
struct UpdateBanner: View {
    @State private var checker = UpdateChecker.shared

    var body: some View {
        Group {
            if checker.showsBanner, let update = checker.available {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.app.fill")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("New update available (\(update.version) · \(update.build))")
                        .font(KodaFont.sans(14, .medium, .subheadline))
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                    Spacer(minLength: 0)
                    Button("Update") { checker.install() }
                        .buttonStyle(.glassProminent)
                        .controlSize(.small)
                    Button {
                        withAnimation(.snappy) { checker.dismiss() }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 28)
                            // A 44pt target around the small glyph.
                            .contentShape(.circle.inset(by: -8))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Dismiss update"))
                }
                .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
                .glassEffect(.regular, in: .capsule)
                .padding(.horizontal)
                .accessibilityElement(children: .contain)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }
}
