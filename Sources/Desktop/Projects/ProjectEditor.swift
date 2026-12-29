import AppKit
import SwiftUI

/// Project-only additions to the shared TextKit editor. Resource and configuration
/// editors continue to use the regular YAMLCodeEditor without this configuration.
struct ProjectEditor: View {
    @Binding var text: String
    let path: String
    let baseline: String
    let session: YAMLEditorSession
    let issues: [ProjectIssue]
    let suggestions: (String, Int, Bool) -> [ProjectSuggestion]
    let cursor: (YAMLPosition) -> Void

    var body: some View {
        YAMLCodeEditor(text: $text, editable: true, label: path, baseline: baseline, session: session,
                       project: ProjectEditorConfiguration(path: path, issues: issues, suggestions: suggestions, cursor: cursor))
            .id(ObjectIdentifier(session))
    }
}

struct ProjectEditorConfiguration {
    let path: String
    let issues: [ProjectIssue]
    let suggestions: (String, Int, Bool) -> [ProjectSuggestion]
    let cursor: (YAMLPosition) -> Void
    var find: () -> Void = {}
    var cancelFind: () -> Bool = { false }
    var wrap: () -> Void = {}
}

extension YAMLEditorSession {
    var projectSelection: NSRange? { pendingProjectSelection ?? view?.selectedRange() }
    var projectWraps: Bool { wraps }

    func projectFind() { view?.project?.find() }
    func projectWrap() { view?.project?.configuration.wrap() }
    func projectComplete() { view?.project?.complete(manual: true) }
    func projectCancel() -> Bool { view?.project?.cancel() ?? false }

    func projectReveal(_ range: NSRange) {
        guard let view, view.project != nil, view.delegate != nil else {
            pendingProjectSelection = range
            return
        }
        pendingProjectSelection = nil
        guard range.isValid(in: view.textStorage?.length ?? 0) else { return }
        view.window?.makeFirstResponder(view)
        view.setSelectedRange(range)
        view.scrollRangeToVisible(range)
    }
}

private extension NSRange {
    func isValid(in length: Int) -> Bool {
        location >= 0 && location <= length && self.length >= 0 && self.length <= length - location
    }
}

private extension ProjectIssue.Severity {
    var color: NSColor {
        switch self {
        case .error: .systemRed
        case .warning: .systemOrange
        case .info: .systemBlue
        }
    }
    var symbol: String {
        switch self {
        case .error: "xmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .info: "info.circle.fill"
        }
    }
}

@MainActor
final class ProjectEditing: NSObject {
    private weak var view: CodeTextView?
    private(set) var configuration: ProjectEditorConfiguration
    private(set) var revision = 0
    private var source: NSString = ""
    private var lines = YAMLSourceLines("")
    var tokens: [YAMLSyntax.Token] = []
    private var byLine: [Int: [ProjectIssue]] = [:]
    private var cursorLine = 1
    private var cursorRequest = 0
    private let folds = ProjectFolds()
    private var placeholders: [NSRange] = []
    private var placeholderIndex = 0
    private var snippetEnd = 0
    private var closers: [Int: String] = [:]
    private var host: NSHostingView<ProjectPalette>?
    private var candidates: [ProjectSuggestion] = []
    private var selected: Int?
    private var problem: ProjectIssue?
    private var presentationRange: NSRange?
    private var positionInProgress = false
    private var completionTask: Task<Void, Never>?

