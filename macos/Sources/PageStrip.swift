import SwiftUI

struct PageTab: Identifiable {
    let id: UUID, name: String
    var status: String?
}

struct PageStrip: View {
    @ObservedObject var m: Workspace
    let tabs: [PageTab]
    let selected: UUID?
    let placeholder: String
    var canCreate = true
    let select: (UUID) -> Void
    let create: () -> Void
    let rename: (String) -> Void
    let remove: () -> Void
    @State private var editing = false
    @State private var name = ""
    @FocusState private var focus: Bool

    private func beginRename() {
        guard let tab = tabs.first(where:{$0.id == selected}) else {return}
        name = tab.name; editing = true
    }
    private func tab(_ title:String, active:Bool, status:String?) -> some View {
        HStack(spacing:6) {
            if let status {
                Image(systemName:"exclamationmark.circle").foregroundStyle(.orange).help(status)
            }
            Text(title).font(.system(size:13,weight:active ? .semibold : .medium))
                .lineLimit(1).truncationMode(.middle).frame(maxWidth:146)
        }.fixedSize().padding(.horizontal,11).frame(height:Theme.bar).tabIndicator(active)
    }
    var body: some View {
        HStack(spacing:5) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:4) {
                        if tabs.isEmpty {tab(placeholder,active:true,status:nil)}
                        ForEach(tabs) { item in
                            Button { select(item.id) } label: {
                                tab(item.name,active:item.id == selected,status:item.status)
                            }.id(item.id).help(item.name + (item.status.map{" · " + $0} ?? ""))
                            .accessibilityAddTraits(item.id == selected ? .isSelected : [])
                        }
                    }
                }.onChange(of:selected,initial:true) { _,id in
                    if let id {proxy.scrollTo(id)}
                }
            }.frame(height:Theme.bar)
            Button(action:create) {Image(systemName:"plus").frame(width:26,height:30).contentShape(Rectangle())}
                .disabled(!canCreate).keyboardShortcut("t",modifiers:.command)
                .help(m.tr("New page","新建页"))
            Button(action:beginRename) {Image(systemName:"pencil").frame(width:24,height:30)}
                .disabled(selected == nil).help(m.tr("Rename","重命名"))
                .popover(isPresented:$editing) {
                    HStack {
                        TextField(m.tr("Name","名称"),text:$name).frame(width:184).focused($focus)
                            .onSubmit {rename(name); editing = false}
                        Button(m.tr("Save","保存")) {rename(name); editing = false}
                            .buttonStyle(ActionStyle(primary:true)).disabled(name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    }.padding(14).onAppear {focus = true}
                }
            Button(action:remove) {Image(systemName:"trash").frame(width:24,height:30)}
                .disabled(selected == nil).help(m.tr("Delete page","删除本页"))
        }.buttonStyle(.plain).foregroundStyle(Theme.ink)
        .onChange(of:m.renameRequest) { _,_ in beginRename() }
    }
}
