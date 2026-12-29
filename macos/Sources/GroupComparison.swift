import Foundation

struct GroupComparisonInput: Encodable, Equatable {
    let groups: [[Double]]
    let paired, rank: Bool
}

struct GroupComparisonResult: Decodable {
    struct Summary: Decodable {
        let n:Int
        let mean, sd, sem, low, high, median, q1, q3, lower, upper:Double?
        func interval(_ plot:String) -> (Double,Double)? {
            guard let mean, let sd, let sem, let low, let high else {return nil}
            switch plot {
            case "sd": return (mean-sd,mean+sd)
            case "sem": return (mean-sem,mean+sem)
            case "ci": return (low,high)
            default: return nil
            }
        }
    }
    struct Test: Decodable {
        let method:String
        let left, right, nonzero:Int?
        let statistic, p, adjusted:Double?
        let issue:String?
    }
    let summaries:[Summary]
    let tests:[Test]
}

struct ComparisonSource {
    let table:StatTable
    let gates:[String], columns:[StatColumn]
    let gate:String, column:StatColumn, channel:String?
    let settings:GroupComparisonSettings

    init?(_ table:StatTable) {
        guard let result = table.result, table.waiting != true else {return nil}
        let options = table.options, settings = table.comparison ?? GroupComparisonSettings()
        var seen = Set<String>()
        let gates = result.rows.map{$0.gate ?? options.parent}.filter{seen.insert($0).inserted}
        let all = result.statAxes == nil ? ["count","mean","median"].map{StatColumn(key:$0)} : options.displayColumns
        let columns = all.filter{!StatMetric.intensity.contains($0.key) || !options.features.isEmpty}
        guard let firstGate = gates.first, let firstColumn = columns.first else {return nil}
        self.table = table
        self.settings = settings
        self.gates = gates
        self.columns = columns
        gate = gates.first(where:{$0 == settings.gate}) ?? firstGate
        let selected = columns.first{$0.key == settings.method && $0.reference == settings.reference} ?? firstColumn
        column = selected
        channel = StatMetric.intensity.contains(selected.key)
            ? options.features.first(where:{$0 == settings.channel}) ?? options.features.first : nil
    }
}

struct ComparisonData {
    enum Missing {
        case gate, reference, undefined, duplicate
    }
    struct Tube: Identifiable {
        let id:Int
        let file, sha, group, subject:String
        let value:Double?
        let missing:Missing?
    }
    struct Point {
        let subject:String
        let value:Double
        let tubes:Int
    }
    let rows:[Tube]
    let groups, selected:[String]
    let points:[[Point]]
    let conflict:Set<String>
    let incomplete:Set<String>
    let input:GroupComparisonInput
    var usable:Bool { selected.count >= 2 && conflict.isEmpty && points.contains{!$0.isEmpty} }
    var merged:Int { points.flatMap{$0}.reduce(0){$0 + $1.tubes - 1} }

    init(_ source:ComparisonSource, _ doc:Project) {
        let table = source.table, settings = source.settings, column = source.column
        let feature = source.channel.flatMap{table.options.features.firstIndex(of:$0)} ?? 0
        var byIndex = [Int:SummaryRow]()
        for row in table.result?.rows ?? [] where (row.gate ?? table.options.parent) == source.gate {
            byIndex[row.index] = row
        }
        var seen = Set<String>()
        let tubes:[Tube] = table.options.indices.compactMap { i in
            guard doc.fingerprints.indices.contains(i), doc.paths.indices.contains(i) else {return nil}
            let sha = doc.fingerprints[i], row = byIndex[i]
            let missing:Missing?
            var value:Double?
            if !seen.insert(sha).inserted {missing = .duplicate}
            else if let row, row.missing != true {
                if let ref = column.reference, row.comparison(ref).refMissing == true {
                    missing = .reference
                } else if let v = row.value(column.key,feature,reference:column.reference ?? 0), v.isFinite {
                    value = v
                    missing = nil
                } else {missing = .undefined}
            } else {missing = .gate}
            return Tube(id:i,file:URL(fileURLWithPath:doc.paths[i]).lastPathComponent,sha:sha,
                        group:doc.sampleGroups?[sha] ?? "",subject:doc.biologicalIDs?[sha] ?? "",
                        value:value,missing:missing)
        }
        rows = tubes
        let names = Set(tubes.map(\.group)).subtracting([""]).sorted()
        groups = names
        let active = names.filter{!settings.excluded.contains($0)}
        selected = active
        // A biological unit has equal weight irrespective of its event or tube count.
        var buckets = [String:[String:[Double]]]()
        var owners = [String:Set<String>]()
        for row in tubes where !row.group.isEmpty && !settings.excluded.contains(row.group) && !row.subject.isEmpty {
            guard let value = row.value else {continue}
            buckets[row.group,default:[:]][row.subject,default:[]].append(value)
            owners[row.subject,default:[]].insert(row.group)
        }
        let unmatched = Set(owners.keys.filter{owners[$0]?.count != active.count})
        incomplete = settings.paired ? unmatched : []
        conflict = settings.paired ? [] : Set(owners.keys.filter{(owners[$0]?.count ?? 0) > 1})
        let series = active.map { group -> [Point] in
            let map = buckets[group] ?? [:]
            return map.keys.sorted().compactMap { key in
                guard !settings.paired || !unmatched.contains(key), let values = map[key] else {return nil}
                return Point(subject:key,value:values.reduce(0,+) / Double(values.count),tubes:values.count)
            }
        }
        points = series
        input = GroupComparisonInput(groups:series.map{$0.map(\.value)},paired:settings.paired,rank:settings.rank)
    }

    // Prism Column table. Matched subjects occupy the same row in every column.
    func wide(header:Bool) -> String {
        guard usable else {return ""}
        var lines = header ? [selected.map(Self.field).joined(separator:"\t")] : []
        for i in 0..<(points.map(\.count).max() ?? 0) {
            lines.append(points.map{$0.indices.contains(i) ? String($0[i].value) : ""}.joined(separator:"\t"))
        }
        return lines.joined(separator:"\n")
    }
    static func field(_ text:String) -> String {
        let value = text.components(separatedBy:.newlines.union(.init(charactersIn:"\t"))).joined(separator:" ")
        return ["=","+","-","@"].contains(String(value.trimmingCharacters(in:.whitespaces).prefix(1))) ? "'" + value : value
    }
}
