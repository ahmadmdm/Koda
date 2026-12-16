import SwiftUI

/// An empty state with one of the app's illustrations (offline, no downloads, no results) above a
/// title and a message, centred. Text follows Dynamic Type; the picture shrinks on large sizes.
struct IllustratedEmptyState<Actions: View>: View {
    var image: String
    var title: Text
    var message: Text?
    @ViewBuilder var actions: Actions
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let side: CGFloat = typeSize.isAccessibilitySize ? 130 : 180
        let shape = RoundedRectangle(cornerRadius: side * 0.24, style: .continuous)
        VStack(spacing: Spacing.m) {
            ArtImage(name: image)
                .frame(width: side, height: side)
                .background(Color(.secondarySystemBackground))
                .clipShape(shape)
                // The pastel picture is softened a touch so it doesn't glare in the dark.
                .overlay { if scheme == .dark { shape.fill(.black.opacity(0.12)) } }
                .overlay(shape.strokeBorder(.white.opacity(scheme == .dark ? 0.1 : 0.5), lineWidth: 0.75))
                .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.1), radius: 18, y: 8)
                .padding(.bottom, Spacing.xxs)
            VStack(spacing: Spacing.xs) {
                title
                    .font(KodaFont.emptyTitle)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                if let message {
                    message
                        .font(KodaFont.emptyMessage)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            actions
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.vertical, Spacing.l)
        .frame(maxWidth: 420)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
    }
}

extension IllustratedEmptyState where Actions == EmptyView {
    init(image: String, title: LocalizedStringKey, message: LocalizedStringKey? = nil) {
        self.image = image
        self.title = Text(title)
        self.message = message.map { Text($0) }
        self.actions = EmptyView()
    }

    /// A message worked out at run time (an error's description).
    init(image: String, title: LocalizedStringKey, verbatim message: String) {
        self.image = image
        self.title = Text(title)
        self.message = Text(verbatim: message)
        self.actions = EmptyView()
    }
}

/// The app's plain empty state: `ContentUnavailableView` with its title and message in Thmanyah, so
/// every empty screen matches `IllustratedEmptyState` instead of falling back to the system face.
struct EmptyState<Actions: View>: View {
    var title: Text
    var systemImage: String
    var description: Text?
    @ViewBuilder var actions: Actions

    var body: some View {
        ContentUnavailableView {
            Label {
                title.font(KodaFont.emptyTitle)
            } icon: {
                Image(systemName: systemImage).symbolRenderingMode(.hierarchical)
            }
        } description: {
            if let description { description.font(KodaFont.emptyMessage) }
        } actions: {
            actions
        }
    }
}

extension EmptyState where Actions == EmptyView {
    init(_ title: LocalizedStringKey, systemImage: String, description: Text? = nil) {
        self.init(title: Text(title), systemImage: systemImage, description: description) { EmptyView() }
    }
}
