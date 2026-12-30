import SwiftUI
import AppKit

#if !MAPTEST
@main
#endif
enum CytoRhytm {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let defaults = UserDefaults.standard
        var arguments = defaults.volatileDomain(forName:UserDefaults.argumentDomain)
        arguments["AppleLanguages"] = [InterfaceLanguage.launch.rawValue]
        defaults.setVolatileDomain(arguments,forName:UserDefaults.argumentDomain)
        let app = NSApplication.shared
        let appDelegate = DesktopDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = appDelegate
        withExtendedLifetime(appDelegate) { app.run() }
    }
}

final class WorkbenchWindow: NSWindow {
    weak var workspace: Workspace?
    // SwiftUI delivers tap actions after the original mouse event can change.
    private(set) var clickModifiers:NSEvent.ModifierFlags = []
    override func performKeyEquivalent(with event:NSEvent) -> Bool {
        if workspace?.panel == .clusters, attachedSheet == nil, workspace?.shortcut(event) == true {return true}
        return super.performKeyEquivalent(with:event)
    }
    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown {clickModifiers = event.modifierFlags}
        if event.type == .keyDown, attachedSheet == nil, workspace?.shortcut(event) == true { return }
        super.sendEvent(event)
    }
}

final class DesktopDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let workspace = Workspace()
    private lazy var mcp = MCPService()
    private var mcpPanel:NSPanel?
    private var settingsWindow:NSWindow?
    @MainActor @objc func showSettings() {
        if settingsWindow == nil {
            let settings = NSWindow(contentRect:NSRect(x:0,y:0,width:620,height:600),
                                    styleMask:[.titled,.closable,.resizable],backing:.buffered,defer:false)
            settings.isReleasedWhenClosed = false
            settings.contentView = NSHostingView(rootView:AppSettings(m:workspace,updates:updates))
            settings.contentMinSize = NSSize(width:540,height:410)
            settings.center()
            settingsWindow = settings
        }
        settingsWindow?.title = workspace.tr("Settings","设置")
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
    @MainActor @objc func showMCP() {
        if mcpPanel == nil {
            let panel = NSPanel(contentViewController:NSHostingController(rootView:MCPSettings(m:workspace,service:mcp)))
            panel.title = "CytoRhytm · MCP"
            panel.styleMask = [.titled,.closable,.utilityWindow]
            panel.isReleasedWhenClosed = false
            panel.center()
            mcpPanel = panel
        }
        mcpPanel?.makeKeyAndOrderFront(nil)
    }
    @MainActor private lazy var updates = GitHubUpdates()
    var window: NSWindow!
    private var closing = false
    private var opening: URL?
    func applicationDidFinishLaunching(_ notification: Notification) {
        InterfaceAppearance.launch.apply()
        workspace.warmUp()
        buildMenu()
        workspace.languageDidChange = { [weak self] in self?.buildMenu() }
        let host = NSHostingView(rootView: Workbench(m:workspace,updates:updates))
        let area = NSScreen.main?.visibleFrame.size ?? CGSize(width:1400,height:900)
        let rect = NSRect(x:0, y:0, width:min(1370,max(1040,area.width-78)), height:min(845,max(645,area.height-96)))
        let native = WorkbenchWindow(contentRect:rect,styleMask:[.titled,.closable,.resizable,.miniaturizable,.fullSizeContentView],backing:.buffered,defer:false)
        native.workspace = workspace
        workspace.workbenchWindow = native
        window = native
        window.title = "CytoRhytm"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.delegate = self
        workspace.showMain = { [weak self] in self?.window.makeKeyAndOrderFront(nil) }
        window.acceptsMouseMovedEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.contentMinSize = NSSize(width:1040,height:645)
        window.setContentSize(rect.size)
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps:true)
        let args = CommandLine.arguments
        if let url = opening { workspace.open(url) }
        else if let i = args.firstIndex(of:"--project"), args.count > i+1 {
            workspace.open(URL(fileURLWithPath:args[i+1]))
        }
        else if let i = args.firstIndex(of:"--unmixed"), args.count > i+1 {
            workspace.add([URL(fileURLWithPath:args[i+1])], knownMode:"unmixed")
        }
        #if UITEST
        runUITest()
        #elseif !MAPTEST
        updates.checkIfDue()
        #endif
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        #if !UITEST && !MAPTEST
        if window != nil { updates.checkIfDue() }
        #endif
    }
    func application(_ sender: NSApplication, open urls: [URL]) {
        guard let url = urls.first, ["cytorhytm","wsp"].contains(url.pathExtension.lowercased()) else { return }
        if window == nil { opening = url } else { workspace.open(url) }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !workspace.savingProject else { return false }
        if workspace.busy != nil { workspace.cancel() }
        closing = workspace.discardOK()
        if closing { workspace.stopMCP?(); mcpPanel?.close(); workspace.cancelTraining(); workspace.boardWindow?.close() }
        return closing
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !workspace.savingProject else { return .terminateCancel }
        if workspace.busy != nil { workspace.cancel() }
        return (closing || workspace.discardOK()) ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) { workspace.stopMCP?(); workspace.shutdownWorkers() }

    @objc private func showAbout() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.paragraphSpacing = 5
        let style: [NSAttributedString.Key: Any] = [
            .paragraphStyle: paragraph, .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.labelColor
        ]
        let credits = NSMutableAttributedString(string: workspace.tr(
            "Free and open source, forever.\nYou may modify and redistribute CytoRhytm under GPL-3.0-only. No warranty.\n",
            "永久免费，永久开源。\n可按 GPL-3.0-only 修改和再分发。\n本软件不提供担保。\n"), attributes: style)
        for (title, file) in [(workspace.tr("License", "软件许可"), "LICENSE"),
                              (workspace.tr("Brand policy", "品牌使用规则"), "TRADEMARKS.md")] {
            guard let url = Bundle.main.url(forResource: file, withExtension: nil) else { continue }
            if file != "LICENSE" { credits.append(NSAttributedString(string: "   ·   ", attributes: style)) }
            var link = style
            link[.link] = url
            credits.append(NSAttributedString(string: title, attributes: link))
        }
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits, .init(rawValue: "Copyright"): "© 2026 CytoRhytm contributors"
        ])
    }

    @MainActor func buildMenu() {
        settingsWindow?.title = workspace.tr("Settings","设置")
        let menu = NSMenu()
        func section(_ title: String) -> NSMenu {
            let item = NSMenuItem()
            let list = NSMenu(title:title)
            item.submenu = list
            menu.addItem(item)
            return list
        }
        let app = section("CytoRhytm")
        app.addItem(withTitle:workspace.tr("About CytoRhytm","关于 CytoRhytm"),action:#selector(showAbout),keyEquivalent:"").target = self
        app.addItem(withTitle:workspace.tr("Settings…","设置…"),action:#selector(showSettings),keyEquivalent:",").target = self
        app.addItem(withTitle:workspace.tr("MCP Connection…","MCP 连接…"),action:#selector(showMCP),keyEquivalent:"").target = self
        app.addItem(.separator())
        app.addItem(withTitle:workspace.tr("Check for Updates…","检查更新…"),
                    action:#selector(checkForUpdates),keyEquivalent:"").target = self
        let automatic = app.addItem(withTitle:workspace.tr("Automatically Check for Updates","自动检查更新"),
                                    action:#selector(toggleAutomaticChecks(_:)),keyEquivalent:"")
        automatic.target = self
        automatic.state = updates.automatic ? .on : .off
        app.addItem(withTitle:workspace.tr("Download on GitHub…","前往 GitHub 下载…"),
                    action:#selector(openGitHubReleases),keyEquivalent:"").target = self
        app.addItem(.separator())
        app.addItem(withTitle:workspace.tr("Hide CytoRhytm","隐藏 CytoRhytm"), action:#selector(NSApplication.hide(_:)), keyEquivalent:"h")
        app.addItem(withTitle:workspace.tr("Quit CytoRhytm","退出 CytoRhytm"), action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        let file = section(workspace.tr("File","文件"))
        file.addItem(withTitle:workspace.tr("New Project","新建项目"), action:#selector(newProject),keyEquivalent:"n")
        file.addItem(withTitle:workspace.tr("Open Project…","打开项目…"), action:#selector(openProject),keyEquivalent:"o")
        file.addItem(withTitle:workspace.tr("Import FCS…","导入 FCS…"), action:#selector(add),keyEquivalent:"i")
        file.addItem(withTitle:workspace.tr("Import FlowJo Workspace…","导入 FlowJo 工作区…"),action:#selector(importWSP),keyEquivalent:"I")
        file.addItem(.separator())
        file.addItem(withTitle:workspace.tr("Save Project","保存项目"),action:#selector(save),keyEquivalent:"s")
        file.addItem(withTitle:workspace.tr("Save As…","另存为…"),action:#selector(saveAs),keyEquivalent:"S")
        file.addItem(withTitle:workspace.tr("Package Project and Results…","打包项目和分析结果…"),action:#selector(packageProject),keyEquivalent:"")
        file.addItem(withTitle:workspace.tr("Manage Local Data…","管理本机数据…"),action:#selector(manageStorage),keyEquivalent:"")
        file.addItem(withTitle:workspace.tr("Export…","导出…"),action:#selector(exportCSV),keyEquivalent:"e")
        file.addItem(.separator())
        file.addItem(withTitle:workspace.tr("Close Window","关闭窗口"),action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        let edit = section(workspace.tr("Edit","编辑"))
        edit.addItem(withTitle:workspace.tr("Undo Edit","撤销编辑"), action:#selector(undoEdit),keyEquivalent:"z")
        edit.addItem(.separator())
        edit.addItem(withTitle:workspace.tr("Cut","剪切"),action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        edit.addItem(withTitle:workspace.tr("Copy","复制"),action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        edit.addItem(withTitle:workspace.tr("Paste","粘贴"),action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        edit.addItem(withTitle:workspace.tr("Select All","全选"),action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        let view = section(workspace.tr("View","显示"))
        view.addItem(withTitle:workspace.tr("Scatter","散点图"),action:#selector(scatter),keyEquivalent:"1")
        view.addItem(withTitle:workspace.tr("Density","密度图"),action:#selector(density),keyEquivalent:"2")
        view.addItem(withTitle:workspace.tr("Histogram","直方图"),action:#selector(histogram),keyEquivalent:"3")
        view.addItem(.separator())
        view.addItem(withTitle:workspace.tr("Previous Tube","上一管"),action:#selector(previousTube),keyEquivalent:"[")
        view.addItem(withTitle:workspace.tr("Next Tube","下一管"),action:#selector(nextTube),keyEquivalent:"]")
        view.addItem(.separator())
        for (index,panel) in Panel.allCases.enumerated() {
            let item = view.addItem(withTitle:workspace.name(panel),action:#selector(switchPanel(_:)),keyEquivalent:panel.shortcut)
            item.keyEquivalentModifierMask = [.command,.option]
            item.tag = index
        }
        let win = section(workspace.tr("Window","窗口"))
        win.addItem(withTitle:workspace.tr("Minimize","最小化"),action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        win.addItem(withTitle:workspace.tr("Zoom","缩放"),action:#selector(NSWindow.performZoom(_:)),keyEquivalent:"")
        NSApp.windowsMenu = win
        NSApp.mainMenu = menu
    }
    @objc func switchPanel(_ sender: NSMenuItem) {
        guard workspace.frame != nil, window.attachedSheet == nil,
              Panel.allCases.indices.contains(sender.tag) else {return}
        workspace.navigate(Panel.allCases[sender.tag])
    }
    static let releasesURL = GitHubUpdate.releasesURL
    @MainActor @objc func checkForUpdates() {
        window.makeKeyAndOrderFront(nil)
        updates.checkManually()
    }
    @MainActor @objc func toggleAutomaticChecks(_ sender: NSMenuItem) {
        updates.automatic.toggle()
        sender.state = updates.automatic ? .on : .off
    }
    @objc func openGitHubReleases() {
        NSWorkspace.shared.open(Self.releasesURL)
    }
    @objc func newProject() { workspace.newProject() }
    @objc func openProject() { workspace.open() }
    @objc func importWSP() { workspace.pickWorkspace() }
    @objc func add() { workspace.importPanel() }
    @objc func save() { workspace.save(inBackground:true) }
    @objc func manageStorage() { workspace.showLocalData() }
    @objc func packageProject() { workspace.packageProject() }
    @objc func saveAs() { workspace.save(asNew:true,inBackground:true) }
    @MainActor @objc func exportCSV() { if workspace.busy == nil && workspace.frame != nil { workspace.export() } }
    @objc func undoEdit() { workspace.undo() }
    @objc func scatter() { workspace.setDensity(false) }
    @objc func density() { workspace.setDensity(true) }
    @objc func histogram() { workspace.showHistogram() }
    @objc func previousTube() { workspace.stepTube(-1) }
    @objc func nextTube() { workspace.stepTube(1) }
}

extension DesktopDelegate: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(checkForUpdates) {
            return workspace.analysisActivity == nil && window?.attachedSheet == nil && updates.notice != .checking
        }
        return true
    }
}
