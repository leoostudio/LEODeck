import Foundation

/// Positions refer to the document, ranges to the same revision's UTF-16 text storage.
struct ProjectIssue: Sendable, Identifiable {
    enum Severity: Sendable { case error, warning, info }
    let path: String
    let position: YAMLPosition
    let range: NSRange
    let message: String
    var severity: Severity = .error
    var fix: YAMLTextEdit? = nil
    var id: String { "\(path):\(range.location):\(range.length):\(message)" }
}

struct ProjectSymbol: Sendable {
    let title: String
    let position: YAMLPosition
    let depth: Int
    var path: [String] = []
}

struct ProjectSuggestion: Sendable {
    let title: String
    let type: String
    let detail: String
    let edit: YAMLTextEdit
    /// Absolute UTF-16 ranges in the document after applying the edit.
    var placeholders: [NSRange] = []
}

struct ProjectMatch: Sendable {
    let path: String
    let position: YAMLPosition
    let excerpt: String
}
