import SwiftUI

/// A soft pulse for loading placeholders; still when Reduce Motion is on.
private struct SkeletonPulse: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    func body(content: Content) -> some View {
        content
            .opacity(dim ? 0.5 : 1)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text("Loading…"))
    }
}

private struct SkeletonBar: View {
    var width: CGFloat
    var height: CGFloat = 12
    var body: some View {
        Capsule().fill(.quaternary).frame(width: width, height: height)
    }
}

/// Music Home's first load: the shape of two shelves (a title and a row of square cards) in place of a
/// spinner, so the page reads as Home before anything arrives. Fixed size: it never grows while shown.
struct HomeShelvesSkeleton: View {
    private let card: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    SkeletonBar(width: 140, height: 18).padding(.horizontal)
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 6) {
                                RoundedRectangle(cornerRadius: Radius.medium, style: .continuous)
                                    .fill(.quaternary).frame(width: card, height: card)
                                SkeletonBar(width: card * 0.8)
                                SkeletonBar(width: card * 0.5, height: 10)
                            }
                        }
                    }
                    .padding(.horizontal)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
                }
            }
        }
        .modifier(SkeletonPulse())
    }
}

/// A video feed's first load: two cards' worth of thumbnail and title lines.
struct VideoFeedSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xl) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 10) {
                    RoundedRectangle(cornerRadius: Radius.thumbnail, style: .continuous)
                        .fill(.quaternary).aspectRatio(16 / 9, contentMode: .fit)
                    HStack(alignment: .top, spacing: 10) {
                        Circle().fill(.quaternary).frame(width: 36, height: 36)
                        VStack(alignment: .leading, spacing: 6) {
                            SkeletonBar(width: 240, height: 14)
                            SkeletonBar(width: 160, height: 10)
                        }
                    }
                }
            }
        }
        .padding(.horizontal)
        .modifier(SkeletonPulse())
    }
}

struct SearchSkeleton: View {
    let video: Bool

    var body: some View {
        VStack(spacing: Spacing.l) {
            ForEach(0..<5, id: \.self) { i in
                HStack(spacing: Spacing.s) {
                    RoundedRectangle(cornerRadius: Radius.medium)
                        .fill(.quaternary).frame(width: video ? 128 : 50, height: video ? 72 : 50)
                    VStack(alignment: .leading, spacing: Spacing.xs) {
                        Capsule().fill(.quaternary).frame(height: 13).padding(.trailing, i.isMultiple(of: 2) ? 12 : 40)
                        Capsule().fill(.quaternary).frame(height: 10).padding(.trailing, 68)
                    }
                }
            }
        }
        .modifier(SkeletonPulse())
    }
}
