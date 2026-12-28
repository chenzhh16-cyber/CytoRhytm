import SwiftUI

struct WorkbenchHeader: View {
    @ObservedObject var m: Workspace
    @Binding var collapsed: Bool
    private let analyses: [Panel] = [.compensation,.umap,.clusters,.cycle]
    private var projectTitle: String {
        m.savedURL?.deletingPathExtension().lastPathComponent ?? m.tr("Untitled","未命名项目")
    }
    private var hasRail: Bool {
        if m.mapOpen {return m.linked != nil && !m.editingExploration}
        return ![Panel.compensation,.clusters].contains(m.panel) && (m.frame != nil || m.panel == .board)
    }
    private var brand: some View {
        HStack(spacing:6) {
            Mark().foregroundStyle(Theme.brand).frame(width:24,height:24)
            Text("CytoRhytm").font(.system(size:17,weight:.semibold)).tracking(-0.55)
            Spacer(minLength:0)
            if hasRail {
                Button { collapsed.toggle() } label: {
                    Image(systemName:"sidebar.left").barIcon().foregroundStyle(Theme.muted)
                }.buttonStyle(.plain).help(m.tr("Toggle sidebar","显示或隐藏侧栏"))
                    .keyboardShortcut("s",modifiers:[.control,.command])
            }
        }.padding(.leading,83).padding(.trailing,13).frame(width:Theme.rail,height:Theme.header)
            .background(hasRail && !collapsed ? Theme.background : .white)
            .overlay(alignment:.trailing) {
                if hasRail && !collapsed { Rectangle().fill(Theme.border).frame(width:1) }
            }
    }
    private var projectMenu: some View {
        Menu {
            Button(m.tr("New project","新建项目"),action:m.newProject)
            Button(m.tr("Open project…","打开项目…")) {m.open()}
            Divider()
            Button(m.tr("Import FCS…","导入 FCS…"),action:m.importPanel)
            Button(m.tr("Import FlowJo workspace…","导入 FlowJo 工作区…"),action:m.pickWorkspace)
            Divider()
            Button(m.tr("Save","保存")) {m.save()}.disabled(m.frame == nil)
            Button(m.tr("Save as…","另存为…")) {m.save(asNew:true)}.disabled(m.frame == nil)
        } label: {
            HStack(spacing:8) {
                Image(systemName:"folder").foregroundStyle(Theme.muted)
                if m.dirty { Circle().fill(Theme.green).frame(width:6,height:6).help(m.tr("Unsaved changes","有未保存的修改")) }
                Text(projectTitle).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Image(systemName:"chevron.down").font(.system(size:9)).foregroundStyle(Theme.muted)
            }.frame(height:32).contentShape(Rectangle())
        }.quietMenu().disabled(m.importing).help(projectTitle + (m.dirty ? m.tr(" (edited)","（已修改）") : ""))
    }
    private func tab(_ panel: Panel) -> some View {
        let active = panel == m.panel
        return Button {m.navigate(panel)} label: {
            Text(m.name(panel)).font(.system(size:13.5,weight:active ? .semibold : .medium))
                .padding(.horizontal,10).frame(height:Theme.header).tabIndicator(active)
        }.buttonStyle(.plain)
        .dropDestination(for:String.self) { items,_ in
            guard panel == .layout, let item = items.first, item.hasPrefix("tube:"),
                  let i = m.project.fingerprints.firstIndex(of:String(item.dropFirst(5))) else { return false }
            m.pin(i); m.navigate(.layout); return true
        }
        .disabled((m.frame == nil || m.importing) && panel != .board && panel != .gating)
    }
    private var navigation: some View {
        let active = analyses.contains(m.panel)
        return HStack(spacing:5) {
            tab(.board)
            tab(.gating)
            Menu {
                Button(m.tr("Data cleaning…","数据清洗…")) {m.cleaning = true}
                Divider()
                ForEach(analyses,id:\.self) { panel in
                    Button {m.navigate(panel)} label: {
                        if m.panel == panel {Label(m.name(panel),systemImage:"checkmark")}
                        else {Text(m.name(panel))}
                    }
                }
            } label: {
                HStack(spacing:5) {
                    Text(m.tr("Analysis","分析")).font(.system(size:13.5,weight:active ? .semibold : .medium))
                    Image(systemName:"chevron.down").font(.system(size:9,weight:.medium))
                }.padding(.horizontal,10).frame(height:Theme.header).tabIndicator(active)
            }.quietMenu().disabled(m.frame == nil || m.importing)
            tab(.statistics)
            tab(.layout)
        }.fixedSize()
    }
    private var actions: some View {
        HStack(spacing:7) {
            if m.panel == .gating || m.panel == .compensation {
                Button(action:m.undo) { Image(systemName:"arrow.uturn.backward").barIcon() }
                    .buttonStyle(.plain).disabled(m.importing || m.history.isEmpty).help(m.tr("Undo last edit","撤销上一次编辑"))
            }
            Menu {
                Button(m.tr("Import FCS…","导入 FCS…"),action:m.importPanel).disabled(m.importing)
                Button(m.tr("Open project…","打开项目…")) { m.open() }.disabled(m.importing)
                Button(m.tr("Save project","保存项目")) { m.save() }.disabled(m.importing || m.frame == nil)
                Divider()
                Section(m.tr("Language","界面语言")) {
                    Button { m.switchLanguage(.english) } label: {
                        if m.language == .english { Label("English",systemImage:"checkmark") } else { Text("English") }
                    }
                    Button { m.switchLanguage(.chinese) } label: {
                        if m.language == .chinese { Label("简体中文",systemImage:"checkmark") } else { Text("简体中文") }
                    }
                }
            } label: { Image(systemName:"ellipsis").barIcon() }
                .quietMenu().help(m.tr("More · Language / 简体中文","更多 · 界面语言 / English"))
            Divider().frame(height:17).padding(.horizontal,4)
            Menu {
                if m.panel != .board && (m.linked != nil || m.population?.embedding != nil) {
                    Button(m.tr("UMAP only · PNG…","仅导出 UMAP 图片…")) {m.savePNG(for:m.panel,mapOnly:true)}
                    Button(m.tr("Add UMAP to Layout","将 UMAP 加入排图")) {m.pinCurrentMap(show:true)}
                    Divider()
                }
                if m.panel == .statistics {
                    Button(m.excelExportTitle) { m.showingExcel = true }
                        .disabled(m.project.tables?.contains(where:{$0.result != nil}) != true)
                    Button(m.tr("Export current table to CSV…","导出当前表 CSV…")) { m.export() }.disabled(!m.readyToExport)
                } else if m.panel != .layout {
                    Button(m.panel == .compensation ? m.tr("Export applied matrix CSV","导出已应用矩阵 CSV") : m.tr("Export CSV","导出 CSV")) { m.export() }.disabled(!m.readyToExport)
                }
                if m.panel == .clusters {
                    Button(m.tr("Event labels CSV","逐事件簇标签 CSV")) { m.exportResult(events:true) }.disabled(m.report == nil)
                }
                if m.panel != .compensation && m.panel != .board {
                    Button(m.panel == .umap ? m.tr("UMAP and channel plot · PNG…","UMAP 与通道图一起导出…") : m.tr("Export PNG","导出 PNG 图片")) { m.savePNG(for:m.panel) }.disabled(!m.readyToExport)
                }
                if m.panel != .layout {
                    Divider()
                    Button(m.tr("Arrange and export plots…","排图并导出…")) {m.navigate(.layout)}
                }
            } label: {
                Label(m.tr("Export","导出"),systemImage:"square.and.arrow.up").fontWeight(.medium)
                    .frame(height:32).contentShape(Rectangle())
            }.quietMenu().disabled(m.frame == nil || m.importing)
        }.fixedSize()
    }
    var body: some View {
        HStack(spacing:0) {
            brand
            HStack(spacing:6) {
                projectMenu.disabled(m.busy != nil).frame(minWidth:100,maxWidth:.infinity,alignment:.leading)
                navigation.layoutPriority(2)
                actions.disabled(m.busy != nil).frame(minWidth:155,maxWidth:.infinity,alignment:.trailing)
            }.padding(.horizontal,20).frame(height:Theme.header)
            .overlay(alignment:.bottom){ Rectangle().fill(Theme.border).frame(height:1) }
        }.background(.white)
    }
}
