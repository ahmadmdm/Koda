import AVFoundation
import Foundation
import Testing
@testable import Koda

@Suite struct ClipGroupMathTests {
    @Test func countsAndRemainders() {
        #expect(ClipGrouping.sizes(count: 12, size: 10) == [10, 2])
        #expect(ClipGrouping.sizes(count: 23, size: 10) == [10, 10, 3])
        #expect(ClipGrouping.sizes(count: 20, size: 10) == [10, 10])
        #expect(ClipGrouping.sizes(count: 13, size: 5) == [5, 5, 3])
        #expect(ClipGrouping.sizes(count: 0, size: 10) == [])
    }

    @Test func oneClipPerGroup() {
        #expect(ClipGrouping.sizes(count: 4, size: 1) == [1, 1, 1, 1])
        #expect(ClipGrouping.ranges(count: 3, size: 1) == [0..<1, 1..<2, 2..<3])
    }

    @Test func groupAsBigAsTheSplitIsOneGroup() {
        #expect(ClipGrouping.sizes(count: 7, size: 10) == [7])
        #expect(ClipGrouping.sizes(count: 10, size: 10) == [10])
        #expect(ClipGrouping.sizes(count: 7, size: nil) == [7])
    }

    @Test func ranges() {
        #expect(ClipGrouping.ranges(count: 12, size: 5) == [0..<5, 5..<10, 10..<12])
    }

    @Test func storedChoice() {
        #expect(ClipGrouping.size(fromStored: 0) == nil)
        #expect(ClipGrouping.size(fromStored: 10) == 10)
        #expect(ClipGrouping.size(fromStored: 500) == 50)
        #expect(ClipGrouping.size(fromStored: -3) == nil)
    }

    @Test func breakdown() {
        let en = Locale(identifier: "en_US")
        #expect(ClipGrouping.breakdown([10, 2], locale: en) == "10 + 2")
        #expect(ClipGrouping.breakdown([10, 10, 10, 10, 3], locale: en) == "10 × 4 + 3")
        #expect(ClipGrouping.breakdown([5, 5, 5, 5], locale: en) == "5 × 4")
        #expect(ClipGrouping.breakdown([12], locale: en) == "12")
        let ar = ClipGrouping.breakdown([10, 2], locale: Locale(identifier: "ar_SA"))
        #expect(ar.contains("١٠") && ar.contains("٢"))
    }
}

