import SwiftUI

extension Project {
    func dependentFigures(_ id:UUID) -> Set<UUID> {
        Set(pages.flatMap(\.figures).filter{$0.map?.run == id}.map(\.id))
    }

    // A membership gate owns its bitmap. Keep its source UUID as provenance
    // so deleting a map never reassigns that gate to an unrelated embedding.
    mutating func removeEmbedding(_ id:UUID) {
        guard var maps = embeddings, let i = maps.firstIndex(where:{$0.id == id}) else {return}
        let active = embeddingIndex.flatMap{maps[$0].id}
        maps.remove(at:i)
        embeddings = maps.isEmpty ? nil : maps
        selectedEmbedding = maps.isEmpty ? nil : (active == id ? maps[min(i,maps.count-1)].id : active)
        if gateAxes?.embedding == id {gateAxes = nil}
        let removed = dependentFigures(id)
        if !removed.isEmpty {
            var updated = pages
            for p in updated.indices {
                updated[p].figures.removeAll {removed.contains($0.id)}
                for key in removed {updated[p].positions?[key.uuidString] = nil}
            }
            setPages(updated,active:currentLayout.id)
        }
    }
}

struct RemoveEmbeddingButton:View {
    @ObservedObject var m:Workspace
    let run:Embedding
    @State private var confirm = false
    var body:some View {
        let count = m.project.dependentFigures(run.id).count
        let ordinal = (m.project.embeddings?.firstIndex(where:{$0.id == run.id}) ?? 0)+1
        Button {confirm = true} label:{ Image(systemName:"trash") }
            .buttonStyle(.plain).help(m.tr("Delete this UMAP…","删除这次 UMAP…"))
            .accessibilityLabel(m.tr("Delete this UMAP","删除这次 UMAP"))
            .disabled(m.busy != nil || m.training || m.importing)
            .alert(m.tr("Delete UMAP \(ordinal)?","删除 UMAP \(ordinal)？"),isPresented:$confirm) {
                Button(m.tr("Cancel","取消"),role:.cancel){}
                Button(m.tr("Delete","删除"),role:.destructive){m.removeEmbedding(run.id)}
            } message: {
                Text(m.tr("Remove \(run.details.count) points, its brush and \(count) linked layout plots from this project. FCS files, membership gates and clustering are kept. Save the project to keep this change.",
                          "将从这个项目移除 \(run.details.count) 个点、该图的框选和 \(count) 张关联排图。保留原始 FCS、已创建的子门和分群。保存项目后生效。"))
            }
    }
}
