import Foundation

// Keep the project index as the identity even when the displayed position changes.
struct SampleTableRow: Identifiable {
    enum Gating: Int { case shared, independent, pending }

    let id: Int
    let file, label, group: String
    let color: UInt32
    let groupRank: Int?
    let acquired: Int
    let gating: Gating
    let well: String?

    init(id: Int, sample: Sample, group: String, color: UInt32, independent: Bool, readWell: Bool, groupRank:Int? = nil) {
        self.id = id
        file = sample.file
        label = sample.label
        self.group = group
        self.groupRank = groupRank
        self.color = color
        acquired = sample.acquired ?? sample.stats[0].count
        gating = sample.pending == true ? .pending : (independent ? .independent : .shared)
        well = readWell ? Self.plateWell(in: label) : nil
    }

    // Accept one standalone well token, including embedded names like Run_3_E02_009.
    private static func plateWell(in name: String) -> String? {
        var result: String?
        for token in name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            guard (2...3).contains(token.utf8.count), let row = token.first?.uppercased(),
                  ("A"..."P").contains(row), row.utf8.count == 1,
                  let column = Int(token.dropFirst()), (1...24).contains(column) else { continue }
            if result != nil { return nil }
            result = row + String(format: "%02d", column)
        }
        return result
    }
}

struct SampleTableSort: SortComparator {
    enum Field: String, CaseIterable { case name, group, acquired, gating, well, imported }
    var field: Field
    var order: SortOrder = .forward

    func compare(_ a: SampleTableRow, _ b: SampleTableRow) -> ComparisonResult {
        let numbers = ComparableComparator<Int>()
        let primary: ComparisonResult
        switch field {
        case .name:
            primary = a.label.localizedStandardCompare(b.label)
        case .group:
            if a.group.isEmpty != b.group.isEmpty { return a.group.isEmpty ? .orderedDescending : .orderedAscending }
            if let x = a.groupRank, let y = b.groupRank {primary = numbers.compare(x,y)}
            else {primary = a.group.localizedStandardCompare(b.group)}
        case .acquired:
            primary = numbers.compare(a.acquired, b.acquired)
        case .gating:
            primary = numbers.compare(a.gating.rawValue, b.gating.rawValue)
        case .well:
            if (a.well == nil) != (b.well == nil) { return a.well == nil ? .orderedDescending : .orderedAscending }
            primary = (a.well ?? "").compare(b.well ?? "")
        case .imported:
            primary = numbers.compare(a.id, b.id)
        }
        if primary != .orderedSame {
            if order == .forward { return primary }
            return primary == .orderedAscending ? .orderedDescending : .orderedAscending
        }
        // Within each group (also when reversed), keep tube numbers ascending.
        let name = field == .name ? .orderedSame : a.label.localizedStandardCompare(b.label)
        return name == .orderedSame ? numbers.compare(a.id, b.id) : name
    }
}
