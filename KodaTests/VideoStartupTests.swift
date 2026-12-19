import AVFoundation
import Foundation
import Testing
@testable import Koda

@MainActor @Suite struct VideoStartupTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["KODA_STARTUP_PROBE"] == "1"))
    func watchStartup() async throws {
        let model = VideoPlayerModel.shared
        let previous = IncognitoMode.isOn
        IncognitoMode.shared.enabled = true
        defer { model.close(); IncognitoMode.shared.enabled = previous }
        for id in ["5yd_iuMyylE", "Xeo0M39bEOA", "Y2BDWGoory4"] {
            InnerTube.shared.invalidateVisitor()
            let start = ContinuousClock.now
            model.open(Video(id: id, title: "", channel: ""))
            var attached = false
            for _ in 0..<600 {
                if !attached, let item = model.player.currentItem {
                    attached = true
                    let local = (item.asset as? AVURLAsset)?.url.isFileURL == true
                    print("STARTUP item", id, start.duration(to: .now), "local", local)
                }
                if model.errorMessage != nil || (model.player.timeControlStatus == .playing && model.player.currentTime().seconds > 0.1) { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            print("STARTUP playing", id, start.duration(to: .now), model.player.timeControlStatus.rawValue)
            #expect(model.player.timeControlStatus == .playing)
            model.close()
        }
    }
}
