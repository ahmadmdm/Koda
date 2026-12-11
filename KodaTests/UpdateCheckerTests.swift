import Foundation
import Testing
@testable import Koda

/// The install-server update check: version comparison, the 6-hour throttle, `/api/latest` decoding,
/// the dismiss rule and the Ad Hoc profile test.
@MainActor
@Suite struct UpdateCheckerTests {
    // MARK: Comparison

    @Test func buildsCompareAsIntegers() {
        #expect(UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "42", currentVersion: "5.4", currentBuild: "41"))
        #expect(UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "10", currentVersion: "5.4", currentBuild: "9"))
        #expect(!UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "42", currentVersion: "5.4", currentBuild: "42"))
        #expect(!UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "9", currentVersion: "5.4", currentBuild: "10"))
        // the build decides even if the version string looks older
        #expect(UpdateChecker.isNewer(serverVersion: "5.3", serverBuild: "50", currentVersion: "5.4", currentBuild: "42"))
    }

    @Test func nonNumericBuildsFallBackToVersionThenBuild() {
        #expect(UpdateChecker.isNewer(serverVersion: "5.10", serverBuild: "a", currentVersion: "5.9", currentBuild: "b"))
        #expect(!UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "z", currentVersion: "5.5", currentBuild: "a"))
        #expect(UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "42b", currentVersion: "5.4", currentBuild: "42a"))
        #expect(UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "1.10", currentVersion: "5.4", currentBuild: "1.9"))
        #expect(!UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "x", currentVersion: "5.4", currentBuild: "x"))
        #expect(UpdateChecker.isNewer(serverVersion: "5.4", serverBuild: "7", currentVersion: "5.3", currentBuild: ""))
    }

    // MARK: Throttle

