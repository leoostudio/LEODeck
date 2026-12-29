import Foundation

struct YAMLSourceLines: Sendable {
    let starts: [Int]

    init(_ source: NSString) {
        var starts = [0]
        var offset = 0
        while offset < source.length {
            var end = offset
            var contentsEnd = offset
            source.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: offset, length: 0))
            if contentsEnd < end { starts.append(end) }
            offset = end
        }
        self.starts = starts
    }

    // The ranges are in post-edit coordinates, as reported by NSTextStorage.
    // Re-index a neighbouring line on both sides for split or joined CRLF pairs.
    func updating(_ source: NSString, edited range: NSRange, delta: Int) -> Self {
        let first = max(0, number(at: range.location) - 2)
        let end = min(starts.count, number(at: NSMaxRange(range) - delta) + 1)
        let limit = end < starts.count ? starts[end] + delta : source.length
        var updated = Array(starts[...first])
        var offset = starts[first]
        while offset < limit {
            var contentsEnd = offset
            var next = offset
            source.getLineStart(nil, end: &next, contentsEnd: &contentsEnd, for: NSRange(location: offset, length: 0))
            if contentsEnd < next { updated.append(next) }
            offset = next
        }
        if end < starts.count { updated.append(contentsOf: starts[(end + 1)...].lazy.map { $0 + delta }) }
        return Self(starts: updated)
    }

    private init(starts: [Int]) { self.starts = starts }

    func number(at offset: Int) -> Int {
        var low = 0
        var high = starts.count
        while low + 1 < high {
            let middle = (low + high) / 2
            if starts[middle] <= offset { low = middle } else { high = middle }
        }
        return low + 1
    }

    func range(at position: YAMLPosition, in source: NSString) -> NSRange? {
        guard (1...starts.count).contains(position.line) else { return nil }
        let start = starts[position.line - 1]
        guard start < source.length else { return NSRange(location: start, length: 0) }
        var end = start
        source.getLineStart(nil, end: nil, contentsEnd: &end, for: NSRange(location: start, length: 0))
        let line = source.substring(with: NSRange(location: start, length: end - start))
        // Psych counts Unicode scalars. AppKit ranges count UTF-16 code units.
        let units = line.unicodeScalars.prefix(max(0, position.column - 1)).reduce(0) {
            $0 + ($1.value > 0xFFFF ? 2 : 1)
        }
        let offset = start + units
        guard offset < end else { return NSRange(location: end, length: 0) }
        return source.rangeOfComposedCharacterSequence(at: offset)
    }
}

/// A single undoable edit. NSTextView selections and ranges use UTF-16 offsets.
struct YAMLTextEdit: Equatable, Sendable {
    let range: NSRange
    let replacement: String
    var selection: NSRange?

    static func newline(_ text: NSString, selection: NSRange) -> Self {
        let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
        var end = line.location
        while end < selection.location, text.character(at: end) == 32 { end += 1 }
        let indent = text.substring(with: NSRange(location: line.location, length: end - line.location))
        let crlf = line.length >= 2 && text.character(at: NSMaxRange(line) - 2) == 13 && text.character(at: NSMaxRange(line) - 1) == 10
        return Self(range: selection, replacement: (crlf ? "\r\n" : "\n") + indent)
    }

    static func indent(_ text: NSString, selection: NSRange, outdent: Bool) -> Self? {
        if !outdent && selection.length == 0 { return Self(range: selection, replacement: "  ") }
        let range = text.lineRange(for: selection)
        let lines = text.substring(with: range) as NSString
        var offset = 0
        var replacement = ""
        var firstDelta = 0
        while offset < lines.length {
            let line = lines.lineRange(for: NSRange(location: offset, length: 0))
            let original = lines.substring(with: line)
            if outdent {
                let count = original.hasPrefix("  ") ? 2 : (original.hasPrefix(" ") || original.hasPrefix("\t") ? 1 : 0)
                if offset == 0 { firstDelta = -count }
                replacement += (original as NSString).substring(from: count)
            } else {
                firstDelta = 2
                replacement += "  " + original
            }
            offset = NSMaxRange(line)
        }
        let delta = replacement.utf16.count - range.length
        guard delta != 0 else { return nil }
        let start = max(range.location, selection.location + firstDelta)
        let end = max(start, NSMaxRange(selection) + delta)
        return Self(range: range, replacement: replacement, selection: NSRange(location: start, length: end - start))
    }

