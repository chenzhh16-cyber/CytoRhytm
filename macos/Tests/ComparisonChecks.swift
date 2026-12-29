import Foundation

// Compile with -D MAPTEST and all native sources. Run with the worker in
// Resources/CytoEngine and a fresh temporary directory as the sole argument.
@main
enum ComparisonChecks {
    static func main() throws {
        signal(SIGPIPE,SIG_IGN)
        let dir = URL(fileURLWithPath:CommandLine.arguments[1])
        var doc = Project()
        doc.schema = 3
        let values = [0,4,0,7,9,11,5,1,2,8]
        let names = ["A","A","A","B","B","A","B","B","","A"]
        let ids = ["M1","M1","M2","M2","M1","M3","M4","","M5","M6"]
        doc.paths = values.indices.map{dir.appendingPathComponent("tube\($0).fcs").path}
        doc.fingerprints = values.indices.map{String(format:"%064d",$0)}
        doc.sampleGroups = [:]
        doc.biologicalIDs = [:]
        for i in values.indices {
            let sha = doc.fingerprints[i]
            if !names[i].isEmpty {doc.sampleGroups?[sha] = names[i]}
            if !ids[i].isEmpty {doc.biologicalIDs?[sha] = ids[i]}
        }
        let rows = values.indices.map { i in
            SummaryRow(index:i,count:i == 9 ? 0 : values[i],means:[],medians:[],gate:"G",parentGate:"All",
                       grandGate:nil,missing:i == 9,refMissing:i == 1,intersection:nil,refCount:nil,
                       pctReference:i == 1 ? nil : 12,pctTarget:nil,pctParent:nil,pctGrand:nil,
                       pctTotal:nil,metrics:[],comparisons:nil)
        }
        let options = AnalysisOptions(kind:.statistics,indices:Array(values.indices),features:[],parent:"G",
                                      methods:["count","pctReference","pctGrand"],reference:"R")
        let result = AnalysisResult(rows:rows,cycles:[],profiles:[],statAxes:[])
        var table = StatTable(name:"Example",options:options,result:result)
        let independent = ComparisonData(ComparisonSource(table)!,doc)
        precondition(independent.conflict == ["M1","M2"] && !independent.usable)
        table.comparison = GroupComparisonSettings(paired:true)
        doc.tables = [table]
        let path = dir.appendingPathComponent("paired.cytorhytm")
        try doc.save(path)
        let saved = try Project.open(path)
        precondition(saved == doc)
        let data = ComparisonData(ComparisonSource(saved.currentTable!)!,saved)
        precondition(data.usable && data.merged == 1 && data.incomplete == ["M3","M4"])
        precondition(data.rows[9].missing == .gate && data.rows[2].value == 0)
        precondition(data.input.groups == [[2,0],[9,7]])
        precondition(data.wide(header:true) == "A\tB\n2.0\t9.0\n0.0\t7.0")
        precondition(data.wide(header:false) == "2.0\t9.0\n0.0\t7.0")
        table.comparison?.method = "pctReference"
        table.comparison?.reference = 0
        precondition(ComparisonData(ComparisonSource(table)!,doc).rows[1].missing == .reference)
        table.comparison?.method = "pctGrand"
        table.comparison?.reference = nil
        precondition(ComparisonData(ComparisonSource(table)!,doc).rows[2].missing == .undefined)
        doc.biologicalIDs?[doc.fingerprints[3]] = "M7"
        doc.biologicalIDs?[doc.fingerprints[4]] = "M8"
        doc.biologicalIDs?[doc.fingerprints[6]] = nil
        table.comparison = nil
        let unpaired = ComparisonData(ComparisonSource(table)!,doc)
        precondition(unpaired.usable && unpaired.wide(header:false) == "2.0\t7.0\n0.0\t9.0\n11.0\t")
        let bridge = Bridge()
        defer {bridge.shutdown()}
        let raw = try bridge.queue.sync {try bridge.compareGroups(data.input,bridge.ticket())}
        let report = try JSONDecoder().decode(GroupComparisonResult.self,from:raw)
        precondition(report.summaries.map(\.n) == [2,2] && report.summaries[0].mean == 1)
        precondition(report.tests.first?.issue == "constant")
        print("Comparison checks passed. Project persistence, missing gates, ID conflicts, matching, technical means, Prism and worker.")
    }
}
