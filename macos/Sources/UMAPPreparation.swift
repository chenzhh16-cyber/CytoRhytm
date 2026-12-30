import SwiftUI

enum UMAPPreparation {
    case unchecked, checking, required, compiling, ready, failed
}

extension Workspace {
    // The helper gets a command only. No sample, project, workspace or MCP input.
    func checkUMAP() {
        guard umapProcess == nil else { return }
        launchUMAPHelper(compile:false)
    }

    func prepareUMAP() {
        guard umapProcess == nil, umapPreparation == .required || umapPreparation == .failed else { return }
        launchUMAPHelper(compile:true)
    }

    func cancelUMAPPreparation() {
        guard let process = umapProcess else { return }
        umapProcess = nil
        umapPreparation = .required
        if process.isRunning { process.terminate() }
    }

    private func launchUMAPHelper(compile:Bool) {
        let process = Process()
        process.executableURL = Bundle.main.resourceURL?.appendingPathComponent("CytoEngine/CytoEngine")
        process.currentDirectoryURL = process.executableURL?.deletingLastPathComponent()
        process.arguments = [compile ? "--prepare-umap" : "--check-umap"]
        process.environment = Bridge.workerEnvironment(temporary:FileManager.default.temporaryDirectory)
        process.standardInput = FileHandle.nullDevice
        let progress = Pipe()
        process.standardOutput = progress
        if compile {
            umapStepsDone = 0
            umapStarted = Date()
            // One byte per completed stage. Reads can contain multiple stages.
            progress.fileHandleForReading.readabilityHandler = { [weak self, weak process] handle in
                let data = handle.availableData
                if data.isEmpty {handle.readabilityHandler = nil; return}
                guard let step = data.filter({ (1...4).contains($0) }).max() else {return}
                DispatchQueue.main.async { [weak self, weak process] in
                    guard let self, let process, self.umapProcess === process else {return}
                    self.umapStepsDone = max(self.umapStepsDone,Int(step))
                }
            }
        }
        process.qualityOfService = .utility
        process.terminationHandler = { [weak self] finished in
            progress.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async {
                guard let self, self.umapProcess === finished else { return }
                self.umapProcess = nil
                if finished.terminationReason == .exit, finished.terminationStatus == 0 {
                    self.umapPreparation = .ready
                    if compile {
                        self.umapStepsDone = 5
                        self.note = self.tr("UMAP is ready on this Mac","UMAP 编译完成，可以开始分析")
                    }
                } else if !compile && finished.terminationStatus == 3 {
                    self.umapPreparation = .required
                } else {
                    self.umapPreparation = .failed
                }
            }
        }
        umapProcess = process
        umapPreparation = compile ? .compiling : .checking
        do { try process.run() }
        catch {
            progress.fileHandleForReading.readabilityHandler = nil
            umapProcess = nil
            umapPreparation = .failed
        }
    }
}

struct UMAPPreparationBar: View {
    @ObservedObject var m:Workspace
    private var stages:[String] {
        [m.tr("Load umap-learn","加载 umap-learn"),
         m.tr("Compile exact search","编译小样本精确近邻搜索"),
         m.tr("Compile approximate search and layout","编译近邻搜索和降维布局"),
         m.tr("Compile high-dimensional search","编译高维近邻搜索"),
         m.tr("Save and verify files","保存并校验编译文件")]
    }
    var body:some View {
        let state = m.umapPreparation
        if state == .required || state == .compiling || state == .failed {
            HStack(spacing:14) {
                if state == .compiling {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName:state == .failed ? "exclamationmark.triangle" : "cpu")
                        .font(.system(size:20)).foregroundStyle(Theme.green)
                }
                VStack(alignment:.leading,spacing:4) {
                    if state == .compiling {
                        let done = min(m.umapStepsDone,stages.count-1)
                        HStack {
                            Text("UMAP · \(done+1)/\(stages.count)  \(stages[done])").fontWeight(.medium)
                            Spacer()
                            Text(m.umapStarted,style:.timer).monospacedDigit().fixedSize()
                        }
                        if done == 0 {
                            ProgressView().progressViewStyle(.linear)
                        } else {
                            ProgressView(value:Double(done),total:Double(stages.count)).progressViewStyle(.linear)
                        }
                        Text(m.tr("Usually takes 1–3 minutes. Steps vary in length. You can keep working.",
                                  "预计需要 1–3 分钟。各步骤耗时不同，编译期间可继续使用其他功能。")).supporting()
                    } else if state == .failed {
                        Text(m.tr("Couldn’t prepare UMAP","UMAP 准备失败")).fontWeight(.medium)
                        Text(m.tr("Check the available disk space and write access to Application Support, then try again.",
                                  "请检查磁盘空间和应用支持目录的写入权限，然后重试。")).supporting()
                    } else {
                        Text(m.tr("Prepare UMAP on this Mac","首次使用 UMAP")).fontWeight(.medium)
                        Text(m.tr("CytoRhytm uses umap-learn with Adam. Compiling it on this Mac takes about 1–3 minutes and uses no sample data.",
                                  "CytoRhytm 使用官方 umap-learn 的 Adam 优化器。首次使用需在本机编译，预计 1–3 分钟，无需读取你的样本。")).supporting()
                        Text(m.tr("The compiled files stay on this Mac. Interface updates keep them. Engine updates or missing files may require recompilation.",
                                  "编译文件保存在这台 Mac 上。仅更新界面时可继续使用。分析引擎升级或文件丢失后可能需要重新编译。")).supporting()
                    }
                }.fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:4)
                if state == .compiling {
                    Button(m.tr("Cancel compilation","取消编译")) {m.cancelUMAPPreparation()}.buttonStyle(ActionStyle())
                } else {
                    Button(state == .failed ? m.tr("Try again","重试") : m.tr("Start compilation","开始编译")) {
                        m.prepareUMAP()
                    }.buttonStyle(ActionStyle(primary:true)).disabled(m.training)
                }
            }.padding(.horizontal,18).padding(.vertical,12).background(Theme.green.opacity(0.06))
            Divider()
        }
    }
}