    init(_ view: CodeTextView, configuration: ProjectEditorConfiguration) {
        self.view = view
        self.configuration = configuration
        super.init()
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = 20
        style.maximumLineHeight = 20
        view.defaultParagraphStyle = style
        view.typingAttributes[.paragraphStyle] = style
        if let storage = view.textStorage, storage.length > 0 {
            storage.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: storage.length))
        }
        view.layoutManager?.delegate = folds
        view.setAccessibilityIdentifier("projectSourceEditor")
    }

    func detach() {
        dismiss()
        expandAll()
        view?.layoutManager?.delegate = nil
        view = nil
    }

    func update(_ newValue: ProjectEditorConfiguration) {
        configuration = newValue
        let issues = newValue.issues.filter { $0.path == newValue.path && $0.range.isValid(in: source.length) }
        byLine = Dictionary(grouping: issues, by: \.position.line)
        if let problem, !issues.contains(where: { $0.id == problem.id && $0.fix?.replacement == problem.fix?.replacement }) {
            dismiss()
        }
        view?.needsDisplay = true
    }

    func sourceChanged(_ source: String, lines: YAMLSourceLines) {
        revision &+= 1
        dismiss()
        expandAll()
        self.source = source as NSString
        self.lines = lines
        tokens = []
        byLine.removeAll()
        selectionChanged()
    }

    func selectionChanged() {
        guard let view else { return }
        let selection = view.selectedRange()
        guard selection.isValid(in: source.length) else { return }
        if presentationRange != selection { dismiss() }
        if folds.contains(selection) { expandAll() }
        let offset = selection.location
        cursorLine = lines.number(at: offset)
        view.needsDisplay = true
        view.enclosingScrollView?.verticalRulerView?.needsDisplay = true
        // Selection notifications can be delivered synchronously while the host
        // is updating a SwiftUI view. Publish only the last position of this turn.
        cursorRequest &+= 1
        let request = cursorRequest
        DispatchQueue.main.async { [weak self] in
            guard let self, let view = self.view, self.cursorRequest == request,
                  view.selectedRange() == selection, !view.hasMarkedText() else { return }
            let start = self.lines.starts[self.cursorLine - 1]
            let prefix = self.source.substring(with: NSRange(location: start, length: offset - start))
            self.configuration.cursor(YAMLPosition(line: self.cursorLine, column: prefix.unicodeScalars.count + 1))
        }
    }

    /// Rebase placeholder and closing delimiter positions in native UTF-16 units.
    /// Edits outside the active placeholder end snippet navigation.
    func edited(range: NSRange, delta: Int) {
        let oldEnd = NSMaxRange(range) - delta
        if !closers.isEmpty {
            var shifted: [Int: String] = [:]
            for (index, character) in closers {
                if index < range.location { shifted[index] = character }
                if index >= oldEnd { shifted[index + delta] = character }
            }
            closers = shifted
        }
        guard placeholders.indices.contains(placeholderIndex) else { return }
        let active = placeholders[placeholderIndex]
        guard range.location >= active.location, oldEnd <= NSMaxRange(active) else {
            placeholders.removeAll()
            return
        }
        placeholders[placeholderIndex].length += delta
        for index in (placeholderIndex + 1)..<placeholders.count { placeholders[index].location += delta }
        snippetEnd += delta
    }

    func stepPlaceholder(backwards: Bool) -> Bool {
        guard let view, placeholders.indices.contains(placeholderIndex), !view.hasMarkedText() else { return false }
        let selection = view.selectedRange()
        let active = placeholders[placeholderIndex]
        guard selection.location >= active.location, NSMaxRange(selection) <= NSMaxRange(active) else {
            placeholders.removeAll()
            return false
        }
        dismiss()
        placeholderIndex = max(0, placeholderIndex + (backwards ? -1 : 1))
        let next: NSRange
        if placeholderIndex < placeholders.count {
            next = placeholders[placeholderIndex]
        } else {
            next = NSRange(location: snippetEnd, length: 0)
            placeholders.removeAll()
        }
        guard next.isValid(in: source.length) else { placeholders.removeAll(); return false }
        view.setSelectedRange(next)
        view.scrollRangeToVisible(next)
        return true
    }

    func shortcut(_ event: NSEvent) -> Bool {
        guard let view, view.isEditable, !view.hasMarkedText() else { return false }
        let flags = event.modifierFlags.intersection([.command, .control, .shift, .option])
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "f" {
            find()
            return true
        }
        if flags == .option, event.keyCode == 53 {
            complete(manual: true)
            return true
        }
        return false
    }

    func handle(_ event: NSEvent) -> Bool {
        if shortcut(event) { return true }
        guard let view, !view.hasMarkedText(), event.modifierFlags.isDisjoint(with: [.command, .control, .option, .shift]) else {
            return false
        }
        switch event.keyCode {
        case 53: return cancel()
        case 125, 126:
            guard !candidates.isEmpty else { return false }
            let direction = event.keyCode == 125 ? 1 : -1
            let index = selected ?? (direction > 0 ? -1 : candidates.count)
            selected = (index + direction + candidates.count) % candidates.count
            present()
            return true
        case 48 where !candidates.isEmpty:
            if let selected { accept(selected); return true }
            dismiss()
        case 36, 76:
            if let selected { accept(selected); return true }
            dismiss()
        case 51:
            let range = view.selectedRange()
            if range.length == 0, range.location > 0, let closer = closers[range.location],
               let opener = ProjectTyping.pairs.first(where: { $0.value == closer })?.key,
               source.substring(with: NSRange(location: range.location - 1, length: 1)) == opener {
                view.apply(YAMLTextEdit(range: NSRange(location: range.location - 1, length: 2), replacement: ""))
                return true
            }
        default: break
        }
        return false
    }

    func typed(_ event: NSEvent) {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]),
              let text = event.characters, text.count == 1,
              let ch = text.first, ch.isLetter || ch.isNumber || "-_./: ".contains(ch) || event.keyCode == 51,
              placeholders.isEmpty, source.length <= 262_144 else { return }
        completionTask?.cancel()
        // The input manager must finish committing the text before we ask for
        // hints or move the insertion point. A newer edit cancels this request.
        completionTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(35)) } catch { return }
            self?.complete(manual: false)
        }
    }

    func insertPair(_ character: String) -> Bool {
        guard let view, view.isEditable, !view.hasMarkedText() else { return false }
        let selection = view.selectedRange()
        guard selection.length == 0, selection.isValid(in: source.length) else { return false }
        let offset = selection.location
        if closers[offset] == character, offset < source.length,
           source.substring(with: NSRange(location: offset, length: 1)) == character {
            closers.removeValue(forKey: offset)
            view.setSelectedRange(NSRange(location: offset + 1, length: 0))
            return true
        }
        guard let closer = ProjectTyping.pairs[character],
              ProjectTyping.canPair(in: source, at: offset, tokens: tokens) else { return false }
        let inside = NSRange(location: offset + 1, length: 0)
        view.apply(YAMLTextEdit(range: selection, replacement: character + closer, selection: inside))
        closers[inside.location] = closer
        return true
    }

    func newline() -> YAMLTextEdit? {
        guard let view else { return nil }
        return ProjectTyping.newline(in: source, selection: view.selectedRange(), tokens: tokens)
    }

    @objc func find() {
        dismiss()
        configuration.find()
    }

    func cancel() -> Bool {
        if presentationRange != nil || completionTask != nil {
            dismiss()
            return true
        }
        if !placeholders.isEmpty {
            placeholders.removeAll()
            return true
        }
        return configuration.cancelFind()
    }

    func dismiss() {
        completionTask?.cancel()
        completionTask = nil
        host?.removeFromSuperview()
        host = nil
        candidates.removeAll()
        problem = nil
        selected = nil
        presentationRange = nil
    }

    func complete(manual: Bool) {
        dismiss()
        guard let view, view.isEditable, !view.hasMarkedText() else { return }
        if manual { view.window?.makeFirstResponder(view) }
        let selection = view.selectedRange()
        guard selection.length == 0, selection.isValid(in: source.length) else { return }
        candidates = configuration.suggestions(view.string, selection.location, manual)
        guard !candidates.isEmpty || manual else { return }
        presentationRange = selection
        selected = manual && !candidates.isEmpty ? 0 : nil
        present()
    }

    private func accept(_ index: Int) {
        guard let view, view.isEditable, !view.hasMarkedText(), candidates.indices.contains(index),
              view.selectedRange() == presentationRange else { return }
        let candidate = candidates[index]
        let edit = candidate.edit
        guard edit.range.isValid(in: source.length) else { dismiss(); return }
        dismiss()
        placeholders.removeAll()
        view.apply(edit)
        placeholderIndex = 0
        snippetEnd = edit.range.location + edit.replacement.utf16.count
        placeholders = candidate.placeholders.filter { $0.isValid(in: source.length) && NSMaxRange($0) <= snippetEnd }
        if let first = placeholders.first { view.setSelectedRange(first) }
        view.scrollRangeToVisible(view.selectedRange())
    }

    func show(_ issue: ProjectIssue) {
        guard let view, !view.hasMarkedText(), issue.range.isValid(in: source.length),
              byLine[issue.position.line]?.contains(where: { $0.id == issue.id }) == true else { return }
        dismiss()
        view.window?.makeFirstResponder(view)
        view.setSelectedRange(issue.range)
        view.scrollRangeToVisible(issue.range)
        presentationRange = view.selectedRange()
        problem = issue
        present()
    }

    func fix() {
        guard let view, let problem, let edit = problem.fix, view.isEditable,
              !view.hasMarkedText(), view.selectedRange() == presentationRange,
              edit.range.isValid(in: source.length),
              byLine[problem.position.line]?.contains(where: {
                  $0.id == problem.id && $0.fix?.range == edit.range && $0.fix?.replacement == edit.replacement
              }) == true else { return }
        dismiss()
        view.apply(edit)
        view.scrollRangeToVisible(view.selectedRange())
    }

    private func present() {
        guard let view, let scroll = view.enclosingScrollView else { return }
        let palette = ProjectPalette(candidates: candidates, selected: selected, issue: problem,
                                     accept: { [weak self] in self?.accept($0) },
                                     fix: { [weak self] in self?.fix() }, close: { [weak self] in self?.dismiss() })
        if let host {
            host.rootView = palette
        } else {
            let panel = NSHostingView(rootView: palette)
            panel.sizingOptions = []
            panel.setAccessibilityIdentifier("projectEditorPalette")
            host = panel
            scroll.addSubview(panel)
        }
        reposition()
    }

    func reposition() {
        guard !positionInProgress, let host, let view, let range = presentationRange,
              let scroll = view.enclosingScrollView, let layout = view.layoutManager, let container = view.textContainer,
              let length = view.textStorage?.length, range.isValid(in: length) else { return }
        positionInProgress = true
        defer { positionInProgress = false }
        let origin = view.textContainerOrigin
        let location = range.location
        let caret: NSRect
        if location == length, let extra = layout.extraLineFragmentTextContainer, extra === container {
            caret = layout.extraLineFragmentRect
        } else if length > 0 {
            let index = layout.glyphIndexForCharacter(at: min(length - 1, location))
            let box = layout.boundingRect(forGlyphRange: NSRange(location: index, length: 1), in: container)
            caret = NSRect(x: location == length ? box.maxX : box.minX, y: box.minY, width: 1, height: box.height)
        } else {
            caret = NSRect(x: 0, y: 0, width: 1, height: 20)
        }
        let visible = scroll.documentVisibleRect.insetBy(dx: 4, dy: 4)
        let anchor = caret.offsetBy(dx: origin.x, dy: origin.y)
        guard anchor.maxY >= visible.minY, anchor.minY <= visible.maxY, visible.width >= 100 else { dismiss(); return }
        let preview = candidates.indices.contains(selected ?? 0) && candidates[selected ?? 0].edit.replacement.contains(where: \.isNewline)
        let desired: CGFloat = problem != nil ? 106 : candidates.isEmpty ? 46 :
            60 + CGFloat(min(candidates.count, 6)) * 25 + (preview ? 62 : 0)
        let below = visible.maxY - anchor.maxY
        let above = anchor.minY - visible.minY
        let down = below >= desired || below >= above
        let height = min(desired, max(above, below) - 2)
        guard height >= 38 else { dismiss(); return }
        let width = min(visible.width, 374)
        let frame = NSRect(x: max(visible.minX, min(visible.maxX - width, anchor.minX - 9)),
                           y: down ? anchor.maxY + 2 : anchor.minY - height - 2, width: width, height: height)
        let converted = scroll.convert(frame, from: view).integral
        if host.frame != converted { host.frame = converted }
    }

    func menu(_ menu: NSMenu, at point: NSPoint) -> NSMenu {
        let offset = view?.characterIndexForInsertion(at: point) ?? 0
        let line = lines.number(at: offset)
        let items: [(String, Selector)] = [
            (studioText("显示补全"), #selector(manualCompletion)),
            (studioText("查找"), #selector(find)),
            (studioText("自动换行"), #selector(wrap)),
        ]
        var index = 0
        for (title, action) in items {
            let item = menu.insertItem(withTitle: title, action: action, keyEquivalent: "", at: index)
            item.target = self
            if action == #selector(wrap) { item.state = view?.textContainer?.widthTracksTextView == true ? .on : .off }
            index += 1
        }
        if let issue = byLine[line]?.first {
            let item = menu.insertItem(withTitle: studioText("查看问题"), action: #selector(inspect(_:)), keyEquivalent: "", at: index)
            item.target = self
            item.representedObject = issue
            index += 1
        }
        if let start = foldStart(line) {
            let title = folds.hidden.contains(where: { $0.location == start }) ? studioText("展开代码") : studioText("折叠代码")
            let item = menu.insertItem(withTitle: title, action: #selector(fold(_:)), keyEquivalent: "", at: index)
            item.target = self
            item.tag = line
            index += 1
        }
        menu.insertItem(.separator(), at: index)
        return menu
    }

    @objc private func wrap() { configuration.wrap() }
    @objc private func manualCompletion() { complete(manual: true) }
    @objc private func inspect(_ item: NSMenuItem) {
        if let issue = item.representedObject as? ProjectIssue { show(issue) }
    }
    @objc private func fold(_ item: NSMenuItem) { toggleFold(item.tag) }

    // MARK: - Gutter and TextKit drawing

    func draw(_ dirty: NSRect) {
        guard let view, let layout = view.layoutManager, let container = view.textContainer,
              view.textStorage?.length == source.length else { return }
        let origin = view.textContainerOrigin
        let visible = view.visibleRect.intersection(dirty)
        guard !visible.isEmpty else { return }
        let glyphs = layout.glyphRange(forBoundingRect: visible.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let active = NSColor.labelColor.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.12 : 0.07)
        let guide = NSColor.separatorColor.withAlphaComponent(0.25)
        let cell = (" " as NSString).size(withAttributes: [.font: view.font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)]).width
        func highlight(_ rect: NSRect) {
            active.setFill()
            NSRect(x: visible.minX, y: rect.minY + origin.y, width: visible.width, height: rect.height).fill()
        }
        if glyphs.length > 0 {
            layout.enumerateLineFragments(forGlyphRange: glyphs) { [self] rect, used, _, fragment, _ in
                let range = layout.characterRange(forGlyphRange: fragment, actualGlyphRange: nil)
                let line = lines.number(at: range.location)
                if line == cursorLine { highlight(rect) }
                if lines.starts[line - 1] == range.location {
                    let indent = indent(at: line)
                    guide.setFill()
                    for step in stride(from: 0, to: min(indent, 160), by: 2) {
                        let x = (origin.x + container.lineFragmentPadding + CGFloat(step) * cell).rounded()
                        NSRect(x: x, y: origin.y + rect.minY, width: 0.5, height: rect.height).fill()
                    }
                    if !folds.hidden.isEmpty, folds.hidden.contains(where: { NSLocationInRange($0.location, range) }) {
                        ("…" as NSString).draw(at: NSPoint(x: origin.x + used.maxX + 5, y: origin.y + rect.minY),
                                               withAttributes: [.foregroundColor: NSColor.controlAccentColor,
                                                                .font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
                    }
                }
                guard let issues = byLine[line] else { return }
                for issue in issues {
                    let intersection = NSIntersectionRange(range, issue.range)
                    guard intersection.length > 0 else { continue }
                    let span = layout.glyphRange(forCharacterRange: intersection, actualCharacterRange: nil)
                    let bounds = layout.boundingRect(forGlyphRange: span, in: container).offsetBy(dx: origin.x, dy: origin.y)
                    let wave = NSBezierPath()
                    let start = max(bounds.minX, visible.minX)
                    let end = min(bounds.maxX, visible.maxX)
                    let y = origin.y + rect.maxY - 2
                    wave.move(to: NSPoint(x: start, y: y))
                    for x in stride(from: start, to: end, by: 4) {
                        wave.line(to: NSPoint(x: x + 2, y: y - 1.5))
                        wave.line(to: NSPoint(x: x + 4, y: y))
                    }
                    issue.severity.color.setStroke()
                    wave.lineWidth = 1.1
                    wave.stroke()
                }
            }
        }
        if lines.starts.last == source.length, cursorLine == lines.starts.count {
            highlight(layout.extraLineFragmentRect)
        }
    }

    func drawGutter(line: Int, changed: Bool, rect: NSRect) {
        guard lines.starts.indices.contains(line - 1) else { return }
        let issue = byLine[line]?.first
        let current = cursorLine == line
        let number = String(line) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: current ? .medium : .regular),
            .foregroundColor: issue?.severity.color ?? (current ? NSColor.labelColor : NSColor.secondaryLabelColor)
        ]
        let size = number.size(withAttributes: attributes)
        number.draw(at: NSPoint(x: rect.maxX - 19 - size.width, y: rect.midY - size.height / 2), withAttributes: attributes)
        if changed {
            NSColor.systemBlue.setFill()
            NSRect(x: 0, y: rect.minY, width: 2.5, height: rect.height).fill()
        }
        func symbol(_ name: String, center: CGFloat, size: CGFloat, color: NSColor) {
            let style = NSImage.SymbolConfiguration(paletteColors: [color])
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(style)
            image?.draw(in: NSRect(x: center - size / 2, y: rect.midY - size / 2, width: size, height: size))
        }
        if let issue {
            symbol(issue.severity.symbol, center: 12, size: 13, color: issue.severity.color)
        }
        if let start = foldStart(line) {
            let collapsed = folds.hidden.contains(where: { $0.location == start })
            symbol(collapsed ? "chevron.right" : "chevron.down", center: rect.maxX - 9, size: 9,
                   color: collapsed ? .controlAccentColor : .tertiaryLabelColor)
        }
    }

    func gutterClick(line: Int, x: CGFloat, width: CGFloat) {
        guard let view, !view.hasMarkedText(), lines.starts.indices.contains(line - 1) else { return }
        if x >= width - 18, foldStart(line) != nil {
            toggleFold(line)
        } else if let issue = byLine[line]?.first {
            show(issue)
        } else {
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(source.lineRange(for: NSRange(location: lines.starts[line - 1], length: 0)))
        }
    }

    private func indent(at line: Int) -> Int {
        let start = lines.starts[line - 1]
        var i = start
        while i < source.length && source.character(at: i) == 32 { i += 1 }
        return i - start
    }

    private func contentsEnd(_ line: Int) -> Int {
        let start = lines.starts[line - 1]
        var end = line < lines.starts.count ? lines.starts[line] : source.length
        while end > start && (source.character(at: end - 1) == 10 || source.character(at: end - 1) == 13) { end -= 1 }
        return end
    }

    private func foldStart(_ line: Int) -> Int? {
        guard line > 0, line < lines.starts.count else { return nil }
        let first = lines.starts[line - 1] + indent(at: line)
        let end = contentsEnd(line)
        guard first < end, source.character(at: first) != 35, indent(at: line + 1) > first - lines.starts[line - 1] else {
            return nil
        }
        return end
    }

    func toggleFold(_ line: Int) {
        guard let view, !view.hasMarkedText(), let start = foldStart(line) else { return }
        dismiss()
        if let index = folds.hidden.firstIndex(where: { $0.location == start }) {
            folds.hidden.remove(at: index)
        } else {
            let level = indent(at: line)
            var end = start
            for child in (line + 1)...lines.starts.count {
                let content = contentsEnd(child)
                let indentation = indent(at: child)
                if lines.starts[child - 1] + indentation == content { continue }
                if indentation <= level { break }
                end = content
            }
            guard end > start else { return }
            let hidden = NSRange(location: start, length: end - start)
            folds.hidden.removeAll { NSIntersectionRange($0, hidden).length > 0 }
            folds.hidden.append(hidden)
            if folds.contains(view.selectedRange()) {
                view.setSelectedRange(NSRange(location: start, length: 0))
            }
        }
        reflow()
    }

    /// Never let delete/backspace or a replacement operate on invisible source.
    /// A selection crossing a hidden span unfolds before the edit is attempted.
    func expandBeforeEdit(_ range: NSRange) -> Bool {
        guard !folds.hidden.isEmpty else { return true }
        let touchesHidden = folds.contains(range)
        expandAll()
        return !touchesHidden
    }

    private func expandAll() {
        guard !folds.hidden.isEmpty else { return }
        folds.hidden.removeAll()
        reflow()
    }

    private func reflow() {
        guard let view, let layout = view.layoutManager, let storage = view.textStorage else { return }
        layout.invalidateGlyphs(forCharacterRange: NSRange(location: 0, length: storage.length),
                                changeInLength: 0, actualCharacterRange: nil)
        view.needsDisplay = true
        view.enclosingScrollView?.verticalRulerView?.needsDisplay = true
    }
}

/// Replace only glyph properties, never source characters. The parent's newline
/// and all child glyphs up to the last newline occupy no visual space.
private final class ProjectFolds: NSObject, NSLayoutManagerDelegate {
    var hidden: [NSRange] = []

    func contains(_ range: NSRange) -> Bool {
        hidden.contains { NSIntersectionRange($0, range).length > 0 ||
            (range.location > $0.location && range.location <= NSMaxRange($0)) }
    }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldGenerateGlyphs glyphs: UnsafePointer<CGGlyph>,
                       properties props: UnsafePointer<NSLayoutManager.GlyphProperty>, characterIndexes indices: UnsafePointer<Int>,
                       font: NSFont, forGlyphRange range: NSRange) -> Int {
        guard !hidden.isEmpty, range.length > 0 else { return 0 }
        var properties = Array(UnsafeBufferPointer(start: props, count: range.length))
        for i in properties.indices where hidden.contains(where: { NSLocationInRange(indices[i], $0) }) {
            properties[i] = .null
        }
        layoutManager.setGlyphs(glyphs, properties: &properties, characterIndexes: indices, font: font, forGlyphRange: range)
        return range.length
    }
}

enum ProjectTyping {
    static let pairs = ["[": "]", "{": "}", "\"": "\"", "'": "'"]

    /// A conservative boundary check keeps ordinary text, block scalars, quoted
    /// content and comments out of the pairing path, including partially typed YAML.
    static func canPair(in source: NSString, at offset: Int, tokens: [YAMLSyntax.Token]) -> Bool {
        guard offset >= 0, offset <= source.length else { return false }
        if offset < source.length, ![9, 10, 13, 32, 44, 93, 125].contains(source.character(at: offset)) { return false }
        let line = source.lineRange(for: NSRange(location: offset, length: 0))
        let prefix = source.substring(with: NSRange(location: line.location, length: offset - line.location))
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard trimmed.isEmpty || trimmed == "-" || [":", "[", "{", ","].contains(trimmed.suffix(1)) else { return false }
        if tokens.isEmpty {
            return source.length < 16_384 && (source as String).allSatisfy(\.isWhitespace)
        }
        guard let previous = tokens.last(where: { $0.range.location < offset }) else { return true }
        if NSMaxRange(previous.range) > offset { return false }
        if !trimmed.isEmpty { return previous.kind == .punctuation }
        if previous.kind == .string {
            let first = source.character(at: previous.range.location)
            if first == 34 || first == 39 {
                let end = NSMaxRange(previous.range) - 1
                if end == previous.range.location || source.character(at: end) != first { return false }
            }
        }
        let indent = prefix.utf16.count
        guard indent > 0 else { return true }
        // On a blank line the scanner has no scalar token yet. Inspect the
        // nearest enclosing header before starting a pair inside literal data.
        var start = line.location
        while start > 0 {
            let preceding = source.lineRange(for: NSRange(location: start - 1, length: 0))
            start = preceding.location
            let text = source.substring(with: preceding)
            guard !text.allSatisfy(\.isWhitespace), text.prefix(while: { $0 == " " }).count < indent else { continue }
            return !tokens.contains {
                guard $0.kind == .punctuation && NSLocationInRange($0.range.location, preceding) else { return false }
                let ch = source.character(at: $0.range.location)
                return ch == 124 || ch == 62
            }
        }
        return true
    }

    static func newline(in source: NSString, selection: NSRange, tokens: [YAMLSyntax.Token]) -> YAMLTextEdit {
        var edit = YAMLTextEdit.newline(source, selection: selection)
        let offset = selection.location
        let line = source.lineRange(for: NSRange(location: offset, length: 0))
        // At EOF the current line has no terminator. Preserve the preceding
        // CRLF convention rather than appending a lone LF to a Windows file.
        if NSMaxRange(line) == source.length, line.location >= 2, edit.replacement.hasPrefix("\n"),
           source.character(at: line.location - 2) == 13, source.character(at: line.location - 1) == 10,
           !source.substring(with: line).hasSuffix("\n") {
            edit = YAMLTextEdit(range: selection, replacement: "\r" + edit.replacement)
        }
        guard selection.length == 0, let last = tokens.last(where: {
            $0.range.location >= line.location && NSMaxRange($0.range) <= offset && $0.kind != .comment
        }) else { return edit }
        let first = line.location + edit.replacement.drop(while: \.isNewline).count
        let list = first < offset && source.character(at: first) == 45 &&
            tokens.contains(where: { $0.range.location == first && $0.kind == .punctuation })
        let suffix = source.substring(with: NSRange(location: offset, length: NSMaxRange(line) - offset))
        guard suffix.allSatisfy(\.isWhitespace) else { return edit }
        if list, source.substring(with: NSRange(location: first + 1, length: offset - first - 1)).allSatisfy(\.isWhitespace) {
            let start = max(line.location, first - 2)
            return YAMLTextEdit(range: NSRange(location: start, length: offset - start), replacement: "")
        }
        if last.kind == .punctuation && [58, 124, 62].contains(source.character(at: last.range.location)) {
            return YAMLTextEdit(range: selection, replacement: edit.replacement + (list ? "    " : "  "))
        }
        if list { return YAMLTextEdit(range: selection, replacement: edit.replacement + "- ") }
        return edit
    }
}

private struct ProjectPalette: View {
    let candidates: [ProjectSuggestion]
    let selected: Int?
    let issue: ProjectIssue?
    let accept: (Int) -> Void
    let fix: () -> Void
    let close: () -> Void
    @State private var hovered: Int?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var ink: Color { scheme == .dark ? .white.opacity(0.95) : .black.opacity(0.9) }
    private var muted: Color { ink.opacity(0.78) }

    var body: some View {
        GeometryReader { proxy in
            Group {
                if let issue {
                    diagnostic(issue)
                } else if candidates.isEmpty {
                    HStack {
                        Text(studioText("当前位置没有可用的补全建议。")).foregroundStyle(muted)
                        Spacer()
                        closeButton
                    }
                    .padding(.horizontal, 10)
                } else {
                    completions(height: proxy.size.height)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(.system(size: 12))
        // The glass is composited above glyphs in the text view's scroll layer.
        // Give it a solid reading surface even before the backdrop is available.
        .foregroundStyle(ink)
        .glassEffect(.regular, in: .rect(cornerRadius: 13))
        .background(Color(nsColor: .windowBackgroundColor).opacity(reduceTransparency ? 1 : 0.98),
                    in: .rect(cornerRadius: 13))
        .overlay(RoundedRectangle(cornerRadius: 13).strokeBorder(ink.opacity(0.14), lineWidth: 0.75))
        .padding(2)
    }

    private var closeButton: some View {
        Button(studioText("关闭"), systemImage: "xmark.circle.fill", action: close)
            .buttonStyle(.borderless).labelStyle(.iconOnly)
    }

    private func diagnostic(_ issue: ProjectIssue) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Image(systemName: issue.severity.symbol).foregroundStyle(Color(nsColor: issue.severity.color))
                Text(verbatim: issue.message).lineLimit(3).help(issue.message)
                Spacer(minLength: 0)
                closeButton
            }
            if let edit = issue.fix {
                HStack {
                    Text(verbatim: "→ " + edit.replacement)
                        .font(.system(size: 12, design: .monospaced)).lineLimit(1)
                    Spacer()
                    Button(studioText("应用修复"), action: fix)
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .accessibilityIdentifier("projectApplyFix")
                }
            }
        }
        .padding(.horizontal, 12)
    }

    private func completions(height: CGFloat) -> some View {
        let current = hovered.flatMap { candidates.indices.contains($0) ? $0 : nil } ?? selected ?? 0
        let item = candidates[current]
        return VStack(alignment: .leading, spacing: 3) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(candidates.indices, id: \.self) { index in
                            row(index: index, highlighted: index == current)
                        }
                    }
                }
                .onChange(of: selected) { _, index in
                    hovered = nil
                    if let index { proxy.scrollTo(index) }
                }
            }
            if height >= 76 {
                Divider()
                if height >= 138 && item.edit.replacement.contains(where: \.isNewline) {
                    Text(verbatim: item.edit.replacement)
                        .font(.system(size: 11, design: .monospaced)).lineLimit(4)
                        .padding(.horizontal, 6)
                }
                Text(verbatim: item.detail)
                    .font(.system(size: 11)).foregroundStyle(muted).lineLimit(2)
                    .padding(.horizontal, 6)
                    .frame(height: 30, alignment: .leading)
            }
        }
        .padding(5)
    }

    private func row(index: Int, highlighted: Bool) -> some View {
        let item = candidates[index]
        let explicit = highlighted && (selected == index || hovered == index)
        return Button { accept(index) } label: {
            HStack(spacing: 6) {
                Image(systemName: item.placeholders.isEmpty ? "chevron.left.forwardslash.chevron.right" : "text.insert")
                    .font(.system(size: 10)).frame(width: 14)
                Text(verbatim: item.title).font(.system(size: 12, weight: highlighted ? .semibold : .regular, design: .monospaced))
                    .lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Spacer(minLength: 4)
                Text(verbatim: item.type).lineLimit(1).font(.system(size: 11))
                    .foregroundStyle(explicit ? Color.white : muted)
            }
            .foregroundStyle(explicit ? Color.white : ink)
            .padding(.horizontal, 6)
            .frame(height: 25)
            .background(Color.accentColor.opacity(highlighted ? (explicit ? 1 : 0.13) : 0), in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(item.detail)
        .accessibilityIdentifier("projectSuggestion-" + String(index))
        .onHover { inside in
            if inside { hovered = index } else if hovered == index { hovered = nil }
        }
    }
}
