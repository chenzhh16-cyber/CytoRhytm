import SwiftUI

struct ExploreWorkbench: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    private var hasRuns: Bool { m.project.cluster != nil || m.project.embeddingIndex != nil }
    var body: some View {
        if m.editingExploration || !hasRuns {
            ExploreSetup(m:m,frame:frame,canCancel:hasRuns)
        } else {
            VStack(spacing:0) {
                if m.mapOpen { UMAPPreparationBar(m:m) }
                HStack(spacing:14) {
                    Picker("",selection:Binding(get:{m.panel},set:m.navigate)) {
                        Text("UMAP").tag(Panel.umap)
                        Text(m.tr("Populations","分群")).tag(Panel.clusters)
                    }.labelsHidden().pickerStyle(.segmented).frame(width:180)
                    if !m.mapOpen || m.linked != nil, let run = m.project.cluster {
                        Menu {
                            ForEach(m.project.clusterRuns ?? []) { item in
                                Button(item.name + " · " + m.gateLabel(item.options.parent)) {
                                    m.selectClustering(item.id)
                                }
                            }
                        } label: { Text(run.name).lineLimit(1) }.frame(maxWidth:215)
                        Text(m.gateLabel(run.options.parent)).lineLimit(1)
                        if !run.current(m.project) {
                            Text(m.tr("Historical result","历史结果")).foregroundStyle(.orange)
                        }
                    }
                    Spacer(minLength:0)
                    if m.mapOpen, let i = m.project.embeddingIndex, let run = m.project.embeddings?[i] {
                        RemoveEmbeddingButton(m:m,run:run)
                    }
                    if m.mapOpen ? m.project.embeddingIndex != nil : m.project.cluster != nil {
                        Button { m.copyExploration = true; m.editingExploration = true } label: {
                            Label(m.tr("Edit a copy","复制并调整"),systemImage:"doc.on.doc")
                        }.buttonStyle(ActionStyle(plain:true))
                    }
                    Button { m.copyExploration = false; m.editingExploration = true } label: {
                        Label(m.tr("New analysis","新建探索"),systemImage:"plus")
                    }.buttonStyle(ActionStyle(primary:true))
                }.padding(.horizontal,20).frame(height:Theme.bar)
                Divider()
                if m.mapOpen, let map = m.linked, let run = m.project.embeddings?[map.index] {
                    if !run.current(m.project) {
                        HStack(spacing:10) {
                            Label(m.tr("Saved coordinates · inputs changed","已保留原坐标，分析条件已变更"),
                                  systemImage:"clock.arrow.circlepath").foregroundStyle(.orange)
                            Text(m.tr("Use a new fit to create child gates.","如需创建子门，请另算一份。")).supporting()
                            Spacer()
                            RecomputeMapButton(m:m,run:run)
                        }.padding(.horizontal,18).frame(height:38).background(Color.orange.opacity(0.08))
                    }
                    MapResults(m:m,frame:frame,map:map,run:run)
                } else if !m.mapOpen, let run = m.project.cluster, let link = m.population, run.id == link.id {
                    PopulationResults(m:m,tasks:m.calculations,frame:frame,run:run,link:link).id(run.id)
                } else {
                    ExplorePlaceholder(m:m,tasks:m.calculations)
                }
            }.canvasPane().onChange(of:m.mapOpen,initial:true) { _,open in
                if open { m.checkUMAP() }
            }
        }
    }
}

