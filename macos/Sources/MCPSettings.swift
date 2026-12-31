import SwiftUI

struct MCPSettings:View {
    @ObservedObject var m:Workspace
    @ObservedObject var service:MCPService
    @State private var copied = false
    @State private var rotate = false
    private var status:String {
        if service.ready {return m.frame == nil ? m.tr("Listening · No project","已监听 · 未打开项目") : m.tr("Listening","已监听")}
        return service.enabled ? m.tr("Starting…","正在启动…") : m.tr("Off","已关闭")
    }
    private func copy(_ text:String) {
        let board = NSPasteboard.general
        board.clearContents()
        copied = board.setString(text,forType:.string)
        let revision = board.changeCount
        DispatchQueue.main.asyncAfter(deadline:.now()+60) {
            if board.changeCount == revision {board.clearContents()}
            copied = false
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Label(m.tr("Local MCP connection","本机 MCP 连接"),systemImage:"point.3.connected.trianglepath.dotted")
                    .sectionHeading()
                Spacer()
                Toggle("",isOn:Binding(get:{service.enabled},set:{ on in
                    copied = false
                    if on {service.enable(m)} else {service.stop()}
                })).labelsHidden().toggleStyle(.switch).tint(Theme.green)
                    .disabled(!service.enabled && service.port == nil)
                    .accessibilityLabel(m.tr("Enable MCP","启用 MCP"))
            }
            Text(m.tr("Stays on across projects and restarts. Clients can read the current project’s channel and gate labels, counts, tables and UMAP plots. This Mac remembers the three permissions below for all projects.",
                      "开启后，切换项目保持连接，重启应用自动恢复。客户端可读取当前项目的通道和门名、计数、统计表及 UMAP 图片。本机会记住下方三项权限，适用于所有项目。"))
                .fixedSize(horizontal:false,vertical:true)
            HStack {
                Circle().fill(service.ready ? Theme.green : Color.secondary).frame(width:8,height:8)
                Text(status)
                Spacer()
                if service.enabled {
                    Text(service.url).font(.system(.body,design:.monospaced)).textSelection(.enabled)
                } else {
                    Text(m.tr("Port","端口"))
                    TextField("1024–65535",text:Binding(get:{service.portText},set:{service.editPort($0)}))
                        .monospacedDigit().frame(width:94)
                        .accessibilityLabel(m.tr("Local MCP port","本机 MCP 端口"))
                    Button(m.tr("Restore default","恢复默认")) {service.editPort(MCPService.defaultPort)}
                        .disabled(service.portText == MCPService.defaultPort)
                }
            }.padding(12).background(Theme.background,in:RoundedRectangle(cornerRadius:9))
            if service.port == nil {
                Text(m.tr("Enter a port from 1024 to 65535.","请输入 1024 到 65535 之间的端口号。")).foregroundStyle(.red)
            } else if let problem = service.problem {
                Text(problem).foregroundStyle(.red).fixedSize(horizontal:false,vertical:true)
            } else if !service.enabled {
                Text(m.tr("After changing the port, update the address in your client.","更改端口后，请同步更新客户端的连接地址。"))
                    .font(.callout).foregroundStyle(.secondary)
            }
            VStack(alignment:.leading,spacing:11) {
                Toggle(m.tr("Share sample names, group names and biological IDs","共享样本名、分组名和生物学重复编号"),isOn:$service.names)
                Toggle(m.tr("Run analyses, highlight clusters and request exports","运行分析、高亮分群和请求导出"),isOn:$service.analysis)
                Toggle(m.tr("Allow project edits after review in this app","允许修改项目，每次在应用内确认"),isOn:$service.editing)
            }.toggleStyle(.checkbox).disabled(!service.ready)
            Divider()
            HStack {
                Button(m.tr("Copy Codex config","复制 Codex 配置")) {copy(service.codexConfig)}
                Button(m.tr("Copy Authorization","复制 Authorization")) {copy(service.authorization)}
                Spacer()
                Button(m.tr("Reset key…","重置密钥…")) {rotate = true}
            }.disabled(!service.ready)
            Text(copied ? m.tr("Copied with key. Clipboard clears in 60 seconds unless replaced.","已复制，包含密钥。若剪贴板未更改，60 秒后清除。") :
                m.tr("Keep the configuration private. FCS files stay on this Mac. An AI client may send tool results to its model provider.",
                     "配置含密钥，请勿公开。FCS 原件留在本机，AI 客户端可能将工具返回的内容发送给模型服务商。"))
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Text(m.tr("Other local clients can use Streamable HTTP with the address above and the Authorization header.",
                      "其他本机客户端可选择 Streamable HTTP，填入开启后显示的地址和 Authorization 请求头。"))
                .foregroundStyle(Theme.muted).fixedSize(horizontal:false,vertical:true)
            if let last = service.calls.first {
                Text(m.tr("Last request · ","最近调用 · ")+last).font(.callout).foregroundStyle(Theme.green)
                    .help(service.calls.joined(separator:"\n"))
            }
        }.padding(16).frame(maxWidth:.infinity,alignment:.leading)
        .background(Theme.surface,in:RoundedRectangle(cornerRadius:11))
        .alert(m.tr("Reset the connection key?","重置连接密钥？"),isPresented:$rotate) {
            Button(m.tr("Cancel","取消"),role:.cancel){}
            Button(m.tr("Reset","重置"),role:.destructive){copied = false;service.enable(m,rotate:true)}
        } message:{Text(m.tr("Reconfigure clients with the new key.","重置后需重新配置客户端。"))}
    }
}

