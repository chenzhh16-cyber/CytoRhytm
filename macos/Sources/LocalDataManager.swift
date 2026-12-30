import SwiftUI
import UniformTypeIdentifiers

extension Workspace {
    func showLocalData() {
        guard !importing, busy == nil, workbenchWindow?.attachedSheet == nil else { return }
        managingStorage = true
    }
}

struct LocalDataManager: View {
    @ObservedObject var m: Workspace
    @State private var data = DataInventory()
    @State private var selection = Set<String>()
    @State private var working = false
    @State private var status = ""
    @State private var problem = ""
    @State private var search = ""
    private var store: ResultStore { ResultStore.local(for:m.savedURL ?? URL.temporaryDirectory.appendingPathComponent("Untitled")) }
    private var removable: Set<String> { data.removable(selection) }
    private func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount:Int64(bytes),countStyle:.file)
    }

    private func refresh(_ action: @escaping (ResultStore, Set<String>) throws -> Void = { _,_ in },
                         done: String = "") {
        guard !working else {return}
        working = true; status = ""; problem = ""
        let store = store, project = m.project, saved = m.lastSaved
        let cache = ReopenCache.standardRoot
        DispatchQueue.global(qos:.userInitiated).async {
            var snapshot = DataInventory(), issue: Error?
            do {
                var active = try project.activeResultIDs()
                if saved != project { active.formUnion(try saved.activeResultIDs()) }
                do { try action(store,active) } catch { issue = error }
                snapshot = try store.inventory(active:active,cacheRoot:cache)
            } catch { issue = error }
            let result = snapshot, error = issue
            DispatchQueue.main.async {
                data = result; selection.removeAll(); working = false
                if let error {
                    switch error {
                    case ResultStore.InventoryError.notLocal:
                        problem = m.tr("Select a local format 8 project with external results.","请选择含本机结果引用的格式 8 项目。")
                    case ResultStore.InventoryError.changed:
                        problem = m.tr("References changed. Review the updated list.","项目引用已变化，请重新检查列表。")
                    case ResultStore.InventoryError.invalidFolder:
                        problem = m.tr("Storage folder is unavailable.","无法访问存储目录。")
                    default: problem = error.localizedDescription
                    }
                } else { status = done }
            }
        }
    }

    private func addReferences() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension:"cytorhytm")!]
        panel.allowsMultipleSelection = true
        panel.message = m.tr("Protect results used by moved or copied project files. FCS files will not be opened.",
                             "选择移动或复制过的项目，保护它们引用的结果。无需读取原始 FCS。")
        guard panel.runModal() == .OK else {return}
        let urls = panel.urls
        refresh({ store,_ in
            for url in urls { try store.register(url) }
        },done:m.tr("Project references updated.","项目引用已更新。"))
    }

    private func confirm(_ title: String, _ detail: String, _ action: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning; alert.messageText = title; alert.informativeText = detail
        alert.addButton(withTitle:m.tr("Cancel","取消"))
        alert.addButton(withTitle:action).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func trash() {
        let ids = removable, rows = selection, amount = size(data.bytes(ids))
        guard !ids.isEmpty, confirm(
            m.tr("Move \(amount) of analysis results to Trash?","将 \(amount) 分析结果移到废纸篓？"),
            m.tr("Unregistered copies and disconnected drives may still need these results. Affected projects may require a backup or a new analysis. Project and FCS files stay in place. Space is released when Trash is emptied.",
                 "未登记的副本或离线磁盘上的项目仍可能需要这些结果，移走后可能要从备份恢复或重新分析。项目文件和原始 FCS 会保留。清空废纸篓后才会释放空间。"),
            m.tr("Move to Trash","移到废纸篓")) else {return}
        refresh({ store,active in
            try store.moveResults(ids,selected:rows,active:active)
        },done:m.tr("Moved \(amount) to Trash.","已将 \(amount) 移到废纸篓。"))
    }

    private func clearCache() {
        guard let root = ReopenCache.standardRoot, confirm(
            m.tr("Clear the plot and gate cache?","清空绘图和圈门缓存？"),
            m.tr("The next open may take longer. UMAP, clustering and frozen gate data will be kept.",
                 "下次打开项目可能需要更多时间。UMAP、聚类和固定子门的成员数据会保留。"),
            m.tr("Clear cache","清空缓存")) else {return}
        let files = Set(data.cache.keys)
        refresh({ store,_ in
            let current = try store.inventory(active:[],cacheRoot:root)
            for file in current.cache.keys where files.contains(file) { try FileManager.default.removeItem(at:file) }
        },done:m.tr("Cache cleared.","已清空缓存。"))
    }

    private var summary: some View {
        HStack(spacing:20) {
            VStack(alignment:.leading,spacing:5) {
                Label(m.tr("Saved results","长期保留的结果"),systemImage:"externaldrive")
                Text(size(data.resultBytes)).font(.title2.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(m.tr("Never cleared automatically","不会自动清理")).font(.caption)
            }.frame(maxWidth:.infinity,alignment:.leading)
            Divider()
            VStack(alignment:.leading,spacing:5) {
                Label(m.tr("Plot and gate cache","绘图和圈门缓存"),systemImage:"chart.dots.scatter")
                Text(size(data.cacheBytes)).font(.title2.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(m.tr("Rebuilt on demand","可按需重新生成")).font(.caption)
            }.frame(maxWidth:.infinity,alignment:.leading)
            Button(m.tr("Clear cache…","清空缓存…"),action:clearCache)
                .buttonStyle(ActionStyle()).disabled(data.cache.isEmpty)
        }.foregroundStyle(Theme.muted).padding(16).frame(height:106)
            .background(Theme.background,in:RoundedRectangle(cornerRadius:12))
    }

    private func row(_ item:DataInventory.Row) -> some View {
        let locked = item.found || item.ids.isSubset(of:data.protected)
        return HStack(spacing:12) {
            if locked {
                Image(systemName:"lock").foregroundStyle(Theme.muted).frame(width:18)
            } else {
                Toggle(m.tr("Select","选择"),isOn:Binding(get:{selection.contains(item.id)},set:{ enabled in
                    if enabled {selection.insert(item.id)} else {selection.remove(item.id)}
                })).toggleStyle(.checkbox).labelsHidden().frame(width:18)
            }
            VStack(alignment:.leading,spacing:4) {
                HStack(spacing:8) {
                    Text(item.url?.deletingPathExtension().lastPathComponent ?? m.tr("Unassigned results","未关联的结果"))
                        .fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if let _ = item.url {
                        Text(m.tr("\(item.maps) UMAP · \(item.clusters) clusters","\(item.maps) 个 UMAP · \(item.clusters) 次聚类"))
                            .font(.caption).foregroundStyle(Theme.muted).fixedSize()
                    }
                }
                Text(item.url?.path ?? m.tr("Older saves or projects not yet registered","可能来自历史保存或尚未登记的项目"))
                    .font(.caption).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
                    .help(item.url?.path ?? "")
            }
            Spacer(minLength:6)
            if item.found, let url = item.url {
                Button {NSWorkspace.shared.activateFileViewerSelecting([url])} label: {
                    Label(m.tr("Show in Finder","在访达中显示"),systemImage:"folder")
                }.buttonStyle(.plain).foregroundStyle(Theme.green)
            } else {
                Text(locked ? m.tr("In use","使用中") : item.url == nil ? m.tr("Review","待核对") : m.tr("Path missing","原路径未找到"))
                    .foregroundStyle(locked ? Theme.muted : Color.brown)
            }
            Text(size(data.bytes(item.ids))).monospacedDigit().frame(width:94,alignment:.trailing)
        }.padding(.vertical,9).padding(.horizontal,6)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text(m.tr("Manage local data","管理本机数据")).font(.title2.weight(.semibold))
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button { refresh() } label: { Image(systemName:"arrow.clockwise") }
                    .buttonStyle(.plain).help(m.tr("Refresh","刷新"))
            }
            summary
            HStack {
                Text(m.tr("Project references","项目引用")).fontWeight(.semibold)
                Spacer()
                TextField(m.tr("Search projects","搜索项目"),text:$search).textFieldStyle(.roundedBorder).frame(width:175)
                Button(m.tr("Register projects…","关联已有项目…"),action:addReferences).buttonStyle(ActionStyle())
            }
            ScrollView {
                LazyVStack(spacing:0) {
                    if data.rows.isEmpty && !working {
                        Text(m.tr("No local results","暂无本机结果")).foregroundStyle(Theme.muted).padding(.top,76)
                    }
                    ForEach(data.rows.filter {search.isEmpty || $0.url?.path.localizedCaseInsensitiveContains(search) == true}) { item in
                        row(item)
                        Divider()
                    }
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
            Text(m.tr("Rows can share data. Only selected results unused by other known projects can be moved. Register moved or copied projects first.",
                      "不同项目可能共用数据。只能移走其他已知项目未使用的选中结果。清理前请先关联移动或复制过的项目。"))
                .font(.callout).foregroundStyle(Theme.muted).fixedSize(horizontal:false,vertical:true)
            if !problem.isEmpty { Text(problem).foregroundStyle(.red).lineLimit(3) }
            else if !status.isEmpty { Text(status).foregroundStyle(Theme.green) }
            HStack {
                Button(m.tr("Move to Trash…","移到废纸篓…"),role:.destructive,action:trash).disabled(removable.isEmpty)
                Text(m.tr("Selected \(selection.count) · \(size(data.bytes(removable))) eligible",
                          "已选 \(selection.count) 项 · 可移走 \(size(data.bytes(removable)))")).foregroundStyle(Theme.muted)
                Spacer()
                Button(m.tr("Done","完成")) {m.managingStorage = false}.buttonStyle(ActionStyle(primary:true))
                    .keyboardShortcut(.defaultAction)
            }
        }.disabled(working).interactiveDismissDisabled(working)
            .padding(24).frame(width:760,height:568).background(Theme.surface)
            .font(.system(size:13)).foregroundStyle(Theme.ink).tint(Theme.green)
            .onAppear {refresh()}
    }
}