    @Test func throttleIsSixHours() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        #expect(UpdateChecker.shouldCheck(lastCheck: nil, now: t0))
        #expect(!UpdateChecker.shouldCheck(lastCheck: t0, now: t0.addingTimeInterval(5 * 3600 + 3599)))
        #expect(UpdateChecker.shouldCheck(lastCheck: t0, now: t0.addingTimeInterval(6 * 3600)))
        #expect(UpdateChecker.shouldCheck(lastCheck: t0, now: t0.addingTimeInterval(-60)))  // clock went back
    }

    @Test func checkIfNeededFetchesAtMostOnceInSixHours() async {
        let defaults = Self.freshDefaults()
        let clock = Clock(Date(timeIntervalSince1970: 2_000_000))
        let counter = Counter()
        let checker = UpdateChecker(enabled: true, currentVersion: "5.4", currentBuild: "41", defaults: defaults,
                                    now: { clock.now }, fetch: { counter.hit(); return Self.sample },
                                    observeActivation: false)
        await checker.checkIfNeeded()?.value
        #expect(counter.count == 1)
        #expect(checker.available == Self.sample)
        #expect(checker.showsBanner)

        clock.now = clock.now.addingTimeInterval(3600)
        #expect(checker.checkIfNeeded() == nil)
        #expect(counter.count == 1)

        await checker.checkNow()?.value  // "check now" ignores the throttle
        #expect(counter.count == 2)

        clock.now = clock.now.addingTimeInterval(6 * 3600)
        await checker.checkIfNeeded()?.value
        #expect(counter.count == 3)

        // the throttle and the last answer survive a relaunch
        let relaunched = UpdateChecker(enabled: true, currentVersion: "5.4", currentBuild: "41", defaults: defaults,
                                       now: { clock.now }, fetch: { counter.hit(); return nil },
                                       observeActivation: false)
        #expect(relaunched.checkIfNeeded() == nil)
        #expect(relaunched.available == Self.sample)
        // ...but not once that build is installed
        let updated = UpdateChecker(enabled: true, currentVersion: "5.4", currentBuild: "42", defaults: defaults,
                                    now: { clock.now }, fetch: { nil }, observeActivation: false)
        #expect(updated.available == nil)
    }

    @Test func failuresAreSilentAndKeepTheLastAnswer() async {
        let checker = UpdateChecker(enabled: true, currentVersion: "5.4", currentBuild: "41",
                                    defaults: Self.freshDefaults(), fetch: { Self.sample }, observeActivation: false)
        await checker.check()
        #expect(checker.available == Self.sample)
        let failing = UpdateChecker(enabled: true, currentVersion: "5.4", currentBuild: "42",
                                    defaults: Self.freshDefaults(), fetch: { nil }, observeActivation: false)
        await failing.check()
        #expect(failing.available == nil)
        #expect(failing.lastCheck != nil)
    }

    @Test func disabledCheckerNeverFetches() async {
        let counter = Counter()
        let checker = UpdateChecker(enabled: false, currentVersion: "5.4", currentBuild: "1",
                                    defaults: Self.freshDefaults(), fetch: { counter.hit(); return Self.sample },
                                    observeActivation: false)
        #expect(checker.checkIfNeeded() == nil)
        #expect(checker.checkNow() == nil)
        await checker.check()
        #expect(counter.count == 0)
        #expect(checker.available == nil)
    }

    @Test func dismissHidesThatBuildUntilANewerOne() async {
        let defaults = Self.freshDefaults()
        var next = Self.sample
        let box = Box(next)
        let checker = UpdateChecker(enabled: true, currentVersion: "5.4", currentBuild: "41", defaults: defaults,
                                    fetch: { box.value }, observeActivation: false)
        await checker.check()
        #expect(checker.showsBanner)
        checker.dismiss()
        #expect(!checker.showsBanner)
        #expect(checker.available != nil)  // Settings still offers it
        await checker.check()
        #expect(!checker.showsBanner)
        next.build = "43"
        box.value = next
        await checker.check()
        #expect(checker.showsBanner)
    }

    // MARK: Decoding

    @Test func decodesApiLatest() throws {
        let json = """
        {"version": "5.4", "build": "42",
         "manifest_url": "https://tube.clo0.net/b/abc/manifest.plist",
         "itms_url": "itms-services://?action=download-manifest&url=https%3A%2F%2Ftube.clo0.net%2Fb%2Fabc%2Fmanifest.plist",
         "published_at": "2026-12-11T10:00:00Z", "notes": "إصلاحات"}
        """
        let u = try #require(UpdateChecker.decode(Data(json.utf8)))
        #expect(u.version == "5.4" && u.build == "42")
        #expect(u.manifestURL == "https://tube.clo0.net/b/abc/manifest.plist")
        #expect(u.installURL?.scheme == "itms-services")
        #expect(u.publishedAt == "2026-12-11T10:00:00Z")
        #expect(u.notes == "إصلاحات")
    }

    @Test func decodesNullNotesAndNumericBuild() throws {
        let json = #"{"version":"5.4","build":42,"manifest_url":"https://x/m.plist","itms_url":"itms-services://?a","published_at":null,"notes":null}"#
        let u = try #require(UpdateChecker.decode(Data(json.utf8)))
        #expect(u.build == "42" && u.notes == nil && u.publishedAt == nil)
        #expect(UpdateChecker.decode(Data(#"{"error":"no build"}"#.utf8)) == nil)
        #expect(UpdateChecker.decode(Data("<html>".utf8)) == nil)
    }

    // MARK: Profile

    @Test func recognisesAdHocProfiles() throws {
        func profile(_ body: [String: Any]) throws -> Data {
            let plist = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
            return Data([0x30, 0x82, 0x01, 0x02]) + plist + Data([0x00, 0xA0, 0x82])  // CMS-ish wrapper
        }
        let adHoc = try profile(["ProvisionedDevices": ["00008140-0001"], "Entitlements": ["get-task-allow": false]])
        let development = try profile(["ProvisionedDevices": ["00008140-0001"], "Entitlements": ["get-task-allow": true]])
        let enterprise = try profile(["ProvisionsAllDevices": true, "Entitlements": ["get-task-allow": false]])
        let appStore = try profile(["Entitlements": ["get-task-allow": false]])
        #expect(UpdateChecker.isAdHocProfile(adHoc))
        #expect(!UpdateChecker.isAdHocProfile(development))
        #expect(!UpdateChecker.isAdHocProfile(enterprise))
        #expect(!UpdateChecker.isAdHocProfile(appStore))
        #expect(!UpdateChecker.isAdHocProfile(Data()))
        #expect(!UpdateChecker.isAdHocInstall())  // tests run as a Debug build in the simulator
    }

    // MARK: Helpers

    nonisolated static let sample = UpdateChecker.Update(
        version: "5.4", build: "42", manifestURL: "https://tube.clo0.net/b/abc/manifest.plist",
        itmsURL: "itms-services://?action=download-manifest&url=https%3A%2F%2Ftube.clo0.net%2Fb%2Fabc%2Fmanifest.plist")

    static func freshDefaults() -> UserDefaults {
        let name = "UpdateCheckerTests.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    nonisolated final class Clock: @unchecked Sendable {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    nonisolated final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.withLock { n } }
        func hit() { lock.withLock { n += 1 } }
    }

    nonisolated final class Box: @unchecked Sendable {
        var value: UpdateChecker.Update?
        init(_ value: UpdateChecker.Update?) { self.value = value }
    }
}
