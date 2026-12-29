import SwiftUI

struct BoardTile {
    let image: CGImage?
    let bins: [Int]?
    let axes: [Domain]
    let count, visible: Int
    var piled = 0
    var additional = [BoardTile]()
    var mapCounts:MapCounts?
}

extension Workspace {
    func name(_ panel: Panel) -> String {
        switch panel {
        case .layout: return tr("Layout","排图")
        case .board: return tr("Workspace","工作区")
        case .gating: return tr("Gating","圈门")
        case .compensation: return tr("Compensation","补偿")
        case .umap: return "UMAP"
        case .clusters: return tr("Populations","分群")
        case .statistics: return tr("Statistics","统计")
        case .cycle: return tr("Cell cycle","细胞周期")
        case .assay: return tr("Cell assays","专项统计")
        case .proliferation: return tr("Proliferation","细胞增殖")
        case .differential: return tr("Cluster differences","分群差异")
        case .quality: return tr("QC & trends","质控与趋势")
        }
    }
    func label(_ name: String) -> String {
        frame?.channels.first{$0.name == name}?.label ?? name
    }
    @MainActor func popBoard() {
        if boardWindow == nil {
            let w = NSWindow(contentRect:NSRect(x:0,y:0,width:1180,height:740),
                             styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView:BoardView(m:self,standalone:true))
            w.contentMinSize = NSSize(width:840,height:520)
            w.center()
            boardWindow = w
        }
        boardWindow?.title = "CytoRhytm · " + name(.board)
        boardWindow?.makeKeyAndOrderFront(nil)
        navigate(.gating)
    }
}

struct BoardView: View {
    @ObservedObject var m:Workspace
    var standalone = false
    var body:some View {
        Group {
            if let frame = m.frame {
                SampleGroupEditor(m:m,frame:frame,standalone:standalone)
                    .id(frame.samples.first?.sha)
            } else if m.importing {
                ProgressView(m.tr("Reading samples","正在读取样本"))
            } else {
                VStack(spacing:16) {
                    Image(systemName:"testtube.2").font(.system(size:32)).foregroundStyle(Theme.green)
                    Text(m.tr("Sample groups","样本分组")).font(.title2.weight(.semibold))
                    Text(m.tr("Drop FCS files here to organize samples for analysis.","拖入 FCS 文件，为项目中的样本分组。")).supporting()
                    Button(action:m.importPanel) {Label(m.tr("Import FCS","导入 FCS"),systemImage:"plus")}
                        .buttonStyle(ActionStyle(primary:true))
                }
            }
        }.canvasPane().tint(Theme.green).font(.system(size:13)).foregroundStyle(Theme.ink)
            .disabled(m.busy != nil)
            .environment(\.locale,Locale(identifier:m.language.rawValue))
    }
}
