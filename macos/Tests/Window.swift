import AppKit
import SwiftUI

// Exercise a real window without posting events to other applications.
@MainActor
extension DesktopDelegate {
    private func capture(_ name: String, in dir: URL, sheet: NSWindow? = nil) throws {
        let v = (sheet ?? window).contentView!
        v.layoutSubtreeIfNeeded()
        v.displayIfNeeded()
        let rect = v.bounds
        guard let rep = v.bitmapImageRepForCachingDisplay(in: rect) else { throw Failure("capture") }
        v.cacheDisplay(in:rect,to:rep)
        guard let data = rep.representation(using:.png,properties:[:]) else { throw Failure("png") }
        try data.write(to:dir.appendingPathComponent(name + ".png"))
        print("Captured", name, rect, workspace.frame?.count ?? -1, workspace.backend)
        fflush(stdout)
    }
    private func waitUntilReady() async throws {
        try await Task.sleep(nanoseconds:180_000_000)
        for _ in 0..<1800 {
            try await Task.sleep(nanoseconds:100_000_000)
            if let message = workspace.failure { throw Failure(message) }
            if workspace.busy == nil && !workspace.training && !workspace.calculations.active {
                try await Task.sleep(nanoseconds:180_000_000)
                if workspace.busy == nil && !workspace.training && !workspace.calculations.active { return }
            }
        }
        throw Failure("Timed out")
    }
    private func press(_ key: String, _ code: UInt16) async throws {
        guard let e = NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime, windowNumber:window.windowNumber,
            context:nil, characters:key, charactersIgnoringModifiers:key, isARepeat:false, keyCode:code)
        else { throw Failure("keypress") }
        window.sendEvent(e)
        try await waitUntilReady()
    }
    @discardableResult
    private func nameGate(_ name: String? = nil, escape: Bool = false, captureIn dir: URL? = nil) async throws -> Int {
        let m = workspace
        guard let request = m.gateNaming, m.draft == nil,
              m.project.activeGates.suffix(request.added.count).elementsEqual(request.added),
              window.attachedSheet == nil, let field = window.firstResponder as? NSTextView else {
            throw Failure("Gate must be saved and inline name focused before confirmation")
        }
        let sheet: NSWindow = window
        let initial = request.suggested(request.initialRegion)
        let before = m.history.count
        guard field.string == initial else {throw Failure("Incorrect gate suggestion: \(field.string) / \(initial)")}
        if let dir {
            let title = request.quadrants ? "quadrant-name" : "gate-name"
            try capture(title + (m.language == .english ? "-en" : "-zh"),in:dir,sheet:sheet)
        }
        if let name {
            guard field.selectedRange() == NSRange(location:0,length:(initial as NSString).length) else {
                throw Failure("Suggested name is not selected: \(field.selectedRange())")
            }
            field.insertText(name,replacementRange:field.selectedRange())
            try await Task.sleep(nanoseconds:100_000_000)
        }
        let key = escape ? "\u{1b}" : "\r"
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:sheet.windowNumber,
            context:nil,characters:key,charactersIgnoringModifiers:key,isARepeat:false,keyCode:escape ? 53 : 36)!
        if !sheet.performKeyEquivalent(with:event) { sheet.sendEvent(event) }
        try await waitUntilReady()
        let expected = request.gates(escape ? initial : name ?? initial,region:request.initialRegion)
        guard m.gateNaming == nil, window.attachedSheet == nil, m.history.count == before,
              m.project.activeGates.suffix(expected.count).elementsEqual(expected) else {
            throw Failure("Naming or Undo grouping failed: \(m.project.activeGates.map(\.id)), sheet \(window.attachedSheet != nil)")
        }
        return request.count(request.initialRegion)
    }
    private func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat, clicks: Int = 1, overlap: Bool = false,
                       modifiers:NSEvent.ModifierFlags = []) {
        let v = window.contentView!
        let pt = NSPoint(x:x,y:v.bounds.height-y)
        let ev = NSEvent.mouseEvent(with:type,location:pt,modifierFlags:overlap ? [.option] : modifiers,timestamp:ProcessInfo.processInfo.systemUptime,
                                   windowNumber:window.windowNumber,context:nil,eventNumber:1, clickCount:clicks,pressure:1)!
        window.sendEvent(ev)
    }
    private func click(_ x: CGFloat, _ y: CGFloat, modifiers:NSEvent.ModifierFlags = []) async throws {
        mouse(.leftMouseDown,x,y,modifiers:modifiers)
        try await Task.sleep(nanoseconds:50_000_000)
        mouse(.leftMouseUp,x,y,modifiers:modifiers)
        try await waitUntilReady()
    }
    private func plotRect() throws -> CGRect {
        let root = window.contentView!
        func surface(_ v: NSView) -> NSView? {
            if v.identifier?.rawValue == "plot.pointer" { return v }
            for view in v.subviews {
                if let match = surface(view) { return match }
            }
            return nil
        }
        guard let view = surface(root) else { throw Failure("No pointer surface") }
        let bounds = view.convert(view.bounds,to:nil)
        print("Plot surface",bounds)
        guard bounds.width > 300, abs(bounds.width-bounds.height) < 0.01,
              workspace.project.isHistogram || (workspace.image != nil && workspace.image?.width == workspace.image?.height) else { throw Failure("Plot aspect ratio") }
        return CGRect(x:bounds.minX,y:root.bounds.height-bounds.maxY,width:bounds.width,height:bounds.height)
    }
    func runUITest() {
        Task { @MainActor in
            do {
                guard let path = ProcessInfo.processInfo.environment["CYTO_TEST_OUTPUT"], !path.isEmpty else {
                    throw Failure("Set CYTO_TEST_OUTPUT to a test directory.")
                }
                let dir = URL(fileURLWithPath:path, isDirectory:true)
                try FileManager.default.createDirectory(at:dir, withIntermediateDirectories:true)
                if ProcessInfo.processInfo.environment["CYTO_GATE_VIEWS"] != nil {
                    try await verifyGateViews(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_FAILURE_SHEET"] != nil {
                    try await verifyFailureSheet(dir)
                } else if let path = ProcessInfo.processInfo.environment["CYTO_APPEND_AXES"] {
                    try await verifyAppendAxes(dir,folder:URL(fileURLWithPath:path))
                } else if ProcessInfo.processInfo.environment["CYTO_SETTINGS"] != nil {
                    try await verifySettings(dir)
                } else if let channels = ProcessInfo.processInfo.environment["CYTO_REAL_AXES"] {
                    try await verifyImportAxes(dir, signals:channels.components(separatedBy:","))
                } else if ProcessInfo.processInfo.environment["CYTO_ANALYSIS_UI"] != nil {
                    try await verifyAnalysisTools(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_GROUPS"] != nil {
                    try await verifyGroupHighlights(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_SAMPLE_SORT"] != nil {
                    try await verifySampleSort(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_TUBE_PRIORITY"] != nil {
                    try await verifyTubePriority(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_CONCURRENCY"] != nil {
                    try await verifyConcurrency()
                } else if let mode = ProcessInfo.processInfo.environment["CYTO_UMAP_SETUP"] {
                    try await verifyUMAPPreparation(dir,mode:mode)
                } else if ProcessInfo.processInfo.environment["CYTO_PROGRESS"] != nil {
                    try await verifyAnalysisProgress(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_SPREAD"] != nil {
                    try await verifySpread(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_READABILITY"] != nil {
                    try await verifyReadability(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_HEATMAP"] != nil {
                    try await verifyHeatmap(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_ACQUISITION"] != nil {
                    try await verifyAcquisition(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_FIGURES"] != nil {
                    try await verifyFigures(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_UI_STYLE"] != nil {
                    try await inspectWorkbench(dir)
                } else if let file = ProcessInfo.processInfo.environment["CYTO_WSP"] {
                    try await verifyWorkspace(dir,file:file)
                } else if let source = ProcessInfo.processInfo.environment["CYTO_BATCH"] {
                    try await verifyBatch(dir,source:source)
                } else if ProcessInfo.processInfo.environment["CYTO_POPULATION"] != nil {
                    try await verifyPopulations(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_EXPLORE"] != nil {
                    try await verifyExplore(dir)
                } else if ProcessInfo.processInfo.environment["CYTO_UMAP"] != nil {
                    try await verifyMaps(dir)
                } else {
                    try await verifyWindow(dir)
                }
                print("Window smoke done")
                workspace.shutdownWorkers()
                exit(0)
            } catch {
                print("Window test failed", error.localizedDescription)
                workspace.shutdownWorkers()
                exit(3)
            }
        }
    }
    private func verifyFailureSheet(_ dir:URL) async throws {
        let m = workspace
        try await waitUntilReady()
        window.setContentSize(NSSize(width:1040,height:645))
        m.language = .chinese
        let project = m.project
        let details = (1...500).map {"\($0).fcs · 面板冲突，未合并\n第 10 列 BV510-A 标记物或单位不一致"}.joined(separator:"\n")
        func findScroll(_ v:NSView) -> NSScrollView? {
            if v.identifier?.rawValue == "operation.details" {return v as? NSScrollView}
            for child in v.subviews {if let found = findScroll(child) {return found}}
            return nil
        }
        for (key,code) in [("\u{1b}",UInt16(53)),("\r",UInt16(36))] {
            m.failure = details
            try await Task.sleep(nanoseconds:650_000_000)
            guard let sheet = window.attachedSheet,let content = sheet.contentView,
                  sheet.frame.height < 465, let scroll = findScroll(content),
                  let view = scroll.documentView as? NSTextView, view.string == details,
                  view.bounds.height > scroll.bounds.height else {throw Failure("Unbounded or truncated error sheet")}
            try capture(code == 53 ? "conflicts" : "conflicts-return",in:dir,sheet:sheet)
            view.scrollRangeToVisible(NSRange(location:(details as NSString).length-1,length:1))
            try await Task.sleep(nanoseconds:200_000_000)
            guard scroll.contentView.bounds.minY > 0 else {throw Failure("Cannot scroll error details")}
            try capture("conflicts-end",in:dir,sheet:sheet)
            guard sheet.makeFirstResponder(view) else {throw Failure("Cannot select details")}
            for type in [NSEvent.EventType.keyDown,.keyUp] {
                let event = NSEvent.keyEvent(with:type,location:.zero,modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:sheet.windowNumber,
                    context:nil,characters:key,charactersIgnoringModifiers:key,isARepeat:false,keyCode:code)!
                NSApp.postEvent(event,atStart:false)
            }
            try await Task.sleep(nanoseconds:650_000_000)
            guard m.failure == nil, window.attachedSheet == nil, m.project == project else {
                throw Failure("Cannot dismiss error with key \(code)")
            }
        }
        print("Bounded 1000-line diagnostic, scrolling, Escape, Return and unchanged project OK")
    }
    private func verifyAppendAxes(_ dir:URL,folder:URL) async throws {
        let m = workspace
        func add(_ files:[String]) async throws {
            m.add(files.map{folder.appendingPathComponent($0)})
            for _ in 0..<300 where m.importing {try await Task.sleep(nanoseconds:100_000_000)}
            try await waitUntilReady()
        }
        m.language = .chinese
        try await add(["first.fcs","second.fcs"])
        guard let initial = m.frame, initial.samples.count == 2 else {throw Failure("First batch")}
        m.configureAxis(m.project.y,scale:"linear",limits:[0,100000])
        try await waitUntilReady()
        m.polygon = [CGPoint(x:0.2,y:0.3)]
        try await add(["wide.fcs"])
        guard m.frame?.needsAxisRefresh == true, !m.polygon.isEmpty else {throw Failure("Draft lost on append")}
        m.clearDraft()
        try await waitUntilReady()
        guard let f = m.frame, f.samples.count == 3, !f.needsAxisRefresh, f.axes[0].tubeRange == true,
              f.axes[0].minimum == initial.axes[0].minimum, f.axes[0].maximum == initial.axes[0].maximum,
              f.axes[1].maximum == 100000, f.count == initial.count else {throw Failure("Append range")}
        try capture("append-first",in:dir)
        m.choose(sample:2)
        try await waitUntilReady()
        guard let wide = m.frame, wide.axes[0].maximum > 3000000, wide.axes[1].maximum == 100000,
              wide.outsideCount(histogram:false) == 0 else {throw Failure("New tube clipped")}
        try capture("append-wide",in:dir)
        m.choose(sample:0)
        try await waitUntilReady()
        guard m.frame?.points == f.points else {throw Failure("Range drift")}
    }
    private func createGroupFromSelection(_ name:String) async throws {
        try await click(140,130)
        guard let panel = NSApp.windows.first(where:{$0 != window && $0.isVisible && $0.firstResponder is NSTextView}),
              let editor = panel.firstResponder as? NSTextView else {
            let visible = NSApp.windows.filter(\.isVisible).map{"\(type(of:$0)) \($0.frame.size) \(String(describing:$0.firstResponder))"}
            throw Failure("Missing group name field: \(visible)")
        }
        for character in name {
            editor.insertText(String(character),replacementRange:editor.selectedRange())
            try await Task.sleep(nanoseconds:55_000_000)
        }
        guard editor.string == name else {throw Failure("Name input: \(editor.string)")}
        let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
            windowNumber:panel.windowNumber,context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36)!
        panel.sendEvent(key)
        try await waitUntilReady()
    }
    private func verifySettings(_ dir:URL) async throws {
        try await waitUntilReady()
        let defaults = UserDefaults.standard, key = InterfaceAppearance.preferenceKey
        let previous = defaults.string(forKey:key), language = workspace.language
        defer {
            defaults.set(previous,forKey:key)
            InterfaceAppearance.launch.apply()
            workspace.switchLanguage(language)
        }
        workspace.switchLanguage(.chinese)
        guard NSApp.sendAction(#selector(showSettings),to:nil,from:nil),
              let settings = NSApp.windows.first(where:{$0.title == "设置"}),
              let menu = NSApp.mainMenu?.items.first?.submenu,
              let item = menu.items.first(where:{$0.keyEquivalent == ","}),
              item.action == #selector(showSettings) else { throw Failure("Settings entry points") }
        try await waitUntilReady()
        let catalog = AlgorithmNote.catalog(workspace)
        guard Set(catalog.map(\.title)).count == catalog.count,
              catalog.allSatisfy({$0.source.absoluteString.hasPrefix(GitHubUpdate.repository.absoluteString+"/blob/main/")}) else {
            throw Failure("Invalid algorithm index")
        }
        var lightPNG:Data?
        for mode in [InterfaceAppearance.light,.dark,.system] {
            defaults.set(mode.rawValue,forKey:key)
            try await waitUntilReady()
            let name:NSAppearance.Name? = mode == .system ? nil : mode == .dark ? .darkAqua : .aqua
            guard InterfaceAppearance.launch == mode, NSApp.appearance?.name == name else {
                throw Failure("Appearance change failed for " + mode.rawValue)
            }
            if mode == .system {continue}
            try capture("settings-zh-" + mode.rawValue,in:dir,sheet:settings)
            try capture("workbench-" + mode.rawValue,in:dir)
            if workspace.frame != nil {
                let png = try workspace.png(.gating)
                if let lightPNG, lightPNG != png { throw Failure("Appearance changed PNG export") }
                lightPNG = png
            }
        }
        if ProcessInfo.processInfo.environment["CYTO_SETTINGS"] == "live" {
            guard let host = settings.contentView as? NSHostingView<AppSettings> else {throw Failure("Settings host")}
            let updater = host.rootView.updates
            updater.checkManually()
            guard updater.notice == .checking else {throw Failure("Manual check did not start")}
            await updater.pending?.value
            try await waitUntilReady()
            try capture("settings-update",in:dir,sheet:settings)
            guard let result = updater.notice, result != .checking, result != .unavailable else {
                throw Failure("GitHub release unavailable")
            }
            print("Settings live update result",result)
            updater.dismiss()
        }
        workspace.switchLanguage(.english)
        settings.setContentSize(NSSize(width:540,height:550))
        try await waitUntilReady()
        guard settings.title == "Settings", AlgorithmNote.catalog(workspace).map(\.source) == catalog.map(\.source) else {
            throw Failure("Settings localization")
        }
        try capture("settings-en",in:dir,sheet:settings)
        for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
            let point = NSPoint(x:270,y:settings.contentView!.bounds.height-100)
            let event = NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                windowNumber:settings.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
            settings.sendEvent(event)
        }
        try await waitUntilReady()
        try capture("settings-mcp",in:dir,sheet:settings)
        settings.close()
    }
    private func verifyGroupHighlights(_ dir:URL) async throws {
        try await waitUntilReady()
        let m = workspace
        window.setContentSize(NSSize(width:1040,height:645))
        m.language = .chinese
        m.navigate(.board)
        m.setGroupColor(0x9047C7,for:"Control")
        m.setGroupColor(0x008874,for:"Model")
        m.setGroupColor(0xD77A29,for:"Treatment")
        m.assignSampleGroup("Control",to:[0])
        m.assignSampleGroup("Model",to:[1])
        try await waitUntilReady()
        try capture("groups",in:dir)
        func findTable(_ view:NSView) -> NSTableView? {
            if let table = view as? NSTableView {return table}
            for v in view.subviews {if let table = findTable(v) {return table}}
            return nil
        }
        guard let table = findTable(window.contentView!), table.numberOfRows == 2,
              let source = table.dataSource else {throw Failure("Missing table")}
        let board = NSPasteboard.withUniqueName()
        defer {board.releaseGlobally()}
        var writers = [NSPasteboardWriting]()
        for row in 0...1 {
            let writer:NSPasteboardWriting?
            if let outline = table as? NSOutlineView, let item = outline.item(atRow:row) {
                writer = outline.dataSource?.outlineView?(outline,pasteboardWriterForItem:item)
            } else {writer = source.tableView?(table,pasteboardWriterForRow:row)}
            guard let writer else {throw Failure("Missing sample drag writer for \(type(of:table))")}
            writers.append(writer)
        }
        guard board.writeObjects(writers), let payloads = board.pasteboardItems, payloads.count == 2 else {
            throw Failure("Missing native drag data")
        }
        let items = try payloads.map { item -> SampleDrag in
            guard let data = item.data(forType:.init("org.cytorhytm.sample")) else {
                throw Failure("Missing sample data: \(item.types)")
            }
            return try JSONDecoder().decode(SampleDrag.self,from:data)
        }.sorted { a,b in
            guard case .sample(let first) = a, case .sample(let second) = b else {return false}
            return first == m.project.fingerprints[1] && first != second
        }
        guard m.moveSamples(items,to:"Treatment"), m.project.groupNames == ["Treatment","Treatment"],
              !m.moveSamples(items+[.sample("missing")],to:"Control"),
              m.moveSamples([items[0]],to:""), m.project.groupNames == ["Treatment",""],
              m.moveSamples([items[1]],to:"Control"),m.moveSamples([items[0]],to:"Model") else {
            throw Failure("Moving rows by fingerprint")
        }
        if ProcessInfo.processInfo.environment["CYTO_GROUPS"] == "drag" {
            func target(_ group:String,in view:NSView) -> NSView? {
                if let zone = view as? SampleDropTarget.Zone, zone.group == group {return zone}
                for child in view.subviews {
                    if let zone = target(group,in:child) {return zone}
                }
                return nil
            }
            func moveRow(_ row:Int,to group:String) async throws {
                guard let zone = target(group,in:window.contentView!) else {throw Failure("Missing target "+group)}
                let cell = table.convert(table.frameOfCell(atColumn:0,row:row),to:nil)
                let dest = zone.convert(zone.bounds.intersection(zone.visibleRect),to:nil)
                guard !dest.isEmpty else {throw Failure("Hidden target "+group)}
                let start = NSPoint(x:cell.midX,y:cell.midY), end = NSPoint(x:dest.midX,y:dest.midY)
                let events:[(NSEvent.EventType,NSPoint)] = [
                    (.leftMouseDown,start),(.leftMouseDragged,NSPoint(x:start.x-12,y:start.y)),
                    (.leftMouseDragged,end),(.leftMouseUp,end)
                ]
                for (type,point) in events {
                    let event = NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],
                        timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                        context:nil,eventNumber:0,clickCount:1,pressure:1)!
                    NSApp.postEvent(event,atStart:false)
                    try await Task.sleep(nanoseconds:40_000_000)
                }
                try await waitUntilReady()
            }
            table.selectRowIndexes([0,1],byExtendingSelection:false)
            try await waitUntilReady()
            try await moveRow(0,to:"Treatment")
            guard m.project.groupNames == ["Treatment","Treatment"], table.selectedRowIndexes.isEmpty else {
                throw Failure("Drag selected samples to empty group")
            }
            try capture("groups-moved",in:dir)
            try await moveRow(1,to:"")
            guard m.project.groupNames.filter({$0.isEmpty}).count == 1 else {throw Failure("Drag one sample to Ungrouped")}
            m.assignSampleGroup("Control",to:[0])
            m.assignSampleGroup("Model",to:[1])
            try await waitUntilReady()
            let initial = m.project
            guard m.moveSamples([.group("Model")],to:"Control"), !m.moveSamples([.group("Control")],to:""),
                  m.project.orderedGroups == ["Model","Control","Treatment"],
                  m.project.groupNames == initial.groupNames, m.project.groupPalette == initial.groupPalette,
                  m.project.fingerprints == initial.fingerprints else {throw Failure("Group move")}
            let url = dir.appendingPathComponent("sorted.cytorhytm")
            try m.project.save(url)
            guard try Project.open(url).orderedGroups == m.project.orderedGroups else {throw Failure("Saved group order")}
            m.tubeSort = SampleTableSort(field:.group)
            m.navigate(.gating)
            try await waitUntilReady()
            guard m.tubeOrder == [1,0] else {throw Failure("Gating group order")}
            m.stepTube(-1)
            try await waitUntilReady()
            guard m.project.selected == 1 else {throw Failure("Sorted keyboard navigation")}
            try capture("gating-groups",in:dir)
            m.tubeSort.order = .reverse
            guard m.tubeOrder == [0,1] else {throw Failure("Reverse group order")}
            m.navigate(.board)
            m.assignSampleGroup("Treatment 10 – 复合处理实验组（第 2 批）",to:[0])
            try await waitUntilReady()
            try capture("long-groups",in:dir)
            return
        }
        try await waitUntilReady()
        m.navigate(.umap)
        let fit = FitOptions(indices:[0,1],features:["Blue-A","Green-A","Red-A"],limit:4000,parent:"All",epochs:50)
        m.fitMap(fit)
        try await waitUntilReady()
        m.filterMap{$0.color = MapFilter.byGroup}
        try await waitUntilReady()
        try await click(115,312)
        guard m.linked?.filter.emphasizedGroups == ["Control"] else {throw Failure("Clicking group highlight")}
        try capture("umap-groups",in:dir)
        m.filterMap{$0.color = "Green-A"}
        try await waitUntilReady()
        m.filterMap{$0.emphasis = .intensity(2)}
        try await waitUntilReady()
        try capture("umap-channel",in:dir)
        m.language = .english
        m.filterMap{$0.color = ""; $0.toggleSample(1)}
        try await waitUntilReady()
        try capture("umap-samples",in:dir)
    }
    private func verifySampleSort(_ dir:URL) async throws {
        func row(_ i:Int,_ label:String,_ group:String,_ count:Int) -> SampleTableRow {
            let sample = Sample(file:label+".fcs",sha:String(i),version:"3.1",acquired:count,pending:i == 2,stats:[])
            return SampleTableRow(id:i,sample:sample,group:group,color:0,independent:i == 0,readWell:true)
        }
        let rows = [row(0,"Tube 10_A2","Group 10",200),row(1,"Tube 2_B01","Group 2",30),
                    row(2,"Tube 1_A10","Group 2",200),row(3,"Tube 3_A1_B3","",101)]
        func ids(_ field:SampleTableSort.Field,_ order:SortOrder = .forward) -> [Int] {
            rows.sorted(using:SampleTableSort(field:field,order:order)).map(\.id)
        }
        guard ids(.name) == [2,1,3,0], ids(.group) == [2,1,0,3], ids(.group,.reverse) == [0,2,1,3],
              ids(.acquired) == [1,3,2,0], ids(.gating) == [1,3,0,2], ids(.imported) == [0,1,2,3],
              ids(.well) == [0,2,1,3], ids(.well,.reverse) == [1,2,0,3] else {throw Failure("Sample order")}

        try await waitUntilReady()
        let m = workspace, defaults = UserDefaults.standard
        let keys = ["workspaceSampleSort","workspaceSampleDescending"]
        let saved = keys.map {defaults.object(forKey:$0)}
        defer {for (key,value) in zip(keys,saved) {defaults.set(value,forKey:key)}}
        defaults.set("name",forKey:keys[0])
        defaults.set(false,forKey:keys[1])
        window.setContentSize(NSSize(width:1040,height:645))
        m.language = .chinese
        m.navigate(.board)
        try await waitUntilReady()
        func findTable(_ view:NSView) -> NSTableView? {
            if let table = view as? NSTableView {return table}
            for v in view.subviews {if let table = findTable(v) {return table}}
            return nil
        }
        func currentTable() throws -> NSTableView {
            guard let table = findTable(window.contentView!), table.numberOfRows >= 2 else {throw Failure("Missing sample table")}
            return table
        }
        var table = try currentTable()
        guard let descriptor = table.tableColumns.first?.sortDescriptorPrototype?.reversedSortDescriptor as? NSSortDescriptor else {throw Failure("No sortable table")}
        let project = m.project
        table.selectRowIndexes([0],byExtendingSelection:false)
        try await waitUntilReady()
        try capture("samples-name",in:dir)
        table.sortDescriptors = [descriptor]
        try await waitUntilReady()
        try capture("samples-reversed",in:dir)
        table = try currentTable()
        guard table.selectedRow == table.numberOfRows - 1, m.project == project, defaults.bool(forKey:keys[1])
        else {throw Failure("Sample selection changed after sorting: \(table.selectedRow)")}
        defaults.set(false,forKey:keys[1])
        for key in ["group","acquired","gating","well","imported"] {
            defaults.set(key,forKey:keys[0])
            try await waitUntilReady()
            guard try currentTable().numberOfSelectedRows == 1 else {throw Failure("Selection lost sorting by \(key)")}
            try capture("samples-"+key,in:dir)
        }
        m.language = .english
        try await waitUntilReady()
        try capture("samples-en",in:dir)
        guard m.project == project else {throw Failure("Sorting modified project")}
        m.language = .chinese
        defaults.set(true,forKey:keys[1])
        try await waitUntilReady()
        table = try currentTable()
        table.selectRowIndexes([0,1],byExtendingSelection:false)
        try await waitUntilReady()
        try await createGroupFromSelection("Sorted")
        let last = table.numberOfRows - 1
        var expected = project
        expected.setGroup("Sorted",for:[last-1,last])
        guard m.project.groupNames == expected.groupNames else {throw Failure("Grouping sorted selection: \(m.project.groupNames), groups \(m.project.orderedGroups), expected \(expected.groupNames)")}
        try capture("samples-grouped",in:dir)
        // Send an actual double click to the first visible row (last imported tube).
        let cell = table.convert(table.frameOfCell(atColumn:0,row:0),to:nil)
        let point = NSPoint(x:cell.midX,y:cell.midY)
        for clicks in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
                let event = NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                                               windowNumber:window.windowNumber,context:nil,eventNumber:0,clickCount:clicks,pressure:1)!
                NSApp.postEvent(event,atStart:false)
            }
        }
        try await waitUntilReady()
        guard m.panel == .gating, m.project.selected == last else {
            throw Failure("Open sorted sample: \(m.panel) \(m.project.selected) vs \(last)")
        }
        print("Sample sorting, selection, project order and gating OK")
    }
    private func verifyTubePriority(_ dir:URL) async throws {
        let m = workspace
        try await waitUntilReady()
        guard m.frame?.samples.count == 2, m.project.selected == 0 else {throw Failure("Expected two tubes")}
        func foreground(pending:Bool = true) async throws {
            for _ in 0..<500 where m.busy != nil { try await Task.sleep(nanoseconds:10_000_000) }
            if let message = m.failure {throw Failure(message)}
            guard m.busy == nil, m.gateNaming == nil, (!pending || m.calculations.contains(.gates)),
                  m.sample?.pending != true else {throw Failure("Foreground waited for other tubes")}
        }
        let hold = DispatchSemaphore(value:0)
        m.calculations.worker.queue.async { _ = hold.wait(timeout:.now()+60) }
        defer {hold.signal()}
        for (name,lo,hi) in [("First",10000.0,75000.0),("Second",20000.0,49000.0)] {
            let vertices = [[lo,5000.0],[hi,5000.0],[hi,85000.0],[lo,85000.0]]
            m.completeGate(Gate(id:"Preview",parent:m.project.focus,kind:"polygon",x:m.project.x,y:m.project.y,
                                vertices:vertices))
            guard let request = m.gateNaming,request.pending else {throw Failure("Immediate naming")}
            m.finishNaming(request,name:name,region:0)
            try await foreground(pending:false)
            guard m.project.independent, m.project.gatesFor(1).last?.id != name else {throw Failure("Unexpected shared gate")}
            m.shareTree()
            try await foreground()
            guard m.project.focus == name, let frame = m.frame, frame.count > 0,
                  frame.samples[0].stats.last?.id == name,frame.samples[0].stats.last?.count == frame.count,
                  frame.samples[1].pending == true,frame.samples[1].stats.map(\.id) == ["All"]
            else {throw Failure("Stale counts or unavailable child")}
            print("Foreground polygon",name,frame.count,"while background held")
        }
        m.choose(sample:1)
        try await foreground()
        guard m.project.selected == 1, m.project.focus == "Second", m.sample?.stats.last?.id == "Second"
        else {throw Failure("Pending tube was not prioritized")}
        m.choose(focus:"First")
        try await foreground()
        var moved = m.project.activeGates.last!
        moved.vertices = moved.vertices?.map { [$0[0]+5000,$0[1]] }
        m.moveGate(moved)
        try await foreground(pending:false)
        guard m.project.independent, m.project.gatesFor(0).last != moved else {throw Failure("Move propagated")}
        m.shareTree()
        try await foreground()
        guard m.frame?.samples[0].pending == true, m.project.activeGates.last == moved else {throw Failure("Edit")}
        m.navigate(.umap)
        try await Task.sleep(nanoseconds:300_000_000)
        try capture("setup-pending",in:dir)
        guard m.frame?.hasPendingSamples == true else {throw Failure("Expected pending gate counts")}
        if ProcessInfo.processInfo.environment["CYTO_PENDING_FIT"] != nil {
            let x = window.contentView!.bounds.width - 62
            mouse(.leftMouseDown,x,86)
            try await Task.sleep(nanoseconds:50_000_000)
            mouse(.leftMouseUp,x,86)
            for _ in 0..<450 {
                try await Task.sleep(nanoseconds:100_000_000)
                if let message = m.failure {throw Failure(message)}
                if m.linked != nil {break}
            }
            guard let fit = m.project.embeddings?.last, m.linked != nil, fit.options.indices == [0,1],
                  fit.options.parent == "First", m.frame?.hasPendingSamples == true else {
                throw Failure("UMAP waited for background or omitted a pending tube")
            }
            print("UMAP completed while background was held",fit.details.count)
        }
        m.navigate(.gating)
        let viewport = m.viewport, current = m.project, points = m.frame?.pointToken
        hold.signal()
        try await waitUntilReady()
        let expected = try m.bridge.queue.sync { try m.bridge.render(current,m.bridge.ticket()) }
        guard m.viewport == viewport, m.project == current, m.frame?.pointToken == points,
              m.frame?.hasPendingSamples == false, m.frame?.samples.map(\.stats) == expected.samples.map(\.stats)
        else {throw Failure("Background merge differs from full evaluation")}
        print("Tube switch, edit and latest counts matched full evaluation without changing viewport")
    }
    private func verifyConcurrency() async throws {
        let m = workspace
        try await waitUntilReady()
        guard let frame = m.frame, frame.samples.count == 2, var gate = m.project.activeGates.first,
              frame.pointToken != nil, m.backend == "Metal" else {throw Failure("Expected two tubes on Metal")}
        let features = ["Blue-A","Red-A","Green-A"]
        let opts = AnalysisOptions(kind:.clusters,indices:[0,1],features:features,parent:gate.id,k:4,
                                   algorithm:"flowsom",side:8,epochs:10,limit:20000)
        let initial = m.project
        // Hold the background queue to guarantee the same interleaving on fast Macs.
        let barrier = DispatchSemaphore(value:0)
        m.trainingBridge.queue.async { _ = barrier.wait(timeout:.now()+8) }
        defer { barrier.signal() }
        m.runExplore(opts,nil)
        guard m.training, m.busy == nil else {throw Failure("Worker blocked foreground")}
        gate.bounds![0] += 8000
        m.moveGate(gate)
        for _ in 0..<400 where m.busy != nil {try await Task.sleep(nanoseconds:10_000_000)}
        guard m.training, m.busy == nil, m.project.activeGates.first == gate,
              m.frame?.pointToken == frame.pointToken, m.frame?.points == frame.points,
              m.frame?.samples[0].stats != frame.samples[0].stats else {throw Failure("Membership vs plane reuse")}
        barrier.signal()
        try await waitUntilReady()
        guard m.project.cluster == nil, m.project.activeGates.first == gate else {throw Failure("Stale parent committed")}
        let fit = FitOptions(indices:[0,1],features:features,limit:8000,parent:"All",epochs:80)
        m.fitMap(fit)
        m.stepTube(1)
        for _ in 0..<400 where m.busy != nil {try await Task.sleep(nanoseconds:10_000_000)}
        guard m.training, m.project.selected == 1, m.frame?.pointToken != frame.pointToken else {
            throw Failure("Tube change during UMAP")
        }
        try await waitUntilReady()
        guard m.panel == .gating, m.project.selected == 1, m.project.embeddings?.last?.current(m.project) == true
        else {throw Failure("Background merge changed view")}
        let retained = m.project
        m.runExplore(opts,nil)
        m.cancelTraining()
        try await waitUntilReady()
        guard m.project == retained, m.training == false else {throw Failure("Cancel changed live project")}
        m.runExplore(opts,nil)
        try await waitUntilReady()
        guard let run = m.project.cluster, run.current(m.project), m.population?.id == run.id,
              m.project.gatesFor(0) != initial.gatesFor(0) else {throw Failure("Restart failed")}
        print("Background gate edit, plane reuse, stale rejection, navigation during UMAP, cancellation and restart OK")
        m.navigate(.gating)
        let stats = AnalysisOptions(kind:.statistics,indices:[0,1],features:[],parent:gate.id,
                                    populations:[gate.id],methods:["count","pctTotal"])
        m.analyze(stats)
        try await waitUntilReady()
        guard let first = m.project.currentTable, first.result != nil else {throw Failure("Initial table")}
        let hold = DispatchSemaphore(value:0)
        m.calculations.worker.queue.async { _ = hold.wait(timeout:.now()+8) }
        defer {hold.signal()}
        m.analyze(stats)
        m.navigate(.board)
        guard m.calculations.active, m.busy == nil, m.panel == .board else {throw Failure("Blocked navigation")}
        m.navigate(.gating)
        gate.bounds![0] += 3000
        m.moveGate(gate)
        m.choose(sample:0)
        m.setAxis(true,"Green-A")
        m.setAxis(true,"Blue-A")
        m.setAxis(false,"Red-A")
        for _ in 0..<400 where m.busy != nil {try await Task.sleep(nanoseconds:10_000_000)}
        guard m.calculations.active, m.busy == nil, m.project.selected == 0,
              m.project.x == "Blue-A", m.project.y == "Red-A", m.project.activeGates.first == gate,
              m.project.currentTable == first else {throw Failure("Edit changed completed report")}
        m.newTable(stats)
        let second = m.project.currentTable?.id
        hold.signal()
        try await waitUntilReady()
        guard m.project.currentTable?.id == second, m.project.currentTable?.result == nil,
              m.project.tables?.first == first, m.project.tables?.count == 2,
              m.project.selected == 0, m.project.x == "Blue-A", m.project.y == "Red-A" else {
            throw Failure("Late report overwrote current table or sample")
        }
        print("Independent reports, gate edit, queued sample and axes, correct table merge OK")
        let pause = DispatchSemaphore(value:0)
        m.bridge.queue.async { _ = pause.wait(timeout:.now()+6) }
        defer { pause.signal() }
        guard let current = m.frame else {throw Failure("Missing frame")}
        m.completeGate(Gate(id:"Preview",parent:m.project.focus,kind:"rangeX",x:current.x,y:current.y,
                            bounds:[current.axes[0].low,current.axes[0].high]))
        guard let request = m.gateNaming else {throw Failure("Missing live editor")}
        let field = try await waitForGateField(request)
        field.insertText("Continue",replacementRange:field.selectedRange())
        try await Task.sleep(nanoseconds:50_000_000)
        m.choose(sample:1)
        m.setAxis(false,"Green-A")
        guard m.gateNaming == nil, request.pending else {throw Failure("Navigation blocked while counting")}
        pause.signal()
        try await waitUntilReady()
        guard m.project.selected == 1, m.project.y == "Green-A",
              m.project.gatesFor(0).last?.id == "Continue", m.project.activeGates.last?.id != "Continue", m.gateNaming == nil else {
            throw Failure("Navigation or pending gate name lost")
        }
        print("Navigation accepted while counting, edited name preserved OK")
    }
    private func verifySpread(_ dir: URL) async throws {
        let m = workspace
        try await waitUntilReady()
        window.setContentSize(NSSize(width:1040,height:645))
        m.language = .chinese
        m.navigate(.umap)
        try await waitUntilReady()
        var fit = FitOptions(indices:[0,1],features:["Blue-A","Red-A","Violet-A","Orange-A","Green-A","Yellow-A"],
                             limit:4000,parent:"All",epochs:50,minDist:0.1,spread:0.1)
        m.fitMap(fit); try await waitUntilReady()
        guard let map = m.linked, map.filter.extent == .automatic else {throw Failure("Missing automatic view")}
        let runs = m.project.embeddings
        try capture("auto",in:dir)
        m.filterMap{$0.extent = .full}; try await waitUntilReady()
        try capture("full",in:dir)
        guard m.linked?.outside == 0, m.linked?.totals == map.totals,
              m.project.embeddings == runs else {throw Failure("Range changed events")}
        fit.spread = 5
        m.fitMap(fit); try await waitUntilReady()
        guard m.project.embeddings?.count == 2, m.linked?.index == 1,
              m.project.embeddings?.last?.keys == runs?.first?.keys else {throw Failure("Spread refit")}
        try capture("spread-5",in:dir)
        print("Automatic view offscreen",map.outside,"of",map.normalized.count)
        m.navigate(.board); try await waitUntilReady()
        try await click(891,85) // Select shown
        try await createGroupFromSelection("Control")
        guard m.project.groupNames == ["Control","Control"], !m.calculations.active else {throw Failure("Batch grouping")}
        let csv = try DataExport(doc:m.project,frame:m.frame!,linked:nil).csv(.board)
        guard String(decoding:csv,as:UTF8.self).components(separatedBy:"Control").count == 3 else {throw Failure("Groups CSV")}
        print("Workspace table selection, assignment and CSV OK")
        m.assignSampleGroup("Model",to:[1]); try await waitUntilReady()
        try capture("workspace-groups",in:dir)
        m.navigate(.umap); try await waitUntilReady()
        m.displayMap(1); try await waitUntilReady()
        m.filterMap{$0.color = MapFilter.byGroup}; try await waitUntilReady()
        try capture("umap-groups",in:dir)
        m.displayMap(0); try await waitUntilReady()
        m.navigate(.clusters); m.editingExploration = true
        try await waitUntilReady()
        try capture("setup-groups",in:dir)
        let som = AnalysisOptions(kind:.clusters,indices:[0,1],features:fit.features,parent:"All",
                                  k:10,algorithm:"flowsom",side:10,epochs:5,limit:12000)
        m.runExplore(som,nil); try await waitUntilReady()
        guard let original = m.population, original.outside == map.outside, original.mapped == 4000
        else {throw Failure("FlowSOM automatic view")}
        try capture("pop-auto",in:dir)
        m.refreshPopulation{$0.extent = .full}; try await waitUntilReady()
        guard m.population?.outside == 0, m.population?.scatter === original.scatter,
              m.population?.preview == original.preview else {throw Failure("Reframe rebuilt full scatter")}
        try capture("pop-full",in:dir)
        m.refreshPopulation{$0.extent = .automatic; $0.bySampleGroup = true}
        try await waitUntilReady()
        try capture("pop-groups",in:dir)
        try await click(46,502)
        try await click(45,560,modifiers:.command)
        guard m.population?.filter.groups == [0,2],
              m.population?.highlighted == original.preview[0]+original.preview[2]
        else {throw Failure("Command row click")}
        try capture("pop-command",in:dir)
        try await click(350,502,modifiers:.command)
        guard m.population?.filter.groups == [2] else {throw Failure("Command heatmap deselect")}
        try await click(150,502)
        guard m.population?.filter.groups == [0] else {throw Failure("Event count single click")}
        let order = Array(0..<10)
        m.refreshPopulation{$0.select(2,order:order,shift:false)}
        m.refreshPopulation{$0.select(5,order:order,shift:false,command:true)}
        m.refreshPopulation{$0.select(7,order:order,shift:false,command:true)}
        try await waitUntilReady()
        guard m.population?.filter.groups == [2,5,7] else {throw Failure("Rapid command clicks")}
        m.refreshPopulation{$0.select(5,order:order,shift:false,command:true)}
        try await waitUntilReady()
        guard m.population?.filter.groups == [2,7] else {throw Failure("Command deselect")}
        m.refreshPopulation{$0.select(0,order:order,shift:false)}
        try await waitUntilReady()
        guard m.population?.filter.groups == [0] else {throw Failure("Single select")}
        m.refreshPopulation{$0.sampleGroup = "Model"}
        try await waitUntilReady()
        guard m.population?.counts == m.project.cluster?.result.rows[1].sizes, m.population?.mapped == 2000
        else {throw Failure("Group scope")}
        try capture("pop-model",in:dir)
        m.pinCurrentMap()
        m.navigate(.layout); try await waitUntilReady()
        let url = dir.appendingPathComponent("groups.cytorhytm")
        try m.project.save(url)
        guard try Project.open(url) == m.project, let figure = m.project.currentLayout.figures.last,
              m.layouts[figure.id]?.count == 2000, figure.map?.filter.color == MapFilter.byGroup
        else {throw Failure("Group layout persistence")}
        m.openFigure(figure); try await waitUntilReady()
        guard m.population?.filter.sampleGroup == "Model", m.population?.filter.bySampleGroup == true,
              m.population?.filter.groups == [0], m.population?.filter.extent == .automatic
        else {throw Failure("Group figure restore")}
        print("Population view, group colors, group scope, multi-selection and saved layout OK")
    }
    private func verifyUMAPPreparation(_ dir: URL, mode:String) async throws {
        let m = workspace
        try await waitUntilReady()
        guard ProcessInfo.processInfo.environment["CYTO_TEST_HOME"] != nil,
              m.umapPreparation == .unchecked else {throw Failure("Expected isolated, lazy UMAP setup")}
        let before = m.project
        window.setContentSize(NSSize(width:1040,height:645))
        m.language = .chinese
        m.navigate(.umap)
        func settle() async throws {
            for _ in 0..<500 {
                try await Task.sleep(nanoseconds:50_000_000)
                if m.umapPreparation != .unchecked && m.umapProcess == nil {return}
            }
            throw Failure("UMAP readiness timeout")
        }
        try await settle()
        if mode == "fresh" {
            guard m.umapPreparation == .required else {throw Failure("Expected setup prompt")}
            try await waitUntilReady()
            try capture("umap-first-use",in:dir)
            m.prepareUMAP()
            try await Task.sleep(nanoseconds:500_000_000)
            m.cancelUMAPPreparation()
            guard m.umapPreparation == .required && m.project == before else {throw Failure("Cancel changed project")}
            m.prepareUMAP()
            let worker = m.umapProcess
            m.prepareUMAP()
            guard m.umapProcess === worker else {throw Failure("Duplicate compilation")}
            var last = -1
            for _ in 0..<3600 {
                try await Task.sleep(nanoseconds:100_000_000)
                if m.umapPreparation != .compiling {break}
                guard m.umapStepsDone >= last else {throw Failure("Progress regressed")}
                if last != m.umapStepsDone {
                    last = m.umapStepsDone
                    print("UMAP steps completed",last)
                    try capture("umap-step-\(last)",in:dir)
                }
            }
            guard m.umapStepsDone == 5, last >= 2 else {throw Failure("Missing compilation progress")}
        }
        guard m.umapPreparation == .ready, m.project == before else {throw Failure("UMAP unavailable")}
        try await waitUntilReady()
        try capture("umap-ready",in:dir)
        m.fitMap(FitOptions(indices:[0,1],features:["Blue-A","Green-A","Red-A"],limit:4200,parent:"All",epochs:30))
        try await waitUntilReady()
        guard m.project.embeddings?.last?.details.usesAdam == true else {throw Failure("Fit after preparation")}
        m.checkUMAP()
        try await settle()
        guard m.umapPreparation == .ready else {throw Failure("Cache did not survive fit")}
        print("UMAP setup, persistence and fit OK",mode)
    }
    private func verifyAnalysisProgress(_ dir: URL) async throws {
        let m = workspace
        try await waitUntilReady()
        guard let f = m.frame, f.samples.count == 2 else { throw Failure("Use make_workbench.py") }
        let names = ["Blue-A","Orange-A","Red-A","Green-A"]
        let som = AnalysisOptions(kind:.clusters,indices:[0,1],features:names,parent:"All",k:4,
                                  algorithm:"flowsom",side:8,epochs:10,limit:24000,stability:true)
        let fit = FitOptions(indices:[0,1],features:names,limit:18000,parent:"All",epochs:200)
        func during(_ stage: String, minimum: Double = 0) async throws {
            let attempts = stage == "umapFit" ? 9000 : 3000
            for _ in 0..<attempts {
                guard m.training else { throw Failure(m.failure ?? "Missed \(stage)") }
                if let update = m.analysisActivity?.update, update.stage == stage {
                    if stage == "umapInit" || stage == "umapFit" {
                        guard update.fraction == nil else {throw Failure("Spurious UMAP progress")}
                        return
                    }
                    if let value = update.fraction, value > minimum, value < 1 { return }
                }
                try await Task.sleep(nanoseconds:20_000_000)
            }
            throw Failure("No progress: \(stage)")
        }
        func cancelled(_ doc: Project) throws {
            guard m.busy == nil, m.analysisActivity == nil, m.failure == nil, m.project == doc,
                  m.note == m.tr("Cancelled. Previous results retained.","已取消，保留上一次结果")
            else { throw Failure("Cancel state or document changed") }
        }
        let appMenu = NSApp.mainMenu?.items.first?.submenu?.items ?? []
        guard appMenu.contains(where: { $0.action == #selector(checkForUpdates) }),
              appMenu.contains(where: { $0.action == #selector(toggleAutomaticChecks(_:)) }),
              appMenu.contains(where: { $0.action == #selector(openGitHubReleases) }),
              Self.releasesURL.absoluteString == "https://github.com/chenzhh16-cyber/CytoRhytm/releases/latest"
        else { throw Failure("GitHub Releases menu") }
        window.setContentSize(NSSize(width:1040,height:645))
        m.language = .chinese
        m.navigate(.clusters)
        try await waitUntilReady()
        // Select both operations explicitly. The Clusters tab now opens
        // cluster-only settings, and the Run button moves with the window.
        var jointSOM = som
        jointSOM.limit = 40000
        jointSOM.stability = false
        let jointMap = FitOptions(indices:[0,1],features:names,limit:100000,parent:"All",epochs:200)
        m.runExplore(jointSOM,jointMap)
        try await during("som",minimum:0.3)
        try capture("progress-som",in:dir)
        try await during("umapFit")
        try capture("progress-umap",in:dir)
        try await waitUntilReady()
        let events = f.samples.reduce(0) { $0 + ($1.stats.first?.count ?? 0) }
        guard m.analysisActivity == nil, m.population?.mapped == min(events,100000),
              m.project.embeddings?.last?.details.usesAdam == true,
              m.project.cluster?.result.training == min(events,40000) else { throw Failure("Combined run") }
        print("Events, training, UMAP",events,m.project.cluster!.result.training!,m.population!.mapped)
        let before = m.project
        m.language = .english
        m.runExplore(som,nil)
        try await during("som")
        guard m.analysisActivity?.update.runs == 3 else { throw Failure("Missing stability pass") }
        let bounds = window.contentView!.bounds
        mouse(.leftMouseDown,bounds.width-40,bounds.height-15)
        mouse(.leftMouseUp,bounds.width-40,bounds.height-15)
        try await Task.sleep(nanoseconds:100_000_000)
        try cancelled(before)
        m.fitMap(fit)
        try await during("umapFit")
        try capture("progress-umap-en",in:dir)
        try await press("\u{1b}",53)
        try cancelled(before)
        var kmeans = som
        kmeans.algorithm = "kmeans"; kmeans.stability = false; kmeans.epochs = 200
        kmeans.limit = 0; kmeans.k = 16
        m.runExplore(kmeans,nil)
        try await during("kmeans")
        try capture("progress-kmeans",in:dir)
        try await waitUntilReady()
        guard m.project.cluster?.options == kmeans, m.analysisActivity == nil else { throw Failure("Restart") }
        let saved = m.project
        kmeans.epochs = 2
        var invalid = fit
        invalid.epochs = 1
        m.runExplore(kmeans,invalid)
        for _ in 0..<600 where m.training { try await Task.sleep(nanoseconds:20_000_000) }
        guard m.failure != nil, m.analysisActivity == nil, m.busy == nil, m.project == saved
        else { throw Failure("Failed second stage committed partial results") }
        print("Progress, combined run, cancel, restart, failure rollback and GitHub Releases menu OK")
    }
    private func verifyReadability(_ dir: URL) async throws {
        let m = workspace
        try await waitUntilReady()
        window.setContentSize(NSSize(width:1280,height:800))
        m.switchLanguage(.chinese)
        guard let frame = m.frame, frame.samples.count == 2, m.project.hasPopulation("Region A")
        else { throw Failure("Use the two-tube workbench demo") }
        var doc = m.project
        doc.focus = "Low scatter"
        doc.gates.append(Gate(id:doc.focus,parent:"Region A",kind:"rectangle",x:"FSC-A",y:"SSC-A",
                              bounds:[12000,31000,15000,32000],xScale:"linear",yScale:"linear"))
        m.load(doc); try await waitUntilReady()
        guard let initial = m.frame, initial.count > 100 else {throw Failure("Low scatter fixture")}
        try capture("initial",in:dir)
        try await click(430,746)
        guard m.project.fitGate == true, let fitted = m.frame, fitted.count == initial.count,
              zip(fitted.axes,initial.axes).allSatisfy({$0.high-$0.low < ($1.high-$1.low)/3}),
              initial.samples.map(\.stats) == fitted.samples.map(\.stats), doc.gates == m.project.gates
        else { throw Failure("Fit gate control, viewport or counts") }
        try capture("fit",in:dir)
        try m.png(.gating).write(to:dir.appendingPathComponent("fit-export.png"))
        let plot = try plotRect()
        // AppKit's tracking areas follow the physical pointer. Move only our
        // test window and leave the user's cursor and other apps untouched.
        let savedFrame = window.frame, pointer = NSEvent.mouseLocation
        var target = savedFrame
        target.size.width += 1
        target.origin = NSPoint(x:pointer.x-Theme.rail-38,y:pointer.y-window.contentView!.bounds.height+plot.midY-42)
        window.setFrame(target,display:true)
        mouse(.mouseMoved,Theme.rail+38,plot.midY-42)
        try await Task.sleep(nanoseconds:100_000_000)
        print("Tool hover location",window.mouseLocationOutsideOfEventStream,"target",Theme.rail+38,window.contentView!.bounds.height-plot.midY+42)
        try capture("tool-hint",in:dir)
        window.setFrame(savedFrame,display:true)
        mouse(.mouseMoved,plot.midX,plot.midY)
        let figure = Figure(m.project,0)
        m.setFullRange(true); try await waitUntilReady()
        guard m.project.fitGate == nil, m.frame?.pointCount == fitted.count,
              figure.source(m.project)?.fitGate == true else {throw Failure("Full range or pinned fit")}
        m.configureAxis(doc.x,scale:"linear",limits:[15000,20000]); try await waitUntilReady()
        let manual = m.project
        m.setGateFit(true); try await waitUntilReady()
        m.showHistogram(); try await waitUntilReady()
        guard m.frame?.histogram == fitted.histogram else {throw Failure("Histogram fit")}
        m.setDensity(doc.density); try await waitUntilReady()
        m.setGateFit(false); try await waitUntilReady()
        guard m.project == manual, m.frame?.axes[0].minimum == 15000 else {throw Failure("Restore manual limits")}
        m.setFullRange(false); try await waitUntilReady()
        guard m.frame?.points == initial.points else {throw Failure("Restore initial view")}

        let options = AnalysisOptions(kind:.statistics,indices:[0,1],features:["Blue-A","Red-A"],parent:"All",
                                      populations:["All"],methods:["count","median"])
        m.analyze(options); try await waitUntilReady()
        m.navigate(.statistics); try await waitUntilReady()
        try capture("names",in:dir)
        try await click(971,174)
        try capture("full-names",in:dir)
        try await click(1110,174)
        guard let search = window.firstResponder as? NSTextView else { throw Failure("Table search") }
        search.insertText("Tube A",replacementRange:NSRange(location:0,length:0))
        try await waitUntilReady()
        try capture("filtered",in:dir)
        try await click(1204,86)
        try await captureSheet("excel",in:dir)
        let csv = try DataExport(doc:m.project,frame:frame,linked:nil).csv(.statistics)
        let text = String(decoding:csv,as:UTF8.self)
        guard frame.samples.allSatisfy({text.contains($0.file)}),
              frame.channels.filter({options.features.contains($0.name)}).allSatisfy({text.contains($0.marker)})
        else {throw Failure("Row filtering or shortening names affected CSV")}
        try csv.write(to:dir.appendingPathComponent("table.csv"))
        m.writeExcel(m.project.tables!,separate:false,url:dir.appendingPathComponent("table.xlsx"))
        try await waitUntilReady()
        let tables = m.project.tables
        m.navigate(.gating); m.setGateFit(true); try await waitUntilReady()
        guard m.project.tables == tables else {throw Failure("Viewport changed table results")}
        m.pin(0)
        let url = dir.appendingPathComponent("Fit.cytorhytm")
        try m.project.save(url)
        guard try Project.open(url) == m.project else {throw Failure("Fit or pinned figure persistence")}

        m.navigate(.umap); try await waitUntilReady()
        m.fitMap(FitOptions(indices:[0,1],features:["Blue-A","Red-A","Green-A"],limit:4000,parent:"All",
                            epochs:75,transform:"asinh"))
        try await waitUntilReady()
        guard let map = m.linked, map.rows.colorScale == nil else {throw Failure("Sample legend")}
        m.filterMap { $0.color = "Blue-A" }; try await waitUntilReady()
        guard let scale = m.linked?.rows.colorScale, scale.scale == "logicle", scale.channel == "Blue-A",
              scale.values.count == 5, scale.values.first! < 0, scale.values.last! > 0 else {throw Failure("Signal ticks")}
        try capture("channel",in:dir)
        try m.png(.umap).write(to:dir.appendingPathComponent("both.png"))
        try m.png(.umap,mapOnly:true).write(to:dir.appendingPathComponent("map.png"))
        m.filterMap { $0.tube = 1; $0.zoomed = true }; try await waitUntilReady()
        guard m.linked?.rows.colorScale == scale else {throw Failure("Shared scale across tubes")}
        m.filterMap { $0.color = "FSC-A"; $0.zoomed = false }; try await waitUntilReady()
        guard let linear = m.linked?.rows.colorScale, linear.scale == "linear", linear.channel == "FSC-A",
              m.linked?.normalized == map.normalized else {throw Failure("Scatter ticks or coordinates")}
        window.setContentSize(NSSize(width:1040,height:645))
        m.switchLanguage(.english); try await waitUntilReady()
        try capture("channel-compact",in:dir)
        m.pinCurrentMap()
        m.navigate(.layout); try await waitUntilReady()
        let figures = m.project.currentLayout.figures
        guard let last = figures.last, m.layouts[last.id]?.mapCounts?.colorScale == linear,
              let first = figures.first, m.layouts[first.id]?.axes[0].low == fitted.axes[0].low
        else {throw Failure("Layout range or scale")}
        try m.png(.layout).write(to:dir.appendingPathComponent("layout.png"))
        m.navigate(.gating); m.pickTool(.quadrant); try await waitUntilReady()
        try capture("fit-compact",in:dir)
        print("Gate fit, manual ranges, statistics, channel scales and layout verified")
    }

    // Use examples/make_workbench.py --with-time and an isolated project folder.
    private func verifyAnalysisTools(_ dir:URL) async throws {
        let m = workspace
        try await waitUntilReady()
        guard let frame = m.frame, frame.samples.count >= 2, !frame.hasPendingSamples else {throw Failure("Demo unavailable")}
        let indices = Array(frame.samples.indices)
        let boundary = indices.count / 2
        func waitForComparison() async throws {
            for _ in 0..<300 {
                if let report = m.displayedComparison {
                    guard report.summaries.map(\.n) == [boundary,indices.count-boundary],
                          report.tests.first?.method == "welchT" else { throw Failure("Comparison values") }
                    try await waitUntilReady()
                    return
                }
                try await Task.sleep(nanoseconds:100_000_000)
            }
            throw Failure("Comparison did not finish")
        }
        let original = m.project
        m.switchLanguage(.chinese)
        window.setContentSize(NSSize(width:1370,height:820))
        for panel in Panel.allCases.filter(\.isAnalysis) {
            m.navigate(panel)
            try await waitUntilReady()
            guard m.panel == panel, m.lastAnalysis == panel else { throw Failure("Analysis routing") }
            try capture("zh-"+panel.rawValue,in:dir)
        }
        struct QCInput: Encodable { let mode = "acquisition", channel = "Blue-A", bins = 10 }
        struct QCReply: Decodable {
            struct Tube: Decodable {let total:Int}
            let tubes:[Tube]
        }
        m.navigate(.quality)
        var counts = [Int]()
        m.runTool("quality",QCInput()) { (r:QCReply) in counts = r.tubes.map(\.total) }
        m.navigate(.gating)
        try await waitUntilReady()
        guard counts == frame.samples.compactMap(\.acquired), m.lastAnalysis == .quality, original == m.project else {
            throw Failure("Analysis result lost on navigation")
        }
        m.navigate(m.lastAnalysis)
        try await waitUntilReady()
        var stale = false
        m.runTool("quality",QCInput()) { (_:QCReply) in stale = true }
        m.assignSampleGroup("Control",to:Set(indices.prefix(boundary)))
        try await waitUntilReady()
        guard !stale else { throw Failure("Stale result accepted") }
        m.assignSampleGroup("Treatment",to:Set(indices.dropFirst(boundary)))
        m.setBiologicalIDs(Dictionary(uniqueKeysWithValues:indices.map { (m.project.fingerprints[$0],"S\($0+1)") }))
        m.navigate(.statistics)
        m.analyze(AnalysisOptions(kind:.statistics,indices:indices,features:["Blue-A"],parent:"Region A",
                                  populations:["Region A"],methods:["pctParent","median"]))
        try await waitUntilReady()
        guard m.project.currentTable?.result != nil else {throw Failure("Missing table")}
        m.comparingGroups = true
        try await waitForComparison()
        try capture("zh-comparison",in:dir)
        m.displayedComparison = nil
        window.setContentSize(NSSize(width:1040,height:645))
        m.switchLanguage(.english)
        for panel in Panel.allCases.filter({$0.isAnalysis || $0 == .statistics}) {
            m.navigate(panel)
            try await waitUntilReady()
            if panel == .statistics {try await waitForComparison()}
            try capture("compact-"+panel.rawValue,in:dir)
        }
        let context = m.toolContext
        var next = m.project
        next.gates = []
        next.focus = "All"
        m.load(next)
        try await waitUntilReady()
        guard context != m.toolContext else {throw Failure("Tool state survived gate change")}
        print("Analysis routing, tool worker, stale result rejection and group comparison OK")
    }

    private func verifyImportAxes(_ dir: URL, signals: [String]) async throws {
        let m = workspace
        try await Task.sleep(nanoseconds:700_000_000)
        m.switchLanguage(.chinese)
        if let source = ProcessInfo.processInfo.environment["CYTO_BATCH"] {
            let folder = URL(fileURLWithPath:source,isDirectory:true)
            let files = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
                .filter{$0.pathExtension.lowercased() == "fcs"}.sorted{$0.path < $1.path}
            guard !files.isEmpty else { throw Failure("Test FCS missing") }
            let start = DispatchTime.now().uptimeNanoseconds
            m.add(files)
            for _ in 0..<1800 where m.importing { try await Task.sleep(nanoseconds:100_000_000) }
            try await waitUntilReady()
            guard m.frame?.samples.count == files.count else { throw Failure("Incomplete panel") }
            print("Tubes",files.count,"first ms",m.firstTubeMS,"batch ms",Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
        }
        try await waitUntilReady()
        window.setContentSize(NSSize(width:1370,height:820))
        try await waitUntilReady()
        let original = m.project
        guard let frame = m.frame, signals.count == 2,
              signals.allSatisfy({ original.scales[$0] != nil }) else { throw Failure("Missing axes") }
        print("Initial axes",original.x,original.y,"outside",frame.outsideCount(histogram:false))
        if let path = ProcessInfo.processInfo.environment["CYTO_TEST_GATE_CHAIN"] {
            try await verifyGateChain(URL(fileURLWithPath:path))
            return
        }
        if ProcessInfo.processInfo.environment["CYTO_GATE_BATCH"] != nil {
            try await verifySharedPolygon(dir)
            return
        }
        try capture("scatter",in:dir)
        var linear = original
        linear.scales[linear.x] = "linear"
        linear.scales[linear.y] = "linear"
        m.load(linear)
        try await waitUntilReady()
        guard m.frame?.count == frame.count else { throw Failure("Changed total on linear axes") }
        try capture("linear",in:dir)
        var signal = original
        signal.x = signals[0]
        signal.y = signals[1]
        m.load(signal)
        try await waitUntilReady()
        guard m.frame?.count == frame.count else { throw Failure("Changed total on signal axes") }
        print("Signal axes",signal.x,signal.y,"outside",m.frame!.outsideCount(histogram:false))
        try capture("signals",in:dir)
        if let expected = ProcessInfo.processInfo.environment["CYTO_EXPECT_MATRIX"],
           let sample = m.sample, let view = m.frame {
            let applied = expected == "embedded"
            guard sample.matrixSource == expected, signals.allSatisfy({ name in
                view.channels.first{$0.name == name}?.displayName == (applied ? "Comp-" + name : name)
            }) else {throw Failure("Unexpected compensation or axis labels")}
            if applied {
                m.setTubeMode("raw",for:sample)
                try await waitUntilReady()
                guard m.sample?.matrixSource == "none", m.frame?.points != view.points,
                      m.frame?.channels.allSatisfy({$0.name == $0.displayName}) == true
                else {throw Failure("Raw signal switch")}
                try capture("raw",in:dir)
                m.undo()
                try await waitUntilReady()
                guard m.sample?.matrixSource == expected, m.frame?.points == view.points
                else {throw Failure("Restoring automatic compensation")}
            }
            m.navigate(.compensation)
            try await waitUntilReady()
            try await Task.sleep(nanoseconds:700_000_000)
            try capture("compensation",in:dir)
            if ProcessInfo.processInfo.environment["CYTO_MATRIX_DRAG"] != nil {
                try await verifyMatrixDrags(dir,signals:signals)
            }
        }
    }

    private func verifyMatrixDrags(_ dir:URL,signals:[String]) async throws {
        let m = workspace
        let root = window.contentView!
        func surface(_ view:NSView,_ id:String) -> NSView? {
            if view.identifier?.rawValue == id {return view}
            return view.subviews.lazy.compactMap { surface($0,id) }.first
        }
        guard let view = surface(root,"matrix.pointer") else {throw Failure("No matrix preview")}
        let bounds = view.convert(view.bounds,to:nil)
        let cx = bounds.midX, cy = root.bounds.height-bounds.midY
        func check(_ vertical:Double,_ horizontal:Double) throws {
            guard let d = m.matrixDraft, let x = d.detectors.firstIndex(of:signals[0]),
                  let y = d.detectors.firstIndex(of:signals[1]),
                  abs(d.matrix[x][y]-vertical) < 1e-9, abs(d.matrix[y][x]-horizontal) < 1e-9
            else {throw Failure("Unexpected drag totals, expected \(vertical), \(horizontal)")}
        }
        func drag(_ dx:CGFloat,_ dy:CGFloat,_ shot:String? = nil) async throws {
            mouse(.leftMouseDown,cx,cy)
            mouse(.leftMouseDragged,cx+dx,cy+dy)
            if let shot {
                try await waitUntilReady()
                try capture(shot,in:dir)
            }
            mouse(.leftMouseUp,cx+dx,cy+dy)
            try await waitUntilReady()
        }
        try await drag(1,70,"dragging")
        try check(0.007,0)
        try capture("released",in:dir)
        try await drag(0,40)
        try check(0.011,0)
        try await drag(0,-25,"reverse")
        try check(0.0085,0)
        try await drag(-60,1)
        try check(0.0085,0.006)
        try await drag(15,0)
        try check(0.0085,0.0045)
        try capture("accumulated",in:dir)
        // New origin. Release Shift before the mouse, with no further movement.
        mouse(.leftMouseDown,cx+30,cy-80)
        mouse(.leftMouseDragged,cx+30,cy-30,modifiers:[.shift])
        try await waitUntilReady()
        mouse(.leftMouseUp,cx+30,cy-30)
        try await waitUntilReady()
        try check(0.009,0.0045)
        if m.frame?.channels.filter({$0.role == "signal"}).prefix(2).map(\.name) == signals {
            guard let cell = surface(root,"matrix.cell.0.1") else {throw Failure("Missing matrix cell")}
            let rect = cell.convert(cell.bounds,to:nil)
            let x = rect.midX, y = root.bounds.height-rect.midY-15
            guard root.hitTest(NSPoint(x:x,y:root.bounds.height-y)) === cell else {throw Failure("Cell hit test")}
            for n in 1...2 {
                mouse(.leftMouseDown,x,y)
                try await Task.sleep(nanoseconds:40_000_000)
                for offset in stride(from:5,through:20,by:5) {
                    mouse(.leftMouseDragged,x,y+CGFloat(offset))
                    try await Task.sleep(nanoseconds:35_000_000)
                }
                try await waitUntilReady()
                if n == 1 {try capture("small-dragging",in:dir)}
                mouse(.leftMouseUp,x,y+20)
                try await waitUntilReady()
                try check(0.009+Double(n)*0.002,0.0045)
            }
            try capture("small-released",in:dir)
        }
        guard m.project.residual == nil else {throw Failure("Drag committed before Apply")}
        print("Repeated matrix drags, reversal and independent axes OK")
    }

    private func verifyGateChain(_ url: URL) async throws {
        let m = workspace
        let gates = try JSONDecoder().decode([Gate].self,from:Data(contentsOf:url))
        guard gates.count > 1, let initial = m.frame else { throw Failure("Expected nested gates") }
        func finish(_ action: String, _ start: UInt64) async throws {
            for _ in 0..<3000 where m.busy != nil { try await Task.sleep(nanoseconds:5_000_000) }
            if let message = m.failure { throw Failure(message) }
            guard m.busy == nil, m.gateNaming == nil, !m.calculations.active, let frame = m.frame,
                  frame.samples.dropFirst().map(\.stats) == initial.samples.dropFirst().map(\.stats)
            else { throw Failure("Unexpected background work or another tube changed") }
            print(action, (DispatchTime.now().uptimeNanoseconds-start)/1_000_000, frame.count)
        }
        for gate in gates {
            guard m.project.focus == gate.parent else { throw Failure("Wrong parent") }
            if gate.x != m.project.x || gate.y != m.project.y {
                var doc = m.project
                doc.x = gate.x; doc.y = gate.y
                let start = DispatchTime.now().uptimeNanoseconds
                m.load(doc)
                try await finish("Switch", start)
            }
            var draft = gate
            draft.id = "Preview"
            let start = DispatchTime.now().uptimeNanoseconds
            m.completeGate(draft)
            guard let request = m.gateNaming else { throw Failure("Gate naming missing") }
            m.finishNaming(request,name:gate.id,region:0)
            try await finish("Child", start)
            guard m.project.focus == gate.id else { throw Failure("Gate focus") }
        }
        let expected = try m.bridge.queue.sync { try m.bridge.summaries(m.project,m.bridge.ticket()) }
        guard expected.map(\.stats) == m.frame?.samples.map(\.stats) else { throw Failure("Nested counts") }
    }

    private func verifySharedPolygon(_ dir: URL) async throws {
        let m = workspace
        guard let first = m.frame, first.samples.count > 1 else { throw Failure("Expected a batch") }
        let start = DispatchTime.now().uptimeNanoseconds
        func ms() -> Int {Int((DispatchTime.now().uptimeNanoseconds-start)/1_000_000)}
        func foreground() async throws {
            for _ in 0..<3000 where m.busy != nil {try await Task.sleep(nanoseconds:10_000_000)}
            if let message = m.failure {throw Failure(message)}
            guard m.busy == nil, m.sample?.pending != true else {throw Failure("Foreground timeout")}
        }
        let points = [[0.09,0.04],[0.35,0.04],[0.65,0.43],[0.55,0.78],[0.18,0.5]]
        let vertices = points.map { [first.axes[0].value($0[0]),first.axes[1].value($0[1])] }
        m.completeGate(Gate(id:"Preview",parent:"All",kind:"polygon",x:m.project.x,y:m.project.y,vertices:vertices))
        guard let request = m.gateNaming else {throw Failure("No naming field")}
        try await foreground()
        print("First tube ms",ms(),"count",m.frame?.count ?? -1)
        m.finishNaming(request,name:"Cells",region:0)
        try await foreground()
        guard m.project.focus == "Cells", m.gateNaming == nil else {throw Failure("Rename failed")}
        let confirmed = ms()
        print("Confirmed ms",confirmed,"pending",m.frame!.samples.filter{$0.pending == true}.count)
        fflush(stdout)
        guard !m.calculations.active, m.project.independent, m.project.gates.isEmpty,
              m.frame!.samples.dropFirst().allSatisfy({$0.pending != true && $0.stats.count == 1})
        else {throw Failure("Gate propagated without an explicit apply")}
        try await Task.sleep(nanoseconds:250_000_000)
        try capture("local-gate",in:dir)
        let applied = ms()
        m.shareTree()
        try await foreground()
        let switching = ms()
        m.choose(sample:1)
        try await foreground()
        guard m.project.selected == 1, m.sample?.stats.last?.id == "Cells" else {throw Failure("Switch failed")}
        print("Tube switch ms",ms()-switching)
        fflush(stdout)
        for _ in 0..<18000 where m.calculations.active {
            if let message = m.failure {throw Failure(message)}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        print("Apply to all ms",ms()-applied)
        try await waitUntilReady()
        guard let finished = m.frame, !finished.hasPendingSamples,
              finished.samples.allSatisfy({ $0.stats.last?.id == "Cells" }) else {throw Failure("Unfinished counts")}
        print("Batch complete ms",ms(),"counts",finished.samples.map{$0.stats.last!.count})
        try capture("gated",in:dir)
        let expected = try m.bridge.queue.sync { try m.bridge.summaries(m.project,m.bridge.ticket()) }
        guard expected.map(\.stats) == finished.samples.map(\.stats) else {throw Failure("Wrong counts")}
        m.choose(focus:"All")
        try await foreground()
        var shifted = m.project.activeGates[0]
        shifted.vertices = vertices.map { [$0[0]+(first.axes[0].high-first.axes[0].low)*0.08,$0[1]] }
        m.moveGate(shifted)
        try await foreground()
        guard m.project.independent, !m.calculations.active, m.project.gatesFor(1)[0] == shifted,
              m.project.gatesFor(0)[0] != shifted, m.frame!.samples[0].stats == expected[0].stats,
              m.frame!.samples[1].stats != expected[1].stats else {throw Failure("Move leaked across tubes")}
        try await Task.sleep(nanoseconds:250_000_000)
        try capture("local-adjustment",in:dir)
        print("Local adjustment after sharing OK")
    }

    private func inspectWorkbench(_ dir: URL) async throws {
        let m = workspace
        try await Task.sleep(nanoseconds:700_000_000)
        try await waitUntilReady()
        window.setContentSize(NSSize(width:1400,height:900))
        try await waitUntilReady()
        if m.frame == nil {
            guard !CommandLine.arguments.contains("--project") else {throw Failure("Could not open demo")}
            try capture("start",in:dir)
            return
        }
        m.switchLanguage(.chinese)
        m.savedURL = dir.appendingPathComponent("PBMC Panel.cytorhytm")
        let source = m.project
        let area = try plotRect()
        try await click(Theme.rail+38,area.midY - 42)
        guard m.tool == .polygon else { throw Failure("Vertical toolbar") }
        try capture("gating-cn",in:dir)
        try await click(252,Theme.header / 2)
        let expanded = try plotRect()
        guard expanded.midX < area.midX-75 else {throw Failure("Sidebar collapse")}
        try capture("focus",in:dir)
        try await click(252,Theme.header / 2)
        guard abs(try plotRect().midX - area.midX)<1 else {throw Failure("Sidebar restore")}
        if !m.project.activeGates.isEmpty {
            try await click(1361,90)
            try capture("no-path",in:dir)
            try await click(1361,90)
        }
        try await click(216,84)
        guard let field = window.firstResponder as? NSTextView else {throw Failure("Search focus")}
        field.insertText("Tube",replacementRange:NSRange(location:0,length:0))
        try await waitUntilReady()
        try capture("search",in:dir)
        try await click(216,84)
        guard source == m.project else { throw Failure("View controls mutated data") }
        for p in Panel.allCases {
            m.navigate(p)
            try await waitUntilReady()
            guard m.panel == p else {throw Failure("Navigation")}
            try capture("zh-"+p.rawValue,in:dir)
        }
        m.switchLanguage(.english)
        m.savedURL = dir.appendingPathComponent("Multiple long project names and many tubes 2026 A.cytorhytm")
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        guard let menu = NSApp.mainMenu?.items.compactMap({ $0.submenu }).first(where: {
            $0.items.contains { $0.action == #selector(switchPanel(_:)) }
        }) else { throw Failure("Missing View menu") }
        guard Set(Panel.allCases.map(\.shortcut)).count == Panel.allCases.count,
              Panel.allCases.prefix(8).map(\.shortcut) == (1...8).map(String.init) else {throw Failure("Panel shortcut collision")}
        for panel in Panel.allCases {
            guard let item = menu.items.first(where:{$0.keyEquivalent == panel.shortcut && $0.keyEquivalentModifierMask == [.command,.option]})
                else { throw Failure("Missing panel shortcut") }
            guard let action = item.action, NSApp.sendAction(action,to:item.target,from:item) else {throw Failure("Panel menu action")}
            try await waitUntilReady()
            guard m.panel == panel else {throw Failure("Shortcut navigation")}
            try capture("compact-"+panel.rawValue,in:dir)
        }
        print("Toolbar, sample search, sidebar, shortcut navigation and both languages OK")
    }

    private func verifyWorkspace(_ dir: URL, file: String) async throws {
        let m = workspace
        let source = URL(fileURLWithPath:file)
        let folder = source.deletingLastPathComponent().appendingPathComponent("flowkit-example")
        let before = try Data(contentsOf:source)
        window.setContentSize(NSSize(width:1280,height:800))
        m.switchLanguage(.chinese)
        var result: WSPImport?
        m.job("WSP") {token in
            var updates = [WSPProgress]()
            let imported = try m.bridge.readWorkspace(source,folder:folder,token:token) { updates.append($0) }
            guard updates.first?.stage == .read, updates.first?.total == 3,
                  updates.contains(where: { $0.stage == .prepare && $0.total == 2 }),
                  updates.last?.stage == .gates, updates.last?.current == 2,
                  updates.last?.total == 2 else { throw Failure("WSP progress") }
            return imported
        } apply: { result = $0 }
        try await waitUntilReady()
        guard let result, let doc = result.document, result.checked == 28, result.missing.count == 1,
              result.warnings.isEmpty, doc.paths.count == 2, doc.wspMatrices?.count == 2,
              doc.wspGroups?["DEN"]?.count == 2, doc.wspTime?.count == 2,
              doc.gates[1].wspGrid?.resolution == 256, result.differences.count == 1,
              result.differences[0].contains("CD4+ · WSP 81990 / CytoRhytm 81992") else {throw Failure("WSP fixture")}
        m.adoptWorkspace(doc,source:source,review:result.differences)
        try await waitUntilReady()
        guard m.savedURL == nil, m.dirty, m.frame?.samples[0].stats.count == 15 else {throw Failure("WSP import")}
        m.choose(focus:"CD3+"); try await waitUntilReady()
        guard m.project.lineage.count > 6, m.project.scales[m.project.x]?.hasPrefix("wsp:") == true else {throw Failure("WSP plane")}
        try await Task.sleep(nanoseconds:1_000_000_000)
        try capture("wsp",in:dir)
        let file = dir.appendingPathComponent("Converted.cytorhytm")
        try m.project.save(file)
        let reopened = try Project.open(file)
        guard reopened == m.project, try Data(contentsOf:source) == before else {throw Failure("WSP read only")}
        let original = m.frame!.count
        m.load(reopened); try await waitUntilReady()
        guard original == 132388, original == m.frame?.count,
              m.frame?.samples[1].stats.first(where: {$0.id == "Singlets"})?.count == 239691
              else {throw Failure("WSP reopen")}
        m.navigate(.statistics); try await waitUntilReady()
        m.navigate(.layout); try await waitUntilReady()
        try capture("wsp-layout",in:dir)
        print("WSP sample matrices, groups, linked gates and save-as OK",result.checked,result.differences.count)
    }
    private func verifyBatch(_ dir: URL, source: String) async throws {
        let m = workspace
        window.setContentSize(NSSize(width:1280,height:800))
        m.switchLanguage(.chinese)
        let folder = URL(fileURLWithPath:source,isDirectory:true)
        let files = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
            .filter{$0.pathExtension == "fcs"}.sorted{$0.path < $1.path}
        guard !files.isEmpty else { throw Failure("Test FCS missing") }
        try await Task.sleep(nanoseconds:2_300_000_000)
        let start = DispatchTime.now().uptimeNanoseconds
        m.add(files)
        for _ in 0..<1800 where m.frame == nil && m.importing {
            try await Task.sleep(nanoseconds:10_000_000)
        }
        print("First frame ms",m.firstTubeMS,"importing",m.importing)
        guard m.frame != nil, m.project.mode == "auto" else {throw Failure(m.failure ?? "First tube")}
        if files.count > 2 {
            guard m.importing else { throw Failure("Expected streaming") }
            m.completeGate(Gate(id:"Preview",parent:"All",kind:"rangeX",x:m.project.x,y:m.project.y,bounds:[10000,55000]))
            try await waitUntilReady()
            try await nameGate("Cells")
        }
        for _ in 0..<1800 where m.importing { try await Task.sleep(nanoseconds:25_000_000) }
        print("All tubes ms",Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
        try await waitUntilReady()
        guard let f = m.frame, f.samples.count == files.count else { throw Failure("Count mismatch") }
        if files.count == 1 {
            let signals = f.channels.filter{$0.role == "signal"}
            guard signals.count > 1 else { throw Failure("Signals") }
            for c in signals.prefix(4) {
                m.setAxis(true,c.name); try await waitUntilReady()
                print("Scale",m.project.scales[c.name] ?? "",m.frame!.pointCount, m.frame!.count)
            }
            m.setFullRange(true); try await waitUntilReady()
            guard m.frame!.count == m.frame!.pointCount else {throw Failure("Full range")}
            return
        }
        if files.count > 2 {
            guard f.samples[0].stats.last?.id == "Cells", f.samples.dropFirst().allSatisfy({$0.stats.count == 1}) else {
                throw Failure("Local gate during import")
            }
            m.shareTree(); try await waitUntilReady()
            guard m.frame!.samples.allSatisfy({$0.stats.last?.id == "Cells"}) else { throw Failure("Explicit share") }
        }
        m.choose(sample:1,focus:"All"); try await waitUntilReady()
        m.toggleStrategy(); try await waitUntilReady()
        guard m.project.independent else { throw Failure("Did not isolate") }
        m.pickTool(.quadrant)
        let gate = Gate(id:"Preview",parent:"All",kind:"quadrant",x:m.project.x,y:m.project.y,
                        region:"Q1",cuts:[50000,50000])
        m.completeGate(gate); try await waitUntilReady()
        try await nameGate("")
        let shared = m.project.gates
        guard m.project.activeGates.count == shared.count+4 else { throw Failure("Quadrants") }
        var moved = m.project.activeGates.last!
        moved.cuts = [59000,41000]; m.moveGate(moved); try await waitUntilReady()
        guard m.project.gates == shared, m.project.activeGates.suffix(4).allSatisfy({$0.cuts == moved.cuts}),
              m.frame!.samples[0].stats.count+4 == m.frame!.samples[1].stats.count else { throw Failure("Strategy leak") }
        try capture("independent",in:dir)
        let members = m.frame!.samples.map(\.stats)
        m.configureAxes([m.project.x,m.project.y],["linear","linear"],[[8000,60000],[15000,80000]])
        try await waitUntilReady()
        guard m.frame!.axes[0].minimum == 8000, m.frame!.axes[1].maximum == 80000,
              m.frame!.samples.map(\.stats) == members, m.frame!.pointCount == m.frame!.count, (m.frame!.piled ?? 0) > 0 else {throw Failure("Two axis limits")}
        m.setFullRange(false); try await waitUntilReady()
        m.choose(focus:"Q2"); try await waitUntilReady()
        m.choose(sample:0); try await waitUntilReady()
        guard m.project.focus == "All", !m.project.independent else {throw Failure("Missing gate")}
        m.navigate(.compensation)
        try await waitUntilReady()
        // Matrix previews run independently of the main workspace busy flag.
        // Wait for the interactive graph rather than dragging the loading spinner.
        let matrixPoint = NSPoint(x:1010,y:window.contentView!.bounds.height-322)
        func graphReady() -> Bool {
            window.contentView!.hitTest(matrixPoint)?.identifier?.rawValue == "matrix.pointer"
        }
        for _ in 0..<300 {
            if graphReady() {break}
            try await Task.sleep(nanoseconds:50_000_000)
        }
        try capture("matrix",in:dir)
        guard graphReady() else { throw Failure("Matrix graph did not become interactive") }
        mouse(.leftMouseDown,1010,322)
        try await Task.sleep(nanoseconds:60_000_000)
        for y in stride(from:330,through:422,by:8) {
            mouse(.leftMouseDragged,1010,CGFloat(y)); try await Task.sleep(nanoseconds:20_000_000)
        }
        mouse(.leftMouseUp,1010,422)
        try await waitUntilReady()
        try capture("drag",in:dir)
        guard let adjustment = m.matrixDraft, adjustment.matrix[0][1] > 0 else { throw Failure("No drag") }
        mouse(.leftMouseDown,1010,322)
        for x in stride(from:1000,through:910,by:-10) {
            mouse(.leftMouseDragged,CGFloat(x),323); try await Task.sleep(nanoseconds:25_000_000)
        }
        mouse(.leftMouseUp,910,323)
        try await waitUntilReady()
        guard let both = m.matrixDraft, both.matrix[0][1] == adjustment.matrix[0][1],
              both.matrix[1][0] > 0 else {throw Failure("Independent horizontal coefficient")}
        try capture("arrows",in:dir)
        m.applyMatrix(adjustment); try await waitUntilReady()
        guard m.project.residual == adjustment else {throw Failure("Commit matrix")}
        m.undo(); try await waitUntilReady()
        guard m.project.residual == nil else { throw Failure("Undo matrix") }
        m.applyMatrix(adjustment); try await waitUntilReady()
        m.switchLanguage(.english)
        window.setContentSize(NSSize(width:1040,height:645)); try await waitUntilReady()
        try capture("matrix-small",in:dir)
        m.switchLanguage(.chinese)
        window.setContentSize(NSSize(width:1280,height:800))
        m.navigate(.statistics)
        try await waitUntilReady()
        let signals = f.channels.filter{$0.role == "signal"}.map(\.name)
        m.analyze(AnalysisOptions(kind:.statistics,indices:Array(files.indices),features:signals,parent:"All",percentile:95,allGates:true,
                                  methods:["count","intersection","pctReference","pctTarget","median","mean","percentile"],
                                  reference:files.count > 2 ? "Cells" : "Q2"))
        try await waitUntilReady()
        guard let report = m.report, report.result.rows.contains(where:{$0.missing == true}) else {throw Failure("Missing population")}
        m.navigate(.gating); try await waitUntilReady(); m.navigate(.statistics); try await waitUntilReady()
        m.renameTable("强度 / A")
        let first = m.project.currentTable!.id
        let freq = AnalysisOptions(kind:.statistics,indices:Array(files.indices),features:[],parent:"Q2",
            populations:["Q2"],methods:["count","intersection","pctReference","pctTarget"],reference:files.count > 2 ? "Cells" : "All")
        m.newTable(freq); m.renameTable("门占比"); m.analyze(freq); try await waitUntilReady()
        guard let tables = m.project.tables, tables.count == 2, tables[1].result?.rows.count == files.count else {throw Failure("Two tables")}
        m.writeExcel(tables,separate:false,url:dir.appendingPathComponent("Combined.xlsx")); try await waitUntilReady()
        m.writeExcel(tables,separate:true,url:dir.appendingPathComponent("Split")); try await waitUntilReady()
        m.selectTable(first); try await waitUntilReady()
        try capture("statistics",in:dir)
        let export = DataExport(doc:m.project,frame:m.frame!,linked:nil)
        for tab in [Panel.compensation, .statistics] {
            try export.csv(tab).write(to:dir.appendingPathComponent(tab.rawValue+".csv"))
        }
        m.navigate(.gating); m.choose(sample:1,focus:"All"); try await waitUntilReady()
        let plot = try plotRect()
        let hit = NSPoint(x:plot.midX,y:window.contentView!.bounds.height-plot.midY)
        let right = NSEvent.mouseEvent(with:.rightMouseDown,location:hit,modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
            eventNumber:0,clickCount:1,pressure:1)!
        guard let menu = window.contentView!.hitTest(hit)?.menu(for:right),
              menu.items.first?.title == "加入排图" else {throw Failure("Plot context menu")}
        menu.performActionForItem(at:0)
        guard m.project.currentLayout.figures.count == 1 else {throw Failure("Add via plot context menu")}
        m.pin(0)
        m.choose(focus:"Q2"); try await waitUntilReady(); m.pin(1)
        m.showHistogram(); try await waitUntilReady(); m.pin(1)
        m.navigate(.layout); try await waitUntilReady()
        guard m.project.currentLayout.figures.count == 4, m.readyToExport else {throw Failure("Layout incomplete")}
        let firstPage = m.project.currentLayout
        m.newLayout()
        m.renameLayout("Gate panel")
        m.layoutColumns(3)
        guard m.project.pages.count == 2, m.project.currentLayout.figures.isEmpty else {throw Failure("New page")}
        let gallery = m.project.gallery(1)
        guard let q3 = gallery.first(where:{$0.gate == "Q3"}), !m.project.gallery(0).contains(where:{$0.gate == "Q3"}) else {throw Failure("Independent gallery")}
        m.pinFigure(q3); try await waitUntilReady()
        guard m.project.currentLayout.figures.count == 1 else {throw Failure("Pin gallery plot")}
        m.cyclePage(-1); try await waitUntilReady()
        guard m.project.currentLayout == firstPage, m.project.columns == 2 else {throw Failure("Switch layout")}
        try capture("layout",in:dir)
        try m.png(.layout).write(to:dir.appendingPathComponent("Layout-export.png"))
        m.openFigure(m.project.currentLayout.figures[0]); try await waitUntilReady()
        guard m.panel == .gating, m.project.focus == "All", m.project.selected == 1 else {throw Failure("Source")}
        let demo = dir.appendingPathComponent("Batch.cytorhytm")
        try m.project.save(demo)
        guard try Project.open(demo) == m.project else {throw Failure("Save batch")}
        m.navigate(.gating); m.choose(sample:1); try await waitUntilReady()
        m.shareTree(); try await waitUntilReady()
        guard m.project.tubeGates == nil, m.frame!.samples.allSatisfy({$0.stats.contains(where:{$0.id == "Q2"})}),
              m.project.tables == tables else {throw Failure("Share all tree")}
        m.undo(); try await waitUntilReady()
        guard m.project.independent, m.project.tables == tables else {throw Failure("Undo share")}
        m.selectedOutline = "Q2"
        try await press("\u{7f}",51)
        func deleteButton(_ v:NSView) -> NSButton? {
            if let b = v as? NSButton, b.title == "删除" {return b}
            for child in v.subviews { if let b = deleteButton(child) {return b} }
            return nil
        }
        guard let modal = window.attachedSheet, let root = modal.contentView, let confirm = deleteButton(root)
            else {throw Failure("Delete confirmation")}
        confirm.performClick(nil); try await waitUntilReady()
        guard m.project.tables == tables, m.project.currentLayout.figures.count == 4 else {throw Failure("Remove gate")}
        m.undo(); try await waitUntilReady()
        m.toggleStrategy(); try await waitUntilReady()
        guard !m.project.independent, m.project.activeGates == shared, m.project.tables == tables,
              m.project.reportFor(.statistics) == report else {throw Failure("Rejoin changed saved statistics")}
        m.navigate(.layout); try await waitUntilReady()
        guard m.layouts.count == 2, !m.readyToExport else {throw Failure("Missing layout gate")}
        m.navigate(.gating); m.undo(); try await waitUntilReady()
        guard m.project.independent, m.project.reportFor(.statistics) == report, m.project.tables == tables else {throw Failure("Undo local strategy")}
        m.navigate(.layout); try await waitUntilReady()
        guard m.project.currentLayout.figures.count == 4, m.readyToExport else {throw Failure("Restore layout")}
        m.openFigure(m.project.currentLayout.figures[0]); try await waitUntilReady()
        moved.cuts = [29000,27000]; m.moveGate(moved); try await waitUntilReady()
        guard m.project.tables == tables else {throw Failure("Moved gate changed saved tables")}
        m.navigate(.layout); try await waitUntilReady()
        guard m.layouts[m.project.currentLayout.figures[2].id]?.count == m.frame?.samples[1].stats.first(where:{$0.id == "Q2"})?.count else {throw Failure("Stale plot")}
        m.openFigure(m.project.currentLayout.figures.last!); try await waitUntilReady()
        guard m.project.focus == "Q2", m.project.isHistogram else {throw Failure("Histogram source")}
        let beforeChange = m.project.tables
        m.applyMatrix(Adjustment(signals)); try await waitUntilReady()
        guard m.project.tables == beforeChange else {throw Failure("Matrix changed saved tables")}
        m.undo(); try await waitUntilReady()
        guard m.project.tables == beforeChange else {throw Failure("Undo matrix linked statistics")}
        print("Linked layout, tables, Excel, missing gates, undo OK")
    }

    private func captureSheet(_ name:String,in dir:URL,close:Bool = true) async throws {
        try await Task.sleep(nanoseconds:620_000_000)
        guard let sheet = window.attachedSheet, let v = sheet.contentView,
              let rep = v.bitmapImageRepForCachingDisplay(in:v.bounds) else {throw Failure("No sheet · "+name)}
        v.layoutSubtreeIfNeeded()
        v.cacheDisplay(in:v.bounds,to:rep)
        try rep.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(name+".png"))
        if !close {return}
        let escape = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                                     windowNumber:sheet.windowNumber,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",
                                     isARepeat:false,keyCode:53)!
        sheet.sendEvent(escape)
        try await waitUntilReady()
        guard window.attachedSheet == nil else {throw Failure("Escape · "+name)}
    }

    private func verifyAcquisition(_ dir:URL) async throws {
        let m = workspace
        try await waitUntilReady()
        window.setContentSize(NSSize(width:1280,height:800))
        m.switchLanguage(.chinese)
        guard let frame = m.frame,frame.samples.count == 2,frame.channels.last?.name == "Time",
              frame.channels.last?.unit == "s" else {throw Failure("Use make_workbench.py --with-time")}
        let sha = frame.samples[0].sha
        m.setAxis(false,"Time"); try await waitUntilReady()
        guard m.frame?.y == "Time", m.frame?.axes[1].high ?? 0 > 50 else {throw Failure("Time Y")}
        m.setAxis(true,"Time");try await waitUntilReady()
        guard m.frame?.x == "Time",m.frame?.y == "FSC-A" else {throw Failure("Time X")}
        try capture("time-x",in:dir)
        m.cleaning = true
        try await waitUntilReady()
        try await Task.sleep(nanoseconds:480_000_000)
        if let sheet = window.attachedSheet, let root = sheet.contentView {
            sheet.makeKeyAndOrderFront(nil)
            try await Task.sleep(nanoseconds:180_000_000)
            func surface(_ v:NSView)->NSView? {
                if v.identifier?.rawValue == "acquisition.pointer" {return v}
                return v.subviews.lazy.compactMap{surface($0)}.first
            }
            guard let view = surface(root) else {throw Failure("Missing acquisition surface")}
            let plot = view.convert(view.bounds,to:nil)
            print("Acquisition",root.bounds,plot)
            func event(_ type:NSEvent.EventType,_ x:Double,_ y:Double? = nil) {
                let point = NSPoint(x:x,y:y.map{ root.bounds.height-$0 } ?? plot.midY)
                let ev = NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,
                    windowNumber:sheet.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:1)!
                sheet.sendEvent(ev)
            }
            event(.leftMouseDown,244)
            try await Task.sleep(nanoseconds:60_000_000)
            event(.leftMouseDragged,280)
            try await Task.sleep(nanoseconds:60_000_000)
            event(.leftMouseDragged,368)
            try await Task.sleep(nanoseconds:60_000_000)
            event(.leftMouseUp,368)
            try await captureSheet("selection",in:dir,close:false)
            event(.leftMouseDown,310,390)
            try await Task.sleep(nanoseconds:60_000_000)
            event(.leftMouseUp,310,390)
            try await captureSheet("cleaning",in:dir,close:false)
            event(.leftMouseDown,682,479)
            try await Task.sleep(nanoseconds:60_000_000)
            event(.leftMouseUp,682,479)
            try await waitUntilReady()
            guard let filtered = m.frame?.count,filtered < 49000,filtered > 46000,window.attachedSheet == nil
                else {throw Failure("Cleaning selection and apply")}
            print("Acquisition drag retained",filtered)
            m.undo();try await waitUntilReady()
        } else {throw Failure("Missing acquisition sheet")}
        let profile = try await m.acquisition(m.project,channel:"FSC-A")
        guard profile.hits([19,29]) > 3000,profile.count == 52000 else {throw Failure("Profile")}
        m.analyze(AnalysisOptions(kind:.statistics,indices:[0,1],features:[],parent:"All",
                                  populations:["All","Region A"],methods:["count","pctTotal"]))
        try await waitUntilReady()
        m.applyCleaning(sha,filter:AcquisitionFilter(channel:"Time",intervals:[[19,29]]))
        try await waitUntilReady()
        let expected = 52000 - profile.hits([19,29])
        guard m.frame?.count == expected,m.project.currentTable?.result?.rows[0].count == 52000,
              m.frame?.samples[1].stats == frame.samples[1].stats else {throw Failure("Time filter")}
        try capture("filtered",in:dir)
        m.undo(); try await waitUntilReady()
        guard m.frame?.count == 52000,m.project.exclusions == nil else {throw Failure("Undo cleaning")}
        m.setAxis(true,"FSC-A");try await waitUntilReady()
        m.setAxis(false,"SSC-A");try await waitUntilReady()
        let names = ["Blue-A","Violet-A","Green-A"]
        m.fitMap(FitOptions(indices:[0,1],features:names,limit:1500,parent:"All",neighbors:10,epochs:35,seed:42))
        try await waitUntilReady()
        m.filterMap{$0.gate = "Region A"};try await waitUntilReady()
        m.pinCurrentMap()
        m.fitMap(FitOptions(indices:[0,1],features:names,limit:1600,parent:"Region A",perTube:800,neighbors:10,epochs:35,seed:42))
        try await waitUntilReady()
        m.pinCurrentMap()
        m.navigate(.gating)
        var d = m.project
        d.focus = "Region A"; d.x = "Blue-A";d.y = "Red-A"; d.isHistogram = true;d.histogramMode = .modal
        var overlay = Figure(d,0)
        overlay.overlay = OverlayStyle(layers:frame.samples.enumerated().map{i,s in PlotLayer(sha:s.sha,gate:"Region A",color:LinkedMap.tubes[i])})
        m.pinFigure(overlay)
        m.pin(0)
        m.navigate(.layout);try await waitUntilReady()
        let figures = m.project.currentLayout.figures
        let initial = m.project.embeddings!
        let oldHighlight = m.layouts[figures[0].id]!.mapCounts!.selected!
        let oldLayer = m.layouts[figures[2].id]!.count
        try m.png(.layout).write(to:dir.appendingPathComponent("Before.png"))
        m.navigate(.gating)
        var gate = m.project.activeGates.first{$0.id == "Region A"}!
        gate.bounds = [20000,33000,30000,50000]
        m.moveGate(gate);try await waitUntilReady()
        m.navigate(.layout);try await waitUntilReady()
        guard m.readyToExport, m.project.embeddings == initial, m.layouts[figures[1].id] != nil,
              !initial[1].current(m.project), !m.training else {throw Failure("Implicit layout refit")}
        m.navigate(.umap); try await waitUntilReady()
        m.displayMap(1); try await waitUntilReady()
        guard let historical = m.linked, historical.index == 1, m.project.embeddings == initial, !m.training
        else {throw Failure("Missing frozen coordinates or implicit display refit")}
        m.navigate(.gating); m.navigate(.umap)
        guard m.linked?.left === historical.left else {throw Failure("Historical map cache miss")}
        m.navigate(.layout); try await waitUntilReady()
        m.recomputeMap(initial[1].id); try await waitUntilReady()
        let fits = m.project.embeddings!
        m.navigate(.layout); try await waitUntilReady()
        guard m.readyToExport, fits.count == 3, fits.dropLast().elementsEqual(initial),
              fits[2].id != initial[1].id, fits[2].details.available < initial[1].details.available,
              m.layouts[figures[0].id]!.mapCounts!.selected! == oldHighlight,
              m.layouts[figures[2].id]!.count < oldLayer,
              m.project.currentTable?.result?.rows[1].count == oldLayer
        else {throw Failure("Saved maps or statistics changed with a live overlay")}
        try m.png(.layout).write(to:dir.appendingPathComponent("After.png"))
        print("Gate edited · highlighted",oldHighlight,m.layouts[figures[0].id]!.mapCounts!.selected!,
              "UMAP parent",initial[1].details.available,fits[2].details.available,
              "overlay",oldLayer,m.layouts[figures[2].id]!.count)
        m.navigate(.gating)
        m.applyCleaning(sha,filter:AcquisitionFilter(channel:"Time",intervals:[[19,29]]))
        try await waitUntilReady()
        m.navigate(.layout);try await waitUntilReady()
        guard m.readyToExport, m.project.embeddings == fits else {throw Failure("Implicit cleaning refit")}
        for fit in fits {
            m.recomputeMap(fit.id); try await waitUntilReady()
        }
        m.navigate(.layout);try await waitUntilReady()
        guard m.readyToExport,m.project.embeddings?.prefix(3).elementsEqual(fits) == true,
              m.project.embeddings?[3].details.available == expected+64000 else {throw Failure("Cleaned refit")}
        let url = dir.appendingPathComponent("Live.cytorhytm")
        try m.project.save(url)
        guard try Project.open(url) == m.project else {throw Failure("Round trip")}
        m.navigate(.gating)
        gate.bounds = [1,2,1,2];m.moveGate(gate)
        try await waitUntilReady()
        m.navigate(.layout);try await waitUntilReady()
        guard m.readyToExport, m.layouts[figures[1].id] != nil,
              m.layouts[figures[0].id]?.mapCounts?.selected == oldHighlight else {throw Failure("Frozen UMAP")}
        m.navigate(.gating);m.undo();try await waitUntilReady()
        m.navigate(.layout);try await waitUntilReady()
        guard m.readyToExport else {throw Failure("Undo invalid fit")}
        m.navigate(.umap);try await waitUntilReady()
        m.displayMap(3);try await waitUntilReady()
        m.selectMap(CGRect(x:0,y:0,width:0.8,height:1));try await waitUntilReady()
        guard let map = m.linked,map.selectedTubes == [0,1] else {throw Failure("Map selection")}
        try capture("umap-selection",in:dir)
        m.saveMapSelection("UMAP region");try await waitUntilReady()
        let active = m.project.selected
        guard m.panel == .gating, m.gateProjection?.tile.count == map.counts[active],
              m.frame?.count == map.counts[active] else {throw Failure("Selection mapping")}
        let savedMap = m.project.gateMapID
        m.choose(sample:1-active);try await waitUntilReady()
        guard m.gateProjection?.tile.count == map.counts[1-active] else {throw Failure("Selection on second tube")}
        m.navigate(.umap);try await waitUntilReady()
        m.displayMap(1);try await waitUntilReady()
        m.navigate(.gating)
        m.choose(focus:"All");try await waitUntilReady()
        m.choose(focus:"UMAP region");try await waitUntilReady()
        guard savedMap == m.project.embeddings?[3].id,m.gateProjection?.figure.map?.run == savedMap,
              m.project.selectedEmbedding != savedMap else {throw Failure("UMAP gate followed wrong run")}
        try capture("umap-selection-gate",in:dir)
        print("Time X/Y, cleaning, undo, UMAP refit, missing source protection, linked tables and two-run UMAP selection OK")
    }

    private func verifyHeatmap(_ dir:URL) async throws {
        let m = workspace
        try await waitUntilReady()
        let originalLanguage = m.language
        defer {m.switchLanguage(originalLanguage)}
        guard InterfaceLanguage.preferred(["de-DE","zh-Hans-CN","en"],saved:nil) == .chinese,
              InterfaceLanguage.preferred(["zh-Hans"],saved:"en") == .english,
              InterfaceLanguage.preferred(["en-US"],saved:"zh-Hans") == .chinese,
              InterfaceLanguage.preferred(["fr"],saved:"bad") == .english else {throw Failure("Language fallback")}
        window.setContentSize(NSSize(width:1280,height:800))
        m.switchLanguage(.chinese)
        guard InterfaceLanguage.launch == .chinese, NSApp.mainMenu?.items[1].submenu?.title == "文件",
              let run = m.project.cluster, let view = m.gateProjection, let map = view.figure.map,
              let item = m.project.gallery(1).first(where:{$0.gate == "Only B"}),
              item.map == map, m.project.lineagePlot("Only B").map == map,
              !m.project.gallery(0).contains(where:{$0.gate == "Only B"}),
              !m.project.gallery(0).contains(where:{$0.map?.filter.tube == 1})
        else { throw Failure("Open the two-tube UMAP child project") }
        let tile = try await m.loadThumbnail(item,token:m.bridge.ticket())
        guard tile.count == view.points.count, tile.mapCounts?.clusters == view.tile.mapCounts?.clusters,
              let rendered = tile.image?.dataProvider?.data, let source = view.tile.image?.dataProvider?.data,
              CFEqual(rendered,source) else {throw Failure("Thumbnail mismatch")}
        m.navigate(.layout);try await waitUntilReady()
        try await Task.sleep(nanoseconds:450_000_000)
        try capture("umap-gallery",in:dir)
        m.openFigure(item);try await waitUntilReady()
        guard m.panel == .gating,m.gateProjection?.figure.map == map else {throw Failure("Open gallery UMAP")}
        m.navigate(.clusters);try await waitUntilReady()
        guard let link = m.population,link.heatmap.medians.count == run.options.k else {throw Failure("No medians")}
        if let saved = run.result.markerMedians, saved != link.heatmap.medians {throw Failure("Saved median mismatch")}
        let keys = ["A","B","C"]
        let example = PhenotypeHeatmap(medians:[[-4,0.002,1000],[0,0.004,2000],[-1,0,100],[]],percentiles:[])
        let relative = example.colors(HeatmapSettings(),markers:keys)
        let floors = HeatmapSettings(scale:.background,thresholds:["A":-2,"B":0.002,"C":2000])
        let corrected = example.colors(floors,markers:keys)
        guard relative.map({$0.first ?? 0}) == [0,0,0,0],
              relative[1] == [0,1,1], relative[3].isEmpty,
              abs(relative[0][1] - 0.5) < 1e-9,
              abs(relative[0][2] - asinh(1000/150.0)/asinh(2000/150.0)) < 1e-12,
              corrected == [[0,0,0],[1,1,0],[asinh(1/150.0)/asinh(2/150.0),0,0],[]]
        else {throw Failure("Signed marker scaling")}
        let markers = run.options.markers ?? run.options.features
        let labels = markers.map(m.label)
        guard run.heatmap.scale == .relative,
              !HeatmapSettings(thresholds:[markers[0]:.nan]).valid(for:run.options),
              !HeatmapSettings(thresholds:["unknown channel":1]).valid(for:run.options)
        else {throw Failure("Default or invalid thresholds")}
        let csv = link.heatmap.table(.colors,run:run,headers:labels,groups:[3,2],csv:true)
        let tsv = link.heatmap.table(.linear,run:run,headers:labels,groups:[3,2],csv:false)
        guard csv.components(separatedBy:"\n")[1].hasPrefix("M4,"),
              tsv.contains("\nM3\t"), !tsv.contains("\nM1\t") else {throw Failure("Ordered export")}
        let board = m.heatmapPasteboard
        defer {board.releaseGlobally()}
        m.copyHeatmap(tsv)
        guard board.string(forType:.string) == tsv else {throw Failure("Pasteboard")}
        try csv.write(to:dir.appendingPathComponent("relative.csv"),atomically:true,encoding:.utf8)
        try tsv.write(to:dir.appendingPathComponent("medians.tsv"),atomically:true,encoding:.utf8)
        var f = link.filter
        f.select(1,order:[2,0,3,1],shift:false)
        f.select(0,order:[2,0,3,1],shift:true)
        guard f.groups == [0,3,1] else {throw Failure("Sorted range")}
        f.select(3,order:[2,0,3,1],shift:true)
        guard f.groups == [3,1] else {throw Failure("Shrink range")}
        m.note = ""
        window.makeKeyAndOrderFront(nil)
        try await waitUntilReady()
        try capture("heatmap",in:dir)
        let y:CGFloat = m.project.clusterReference == nil ? 593 : 618
        let markerX:CGFloat = m.project.clusterReference == nil ? 435 : 723
        let point = NSPoint(x:markerX,y:window.contentView!.bounds.height-y)
        let right = NSEvent.mouseEvent(with:.rightMouseDown,location:point,modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
            eventNumber:1,clickCount:1,pressure:1)!
        guard let surface = window.contentView?.hitTest(point),
              let owner = surface as? NSViewToolTipOwner,
              let menu = surface.menu(for:right),menu.items.count == 2 else {throw Failure("Heatmap cell menu")}
        let tip = owner.view(surface,stringForToolTip:0,point:surface.convert(point,from:nil),userData:nil)
        let values = link.heatmap.colors(run.heatmap,markers:markers)
        guard tip.contains(labels[1]), tip.contains(String(link.heatmap.medians[0][1])) else {throw Failure("Cell tooltip")}
        let gap = NSPoint(x:78,y:surface.bounds.midY)
        guard owner.view(surface,stringForToolTip:0,point:gap,userData:nil).isEmpty else {throw Failure("Cell gap tooltip")}
        for (i,value) in [link.heatmap.medians[0][1],values[0][1]].enumerated() {
            menu.performActionForItem(at:i)
            guard board.string(forType:.string) == String(value) else {throw Failure("Copy cell value")}
        }
        try await click(226,525)
        guard m.population?.filter.groups.count == run.options.k else {throw Failure("Select all button")}
        try await click(262,525)
        guard m.population?.filter.groups.isEmpty == true else {throw Failure("Clear button")}
        try await click(51,y)
        guard m.population?.filter.groups == [0] else {throw Failure("Row click \(String(describing:m.population?.filter.groups))")}
        try await click(51,y+58,modifiers:.shift)
        guard m.population?.filter.groups == [0,1,2] else {throw Failure("Shift click \(String(describing:m.population?.filter.groups))")}
        try capture("heatmap-selected",in:dir)
        // An inactive AppKit window may consume the first mouse-down to activate.
        NSApp.activate(ignoringOtherApps:true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(nanoseconds:250_000_000)
        guard NSApp.isActive,window.isKeyWindow else {throw Failure("Heatmap window lost focus")}
        try await click(markerX,y+29,modifiers:.shift)
        guard m.population?.filter.groups == [0,1], m.population?.filter.marker == run.options.features[1]
        else {throw Failure("Shift heatmap click \(String(describing:m.population?.filter))")}
        window.makeFirstResponder(nil)
        let copy = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
            characters:"c",charactersIgnoringModifiers:"c",isARepeat:false,keyCode:8)!
        guard window.performKeyEquivalent(with:copy) else {throw Failure("Copy command")}
        try await waitUntilReady()
        guard board.string(forType:.string) == link.heatmap.table(.linear,run:run,headers:labels,groups:[0,1],csv:false)
        else {throw Failure("Copy selected cells")}
        let event = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:.command,
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
            characters:"a",charactersIgnoringModifiers:"a",isARepeat:false,keyCode:0)!
        window.sendEvent(event);try await waitUntilReady()
        guard m.population?.filter.groups == Set(0..<run.options.k) else {throw Failure("Command-A")}
        try await click(156,750)
        guard let pooled = m.project.cluster, pooled.heatmap.scale == .percentile,
              link.heatmap.colors(pooled.heatmap,markers:markers) == link.heatmap.percentiles
        else {throw Failure("P1–P99 scale picker")}
        guard let updated = window.contentView?.hitTest(point)?.menu(for:right),updated.items.count == 2
        else {throw Failure("Missing menu after scale change")}
        updated.performActionForItem(at:1)
        guard board.string(forType:.string) == String(link.heatmap.percentiles[0][1])
        else {throw Failure("Stale heatmap cell color")}
        try capture("percentiles",in:dir)
        try link.heatmap.table(.colors,run:pooled,headers:labels,groups:[3,2],csv:true)
            .write(to:dir.appendingPathComponent("percentiles.csv"),atomically:true,encoding:.utf8)
        try await click(260,750)
        try await captureSheet("thresholds-empty",in:dir)
        guard m.project.cluster == pooled else {throw Failure("Cancel thresholds")}
        try await click(415,750)
        try await Task.sleep(nanoseconds:300_000_000)
        guard let sheet = window.attachedSheet, let field = sheet.firstResponder as? NSTextView else {
            throw Failure("Threshold focus")
        }
        field.insertText("100",replacementRange:field.selectedRange())
        try await captureSheet("thresholds",in:dir,close:false)
        let apply = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:sheet.windowNumber,
            context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36)!
        if !sheet.performKeyEquivalent(with:apply) {sheet.sendEvent(apply)}
        try await waitUntilReady()
        let expected = HeatmapSettings(scale:.background,thresholds:[markers[0]:100])
        guard window.attachedSheet == nil, let background = m.project.cluster, background.heatmap == expected,
              background.result == run.result,
              link.heatmap.table(.linear,run:background,headers:labels,groups:[3,2],csv:false) == tsv
        else {throw Failure("Apply thresholds \(String(describing:m.project.cluster?.heatmap))")}
        try capture("background",in:dir)
        let table = link.heatmap.table(.colors,run:background,headers:labels,groups:[3,2],csv:true)
        guard table.contains("[threshold=100.0]") else {throw Failure("Missing thresholds in export")}
        try table.write(to:dir.appendingPathComponent("background.csv"),atomically:true,encoding:.utf8)
        let url = dir.appendingPathComponent("Thresholds.cytorhytm")
        try m.project.save(url)
        let reopened = try Project.open(url)
        guard reopened.cluster == background, reopened.clusterRuns?.filter({$0.id != run.id}).allSatisfy({$0.heatmapSettings == nil}) == true
        else {throw Failure("Threshold persistence")}
        try await click(60,750)
        guard let restored = m.project.cluster,restored.heatmap.scale == .relative,
              restored.heatmap.thresholds == expected.thresholds,
              link.heatmap.table(.colors,run:restored,headers:labels,groups:[3,2],csv:true) == csv
        else {throw Failure("Asinh scale restoration")}
        m.switchLanguage(.english)
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        guard InterfaceLanguage.launch == .english else {throw Failure("Save language")}
        try capture("heatmap-small",in:dir)
        print("Gallery, three heatmap scales, threshold editing and persistence, range selection, keyboard, TSV/CSV and languages OK")
    }
    private func verifyFigures(_ dir:URL) async throws {
        let m = workspace
        try await waitUntilReady()
        window.setContentSize(NSSize(width:1280,height:800))
        m.switchLanguage(.chinese)
        guard let run = m.project.clusterRuns?.first,let frame = m.frame,
              frame.samples.count == 2, m.project.embeddings != nil else {throw Failure("Open the CYTO_POPULATION output")}
        m.navigate(.clusters); try await waitUntilReady()
        m.refreshPopulation(run:run.id){$0.tube = 1; $0.groups = [0,1]}
        try await waitUntilReady()
        try capture("groups",in:dir)
        try await click(1200,506)
        try await captureSheet("gate-dialog",in:dir)
        let selected = m.population!.counts.prefix(2).reduce(0,+)
        let mapped = m.population!.highlighted
        let sourceMap = m.project.embeddings![m.project.embeddingIndex!]
        m.savePopulation("Only B",recluster:false,only:1)
        try await waitUntilReady()
        guard m.project.focus == "Only B",m.panel == .gating,
              m.frame!.samples[0].stats.allSatisfy({$0.id != "Only B"}),
              m.frame!.samples[1].stats.last?.count == selected else {throw Failure("Single-tube gate")}
        guard let projection = m.gateProjection,let coords = projection.figure.map,
              coords.run == sourceMap.id,projection.points.count == mapped,mapped > 0,mapped < selected,
              m.project.embeddings![m.project.embeddingIndex!] == sourceMap else {
            throw Failure("Gate UMAP geometry: \(m.projectionError ?? "no view")")
        }
        let coordinates = try LinkedMap.normalize(sourceMap,extent:.full)
        var expected = [UInt32:SIMD2<Float>]()
        let colors = LinkedMap.match(sourceMap,run.result.assignments)
        sourceMap.keys.withUnsafeBytes { raw in
            let rows = raw.bindMemory(to:UInt32.self)
            for i in coordinates.indices where rows[i*2] == 1 && [1,2].contains(colors[i]) {
                expected[rows[i*2+1]] = coordinates[i]
            }
        }
        guard projection.points.allSatisfy({expected[$0.row] == $0.position}),expected.count == mapped,
              projection.tile.mapCounts?.clusters == [1,2] else {throw Failure("Changed UMAP positions")}
        try capture("gate-umap",in:dir)
        try m.png(.gating).write(to:dir.appendingPathComponent("Gate-export.png"))
        m.pin(1)
        let pinned = m.project.currentLayout.figures.last!
        m.navigate(.layout);try await waitUntilReady()
        guard pinned.map == coords,m.layouts[pinned.id]?.count == mapped else {throw Failure("Wrong gate map in layout")}
        m.openFigure(pinned);try await waitUntilReady()
        guard m.gateProjection?.tile.count == mapped,m.panel == .gating else {throw Failure("Reopen gate map")}
        let urlGate = dir.appendingPathComponent("UMAP child.cytorhytm")
        var legacy = m.project
        let legacyGate = legacy.activeGates.firstIndex{$0.id == "Only B"}!
        legacy.activeGates[legacyGate].embeddingID = nil
        legacy.gateAxes = nil
        guard legacy.gateMapID == sourceMap.id else {throw Failure("Legacy projection fallback")}
        var another = sourceMap
        another.id = UUID()
        legacy.embeddings?.append(another)
        guard legacy.gateMapID == nil else {throw Failure("Ambiguous projection chosen")}
        legacy.gateAxes = GateAxes(gate:"Only B",embedding:sourceMap.id)
        guard legacy.gateMapID == sourceMap.id else {throw Failure("Legacy manual projection")}
        try m.project.save(urlGate)
        m.unpin(pinned.id)
        m.showGateAxes(nil);try await waitUntilReady()
        guard m.gateProjection == nil,m.frame?.count == selected else {throw Failure("Original channels")}
        m.choose(sample:0);try await waitUntilReady()
        guard m.gateProjection == nil,m.project.focus == "All" else {throw Failure("Wrong sample projection")}
        m.choose(sample:1);try await waitUntilReady()
        m.choose(focus:"Only B");try await waitUntilReady()
        guard m.gateProjection?.tile.count == mapped else {throw Failure("Reselect UMAP gate")}
        var again = try Project.open(urlGate)
        again.currentLayout.figures.removeLast()
        m.load(again);try await waitUntilReady()
        guard m.gateProjection?.tile.count == mapped,m.project.gateMapID == sourceMap.id else {throw Failure("Reload UMAP gate")}
        m.brushProjection(CGRect(x:0,y:0,width:1,height:1));try await waitUntilReady()
        guard let request = m.gateNaming,m.frame?.count == mapped,m.gateProjection?.points.count == mapped else {throw Failure("Gate over UMAP")}
        m.finishNaming(request,name:"Mapped",region:0);try await waitUntilReady()
        guard m.project.focus == "Mapped",m.gateProjection?.tile.count == mapped else {throw Failure("Renamed UMAP gate")}
        m.undo();try await waitUntilReady()
        guard m.project.focus == "Only B",m.frame?.count == selected else {throw Failure("Undo UMAP gate")}
        print("UMAP gate",mapped,"of",selected,"exact coordinates, colors, saved layout, reopen and brush OK")
        m.navigate(.statistics)
        let opts = AnalysisOptions(kind:.statistics,indices:[0,1],features:[],parent:"Region A",
                                   populations:["Region A"],methods:["count","pctReference"],
                                   reference:"Joined",additionalReferences:["Only B","All"])
        m.analyze(opts); try await waitUntilReady()
        guard let rows = m.report?.result.rows,rows.count == 2,rows[0].comparison(1).refMissing == true,
              rows[1].comparison(1).refCount == selected,rows[1].pctTotal == rows[1].comparison(2).pctReference
        else {throw Failure("Named denominator results")}
        try capture("statistics",in:dir)
        try await click(114,92)
        try await captureSheet("statistics-dialog",in:dir)
        try DataExport(doc:m.project,frame:m.frame!,linked:nil).csv(.statistics).write(to:dir.appendingPathComponent("multiple.csv"))
        m.writeExcel(m.project.tables!,separate:false,url:dir.appendingPathComponent("multiple.xlsx"))
        try await waitUntilReady()
        m.navigate(.umap); try await waitUntilReady()
        m.filterMap{$0.color = MapFilter.byCluster; $0.tube = 1; $0.zoomed = true}
        try await waitUntilReady()
        try m.png(.umap,mapOnly:true).write(to:dir.appendingPathComponent("UMAP.png"))
        m.pinCurrentMap()
        m.navigate(.gating)
        m.choose(focus:"All"); try await waitUntilReady()
        m.setDensity(false); try await waitUntilReady()
        var d = m.project
        let layers = frame.samples.enumerated().map { i,s in
            PlotLayer(sha:s.sha,gate:"All",color:LinkedMap.tubes[i],opacity:0.72)
        }
        var scatter = Figure(d,0)
        scatter.overlay = OverlayStyle(layers:layers)
        m.pinFigure(scatter)
        d.x = "Blue-A"; d.isHistogram = true; d.histogramMode = .modal
        var hist = Figure(d,0)
        hist.overlay = scatter.overlay
        m.pinFigure(hist)
        m.pin(0)
        m.layoutColumns(2);m.layoutGap(38,horizontal:true);m.layoutGap(17,horizontal:false)
        m.navigate(.layout); try await waitUntilReady()
        guard m.readyToExport, m.project.currentLayout.figures.count == 4 else {throw Failure("Render layout")}
        let plots = m.project.currentLayout.figures
        for plot in [plots[1],plots[2]] {
            let t = m.layouts[plot.id]!, second = t.additional[0]
            guard t.axes[0].low == second.axes[0].low,t.axes[0].high == second.axes[0].high,
                  plot.histogram || t.axes[1].high == second.axes[1].high else {throw Failure("Independent overlay axes")}
            if let bins = second.bins {
                let modal = HistogramMode.modal.values(bins,total:second.count)
                let percent = HistogramMode.percent.values(bins,total:second.count)
                guard abs(modal.max()!-100)<0.0001,abs(percent.reduce(0,+)-100*Double(second.visible)/Double(second.count))<0.0001
                else {throw Failure("Histogram normalization")}
            }
        }
        try capture("grid",in:dir)
        m.overlayDraft = plots[2]
        try await captureSheet("overlay-dialog",in:dir)
        try m.png(.layout).write(to:dir.appendingPathComponent("Grid-export.png"))
        m.layoutFree(true)
        try await waitUntilReady()
        let original = m.project.currentLayout.locations[plots[0].id.uuidString]!
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(nanoseconds:160_000_000)
        mouse(.leftMouseDown,430,220)
        try await Task.sleep(nanoseconds:60_000_000)
        mouse(.leftMouseDragged,448,230)
        try await Task.sleep(nanoseconds:60_000_000)
        mouse(.leftMouseDragged,476,241)
        try await Task.sleep(nanoseconds:80_000_000)
        mouse(.leftMouseUp,476,241)
        try await waitUntilReady()
        let dragged = m.project.currentLayout.locations[plots[0].id.uuidString]!
        guard dragged.x > original.x,dragged.y > original.y else {throw Failure("Canvas drag")}
        let cornerX = 300+(dragged.x+Figure.panelWidth)*0.74-12
        let cornerY = 133+(dragged.y+plots[0].panelHeight)*0.74-12
        mouse(.leftMouseDown,cornerX,cornerY)
        try await Task.sleep(nanoseconds:60_000_000)
        mouse(.leftMouseDragged,cornerX+12,cornerY+8)
        try await Task.sleep(nanoseconds:60_000_000)
        mouse(.leftMouseDragged,cornerX+24,cornerY+16)
        try await Task.sleep(nanoseconds:60_000_000)
        mouse(.leftMouseUp,cornerX+24,cornerY+16)
        try await waitUntilReady()
        guard m.project.currentLayout.locations[plots[0].id.uuidString]!.scale > dragged.scale else {throw Failure("Canvas resize")}
        m.layoutPosition(plots[1].id,FigurePosition(x:560,y:20,scale:0.8))
        m.layoutPosition(plots[2].id,FigurePosition(x:560,y:450,scale:0.8))
        m.layoutPosition(plots[3].id,FigurePosition(x:70,y:580,scale:0.85))
        try await waitUntilReady()
        try capture("canvas",in:dir)
        try m.png(.layout).write(to:dir.appendingPathComponent("Canvas-export.png"))
        let page = m.project.currentLayout
        m.layoutFree(false); m.layoutFree(true)
        guard page == m.project.currentLayout else {throw Failure("Canvas positions")}
        let url = dir.appendingPathComponent("Figures.cytorhytm")
        try m.project.save(url)
        let restored = try Project.open(url)
        guard restored == m.project, restored.schema == 6 else {throw Failure("Save advanced layout")}
        m.load(restored); try await waitUntilReady()
        guard m.readyToExport else {throw Failure("Re-render saved figures")}
        m.switchLanguage(.english)
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        try capture("canvas-small",in:dir)
        m.newLayout()
        m.pinMap(0); try await waitUntilReady()
        guard m.readyToExport,m.project.currentLayout.figures.first?.map != nil else {throw Failure("UMAP from gallery")}
        print("Named denominators, scoped child gate, linked UMAP, common overlay axes, free drag, PNG and reopen OK")
    }

    private func verifyPopulations(_ dir: URL) async throws {
        let m = workspace
        window.setContentSize(NSSize(width:1280,height:800))
        try await waitUntilReady()
        m.switchLanguage(.chinese)
        guard let frame = m.frame, frame.samples.count == 2 else {throw Failure("Use make_workbench.py")}
        let channels = frame.channels.filter{$0.role == "signal" && $0.name != "DNA-A"}.map(\.name)
        let counts = [0:120,1:400,2:700]
        guard SamplingPlan(mode:1,n:"601").quotas(counts) == [0:120,1:240,2:241],
              SamplingPlan(mode:3,n:"",custom:[1:"0",2:"515"]).limits(counts) == [120,0,515],
              SamplingPlan(mode:2,n:"210").quotas(counts) == [0:120,1:210,2:210] else {throw Failure("Quotas")}
        m.navigate(.clusters)
        try await waitUntilReady()
        try capture("setup",in:dir)
        if ProcessInfo.processInfo.environment["CYTO_CLICK_SETUP"] != nil {
            try await verifySetupInput(dir)
            return
        }
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        try capture("setup-small",in:dir)
        window.setContentSize(NSSize(width:1280,height:800))
        let o = AnalysisOptions(kind:.clusters,indices:[0,1],features:channels,parent:"All",k:4,
                                algorithm:"flowsom",side:10,epochs:10,limit:0,perTube:20000,seed:42,
                                transform:"logicle",standardize:true,markers:channels+["DNA-A"])
        let fit = FitOptions(indices:[0,1],features:channels,limit:20000,parent:"All",neighbors:22,
                             epochs:110,seed:46,minDist:0.21,transform:"asinh",standardize:true,
                             tubeLimits:[9000,11000],spread:1.2,learningRate:0.8,negativeSampleRate:4)
        m.runExplore(o,fit)
        try await waitUntilReady()
        guard let run = m.project.cluster, let map = m.project.embeddings?.first,
              run.result.markerMedians?.count == 4,run.result.markerMedians == m.population?.heatmap.medians,
              run.current(m.project), run.result.training == 40000, m.population?.counts.reduce(0,+) == 116000,
              m.population?.mapped == 20000, map.details.neighbors == 22, map.details.seed == 46,
              map.details.epochs == 110, map.details.minDist == 0.21 else {throw Failure("Joint result")}
        try capture("population",in:dir)
        let exporter = DataExport(doc:m.project,frame:frame,linked:nil)
        try exporter.csv(.clusters,events:true).write(to:dir.appendingPathComponent("som.csv"))
        try exporter.csv(.clusters).write(to:dir.appendingPathComponent("summary.csv"))
        m.refreshPopulation{$0.groups = [0,1]}
        try await waitUntilReady()
        m.refreshPopulation(pin:true)
        try await waitUntilReady()
        let reference = m.population!.counts.prefix(2).reduce(0,+)
        guard m.population?.totalReference == reference else {throw Failure("Reference")}
        m.recut(7)
        try await waitUntilReady()
        guard m.project.clusterRuns?.count == 2, m.project.cluster?.result.nodes == run.result.nodes,
              m.population?.hits.reduce(0,+) == reference else {throw Failure("Recut")}
        m.refreshPopulation{$0.groups = [0,1]}
        try await waitUntilReady()
        try capture("recut",in:dir)
        m.refreshPopulation{$0.tube = 1}
        try await waitUntilReady()
        guard m.population?.mapped == 11000, m.population?.counts == m.project.cluster?.result.rows[1].sizes else {throw Failure("Tube")}
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        try capture("recut-small",in:dir)
        m.navigate(.umap)
        try await waitUntilReady()
        m.copyExploration = true
        m.editingExploration = true
        try await waitUntilReady()
        try capture("custom-tubes",in:dir)
        try await click(835,85)
        try capture("reset-defaults",in:dir)
        m.editingExploration = false
        try await waitUntilReady()
        m.selectClustering(run.id)
        try await waitUntilReady()
        guard Set(m.linked!.clusterIDs) == Set(1...4) else {throw Failure("Map linkage")}
        m.selectMap(CGRect(x:0,y:0,width:0.5,height:1))
        try await waitUntilReady()
        guard let brush = m.linked, brush.groupCounts.values.reduce(0,+) == brush.counts.values.reduce(0,+),
              brush.groupTotals.values.reduce(0,+) == 20000 else {throw Failure("Selection by group")}
        m.navigate(.clusters)
        try await waitUntilReady()
        m.refreshPopulation{$0.groups = [0,1]}
        try await waitUntilReady()
        m.savePopulation("Joined",recluster:true)
        try await waitUntilReady()
        guard m.project.focus == "Joined", m.editingExploration,
              m.frame?.samples.flatMap(\.stats).filter({$0.id == "Joined"}).map(\.count).reduce(0,+) == reference
        else {throw Failure("Membership")}
        try capture("recluster",in:dir)
        m.runExplore(AnalysisOptions(kind:.clusters,indices:[0,1],features:channels,parent:"Joined",k:3),nil)
        try await waitUntilReady()
        guard m.population?.counts.reduce(0,+) == reference, m.population?.totalReference == reference else {throw Failure("Subset")}
        m.refreshPopulation(run:run.id) {$0.gate = "Joined"}
        try await waitUntilReady()
        guard m.population?.hits.reduce(0,+) == reference else {throw Failure("Gate overlap")}
        let url = dir.appendingPathComponent("Analysis.cytorhytm")
        m.savedURL = url
        guard m.save(), try Project.open(url) == m.project else {throw Failure("Run persistence")}
        print("FlowSOM, custom UMAP, recut, overlap, membership, K-means and reopen OK")
    }
    private func verifySetupInput(_ dir: URL) async throws {
        let m = workspace
        func replace(_ y:CGFloat,_ text:String) async throws {
            try await click(1224,y)
            if !(window.firstResponder is NSTextView) { try await click(1224,y) }
            guard let field = window.firstResponder as? NSTextView else {throw Failure("Field \(y)")}
            field.selectAll(nil)
            field.insertText(text,replacementRange:field.selectedRange())
        }
        try await click(757,357) // Exclude Blue-A from clustering, retain in UMAP.
        try await click(861,615) // Add DNA only to the heatmap.
        try await replace(174,"2400")
        try await replace(240,"5")
        try await replace(397,"7000")
        try await replace(430,"23")
        try await replace(463,"0.24")
        try await replace(496,"125")
        try await waitUntilReady()
        try capture("setup-edited",in:dir)
        try await click(1212,86)
        guard let run = m.project.cluster, let map = m.project.embeddings?.first,
              run.options.features.count == 5, !run.options.features.contains("Blue-A"),
              map.options.features.count == 6, run.options.markers?.contains("DNA-A") == true,
              run.options.k == 5, run.result.training == 2400, map.details.count == 7000,
              map.details.neighbors == 23, map.details.minDist == 0.24, map.details.epochs == 125
        else { throw Failure("Custom channels or training N") }
        try capture("custom",in:dir)
        print("Channel checkbox, training field and Run verified")
    }
    private func verifyExplore(_ dir: URL) async throws {
        let m = workspace
        window.setContentSize(NSSize(width:1280,height:800))
        try await Task.sleep(nanoseconds:650_000_000)
        try await waitUntilReady()
        guard let frame = m.frame, frame.samples.count == 2 else {throw Failure("Use make_workbench.py")}
        let demo = dir.appendingPathComponent("Demo.cytorhytm")
        m.savedURL = demo
        func dump(_ panel: Panel) throws {
            try capture(panel.rawValue,in:dir)
            try m.png(panel).write(to:dir.appendingPathComponent(panel.rawValue+"-export.png"))
            if panel != .gating {
                let export = DataExport(doc:m.project,frame:frame,linked:m.linked)
                try export.csv(panel).write(to:dir.appendingPathComponent(panel.rawValue+".csv"))
                if panel == .clusters {
                    try export.csv(panel,events:true).write(to:dir.appendingPathComponent("labels.csv"))
                }
            }
        }
        try dump(.gating)
        m.navigate(.board)
        try await waitUntilReady()
        m.assignSampleGroup("Control",to:[0])
        let csv = try DataExport(doc:m.project,frame:frame,linked:nil).csv(.board)
        guard String(decoding:csv,as:UTF8.self).contains("Control"), !m.calculations.active else {throw Failure("Workspace groups")}
        try capture("board",in:dir)
        m.popBoard()
        try await waitUntilReady()
        guard m.boardWindow?.isVisible == true, m.panel == .gating else { throw Failure("Floating board") }
        m.boardWindow?.close()
        let channels = frame.channels.filter{$0.role == "signal" && $0.name != "DNA-A"}.map(\.name)
        for panel in [Panel.statistics,.clusters,.cycle] {
            m.navigate(panel)
            try await waitUntilReady()
            m.analyze(AnalysisOptions(kind:panel,indices:[0,1],features:panel == .cycle ? ["DNA-A"] : channels,
                                      parent:"All",k:4,confirmed:panel == .cycle))
            try await waitUntilReady()
            guard let report = m.report else {throw Failure("Report")}
            if panel == .cycle && report.result.cycles.contains(where:{!$0.valid}) {throw Failure("DNA fit")}
            m.navigate(.gating)
            try await waitUntilReady()
            m.navigate(panel)
            try await waitUntilReady()
            try dump(panel)
        }
        m.switchLanguage(.chinese)
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        try capture("small-report",in:dir)
        m.switchLanguage(.english)
        window.setContentSize(NSSize(width:1280,height:800))
        m.navigate(.umap)
        try await waitUntilReady()
        m.fitMap(FitOptions(indices:[0,1],features:channels,limit:100000,parent:"All"))
        try await waitUntilReady()
        guard let map = m.linked, map.totals == [0:50000,1:50000] else { throw Failure("Wrong mixture") }
        try dump(.umap)
        m.filterMap { $0.color = MapFilter.byCluster }
        try await waitUntilReady()
        guard let colored = m.linked, Set(colored.clusterIDs) == Set(1...4) else {throw Failure("Cluster link")}
        try capture("color-clusters",in:dir)
        try m.png(.umap).write(to:dir.appendingPathComponent("cluster-map.png"))
        m.filterMap { $0.tube = 1 }
        try await waitUntilReady()
        guard m.linked?.normalized == map.normalized else {throw Failure("Changed joint coordinates")}
        try capture("tube-b",in:dir)
        try DataExport(doc:m.project,frame:frame,linked:m.linked).csv(.umap).write(to:dir.appendingPathComponent("b.csv"))
        guard m.save(), try Project.open(demo) == m.project else {throw Failure("Report persistence")}
        print("Workspace, reports, PNG, CSV, joint and single tube verified")
    }
    private func verifyMaps(_ dir: URL) async throws {
        let m = workspace
        window.setContentSize(NSSize(width:1280,height:800))
        try await Task.sleep(nanoseconds:750_000_000)
        try await waitUntilReady()
        guard let f = m.frame, let gate = m.project.gates.first else { throw Failure("Use a gated project") }
        let multi = f.samples.count > 1
        if multi {
            m.choose(focus:"All")
            try await waitUntilReady()
            let axes = [m.project.x,m.project.y]
            let before = m.sample!.stats
            try await press("\u{f703}",124)
            guard m.project.selected == 1, m.sample?.stats != before,
                  axes == [m.project.x,m.project.y] else { throw Failure("Next Tube") }
            print("Next Tube ms",m.lastJobMS)
            try capture("next-tube",in:dir)
            try await press("\u{f702}",123)
            guard m.project.selected == 0,m.sample?.stats == before else {throw Failure("Previous tube")}
        }
        m.openMap()
        try await waitUntilReady()
        try capture("setup",in:dir)
        let features = f.channels.filter{$0.role == "signal"}.map(\.name)
        let fit = FitOptions(indices:Array(f.samples.indices),features:features,limit:multi ? 100000 : 0,parent:m.project.focus)
        m.fitMap(fit)
        try await waitUntilReady()
        guard let run = m.project.embeddings?.first, let map = m.linked,
              run.details.count == (multi ? 100000 : f.count),
              map.totals.values.reduce(0,+) == run.details.count else {throw Failure("Fit")}
        print("Fit seconds",run.details.seconds,"job ms",m.lastJobMS,"events",run.details.count)
        try capture("umap",in:dir)
        m.filterMap { $0.zoomed = true }
        try await waitUntilReady()
        guard m.linked?.filter.zoomed == true, m.linked?.totals == map.totals,
              m.project.embeddings?.first == run else {throw Failure("Zoom affected membership")}
        print("Offscreen",m.linked!.outside)
        try capture("zoom",in:dir)
        // Stay inside the left plot in the full-width Explore workspace.
        try await drag(136,275,to:320,640)
        guard let firstCount = m.project.embeddings?.first?.selection?.reduce(0,{ $0+Int($1) }),
              firstCount > 0,firstCount < run.details.count,
              m.linked?.counts.values.reduce(0,+) == firstCount else {
            throw Failure("Brush left, selected \(String(describing:m.project.embeddings?.first?.selection?.count)), counts \(String(describing:m.linked?.counts))")
        }
        try capture("selection",in:dir)
        let first = m.project.embeddings![0]
        m.filterMap { $0.zoomed = false }
        try await waitUntilReady()
        guard m.linked?.outside == 0, m.project.embeddings?.first == first else { throw Failure("Zoom reset") }
        let demo = dir.appendingPathComponent("UMAP.cytorhytm")
        m.savedURL = demo
        guard m.save() else { throw Failure("Save map") }
        m.filterMap { $0.color = features[1]; $0.tube = 0 }
        try await waitUntilReady()
        print("Color ms",m.lastJobMS)
        guard m.project.embeddings?.first == first,m.linked?.filter.tube == 0 else {throw Failure("Refit on color")}
        try capture("color",in:dir)
        m.filterMap { $0.gate = gate.id; $0.tube = nil }
        try await waitUntilReady()
        guard let linked = m.linked, linked.counts.values.reduce(0,+) > 0,
              m.project.embeddings?.first == first else {throw Failure("Reverse gate")}
        try capture("reverse",in:dir)
        try await drag(903,295,to:1140,520)
        guard let second = m.project.embeddings?.first, second.selection != first.selection,
              m.linked?.filter.gate == nil, m.linked!.counts.values.reduce(0,+) > 0 else {throw Failure("Brush right")}
        m.switchLanguage(.chinese)
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        try capture("zh-small",in:dir)
        m.switchLanguage(.english)
        let secondFit = FitOptions(indices:[0],features:features,limit:10000,parent:gate.id)
        m.fitMap(secondFit)
        try await waitUntilReady()
        guard m.project.embeddings?.count == 2, m.linked?.index == 1,
              m.project.embeddings?.first == second else { throw Failure("Refit overwrote selection") }
        let url = dir.appendingPathComponent("two-runs.cytorhytm")
        m.savedURL = url
        guard m.save() else { throw Failure("Save two runs") }
        let doc = m.project
        m.newProject()
        m.open(url)
        try await waitUntilReady()
        guard doc == m.project else { throw Failure("Restore fitted coordinates and selection") }
        m.openMap()
        try await waitUntilReady()
        m.displayMap(0)
        try await waitUntilReady()
        guard m.linked?.index == 0, m.project.embeddings?.first == second, m.linked!.highlighting else {
            throw Failure("Retrieve previous selection")
        }
        // Opening the first run changes the persisted active run, but no other project field.
        var beforeFit = doc
        beforeFit.selectedEmbedding = second.id
        guard m.project == beforeFit else {throw Failure("Switching UMAP runs changed project content")}
        m.fitMap(fit)
        try await Task.sleep(nanoseconds:180_000_000)
        m.cancel()
        try await waitUntilReady()
        guard m.project == beforeFit, m.linked?.index == 0 else { throw Failure("Cancel lost fit") }
        m.filterMap { $0.color = features[0] }
        try await waitUntilReady()
        guard m.linked?.filter.color == features[0] else {throw Failure("Restart failed")}
        print("Two-way brush, recolor, second fit, restore and cancel OK",firstCount)
    }
    private func verifyGateSuggestions(_ frame: Frame) throws {
        let channels = [
            Channel(name:"FSC-A",marker:"",role:"fsc"),Channel(name:"FSC-H",marker:"",role:"fsc"),
            Channel(name:"SSC-A",marker:"",role:"ssc"),Channel(name:"R",marker:"CD4",role:"signal"),
            Channel(name:"B",marker:"CD8",role:"signal")
        ]
        var gate = Gate(id:"Preview",parent:"All",kind:"rectangle",x:"FSC-A",y:"SSC-A")
        func name() -> String {
            GateName.suggestion(gate,channels:channels,axes:frame.axes,language:.english)
        }
        guard name() == "Cells" else {throw Failure("Scatter name")}
        gate.y = "FSC-H"
        guard name() == "Singlets" else {throw Failure("Singlets name")}
        gate.kind = "rangeY"; gate.x = "R"; gate.y = "B"
        gate.bounds = [frame.axes[1].value(0.08),frame.axes[1].value(0.3)]
        guard name() == "CD8 low" else {throw Failure("Y marker name")}
        gate.kind = "rangeX"
        gate.bounds = [frame.axes[0].value(0.7),frame.axes[0].value(0.95)]
        guard name() == "CD4 high" else {throw Failure("X marker name")}
        gate.x = "FSC-A"; gate.y = "SSC-A"; gate.kind = "rectangle"; gate.bounds = nil
        var source = Project()
        var first = gate; first.id = "CELLS"
        source.gates = [first]
        let request = GateNaming(gate,counts:[1],region:0,frame:frame,project:source,language:.english)
        guard request.suggested(0) == "Cells-2" else {throw Failure("Numbered gate name")}
    }
    private func waitForGateField(_ request: GateNaming) async throws -> NSTextView {
        let expected = request.suggested(request.initialRegion)
        for _ in 0..<400 {
            if let field = window.firstResponder as? NSTextView, field.string == expected,
               field.selectedRange() == NSRange(location:0,length:(expected as NSString).length) {
                return field
            }
            try await Task.sleep(nanoseconds:2_000_000)
        }
        throw Failure("Gate input not focused or selected")
    }
    private func sendGateReturn() throws {
        guard let key = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
            context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36)
            else {throw Failure("Return event")}
        if !window.performKeyEquivalent(with:key) { window.sendEvent(key) }
    }
    private func verifyEarlyGateName(_ frame: Frame) async throws {
        let m = workspace, before = workspace.project, history = workspace.history.count
        let held = DispatchSemaphore(value:0)
        m.bridge.queue.async { _ = held.wait(timeout:.now()+5) }
        m.completeGate(Gate(id:"Preview",parent:before.focus,kind:"rangeX",x:frame.x,y:frame.y,
                            bounds:[frame.axes[0].low,frame.axes[0].high]))
        guard let request = m.gateNaming else {throw Failure("Early naming")}
        let field = try await waitForGateField(request)
        field.insertText("Early",replacementRange:field.selectedRange())
        try await Task.sleep(nanoseconds:40_000_000)
        try sendGateReturn()
        try await Task.sleep(nanoseconds:40_000_000)
        guard request.pending, m.gateNaming == nil, m.project == before,
              m.history.count == history else {throw Failure("Return blocked or premature commit")}
        held.signal()
        try await waitUntilReady()
        guard m.project.focus == "Early", m.gateNaming == nil, m.history.count == history+1,
              request.count(0) == m.frame?.count else {throw Failure("Early name lost")}
        m.undo(); try await waitUntilReady()
        guard m.project.activeGates == before.activeGates, m.project.focus == before.focus else {
            throw Failure("Early naming undo")
        }
        print("Early Return before counts, background commit and single undo OK")
    }
    // Synthetic ungated two-tube panel from examples/make_workbench.py.
    private func verifyGateViews(_ dir:URL) async throws {
        let m = workspace
        window.setContentSize(NSSize(width:1150,height:780))
        try await Task.sleep(nanoseconds:900_000_000)
        try await waitUntilReady()
        guard let root = m.frame, m.project.activeGates.isEmpty, root.samples.count == 2 else {throw Failure("Expected two ungated samples")}
        m.switchLanguage(.chinese)
        func draw(_ name:String) async throws {
            let doc = m.project, axes = m.frame!.axes
            let bounds = axes.flatMap{[$0.value(0.10),$0.value(0.87)]}
            m.completeGate(Gate(id:"Preview",parent:doc.focus,kind:"rectangle",x:doc.x,y:doc.y,bounds:bounds))
            try await waitUntilReady()
            try await nameGate(name)
        }
        try await draw("Singlets")
        m.setAxis(true,"Blue-A"); try await waitUntilReady()
        m.setAxis(false,"Red-A"); try await waitUntilReady()
        m.configureAxis("Blue-A",scale:"logicle",limits:[-300,45000]); try await waitUntilReady()
        let first = GatePlot(m.project)
        try await draw("T cells")
        guard GatePlot(m.project) == first else {throw Failure("New gate did not inherit its drawing axes")}
        m.setAxis(false,"Green-A"); try await waitUntilReady()
        m.configureAxis("Blue-A",scale:"asinh",limits:[-30,13000]); try await waitUntilReady()
        let second = GatePlot(m.project), stats = m.sample?.stats
        var siblings = m.project
        siblings.selectPopulation(focus:"Singlets")
        siblings.ranges?["Blue-A"] = [-200,21000]
        var sibling = siblings.activeGates.last!
        sibling.id = "Sibling"
        siblings.appendGates([sibling])
        let prior = siblings.lineagePlot("T cells"), later = siblings.lineagePlot("Sibling")
        guard prior.gate == "Singlets", later.gate == prior.gate, prior.xLimits == [-300,45000],
              later.xLimits == [-200,21000] else {throw Failure("Sibling drawings overwrote each other")}
        func verifyParent() throws {
            guard m.project.focus == "Singlets", GatePlot(m.project) == first,
                  m.frame?.axes.first?.maximum == 45000,
                  m.project.activeGates.compactMap(m.project.visibleGate).map(\.id) == ["T cells"],
                  m.sample?.stats == stats else {throw Failure("Parent channels, limits, transform or membership changed")}
        }
        try capture("gate-path",in:dir)
        m.choose(focus:"Singlets"); try await waitUntilReady()
        try verifyParent()
        m.choose(focus:"T cells"); try await waitUntilReady()
        guard GatePlot(m.project) == second, m.frame?.axes.first?.maximum == 13000 else {throw Failure("Child view lost")}
        m.savedURL = dir.appendingPathComponent("views.cytorhytm")
        guard m.save(), let url = m.savedURL else {throw Failure("Saving gate plots")}
        m.newProject();m.open(url);try await waitUntilReady()
        let plot = try plotRect()
        try await click(plot.maxX+70,plot.minY+225)
        try verifyParent()
        guard m.selectedOutline == "T cells" else {throw Failure("Wrong review highlight")}
        try capture("review-t-cells",in:dir)
        let upper = try plotRect()
        try await click(upper.maxX+70,upper.minY+70)
        guard m.project.focus == "All", m.project.x == root.x, m.project.y == root.y,
              m.frame?.points == root.points, m.sample?.stats == stats else {throw Failure("Singlet drawing lost")}
        try capture("review-singlets",in:dir)
        var legacy = m.project
        legacy.gatePlots = nil
        legacy.selectPopulation(focus:"T cells")
        legacy.ranges = ["Blue-A":[1,100]]
        legacy.selectPopulation(focus:"Singlets")
        guard legacy.x == root.x, legacy.y == root.y, legacy.ranges == nil else {throw Failure("Legacy gate fallback")}
        m.choose(focus:"T cells");try await waitUntilReady()
        guard GatePlot(m.project) == second else {throw Failure("Child view after reopening")}
        m.showHistogram();try await waitUntilReady()
        m.setGateFit(true);try await waitUntilReady()
        m.choose(focus:"Singlets");try await waitUntilReady()
        try verifyParent()
        m.choose(focus:"T cells");try await waitUntilReady()
        guard m.project.isHistogram, m.project.fitGate == true else {throw Failure("Histogram/fit did not follow child")}
        m.shareTree();try await waitUntilReady()
        m.choose(sample:1,focus:"Singlets");try await waitUntilReady()
        guard GatePlot(m.project) == first else {throw Failure("Shared gate plot missing")}
        m.toggleStrategy();try await waitUntilReady()
        m.setFullRange(true);try await waitUntilReady()
        m.choose(sample:0);try await waitUntilReady()
        guard GatePlot(m.project) == first else {throw Failure("Independent display leaked")}
        m.choose(sample:1);try await waitUntilReady()
        guard m.project.fullRange == true else {throw Failure("Independent range lost")}
        m.removeBranch("T cells");try await waitUntilReady()
        guard m.project.activePlots.drawings["T cells"] == nil, m.project.activePlots.populations["T cells"] == nil else {throw Failure("Deleted gate view survived")}
        m.undo();try await waitUntilReady()
        guard m.project.activePlots.drawings["T cells"] == first else {throw Failure("Undo lost gate plot")}
        print("Independent axis ranges, transforms, navigation, review clicks, reopen, sharing, histogram, deletion and undo OK")
    }
    private func verifyWindow(_ dir: URL) async throws {
        let m = workspace
        let w = min(1280, window.contentView!.bounds.width)
        let h = min(800, window.contentView!.bounds.height)
        window.setContentSize(NSSize(width:w,height:h))
        try await Task.sleep(nanoseconds:950_000_000)
        try await waitUntilReady()
        let title = m.savedURL?.deletingPathExtension().lastPathComponent ?? "Sample"
        guard let initial = m.frame, m.project.activeGates.isEmpty else { throw Failure("Expected ungated input") }
        guard m.language == InterfaceLanguage.launch, NSApp.mainMenu?.items[1].submenu?.title == m.tr("File","文件") else {
            throw Failure("Expected preferred language at launch")
        }
        m.switchLanguage(.english)
        for tool in Tool.allCases {
            guard NSImage(systemSymbolName:tool.symbol, accessibilityDescription:nil) != nil else {
                throw Failure("Missing symbol \(tool.symbol)")
            }
        }
        print("Open ms",m.lastJobMS)
        try verifyGateSuggestions(initial)
        let lower = initial.axes[0].value(-100)
        m.completeGate(Gate(id:"Preview",parent:"All",kind:"rangeX",x:initial.x,y:initial.y,bounds:[lower-1,lower]))
        try await waitUntilReady()
        guard m.draft != nil, m.gateNaming == nil, m.project.activeGates.isEmpty, m.history.isEmpty else {throw Failure("Empty gate")}
        try await press("\u{1b}",53)
        try capture("initial",in: dir)
        let plot = try plotRect()
        guard m.parentPreview == nil else { throw Failure("Root has no parent") }
        let x0 = plot.minX + plot.width*0.1, y0 = plot.minY + plot.height*0.27
        let dx0 = plot.width*0.42, dy0 = plot.height*0.62
        mouse(.leftMouseDown,x0,y0)
        try await Task.sleep(nanoseconds:50_000_000)
        mouse(.leftMouseDragged,x0+dx0,y0+dy0)
        try await Task.sleep(nanoseconds:50_000_000)
        mouse(.leftMouseUp,x0+dx0,y0+dy0)
        try await waitUntilReady()
        guard let created = m.gateNaming, m.project.activeGates.count == 1,
              m.project.focus == created.suggested(0), m.dirty, m.history.count == 1,
              !created.available("all",region:0), !created.available("@test",region:0),
              !created.available("SAMPLE_ID",region:0), !created.available(String(repeating:"a",count:49),region:0)
            else {throw Failure("Automatic rectangle save or name validation")}
        let n = try await nameGate("Test gate",captureIn:dir)
        guard n > 0, n < initial.count else { throw Failure("Rectangle count") }
        guard m.frame?.count == n else { throw Failure("Selected count") }
        guard let gated = m.frame, gated.axes.map(\.low) == initial.axes.map(\.low),
              gated.axes.map(\.high) == initial.axes.map(\.high) else { throw Failure("Gate changed plot range") }
        guard let parent = m.parentPreview, parent.count == initial.count, parent.source.focus == "All",
              parent.image != nil, parent.gate == m.project.activeGates.last else { throw Failure("Wrong parent") }
        var adjusted = m.project
        adjusted.gatePlots = nil // legacy document without independent views
        adjusted.focus = "All"
        adjusted.ranges = [initial.x: [1000, 50000], initial.y: [1000, 60000]]
        let restored = adjusted.plane(for:"All",definedBy:parent.gate)
        guard restored.ranges == adjusted.ranges else { throw Failure("Returning to parent reset manual limits") }
        adjusted.scales[initial.x] = parent.gate.xScale == "log10" ? "linear" : "log10"
        let changed = adjusted.plane(for:"All",definedBy:parent.gate)
        guard changed.ranges?[initial.x] == nil, changed.ranges?[initial.y] == adjusted.ranges?[initial.y]
              else { throw Failure("Manual limits carried across scales") }
        print("Commit ms",m.lastJobMS)
        try capture("parent",in:dir)
        let childPlot = try plotRect()
        guard childPlot.width <= plot.width else { throw Failure("Unexpected plot growth") }
        m.setDensity(false)
        try await waitUntilReady()
        try capture("scatter",in: dir)
        guard let before = m.frame, before.count == n, !m.project.density else { throw Failure("Scatter") }
        let url = dir.appendingPathComponent("window-test.cytorhytm")
        m.savedURL = url
        guard m.save() else { throw Failure("Save") }
        let saved = m.project
        m.newProject()
        m.open(url)
        try await waitUntilReady()
        guard m.project == saved, m.frame?.points == before.points,
              m.sample?.stats == before.samples[saved.selected].stats else { throw Failure("Reopen") }
        try await press("p",35)
        guard m.tool == .polygon else { throw Failure("Polygon shortcut") }
        let corner = CGPoint(x:childPlot.minX+childPlot.width*0.1, y:childPlot.minY+childPlot.height*0.27)
        let far = CGPoint(x:childPlot.minX+childPlot.width*0.52,y:childPlot.minY+childPlot.height*0.89)
        try await click(corner.x,corner.y)
        try await click(far.x,far.y)
        try await click(corner.x,far.y)
        try await click(corner.x,corner.y)
        let poly = try await nameGate("Ignored",escape:true)
        guard poly > 0, poly <= n, m.project.activeGates.count == 2, m.project.focus != "Ignored" else { throw Failure("Polygon or Esc") }
        m.showParent(); try await waitUntilReady()
        try capture("polygon",in:dir)
        try await drag(corner.x,far.y,to:corner.x+33,far.y-30,checkMove:true)
        guard m.gateNaming == nil, m.sample?.stats.last?.count != poly, m.project.activeGates.count == 2 else { throw Failure("Vertex drag") }
        m.undo(); try await waitUntilReady()
        m.undo(); try await waitUntilReady()
        guard m.project.activeGates.count == 1, m.project.focus == "Test gate" else {throw Failure("Undo polygon")}
        try await click(corner.x,corner.y)
        try await press("\u{1b}",53)
        guard m.polygon.isEmpty, m.gateNaming == nil else {throw Failure("Escape unfinished polygon")}
        try await press("q",12)
        try await click((corner.x+far.x)/2,(corner.y+far.y)/2)
        guard let q = m.gateNaming, q.counts.count == 4, q.counts.reduce(0,+) == n, m.project.activeGates.count == 5,
              m.project.activeGates.suffix(4).allSatisfy({ $0.quadrantGroup == q.id }) else { throw Failure("Quadrant sum") }
        try await nameGate(captureIn:dir)
        print("Selection",n,"polygon",poly,"quadrants",q.counts)
        try capture("quadrant",in:dir)
        m.undo(); try await waitUntilReady()
        try await press("3",20)
        guard m.region == 3 else {throw Failure("Region shortcut")}
        try await click((corner.x+far.x)/2,(corner.y+far.y)/2)
        if q.counts[2] > 0 {
            let hits = try await nameGate()
            guard hits == q.counts[2], m.project.activeGates.last?.region == "Q3",
                  m.project.activeGates.last?.quadrantGroup == nil else {throw Failure("Single quadrant")}
            m.undo(); try await waitUntilReady()
        } else {m.clearDraft()}
        m.choose(focus:"All")
        try await waitUntilReady()
        let rootPlot = try plotRect()
        let x = rootPlot.minX + rootPlot.width*0.1, y = rootPlot.minY + rootPlot.height*0.27
        let dx = rootPlot.width*0.42, dy = rootPlot.height*0.62
        let original = m.project.activeGates.first?.bounds
        try await drag(x+dx,y+dy,to:x+dx-48,y+dy-35)
        guard let resized = m.sample?.stats.last?.count, resized < n, m.gateNaming == nil,
              m.project.activeGates.first?.bounds?.first == original?.first else { throw Failure("Saved corner resize") }
        m.undo(); try await waitUntilReady()
        guard m.sample?.stats.last?.count == n else { throw Failure("Restore corner") }
        try await press("e",14)
        try await drag(x,y,to:x+dx,y+dy,overlap:true)
        let ellipse = try await nameGate()
        guard ellipse > 0, ellipse < n else { throw Failure("Ellipse") }
        try capture("ellipse",in:dir)
        let savedState = m.project
        m.switchLanguage(.chinese)
        try await waitUntilReady()
        try capture("chinese",in:dir)
        guard m.project == savedState, m.frame?.count == ellipse, NSApp.mainMenu?.items[1].submenu?.title == "文件" else {
            throw Failure("Language toggle")
        }
        m.undo(); try await waitUntilReady()
        try await press("l",37)
        mouse(.leftMouseDown,x,y,overlap:true)
        for pt in [(x+dx,y), (x+dx,y+dy), (x,y+dy)] {
            try await Task.sleep(nanoseconds:50_000_000)
            mouse(.leftMouseDragged,pt.0,pt.1)
        }
        mouse(.leftMouseUp,x,y+dy)
        try await waitUntilReady()
        guard try await nameGate(captureIn:dir) == n else { throw Failure("Freehand outline and rectangle disagree") }
        m.undo(); try await waitUntilReady()
        // Use a long freehand path. Measure before the settling delays in waitUntilReady.
        for i in 0..<150 {
            let angle = Double(i) * 2 * Double.pi / 150
            mouse(i == 0 ? .leftMouseDown : .leftMouseDragged,
                  rootPlot.midX + rootPlot.width * 0.40 * cos(angle),
                  rootPlot.midY + rootPlot.height * 0.40 * sin(angle),overlap:true)
        }
        let held = DispatchSemaphore(value:0)
        m.bridge.queue.async { _ = held.wait(timeout:.now()+5) }
        let released = ProcessInfo.processInfo.systemUptime
        mouse(.leftMouseUp,rootPlot.midX + rootPlot.width * 0.40,rootPlot.midY)
        guard let lasso = m.gateNaming, lasso.pending, lasso.gate.kind == "lasso",
              (lasso.gate.vertices?.count ?? 0) >= 140 else {throw Failure("Immediate lasso editor")}
        let field = try await waitForGateField(lasso)
        print("Long lasso vertices",lasso.gate.vertices!.count,"release to focused input ms",
              (ProcessInfo.processInfo.systemUptime - released)*1000)
        field.insertText("单细胞 A",replacementRange:field.selectedRange())
        try await Task.sleep(nanoseconds:50_000_000)
        guard lasso.pending else { throw Failure("Expected delayed counts") }
        try capture("gate-pending",in:dir)
        held.signal()
        try await waitUntilReady()
        guard m.gateNaming === lasso, !lasso.pending, lasso.count(0) == m.frame?.count,
              window.firstResponder === field, field.string == "单细胞 A" else {
            throw Failure("Late counts disturbed the active editor")
        }
        try capture("gate-ready",in:dir)
        try sendGateReturn()
        try await waitUntilReady()
        guard m.project.focus == "单细胞 A" else {throw Failure("Name after count")}
        m.undo(); try await waitUntilReady()
        try await verifyEarlyGateName(initial)
        try await press("x",7)
        try await drag(x,y,to:x+dx,y,overlap:true)
        let horizontal = try await nameGate()
        guard horizontal >= n else { throw Failure("X interval") }
        m.undo(); try await waitUntilReady()
        try await press("y",16)
        try await drag(x,y,to:x,y+dy,overlap:true)
        let vertical = try await nameGate()
        guard vertical >= n else { throw Failure("Y interval") }
        print("Ellipse",ellipse,"lasso",n,"X",horizontal,"Y",vertical)
        m.showParent(); try await waitUntilReady()
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        try capture("small",in: dir)
        m.switchLanguage(.english)
        try await waitUntilReady()
        guard NSApp.mainMenu?.items[1].submenu?.title == "File", m.sample?.stats.last?.count == vertical else { throw Failure("Toggle back") }
        try capture("small-en",in:dir)
        let compact = try plotRect()
        let interval = m.project.activeGates.last
        window.setContentSize(NSSize(width:w,height:645))
        try await waitUntilReady()
        let wide = try plotRect()
        guard compact.width == wide.width, m.project.activeGates.last == interval, m.sample?.stats.last?.count == vertical else {
            throw Failure("Changing only window width stretched the gate")
        }
        m.undo(); try await waitUntilReady()
        try await verifyParent(dir,title:title,size:NSSize(width:w,height:h),n:n,root:initial)
    }
    private func verifyParent(_ dir: URL, title: String, size: CGSize, n: Int, root: Frame) async throws {
        let m = workspace
        window.setContentSize(size)
        m.pickTool(.rectangle)
        m.choose(focus:"Test gate")
        try await waitUntilReady()
        m.setDensity(true)
        try await waitUntilReady()
        let signals = root.channels.filter { $0.role == "signal" }
        guard signals.count >= 2 else { throw Failure("Use a sample with two signal channels") }
        m.setAxis(true,signals[1].name)
        try await waitUntilReady()
        m.setAxis(false,signals[0].name)
        try await waitUntilReady()
        guard let preview = m.parentPreview, preview.source.focus == "All",
              preview.source.x == root.x, preview.source.y == root.y,
              preview.count == root.count, m.frame?.count == n else { throw Failure("Parent changed with child axes") }
        m.savedURL = dir.appendingPathComponent(title+" · Demo.cytorhytm")
        guard m.save() else { throw Failure("Saving child") }
        try await waitUntilReady()
        try capture("channels",in:dir)
        m.switchLanguage(.chinese)
        try await waitUntilReady()
        try capture("channels-zh",in:dir)
        m.switchLanguage(.english)
        let child = try plotRect()
        try await drag(child.minX+child.width*0.10,child.minY+child.height*0.18,
                       to:child.minX+child.width*0.80,child.minY+child.height*0.88)
        guard m.gateNaming?.available("TEST GATE",region:0) == false else {throw Failure("Duplicate name")}
        let second = try await nameGate("Nested")
        guard second > 0 else { throw Failure("Nested selection") }
        guard m.parentPreview?.source.focus == "Test gate", m.parentPreview?.count == n,
              m.parentPreview?.source.x == signals[1].name, m.frame?.count == second else {
            throw Failure("Wrong direct parent")
        }
        window.setContentSize(NSSize(width:1040,height:size.height))
        try await waitUntilReady()
        let narrow = try plotRect()
        try capture("nested",in:dir)
        try await click(narrow.maxX+70,narrow.minY+225)
        guard m.project.focus == "Test gate", m.frame?.count == n else { throw Failure("Parent thumbnail click") }
        window.setContentSize(NSSize(width:1040,height:645))
        try await waitUntilReady()
        let small = try plotRect()
        try capture("parent-small",in:dir)
        try await click(small.maxX+70,small.minY+70)
        guard m.project.focus == "All", m.parentPreview == nil, m.frame?.points == root.points,
              m.project.x == root.x, m.project.y == root.y else { throw Failure("Returning to the original plane") }
        print("Parent axes, two levels, resize and click-through OK")
        window.setContentSize(size)
        try await waitUntilReady()
        let r = try plotRect()
        let cx = r.minX + r.width*0.31, cy = r.minY + r.height*0.58
        let original = m.project.activeGates, stats = m.sample!.stats
        mouse(.mouseMoved,cx,cy)
        try await waitUntilReady()
        try capture("hover",in:dir)
        try await drag(cx,cy,to:cx+45,cy,checkMove:true)
        print("Saved drag ms",m.lastJobMS,stats.map{$0.count},m.sample!.stats.map{$0.count})
        guard m.project.activeGates.first != original.first, m.project.activeGates.last == original.last,
              m.sample?.stats.last?.count != stats.last?.count else { throw Failure("Move saved gate and update descendants") }
        m.undo()
        try await waitUntilReady()
        guard m.project.activeGates == original, m.sample?.stats == stats else {throw Failure("Restore saved gate")}
        mouse(.leftMouseDown,cx,cy,clicks:2)
        mouse(.leftMouseUp,cx,cy,clicks:2)
        try await waitUntilReady()
        guard m.project.focus == "Test gate", m.frame?.count == n else {throw Failure("Double-click to enter")}
        m.setAxis(false,signals[0].name)
        try await waitUntilReady()
        var times = [Double]()
        for i in [1,0,1,0,1,0,1] {
            m.setAxis(true,i == 0 ? root.x : signals[i].name)
            try await waitUntilReady()
            times.append(m.lastJobMS)
        }
        print("Axis switch ms",times)
        let axis = m.project.x
        m.showHistogram()
        try await waitUntilReady()
        m.setFullRange(true); try await waitUntilReady()
        try capture("histogram",in:dir)
        let hist = try plotRect()
        guard m.frame!.histogram.reduce(0,+) == n else {throw Failure("Histogram sum")}
        try await drag(hist.minX+hist.width*0.23,hist.midY,to:hist.minX+hist.width*0.88,hist.midY)
        let count = try await nameGate("Interval")
        guard count > 0, m.project.focus == "Interval", m.frame?.count == count,
              m.project.activeHistograms == ["Interval"] else {throw Failure("Histogram rename")}
        m.showParent()
        try await waitUntilReady()
        let members = m.sample!.stats
        m.configureAxis(axis,scale:"log10",limits:[1,10000])
        try await waitUntilReady()
        guard m.sample?.stats == members,m.frame!.histogram.reduce(0,+) < n else {throw Failure("Log display")}
        m.resizePlot(zoom:0.8,dots:1.4)
        try await waitUntilReady()
        try capture("log",in:dir)
        guard try plotRect().width < hist.width else {throw Failure("Plot size")}
        m.savedURL = dir.appendingPathComponent("hist-test.cytorhytm")
        guard m.save() else {throw Failure("Histogram save")}
        m.setDensity(true)
        try await waitUntilReady()
        let area = try plotRect()
        for isX in [true,false] {
            try await click(isX ? area.midX : area.minX-61, isX ? area.maxY+37 : area.midY)
            guard let popup = NSApp.windows.first(where:{ $0 != window && $0.isVisible && $0.firstResponder is NSTextView }),
                  let field = popup.firstResponder as? NSTextView else {throw Failure("Channel picker \(isX)")}
            let name = isX ? root.x : root.y
            field.insertText(name,replacementRange:NSRange(location:0,length:0))
            try await Task.sleep(nanoseconds:200_000_000)
            let enter = NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[],
                timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:popup.windowNumber,
                context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36)!
            popup.sendEvent(enter)
            try await waitUntilReady()
            guard (isX ? m.project.x : m.project.y) == name else {throw Failure("Channel search \(isX)")}
        }
        print("Both plot axis labels, search and Return OK")
        print("Saved drag, undo, double click, histogram, log and resize OK")
    }
    private func drag(_ x: CGFloat, _ y: CGFloat, to u: CGFloat, _ v: CGFloat, overlap: Bool = false, checkMove: Bool = false) async throws {
        mouse(.leftMouseDown,x,y,overlap:overlap)
        try await Task.sleep(nanoseconds:50_000_000)
        mouse(.leftMouseDragged,u,v)
        try await Task.sleep(nanoseconds:50_000_000)
        mouse(.leftMouseUp,u,v)
        let pending = workspace.pendingMove
        if checkMove {
            guard let pending, let original = workspace.project.activeGates.first(where:{$0.id == pending.id}),
                  original != pending, workspace.displayedGate(original) == pending else {
                throw Failure("Released gate snapped back before computation")
            }
        }
        try await waitUntilReady()
        if let pending {
            guard workspace.pendingMove == nil, workspace.project.activeGates.contains(pending) else {
                throw Failure("Released gate and committed geometry differ")
            }
        }
    }
}