    static func match(_ text: NSString, query: String, selection: NSRange, backwards: Bool) -> NSRange? {
        guard !query.isEmpty else { return nil }
        let options: NSString.CompareOptions = backwards ? [.literal, .backwards] : [.literal]
        let range = backwards ? NSRange(location: 0, length: selection.location)
            : NSRange(location: NSMaxRange(selection), length: text.length - NSMaxRange(selection))
        var found = text.range(of: query, options: options, range: range)
        if found.location == NSNotFound { found = text.range(of: query, options: options) }
        return found.location == NSNotFound ? nil : found
    }

    static func replace(_ text: NSString, query: String, replacement: String, selection: NSRange, all: Bool,
                        byteLimit: Int = ConfigurationYAMLFile.maximumBytes) throws -> Self? {
        guard !query.isEmpty else { return nil }
        if !all {
            guard text.substring(with: selection).utf8.elementsEqual(query.utf8) else { return nil }
            return Self(range: selection, replacement: replacement)
        }
        guard text.range(of: query, options: .literal).location != NSNotFound else { return nil }
        let range = NSRange(location: 0, length: text.length)
        // Check growth before asking Foundation to allocate the entire replacement.
        let growth = replacement.utf8.count - query.utf8.count
        if growth > 0 {
            var remaining = byteLimit - (text as String).utf8.count
            if remaining / growth < text.length / query.utf16.count {
                var start = 0
                while start < text.length {
                    let hit = text.range(of: query, options: .literal, range: NSRange(location: start, length: text.length - start))
                    if hit.location == NSNotFound { break }
                    guard remaining >= growth else { throw ConfigurationFailure.yamlTooLarge }
                    remaining -= growth
                    start = NSMaxRange(hit)
                }
            }
        }
        let result = text.replacingOccurrences(of: query, with: replacement, options: .literal, range: range)
        return Self(range: range, replacement: result)
    }
}

enum YAMLLineChanges {
    /// One-based line numbers. A pure deletion points to the nearest surviving line.
    static func compare(_ baseline: String, _ draft: String) -> IndexSet {
        guard !baseline.utf8.elementsEqual(draft.utf8) else { return [] }
        let old = baseline.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let new = draft.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var start = 0
        while start < min(old.count, new.count), old[start].utf8.elementsEqual(new[start].utf8) { start += 1 }
        var leftEnd = old.count
        var rightEnd = new.count
        while min(leftEnd, rightEnd) > start, old[leftEnd - 1].utf8.elementsEqual(new[rightEnd - 1].utf8) {
            leftEnd -= 1
            rightEnd -= 1
        }
        if leftEnd == start && rightEnd == start { return [] }
        guard !Task.isCancelled else { return [] }
        // Avoid an unbounded quadratic diff for pasted or reformatted documents.
        guard max(leftEnd, rightEnd) - start <= 1_024 else {
            return IndexSet(integersIn: min(start + 1, new.count)...min(max(start + 1, rightEnd), new.count))
        }
        let diff = new[start..<rightEnd].difference(from: old[start..<leftEnd]) { $0.utf8.elementsEqual($1.utf8) }
        var removed = IndexSet()
        var inserted = IndexSet()
        for change in diff {
            switch change {
            case .remove(let index, _, _): removed.insert(start + index)
            case .insert(let index, _, _): inserted.insert(start + index)
            }
        }
        var lines = IndexSet()
        var i = start
        var j = start
        while i < leftEnd || j < rightEnd {
            let deleted = removed.contains(i)
            while removed.contains(i) { i += 1 }
            if deleted && !inserted.contains(j) { lines.insert(min(new.count, j + 1)) }
            while inserted.contains(j) {
                lines.insert(j + 1)
                j += 1
            }
            i += 1
            j += 1
        }
        return lines
    }
}