@Suite struct ClipGroupNamingTests {
    @Test func folderNames() {
        let first = ClipGrouping.folderName(group: 1, groupCount: 3, firstPart: 1, lastPart: 10)
        let second = ClipGrouping.folderName(group: 2, groupCount: 3, firstPart: 11, lastPart: 20)
        let last = ClipGrouping.folderName(group: 12, groupCount: 12, firstPart: 111, lastPart: 111)
        #expect(first.contains("01") && first.contains("1–10"))
        #expect(second.contains("02") && second.contains("11–20"))
        #expect(last.contains("12") && last.contains("(111)"))
        #expect(!first.contains("( ") && !first.contains(" )"))
        #expect(first < second)
        // Group 2 sorts before group 10.
        #expect(ClipGrouping.folderName(group: 2, groupCount: 10, firstPart: 3, lastPart: 4)
                < ClipGrouping.folderName(group: 10, groupCount: 10, firstPart: 19, lastPart: 20))
        // Valid in Files and Western digits.
        for name in [first, second, last] {
            #expect(!name.contains("/") && !name.contains(":") && !name.hasPrefix("."))
            #expect(!name.unicodeScalars.contains { (0x0660...0x0669).contains($0.value) || (0x06F0...0x06F9).contains($0.value) })
        }
    }

    @Test func assignPutsPartsInFolders() {
        let parts = (1...23).map { part($0) }
        let grouped = ClipGrouping.assign(parts.shuffled(), size: 10)
        #expect(grouped.map(\.number) == Array(1...23))
        #expect(grouped.map { $0.group ?? 0 } == Array(repeating: 1, count: 10) + Array(repeating: 2, count: 10) + Array(repeating: 3, count: 3))
        #expect(Set(grouped.compactMap(\.folder)).count == 3)
        #expect(grouped[22].folder?.contains("21–23") == true)
    }

    @Test func oneGroupStaysFlat() {
        let parts = (1...7).map { part($0) }
        #expect(ClipGrouping.assign(parts, size: 10).allSatisfy { $0.folder == nil && $0.group == nil })
        #expect(ClipGrouping.assign(parts, size: nil).allSatisfy { $0.folder == nil && $0.group == nil })
    }

    @Test func groupsOfAFolder() {
        var folder = folder(parts: ClipGrouping.assign((1...12).map { part($0) }, size: 5))
        #expect(folder.groups.map(\.parts.count) == [5, 5, 2])
        #expect(folder.isGrouped)
        #expect(folder.nextUnsharedGroup?.number == 1)
        folder.sharedGroups = [1]
        #expect(folder.nextUnsharedGroup?.number == 2)
        #expect(folder.sharedGroupCount == 1)
        folder.sharedGroups = [1, 2, 3]
        #expect(folder.nextUnsharedGroup == nil)
        #expect(folder.urls(of: folder.groups[2]).map(\.lastPathComponent) == ["p11.mp4", "p12.mp4"])
        #expect(folder.url(of: folder.parts[0]).deletingLastPathComponent().lastPathComponent == folder.parts[0].folder)
    }

    /// clips.json from before groups: no group fields. It still decodes, as one group, files at the top.
    @Test func oldFlatSplitsStillLoad() throws {
        let json = """
        [{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","videoId":"abc","title":"Talk","channel":"Ch",
          "folderName":"Talk","partLength":60,"date":0,
          "parts":[{"number":1,"fileName":"Talk - Part 1 of 2.mp4","start":0,"duration":60,"bytes":10},
                   {"number":2,"fileName":"Talk - Part 2 of 2.mp4","start":60,"duration":30,"bytes":5}]}]
        """
        let folders = try JSONDecoder().decode([ClipFolder].self, from: Data(json.utf8))
        let folder = try #require(folders.first)
        #expect(folder.groupSize == nil && folder.sharedGroups == nil)
        #expect(folder.groups.count == 1 && folder.groups[0].parts.count == 2)
        #expect(!folder.isGrouped)
        #expect(folder.nextUnsharedGroup?.number == 1)
        #expect(folder.url(of: folder.parts[0]) == folder.url.appendingPathComponent("Talk - Part 1 of 2.mp4"))
        // And it round-trips with the new fields.
        var regrouped = folder
        regrouped.parts = ClipGrouping.assign(folder.parts, size: 1)
        regrouped.groupSize = 1
        let again = try JSONDecoder().decode(ClipFolder.self, from: JSONEncoder().encode(regrouped))
        #expect(again == regrouped && again.groups.count == 2)
    }

    @Test func regroupingMovesFilesWithoutReencoding() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ClipGroups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let flat = (1...5).map { part($0) }
        for p in flat { try Data("clip \(p.number)".utf8).write(to: base.appendingPathComponent(p.fileName)) }

        // Flat → groups of 2: three folders 2/2/1.
        let byTwo = ClipGrouping.move(from: flat, to: ClipGrouping.assign(flat, size: 2), in: base)
        #expect(byTwo.map { $0.group ?? 0 } == [1, 1, 2, 2, 3])
        #expect(try dirs(in: base).count == 3)
        for p in byTwo { #expect(FileManager.default.fileExists(atPath: ClipGrouping.location(of: p, in: base).path)) }
        #expect(try String(contentsOf: ClipGrouping.location(of: byTwo[4], in: base), encoding: .utf8) == "clip 5")

        // Groups of 2 → groups of 3: old folders that are left empty go.
        let byThree = ClipGrouping.move(from: byTwo, to: ClipGrouping.assign(byTwo, size: 3), in: base)
        #expect(byThree.map { $0.group ?? 0 } == [1, 1, 1, 2, 2])
        #expect(try dirs(in: base).count == 2)
        for p in byThree { #expect(FileManager.default.fileExists(atPath: ClipGrouping.location(of: p, in: base).path)) }

        // → one folder: back to the flat layout.
        let none = ClipGrouping.move(from: byThree, to: ClipGrouping.assign(byThree, size: nil), in: base)
        #expect(none.allSatisfy { $0.folder == nil })
        #expect(try dirs(in: base).isEmpty)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: base.path)) == Set(flat.map(\.fileName)))
    }

    @Test func aMissingFileKeepsItsPlace() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ClipGroups-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let flat = (1...4).map { part($0) }
        for p in flat.dropLast() { try Data().write(to: base.appendingPathComponent(p.fileName)) }
        let moved = ClipGrouping.move(from: flat, to: ClipGrouping.assign(flat, size: 2), in: base)
        #expect(moved.count == 4)
        #expect(moved[3].folder == nil && moved[3].group == nil)
        #expect(moved[2].folder != nil)
    }

    private func part(_ n: Int) -> ClipPart {
        ClipPart(number: n, fileName: "p\(n).mp4", start: Double(n - 1) * 60, duration: 60, bytes: 1)
    }

    private func folder(parts: [ClipPart]) -> ClipFolder {
        ClipFolder(id: UUID(), videoId: "v", title: "T", channel: "C", thumbnailURL: nil, folderName: "T",
                   partLength: 60, date: .now, parts: parts, groupSize: 5, sharedGroups: [])
    }

    private func dirs(in base: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
    }
}

