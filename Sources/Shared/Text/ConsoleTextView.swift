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
    var consolePressed: (() -> Void)? = nil
    var selectionChanged: ((Selection?) -> Void)? = nil
    var citationID: UUID? = nil
    var citationRanges: [NSRange] = []
    var logSearchID: UUID? = nil
    var logHits: [PodLogDisplayBuffer.Hit] = []
    var focusedHit: NSRange? = nil
    var logPosition: PodLogBufferPosition? = nil
    var restoreScrollOrigin: CGPoint? = nil
    var saveScrollOrigin: ((CGPoint) -> Void)? = nil
    var openLogPod: ((String) -> Void)? = nil
    struct SelectionCommand {
        let title: String
        let perform: (Selection) -> Void
    }
    var selectionCommands: [SelectionCommand] = []
    var scrolledAway: (() -> Void)?
    @Environment(\.colorScheme) private var scheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    private final class OutputView: NSTextView {
        var onPress: (() -> Void)?

        override func mouseDown(with event: NSEvent) {
            // TextKit tracks the mouse itself, even if the selection never changes.
            onPress?()
            super.mouseDown(with: event)
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.identifier = scrollIdentifier.map(NSUserInterfaceItemIdentifier.init(rawValue:))
        let textView = OutputView(frame: scroll.contentView.bounds)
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
        guard let view = scroll.documentView as? OutputView else { return }
        view.onPress = consolePressed
        let coordinator = context.coordinator
        coordinator.scrolledAway = scrolledAway
        coordinator.selectionChanged = selectionChanged
        coordinator.saveScrollOrigin = saveScrollOrigin
        coordinator.openLogPod = openLogPod
        coordinator.selectionCommands = selectionCommands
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

        let searchChanged = coordinator.search != search || coordinator.logSearchID != logSearchID
        let focusChanged = coordinator.focusedHit != focusedHit
        let foundFirstHit = coordinator.focusedHit == nil && focusedHit != nil
        let citationChanged = coordinator.citationID != citationID
        let previous = coordinator.text
        let source = text as NSString
        let changed = coordinator.logPosition != logPosition || !source.isEqual(to: previous)
        let colorsChanged = coordinator.colorMode != colorMode || (colorMode != .plain && coordinator.scheme != scheme)
        var highlightStart = 0
        if changed || colorsChanged {
            let oldLength = (previous as NSString).length
            let edit = changed ? logEdit(from: coordinator.logPosition, oldLength: oldLength, newLength: source.length) : nil
            let appending = edit == nil && changed && !previous.isEmpty
                && source.range(of: previous, options: [.literal, .anchored]).location == 0
            let origin = scroll.contentView.bounds.origin
            let keepScrollPosition = changed && !followsTail && !searchChanged && !citationChanged
                && coordinator.jump == jump && coordinator.nextMatch == nextMatch
            let anchor = edit.flatMap { edit in
                edit.removed > 0 && keepScrollPosition ? scrollAnchor(in: view, origin: origin, keeping: edit.kept) : nil
            }
            let selection = edit.flatMap { retainedSelection(view.selectedRanges, in: $0.kept) }
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.labelColor
            ]
            if let storage = view.textStorage {
                // Separate the deletion so TextKit keeps temporary highlights in the retained text.
                if let edit, edit.removed > 0 { storage.deleteCharacters(in: NSRange(location: 0, length: edit.removed)) }
                storage.beginEditing()
                if let edit {
                    storage.replaceCharacters(in: NSRange(location: edit.kept.length, length: oldLength - NSMaxRange(edit.kept)),
                                              with: NSAttributedString(string: source.substring(from: edit.kept.length), attributes: attributes))
                } else if appending {
                    storage.append(NSAttributedString(string: source.substring(from: oldLength), attributes: attributes))
                } else if changed {
                    storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
                }
                if colorsChanged || colorMode != .plain || openLogPod != nil {
                    var boundary = 0
                    if !colorsChanged {
                        boundary = edit?.kept.length ?? 0
                        if appending && oldLength < source.length {
                            boundary = source.lineRange(for: NSRange(location: oldLength, length: 0)).location
                        }
                    }
                    colorLogs(source, storage: storage, from: boundary)
                    if openLogPod != nil {
                        // Only link the collector's source prefix, never a substring in the message.
                        let range = NSRange(location: boundary, length: source.length - boundary)
                        Self.podPrefix.enumerateMatches(in: text, range: range) { match, _, _ in
                            guard let pod = match?.range(at: 1) else { return }
                            storage.addAttribute(.link, value: source.substring(with: pod), range: pod)
                        }
                    }
                }
                storage.endEditing()
            }
            if let selection, view.selectedRanges != selection { view.selectedRanges = selection }
            if let anchor, let edit {
                restore(anchor, in: view, scroll: scroll, removed: edit.removed)
            } else if keepScrollPosition && !appending {
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
            if let edit {
                if coordinator.match.location >= edit.removed && NSMaxRange(coordinator.match) <= NSMaxRange(edit.kept) {
                    coordinator.match.location -= edit.removed
                } else {
                    coordinator.match = NSRange(location: 0, length: 0)
                }
                if !searchChanged && coordinator.citationRanges.isEmpty && citationRanges.isEmpty && !search.contains(where: \.isNewline) {
                    highlightStart = edit.kept.length
                }
            }
            coordinator.text = text
            coordinator.logPosition = logPosition
            coordinator.colorMode = colorMode
            coordinator.scheme = scheme
        }
        if changed || searchChanged || focusChanged || coordinator.citationRanges != citationRanges {
            if coordinator.logSearchID != nil || logSearchID != nil || !coordinator.search.isEmpty || !search.isEmpty
                || !coordinator.citationRanges.isEmpty || !citationRanges.isEmpty {
                if coordinator.nextMatch != nextMatch || focusChanged && !changed { highlightStart = 0 }
                highlight(search, in: view, from: highlightStart)
            }
            coordinator.logSearchID = logSearchID
            coordinator.focusedHit = focusedHit
            coordinator.search = search
            coordinator.citationRanges = citationRanges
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
        } else if searchChanged || coordinator.nextMatch != nextMatch || foundFirstHit {
            coordinator.nextMatch = nextMatch
            if let focusedHit {
                view.scrollRangeToVisible(focusedHit)
            } else {
                coordinator.match = find(search, in: view, from: searchChanged ? 0 : NSMaxRange(coordinator.match))
            }
        } else if changed && followsTail {
            view.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0))
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        (scroll.documentView as? OutputView)?.onPress = nil
        coordinator.saveScrollOrigin?(scroll.contentView.bounds.origin)
    }

    private func logEdit(from previous: PodLogBufferPosition?, oldLength: Int, newLength: Int) -> (removed: Int, kept: NSRange)? {
        guard let previous, let logPosition, previous.id == logPosition.id, previous.completeLength <= oldLength else { return nil }
        let removed = logPosition.start - previous.start
        let kept = previous.completeLength - removed
        guard removed >= 0, kept > 0, kept <= logPosition.completeLength, kept <= newLength else { return nil }
        return (removed, NSRange(location: removed, length: kept))
    }

    private func retainedSelection(_ ranges: [NSValue], in retained: NSRange) -> [NSValue]? {
        guard ranges.contains(where: { $0.rangeValue.length > 0 }) else { return nil }
        let kept = ranges.compactMap { selected -> NSValue? in
            let overlap = NSIntersectionRange(selected.rangeValue, retained)
            guard overlap.length > 0 else { return nil }
            return NSValue(range: NSRange(location: overlap.location - retained.location, length: overlap.length))
        }
        return kept.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : kept
    }

    private struct ScrollAnchor {
        let character: Int
        let offset: CGFloat
        let x: CGFloat
    }

    private func scrollAnchor(in view: NSTextView, origin: NSPoint, keeping range: NSRange) -> ScrollAnchor? {
        guard let layout = view.layoutManager, let container = view.textContainer else { return nil }
        let y = origin.y - view.textContainerOrigin.y
        let glyph = layout.glyphIndex(for: NSPoint(x: 0, y: max(0, y)), in: container)
        guard glyph < layout.numberOfGlyphs else { return nil }
        let character = layout.characterIndexForGlyph(at: glyph)
        guard character < NSMaxRange(range) else { return nil }
        if character < range.location { return .init(character: range.location, offset: 0, x: origin.x) }
        let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        return .init(character: character, offset: y - rect.minY, x: origin.x)
    }

    private func restore(_ anchor: ScrollAnchor, in view: NSTextView, scroll: NSScrollView, removed: Int) {
        guard let layout = view.layoutManager else { return }
        let character = anchor.character - removed
        layout.ensureLayout(forCharacterRange: NSRange(location: character, length: 1))
        let glyph = layout.glyphIndexForCharacter(at: character)
        let rect = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
        let clip = scroll.contentView
        let destination = CGRect(x: anchor.x, y: rect.minY + view.textContainerOrigin.y + anchor.offset,
                                 width: clip.bounds.width, height: clip.bounds.height)
        clip.scroll(to: clip.constrainBoundsRect(destination).origin)
        scroll.reflectScrolledClipView(clip)
    }

    private static let podPrefix = try! NSRegularExpression(
        pattern: #"(?:\A|(?<=\n))\[(?:#[0-9]+ )?([a-z0-9.-]+)/[a-z0-9.-]+\] "#)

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

    private func highlight(_ search: String, in view: NSTextView, from start: Int) {
        guard let layout = view.layoutManager else { return }
        let source = view.string as NSString
        let start = min(start, source.length)
        layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: start, length: source.length - start))
        if let focusedHit {
            let tint = NSColor.selectedContentBackgroundColor.withAlphaComponent(0.26)
            for hit in logHits where hit.range.location >= start && hit.range.length > 0 {
                layout.addTemporaryAttribute(.backgroundColor, value: tint, forCharacterRange: hit.range)
            }
            if focusedHit.length > 0 {
                layout.addTemporaryAttribute(.backgroundColor, value: NSColor.systemOrange.withAlphaComponent(0.55),
                                             forCharacterRange: focusedHit)
            }
        }
        if !search.isEmpty {
            var offset = start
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
        var logPosition: PodLogBufferPosition?
        var colorMode = PodLogColorMode.plain
        var scheme: ColorScheme?
        var search = ""
        var logSearchID: UUID?
        var focusedHit: NSRange?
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
        var openLogPod: ((String) -> Void)?
        var observer: NSObjectProtocol?
        var selectionCommands: [SelectionCommand] = []

        private final class SelectionAction {
            let run: () -> Void
            init(_ run: @escaping () -> Void) { self.run = run }
        }

        @objc private func performSelection(_ sender: NSMenuItem) {
            (sender.representedObject as? SelectionAction)?.run()
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            let range = view.selectedRange()
            guard !selectionCommands.isEmpty, range.length > 0,
                  let selected = Range(range, in: view.string) else { return menu }
            let selection = Selection(text: String(view.string[selected]), range: range)
            menu.insertItem(.separator(), at: 0)
            for command in selectionCommands.reversed() {
                let item = NSMenuItem(title: command.title, action: #selector(performSelection(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = SelectionAction { [weak view] in
                    guard let view, view.selectedRange() == range, let current = Range(range, in: view.string),
                          view.string[current] == selection.text else { return }
                    command.perform(selection)
                }
                menu.insertItem(item, at: 0)
            }
            return menu
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let openLogPod else { return false }
            if let pod = link as? String { openLogPod(pod) }
            return true
        }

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
