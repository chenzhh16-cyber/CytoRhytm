import SwiftUI

struct AnalysisNavigation: View {
    @ObservedObject var m: Workspace

    private func item(_ title: String, icon: String, compact: Bool, target: Panel? = nil) -> some View {
        let active = target == m.panel
        return Button {
            if let target { m.navigate(target) } else { m.cleaning = true }
        } label: {
            HStack(spacing:5) {
                if !compact { Image(systemName:icon).font(.system(size:12,weight:.medium)) }
                Text(title).font(.system(size:12.5,weight:active ? .semibold : .medium))
            }.foregroundStyle(active ? Theme.green : Theme.muted)
                .padding(.horizontal,compact ? 7 : 10).frame(height:29)
                .background(active ? Theme.pale : .clear,in:RoundedRectangle(cornerRadius:7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
            .help(target.map { m.name($0) + "  ⌥⌘" + $0.shortcut.uppercased() } ?? title)
    }
    private func row(compact: Bool) -> some View {
        HStack(spacing:compact ? 2 : 5) {
            item(m.tr("Clean data","数据清洗"),icon:"slider.horizontal.3",compact:compact)
            item(m.name(.compensation),icon:"square.grid.3x3",compact:compact,target:.compensation)
            item(m.name(.quality),icon:"waveform.path.ecg",compact:compact,target:.quality)
            Divider().frame(height:15).padding(.horizontal,4)
            item("UMAP",icon:"point.3.connected.trianglepath.dotted",compact:compact,target:.umap)
            item(m.name(.clusters),icon:"circle.grid.3x3.fill",compact:compact,target:.clusters)
            item(m.name(.differential),icon:"chart.bar.xaxis",compact:compact,target:.differential)
            Divider().frame(height:15).padding(.horizontal,4)
            item(m.name(.cycle),icon:"circle.dotted",compact:compact,target:.cycle)
            item(m.name(.proliferation),icon:"chart.bar",compact:compact,target:.proliferation)
            item(m.name(.assay),icon:"square.on.square",compact:compact,target:.assay)
        }.fixedSize()
    }
    var body: some View {
        ViewThatFits(in:.horizontal) {
            row(compact:false)
            row(compact:true)
        }.padding(.horizontal,12).frame(maxWidth:.infinity).frame(height:41)
            .background(Theme.surface).overlay(alignment:.bottom) { Rectangle().fill(Theme.border).frame(height:1) }
            .disabled(!m.canNavigate || m.importing)
    }
}

extension Workspace {
    func runTool<Input: Encodable, Output: Decodable>(_ command: String, _ input: Input,
                                                      labels: Data? = nil, receive: @escaping (Output) -> Void) {
        let origin = panel, snapshot = project
        guard origin.isTool, origin.rawValue == command, busy == nil, !importing,
              frame?.hasPendingSamples == false else { return }
        // DifferentialInput carries the exact run's adjustment. Identical labels
        // can belong to different runs, so never infer provenance from label bytes.
        guard origin != .differential || labels != nil else {
            failure = tr("Reopen the cluster result.","请重新打开分群结果。")
            return
        }
        calculate(.tool(origin),name(origin)) { worker,token -> Output in
            try worker.tool(origin,input,labels:labels,project:snapshot,token:token)
        } apply: { value in
            guard self.project == snapshot else {
                self.note = self.tr("Inputs changed. Run the analysis again.","输入已更改，请重新运行分析。")
                return
            }
            receive(value)
        }
    }
}

// A background result can arrive while another tab is visible. Keep only visited
// tools mounted, and discard their drafts when the gate or project inputs change.
struct AnalysisTools: View {
    @ObservedObject var m: Workspace
    let frame: Frame
    @State private var visited = Set<Panel>()
    @ViewBuilder private func content(_ panel: Panel) -> some View {
        switch panel {
        case .proliferation: ProliferationWorkbench(m:m,frame:frame)
        case .differential: DifferentialWorkbench(m:m,frame:frame)
        case .quality: QualityWorkbench(m:m,frame:frame)
        case .assay: AssayWorkbench(m:m,frame:frame)
        default: EmptyView()
        }
    }
    var body: some View {
        ZStack {
            ForEach(Panel.allCases.filter { $0.isTool && (visited.contains($0) || m.panel == $0) },id:\.self) { panel in
                let active = panel == m.panel
                content(panel)
                    .environment(\.sidebarHidden,false)
                    .opacity(active ? 1 : 0).disabled(!active)
                    .accessibilityHidden(!active).allowsHitTesting(active)
            }
        }.onChange(of:m.panel,initial:true) { _,panel in
            if panel.isTool { visited.insert(panel) }
        }.allowsHitTesting(m.panel.isTool)
    }
}