struct CellSuggestionMenu:View {
    @ObservedObject var m:Workspace
    let run:ClusterRun
    @State private var show = false
    private var suggestions:[CellTypeSuggestion] {
        (0..<run.options.k).compactMap{m.cellSuggestions[run.id]?[run.options.group($0)]}
    }
    var body:some View {
        if !suggestions.isEmpty && run.current(m.project) {
            Button {show.toggle()} label:{
                Label(m.tr("AI candidates","AI 候选")+" · \(suggestions.count)",systemImage:"sparkles")
            }.foregroundStyle(Theme.green).popover(isPresented:$show) {
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        Text(m.tr("Candidate cell types","候选细胞类型")).font(.headline)
                        Spacer()
                        Button(m.tr("Clear","清空")){show = false;m.cellSuggestions[run.id] = nil}
                    }
                    Text(m.tr("Temporary suggestions from the connected client. Select a group to check its phenotype.",
                              "来自外部客户端的临时建议。点击群编号可高亮并核对表型。")).foregroundStyle(.secondary)
                    ScrollView {
                        VStack(alignment:.leading,spacing:10) {
                            ForEach(suggestions) { item in
                                Divider()
                                Button {
                                    guard let i = (0..<run.options.k).first(where:{run.options.group($0) == item.group}) else {return}
                                    show = false
                                    m.refreshPopulation {f in
                                        f.tube = nil; f.sampleGroup = nil; f.bySampleGroup = false
                                        f.selectGroups([i])
                                        if let marker = item.detectors.first {f.marker = marker}
                                    }
                                } label:{
                                    HStack {
                                        Text(verbatim:item.group).fontWeight(.semibold).foregroundStyle(Theme.green)
                                        Text(verbatim:item.candidate).fontWeight(.medium)
                                        Spacer()
                                        Image(systemName:"scope")
                                    }
                                }.buttonStyle(.plain)
                                Text(verbatim:item.evidence)
                                Text(verbatim:item.detectors.map(m.label).joined(separator:" · ")).font(.caption).foregroundStyle(.secondary)
                                Text(verbatim:m.tr("Check · ","待核实 · ")+item.caveat).foregroundStyle(.secondary)
                            }
                        }.textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                    }.frame(height:320)
                }.padding(16).frame(width:410)
            }
        }
    }
}
