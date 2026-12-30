import SwiftUI

enum InterfaceAppearance: String {
    case system, light, dark
    static let preferenceKey = "CytoRhytm.interfaceAppearance"
    static var launch: Self {
        Self(rawValue:UserDefaults.standard.string(forKey:preferenceKey) ?? "") ?? .system
    }

    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named:.aqua)
        case .dark: NSApp.appearance = NSAppearance(named:.darkAqua)
        }
    }
}

struct AppSettings: View {
    @ObservedObject var m:Workspace
    @ObservedObject var updates:GitHubUpdates
    let mcp:MCPService
    enum Section { case general, mcp, algorithms }
    @State private var section:Section = .general
    @AppStorage(InterfaceAppearance.preferenceKey) private var appearance = InterfaceAppearance.system
    @State private var query = ""

    private var repository: some View {
        Link(destination:GitHubUpdate.repository) {
            HStack(spacing:13) {
                Mark().frame(width:35,height:35).foregroundStyle(Theme.brand)
                VStack(alignment:.leading,spacing:4) {
                    Text("CytoRhytm").font(.system(size:17,weight:.semibold))
                    Label(m.tr("Like CytoRhytm? Give us a star on GitHub!","喜欢 CytoRhytm？请在 GitHub 上点个星星！"),
                          systemImage:"star.fill").font(.system(size:12)).foregroundStyle(Theme.muted)
                }
                Spacer()
                HStack(spacing:6) {
                    Text("GitHub").fontWeight(.semibold)
                    Image(systemName:"arrow.up.right").font(.caption.weight(.semibold))
                }.foregroundStyle(Theme.green).padding(.horizontal,12).frame(height:30)
                    .background(Theme.pale,in:RoundedRectangle(cornerRadius:8))
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).help(GitHubUpdate.repository.absoluteString)
    }
    private var general: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(m.tr("General","常规")).sectionHeading()
            VStack(spacing:10) {
                HStack {
                    Text(m.tr("Appearance","外观"))
                    Spacer()
                    Picker(m.tr("Appearance","外观"),selection:$appearance) {
                        Text(m.tr("System","跟随系统")).tag(InterfaceAppearance.system)
                        Text(m.tr("Light","浅色")).tag(InterfaceAppearance.light)
                        Text(m.tr("Dark","深色")).tag(InterfaceAppearance.dark)
                    }.frame(width:292,alignment:.trailing).onChange(of:appearance) { _,value in value.apply() }
                }
                Divider()
                HStack {
                    Text(m.tr("Language","界面语言"))
                    Spacer()
                    Picker(m.tr("Language","界面语言"),selection:Binding(get:{m.language},set:m.switchLanguage)) {
                        Text("English").tag(InterfaceLanguage.english)
                        Text("简体中文").tag(InterfaceLanguage.chinese)
                    }.frame(width:292,alignment:.trailing).disabled(m.busy != nil)
                }
                Divider()
                HStack {
                    Text(m.tr("Version","当前版本"))
                    Text(updates.installed).foregroundStyle(Theme.muted).monospacedDigit()
                    Spacer()
                    Button(m.tr("Check for Updates","检查更新"),action:updates.checkManually)
                        .disabled(updates.notice == .checking || m.analysisActivity != nil)
                }
                if let status = updates.notice {
                    UpdateNotice(m:m,updates:updates,status:status)
                        .frame(maxWidth:.infinity,alignment:.trailing)
                }
            }.labelsHidden().pickerStyle(.segmented).padding(14)
                .background(Theme.surface,in:RoundedRectangle(cornerRadius:11))
        }
    }

    private func reference(_ label:String, _ url:URL) -> some View {
        Link(destination:url) {
            HStack(spacing:3) {
                Text(label)
                Image(systemName:"arrow.up.right").font(.system(size:10,weight:.medium))
            }.foregroundStyle(Theme.green).font(.system(size:12,weight:.medium))
        }.buttonStyle(.plain).help(url.absoluteString)
    }
    private var algorithms: some View {
        let key = query.trimmingCharacters(in:.whitespacesAndNewlines)
        let entries = AlgorithmNote.catalog(m).filter {
            key.isEmpty || $0.title.localizedCaseInsensitiveContains(key) || $0.detail.localizedCaseInsensitiveContains(key)
        }
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(m.tr("About the algorithms","关于算法")).sectionHeading()
                Spacer()
                SearchField(placeholder:m.tr("Find an algorithm","搜索算法"),text:$query).frame(width:185)
            }
            VStack(alignment:.leading,spacing:0) {
                if entries.isEmpty {
                    Text(m.tr("No matching algorithms","没有匹配的算法")).supporting()
                        .frame(maxWidth:.infinity).padding(22)
                }
                ForEach(entries,id:\.title) { entry in
                    if entry.title != entries.first?.title { Divider() }
                    VStack(alignment:.leading,spacing:6) {
                        HStack(spacing:14) {
                            Text(entry.title).fontWeight(.semibold)
                            Spacer()
                            if let paper = entry.paper { reference(m.tr("Paper","论文"),paper) }
                            if let library = entry.library { reference(library.name,library.url) }
                            reference(m.tr("Source","源码"),entry.source)
                        }
                        Text(entry.detail).foregroundStyle(Theme.muted).lineSpacing(3)
                            .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                    }.padding(.vertical,13)
                }
            }.padding(.horizontal,15).background(Theme.surface,in:RoundedRectangle(cornerRadius:11))
        }
    }
    var body: some View {
        VStack(spacing:0) {
            repository.padding(.horizontal,24).padding(.vertical,17).background(Theme.surface)
            Divider()
            Picker(m.tr("Settings","设置"),selection:$section) {
                Text(m.tr("General","常规")).tag(Section.general)
                Text(m.tr("MCP Connection","MCP 连接")).tag(Section.mcp)
                Text(m.tr("Algorithms","算法")).tag(Section.algorithms)
            }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:390).padding(.top,16)
            ScrollView {
                Group {
                    switch section {
                    case .general: general
                    case .mcp: MCPSettings(m:m,service:mcp)
                    case .algorithms: algorithms
                    }
                }.padding(.horizontal,24).padding(.top,17).padding(.bottom,24)
            }.id(section)
            Divider()
            Text(m.tr("Built on open science. Shared with those who respect it.",
                      "源于开放科学，与尊重开放科学的人共享。"))
                .font(.system(size:12,weight:.medium)).foregroundStyle(Theme.green)
                .frame(maxWidth:.infinity).padding(.vertical,12)
        }.font(.system(size:13)).foregroundStyle(Theme.ink).background(Theme.background)
            .tint(Theme.green).environment(\.locale,Locale(identifier:m.language.rawValue))
    }
}
