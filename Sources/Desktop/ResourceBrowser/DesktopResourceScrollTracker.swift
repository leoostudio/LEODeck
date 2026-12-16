import AppKit
import SwiftUI

struct DesktopResourceRowIdentity: NSViewRepresentable {
    let id: DesktopResourceRow.ID

    final class Marker: NSView {
        var rowID: DesktopResourceRow.ID?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ view: Marker, context: Context) { view.rowID = id }

    static func rowID(in view: NSView) -> DesktopResourceRow.ID? {
        if let marker = view as? Marker { return marker.rowID }
        for child in view.subviews {
            if let id = rowID(in: child) { return id }
        }
        return nil
    }
}

struct DesktopResourceScrollTracker: NSViewRepresentable {
    let offset: Double?
    let ready: Bool
    let canClampOffset: Bool
    var findsNearbyTable = true
    let save: (Double) -> Void

    func makeNSView(context: Context) -> Probe { Probe(offset: offset) }

    func updateNSView(_ probe: Probe, context: Context) {
        probe.ready = ready
        probe.canClampOffset = canClampOffset
        probe.findsNearbyTable = findsNearbyTable
        probe.save = save
        probe.scheduleRestore()
    }

    final class Probe: NSView {
        var ready = false
        var canClampOffset = true
        var findsNearbyTable = true
        var save: ((Double) -> Void)?
        private var pendingOffset: Double?
        private weak var scrollView: NSScrollView?
        private var scheduled = false

        init(offset: Double?) {
            pendingOffset = offset
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                NotificationCenter.default.removeObserver(self)
                scrollView = nil
            } else { scheduleRestore() }
        }

        override func layout() {
            super.layout()
            if scrollView == nil || pendingOffset != nil { scheduleRestore() }
        }

        func scheduleRestore() {
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scheduled = false
                attachAndRestore()
            }
        }

        private func attachAndRestore() {
            guard window != nil,
                  let target = enclosingScrollView ?? (findsNearbyTable ? nearbyTableScrollView() : nil) else { return }
            if target !== scrollView {
                NotificationCenter.default.removeObserver(self)
                scrollView = target
                target.contentView.postsBoundsChangedNotifications = true
                NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged),
                    name: NSView.boundsDidChangeNotification, object: target.contentView)
                NotificationCenter.default.addObserver(self, selector: #selector(userStartedScrolling),
                    name: NSScrollView.willStartLiveScrollNotification, object: target)
            }
            guard ready, let offset = pendingOffset, let document = target.documentView, document.bounds.height > 0 else { return }
            let clip = target.contentView
            var bounds = clip.bounds
            bounds.origin.y = offset
            let available = clip.constrainBoundsRect(bounds).origin
            guard canClampOffset || available.y >= offset else { return }
            clip.scroll(to: available)
            target.reflectScrolledClipView(clip)
            pendingOffset = nil
            save?(clip.bounds.origin.y)
        }

        @objc private func boundsChanged(_ notification: Notification) {
            if ready, pendingOffset == nil, let scrollView { save?(scrollView.contentView.bounds.origin.y) }
        }

        @objc private func userStartedScrolling(_ notification: Notification) { pendingOffset = nil }

        private func nearbyTableScrollView() -> NSScrollView? {
            func find(in view: NSView) -> NSScrollView? {
                if let candidate = view as? NSScrollView, candidate.documentView is NSTableView { return candidate }
                for child in view.subviews {
                    if let candidate = find(in: child) { return candidate }
                }
                return nil
            }
            var ancestor = superview
            for _ in 0..<5 {
                guard let view = ancestor else { break }
                if let candidate = find(in: view) { return candidate }
                ancestor = view.superview
            }
            return nil
        }
    }
}
