import SwiftUI

private struct AnalysisBar: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { bounds in
            Capsule().fill(Theme.pale).overlay(alignment:.leading) {
                Capsule().fill(Theme.green)
                    .frame(width:bounds.size.width * (configuration.fractionCompleted ?? 0))
            }
        }.frame(height:7)
    }
}

private struct AnalysisProgressRow: View {
    let m: Workspace
    @ObservedObject var activity: AnalysisActivity

    private var stage: String {
        switch activity.update.stage {
        case "start": return m.tr("Starting analysis…","正在启动分析…")
        case "read": return m.tr("Reading FCS files","读取 FCS 文件")
        case "prepare": return m.tr("Preparing samples","处理样本数据")
        case "gates": return m.tr("Evaluating parent gates","计算父门与清洗范围")
        case "sample": return m.tr("Selecting events…","正在选取事件…")
        case "features": return m.tr("Reading channel columns","提取通道数据列")
        case "scale": return m.tr("Preprocessing features…","正在预处理特征…")
        case "umapInit": return m.tr("Loading umap-learn…","正在加载 umap-learn…")
        case "umapFit": return m.tr("Fitting UMAP with Adam…","正在用 Adam 拟合 UMAP…")
        case "som": return m.tr("Training steps","训练步数")
        case "kmeans": return m.tr("Iterations","迭代轮数")
        case "meta": return activity.update.total == nil ? m.tr("Grouping SOM nodes…","正在合并 SOM 节点…")
            : m.tr("Consensus rounds","共识聚类轮数")
        case "assign": return m.tr("Assigning all events…","正在为全部事件分群…")
        case "agreement": return m.tr("Comparing partitions…","正在比较分群一致性…")
        case "profiles": return m.tr("Summarizing populations…","正在汇总群体特征…")
        case "medians": return m.tr("Marker medians","计算标记中位数")
        case "write": return m.tr("Writing results…","正在写入结果…")
        case "finish": return m.tr("Validating and linking results…","正在校验并关联结果…")
        default: return m.tr("Processing…","正在处理…")
        }
    }

    var body: some View {
        let update = activity.update
        HStack(spacing:14) {
            Text(activity.name).fontWeight(.semibold).foregroundStyle(Theme.ink)
            if let run = update.run, let runs = update.runs {
                Text(m.tr("Seed \(run) of \(runs)","随机种子 \(run)/\(runs)"))
            }
            Text(stage).lineLimit(1)
            Spacer(minLength:0)
            if let value = update.fraction, let current = update.current, let total = update.total {
                Text("\(current) / \(total)").foregroundStyle(Theme.ink)
                ProgressView(value:value).progressViewStyle(AnalysisBar()).frame(width:250)
                    .accessibilityLabel(stage).accessibilityValue("\(current) / \(total)")
            } else {
                ProgressView().progressViewStyle(.linear).frame(width:250)
                    .accessibilityLabel(stage)
            }
            Button(m.tr("Cancel","取消"),action:m.cancelActivity).buttonStyle(.plain)
                .foregroundStyle(Theme.green).keyboardShortcut(.cancelAction)
        }.font(.system(size:12.5)).monospacedDigit().fixedSize(horizontal:false,vertical:true)
    }
}

struct UpdateNotice: View {
    @ObservedObject var m: Workspace
    let updates: GitHubUpdates
    let status: GitHubUpdate
    var body: some View {
        HStack(spacing:9) {
            switch status {
            case .checking:
                ProgressView().controlSize(.small)
                Text(m.tr("Checking GitHub for updates…","正在检查 GitHub 更新…"))
            case .newer(let version):
                Image(systemName:"arrow.down.circle.fill")
                Text(m.tr("CytoRhytm \(version) available","发现新版本 \(version)")).fontWeight(.medium)
                Link(m.tr("View on GitHub","前往 GitHub 下载"),destination:DesktopDelegate.releasesURL)
            case .current:
                Text(m.tr("CytoRhytm \(updates.installed) is up to date","CytoRhytm \(updates.installed) 已是最新版本"))
            case .ahead(let version):
                Text(m.tr("This build is newer than GitHub release \(version)","当前版本高于 GitHub 正式版 \(version)"))
            case .unavailable:
                Text(m.tr("Couldn’t check for updates","暂时无法检查更新"))
                Link(m.tr("View on GitHub","查看 GitHub 发布页"),destination:DesktopDelegate.releasesURL)
            }
            if status != .checking {
                Button(action:updates.dismiss) {
                    Image(systemName:"xmark").frame(width:22,height:22).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(m.tr("Dismiss","关闭"))
            }
        }.font(.system(size:12)).foregroundStyle(Theme.green)
    }
}

struct Workbench: View {
    @ObservedObject var m: Workspace
    @ObservedObject var updates: GitHubUpdates
    @State private var targeted = false
    @State private var collapsed = false
    @State private var pathHidden = false

