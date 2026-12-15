import Foundation

enum AIEvidencePrivacyRegression {
    @MainActor
    static func run() async throws {
        let fields = [
            "--password fixture", "--api-key 'fixture with spaces'", "session_id=fixture",
            "cookie:\n  sid=fixture", "password: long value fixture", #"{\"password\":\"fixture\"}"#,
            "client-key-data: fixture", #"{"sessionId": "fixture", "ok":true}"#,
            "private_key: |-\n  fixture-one\n  fixture-two\nok",
            "password: |\n2026-01-01T00:00:00Z   fixture\n2026-01-01T00:00:01Z ok",
            "- name: DB_PASSWORD\n  value: fixture",
            #"{"name":"API_KEY","value":"fixture"}"#,
            "fixture\n-----END PRIVATE KEY-----\nrest",
            "secret: {\n  \"nested\": [\"} fixture\", {\"inner\": true}]\n}\nend",
            "customer.id=fixture"
        ]
        for field in fields {
            let masked = AIEvidenceText.redact(field, preservingLogLines: true, customKeys: "customer.id,extra")
            MaintenanceSmoke.check(!masked.contains("fixture") && masked.contains("[REDACTED]"),
                                   "mask CLI, structured and custom fields")
            MaintenanceSmoke.check(masked.filter(\.isNewline).count == field.filter(\.isNewline).count,
                                   "preserve line references across redactions")
        }
        let strict = AIEvidenceText.strictRedact("web.qa.svc user@example.invalid 127.0.0.1 2001:db8::1 ::1")
        MaintenanceSmoke.check(strict == Array(repeating: "[REDACTED]", count: 5).joined(separator: " "),
                               "strict masking covers hostnames, emails, IPv4 and IPv6")
        let output = """
        INFO hidden
        WARN one
        INFO password=fixture
        ERROR two
        -----BEGIN PRIVATE KEY-----
        fixture-material
        -----END PRIVATE KEY-----
        INFO end
        """
        let source = AILogSource(output: output, bufferID: UUID(), offset: 32, truncated: false,
                                 sessionID: UUID(), container: "web", previous: false)
        let filtered = AILogRequest(source: source, portion: .filtered, shown: "WARN one\nERROR two", matchingLines: [1, 3])
        let evidence = await Task.detached { filtered.prepare() }.value
        MaintenanceSmoke.check(evidence?.evidence.text == filtered.shown && evidence?.evidence.title.contains("2") == true,
                               "filtered attachment includes only visible lines and their count")
        let ranges = evidence?.anchor?.ranges(in: output, bufferID: source.bufferID, offset: 32) ?? []
        MaintenanceSmoke.check(ranges.map { (output as NSString).substring(with: $0) } == ["WARN one", "ERROR two"],
                               "nonadjacent filtered log citations retain their original source")
        let protected = AILogRequest(source: source, portion: .filtered, shown: filtered.shown,
                                     matchingLines: [1, 3], strict: true, customKeys: "confidentialField").prepare()
        let encoded = try JSONEncoder().encode(protected?.evidence)
        MaintenanceSmoke.check(protected?.strictAtCapture == true && protected?.customKeysAtCapture == "confidentialField"
                               && !String(decoding: encoded, as: UTF8.self).contains("confidentialField"),
                               "privacy settings are retained locally without being included in evidence")
        let warnings = AILogRequest(source: source, portion: .warnings, shown: output, matchingLines: nil)
        MaintenanceSmoke.check(warnings.prepare()?.evidence.text == filtered.shown, "warn/error attachment excludes info")
        let selected = AILogRequest(source: source, portion: .selection, shown: filtered.shown, matchingLines: [1, 3],
                                    selection: ("two", (filtered.shown as NSString).range(of: "two")))
        MaintenanceSmoke.check(selected.prepare()?.evidence.text == "two", "never expand a selection to its entire line")
        let invalid = AILogRequest(source: source, portion: .selection, shown: filtered.shown, matchingLines: [1],
                                   selection: selected.selection)
        MaintenanceSmoke.check(invalid.prepare() == nil, "unmappable selection cannot fall back to raw logs")
        let wrongSource = AILogRequest(source: source, portion: .filtered, shown: "INFO password=fixture", matchingLines: [1])
        MaintenanceSmoke.check(wrongSource.prepare() == nil, "reject a stale raw line mapping")
        let partial = AILogRequest(source: source, portion: .selection, shown: output, matchingLines: nil,
                                   selection: ("fixture", (output as NSString).range(of: "fixture")))
        let block = AILogRequest(source: source, portion: .filtered, shown: "fixture-material", matchingLines: [5])
        MaintenanceSmoke.check(partial.prepare()?.evidence.text == "[REDACTED]" && block.prepare()?.evidence.text == "[REDACTED]",
                               "protect partial values and filtered private key material")
        let timestamped = AILogSource(output: "2026-01-01T00:00:00Z ERROR checkout\r\n2026-01-01T00:00:01Z INFO hidden",
                                      bufferID: UUID(), offset: 0, truncated: false, sessionID: UUID(),
                                      container: "web", previous: false, displayMode: .hideKubernetes)
        let visible = AILogRequest(source: timestamped, portion: .filtered, shown: "ERROR checkout", matchingLines: [0])
        let result = visible.prepare()
        MaintenanceSmoke.check(result?.evidence.text == visible.shown
                               && result?.anchor?.lines.first?.bytes.lowerBound == 0,
                               "filtered snippets omit hidden timestamps but still point to the full source line")
        let empty = AILogRequest(source: source, portion: .warnings, shown: "INFO hidden", matchingLines: [0])
        MaintenanceSmoke.check(empty.prepare() == nil, "a warning filter with no matches never includes unfiltered records")
        print("PASS AI sensitive fields, strict masking, filtered log boundaries and citations")
    }
}
