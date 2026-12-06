import AppKit
import SwiftUI

/// AppKit keeps large buffers selectable and avoids recreating SwiftUI text layout on each read.
struct ConsoleTextView: NSViewRepresentable {
    struct Selection {
        let text: String
        let range: NSRange
    }

    let text: String
    let search: String
    var wraps = false
    var followsTail = false
    var jump = 0
    var nextMatch = 0
    var colorMode = PodLogColorMode.plain
    var scrollIdentifier: String? = nil
    var selectionChanged: ((Selection?) -> Void)? = nil
    var citationID: UUID? = nil
    var citationRanges: [NSRange] = []
    var restoreScrollOrigin: CGPoint? = nil
    var saveScrollOrigin: ((CGPoint) -> Void)? = nil
    var scrolledAway: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.identifier = scrollIdentifier.map(NSUserInterfaceItemIdentifier.init(rawValue:))
        let textView = NSTextView(frame: scroll.contentView.bounds)
        textView.autoresizingMask = [.width]
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.isRichText = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 6, height: 7)
        textView.setAccessibilityLabel(studioText("命令输出"))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = textView

        let coordinator = context.coordinator
        textView.delegate = coordinator
        coordinator.observer = NotificationCenter.default.addObserver(
            forName: NSScrollView.didLiveScrollNotification, object: scroll, queue: .main
        ) { [weak coordinator, weak scroll] _ in
            guard let scroll, let document = scroll.documentView,
                  scroll.documentVisibleRect.maxY < document.bounds.maxY - 20 else { return }
            coordinator?.scrolledAway?()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.scrolledAway = scrolledAway
        coordinator.selectionChanged = selectionChanged
        coordinator.saveScrollOrigin = saveScrollOrigin
        let firstUpdate = !coordinator.initialized
        coordinator.initialized = true
        if coordinator.wraps != wraps {
            coordinator.wraps = wraps
            scroll.hasHorizontalScroller = !wraps
            view.isHorizontallyResizable = !wraps
            view.textContainer?.widthTracksTextView = wraps
            view.textContainer?.containerSize = NSSize(width: wraps ? max(1, scroll.contentSize.width - 12) : CGFloat.greatestFiniteMagnitude,
                                                       height: CGFloat.greatestFiniteMagnitude)
            if wraps { view.setFrameSize(NSSize(width: scroll.contentSize.width, height: view.frame.height)) }
        }

        let changed = coordinator.text != text
        let colorsChanged = coordinator.colorMode != colorMode || (colorMode != .plain && coordinator.scheme != scheme)
        if changed || colorsChanged {
            let previous = coordinator.text
            let source = text as NSString
            let oldLength = (previous as NSString).length
            let appending = changed && !previous.isEmpty && text.hasPrefix(previous)
            let origin = scroll.contentView.bounds.origin
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.labelColor
            ]
            if let storage = view.textStorage {
                storage.beginEditing()
                if appending {
                    storage.append(NSAttributedString(string: source.substring(from: oldLength), attributes: attributes))
                } else if changed {
                    storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
                }
                if colorsChanged || colorMode != .plain {
                    let boundary = appending && !colorsChanged && oldLength < source.length
                        ? source.lineRange(for: NSRange(location: oldLength, length: 0)).location : 0
                    colorLogs(source, storage: storage, from: boundary)
                }
                storage.endEditing()
            }
            if changed && !appending && !followsTail && coordinator.jump == jump {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            coordinator.text = text
            coordinator.colorMode = colorMode
            coordinator.scheme = scheme
        }
        let searchChanged = coordinator.search != search
        let citationChanged = coordinator.citationID != citationID
        if changed || searchChanged || coordinator.citationRanges != citationRanges {
            coordinator.search = search
            coordinator.citationRanges = citationRanges
            highlight(search, in: view)
        }
        coordinator.citationID = citationID
        if firstUpdate, let origin = restoreScrollOrigin, !followsTail {
            coordinator.nextMatch = nextMatch
            coordinator.jump = jump
            DispatchQueue.main.async { [weak scroll, weak view, weak coordinator] in
                guard let scroll, let view, let coordinator, scroll.superview != nil,
                      coordinator.jump == jump, coordinator.nextMatch == nextMatch,
                      coordinator.search == search, coordinator.citationID == citationID,
                      let container = view.textContainer else { return }
                scroll.layoutSubtreeIfNeeded()
                view.layoutManager?.ensureLayout(for: container)
                let clip = scroll.contentView
                let destination = clip.constrainBoundsRect(CGRect(origin: origin, size: clip.bounds.size)).origin
                clip.scroll(to: destination)
                scroll.reflectScrolledClipView(clip)
            }
        } else if citationChanged, let first = citationRanges.first {
            view.scrollRangeToVisible(NSRange(location: first.location, length: 0))
        } else if coordinator.jump != jump {
            coordinator.jump = jump
            view.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0))
        } else if searchChanged || coordinator.nextMatch != nextMatch {
            coordinator.nextMatch = nextMatch
            coordinator.match = find(search, in: view, from: searchChanged ? 0 : NSMaxRange(coordinator.match))
        } else if changed && followsTail {
            view.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0))
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.saveScrollOrigin?(scroll.contentView.bounds.origin)
    }

    private func colorLogs(_ source: NSString, storage: NSTextStorage, from start: Int) {
        let range = NSRange(location: start, length: source.length - start)
        guard range.length > 0 else { return }
        storage.addAttribute(.foregroundColor, value: NSColor.labelColor, range: range)
        guard colorMode != .plain else { return }
        let colors: [PodLogLevel: NSColor] = Dictionary(uniqueKeysWithValues: PodLogLevel.allCases.compactMap { level in
            level.textColor(in: scheme, mode: colorMode).map { (level, $0) }
        })
        var offset = start
        while offset < source.length {
            var end = offset
            var contentsEnd = offset
            source.getLineStart(nil, end: &end, contentsEnd: &contentsEnd,
                                for: NSRange(location: offset, length: 0))
            let line = source.substring(with: NSRange(location: offset, length: contentsEnd - offset))
            if let style = PodLogStyle.parse(line as NSString, needsMarker: colorMode == .level),
               let color = colors[style.level] {
                let portion = colorMode == .level ? style.marker : style.message
                if portion.length > 0 {
                    storage.addAttribute(.foregroundColor, value: color,
                                         range: NSRange(location: offset + portion.location, length: portion.length))
                }
            }
            offset = end
        }
    }

    private func find(_ search: String, in view: NSTextView, from start: Int) -> NSRange {
        guard !search.isEmpty else { return NSRange(location: 0, length: 0) }
        let source = view.string as NSString
        let offset = min(start, source.length)
        let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var match = source.range(of: search, options: options, range: NSRange(location: offset, length: source.length - offset))
        if match.location == NSNotFound { match = source.range(of: search, options: options) }
        guard match.location != NSNotFound else { return NSRange(location: 0, length: 0) }
        view.scrollRangeToVisible(match)
        return match
    }

    private func highlight(_ search: String, in view: NSTextView) {
        guard let layout = view.layoutManager else { return }
        let source = view.string as NSString
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: source.length))
        if !search.isEmpty {
            var offset = 0
            while offset < source.length {
                let match = source.range(of: search, options: [.caseInsensitive, .diacriticInsensitive],
                                         range: NSRange(location: offset, length: source.length - offset))
                guard match.location != NSNotFound else { break }
                layout.addTemporaryAttribute(.backgroundColor, value: NSColor.selectedContentBackgroundColor.withAlphaComponent(0.32),
                                             forCharacterRange: match)
                offset = NSMaxRange(match)
            }
        }
        for range in citationRanges where NSMaxRange(range) <= source.length {
            layout.addTemporaryAttribute(.backgroundColor, value: NSColor.systemOrange.withAlphaComponent(0.28),
                                         forCharacterRange: range)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text = ""
        var colorMode = PodLogColorMode.plain
        var scheme: ColorScheme?
        var search = ""
        var wraps: Bool?
        var jump = 0
        var nextMatch = 0
        var match = NSRange(location: 0, length: 0)
        var citationID: UUID?
        var citationRanges: [NSRange] = []
        var initialized = false
        var saveScrollOrigin: ((CGPoint) -> Void)?
        var scrolledAway: (() -> Void)?
        var selectionChanged: ((Selection?) -> Void)?
        var observer: NSObjectProtocol?

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let selectionChanged else { return }
            let range = view.selectedRange()
            let text = view.string as NSString
            let selected = range.length > 0 && NSMaxRange(range) <= text.length
                ? Selection(text: text.substring(with: range), range: range) : nil
            DispatchQueue.main.async { selectionChanged(selected) }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

extension PodLogLevel {
    func textColor(in scheme: ColorScheme, mode: PodLogColorMode) -> NSColor? {
        guard mode != .plain else { return nil }
        let palette = WorkbenchPalette(scheme: scheme)
        switch self {
        case .quiet: return NSColor(palette.muted)
        case .normal: return mode == .level ? NSColor(palette.reference) : nil
        case .warning: return NSColor(palette.warning)
        case .error: return NSColor(palette.critical)
        }
    }
}
