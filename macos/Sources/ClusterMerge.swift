import Foundation

extension ClusterRun {
    // Collapse selected labels into the first selected position. The surviving
    // labels retain their order, regardless of table sorting or sample filters.
    func merging(_ selected:Set<Int>, in doc:Project) throws -> Report {
        guard current(doc), selected.count >= 2, let first = selected.min(),
              selected.allSatisfy({(0..<options.k).contains($0)}),
              var data = result.assignments else {throw Failure("Invalid cluster selection")}
        var next = options
        next.k -= selected.count - 1
        next.sourceID = id
        next.mergedGroups = selected.sorted()
        next.stability = false
        var mapping = [Int](), index = 0
        for j in 0..<options.k {
            if selected.contains(j), j != first {mapping.append(first)}
            else {mapping.append(index); index += 1}
        }

        var output = result
        var totals = [Int](repeating:0,count:options.k)
        for i in output.rows.indices {
            guard let sizes = output.rows[i].sizes else {throw Failure("Missing cluster counts")}
            var sizesAfter = [Int](repeating:0,count:next.k)
            for j in sizes.indices {
                sizesAfter[mapping[j]] += sizes[j]
                totals[j] += sizes[j]
            }
            output.rows[i].sizes = sizesAfter
        }
        // Profiles are arithmetic means of the same standardized feature space.
        // Heatmap medians and percentiles must instead be recomputed from events.
        var profiles = Array(repeating:[Double](repeating:0,count:options.features.count),count:next.k)
        let count = selected.reduce(0){$0 + totals[$1]}
        for j in mapping.indices {
            if !selected.contains(j) {profiles[mapping[j]] = result.profiles[j]; continue}
            guard count > 0 else {continue}
            for c in options.features.indices {
                profiles[first][c] += result.profiles[j][c] * Double(totals[j]) / Double(count)
            }
        }
        output.profiles = profiles
        data.withUnsafeMutableBytes { bytes in
            let ids = bytes.bindMemory(to:UInt32.self)
            for j in stride(from:2,to:ids.count,by:3) {ids[j] = UInt32(mapping[Int(ids[j])])}
        }
        output.assignments = data
        output.nodeGroups = result.nodeGroups?.map {mapping[$0]}
        output.agreement = nil
        output.markerMedians = nil
        output.heat = nil
        return Report(options:next,result:output)
    }
}

extension Bridge {
    func merge(_ doc:Project, run:ClusterRun, groups:Set<Int>, token:Int,
               progress:(AnalysisProgress)->Void) throws -> Report {
        let updated = try run.merging(groups,in:doc)
        guard ticket() == token else {throw CancellationError()}
        progress(AnalysisProgress(stage:"medians"))
        let temp = ClusterRun(updated,doc,name:run.name)
        let summary = try markerSummary(doc,run:temp,token:token)
        var result = updated.result
        result.markerMedians = summary.medians
        result.heat = summary.percentiles
        try result.validate(updated.options,doc)
        return Report(options:updated.options,result:result)
    }
}

extension Bridge {
    // Profile channels never participate in the fit. Each channel has its own
    // percentile scale, so existing columns can be reused without rescaling.
    func updateMarkers(_ doc:Project, run:ClusterRun, markers:[String], token:Int) throws -> Report {
        let old = run.options.markers ?? run.options.features
        var options = run.options
        options.markers = markers
        var result = run.result
        let available = result.markerMedians != nil && result.heat != nil ? old : []
        let missing = markers.filter { !available.contains($0) }
        var added = (medians:[[Double]](),percentiles:[[Double]]())
        if !missing.isEmpty {
            var partial = options
            partial.markers = missing
            var data = result
            data.markerMedians = nil; data.heat = nil
            let request = ClusterRun(Report(options:partial,result:data),doc,name:run.name)
            added = try markerSummary(doc,run:request,token:token)
        }
        let columns = available + missing
        let indices = try markers.map { name -> Int in
            guard let i = columns.firstIndex(of:name) else {throw Failure("Missing marker")}
            return i
        }
        func assemble(_ saved:[[Double]]?, _ extra:[[Double]]) throws -> [[Double]] {
            try (0..<options.k).map { j in
                let row = (available.isEmpty ? [] : saved?[j] ?? []) + (missing.isEmpty ? [] : extra[j])
                if row.isEmpty {return []}
                guard row.count == columns.count else {throw Failure("Missing marker values")}
                return indices.map {row[$0]}
            }
        }
        result.markerMedians = try assemble(result.markerMedians,added.medians)
        result.heat = try assemble(result.heat,added.percentiles)
        try result.validate(options,doc)
        return Report(options:options,result:result)
    }
}
