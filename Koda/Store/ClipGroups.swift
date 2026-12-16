import Foundation
import os

// MARK: Grouping

/// Splits put their parts into groups of N, one folder each, so a whole group goes to Snapchat (which
/// takes 10 clips per upload) in one share.
nonisolated enum ClipGrouping {
    /// Snapchat's limit per upload, and the default.
    static let snapchatSize = 10
    static let presets = [10, 5, 8, 15, 20]
    static let customRange = 1...50
    /// The user's last choice in UserDefaults; 0 is "all in one folder".
    static let defaultsKey = "clipGroupSize"
    static let noGrouping = 0

    /// The saved choice as a group size; nil when the parts go in one folder.
    static func size(fromStored stored: Int) -> Int? {
        stored <= 0 ? nil : min(max(stored, customRange.lowerBound), customRange.upperBound)
    }

    /// How many parts are in each group: full groups of `size`, then what's left. One group when there
    /// is no grouping (`size` nil) or it holds them all.
    static func sizes(count: Int, size: Int?) -> [Int] {
        guard count > 0 else { return [] }
        guard let size, size > 0, size < count else { return [count] }
        let full = count / size
        let rest = count % size
        return Array(repeating: size, count: full) + (rest > 0 ? [rest] : [])
    }

    /// The 0-based index range of each group in `count` items.
    static func ranges(count: Int, size: Int?) -> [Range<Int>] {
        var start = 0
        return sizes(count: count, size: size).map { n in
            defer { start += n }
            return start..<(start + n)
        }
    }

    /// "Group 01 (1–10)" (in Arabic "مجموعة 01 (1–10)"): Western digits, the group number zero-padded
    /// (at least two digits) so group 10 sorts after group 2 in Files and share pickers.
    static func folderName(group: Int, groupCount: Int, firstPart: Int, lastPart: Int) -> String {
        let width = max(2, String(max(groupCount, group)).count)
        let number = String(group)
        let padded = String(repeating: "0", count: max(0, width - number.count)) + number
        let range = firstPart == lastPart ? String(firstPart) : "\(firstPart)–\(lastPart)"
        // Localized arguments come wrapped in bidi isolates, which `sanitize` would turn into spaces
        // ("( 1–10 )"); a file name needs none.
        let name = String(String.UnicodeScalarView(String(localized: "Group \(padded) (\(range))").unicodeScalars
            .filter { !(0x2066...0x2069).contains($0.value) }))
        return ClipStore.sanitize(name, fallback: "Group \(padded)")
    }

    /// "10 + 2", or "10 × 4 + 3" when there are many full groups, in the user's digits.
    static func breakdown(_ sizes: [Int], locale: Locale = .current) -> String {
        func f(_ n: Int) -> String { n.formatted(.number.locale(locale)) }
        guard let first = sizes.first else { return "" }
        let full = sizes.prefix { $0 == first }.count
        let rest = sizes.dropFirst(full)
        if full <= 3 { return sizes.map(f).joined(separator: " + ") }
        return (["\(f(first)) × \(f(full))"] + rest.map(f)).joined(separator: " + ")
    }

    /// The parts with their group and group folder set for groups of `size` (nil: one folder, no
    /// subfolders). Groups are cut in part order, so a group is always N clips in a row. One group
    /// keeps the flat layout: a single subfolder would only be one more tap in Files.
    static func assign(_ parts: [ClipPart], size: Int?) -> [ClipPart] {
        let sorted = parts.sorted { $0.number < $1.number }
        let ranges = ranges(count: sorted.count, size: size)
        guard ranges.count > 1 else {
            return sorted.map { var p = $0; p.group = nil; p.folder = nil; return p }
        }
        var result: [ClipPart] = []
        for (index, range) in ranges.enumerated() {
            let members = sorted[range]
            let name = folderName(group: index + 1, groupCount: ranges.count,
                                  firstPart: members.first!.number, lastPart: members.last!.number)
            for var part in members {
                part.group = index + 1
                part.folder = name
                result.append(part)
            }
        }
        return result
    }

    /// Moves each part's file in `base` from where `old` has it to where `new` wants it (same file
    /// names, only the group folders change: no re-encoding), then removes group folders left empty.
    /// A part whose file couldn't be moved keeps its old place, so the result always says where the
    /// files are.
    static func move(from old: [ClipPart], to new: [ClipPart], in base: URL) -> [ClipPart] {
        let fm = FileManager.default
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var result: [ClipPart] = []
        for part in new {
            guard let previous = before[part.id] else { continue }
            let src = location(of: previous, in: base)
            let dst = location(of: part, in: base)
            if src.standardizedFileURL == dst.standardizedFileURL { result.append(part); continue }
            do {
                try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: src, to: dst)
                result.append(part)
            } catch {
                clipLog.error("couldn't move a clip into its group: \(error.localizedDescription, privacy: .public)")
                result.append(previous)
            }
        }
        let inUse = Set(result.compactMap(\.folder))
        for name in Set(old.compactMap(\.folder)).subtracting(inUse) {
            removeIfEmpty(base.appendingPathComponent(name, isDirectory: true))
        }
        return result
    }

    static func location(of part: ClipPart, in base: URL) -> URL {
        let dir = part.folder.map { base.appendingPathComponent($0, isDirectory: true) } ?? base
        return dir.appendingPathComponent(part.fileName)
    }

    /// Removes a group folder once nothing (apart from Finder/Files litter) is left in it.
    static func removeIfEmpty(_ dir: URL) {
        let fm = FileManager.default
        guard let left = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        if left.allSatisfy({ $0 == ".DS_Store" }) { try? fm.removeItem(at: dir) }
    }
}

/// One group of a split video's parts: what goes to Snapchat in one upload.
nonisolated struct ClipGroup: Identifiable, Hashable, Sendable {
    /// 1-based.
    var number: Int
    var parts: [ClipPart]
    var id: Int { number }
    var duration: Double { parts.reduce(0) { $0 + $1.duration } }
}

nonisolated extension ClipFolder {
    /// The parts by group, in order. Splits made before grouping (and ones in one folder) are one group.
    var groups: [ClipGroup] {
        let sorted = parts.sorted { $0.number < $1.number }
        var result: [ClipGroup] = []
        for part in sorted {
            let number = part.group ?? 1
            if let i = result.firstIndex(where: { $0.number == number }) { result[i].parts.append(part) }
            else { result.append(ClipGroup(number: number, parts: [part])) }
        }
        return result.sorted { $0.number < $1.number }
    }

    var isGrouped: Bool { groups.count > 1 }

    func isShared(_ group: Int) -> Bool { sharedGroups?.contains(group) == true }

    /// The first group not shared yet, for going through them one upload at a time.
    var nextUnsharedGroup: ClipGroup? { groups.first { !isShared($0.number) } }

    var sharedGroupCount: Int { groups.filter { isShared($0.number) }.count }

    func urls(of group: ClipGroup) -> [URL] { group.parts.map(url(of:)) }
}
