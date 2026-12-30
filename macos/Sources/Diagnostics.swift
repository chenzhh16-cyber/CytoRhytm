import Foundation

extension Workspace {
    // The CLI retains its existing diagnostic language. Offer the raw diagnostic separately.
    func message(_ error: String) -> String {
        guard language == .english, error.range(of:"\\p{Han}",options:.regularExpression) != nil else { return error }
        let messages: [(String,String)] = [
            ("聚类","Select at least two varying channels and enough events for K-means."),
            ("空簇","Empty cluster. Reduce K or change the selected channels."),
            ("分析通道","Select valid analysis channels."),
            ("单个 DNA","Select a DNA area channel and confirm the singlet population."),
            ("坐标范围无效","Check the axis limits. Log requires a positive minimum."),
            ("UMAP 样本","Invalid UMAP sample selection or source index."),
            ("UMAP 事件索引","Invalid UMAP event index."),
            ("无法加载 umap-learn","Unable to load umap-learn. Check the bundled analysis engine."),
            ("需要 umap-learn","The installed umap-learn version does not match this build."),
            ("umap-learn 实际配置","The UMAP settings did not match the requested Adam configuration."),
            ("拟合失败","UMAP fitting failed. Check the input and UMAP settings."),
            ("UMAP 距离曲线","Could not fit the UMAP distance curve. Check spread and min_dist."),
            ("UMAP 至少需要 32","Choose at least 32 events for UMAP."),
            ("UMAP 至少需要两个","Choose at least two distinct channels with varying values."),
            ("UMAP 预览量","Increase the preview size or select fewer tubes."),
            ("UMAP 坐标","UMAP returned invalid coordinates."),
            ("找不到原始 FCS","A source FCS file is missing. Restore it to its saved location and try again."),
            ("原始文件指纹","A source file has changed. Restoring its gates was blocked."),
            ("源数据已改变","Source files changed during export. No results were published."),
            ("重复样本","This sample is already in the project. Choose a different FCS file."),
            ("面板冲突","Panels do not match. Check the detectors, markers and units in each file."),
            ("缺少探测器","A detector name is missing. Check the channel definitions."),
            ("重名","Duplicate channel names cannot be mapped unambiguously."),
            ("多个数据集","Only single-dataset FCS files are supported."),
            ("需要 FCS","Choose a single-dataset FCS 3.0 or 3.1 file."),
            ("结束位置偏差","The FCS data offset is off by one byte. Check the source or re-export it."),
            ("至少需要两个通道","Select an FCS file with at least two channels."),
            ("数据区大小","The data length does not match the recorded event and channel counts."),
            ("非有限数值","Non-finite values were detected. No events were removed or replaced."),
            ("读取失败","Could not read the FCS file. Check for missing or truncated data."),
            ("解析失败","The FCS file could not be parsed."),
            ("无 SPILL","This sample has no embedded spillover matrix. Check the processing mode."),
            ("重复补偿","This file has already been compensated. Do not apply another matrix."),
            ("补偿矩阵","The compensation matrix could not be applied. Check the detector names and matrix."),
            ("项目版本","This project version or sample record is invalid."),
            ("项目中的通道","Project channels do not match the FCS panel."),
            ("项目选中的","The saved sample or gate could not be found."),
            ("两个不同通道","Choose two different channels."),
            ("门 ID 无效","Choose a unique gate name. Avoid reserved names and leading =, +, - or @."),
            ("多边形","Draw at least three points that are not on the same line."),
            ("区间边界","Drag between two different values to select a range."),
            ("边界无效","Draw a selection with nonzero width and height."),
            ("已切换父门","The parent changed. Please draw a new gate."),
            ("版本或任务号","The analysis response does not match this request."),
            ("分析进程已停止","The local analysis process stopped. Try again."),
            ("更新应用","The app and analysis engine versions do not match."),
            ("坐标或事件数","The number of points does not match the event count."),
            ("未收到圈门","No gate statistics were received."),
            ("请保存为","Save as a .cytorhytm project file."),
            ("新的导出","The export directory already exists. Choose another destination.")
        ]
        return messages.first(where:{ error.contains($0.0) })?.1 ?? "Check the source files, project settings and gate definitions."
    }
}
