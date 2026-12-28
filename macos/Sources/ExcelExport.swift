import SwiftUI
import UniformTypeIdentifiers

struct TablesBar: View {
    @ObservedObject var m: Workspace
    let options: AnalysisOptions
    let canCreate: Bool
    var body: some View {
        let tables = m.project.tables ?? []
        let tabs = tables.map { table in
            PageTab(id:table.id,name:table.name,status:table.waiting == true ? m.tr("Missing gate","缺门") :
                        table.result == nil ? m.tr("Not run","待计算") : nil)
        }
        HStack(spacing:8) {
            PageStrip(m:m,tabs:tabs,selected:m.project.currentTable?.id,
                      placeholder:m.tr("Table 1","统计表 1"),canCreate:canCreate,
                      select:m.selectTable,create:{m.newTable(options)},rename:m.renameTable,remove:m.deleteTable)
            Button { m.showingExcel = true } label: { Label(m.excelExportTitle,systemImage:"tablecells") }
                .buttonStyle(ActionStyle(plain:true)).disabled(!tables.contains(where:{$0.result != nil}))
                .keyboardShortcut("e",modifiers:[.command,.shift])
        }.padding(.horizontal,16).frame(height:Theme.bar)
    }
}

struct ExcelExportDialog: View {
    @ObservedObject var m: Workspace
    @State private var selected = Set<UUID>()
    @State private var separate = false
    private var tables: [StatTable] { m.project.tables ?? [] }
    var body: some View {
        VStack(alignment:.leading,spacing:15) {
            Text(m.tr("Export statistics to Excel","导出统计表到 Excel")).font(.title3.bold())
            Picker("",selection:$separate) {
                Text(m.tr("One workbook · one sheet per table","合并到一个文件，每表一个工作表")).tag(false)
                Text(m.tr("Separate workbooks","每张表单独一个文件")).tag(true)
            }.pickerStyle(.radioGroup).labelsHidden()
            Divider()
            HStack {
                Text(m.tr("Tables","统计表")).sectionHeading()
                Spacer()
                Button(m.tr("All","全选")) { selectAll() }
                Button(m.tr("Clear","清空")) { selected = [] }
            }.buttonStyle(.plain)
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    ForEach(tables) { table in
                        Toggle(isOn:Binding(get:{selected.contains(table.id)},set:{on in
                            if on {selected.insert(table.id)} else {selected.remove(table.id)}
                        })) {
                            HStack {
                                Text(table.name).lineLimit(1)
                                Spacer()
                                Text(table.waiting == true ? m.tr("Missing gate","缺门") : table.result == nil ? m.tr("Not run","待计算") : m.tr("\(table.options.indices.count) tubes","\(table.options.indices.count) 管")).supporting()
                            }
                        }.disabled(table.result == nil)
                    }
                }.padding(3)
            }.frame(height:min(260,CGFloat(tables.count)*31+10))
            Text(m.statisticsExportNote).supporting().fixedSize(horizontal:false,vertical:true)
            HStack {
                Spacer()
                Button(m.tr("Cancel","取消")) { m.showingExcel = false }.keyboardShortcut(.cancelAction)
                Button(m.tr("Continue…","选择位置…")) {
                    let items = tables.filter{selected.contains($0.id)}
                    m.showingExcel = false
                    DispatchQueue.main.async { m.exportExcel(items,separate:separate) }
                }.disabled(selected.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(23).frame(width:440).tint(Theme.green).onAppear { selectAll() }
    }
    private func selectAll() { selected = Set(tables.filter{$0.result != nil}.map(\.id)) }
}

extension Workspace {
    var excelExportTitle: String { tr("Export tables to Excel…","导出 Excel…") }
    var statisticsExportNote: String {
        tr("Exports include all rows from the last calculation, even when filtered. Run again to apply changed settings.",
           "导出最近计算结果的全部行，不受筛选影响。更改设置后请先运行统计。")
    }
    @MainActor func exportExcel(_ tables:[StatTable], separate: Bool) {
        guard busy == nil, !tables.isEmpty else {return}
        let url: URL
        if separate {
            let chooser = NSOpenPanel()
            chooser.canChooseFiles = false; chooser.canChooseDirectories = true; chooser.canCreateDirectories = true
            chooser.message = tr("A new folder will hold one .xlsx file per table.","将在所选位置新建文件夹，每张表一个 .xlsx 文件。")
            guard chooser.runModal() == .OK, let root = chooser.url else {return}
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            url = root.appendingPathComponent("CytoRhytm-" + stamp.string(from:Date()))
        } else {
            let chooser = NSSavePanel()
            if let xlsx = UTType(filenameExtension:"xlsx") { chooser.allowedContentTypes = [xlsx] }
            chooser.nameFieldStringValue = "CytoRhytm.xlsx"
            guard chooser.runModal() == .OK, let target = chooser.url else {return}
            url = target
        }
        writeExcel(tables,separate:separate,url:url)
    }
    func writeExcel(_ tables:[StatTable], separate: Bool, url: URL) {
        guard let frame, !tables.isEmpty, tables.allSatisfy({$0.result != nil}) else {return}
        let doc = project
        calculate(.export(UUID()),tr("Exporting Excel","导出 Excel")) { worker,token in
            try worker.excel(doc,sheets:tables.map(\.name),separate:separate,to:url,token) { i in
                var selected = doc
                selected.selectedTable = tables[i].id
                return try DataExport(doc:selected,frame:frame,linked:nil).csv(.statistics)
            }
        } apply: { _ in
            self.note = self.tr("Excel saved","Excel 已保存"); self.exportURL = url
        }
    }
}
