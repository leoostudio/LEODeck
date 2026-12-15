import Foundation

extension MaintenanceSmoke {
    static func verifyYAMLEditor() throws {
        let yaml = "  镜像: 🍎\r\n  port: 80\r\nnext: yes" as NSString
        let end = yaml.range(of: "next").location
        let selection = NSRange(location: 0, length: end)
        let indent = YAMLTextEdit.indent(yaml, selection: selection, outdent: false)!
        let indented = yaml.replacingCharacters(in: indent.range, with: indent.replacement) as NSString
        check(indented == "    镜像: 🍎\r\n    port: 80\r\nnext: yes", "Tab only indents selected lines and preserves CRLF")
        let restore = YAMLTextEdit.indent(indented, selection: indent.selection!, outdent: true)!
        check(indented.replacingCharacters(in: restore.range, with: restore.replacement) == yaml as String
              && restore.selection == selection, "Shift-Tab restores indentation and Unicode selection")
        let caret = NSRange(location: 1, length: 0)
        check(YAMLTextEdit.indent(yaml, selection: caret, outdent: true)?.selection == NSRange(location: 0, length: 0),
              "outdent clamps a caret inside indentation")
        check(YAMLTextEdit.indent("", selection: NSRange(location: 0, length: 0), outdent: true) == nil,
              "outdenting an empty document is a no-op")
        check(YAMLTextEdit.indent(yaml, selection: caret, outdent: false)?.replacement == "  ",
              "Tab inserts spaces at a caret")
        check(YAMLTextEdit.newline(yaml, selection: NSRange(location: end - 2, length: 0)).replacement == "\r\n  ",
              "newline inherits indentation and line ending")

        let text = "🍎 a.b\naxb a.b" as NSString
        let first = text.range(of: "a.b")
        let last = text.range(of: "a.b", options: .backwards)
        check(YAMLTextEdit.match(text, query: "a.b", selection: last, backwards: false) == first
              && YAMLTextEdit.match(text, query: "a.b", selection: first, backwards: true) == last,
              "literal search wraps in both directions")
        let all = try YAMLTextEdit.replace(text, query: "a.b", replacement: "★", selection: first, all: true)
        check(all?.replacement == "🍎 ★\naxb ★", "replace all is literal and keeps unrelated text")
        let stale = try YAMLTextEdit.replace(text, query: "a.b", replacement: "", selection: text.range(of: "axb"), all: false)
        check(stale == nil, "replace will not edit a stale selection")
        do {
            _ = try YAMLTextEdit.replace(text, query: "a.b", replacement: "🍎🍎", selection: first, all: true, byteLimit: 21)
            check(false, "replace all must reject oversized expansions")
        } catch ConfigurationFailure.yamlTooLarge {}

        check(YAMLLineChanges.compare("same\na\nb\nc\nend", "same\nA\nb\nC\nend") == IndexSet([2, 4]),
              "highlight separated line changes")
        check(YAMLLineChanges.compare("a\nb\nc", "a\nc") == IndexSet(integer: 2)
              && YAMLLineChanges.compare("a\nb", "a") == IndexSet(integer: 1), "deleted lines have visible anchors")
        check(YAMLLineChanges.compare("a\nc", "a\nb\nc") == IndexSet(integer: 2)
              && YAMLLineChanges.compare("x", "x").isEmpty, "insertions do not highlight unchanged lines")
        check(YAMLLineChanges.compare("é", "e\u{301}") == IndexSet(integer: 1), "byte-level Unicode changes remain visible")
        let large = String(repeating: "value\n", count: 2_000)
        check(YAMLLineChanges.compare("root\n" + large, "root\n" + large.uppercased()) == IndexSet(integersIn: 2...2_001),
              "large replacements bound the line diff")

        // Exhaust all ranges, including edits which split an existing CRLF pair.
        let original = "a\nb\nc\r\nd\ne\nf\ng" as NSString
        let lines = YAMLSourceLines(original)
        for start in 0...original.length {
            for end in start...original.length {
                for replacement in ["", "a", "\n", "\r", "🍎\r\n🌿\n"] {
                    let range = NSRange(location: start, length: end - start)
                    let edited = original.replacingCharacters(in: range, with: replacement) as NSString
                    let after = NSRange(location: start, length: replacement.utf16.count)
                    let updated = lines.updating(edited, edited: after, delta: after.length - range.length)
                    check(updated.starts == YAMLSourceLines(edited).starts, "incremental line indexing matches a fresh scan")
                }
            }
        }
        print("PASS YAML indentation, find/replace, change navigation and incremental indexing")
    }
}
