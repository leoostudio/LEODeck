import AppKit
import SwiftUI

struct YAMLDocumentView: View {
    let text: String
    var wraps = true
    var selectionChanged: ((NSRange) -> Void)?
    var fieldPath: [String]?
    @State private var missingField = false
    private struct Lookup: Equatable {
        let text: String
        let path: [String]?
    }
    @State private var outline: Outline?
    @State private var position: YAMLPosition?
    @State private var jump = 0

    private struct Field: Identifiable, Sendable {
        let name: String
        let line: Int
        var id: Int { line }
    }

    private struct Outline {
        let text: String
        let fields: [Field]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let outline, outline.text.utf8.elementsEqual(text.utf8), !outline.fields.isEmpty {
                Menu {
                    ForEach(outline.fields) { field in
                        Button(field.name + " · L" + field.line.formatted()) {
                            position = YAMLPosition(line: field.line, column: 1)
                            jump += 1
                        }
                    }
                } label: {
                    Label(studioText("跳转到字段"), systemImage: "list.bullet.indent")
                }
                .fixedSize()
                .controlSize(.small)
                .accessibilityIdentifier("yamlFieldJump")
            }
            if missingField { Text(studioText("当前 YAML 中无法定位该事件字段。")).font(.callout) }
            YAMLCodeView(text: text, wraps: wraps, jumpPosition: position, jump: jump, selectionChanged: selectionChanged)
        }
        .task(id: Lookup(text: text, path: fieldPath)) {
            position = nil
            missingField = false
            let source = text
            let worker = Task.detached(priority: .utility) { Self.fields(in: source) }
            let fields = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            outline = Outline(text: source, fields: fields)
            if let fieldPath {
                let location = try? await ConfigurationYAMLParser.eventPosition(fieldPath, in: source)
                guard !Task.isCancelled else { return }
                if let location {
                    position = location
                    jump += 1
                } else { missingField = true }
            }
        }
    }

    private nonisolated static func fields(in text: String) -> [Field] {
        let source = text as NSString
        let lines = YAMLSourceLines(source)
        let tokens = YAMLSyntax.tokens(in: text)
        var fields: [Field] = []
        for token in tokens where token.kind == .key {
            let line = lines.number(at: token.range.location)
            guard lines.starts[line - 1] == token.range.location else { continue }
            let key = source.substring(with: token.range)
            guard !key.contains(where: \.isNewline) else { continue }
            fields.append(Field(name: key, line: line))
        }
        return fields
    }
}

/// Keep the native text view (and its private undo stack) only for this editing session.
/// Search strings deliberately stay in the local view, off the shared find pasteboard.
@MainActor
final class YAMLEditorSession {
    fileprivate var view: CodeTextView?
    fileprivate var scrollOrigin: NSPoint?
    fileprivate var wraps = true

    func reveal(_ position: YAMLPosition) {
        guard let view, let coordinator = view.delegate as? YAMLCodeView.Coordinator else { return }
        coordinator.reveal(position, in: view)
    }
}

struct YAMLCodeEditor: View {
    @Binding var text: String
    let editable: Bool
    let label: String
    var submittedIssue: YAMLDiagnostic?
    var baseline: String?
    var session: YAMLEditorSession?
    var validate: ((String) async throws -> Void)?

    @State private var validation: Validation?
    @State private var jump = 0
    @State private var localSession = YAMLEditorSession()
    @State private var wraps = true
    @State private var changes = IndexSet()
    @State private var searching = false
    @State private var query = ""
    @State private var replacement = ""
    @State private var searchError: String?
    @FocusState private var searchFocused: Bool

    private var editor: YAMLEditorSession { session ?? localSession }