    private func graph(_ f: Frame) -> some View {
        VStack(spacing:0) {
            PlotControls(m:m,frame:f,pathHidden:$pathHidden)
            if let projection = m.gateProjection {
                GateProjectionChart(m:m,view:projection,frame:f,pathHidden:pathHidden).id(m.viewport)
            } else {
            if let error = m.projectionError {
                HStack {
                    Text(m.tr("UMAP unavailable · Showing original channels","UMAP 不可用，当前显示原始通道")+" · "+error)
                        .lineLimit(2).help(error)
                    Spacer()
                    if let run = m.project.embeddings?.first(where:{$0.id == m.project.gateMapID}), !run.current(m.project) {
                        RecomputeMapButton(m:m,run:run)
                    } else { Button(m.tr("Retry","重试")) {m.load(m.project)} }
                }.foregroundStyle(.orange).padding(.horizontal,20)
            }
            PlotBoard(model:m,frame:f,pathHidden:pathHidden).id(m.viewport)
                .contextMenu {
                    Button(m.tr("Add to Layout","加入排图")) { m.pin(m.project.selected) }
                    Button(m.tr("Open Layout","打开排图")) { m.navigate(.layout) }
                }
                .padding(.trailing,10)
            GateBar(m:m).disabled(m.busy != nil)
            }
        }.canvasPane()
    }
    private var footer: some View {
        HStack(spacing:10) {
            if m.gateNaming != nil {
                EmptyView()
            } else if let activity = m.analysisActivity {
                AnalysisProgressRow(m:m,activity:activity)
            } else if let task = m.batch {
                ProgressView(value:Double(task.next),total:Double(task.urls.count)).frame(width:92)
                Text(m.tr("Reading tubes","读取样本") + "  \(task.next) / \(task.urls.count)").monospacedDigit()
                Button(m.tr("Stop","停止"),action:m.stopImport).buttonStyle(.plain).foregroundStyle(Theme.green)
            } else if let busy = m.busy {
                ProgressView().controlSize(.small)
                Text(busy)
                if !m.savingProject {
                    Button(m.tr("Cancel","取消"),action:m.cancel).buttonStyle(.plain).foregroundStyle(Theme.green).keyboardShortcut(.cancelAction)
                }
            } else {
                BackgroundStatus(tasks:m.calculations,m:m)
            }
            if m.analysisActivity == nil { Spacer() }
            if m.analysisActivity == nil {
                if m.frame != nil, m.project.wspSource != nil {
                    Button {m.showImportReview()} label: {Label("WSP",systemImage:"info.circle")}
                        .buttonStyle(.plain).foregroundStyle(Theme.green)
                }
                if let status = updates.notice {
                    UpdateNotice(m:m,updates:updates,status:status).fixedSize()
                } else if let f = m.frame, let s = m.sample {
                    Text("FCS " + s.version); Divider().frame(height:11)
                    Text(m.tr("\(f.channels.count) channels","\(f.channels.count) 个通道")); Divider().frame(height:11)
                    if m.panel == .gating {
                        CompensationMenu(m:m,sample:s)
                    } else if m.panel != .compensation {
                        Text(m.modeLabel(s))
                    }
                    Divider().frame(height:11)
                    Text(m.mapOpen ? (m.project.embeddingIndex.flatMap { m.project.embeddings?[$0].details.backendLabel }
                                      ?? "umap-learn · Adam") : m.panel == .gating ? m.backend : "CPU")
                }
            }
        }.font(.system(size:11.5)).foregroundColor(Theme.muted).frame(height:31).padding(.horizontal,21)
            .background(Theme.surface).overlay(alignment:.top) { Rectangle().fill(Theme.border).frame(height:1) }
    }
    var body: some View {
        VStack(spacing:0) {
            WorkbenchHeader(m:m,collapsed:$collapsed).disabled(!m.canNavigate)
            if m.panel.isAnalysis { AnalysisNavigation(m:m) }
            Group {
                if m.panel == .board {
                    BoardView(m:m)
                } else if ![Panel.gating,.umap,.clusters,.statistics,.cycle].contains(m.panel), m.frame?.hasPendingSamples == true {
                    PendingTubeSummary(tasks:m.calculations,m:m)
                } else if let f = m.frame, m.panel == .layout {
                    FigureLayout(m:m,frame:f)
                } else if let f = m.frame, m.panel == .compensation {
                    CompensationView(m:m,frame:f).id(m.viewport)
                } else if let f = m.frame, m.panel == .statistics {
                    StatisticsWorkbench(m:m,frame:f)
                } else if let f = m.frame, m.panel == .clusters || m.panel == .umap {
                    ExploreWorkbench(m:m,frame:f)
                } else if m.panel.isTool {
                    Theme.surface
                } else if let f = m.frame, m.panel != .gating {
                    MapWorkbench(m:m,frame:f).id(m.panel)
                } else if let f = m.frame {
                    HStack(spacing:0) {
                        NavigationRail(m:m, f:f)
                        graph(f)
                    }
                } else if let batch = m.batch, let file = batch.urls.first {
                    VStack(spacing:13) {
                        ProgressView()
                        Text(file.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text(m.tr("Opening the first tube","正在打开首管")).supporting()
                    }.frame(maxWidth:.infinity,maxHeight:.infinity)
                } else {
                    VStack(spacing:15) {
                        Mark().frame(width:54,height:54).foregroundStyle(Theme.brand)
                        Text(m.tr("Start an analysis","开始流式分析")).font(.system(size:25,weight:.semibold)).tracking(-0.4)
                        Text(m.tr("Drop FCS files, a FlowJo .wsp or a saved project here.","拖入同一面板的 FCS、FlowJo 的 .wsp 或已保存的项目。")).foregroundStyle(Theme.muted)
                        HStack {
                            Button(action:m.importPanel) { Label(m.tr("Import FCS","导入 FCS"),systemImage:"plus") }.buttonStyle(ActionStyle(primary:true))
                            Button { m.open() } label:{ Label(m.tr("Open","打开项目"),systemImage:"folder") }.buttonStyle(ActionStyle())
                            Button { m.pickWorkspace() } label: { Label(m.tr("Import WSP","导入 WSP"),systemImage:"square.stack.3d.up") }.buttonStyle(ActionStyle())
                        }.padding(.top,5)
                        Button {m.switchLanguage(m.language == .english ? .chinese : .english)} label: {
                            Label(m.tr("简体中文","English"),systemImage:"globe")
                        }.buttonStyle(.plain).foregroundStyle(Theme.muted).padding(.top,5)
                    }.frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }.overlay {
                if let f = m.frame, !f.hasPendingSamples {
                    AnalysisTools(m:m,frame:f).id(m.toolContext)
                }
            }.disabled(!m.canNavigate || (m.busy != nil && m.panel != .gating))
            footer
        }.font(.system(size:13)).foregroundStyle(Theme.ink).background(Theme.surface)
            .tint(Theme.green).environment(\.sidebarHidden,collapsed)
            .overlay { if targeted { RoundedRectangle(cornerRadius:14).stroke(Theme.green,lineWidth:3).padding(5) } }
            .dropDestination(for:URL.self) { urls,_ in
                guard !m.importing, !urls.isEmpty, m.busy == nil else { return false }
                if urls.count == 1, ["cytorhytm","wsp"].contains(urls[0].pathExtension.lowercased()) { m.open(urls[0]) }
                else if m.panel == .board {
                    guard urls.allSatisfy({$0.isFileURL && $0.pathExtension.lowercased() == "fcs"}) else {return false}
                    m.add(urls.filter{!m.project.paths.contains($0.path)})
                }
                else { m.add(urls) }
                return true
            } isTargeted: { targeted = $0 }
            .frame(minWidth:1040)
            .ignoresSafeArea(.container,edges:.top)
            .environment(\.locale,Locale(identifier:m.language.rawValue))
            .overlay(alignment:.top) {
                if let request = m.gateNaming {
                    // Stay outside the changing plot viewport and the busy controls.
                    GateNamingEditor(m:m,request:request)
                        .id(request.id).padding(.top,48)
                }
            }
            .sheet(isPresented:$m.cleaning) {
                if let f = m.frame {CleaningDialog(m:m,frame:f)}
            }
            .sheet(item:$m.overlayDraft) { figure in
                if let f = m.frame { OverlayEditor(m:m,frame:f,original:figure) }
            }
            .sheet(isPresented:$m.managingStorage) { LocalDataManager(m:m) }
            .sheet(isPresented:$m.showingExcel) { ExcelExportDialog(m:m) }
            .sheet(isPresented:Binding(get:{m.failure != nil},set:{if !$0 {m.failure = nil}})) {
                OperationFailureView(m:m)
            }
    }
}

// Cross-tube selectors must not interpret a pending population as absent.
private struct PendingTubeSummary: View {
    @ObservedObject var tasks: BackgroundCalculations
    let m: Workspace
    var body: some View {
        VStack(spacing:12) {
            if tasks.contains(.gates) {
                ProgressView(m.tr("Updating tube counts","正在更新各管的门统计"))
            } else {
                Button(m.tr("Retry tube counts","重新计算各管统计"),action:m.refreshOtherTubes)
            }
            Button(m.tr("Continue gating","继续圈门")) { m.navigate(.gating) }
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

// A batch import may report many lines per rejected tube. Only the details
// scroll, keeping both actions visible even in the minimum workbench window.
private struct OperationFailureView:View {
    @ObservedObject var m:Workspace
    @State private var copied = false
    var body:some View {
        let detail = m.failure ?? ""
        let summary = m.message(detail)
        VStack(alignment:.leading,spacing:16) {
            Label(m.tr("Couldn’t complete the operation","无法完成操作"),systemImage:"exclamationmark.triangle")
                .font(.headline)
            if summary != detail {
                Text(verbatim:summary).fixedSize(horizontal:false,vertical:true)
            }
            if detail.utf8.count > 300 || detail.split(omittingEmptySubsequences:false,whereSeparator:{$0.isNewline}).count > 5 {
                DiagnosticText(text:detail,close:{m.failure = nil}).frame(height:252)
                    .overlay(RoundedRectangle(cornerRadius:6).strokeBorder(Theme.border))
            } else {
                Text(verbatim:detail).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            }
            HStack {
                Button(copied ? m.tr("Copied","已复制") : m.tr("Copy details","复制详情")) {
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(detail,forType:.string)
                }
                Spacer()
                Button(m.tr("Close","关闭")) {m.failure = nil}
                    .keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width:540).background(Theme.surface)
            .onExitCommand {m.failure = nil}
    }
}

private struct DiagnosticText:NSViewRepresentable {
    let text:String
    let close:()->Void

    final class Details:NSTextView {
        var close:()->Void = {}
        override func keyDown(with event:NSEvent) {
            if [36,76,53].contains(event.keyCode), event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
                close()
            } else {super.keyDown(with:event)}
        }
    }

    func makeNSView(context:Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.identifier = NSUserInterfaceItemIdentifier("operation.details")
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        let view = Details(frame:scroll.contentView.bounds)
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width:6,height:8)
        view.font = .systemFont(ofSize:13)
        view.textColor = .labelColor
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context) {
        guard let view = scroll.documentView as? Details else {return}
        view.close = close
        guard view.string != text else {return}
        view.string = text
        view.scrollToBeginningOfDocument(nil)
    }
}
