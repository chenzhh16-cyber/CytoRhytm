import SwiftUI

struct AxisTitle: View {
    @ObservedObject var m: Workspace
    let channels: [Channel]
    let isX: Bool
    let side: CGFloat
    @State private var presented = false
    @State private var hovered = false

    private var title: String {
        if m.gateProjection != nil {return isX ? "UMAP 1" : "UMAP 2"}
        if m.gateProjection == nil && !isX && m.project.isHistogram { return (m.project.histogramMode ?? .count).title(m) }
        let name = isX ? m.project.x : m.project.y
        return channels.first(where:{ $0.name == name })?.label ?? name
    }
    var body: some View {
        let length = side-12
        let tip = isX ? m.tr("Change X channel","更换 X 轴通道") : m.tr("Change Y channel or show histogram","更换 Y 轴通道或查看直方图")
        Button { presented = true } label: {
            HStack(spacing:6) {
                Text(title).font(.system(size:14,weight:.semibold)).lineLimit(1).truncationMode(.middle)
                if m.gateProjection == nil && (isX || !m.project.isHistogram) {
                    let name = isX ? m.project.x : m.project.y
                    Text(m.scaleName(m.project.scales[name] ?? "linear")).supporting().fixedSize()
                }
                Image(systemName:"chevron.down").font(.system(size:9,weight:.semibold))
                    .rotationEffect(.degrees(isX ? 0 : 90)).foregroundStyle(Theme.green)
            }
            .padding(.horizontal,9).frame(width:length,height:26)
            .foregroundStyle(hovered || presented ? Theme.green : Theme.ink)
            .background(hovered || presented ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:6))
            .rotationEffect(.degrees(isX ? 0 : -90))
            .frame(width:isX ? length : 26,height:isX ? 26 : length)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(tip)
        .accessibilityLabel(tip + " · " + title)
        .popover(isPresented:$presented,arrowEdge:isX ? .bottom : .leading) {
            ChannelPicker(m:m,channels:channels,isX:isX,presented:$presented)
        }
    }
}

private struct ChannelPicker: View {
    @ObservedObject var m: Workspace
    let channels: [Channel]
    let isX: Bool
    @Binding var presented: Bool
    @State private var query = ""
    @FocusState private var typing: Bool

    private var matches: [Channel] {
        let key = query.trimmingCharacters(in:.whitespacesAndNewlines)
        let ordered = channels.filter{$0.role == "time"} + channels.filter{$0.role != "time"}
        return key.isEmpty ? ordered : ordered.filter { channel in
            channel.label.localizedCaseInsensitiveContains(key) ||
                (channel.role == "time" && "采集时间 Time".localizedCaseInsensitiveContains(key))
        }
    }
    private var matchesMap:Bool {
        !m.project.availableMaps.isEmpty && (query.isEmpty || "UMAP 1 × UMAP 2".localizedCaseInsensitiveContains(query))
    }
    private func select(_ channel: Channel) {
        presented = false
        m.setAxis(isX,channel.name)
    }
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:7) {
                Image(systemName:"magnifyingglass").foregroundStyle(Theme.muted)
                TextField(m.tr("Search marker or channel","搜索标记物或通道"),text:$query)
                    .textFieldStyle(.plain).focused($typing)
                    .onSubmit {
                        if let first = matches.first {select(first)}
                        else if matchesMap,m.project.availableMaps.count == 1 {
                            presented = false
                            m.showGateAxes(m.project.availableMaps[0].id)
                        }
                    }
            }.padding(.horizontal,12).frame(height:38)
            Divider()
            if matchesMap {
                HStack {
                    GateMapPicker(m:m) { presented = false }
                    Spacer()
                    Text("UMAP 1 × UMAP 2").supporting()
                }.padding(.horizontal,12).frame(height:34)
                Divider()
            }
            if m.gateProjection == nil && query.isEmpty && (isX || !m.project.isHistogram), let frame = m.frame {
                HStack {
                    Text(m.tr("Scale and limits","标度与范围")).supporting()
                    Spacer()
                    ScaleControl(m:m,name:isX ? m.project.x : m.project.y,domain:frame.axes[isX ? 0 : 1])
                    PlotSizeMenu(m:m)
                }.padding(.horizontal,12)
                Divider()
            }
            if m.gateProjection == nil && !isX && query.isEmpty && m.project.isHistogram {
                Picker(m.tr("Y axis","纵轴"),selection:Binding(get:{m.project.histogramMode ?? .count},set:m.setHistogramMode)) {
                    ForEach(HistogramMode.allCases,id:\.self) {Text($0.title(m)).tag($0)}
                }.padding(9)
                Divider()
            }
            if !isX && query.isEmpty {
                Button {
                    presented = false
                    m.showHistogram()
                } label: {
                    HStack {
                        Image(systemName:"chart.bar.xaxis")
                        Text(m.tr("Histogram","直方图"))
                        Spacer()
                        if m.gateProjection == nil && m.project.isHistogram { Image(systemName:"checkmark") }
                    }.foregroundStyle(Theme.green).padding(.horizontal,12).frame(height:34).contentShape(Rectangle())
                }.buttonStyle(.plain)
                Divider()
            }
            ScrollView {
                VStack(spacing:1) {
                    ForEach(matches) { channel in
                        let selected = m.gateProjection == nil && (isX ? m.project.x == channel.id : !m.project.isHistogram && m.project.y == channel.id)
                        Button { select(channel) } label: {
                            HStack(spacing:8) {
                                if channel.role == "time" {
                                    Image(systemName:"clock").foregroundStyle(Theme.green)
                                    Text(channel.label).fontWeight(.medium)
                                } else {Text(channel.marker.isEmpty ? channel.displayName : channel.marker).fontWeight(.medium)}
                                Spacer(minLength:6)
                                if channel.role == "time" {Text(m.tr("Acquisition","采集时间")).supporting()}
                                else if !channel.marker.isEmpty { Text(channel.displayName).font(.system(size:11)).foregroundStyle(Theme.muted) }
                                Image(systemName:"checkmark").font(.system(size:10,weight:.bold)).opacity(selected ? 1 : 0)
                            }.lineLimit(1).truncationMode(.middle).padding(.horizontal,8).frame(height:29)
                            .foregroundStyle(selected ? Theme.green : Theme.ink)
                            .background(selected ? Theme.pale : Color.clear,in:RoundedRectangle(cornerRadius:5))
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain).help(channel.label)
                    }
                    if matches.isEmpty && !matchesMap { Text(m.tr("No channels found","没有匹配的通道")).supporting().padding(12) }
                }.padding(5)
            }.frame(height:min(275,CGFloat(channels.count)*30+10))
        }.frame(width:266).font(.system(size:13)).background(Theme.surface)
        .onAppear { typing = true }
        .onExitCommand { presented = false }
    }
}
