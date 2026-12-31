import SwiftUI

// Track moves within this editor directly. A native Table drag can turn into
// range selection before SwiftUI delivers a drop to the sidebar.
@MainActor final class SampleDropTargets {
    let views = NSHashTable<SampleDropTarget.Zone>.weakObjects()
    func group(at point:NSPoint, in window:NSWindow) -> String? {
        views.allObjects.first {
            $0.window === window && !$0.isHiddenOrHasHiddenAncestor &&
            $0.bounds.intersection($0.visibleRect).contains($0.convert(point,from:nil))
        }?.group
    }
}

struct SampleDropTarget:NSViewRepresentable {
    let targets:SampleDropTargets
    let group:String
    final class Zone:NSView {
        var group = ""
        override func hitTest(_ point:NSPoint) -> NSView? {nil}
    }
    func makeNSView(context:Context) -> Zone {
        let zone = Zone()
        targets.views.add(zone)
        return zone
    }
    func updateNSView(_ view:Zone,context:Context) {view.group = group}
}

struct SampleRowDrag:NSViewRepresentable {
    let targets:SampleDropTargets
    let samples:(Int)->[SampleDrag]
    let hover:(String?)->Void
    let drop:([SampleDrag],String)->Void

    func makeNSView(context:Context) -> Surface {Surface()}
    func updateNSView(_ view:Surface,context:Context) {view.config = self}
    static func dismantleNSView(_ view:Surface,coordinator:()) {view.detach()}

    final class Surface:NSView {
        var config:SampleRowDrag?
        private var monitor:Any?
        // Defer only an unmodified press on a sample. All header, range,
        // context menu and double-click events stay with the native table.
        private var down:NSEvent?
        private var items = [SampleDrag]()
        private let badge = NSTextField(labelWithString:"")
        override func hitTest(_ point:NSPoint) -> NSView? {nil}
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else {return}
            monitor = NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.leftMouseDragged,.leftMouseUp,.keyDown]) { [weak self] event in
                guard let self, event.window === self.window else {return event}
                return self.handle(event)
            }
        }
        func detach() {
            if let monitor {NSEvent.removeMonitor(monitor); self.monitor = nil}
            reset()
        }
        private func reset() {
            down = nil
            items = []
            badge.removeFromSuperview()
        }
        private func handle(_ event:NSEvent) -> NSEvent? {
            guard let config,let window,let root = window.contentView else {return event}
            if event.type == .keyDown {
                guard down != nil, event.keyCode == 53 else {return event}
                config.hover(nil)
                reset()
                return nil
            }
            let point = event.locationInWindow
            if event.type == .leftMouseDown {
                if down != nil {config.hover(nil); reset()}
                guard event.clickCount == 1, window.attachedSheet == nil,
                      event.modifierFlags.intersection([.control,.command,.shift]).isEmpty,
                      bounds.intersection(visibleRect).contains(convert(point,from:nil)) else {return event}
                var view = root.hitTest(root.superview?.convert(point,from:nil) ?? point)
                while let candidate = view, !(candidate is NSTableView) {view = candidate.superview}
                guard let table = view as? NSTableView else {return event}
                let row = table.row(at:table.convert(point,from:nil))
                guard row >= 0 else {return event}
                items = config.samples(row)
                guard !items.isEmpty else {return event}
                down = event
                return nil
            }
            guard let down else {return event}
            let start = down.locationInWindow
            let dragging = badge.superview != nil || hypot(point.x-start.x,point.y-start.y) >= 4
            let group = config.targets.group(at:point,in:window)
            if event.type == .leftMouseUp {
                let moved = items
                reset()
                if !dragging {
                    // NSTableView tracks the matching up event inside mouseDown.
                    NSApp.postEvent(event,atStart:true)
                    window.sendEvent(down)
                } else {
                    config.hover(nil)
                    if let group {config.drop(moved,group)}
                }
            } else if dragging {
                if badge.superview == nil {
                    badge.stringValue = "  \(items.count)  "
                    badge.font = .boldSystemFont(ofSize:14)
                    badge.textColor = .white
                    badge.wantsLayer = true
                    badge.layer?.backgroundColor = NSColor(Theme.green).cgColor
                    badge.layer?.cornerRadius = 8
                    badge.sizeToFit()
                    root.addSubview(badge)
                }
                let p = root.convert(point,from:nil)
                badge.setFrameOrigin(NSPoint(x:p.x+12,y:p.y+12))
                config.hover(group)
            }
            return nil
        }
    }
}