    private struct Revision: Equatable {
        let source: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source.utf8.elementsEqual(rhs.source.utf8)
        }
    }

    private struct Validation {
        let revision: Revision
        let issue: YAMLDiagnostic?
    }

    private struct Comparison: Equatable {
        let baseline: Revision?
        let draft: Revision
    }

    var body: some View {
        let revision = Revision(source: text)
        let result = validate != nil && validation?.revision == revision ? validation : nil
        let issue = submittedIssue ?? result?.issue
        VStack(alignment: .leading, spacing: 5) {
            controls
            YAMLCodeView(text: $text, editable: editable, wraps: wraps, label: label, issue: issue, jump: jump,
                         session: editor, changes: changes)
                .id(ObjectIdentifier(editor))
            if let issue {
                diagnostic(issue)
            } else if validate != nil {
                Label(result == nil ? studioText("正在校验 YAML…") : studioText("本地校验通过"),
                      systemImage: result == nil ? "ellipsis.circle" : "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { wraps = editor.wraps }
        .onChange(of: wraps) { _, value in editor.wraps = value }
        .task(id: Comparison(baseline: baseline.map { Revision(source: $0) }, draft: revision)) {
            changes = []
            guard let baseline, !baseline.utf8.elementsEqual(revision.source.utf8) else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            let worker = Task.detached(priority: .utility) { YAMLLineChanges.compare(baseline, revision.source) }
            let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            if !Task.isCancelled { changes = result }
        }
        .task(id: validate == nil ? nil : revision) {
            guard let validate else { return }
            do {
                try await Task.sleep(for: .milliseconds(400))
                try await validate(revision.source)
                try Task.checkCancellation()
                validation = Validation(revision: revision, issue: nil)
            } catch {
                guard !Task.isCancelled else { return }
                let issue = error as? YAMLDiagnostic ?? YAMLDiagnostic(message: error.localizedDescription)
                validation = Validation(revision: revision, issue: issue)
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                Button {
                    searching = true
                    searchFocused = true
                } label: { Label(studioText("查找"), systemImage: "magnifyingglass") }
                .keyboardShortcut("f")
                .help(studioText("查找"))
                .accessibilityIdentifier("yamlFind")
                if searching {
                    TextField(studioText("查找"), text: $query)
                        .focused($searchFocused)
                        .onSubmit { find() }
                        .onChange(of: query) { searchError = nil }
                        .onExitCommand { closeSearch() }
                    Button(studioText("上一个匹配项"), systemImage: "chevron.up") { find(backwards: true) }
                        .disabled(query.isEmpty).help(studioText("上一个匹配项"))
                    Button(studioText("下一个匹配项"), systemImage: "chevron.down") { find() }
                        .disabled(query.isEmpty).help(studioText("下一个匹配项"))
                    Button(studioText("关闭查找"), systemImage: "xmark.circle.fill", action: closeSearch)
                        .help(studioText("关闭查找"))
                } else {
                    Toggle(studioText("自动换行"), systemImage: "arrow.turn.down.left", isOn: $wraps)
                        .toggleStyle(.button).help(studioText("自动换行"))
                    Spacer()
                    if baseline != nil {
                        Text(studioText("\(changes.count) 项改动")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        Button(studioText("上一个改动"), systemImage: "chevron.up") { navigate(backwards: true) }
                            .disabled(changes.isEmpty).help(studioText("上一个改动"))
                        Button(studioText("下一个改动"), systemImage: "chevron.down") { navigate(backwards: false) }
                            .disabled(changes.isEmpty).help(studioText("下一个改动"))
                    }
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            if searching && editable {
                HStack(spacing: 6) {
                    TextField(studioText("替换"), text: $replacement)
                        .onSubmit { replace(all: false) }
                        .onExitCommand { closeSearch() }
                    Button(studioText("替换")) { replace(all: false) }.disabled(query.isEmpty)
                    Button(studioText("全部替换")) { replace(all: true) }.disabled(query.isEmpty)
                }
            }
            if searching, let searchError {
                Text(searchError).font(.caption).foregroundStyle(.secondary)
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 6)
        .padding(.top, 4)
    }

    private func closeSearch() {
        searching = false
        query = ""
        replacement = ""
        searchError = nil
        if let view = editor.view { view.window?.makeFirstResponder(view) }
    }

    private func find(backwards: Bool = false) {
        guard let view = editor.view, !query.isEmpty else { return }
        let hit = YAMLTextEdit.match(view.string as NSString, query: query, selection: view.selectedRange(), backwards: backwards)
        searchError = hit == nil ? studioText("未找到匹配项") : nil
        if let hit {
            view.setSelectedRange(hit)
            view.scrollRangeToVisible(hit)
            view.showFindIndicator(for: hit)
        }
    }

    private func replace(all: Bool) {
        guard editable, let view = editor.view, !query.isEmpty else { return }
        do {
            guard let edit = try YAMLTextEdit.replace(view.string as NSString, query: query, replacement: replacement,
                                                      selection: view.selectedRange(), all: all) else { find(); return }
            searchError = nil
            view.apply(edit)
            if !all { find() }
        } catch {
            searchError = error.localizedDescription
        }
    }

    private func navigate(backwards: Bool) {
        guard let view = editor.view, let coordinator = view.delegate as? YAMLCodeView.Coordinator else { return }
        coordinator.navigate(backwards: backwards, in: view)
    }

    @ViewBuilder private func diagnostic(_ issue: YAMLDiagnostic) -> some View {
        let message = issue.errorDescription ?? issue.message
        if let position = issue.position {
            Button { jump += 1 } label: {
                Label(studioText("第 \(position.line) 行第 \(position.column) 列 · \(message)"),
                      systemImage: "exclamationmark.circle")
                    .multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain)
            .help(studioText("跳转到错误位置"))
            .accessibilityIdentifier("yamlDiagnosticJump")
            .font(.caption)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct YAMLCodeView: NSViewRepresentable {
    @Binding var text: String
    var editable = false
    var wraps = true
    var label = "YAML"
    var issue: YAMLDiagnostic?
    var jumpPosition: YAMLPosition?
    var jump = 0
    var session: YAMLEditorSession?
    var changes = IndexSet()

    @Environment(\.colorScheme) private var scheme

    private var selectionChanged: ((NSRange) -> Void)?

    init(text: String, wraps: Bool = true, jumpPosition: YAMLPosition? = nil, jump: Int = 0,
         selectionChanged: ((NSRange) -> Void)? = nil) {
        self.init(text: .constant(text), wraps: wraps, jump: jump)
        self.jumpPosition = jumpPosition
        self.selectionChanged = selectionChanged
    }

    init(text: Binding<String>, editable: Bool = false, wraps: Bool = true, label: String = "YAML",
         issue: YAMLDiagnostic? = nil, jump: Int = 0, session: YAMLEditorSession? = nil, changes: IndexSet = []) {
        _text = text
        self.editable = editable
        self.wraps = wraps
        self.label = label
        self.issue = issue
        self.jump = jump
        self.session = session
        self.changes = changes
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = CodeScrollView()
        let view = session?.view ?? CodeTextView(usingTextLayoutManager: false)
        session?.view = view
        context.coordinator.session = session
        view.minSize = .zero
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isSelectable = true
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 7, height: 7)
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false

        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        let ruler = LineNumberRuler(scrollView: scroll, orientation: .verticalRuler)
        ruler.clientView = view
        ruler.updateLines(YAMLSourceLines(""))
        scroll.verticalRulerView = ruler
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        view.delegate = context.coordinator
        view.textStorage?.delegate = context.coordinator
        return scroll
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        guard let view = scroll.documentView as? CodeTextView, view.delegate === coordinator else { return }
        coordinator.session?.scrollOrigin = scroll.contentView.bounds.origin
        view.delegate = nil
        view.textStorage?.delegate = nil
        scroll.documentView = nil
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? CodeTextView,
              let ruler = scroll.verticalRulerView as? LineNumberRuler else { return }
        let coordinator = context.coordinator
        coordinator.binding = $text
        coordinator.selectionChanged = selectionChanged
        if view.isEditable != editable { view.isEditable = editable }
        view.setAccessibilityLabel(label)

        if coordinator.wraps != wraps {
            coordinator.wraps = wraps
            scroll.hasHorizontalScroller = !wraps
            view.isHorizontallyResizable = !wraps
            view.autoresizingMask = wraps ? [.width] : []
            view.textContainer?.widthTracksTextView = wraps
            let width = wraps ? max(1, scroll.contentSize.width - view.textContainerInset.width * 2) : CGFloat.greatestFiniteMagnitude
            view.textContainer?.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
            view.setFrameSize(NSSize(width: scroll.contentSize.width, height: view.frame.height))
        }
        let dark = scheme == .dark
        let colorsChanged = coordinator.dark != dark
        coordinator.dark = dark
        ruler.dark = dark

        if !coordinator.initialized || !coordinator.source.utf8.elementsEqual(text.utf8) {
            if !view.string.utf8.elementsEqual(text.utf8) {
                view.string = text
                view.undoManager?.removeAllActions()
                session?.scrollOrigin = nil
            }
            coordinator.sourceChanged(view)
            coordinator.initialized = true
        } else if colorsChanged {
            coordinator.applyColors(to: view)
        }

        if coordinator.issue != issue {
            coordinator.issue = issue
            coordinator.applyIssue(to: view)
        }
        if coordinator.changes != changes {
            coordinator.changes = changes
            coordinator.applyChanges(to: view)
        }
        ruler.needsDisplay = true

        if coordinator.jump != jump {
            coordinator.jump = jump
            if let position = jumpPosition ?? issue?.position {
                coordinator.reveal(position, in: view)
            }
        }
        if let origin = session?.scrollOrigin {
            session?.scrollOrigin = nil
            // SwiftUI updates the clip view's frame after updateNSView. Applying a
            // saved origin earlier lets this initial layout reset it to zero.
            DispatchQueue.main.async { [weak scroll, weak view, weak coordinator] in
                guard let scroll, let view, let coordinator, view.delegate === coordinator else { return }
                scroll.layoutSubtreeIfNeeded()
                scroll.contentView.scroll(to: origin)
                scroll.reflectScrolledClipView(scroll.contentView)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate, NSTextStorageDelegate {
        var selectionChanged: ((NSRange) -> Void)?

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let selectionChanged else { return }
            let range = view.selectedRange()
            DispatchQueue.main.async { selectionChanged(range) }
        }

        weak var session: YAMLEditorSession?
        var initialized = false
        var changes = IndexSet()
        var binding: Binding<String>?
        var source = ""
        var wraps: Bool?
        var dark = false
        var issue: YAMLDiagnostic?
        var jump = 0
        private var lines = YAMLSourceLines("")
        private var pendingLines: YAMLSourceLines?
        private var tokens: [YAMLSyntax.Token] = []
        private var syntaxTask: Task<Void, Never>?

        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard initialized, editedMask.contains(.editedCharacters) else { return }
            pendingLines = (pendingLines ?? lines).updating(textStorage.string as NSString, edited: editedRange, delta: delta)
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            sourceChanged(view)
            binding?.wrappedValue = source
        }

        func sourceChanged(_ view: NSTextView) {
            source = view.string
            lines = pendingLines ?? YAMLSourceLines(source as NSString)
            pendingLines = nil
            if let ruler = view.enclosingScrollView?.verticalRulerView as? LineNumberRuler {
                ruler.updateLines(lines)
            }
            let reattaching = !initialized && session != nil
            if issue != nil || reattaching { applyIssue(to: view, position: nil) }
            issue = nil
            if !changes.isEmpty || reattaching {
                changes = []
                applyChanges(to: view)
            }
            syntaxTask?.cancel()
            let snapshot = source
            if (snapshot as NSString).length <= 16_384 {
                tokens = YAMLSyntax.tokens(in: snapshot)
                applyColors(to: view)
            } else {
                tokens = []
                clearColors(in: view)
                syntaxTask = Task { @MainActor [weak self, weak view] in
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    let worker = Task.detached(priority: .userInitiated) { YAMLSyntax.tokens(in: snapshot) }
                    let result = await withTaskCancellationHandler {
                        await worker.value
                    } onCancel: {
                        worker.cancel()
                    }
                    guard !Task.isCancelled, let self, let view, view.delegate === self else { return }
                    self.tokens = result
                    self.applyColors(to: view)
                }
            }
        }

        func navigate(backwards: Bool, in view: NSTextView) {
            let current = lines.number(at: view.selectedRange().location)
            let next = backwards ? (changes.integerLessThan(current) ?? changes.last)
                : (changes.integerGreaterThan(current) ?? changes.first)
            if let next { reveal(YAMLPosition(line: next, column: 1), in: view) }
        }

        func applyChanges(to view: NSTextView) {
            guard let layout = view.layoutManager, let length = view.textStorage?.length else { return }
            (view.enclosingScrollView?.verticalRulerView as? LineNumberRuler)?.changes = changes
            layout.removeTemporaryAttribute(.backgroundColor, forCharacterRange: NSRange(location: 0, length: length))
            for block in changes.rangeView {
                guard block.lowerBound > 0, block.lowerBound <= lines.starts.count else { continue }
                let start = lines.starts[block.lowerBound - 1]
                let end = block.upperBound > lines.starts.count ? length : lines.starts[block.upperBound - 1]
                guard start < end else { continue }
                layout.addTemporaryAttribute(.backgroundColor, value: NSColor.systemBlue.withAlphaComponent(0.12),
                                             forCharacterRange: NSRange(location: start, length: end - start))
            }
        }

        func applyColors(to view: NSTextView) {
            guard let layout = view.layoutManager else { return }
            clearColors(in: view)
            let palette = YAMLColors(dark: dark)
            let colors = Dictionary(uniqueKeysWithValues: YAMLSyntax.Kind.allCases.map { ($0, palette.color($0)) })
            for token in tokens {
                if let color = colors[token.kind] {
                    layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: token.range)
                }
            }
        }

        private func clearColors(in view: NSTextView) {
            let range = NSRange(location: 0, length: (source as NSString).length)
            if range.length > 0 {
                view.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            }
        }

        func applyIssue(to view: NSTextView) {
            applyIssue(to: view, position: issue?.position)
        }

        private func applyIssue(to view: NSTextView, position: YAMLPosition?) {
            let ruler = view.enclosingScrollView?.verticalRulerView as? LineNumberRuler
            ruler?.errorLine = position?.line
            ruler?.needsDisplay = true
            let source = self.source as NSString
            guard source.length > 0, let layout = view.layoutManager else { return }
            let whole = NSRange(location: 0, length: source.length)
            layout.removeTemporaryAttribute(.underlineStyle, forCharacterRange: whole)
            layout.removeTemporaryAttribute(.underlineColor, forCharacterRange: whole)
            if let position, let range = lines.range(at: position, in: source), range.length > 0 {
                layout.addTemporaryAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, forCharacterRange: range)
                layout.addTemporaryAttribute(.underlineColor, value: NSColor.systemRed, forCharacterRange: range)
            }
        }

        func reveal(_ position: YAMLPosition, in view: NSTextView) {
            guard let range = lines.range(at: position, in: source as NSString) else { return }
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: range.location, length: 0))
            view.scrollRangeToVisible(range)
        }

        deinit { syntaxTask?.cancel() }
    }
}

private final class CodeTextView: NSTextView {
    private let textUndoManager = UndoManager()

    override var undoManager: UndoManager? { textUndoManager }

    func apply(_ edit: YAMLTextEdit) {
        guard isEditable, !hasMarkedText() else { return }
        breakUndoCoalescing()
        insertText(edit.replacement, replacementRange: edit.range)
        if let selection = edit.selection { setSelectedRange(selection) }
        breakUndoCoalescing()
    }

    override func insertNewline(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else { super.insertNewline(sender); return }
        apply(.newline(string as NSString, selection: selectedRange()))
    }

    override func insertTab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else { super.insertTab(sender); return }
        if let edit = YAMLTextEdit.indent(string as NSString, selection: selectedRange(), outdent: false) { apply(edit) }
    }

    override func insertBacktab(_ sender: Any?) {
        guard isEditable, !hasMarkedText() else { super.insertBacktab(sender); return }
        if let edit = YAMLTextEdit.indent(string as NSString, selection: selectedRange(), outdent: true) { apply(edit) }
    }
}

private final class CodeScrollView: NSScrollView {
    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        verticalRulerView?.needsDisplay = true
    }
}

private final class LineNumberRuler: NSRulerView {
    var errorLine: Int?
    var changes = IndexSet()
    var dark = false
    private var lines = YAMLSourceLines("")
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)

    override var isFlipped: Bool { true }

    func updateLines(_ lines: YAMLSourceLines) {
        self.lines = lines
        let width = max(35, CGFloat(String(lines.starts.count).count) * 7 + 20)
        if ruleThickness != width { ruleThickness = width }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(dark ? 0.07 : 0.045).setFill()
        dirtyRect.fill()
        guard let view = clientView as? NSTextView, let container = view.textContainer,
              let layout = view.layoutManager, let scrollView else { return }

        let origin = view.textContainerOrigin
        let visible = scrollView.documentVisibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        // The horizontal scroll position must not hide logical line numbers.
        let strip = NSRect(x: 0, y: visible.minY, width: max(view.bounds.width, 1), height: visible.height)
        let glyphs = layout.glyphRange(forBoundingRect: strip, in: container)
        if glyphs.length > 0 {
            layout.enumerateLineFragments(forGlyphRange: glyphs) { [self] rect, _, _, range, _ in
                let offset = layout.characterIndexForGlyph(at: range.location)
                let line = lines.number(at: offset)
                if lines.starts[line - 1] == offset {
                    draw(line, at: rect, origin: origin, in: view)
                }
            }
        }

        if lines.starts.last == view.textStorage?.length {
            let rect = layout.extraLineFragmentRect
            draw(lines.starts.count, at: rect.isEmpty ? NSRect(x: 0, y: 0, width: 1, height: 15) : rect,
                 origin: origin, in: view)
        }
    }

    private func draw(_ line: Int, at rect: NSRect, origin: NSPoint, in view: NSTextView) {
        let y = convert(NSPoint(x: 0, y: rect.minY + origin.y), from: view).y
        guard y + rect.height >= bounds.minY, y <= bounds.maxY else { return }
        let error = line == errorLine
        let text = String(line) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font, .foregroundColor: error ? NSColor.systemRed : NSColor.secondaryLabelColor
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: bounds.maxX - size.width - 10, y: y + (rect.height - size.height) / 2),
                  withAttributes: attributes)
        if error {
            NSColor.systemRed.setFill()
            NSBezierPath(ovalIn: NSRect(x: 4, y: y + (rect.height - 5) / 2, width: 5, height: 5)).fill()
        } else if changes.contains(line) {
            NSColor.systemBlue.setFill()
            NSRect(x: 4, y: y, width: 3, height: rect.height).fill()
        }
    }
}

private struct YAMLColors {
    let dark: Bool

    func color(_ kind: YAMLSyntax.Kind) -> NSColor {
        let light: UInt32
        let dark: UInt32
        switch kind {
        case .key: (light, dark) = (0x1359A4, 0x8CBFFF)
        case .string: (light, dark) = (0x256343, 0x91D7AC)
        case .number: (light, dark) = (0x9A470B, 0xFFB677)
        case .literal: (light, dark) = (0x783E9B, 0xDBAEFA)
        case .directive: (light, dark) = (0x086B74, 0x83D9E1)
        case .comment, .punctuation: return .secondaryLabelColor
        }
        let value = self.dark ? dark : light
        return NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}