@Suite(.serialized) struct ClipGroupSplitTests {
    /// A generated 25 s video in 2 s parts, 5 per group: 13 parts in three folders of 5, 5 and 3.
    @Test(.timeLimit(.minutes(4))) func splitsIntoGroupFolders() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ClipGroupSplit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("source.mp4")
        try await TestVideo.write(to: source, seconds: 25)
        let duration = try await AVURLAsset(url: source).load(.duration).seconds
        let plan = ClipPlan.parts(duration: duration, partLength: 2)
        #expect(plan.count == 13)

        let root = dir.appendingPathComponent("Clips", isDirectory: true)
        let result = try await ClipSplitter.writeSplit(of: source, plan: plan, title: "Group Test", groupSize: 5, root: root) { _, _ in }
        #expect(result.parts.count == 13)
        #expect(result.parts.map { $0.group ?? 0 } == Array(repeating: 1, count: 5) + Array(repeating: 2, count: 5) + Array(repeating: 3, count: 3))

        // Only the named folder is left in Clips: no hidden staging folder.
        let fm = FileManager.default
        #expect(try fm.contentsOfDirectory(atPath: root.path) == [result.folderName])
        let base = root.appendingPathComponent(result.folderName, isDirectory: true)
        let groupDirs = try fm.contentsOfDirectory(atPath: base.path).sorted()
        #expect(groupDirs.count == 3)
        #expect(groupDirs == Array(Set(result.parts.compactMap(\.folder))).sorted())
        let counts = try groupDirs.map { try fm.contentsOfDirectory(atPath: base.appendingPathComponent($0).path).filter { $0.hasSuffix(".mp4") }.count }
        #expect(counts == [5, 5, 3])
        for part in result.parts {
            let url = ClipGrouping.location(of: part, in: base)
            #expect(fm.fileExists(atPath: url.path), "\(part.fileName)")
            #expect(url.deletingLastPathComponent().lastPathComponent == part.folder)
        }
        // The first group holds parts 1–5 in order.
        let firstGroup = try fm.contentsOfDirectory(atPath: base.appendingPathComponent(groupDirs[0]).path).sorted()
        #expect(firstGroup == result.parts.prefix(5).map(\.fileName))
    }
}
