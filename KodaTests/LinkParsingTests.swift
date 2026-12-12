import Testing
@testable import Koda

/// YouTube links shared into A!: the video id must come from the link, never from its host.
@Suite struct LinkParsingTests {
    @Test func videoIDsAreElevenSafeCharacters() {
        #expect(AppState.videoID("mPRsO7VWBsI") == "mPRsO7VWBsI")
        #expect(AppState.videoID("mPRsO7VWBsI&si=abc") == "mPRsO7VWBsI")
        #expect(AppState.videoID("youtu.be") == nil)
        #expect(AppState.videoID("www.youtube.com") == nil)
        #expect(AppState.videoID("short") == nil)
    }

    @Test func youTubeHostsAreRecognised() {
        for host in ["youtu.be", "youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "www.youtube-nocookie.com"] {
            #expect(AppState.isYouTubeHost(host), "\(host)")
        }
        for host in ["shorts", "channel", "browse", "downloads", "share", "notyoutube.com"] {
            #expect(!AppState.isYouTubeHost(host), "\(host)")
        }
    }
}