enum YAMLSyntax {
    enum Kind: CaseIterable, Sendable {
        case key, string, number, literal, comment, directive, punctuation
    }

    struct Token: Equatable, Sendable {
        let kind: Kind
        let range: NSRange
    }

    private static let number = try! NSRegularExpression(
        pattern: #"(?ix) \A [+-]? (?: 0[xob][0-9a-f_]+ | (?: [0-9][0-9_]*(?:\.[0-9_]*)? | \.[0-9_]+ ) (?:e[+-]?[0-9_]+)? | \.(?:inf|nan) ) \z"#
    )
    private static let literals: Set<String> = ["true", "false", "null", "~", "yes", "no", "on", "off"]

    static func tokens(in text: String) -> [Token] {
        var scanner = Scanner(text)
        return scanner.scan()
    }

    private struct Scanner {
        let text: String
        let source: NSString
        var tokens: [Token] = []
        var quote: (character: unichar, start: Int)?
        var flowDepth = 0
        var block: (parent: Int, content: Int?)?

        init(_ text: String) {
            self.text = text
            source = text as NSString
        }

        mutating func scan() -> [Token] {
            var start = 0
            while start < source.length {
                if Task.isCancelled { return [] }
                var end = start
                var contentsEnd = start
                source.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
                scanLine(start, to: contentsEnd)
                start = end
            }
            if let quote { emit(.string, quote.start, source.length) }
            return tokens
        }

        mutating func scanLine(_ start: Int, to end: Int) {
            var index = start
            while index < end && source.character(at: index) == 32 { index += 1 }
            let indent = index - start
            if let current = block {
                if index == end { return }
                if indent >= (current.content ?? current.parent + 1) {
                    block = (current.parent, current.content ?? indent)
                    emit(.string, index, end)
                    return
                }
                block = nil
            }
            if quote == nil, indent == 0, index < end {
                let prefix = source.substring(with: NSRange(location: index, length: min(3, end - index)))
                if source.character(at: index) == 37 {
                    emit(.directive, index, end)
                    return
                }
                if (prefix == "---" || prefix == "..."), boundary(index + 3, end) {
                    flowDepth = 0
                    emit(.directive, index, index + 3)
                    index += 3
                }
            }

            var parentIndent = indent
            while index < end {
                if Task.isCancelled { return }
                if quote != nil {
                    index = scanQuote(from: index, to: end)
                    continue
                }
                let startToken = index
                let character = source.character(at: index)
                index += 1
                switch character {
                case 32, 9: continue
                case 35:
                    emit(.comment, startToken, end)
                    return
                case 34, 39:
                    quote = (character, startToken)
                    index = scanQuote(from: index, to: end)
                case 91, 123: // [ {
                    flowDepth += 1
                    emit(.punctuation, startToken, index)
                case 93, 125: // ] }
                    flowDepth = max(0, flowDepth - 1)
                    emit(.punctuation, startToken, index)
                case 44 where flowDepth > 0:
                    emit(.punctuation, startToken, index)
                case 58 where mappingSeparator(at: startToken, end: end):
                    emit(.punctuation, startToken, index)
                case 45, 63:
                    if boundary(index, end) {
                        emit(.punctuation, startToken, index)
                        while index < end && source.character(at: index) == 32 { index += 1 }
                        // A compact map after a sequence marker can itself contain a block scalar.
                        if index < end && source.character(at: index) != 124 && source.character(at: index) != 62 {
                            parentIndent = index - start
                        }
                    } else {
                        index = scanPlain(from: startToken, to: end)
                    }
                case 124, 62:
                    if flowDepth == 0, let header = blockHeader(at: startToken, end: end) {
                        let parent = startToken == start ? -1 : parentIndent
                        block = (parent, header.indent.map { parentIndent + $0 })
                        emit(.punctuation, startToken, header.end)
                        index = header.end
                    } else {
                        index = scanPlain(from: startToken, to: end)
                    }
                case 38, 42, 33: // & * !
                    while index < end && !isSpace(source.character(at: index)) && !isFlowPunctuation(source.character(at: index)) { index += 1 }
                    emit(.directive, startToken, index)
                default:
                    index = scanPlain(from: startToken, to: end)
                }
            }
        }

