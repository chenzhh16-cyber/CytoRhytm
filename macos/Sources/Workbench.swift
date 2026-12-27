import SwiftUI

struct Workbench: View {
    @ObservedObject var m: Workspace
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
                    Button(m.tr("Retry","重试")) {m.load(m.project)}
                }.foregroundStyle(.orange).padding(.horizontal,20)
            }
            PlotBoard(model:m,frame:f,pathHidden:pathHidden).id(m.viewport)
                .contextMenu {
                    Button(m.tr("Add to Layout","加入排图")) { m.pin(m.project.selected) }
                    Button(m.tr("Open Layout","打开排图")) { m.navigate(.layout) }
                }
                .padding(.trailing,10)
            GateBar(m:m,frame:f)
            }
        }.canvasPane()
    }
    private var footer: some View {
        HStack(spacing:10) {
            if let task = m.batch {
                ProgressView(value:Double(task.next),total:Double(task.urls.count)).frame(width:92)
                Text(m.tr("Reading tubes","读取样本") + "  \(task.next) / \(task.urls.count)").monospacedDigit()
                Button(m.tr("Stop","停止"),action:m.stopImport).buttonStyle(.plain).foregroundStyle(Theme.green)
            } else if let busy = m.busy {
                ProgressView().controlSize(.small)
                Text(busy)
                Button(m.tr("Cancel","取消"),action:m.cancel).buttonStyle(.plain).foregroundStyle(Theme.green).keyboardShortcut(.cancelAction)
            } else {
                if !m.note.isEmpty && (m.panel != .gating || m.note != m.scopeNote) {
                    Text(m.note).lineLimit(1).truncationMode(.middle).help(m.note)
                }
                if let url = m.exportURL {
                    Button(m.tr("Show in Finder","在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        .buttonStyle(.plain).foregroundColor(Theme.green)
                }
            }
            Spacer()
            if let f = m.frame, let s = m.sample {

                if m.project.wspSource != nil {
                    Button {m.showImportReview()} label: {Label("WSP",systemImage:"info.circle")}
                        .buttonStyle(.plain).foregroundStyle(Theme.green)
                }
                Text("FCS " + s.version); Divider().frame(height:11)
                Text(m.tr("\(f.channels.count) channels","\(f.channels.count) 个通道")); Divider().frame(height:11)
                Text(m.modeLabel(m.project)); Divider().frame(height:11)
                Text(m.mapOpen ? "MLX · Metal" : m.panel == .gating || m.panel == .board ? m.backend : "CPU")
            }
        }.font(.system(size:11.5)).foregroundColor(Theme.muted).frame(height:31).padding(.horizontal,21)
            .background(.white).overlay(alignment:.top) { Rectangle().fill(Theme.border).frame(height:1) }
    }
    var body: some View {
        VStack(spacing:0) {
            WorkbenchHeader(m:m,collapsed:$collapsed).disabled(m.busy != nil)
            Group {
                if m.panel == .board {
                    BoardView(m:m)
                } else if let f = m.frame, m.panel == .layout {
                    FigureLayout(m:m,frame:f)
                } else if let f = m.frame, m.panel == .compensation {
                    CompensationView(m:m,frame:f).id(m.viewport)
                } else if let f = m.frame, m.panel == .statistics {
                    StatisticsWorkbench(m:m,frame:f)
                } else if let f = m.frame, m.panel == .clusters || m.panel == .umap {
                    ExploreWorkbench(m:m,frame:f)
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
            }.disabled(m.busy != nil)
            if m.frame != nil || m.busy != nil || m.batch != nil || !m.note.isEmpty {footer}
        }.font(.system(size:13)).foregroundStyle(Theme.ink).background(.white)
            .tint(Theme.green).environment(\.sidebarHidden,collapsed)
            .overlay { if targeted { RoundedRectangle(cornerRadius:14).stroke(Theme.green,lineWidth:3).padding(5) } }
            .dropDestination(for:URL.self) { urls,_ in
                guard !m.importing, !urls.isEmpty, m.busy == nil else { return false }
                if urls.count == 1, ["cytorhytm","wsp"].contains(urls[0].pathExtension.lowercased()) { m.open(urls[0]) }
                else if m.panel == .board { return m.boardDrop(urls) }
                else { m.add(urls) }
                return true
            } isTargeted: { targeted = $0 }
            .frame(minWidth:1040)
            .ignoresSafeArea(.container,edges:.top)
            .environment(\.locale,Locale(identifier:m.language.rawValue))
            .sheet(item:$m.gateNaming) { request in
                GateNamingSheet(m:m,request:request)
            }
            .sheet(isPresented:$m.cleaning) {
                if let f = m.frame {CleaningDialog(m:m,frame:f)}
            }
            .sheet(item:$m.overlayDraft) { figure in
                if let f = m.frame { OverlayEditor(m:m,frame:f,original:figure) }
            }
            .sheet(isPresented:$m.showingExcel) { ExcelExportDialog(m:m) }
            .alert(m.tr("Couldn’t complete the operation","无法完成操作"),isPresented:Binding(get:{ m.failure != nil },set:{ if !$0 { m.failure = nil } })) {
                if let detail = m.failure, m.message(detail) != detail {
                    Button(m.tr("Copy details","复制详情")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(detail,forType:.string)
                        m.failure = nil
                    }
                }
                Button(m.tr("OK","好")) { m.failure = nil }
            } message:{ Text(m.message(m.failure ?? "")) }
    }
}
