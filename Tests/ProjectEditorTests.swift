import AppKit

@MainActor
enum ProjectEditorTests {
    static func run() async throws {
        func check(_ result: Bool, _ message: String) { MaintenanceSmoke.check(result, message) }
        func pressingReturn(_ text: String) -> String {
            let edit = ProjectTyping.newline(in: text as NSString, selection: NSRange(location: text.utf16.count, length: 0),
                                             tokens: YAMLSyntax.tokens(in: text))
            return (text as NSString).replacingCharacters(in: edit.range, with: edit.replacement)
        }
        check(pressingReturn("spec:") == "spec:\n  ", "enter indents YAML mapping")
        check(pressingReturn("spec:\r\n  template: # note") == "spec:\r\n  template: # note\r\n    ",
              "enter preserves CRLF even at EOF")
        check(pressingReturn("  - web") == "  - web\n  - " && pressingReturn("  - ") == "",
              "continue and leave sequences")
        check(pressingReturn("  - ports:") == "  - ports:\n      ", "nested list mapping indent")
        check(pressingReturn("x: |\n  - text") == "x: |\n  - text\n  ", "block scalars do not auto-continue a list")
        check(pressingReturn("  # spec:") == "  # spec:\n  ", "comments do not add indent")

        func canPair(_ text: String) -> Bool {
            ProjectTyping.canPair(in: text as NSString, at: text.utf16.count, tokens: YAMLSyntax.tokens(in: text))
        }
        check(canPair("  image: ") && canPair("items: [") && canPair("  "), "pair at YAML boundaries")
        check(!canPair("  # note: ") && !canPair("x: \"word\\") && !canPair("data: |\n  first\n  ") &&
              !canPair("data: >-\n  key: ") && !canPair("x: 'first\n  "), "no pairing inside scalar data")

        // Keep the same TextKit backing and undo manager used by source and form.
        let path = "base/api.yaml"
        let original = "# 中🚀\r\nspec:\r\n  re"
        let session = YAMLEditorSession()
        let view = CodeTextView(usingTextLayoutManager: false)
        let coordinator = YAMLCodeView.Coordinator()
        coordinator.session = session
        session.view = view
        view.isEditable = true
        view.isRichText = false
        view.allowsUndo = true
        let prefix = original.utf16.count - 2
        let typed = NSRange(location: prefix, length: 2)
        let probe = "readinessProbe:\r\n    path: \r\n    port: "
        let first = NSRange(location: prefix + (probe as NSString).range(of: "\r\n    port").location, length: 0)
        let last = NSRange(location: prefix + probe.utf16.count, length: 0)
        var position: YAMLPosition?
        var suggestions = 0
        let fields = [
            ProjectSuggestion(title: "replicas", type: "integer", detail: "Count",
                              edit: YAMLTextEdit(range: typed, replacement: "replicas: ")),
            ProjectSuggestion(title: "readinessProbe", type: "snippet", detail: "Probe",
                              edit: YAMLTextEdit(range: typed, replacement: probe, selection: first), placeholders: [first, last])
        ]
        func config(_ issues: [ProjectIssue]) -> ProjectEditorConfiguration {
            ProjectEditorConfiguration(path: path, issues: issues, suggestions: { _, _, _ in
                suggestions += 1
                return fields
            }, cursor: { position = $0 })
        }
        let editing = ProjectEditing(view, configuration: config([]))
        view.project = editing
        view.delegate = coordinator
        view.textStorage?.delegate = coordinator
        defer {
            editing.detach()
            view.delegate = nil
            view.textStorage?.delegate = nil
            view.project = nil
        }
        func reset(_ source: String) {
            view.string = source
            coordinator.sourceChanged(view)
            coordinator.initialized = true
            view.setSelectedRange(NSRange(location: source.utf16.count, length: 0))
            view.undoManager?.removeAllActions()
        }
        func key(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                             context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
        }
        reset(original)
        editing.complete(manual: false)
        check(!editing.handle(key(36)) && view.string == original, "return does not commit passive suggestions")
        editing.complete(manual: false)
        check(editing.handle(key(125)) && editing.handle(key(36)) && view.string.hasSuffix("  replicas: "),
              "explicit completion selects and accepts")
        view.undoManager?.undo()
        check(view.string.utf8.elementsEqual(original.utf8), "one-step completion undo")
        reset(original)
        check(editing.handle(key(53, .option)) && session.projectCancel() && !session.projectCancel(),
              "manual completion and layered Escape")
        session.projectComplete()
        check(editing.handle(key(125)) && editing.handle(key(48)) && session.projectSelection == first,
              "snippet accepts with Tab and selects empty first placeholder")
        view.insertText("路径🚀", replacementRange: view.selectedRange())
        view.insertTab(nil)
        check(view.selectedRange().location == last.location + "路径🚀".utf16.count, "snippet offsets track UTF-16 edits")
        view.insertBacktab(nil)
        check(view.selectedRange() == NSRange(location: first.location, length: "路径🚀".utf16.count),
              "backtab reselects expanded placeholder")

        let typo = "imagePullPolcy: Always # keep"
        let field = (typo as NSString).range(of: "imagePullPolcy")
        let issue = ProjectIssue(path: path, position: .init(line: 1, column: 1), range: field, message: "typo",
                                 fix: YAMLTextEdit(range: field, replacement: "imagePullPolicy"))
        reset(typo)
        editing.update(config([issue]))
        editing.gutterClick(line: 1, x: 9, width: 60)
        check(view.selectedRange() == field, "gutter selects exact issue range")
        editing.fix()
        check(view.string == "imagePullPolicy: Always # keep", "quick fix preserves value and comment")
        view.undoManager?.undo()
        check(view.string == typo, "quick fix is one undo action")
        editing.update(config([issue]))
        editing.show(issue)
        editing.update(config([]))
        editing.fix()
        check(view.string == typo, "obsolete fix cannot be applied")

        let folded = "spec:\r\n  template:\r\n    key: value\r\nkind: Pod"
        reset(folded)
        let layout = view.layoutManager!
        let container = view.textContainer!
        func height() -> CGFloat {
            layout.ensureLayout(for: container)
            return layout.usedRect(for: container).height
        }
        let before = height()
        editing.toggleFold(1)
        check(view.string == folded && !view.undoManager!.canUndo && height() < before, "glyph-only folding")
        session.projectReveal((folded as NSString).range(of: "value"))
        check(height() == before && session.projectSelection?.length == 5, "navigation reveals a folded selection")

        reset("image: ")
        check(editing.insertPair("\"") && view.string == "image: \"\"" && editing.insertPair("\"") &&
              view.selectedRange().location == view.string.utf16.count, "paired and overtyped quotes")
        let count = suggestions
        view.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        session.projectComplete()
        check(view.hasMarkedText() && !editing.handle(key(53)) && suggestions == count, "IME has first refusal")
        view.unmarkText()
        reset("中🚀x")
        try await Task.sleep(for: .milliseconds(10))
        check(position == YAMLPosition(line: 1, column: 4), "status uses Unicode scalar columns")
        let detached = YAMLEditorSession()
        detached.projectReveal(field)
        check(detached.projectSelection == field, "pending source selection can be requested from a form")
        print("PASS project editor completion, snippets, keyboard, undo, IME, quick fixes and folding")
    }
}