        mutating func scanQuote(from start: Int, to end: Int) -> Int {
            guard let quoted = quote else { return start }
            var index = start
            while index < end {
                let character = source.character(at: index)
                index += 1
                if quoted.character == 34 && character == 92 {
                    index = min(end, index + 1)
                } else if character == quoted.character {
                    if quoted.character == 39, index < end, source.character(at: index) == character {
                        index += 1
                        continue
                    }
                    quote = nil
                    if let separator = colon(after: index, end: end) {
                        emit(.key, quoted.start, index)
                        emit(.punctuation, separator, separator + 1)
                        return separator + 1
                    }
                    emit(.string, quoted.start, index)
                    return index
                }
            }
            return end
        }

        mutating func scanPlain(from start: Int, to end: Int) -> Int {
            var index = start + 1
            var lastContent = index
            while index < end {
                let current = source.character(at: index)
                if current == 58 && mappingSeparator(at: index, end: end) { break }
                if flowDepth > 0 && isFlowPunctuation(current) { break }
                if current == 35 && isSpace(source.character(at: index - 1)) { break }
                index += 1
                if !isSpace(current) { lastContent = index }
            }
            if index < end, source.character(at: index) == 58, mappingSeparator(at: index, end: end) {
                emit(.key, start, lastContent)
            } else {
                let range = NSRange(location: start, length: lastContent - start)
                let first = source.character(at: start)
                let kind: Kind
                if range.length <= 5, YAMLSyntax.literals.contains(source.substring(with: range).lowercased()) {
                    kind = .literal
                } else if (first == 43 || first == 45 || first == 46 || (48...57).contains(first)),
                          YAMLSyntax.number.firstMatch(in: text, range: range) != nil {
                    kind = .number
                } else {
                    kind = .string
                }
                emit(kind, start, lastContent)
            }
            return index
        }

        func colon(after start: Int, end: Int) -> Int? {
            var index = start
            while index < end && isSpace(source.character(at: index)) { index += 1 }
            guard index < end && source.character(at: index) == 58,
                  flowDepth > 0 || mappingSeparator(at: index, end: end) else { return nil }
            return index
        }

        func blockHeader(at start: Int, end: Int) -> (end: Int, indent: Int?)? {
            var index = start + 1
            var indent: Int?
            var chomping = false
            while index < end {
                let character = source.character(at: index)
                if isSpace(character) { break }
                switch character {
                case 49...57 where indent == nil: indent = Int(character - 48)
                case 43 where !chomping, 45 where !chomping: chomping = true
                default: return nil
                }
                index += 1
            }
            return (index, indent)
        }

        func mappingSeparator(at index: Int, end: Int) -> Bool {
            boundary(index + 1, end) || (flowDepth > 0 && isFlowPunctuation(source.character(at: index + 1)))
        }

        func boundary(_ index: Int, _ end: Int) -> Bool {
            index >= end || isSpace(source.character(at: index))
        }

        func isSpace(_ character: unichar) -> Bool { character == 32 || character == 9 }

        func isFlowPunctuation(_ character: unichar) -> Bool {
            switch character {
            case 44, 91, 93, 123, 125: true
            default: false
            }
        }

        mutating func emit(_ kind: Kind, _ start: Int, _ end: Int) {
            guard start < end else { return }
            tokens.append(Token(kind: kind, range: NSRange(location: start, length: end - start)))
        }
    }
}