private struct ExplorePlaceholder:View {
    @ObservedObject var m:Workspace
    @ObservedObject var tasks:BackgroundCalculations
    var body: some View {
        VStack(spacing:12) {
            if tasks.contains(m.mapOpen ? .map : .population) || m.busy != nil {
                ProgressView()
                Text(m.tr("Linking events…","正在关联事件…")).supporting()
            } else if m.mapOpen, let index = m.project.embeddingIndex {
                Text(m.tr("UMAP coordinates saved","UMAP 坐标已保留")).sectionHeading()
                Button(m.tr("Reload plot","重新加载图形")) { m.displayMap(index) }
                    .buttonStyle(ActionStyle())
            } else if !m.mapOpen, m.project.cluster != nil {
                Button(m.tr("Reload populations","重新加载分群结果")) { m.refreshPopulation() }
                    .buttonStyle(ActionStyle())
            } else {
                Text(m.mapOpen ? m.tr("No UMAP coordinates yet","还没有 UMAP 坐标") : m.tr("No populations yet","还没有分群结果")).sectionHeading()
                Button(m.tr("Set up analysis","设置分析参数")) { m.copyExploration = false; m.editingExploration = true }
                    .buttonStyle(ActionStyle())
            }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

struct SamplingPlan {
    var mode = 1 // 0 all, 1 balanced total, 2 uniform per-tube cap, 3 custom
    var n: String
    var custom = [Int:String]()
    var cap: Int { mode == 0 ? 0 : Int(n).flatMap{(1...2147483647).contains($0) ? $0 : nil} ?? 0 }
    func quotas(_ counts:[Int:Int]) -> [Int:Int] {
        if mode == 0 {return counts}
        if mode == 2 {return counts.mapValues{min($0,cap)}}
        if mode == 3 {
            var result = counts
            for (i,count) in counts {
                if let text = custom[i] {result[i] = max(0,min(count,Int(text) ?? 0))}
            }
            return result
        }
        let order = counts.keys.sorted{ (counts[$0]!, $0) < (counts[$1]!, $1) }
        var remaining = min(cap,counts.values.reduce(0,+)), result = [Int:Int]()
        for (j,i) in order.enumerated() {
            let q = min(counts[i]!,remaining/(order.count-j))
            result[i] = q; remaining -= q
        }
        return result
    }
    func valid(_ counts:[Int:Int]) -> Bool {
        if mode == 3 {
            return counts.allSatisfy { i,count in
                guard let text = custom[i] else {return true}
                return (0...count).contains(Int(text) ?? -1)
            }
        }
        return mode == 0 || (cap > 0 && (mode == 2 || cap >= counts.values.filter{$0>0}.count))
    }
    func limits(_ counts:[Int:Int]) -> [Int]? {
        guard mode == 3 else {return nil}
        let actual = quotas(counts)
        return counts.keys.sorted().compactMap{actual[$0]}
    }
    mutating func restore(_ limit:Int?, _ perTube:Int?, _ indices:[Int], _ limits:[Int]?) {
        if let limits, limits.count == indices.count {
            mode = 3
            for (i,value) in zip(indices,limits) {custom[i] = String(value)}
            return
        }
        mode = (perTube ?? 0)>0 ? 2 : (limit ?? 0)>0 ? 1 : 0
        if mode != 0 { n = String(mode == 2 ? perTube! : limit!) }
    }
}

private struct ExploreSetup: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    let canCancel: Bool
    @State private var reuse = true
    @State private var mode = 2
    @State private var parent = "All"
    @State private var samples = Set<Int>()
    @State private var cluster = Set<String>()
    @State private var map = Set<String>()
    @State private var extra = Set<String>()
    @State private var method = "flowsom"
    @State private var metaMode: SOMMode = .standard
    @State private var train = SamplingPlan(n:"40000")
    @State private var preview = SamplingPlan(n:"100000")
    @State private var grid = "10"
    @State private var k = "10"
    @State private var epochs = "10"
    @State private var seed = "42"
    @State private var neighbors = "15"
    @State private var minDist = "0.1"
    @State private var iterations = "200"
    @State private var spread = "1.0"
    @State private var learningRate = String(FitOptions.defaultLearningRate)
    @State private var negatives = "5"
    @State private var advanced = false
    @State private var transform = "logicle"
    @State private var zscore = true
    @State private var stability = false
    @State private var query = ""
    private var som:Bool {method == "flowsom"}
    private var somDescription:String {
        if metaMode == .fast {
            return m.tr("Original SOM training and average linkage","沿用原版 SOM 训练和平均连接层次聚类")
        }
        if let side = Int(grid), (2...20).contains(side), let count = Int(k) {
            let sample = side*side*9/10
            if count > sample {
                return m.tr("K exceeds the 90% sample. Using all nodes. Increase the grid size for resampling.",
                            "K 超过抽样节点数，将使用全网格。增大网格可恢复重采样。")
            }
            if count == sample {
                return m.tr("Each sampled node would be a separate cluster. Increase the grid size or lower K.",
                            "每个抽样节点都将单独成群，建议增大网格或减小 K。")
            }
        }
        return m.tr("Consensus clustering · 100 samples of 90% of SOM nodes","共识聚类 · 重采样 100 次，每次抽取 90% 的节点")
    }
    private var clustering:Bool {mode != 2}
    private var mapping:Bool {mode != 1}
    private var names:[String] {frame.channels.map(\.name)}
    private var signals:Set<String> {
        Set(frame.channels.filter { c in
            let s = c.label.uppercased()
            return c.role == "signal" && !["DNA","TIME","DAPI","VIABILITY","LIVE/DEAD","FSC-","SSC-"].contains(where:s.contains)
        }.map(\.name))
    }
    private var populations:[String] {
        var seen = Set<String>()
        return frame.samples.indices.flatMap { i -> [String] in
            if frame.samples[i].pending == true { return ["All"] + m.project.gatesFor(i).map(\.id) }
            return frame.samples[i].stats.map(\.id)
        }.filter {seen.insert($0).inserted}
    }
    private var available:[Int:Int] {
        var result = [Int:Int]()
        for i in frame.samples.indices { result[i] = frame.samples[i].stats.first{$0.id == parent}?.count }
        return result
    }
    // The background sweep may still be processing other tubes. Gate definitions
    // determine eligibility. Never substitute a stale or made-up event count.
    private var eligible:Set<Int> {
        var result = Set(available.keys)
        for i in frame.samples.indices where frame.samples[i].pending == true && m.project.hasPopulation(parent,in:i) {
            result.insert(i)
        }
        return result
    }
    private var pending:Bool { parent != "All" && samples.contains{frame.samples.indices.contains($0) && frame.samples[$0].pending == true} }
    private var counts:[Int:Int] {available.filter{samples.contains($0.key)}}
    private var total:Int {counts.values.reduce(0,+)}
    private var trainN:Int {train.quotas(counts).values.reduce(0,+)}
    private var mapN:Int {preview.quotas(counts).values.reduce(0,+)}
    private var error:String? {
        if samples.isEmpty || (!pending && total == 0) {return m.tr("Select a nonempty population","请选择有事件的群体")}
        if clustering && cluster.count < 2 {return m.tr("Choose ≥ 2 clustering channels","分群至少选两个通道")}
        if mapping && map.count < 2 {return m.tr("Choose ≥ 2 UMAP channels","UMAP 至少选两个通道")}
        if !(0...2147483647).contains(Int(seed) ?? -1) {return m.tr("Seed 0–2147483647","种子范围 0–2147483647")}
        if pending && ((clustering && train.mode == 3) || (mapping && preview.mode == 3)) {
            return m.tr("Waiting for per-tube counts","逐管指定 N 需等父门计数完成")
        }
        if (clustering && train.mode == 3 && !train.valid(counts)) || (mapping && preview.mode == 3 && !preview.valid(counts)) {
            return m.tr("Use 0 to parent count per tube","各管 N 须在 0 与该管父门事件数之间")
        }
        if clustering {
            let side = Int(grid) ?? 0
            if som && !(2...20).contains(side) {return m.tr("Grid side 2–20","网格边长 2–20")}
            let maxK = som ? min(64,side*side) : 32
            if !(2...maxK).contains(Int(k) ?? 0) {return m.tr("Choose K from 2–\(maxK)","K 的范围为 2–\(maxK)")}
            if !(1...300).contains(Int(epochs) ?? 0) {return m.tr("Training epochs 1–300","训练轮数 1–300")}
            let minimum = som ? side*side : (Int(k) ?? 0)
            if !train.valid(counts) || (!pending && trainN < minimum) {return m.tr("Increase training N (≥ \(minimum))","请增大训练 N，至少 \(minimum)")}
        }
        if mapping {
            if !preview.valid(counts) || (!pending && mapN < 32) {return m.tr("Increase UMAP N (≥ 32)","请增大 UMAP N，至少 32")}
            let top = pending ? 200 : min(200,mapN-1)
            if !(2...top).contains(Int(neighbors) ?? 0) {return m.tr("Neighbors 2–\(top)","近邻数 2–\(top)")}
            guard let s = Double(spread), s.isFinite, s > 0 else {return m.tr("Spread must be positive","展开高级设置，分布范围须大于 0")}
            if !(0...s).contains(Double(minDist) ?? -1) {return m.tr("Minimum distance 0–\(spread)","最小距离 0–\(spread)")}
            guard let rate = Double(learningRate), rate.isFinite, rate > 0 else {return m.tr("Learning rate must be positive","展开高级设置，学习率须大于 0")}
            if !(1...50).contains(Int(negatives) ?? 0) {return m.tr("Negative samples 1–50","高级设置中负采样率范围 1–50")}
            if !(10...2000).contains(Int(iterations) ?? 0) {return m.tr("UMAP epochs 10–2000","UMAP 轮数 10–2000")}
        }
        return nil
    }
    private func request() -> (AnalysisOptions?,FitOptions?) {
        let indices = samples.sorted()
        let opts = clustering ? AnalysisOptions(kind:.clusters,indices:indices,features:names.filter(cluster.contains),
             parent:parent,k:Int(k)!,algorithm:method,side:som ? Int(grid) : nil,epochs:Int(epochs),
             limit:train.mode == 1 ? train.cap : 0,perTube:train.mode == 2 ? train.cap : nil,seed:Int(seed),
             transform:transform,standardize:zscore,stability:stability,markers:names.filter(cluster.union(extra).contains),
             tubeLimits:train.limits(counts),metaMode:som ? metaMode : nil) : nil
        let fit = mapping ? FitOptions(indices:indices,features:names.filter(map.contains),
             limit:preview.mode >= 2 ? (pending ? 0 : mapN) : preview.cap,parent:parent,perTube:preview.mode == 2 ? preview.cap : nil,
             neighbors:Int(neighbors),epochs:Int(iterations),seed:Int(seed),minDist:Double(minDist),transform:transform,standardize:zscore,
             tubeLimits:preview.limits(counts),spread:Double(spread),learningRate:Double(learningRate),negativeSampleRate:Int(negatives)) : nil
        return (opts,fit)
    }
    private var needsPreparation:Bool {
        guard mapping, m.umapPreparation != .ready else {return false}
        guard m.copyExploration && reuse, error == nil else {return true}
        let (options,fit) = request()
        return ExplorePlan(m.project,options,fit,reuse:true).map == .train
    }
    private func run() {
        guard error == nil, !m.training, !needsPreparation else {return}
        let (options,fit) = request()
        m.runExplore(options,fit,reuse:m.copyExploration && reuse)
    }
    private func check<T:Hashable>(_ item:T, _ set:Binding<Set<T>>) -> Binding<Bool> {
        Binding(get:{set.wrappedValue.contains(item)},set:{on in
            if on {set.wrappedValue.insert(item)} else {set.wrappedValue.remove(item)}
        })
    }
    private func resetDefaults() {
        cluster = signals; map = signals; extra = []; query = ""
        method = "flowsom"; metaMode = .standard; grid = "10"; k = "10"; epochs = "10"; stability = false
        train = SamplingPlan(n:"40000"); preview = SamplingPlan(n:"100000")
        neighbors = "15"; minDist = "0.1"; iterations = "200"
        spread = "1.0"; learningRate = String(FitOptions.defaultLearningRate); negatives = "5"
        seed = "42"; transform = "logicle"; zscore = true; advanced = false
    }
    private func loadSettings() {
        parent = m.project.focus
        samples = eligible
        cluster = signals; map = signals
        mode = m.mapOpen ? 2 : 1
        guard m.copyExploration else {return}
        if let i = m.project.embeddingIndex, let o = m.project.embeddings?[i].options {
            map = Set(o.features); preview.restore(o.limit,o.perTube,o.indices,o.tubeLimits)
            spread = String(o.spread ?? 1); learningRate = String(o.effectiveLearningRate); negatives = String(o.negativeSampleRate ?? 5)
            advanced = (o.spread ?? 1) != 1 || o.effectiveLearningRate != FitOptions.defaultLearningRate || (o.negativeSampleRate ?? 5) != 5
            neighbors = String(o.neighbors ?? 15); minDist = String(o.minDist ?? 0.1); iterations = String(o.epochs ?? 200)
            if m.mapOpen { restoreCommon(o.parent,o.indices,o.seed,o.transform,o.standardize) }
        }
        if let o = m.project.cluster?.options {
            if !m.mapOpen {restoreCommon(o.parent,o.indices,o.seed,o.transform,o.standardize)}
            cluster = Set(o.features); extra = Set(o.markers ?? []).subtracting(cluster)
            method = o.algorithm ?? "kmeans"; k = String(o.k)
            metaMode = o.metaMode ?? .standard
            grid = String(o.side ?? 10); epochs = String(o.epochs ?? (o.isSOM ? 10 : 30))
            stability = o.stability ?? false; train.restore(o.limit,o.perTube,o.indices,o.tubeLimits)
        }
    }
    private func restoreCommon(_ id:String,_ tubes:[Int],_ random:Int?,_ scale:String?,_ normalize:Bool?) {
        if populations.contains(id) {parent = id}
        samples = Set(tubes).intersection(eligible)
        seed = String(random ?? 42); transform = scale ?? "logicle"; zscore = normalize ?? true
    }
    private func heading(_ title:String,_ value:String) -> some View {
        HStack {Text(title).sectionHeading(); Spacer(minLength:4); Text(value).supporting().monospacedDigit()}
    }
    @ViewBuilder private func quota(_ plan:Binding<SamplingPlan>,_ i:Int,_ actual:Int?,_ available:Int?) -> some View {
        if plan.wrappedValue.mode == 3, let available, let actual {
            let text = Binding<String>(get:{plan.wrappedValue.custom[i] ?? String(available)},set:{plan.wrappedValue.custom[i] = $0})
            TextField("N",text:text).textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                .foregroundStyle(Int(text.wrappedValue) == actual ? Theme.ink : .red)
                .frame(width:54).help("0–\(available)")
        } else {Text(actual?.formatted() ?? "—").frame(width:54,alignment:.trailing)}
    }
    private var sampleList:some View {
        let all = available, allowed = eligible
        let t = pending ? [:] : train.quotas(counts), u = pending ? [:] : preview.quotas(counts)
        let names = m.project.groupNames
        let groups = Set(allowed.map{names[$0]}).sorted()
        let grouped = groups.contains{!$0.isEmpty}
        return VStack(alignment:.leading,spacing:12) {
            heading(m.tr("Population","分析群体"),"\(samples.count) / \(frame.samples.count)")
            Picker(m.tr("Parent","父门"),selection:Binding(get:{parent},set:{id in
                parent = id; samples = eligible
            })) {
                ForEach(populations,id:\.self) { id in Text(m.gateLabel(id)).tag(id) }
            }
            HStack {
                Button(m.tr("All eligible","全选可用样本")) {samples = allowed}
                Button(m.tr("Clear","清空")) {samples = []}
                Spacer()
                GroupSelectionMenu(m:m,eligible:allowed,selection:$samples)
            }.buttonStyle(.plain).foregroundStyle(Theme.green)
            Divider()
            HStack {
                Text(m.tr("Tube","样本")).frame(maxWidth:.infinity,alignment:.leading)
                Text(m.tr("Parent","父门")).frame(width:62,alignment:.trailing)
                if mapping {Text("UMAP").frame(width:54,alignment:.trailing)}
                if clustering {Text(m.tr("Train","训练")).frame(width:54,alignment:.trailing)}
            }.supporting()
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(frame.samples.indices,id:\.self) { i in
                        HStack {
                            Toggle(isOn:check(i,$samples)) {
                                VStack(alignment:.leading,spacing:0) {
                                    Text(frame.samples[i].label).lineLimit(1).truncationMode(.middle)
                                    if grouped {Text(m.groupLabel(names[i])).font(.system(size:10)).foregroundStyle(Theme.muted).lineLimit(1)}
                                }
                            }.frame(maxWidth:.infinity,alignment:.leading).disabled(!allowed.contains(i)).help(frame.samples[i].file)
                            Text(all[i]?.formatted() ?? (allowed.contains(i) ? "…" : "—")).frame(width:62,alignment:.trailing)
                            if mapping {quota($preview,i,u[i],all[i])}
                            if clustering {quota($train,i,t[i],all[i])}
                        }.monospacedDigit().font(.system(size:12)).frame(height:33).minimumScaleFactor(0.72)
                        Divider()
                    }
                }
            }
            if allowed.count < frame.samples.count {
                Text(m.tr("Tubes without this gate are excluded.","缺少该父门的样本不参与分析。")).supporting()
            }
            if pending {
                Text(m.tr("Updating counts. Run now to calculate only the selected parent gates.",
                          "正在更新计数。可直接开始，分析时只计算所选样本的父门。")).supporting().fixedSize(horizontal:false,vertical:true)
            } else {
                heading(m.tr("Parent events","父门总数"),total.formatted())
                if mapping { heading("UMAP N",mapN.formatted()) }
                if clustering { heading(m.tr("Training N","训练 N"),trainN.formatted()) }
            }
            Text(samplingHelp)
                .supporting().fixedSize(horizontal:false,vertical:true)
        }.padding(16)
    }
    private var samplingHelp:String {
        if clustering && train.mode == 3 {
            return m.tr("Edit N in the table. Tubes with zero training events still receive labels.","请在表中填写每管 N。训练 N 填 0 的样本仍会全量分群。")
        }
        if mapping && preview.mode == 3 {
            return m.tr("Enter the number of UMAP events for each tube. Zero omits that tube from UMAP.","请在表中填写每管的 UMAP 事件数。填 0 的样本不参与本次降维。")
        }
        return m.tr("Total N is balanced across tubes. Per-tube N caps each tube separately.","总 N 在各管间均衡分配。每管 N 单独限制各管，事件不足时全取。")
    }
    private var channels:some View {
        VStack(alignment:.leading,spacing:12) {
            heading(m.tr("Channel roles","通道用途"),channelSummary)
            SearchField(placeholder:m.tr("Search markers or detectors","搜索标记或检测器"),text:$query)
            HStack {
                Button(m.tr("Signals","信号通道")) {cluster = signals; map = signals; extra = []}
                if clustering && mapping { Button(m.tr("Copy to UMAP","分群同步到 UMAP")) {map = cluster} }
                Spacer()
                Button(m.tr("Clear","清空")) {cluster = []; map = []; extra = []}
            }.buttonStyle(.plain).foregroundStyle(Theme.green)
            Divider()
            HStack(spacing:4) {
                Text(m.tr("Parameter","参数")).frame(maxWidth:.infinity,alignment:.leading)
                if mapping { Text("UMAP").frame(width:48) }
                if clustering { Text(m.tr("Cluster","分群")).frame(width:48) }
                if clustering { Text(m.tr("Profile","表型")).frame(width:48) }
            }.supporting()
            ScrollView {
                LazyVStack(spacing:0) {
                    ForEach(frame.channels.filter{ query.isEmpty || $0.label.localizedCaseInsensitiveContains(query) }) { c in
                        channel(c)
                        Divider()
                    }
                }
            }
            if clustering {
                Text(m.tr("Profile-only markers appear in the heatmap without affecting clustering.","只勾选「表型」的通道进入热图，不参与分群。分群通道自动显示。"))
                    .supporting().fixedSize(horizontal:false,vertical:true)
            }
        }.padding(16).background(Theme.surface)
    }
    private var channelSummary:String {
        var parts = [String]()
        if mapping { parts.append("UMAP \(map.count)") }
        if clustering { parts.append(m.tr("\(cluster.count) cluster","分群 \(cluster.count)")) }
        if clustering { parts.append(m.tr("\(extra.subtracting(cluster).count) profile only","仅表型 \(extra.subtracting(cluster).count)")) }
        return parts.joined(separator:" · ")
    }
    private func channel(_ c:Channel) -> some View {
        HStack(spacing:4) {
            VStack(alignment:.leading,spacing:1) {
                Text(c.marker.isEmpty ? c.displayName : c.marker).lineLimit(1).fontWeight(.medium)
                if !c.marker.isEmpty {Text(c.displayName).supporting().lineLimit(1)}
            }.frame(maxWidth:.infinity,alignment:.leading).help(c.label)
            if mapping { Toggle("UMAP " + c.label,isOn:check(c.name,$map)).labelsHidden().frame(width:48) }
            if clustering { Toggle(m.tr("Cluster","分群") + c.label,isOn:check(c.name,$cluster)).labelsHidden().frame(width:48) }
            if clustering {
                Toggle(m.tr("Profile","表型") + c.label,isOn:cluster.contains(c.name) ? .constant(true) : check(c.name,$extra))
                    .labelsHidden().disabled(cluster.contains(c.name)).frame(width:48)
            }
        }.frame(height:c.marker.isEmpty ? 33 : 42)
    }
    private func number(_ title:String,_ text:Binding<String>, _ hint:String = "") -> some View {
        HStack {
            Text(title)
            Spacer(minLength:4)
            if !hint.isEmpty {Text(hint).supporting()}
            TextField(title,text:text).labelsHidden().multilineTextAlignment(.trailing).frame(width:73)
                .textFieldStyle(.roundedBorder).monospacedDigit()
        }
    }
    private func sampling(_ title:String, _ plan:Binding<SamplingPlan>) -> some View {
        HStack {
            Text(title)
            Spacer(minLength:3)
            Picker("",selection:plan.mode) {
                Text(m.tr("All","全量")).tag(0)
                Text(m.tr("Total N","总 N")).tag(1)
                Text(m.tr("Per tube","每管 N")).tag(2)
                Text(m.tr("Custom","逐管自定")).tag(3)
            }.labelsHidden().frame(width:105)
            if [1,2].contains(plan.wrappedValue.mode) { TextField(title,text:plan.n).frame(width:73).multilineTextAlignment(.trailing).textFieldStyle(.roundedBorder) }
        }
    }
    private var settings:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:9) {
                if mapping {
                    heading("UMAP","umap-learn · Adam")
                    if m.copyExploration, let i = m.project.embeddingIndex,
                       m.project.embeddings?[i].details.usesAdam == false {
                        Text(m.tr("Adam will create a new map. The original coordinates are preserved.",
                                  "将用 Adam 另算一份 UMAP，保留原坐标。"))
                            .supporting().fixedSize(horizontal:false,vertical:true)
                    }
                    sampling(m.tr("Events","坐标抽样"),$preview)
                    number(m.tr("Neighbors","近邻数"),$neighbors,"n_neighbors")
                    number(m.tr("Minimum distance","最小距离"),$minDist,"min_dist")
                    number(m.tr("Epochs","迭代轮数"),$iterations,"10–2000")
                    DisclosureGroup(m.tr("Advanced UMAP","UMAP 高级设置"),isExpanded:$advanced) {
                        VStack(spacing:8) {
                            number(m.tr("Spread","分布范围"),$spread,"spread")
                            number(m.tr("Learning rate","学习率"),$learningRate,"learning_rate")
                            number(m.tr("Negative samples","负采样率"),$negatives,"1–50")
                        }.padding(.top,6)
                    }
                    Divider().padding(.vertical,3)
                }
                if clustering {
                    Picker(m.tr("Clustering","分群方法"),selection:$method) {
                        Text("FlowSOM").tag("flowsom"); Text("K-means").tag("kmeans")
                    }.onChange(of:method) { old, value in
                        if old == "flowsom" && epochs == "10" && !m.copyExploration {epochs = "30"}
                        if value == "flowsom" && epochs == "30" {epochs = "10"}
                    }
                    if som {
                        Picker(m.tr("FlowSOM mode","FlowSOM 模式"),selection:$metaMode) {
                            Text(m.tr("Standard","标准")).tag(SOMMode.standard)
                            Text(m.tr("Fast","快速")).tag(SOMMode.fast)
                        }.pickerStyle(.segmented)
                        Text(somDescription)
                            .supporting().fixedSize(horizontal:false,vertical:true)
                    }
                    sampling(m.tr("Training","训练抽样"),$train)
                    if som {number(m.tr("Grid side","网格边长"),$grid,grid.count <= 2 ? "\(grid) × \(grid)" : "2–20").help("2–20")}
                    number(som ? m.tr("Metaclusters K","元簇数 K") : m.tr("Clusters K","簇数 K"),$k)
                    number(m.tr("Training epochs","训练轮数"),$epochs,"1–300")
                    Toggle(m.tr("Check stability across 3 seeds","用 3 个随机种子检查稳定性"),isOn:$stability)
                    Text(m.tr("Clustering uses the selected channels. All parent events are assigned.","分群使用所选通道，UMAP 仅用于显示。训练后按父门全量事件统计。")).supporting().fixedSize(horizontal:false,vertical:true)
                    Divider().padding(.vertical,3)
                }
                heading(m.tr("Preprocessing","数据预处理"),"")
                Picker(m.tr("Signals","信号变换"),selection:$transform) {
                    Text("Logicle").tag("logicle"); Text("Asinh").tag("asinh")
                    Text("Linear").tag("linear"); Text("Wide").tag("wide")
                }
                Toggle(m.tr("Standardize channels (Z-score)","逐通道标准化（Z-score）"),isOn:$zscore)
                number(m.tr("Random seed","随机种子"),$seed)
            }.padding(16)
        }.background(Theme.surface)
    }
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:14) {
                Text(m.tr("New analysis","新建探索")).sectionHeading()
                Picker("",selection:$mode) {
                    Text(m.tr("UMAP only","仅 UMAP")).tag(2)
                    Text(m.tr("Cluster only","仅分群")).tag(1)
                    Text(m.tr("UMAP + Cluster","UMAP + 分群")).tag(0)
                }.labelsHidden().pickerStyle(.segmented).frame(width:321)
                Spacer(minLength:3)
                if let error {Text(error).font(.system(size:12)).foregroundStyle(.orange)}
                Button(action:resetDefaults) {
                    Label(m.tr("Reset defaults","恢复默认"),systemImage:"arrow.counterclockwise")
                }.buttonStyle(.plain).foregroundStyle(Theme.green).fixedSize()
                    .help(m.tr("Reset channels and parameters, keeping the parent and tubes","恢复默认通道与参数，保留父门和样本"))
                if canCancel {Button(m.tr("Cancel","取消")) {m.editingExploration = false}.buttonStyle(.plain)}
                Button {run()} label: {Label(m.tr("Run","开始计算"),systemImage:"play.fill")}
                    .buttonStyle(ActionStyle(primary:true)).disabled(error != nil || m.training || needsPreparation)
            }.padding(.horizontal,16).frame(height:Theme.bar).background(Theme.surface)
            Divider()
            if mapping { UMAPPreparationBar(m:m) }
            if m.copyExploration {
                HStack(spacing:14) {
                    Toggle(m.tr("Reuse matching results","复用相同结果"),isOn:$reuse)
                    if error == nil {
                        let (options,fit) = request()
                        Text(ExplorePlan(m.project,options,fit,reuse:reuse).summary(m)).supporting()
                    }
                    Spacer()
                }.padding(.horizontal,16).frame(height:34).background(Theme.background)
            }
            if let issue = m.trainingIssue {
                HStack(spacing:12) {
                    Label(issue,systemImage:"exclamationmark.triangle").lineLimit(2).help(issue)
                    Spacer()
                    if canCancel {
                        Button(m.tr("View previous results","查看上次结果")) {
                            m.trainingIssue = nil
                            m.editingExploration = false
                            if m.mapOpen, let i = m.project.embeddingIndex {m.displayMap(i)}
                            else if !m.mapOpen && m.project.cluster != nil {m.refreshPopulation()}
                            else {m.navigate(m.mapOpen ? .clusters : .umap)}
                        }.fixedSize()
                    }
                    Button {m.trainingIssue = nil} label: {Image(systemName:"xmark")}.buttonStyle(.plain)
                }.foregroundStyle(.orange).padding(.horizontal,16).padding(.vertical,8).background(Color.orange.opacity(0.08))
            }
            GeometryReader { g in
                HStack(spacing:0) {
                    sampleList.frame(width:max(318,g.size.width*0.3)).background(Theme.background)
                    Divider()
                    channels.frame(maxWidth:.infinity)
                    Divider()
                    settings.frame(width:max(312,g.size.width*0.295))
                }
            }
        }.toggleStyle(.checkbox).tint(Theme.green).onAppear {
            loadSettings()
            if mapping {m.checkUMAP()}
        }
        .onChange(of:mapping) { _,active in if active { m.checkUMAP() } }
        .onChange(of:m.panel) { _,panel in
            if !canCancel {mode = panel == .umap ? 2 : 1}
        }
    }
}
