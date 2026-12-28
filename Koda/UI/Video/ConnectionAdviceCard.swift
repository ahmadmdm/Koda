import SwiftUI

/// Shown in place of the player's error when YouTube's bot check refused this connection even
/// after a fresh identity was tried: what to do on this kind of network, YouTube's own embedded
/// player as the guaranteed way to watch now, a Retry, and the promise that playback resumes by
/// itself when the connection changes (WatchView watches NetworkStatus).
struct ConnectionAdviceCard: View {
    var advice: ConnectionAdvice
    var onRetry: () -> Void
    var onYouTubePlayer: () -> Void

    private var title: LocalizedStringKey { "YouTube is limiting this connection" }

    private var adviceText: LocalizedStringKey {
        switch advice.network {
        case .wifi: "Switch to mobile data for a while, or join a different Wi-Fi network."
        case .mobile: "Turn airplane mode on for a few seconds, then off. Your carrier usually gives you a new address."
        }
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 300
            ScrollView {
                VStack(spacing: compact ? 6 : 10) {
                    HStack(spacing: 8) {
                        Image(systemName: advice.network == .wifi ? "wifi" : "antenna.radiowaves.left.and.right")
                            .font(compact ? .body.weight(.semibold) : .title3.weight(.semibold))
                            .foregroundStyle(.yellow)
                        Text(title)
                            .font(compact ? .subheadline.weight(.semibold) : .headline.weight(.semibold))
                            .multilineTextAlignment(.center)
                    }
                    Text(adviceText)
                        .font(compact ? .caption : .subheadline)
                        .foregroundStyle(.white.opacity(0.88))
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        Button(action: onYouTubePlayer) {
                            Label("Play in YouTube player", systemImage: "play.rectangle.fill")
                                .font(.subheadline.weight(.semibold))
                        }
                        .prominentButton()
                        Button(action: onRetry) {
                            Label("Retry", systemImage: "arrow.clockwise")
                                .font(.subheadline.weight(.semibold))
                        }
                        .tonalButton()
                    }
                    .foregroundStyle(.white)
                    Label("Plays again by itself once your connection changes", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, compact ? 6 : 12)
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
            }
            .scrollIndicators(.hidden)
        }
    }
}
