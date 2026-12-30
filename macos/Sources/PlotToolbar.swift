import SwiftUI

private struct OffscreenEvents: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    var body: some View {
        let outside = frame.outsideCount(histogram:m.project.isHistogram)
        let local = frame.axes.prefix(m.project.isHistogram ? 1 : 2).enumerated()
            .compactMap { $0.element.tubeRange == true ? ($0.offset == 0 ? "X" : "Y") : nil }.joined(separator:"/")
        if !local.isEmpty {
            Text(local + m.tr(" tube range"," 本管范围")).supporting().foregroundStyle(Theme.green)
                .help(m.tr("The shared range would compress this tube. The indicated axes use this tube’s range.",
                           "各管量程差异过大，标出的坐标轴已按本管自动显示。"))
        }
        if outside > 0 {
            let count = outside.formatted()
            Text(m.tr("\(count) outside","图外 \(count) 个"))
                .font(.system(size:11.5,weight:.medium)).foregroundStyle(Theme.adaptive(0xab520a,0xffb780))
                .help(m.tr("Offscreen events keep their gate membership. Use Full range for outliers or Logicle for zero and negative values.",
                           "图外事件保留原门归属。用完整范围查看离群事件，零值和负值可切换到 Logicle 查看。"))
        }
    }
}

struct PlotControls: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @Binding var pathHidden: Bool
    @Environment(\.sidebarHidden) private var collapsed

    private var display: some View {
        let hist = m.project.isHistogram
        let density = m.project.density
        let scatterName = m.tr("Scatter","散点图"), densityName = m.tr("Density","密度图")
        let histogramName = m.tr("Histogram","直方图")
        return Menu {
            Button(scatterName + "    ⌘1") {m.setDensity(false)}
            Button(densityName + "    ⌘2") {m.setDensity(true)}
            Button(histogramName + "    ⌘3") {m.showHistogram()}
            Divider()
            Button(m.tr("Overlay and colors…","叠图与颜色…")) { m.overlayDraft = Figure(m.project,m.project.selected) }.disabled(m.importing)
        } label: {
            HStack(spacing:7) {
                Image(systemName:hist ? "chart.bar.xaxis" : density ? "aqi.medium" : "circle.grid.3x3")
                Text(hist ? histogramName : density ? densityName : scatterName).fontWeight(.medium)
                Image(systemName:"chevron.down").font(.system(size:9))
            }.frame(height:32).contentShape(Rectangle())
        }.quietMenu().fixedSize()
    }
    private var sample: some View {
        let ids = m.tubeOrder
        let position = ids.firstIndex(of:m.project.selected) ?? 0
        return HStack(spacing:5) {
            Text(m.sample?.label ?? "").font(.system(size:19,weight:.semibold)).tracking(-0.3)
                .truncationMode(.middle).help(m.sample?.file ?? "").frame(minWidth:52)
            HStack(spacing:0) {
                ForEach([-1,1],id:\.self) { offset in
                    let label = offset < 0 ? m.tr("Previous tube  ←","上一管  ←") : m.tr("Next tube  →","下一管  →")
                    Button { m.stepTube(offset) } label: {
                        Image(systemName:offset < 0 ? "chevron.left" : "chevron.right").font(.system(size:11,weight:.medium))
                            .frame(width:25,height:30).contentShape(Rectangle())
                    }.disabled(!ids.indices.contains(position+offset))
                        .help(label+"   \(position+1) / \(m.project.paths.count)").accessibilityLabel(label)
                }
            }.foregroundStyle(Theme.muted)
        }
    }
    var body: some View {
        let pct = m.tr("Of all ","占全部 ") + percent(m.sample?.stats.first { $0.id == m.project.focus }?.pct_all)
        return HStack(spacing:m.project.availableMaps.isEmpty ? 10 : 6) {
            sample
            Divider().frame(height:17)
            VStack(alignment:.leading,spacing:2) {
                Text(m.gateLabel(m.project.focus)).font(.system(size:15,weight:.semibold))
                    .truncationMode(.middle).frame(minWidth:50,alignment:.leading)
                if m.project.focus != "All" {
                    ViewThatFits(in:.horizontal) {
                        Text(pct).fixedSize()
                        Text(percent(m.sample?.stats.first { $0.id == m.project.focus }?.pct_all))
                    }.supporting().monospacedDigit()
                }
            }.help(m.gateLabel(m.project.focus)+" · "+pct)
            VStack(alignment:.leading,spacing:2) {
                if let view = m.gateProjection {
                    let count = view.tile.count.formatted()+" / "+frame.count.formatted()
                    Text(count+m.tr(" mapped"," 有坐标")).supporting()
                        .help(m.tr("Mapped events / gate total","有 UMAP 坐标的事件数 / 门内全部事件数"))
                } else {
                    Text(m.tr("\(frame.count.formatted()) events","\(frame.count.formatted()) 个事件")).supporting()
                    OffscreenEvents(m:m,frame:frame)
                }
            }.monospacedDigit().fixedSize()
            if collapsed { Text(m.scopeNote).supporting().fixedSize() }
            Spacer(minLength:2)
            if !m.project.availableMaps.isEmpty {GateMapPicker(m:m)}
            if m.gateProjection != nil {
                Button(m.tr("Original channels","原始通道")) {m.showGateAxes(nil)}
                    .buttonStyle(ActionStyle(plain:true)).fixedSize()
            } else { display }
            Divider().frame(height:17)
            HStack(spacing:4) {
                if m.gateProjection == nil {
                if !m.project.isHistogram {
                    Button {m.setAxis(true,m.project.y)} label: { Image(systemName:"arrow.left.arrow.right").barIcon() }
                        .help(m.tr("Swap axes","交换 X 和 Y 轴"))
                }
                Button {m.overlayDraft = Figure(m.project,m.project.selected)} label: {Image(systemName:"square.2.layers.3d").barIcon()}
                    .help(m.tr("Overlay and colors","叠图与颜色")).disabled(m.importing)
                PlotSizeMenu(m:m)
                AxisRangeButton(m:m,frame:frame)
                }
                Button {m.pin(m.project.selected)} label: {Image(systemName:"rectangle.stack.badge.plus").barIcon()}
                    .help(m.tr("Add to Layout  ⌘L","加入排图  ⌘L"))
                    .draggable("tube:"+frame.samples[m.project.selected].sha)
                if !m.project.activeGates.isEmpty {
                    Button {pathHidden.toggle()} label: {
                        Image(systemName:"sidebar.right").barIcon().foregroundStyle(pathHidden ? Theme.muted : Theme.green)
                    }.help(m.tr("Toggle gate path","显示或隐藏门路径"))
                }
            }.fixedSize()
        }.buttonStyle(.plain).lineLimit(1).padding(.horizontal,24).frame(height:64)
    }
}

