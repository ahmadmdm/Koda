import AppIntents
import Foundation
import Intents

/// Tells iOS what the listener plays, so Siri Suggestions, Spotlight and the Lock Screen can offer
/// A! (and the smart mix) at the times they usually listen. Donations stay on the device.
@MainActor
enum SmartSuggestions {
    /// The last song donated, so replaying the same song doesn't donate it again and again.
    private static var lastDonated: String?

    /// A play the listener started: an INPlayMediaIntent interaction, which iOS learns from for
    /// "Play … in A!" suggestions. Tapping one goes through `KodaPlayMediaHandler`'s search.
    static func donatePlay(_ song: Song) {
        guard !IncognitoMode.isOn else { return } // Incognito: nothing is recorded.
        guard !song.isLocal, lastDonated != song.id else { return }
        lastDonated = song.id
        let item = INMediaItem(identifier: song.id, title: song.title, type: .song, artwork: nil, artist: song.artist)
        let intent = INPlayMediaIntent(mediaItems: [item], mediaContainer: nil, playShuffled: nil,
                                       playbackRepeatMode: .unknown, resumePlayback: nil, playbackQueueLocation: .now,
                                       playbackSpeed: nil,
                                       mediaSearch: INMediaSearch(mediaType: .song, sortOrder: .unknown, mediaName: song.title,
                                                                  artistName: song.artist, albumName: nil, genreNames: nil,
                                                                  moodNames: nil, releaseDate: nil, reference: .unknown, mediaIdentifier: nil))
        INInteraction(intent: intent, response: nil).donate { _ in }
    }

    /// The smart mix was played: iOS learns when, and suggests it around that time.
    static func donateSmartMix() {
        guard !IncognitoMode.isOn else { return } // Incognito: nothing is recorded.
        Task { _ = try? await IntentDonationManager.shared.donate(intent: PlaySmartMixIntent()) }
    }
}
