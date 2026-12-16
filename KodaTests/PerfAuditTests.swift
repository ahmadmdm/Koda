import Foundation
import Testing
@testable import Koda

@Suite struct PerfAuditTests {
    /// A master that can't be read is not a check: the watch page must not remember the video as
    /// having every playlist (and skip checking it again this session).
    @Test func unreadableMasterIsNotVerified() async {
        let result = await HLSVariantCheck.check(master: URL(string: "http://127.0.0.1:9/index.m3u8")!)
        #expect(result.verified == false)
        #expect(result.missing.isEmpty)
        #expect(result.playable)
    }

    /// Callers that find the visitor token stale at the same moment share one visitor_id request.
    @Test func concurrentVisitorDataCallsAgree() async {
        async let a = InnerTube.shared.visitorData()
        async let b = InnerTube.shared.visitorData()
        let (x, y) = await (a, b)
        #expect(x == y)
    }
}