struct PlotToolbar: View {
    @ObservedObject var m: Workspace
    @State private var hovered: Tool?
    var body: some View {
        VStack(spacing:6) {
            ForEach(m.project.isHistogram ? [Tool.rangeX] : Tool.allCases,id:\.self) { tool in
                let active = m.tool == tool
                Button { m.pickTool(tool) } label: {
                    Image(systemName:tool.symbol).font(.system(size:16,weight:.medium))
                        .foregroundStyle(active ? Theme.onGreen : Theme.ink)
                        .frame(width:36,height:36)
                        .background(active ? Theme.green : hovered == tool ? Theme.background : Color.clear,
                                    in:RoundedRectangle(cornerRadius:9)).contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(tool.title(m)+"  "+tool.key).accessibilityHint(tool.hint(m))
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .onHover { inside in
                        if inside { hovered = tool }
                        else if hovered == tool { hovered = nil }
                    }
                    .overlay(alignment:.leading) {
                        if hovered == tool {
                            VStack(alignment:.leading,spacing:5) {
                                HStack {
                                    Text(tool.title(m)).fontWeight(.semibold)
                                    Text(tool.key).font(.system(size:11,weight:.medium,design:.monospaced))
                                        .padding(.horizontal,5).padding(.vertical,2).background(Theme.background,in:RoundedRectangle(cornerRadius:4))
                                }
                                Text(tool.hint(m)).supporting().lineLimit(nil)
                            }.padding(11).frame(width:216,alignment:.leading).fixedSize()
                                .background(Theme.surface,in:RoundedRectangle(cornerRadius:9))
                                .overlay(RoundedRectangle(cornerRadius:9).stroke(Theme.border))
                                .shadow(color:.black.opacity(0.09),radius:5,y:2)
                                .offset(x:44).allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
            }
        }.fixedSize().zIndex(1)
    }
}

struct GateBar: View {
    @ObservedObject var m: Workspace
    @State private var showingHelp = false

    private var status: some View {
        HStack(spacing:12) {
            Button { m.setFullRange(m.project.fullRange != true) } label: {
                Label(m.project.fullRange == true ? m.tr("Initial range","初始范围") : m.tr("Full range","完整范围"),
                      systemImage:"scope").frame(height:30).contentShape(Rectangle())
            }.buttonStyle(.plain).help(m.tr("Switch between the initial range for this sample and the full range including outliers","在当前样本的初始范围和包含离群事件的完整范围之间切换"))
            let fitting = m.project.fitGate == true
            Button { m.setGateFit(!fitting) } label: {
                Label(m.tr("Fit current gate","适配当前门"),systemImage:fitting ? "checkmark" : "viewfinder")
                    .fontWeight(.medium).foregroundStyle(Theme.green)
                    .padding(.horizontal,7).frame(height:28)
                    .background(fitting ? Theme.pale : Color.clear,in:RoundedRectangle(cornerRadius:7))
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).fixedSize().accessibilityAddTraits(fitting ? .isSelected : [])
                .help(m.tr("Fit the main distribution in this gate. Click again to restore the previous range. Gate counts stay the same.",
                           "按当前门内事件的主要分布缩放，再点一次恢复原范围。门内计数不变。"))
            Button {m.cleaning = true} label: {
                let removed = (m.sample?.acquired ?? 0) - (m.sample?.stats.first?.count ?? 0)
                Label(removed > 0 ? m.tr("\(removed.formatted()) excluded","已排除 \(removed.formatted())") : m.tr("Data cleaning","数据清洗"),
                      systemImage:"clock").foregroundStyle(removed > 0 ? Theme.green : Theme.muted)
            }.buttonStyle(.plain).disabled(m.importing).help(m.tr("Review acquisition and exclude intervals","检查采集过程并排除异常时段"))
            Spacer()
            if m.project.isHistogram {
                let mode = m.project.histogramMode ?? .count
                Picker(m.tr("Y axis","纵轴"),selection:Binding(get:{mode},set:m.setHistogramMode)) {
                    ForEach(HistogramMode.allCases,id:\.self) {Text($0.title(m)).tag($0)}
                }.fixedSize().help(mode.hint(m))
            } else if m.project.density {
                HStack(spacing:6) {
                    Text(m.tr("Low","低"))
                    LinearGradient(colors:Theme.spectrum,startPoint:.leading,endPoint:.trailing)
                        .frame(width:86,height:6).clipShape(Capsule())
                    Text(m.tr("High","高"))
                }.fixedSize().help(m.tr("Low to high density","密度从低到高"))
            }
            Button { showingHelp.toggle() } label: { Image(systemName:"questionmark.circle").barIcon(13) }
                .buttonStyle(.plain).help(m.tr("Gating gestures and shortcuts","圈门操作与快捷键"))
                .popover(isPresented:$showingHelp,arrowEdge:.bottom) {
                    VStack(alignment:.leading,spacing:9) {
                        Label(m.tool.title(m) + "   " + m.tool.key,systemImage:m.tool.symbol).sectionHeading()
                        Text(m.tool.hint(m))
                        Divider()
                        Text(m.tr("Gates are added automatically. Esc keeps the suggested name.","圈选完成后自动创建门，按 Esc 保留默认名称。"))
                        Text(m.tr("Double-click to enter a gate","双击进入子门"))
                        Text(m.tr("⌥ drag to draw overlapping gates","⌥ 拖动绘制重叠门"))
                        Text(m.tr("Esc to clear   ·   ⌘Z to undo","Esc 清除选区   ·   ⌘Z 撤销"))
                    }.font(.system(size:13)).foregroundStyle(Theme.ink).lineLimit(nil)
                        .fixedSize(horizontal:false,vertical:true).padding(16).frame(width:265).background(Theme.surface)
                }
        }.supporting()
    }
    var body: some View {
        HStack(spacing:7) {
            if m.draft != nil {
                Image(systemName:m.tool.symbol).foregroundStyle(Theme.green)
                if m.tool == .quadrant { regions }
                Text(m.busy == nil ? m.tr("No events. Drag to adjust the selection.","选区内没有事件，拖动调整范围。") :
                        m.tr("Checking selection…","正在核对选区…")).supporting()
                Spacer()
                clear
            } else if !m.polygon.isEmpty {
                Image(systemName:"pentagon").foregroundStyle(Theme.green)
                Text(m.tr("\(m.polygon.count) points","\(m.polygon.count) 个顶点")).fontWeight(.medium)
                Text(m.tr("Click the first point or press Return to close","点击起点或按回车闭合")).supporting()
                Spacer()
                Button(m.tr("Undo point","撤回一点")) { m.polygon.removeLast() }.buttonStyle(ActionStyle(plain:true)).help(m.tr("Delete","退格键"))
                Button(m.tr("Close polygon","闭合多边形"), action:m.finishPolygon).buttonStyle(ActionStyle(primary:true)).disabled(m.polygon.count < 3)
                clear
            } else if m.tool == .quadrant {
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:16) { regions; status }
                    HStack(spacing:12) {
                        RegionPicker(m:m,region:Binding(get:{m.region},set:m.selectRegion),compact:true)
                            .fixedSize().help(m.tr("0 for all four, 1–4 for one quadrant","按 0 创建四象限，按 1–4 选择单个象限"))
                        status
                    }
                }
            } else {
                status
            }
        }.lineLimit(1).padding(.horizontal,18).frame(height:46)
    }
    private var regions: some View {
        RegionPicker(m:m,region:Binding(get:{m.region},set:m.selectRegion))
            .fixedSize().help(m.tr("0 for all four, 1–4 for one quadrant","按 0 创建四象限，按 1–4 选择单个象限"))
    }
    private var clear: some View {
        Button(action:m.clearDraft) {
            Image(systemName:"xmark").foregroundStyle(Theme.muted).frame(width:22,height:27).contentShape(Rectangle())
        }.buttonStyle(.plain).help(m.tr("Clear selection  Esc","清除选区  Esc"))
    }
}
