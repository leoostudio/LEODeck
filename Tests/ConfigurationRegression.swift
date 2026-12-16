import Foundation

extension MaintenanceSmoke {
    static func verifyYAMLEditing() async throws {
        let sample = """
        ---
        spec:
          list: ['a:b', true, 42, null]
          url: https://example.com/#keep # actual comment
          script: |-
            # belongs to the string: true
          more: >2-
            line: 1
          "quoted-key": "keep # and :"
          broken: "typing
        """
        let source = sample as NSString
        let tokens = YAMLSyntax.tokens(in: sample)
        func has(_ kind: YAMLSyntax.Kind, _ text: String) -> Bool {
            tokens.contains { $0.kind == kind && source.substring(with: $0.range) == text }
        }
        check(has(.directive, "---") && has(.key, "\"quoted-key\"") && has(.number, "42")
              && has(.literal, "true") && has(.literal, "null"), "YAML syntax categories")
        check(has(.string, "'a:b'") && has(.string, "https://example.com/#keep") && has(.comment, "# actual comment")
              && has(.string, "# belongs to the string: true") && has(.string, "line: 1")
              && has(.string, "\"typing"), "YAML comments, block content and unfinished quotes")

        let unicode = "apiVersion: v1\r\nspec: {\"中😀\": 1, value: 2, value: 3}\r\n"
        do {
            _ = try await ConfigurationYAMLParser.parseEditing(unicode, resource: true)
            check(false, "YAML duplicate key rejected")
        } catch let issue as YAMLDiagnostic {
            let source = unicode as NSString
            let lines = YAMLSourceLines(source)
            let location = issue.position.flatMap { lines.range(at: $0, in: source)?.location }
            check(issue.position?.line == 2 && location == source.range(of: "value: 3").location,
                  "YAML duplicate key points to the second key after CJK and emoji using UTF-16")
            check(lines.starts.last == source.length && lines.number(at: source.length) == 3, "YAML CRLF and trailing line")
        }
        do {
            _ = try await ConfigurationYAMLParser.parseEditing("spec: [1,\n", resource: true)
            check(false, "YAML unfinished list rejected")
        } catch let issue as YAMLDiagnostic {
            check(issue.position?.line == 2, "YAML parser diagnoses malformed syntax")
        }
        do {
            _ = try await ConfigurationYAMLParser.parseEditing("date: 2026-11-30\n", resource: true)
            check(false, "YAML cannot convert a native date to Kubernetes JSON")
        } catch let issue as YAMLDiagnostic {
            check(issue.position == YAMLPosition(line: 1, column: 7), "YAML unsupported scalar points to the value")
        }
        do {
            _ = try await ConfigurationYAMLParser.renderResource(Data(#"{"ratio":0.1234567890123456789}"#.utf8))
            check(false, "Rendering must not round an unrelated field in the original resource")
        } catch let issue as YAMLDiagnostic {
            check(issue.localizedDescription.contains("精度"), "Explain server value precision loss")
        }
        for number in ["0.1234567890123456789", "!!float 0.1234567890123456789"] {
            do {
                _ = try await ConfigurationYAMLParser.parseEditing("spec:\n  ratio: " + number, resource: true)
                check(false, "Reject a draft that would silently round a number")
            } catch let issue as YAMLDiagnostic {
                check(issue.position?.line == 2, "Show the affected line for a lossy number")
            }
        }
        let rendered = try await ConfigurationYAMLParser.renderResource(Data(#"{"ratio":0.125,"id":9007199254740993,"name":"0.1234567890123456789"}"#.utf8))
        let parsed = try await ConfigurationYAMLParser.parseEditing(rendered, resource: true)
        let values = try YAMLMergeEngine.object(parsed.data)
        check(values["ratio"] as? Double == 0.125 && values["id"] as? Int == 9007199254740993 &&
              values["name"] as? String == "0.1234567890123456789", "Safe decimals, integers and strings survive conversion")

        let metadata = KubernetesConfiguration.Metadata(name: "sample", namespace: "qa", uid: "fixture", resourceVersion: "1")
        let config = KubernetesConfiguration(kind: "ConfigMap", metadata: metadata, type: nil,
                                             data: nil, binaryData: nil, immutable: nil)
        let header = "apiVersion: v1\nkind: ConfigMap\nmetadata: {name: sample, namespace: qa}\n"
        do {
            _ = try await config.parseYAML(header + "data:\n  app.flag: true\n", operation: .edit)
            check(false, "ConfigMap rejects boolean values")
        } catch let issue as YAMLDiagnostic {
            check(issue.field == ["data", "app.flag"] && issue.position == YAMLPosition(line: 5, column: 3),
                  "ConfigMap data type failure points to the exact dotted key")
        }
        let accepted = try await config.parseYAML(header + "data:\n  app.flag: 'true'\n", operation: .edit)
        check(accepted.entries.first?.value == "true", "ConfigMap accepts a quoted boolean as text")
        let secret = KubernetesConfiguration(kind: "Secret", metadata: metadata, type: "Opaque",
                                             data: nil, binaryData: nil, immutable: nil)
        do {
            let source = header.replacingOccurrences(of: "ConfigMap", with: "Secret") + "data:\n  token: 'unsafe-fixture'\n"
            _ = try await secret.parseYAML(source, operation: .edit)
            check(false, "Secret rejects invalid base64")
        } catch let issue as YAMLDiagnostic {
            check(issue.field == ["data", "token"] && issue.position == YAMLPosition(line: 5, column: 3)
                  && !issue.localizedDescription.contains("unsafe-fixture"), "Secret validation locates the key without exposing values")
        }
        print("PASS YAML highlighting, Unicode diagnostics and configuration validation")
    }

    static func verifyFocusedConfiguration(in root: URL) async throws {
        let metadata = KubernetesConfiguration.Metadata(name: "test", namespace: "qa", uid: "fixture", resourceVersion: "4")
        let config = KubernetesConfiguration(kind: "ConfigMap", metadata: metadata, type: nil,
                                             data: ["level": "info", "keep": "value"], binaryData: nil, immutable: nil)
        let edit = ConfigurationEntry(section: .data, format: .text, key: "level", value: "debug")
        let yaml = ConfigurationEntry(section: .data, format: .text, key: "application.YML", value: "port: 8080")
        let multiline = ConfigurationEntry(section: .data, format: .text, key: "script", value: "first\nsecond")
        let long = ConfigurationEntry(section: .data, format: .text, key: "long", value: String(repeating: "a", count: 121))
        check(edit.supportsInlineEditing && yaml.configurationKey.syntax == .yaml && !yaml.supportsInlineEditing
              && !multiline.supportsInlineEditing && !long.supportsInlineEditing,
              "only short, single-line text keys use inline editing, including when YAML has just one line")
        let review = try config.reviewEntry(edit, replacing: edit.configurationKey)
        check(review.changes.count == 1 && review.changes[0].old == "info" && review.changes[0].new == "debug",
              "single-key review leaves unrelated keys out of the diff")
        let add = ConfigurationEntry(section: .binaryData, format: .base64, key: "new", value: "AA==")
        let added = try config.reviewEntry(add, replacing: nil)
        check(added.changes.count == 1 && added.changes[0].operation == .add, "single key can create a missing binaryData section")
        do {
            _ = try config.reviewEntry(.init(section: .binaryData, format: .base64, key: "level", value: "AA=="), replacing: nil)
            check(false, "add refuses a duplicate in the other section")
        } catch ConfigurationFailure.duplicateKey {}
        do {
            _ = try config.reviewEntry(edit, replacing: .init(section: .data, name: "missing"))
            check(false, "replacement refuses a mismatched key")
        } catch ConfigurationFailure.conflict {}
        let secret = KubernetesConfiguration(kind: "Secret", metadata: metadata, type: "Opaque",
                                             data: ["token": "b2xk", "keep": "a2VlcA=="], binaryData: nil, immutable: nil)
        let token = ConfigurationEntry(section: .data, format: .text, key: "token", value: "new")
        let masked = try secret.reviewEntry(token, replacing: token.configurationKey)
        check(masked.changes.count == 1 && masked.changes[0].operation == .update
              && masked.changes[0].old == "" && masked.changes[0].new == "", "Secret replacement review carries masked markers only")
        let maxSize = 1024 * 1024
        let textAtLimit = String(repeating: "é", count: maxSize / 2)
        let fullConfig = KubernetesConfiguration(kind: "ConfigMap", metadata: metadata, type: nil,
                                                 data: ["full": textAtLimit], binaryData: nil, immutable: nil)
        _ = try fullConfig.review(fullConfig.entries, operation: .create)
        do {
            _ = try fullConfig.reviewEntry(add, replacing: nil)
            check(false, "Adding binary data to a ConfigMap at the byte limit must fail before submission")
        } catch ConfigurationFailure.dataTooLarge {}
        let fullSecret = ConfigurationEntry(section: .data, format: .base64, key: "data",
                                            value: Data(repeating: 0, count: maxSize).base64EncodedString())
        _ = try secret.review([fullSecret], operation: .create)
        do {
            _ = try secret.review([fullSecret, token], operation: .create)
            check(false, "Secret creation counts decoded bytes and rejects data exceeding the limit")
        } catch ConfigurationFailure.dataTooLarge {}
        print("PASS focused configuration changes and Secret redaction")
        try await verifyConfigurationCommands(config: config, secret: secret, in: root)
        try await verifyTLSMaterial(in: root)
    }

    private static func verifyConfigurationCommands(config: KubernetesConfiguration, secret: KubernetesConfiguration, in root: URL) async throws {
        let payload = root.appendingPathComponent("configuration-command-input.json")
        let invocation = root.appendingPathComponent("configuration-command-target.txt")
        let fixture = root.appendingPathComponent("configuration command fixture")
        try Data("""
        #!/bin/sh
        printf '%s\\n' "$KUBECONFIG" "$@" > \(Shell.quote(invocation.path))
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --patch-file=*) exec /bin/cat "${1#*=}" > \(Shell.quote(payload.path));;
            esac
            shift
        done
        /bin/cat > \(Shell.quote(payload.path))
        """.utf8).write(to: fixture)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
        let context = KubernetesContext(name: "fixture's context", context: .init(cluster: "fixture", user: "fixture", namespace: nil))
        let snapshot = root.appendingPathComponent("selected kubeconfig")
        let connection = KubernetesConnection(context: context, executable: fixture.path, environment: ["PATH": fixturePath],
                                              kubeconfigSnapshot: snapshot)
        let scope = KubernetesLookupScope(connection: connection, namespace: "qa")

        func run(_ command: String?) async throws -> Any {
            guard let command else { fatalError("Expected a configuration command") }
            let result = try await CommandRunner.runInMemory(.init(executable: "/bin/zsh", arguments: ["-c", command],
                                                                    environment: ["PATH": "/usr/bin:/bin"], workingDirectory: root))
            check(result.succeeded, "Copied command should run against the local fixture: \(result.errorText)")
            let args = try String(contentsOf: invocation, encoding: .utf8).split(separator: "\n").map(String.init)
            check(Array(args.prefix(5)) == [snapshot.path, "--context", context.name, "--namespace", "qa"],
                  "Copied command uses the captured kubeconfig, context, and namespace")
            return try JSONSerialization.jsonObject(with: Data(contentsOf: payload))
        }

        func checkPreconditions(_ patch: [[String: Any]]) {
            check(patch.first?["op"] as? String == "test" && patch.first?["path"] as? String == "/metadata/uid" &&
                  patch.first?["value"] as? String == "fixture" && patch.dropFirst().first?["op"] as? String == "test" &&
                  patch.dropFirst().first?["path"] as? String == "/metadata/resourceVersion" &&
                  patch.dropFirst().first?["value"] as? String == "4", "Copied patch checks the preview's UID and version")
        }

        let value = "new 'value' $(false)\nsecond line"
        let level = ConfigurationKey(section: .data, name: "level")
        let edit = ConfigurationEntry(section: .data, format: .text, key: level.name, value: value)
        let update = try config.reviewEntry(edit, replacing: level)
        let updatePatch = try await run(update.terminalCommand(in: scope)) as! [[String: Any]]
        checkPreconditions(updatePatch)
        check(updatePatch.count == 3 && updatePatch.last?["value"] as? String == value,
              "ConfigMap command preserves shell metacharacters and multiline values")

        let token = ConfigurationEntry(section: .data, format: .text, key: "token", value: "secret-draft-marker")
        let added = ConfigurationEntry(section: .data, format: .text, key: "extra", value: "secret-add-marker")
        let review = try secret.review([token, added]).hidingSecretValues()
        let commandLine = review.terminalCommand(in: scope) ?? ""
        let template = review.terminalPatchTemplate ?? ""
        let forbidden = [token.value, added.value, Data(token.value.utf8).base64EncodedString(),
                         Data(added.value.utf8).base64EncodedString(), "b2xk", "a2VlcA=="]
        check(forbidden.allSatisfy { !template.contains($0) && !commandLine.contains($0) },
              "Secret command and patch template never copy old or new data, even encoded")
        check(commandLine.contains("--patch-file=./secret-patch.json") && !commandLine.contains("python"),
              "Secret command runs kubectl directly with a user-provided patch file")
        let file = root.appendingPathComponent(ConfigurationReview.secretPatchFilename)
        let bytes = Data([0, 0xff, 0x0a])
        try Data(template.replacingOccurrences(of: "<BASE64>", with: bytes.base64EncodedString()).utf8).write(to: file)
        let secretPatch = try await run(commandLine) as! [[String: Any]]
        checkPreconditions(secretPatch)
        check(secretPatch.count == 5 && secretPatch.contains { $0["op"] as? String == "remove" && $0["path"] as? String == "/data/keep" } &&
              secretPatch.filter { $0["value"] as? String == bytes.base64EncodedString() }.count == 2,
              "Secret patch file passes binary values, updates changed keys, and supports removals")

        let emptySecret = KubernetesConfiguration(kind: "Secret", metadata: secret.metadata, type: "Opaque",
                                                   data: [:], binaryData: nil, immutable: nil)
        let firstSecretKey = try emptySecret.reviewEntry(token, replacing: nil)
        let firstTemplate = firstSecretKey.terminalPatchTemplate ?? ""
        try Data(firstTemplate.replacingOccurrences(of: "<BASE64>", with: bytes.base64EncodedString()).utf8).write(to: file)
        let firstPatch = try await run(firstSecretKey.terminalCommand(in: scope)) as! [[String: Any]]
        check(firstPatch.last?["path"] as? String == "/data" &&
              (firstPatch.last?["value"] as? [String: String]) == ["token": bytes.base64EncodedString()],
              "Secret templates can create the first data key")

        let remove = try secret.reviewRemoving(token.configurationKey)
        let removalPatch = try await run(remove.terminalCommand(in: scope)) as! [[String: Any]]
        checkPreconditions(removalPatch)
        check(removalPatch.count == 3 && removalPatch.last?["op"] as? String == "remove" &&
              removalPatch.last?["path"] as? String == "/data/token" && removalPatch.last?["value"] == nil &&
              remove.changes.first?.old == "", "Removing a Secret key sends only its path and masks the old value")
        let immutable = KubernetesConfiguration(kind: "ConfigMap", metadata: config.metadata, type: nil,
                                                 data: config.data, binaryData: nil, immutable: true)
        do {
            _ = try immutable.reviewRemoving(level)
            check(false, "An immutable ConfigMap cannot remove a key")
        } catch ConfigurationFailure.immutable {}

        let reference = DesktopResourceReference(kind: .secrets, name: "test", namespace: "qa", uid: "fixture")
        let deletion = ResourceMutationRequest(action: .delete, target: MaintenanceTarget(connection: connection, resource: reference),
                                               workspaceNamespace: .all)
        let preview = ResourceMutationPreview(requestID: deletion.id,
            identity: .init(apiVersion: "v1", kind: "Secret", uid: "fixture", version: "4"),
            yaml: nil, original: nil, job: nil, jobName: nil)
        let command = ResourceMutations.configurationDeletionTerminalCommand(deletion, preview: preview)
        let options = try await run(command) as! [String: Any]
        check(command?.contains("/api/v1/namespaces/qa/secrets/test") == true &&
              (options["preconditions"] as? [String: String]) == ["uid": "fixture", "resourceVersion": "4"],
              "Removing a whole Secret passes the reviewed UID and version in DeleteOptions")
        print("PASS copied ConfigMap and Secret patches, Secret file templates, and guarded resource deletion")
    }

    private static func verifyTLSMaterial(in root: URL) async throws {
        func openssl(_ arguments: [String]) async throws -> Data {
            let result = try await CommandRunner.runInMemory(.init(executable: "/usr/bin/openssl", arguments: arguments, environment: [:]))
            check(result.succeeded && !result.truncated, "TLS fixture generation failed in \(arguments[0]): \(result.errorText)")
            return result.stdout
        }
        let certificate = root.appendingPathComponent("tls-fixture.crt")
        let key = root.appendingPathComponent("tls-fixture.key")
        let request = ["req", "-new", "-x509", "-nodes", "-subj", "/CN=localhost", "-days", "1"]
        _ = try await openssl(request + ["-newkey", "rsa:2048", "-keyout", key.path, "-out", certificate.path])
        let certificateBytes = try Data(contentsOf: certificate)
        let keyBytes = try Data(contentsOf: key)
        try await ConfigurationTLSMaterial.validate(certificate: certificateBytes, key: keyBytes)
        do {
            try await ConfigurationTLSMaterial.validate(certificate: certificateBytes, key: Data("invalid".utf8))
            check(false, "TLS validation refuses invalid private keys")
        } catch ConfigurationFailure.invalidTLSPrivateKey {}
        let alternate = try await openssl(["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048"])
        do {
            try await ConfigurationTLSMaterial.validate(certificate: certificateBytes, key: alternate)
            check(false, "TLS validation refuses mismatched pairs")
        } catch ConfigurationFailure.mismatchedTLSKey {}
        _ = try await openssl(request + ["-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1",
                                         "-keyout", key.path, "-out", certificate.path])
        try await ConfigurationTLSMaterial.validate(certificate: Data(contentsOf: certificate), key: Data(contentsOf: key))

        // This certificate uses an Ed25519 key derived from a deterministic test seed.
        let ed25519Certificate = Data("""
            -----BEGIN CERTIFICATE-----
            MIIBRzCB+qADAgECAgEBMAUGAytlcDAjMSEwHwYDVQQDDBhMRU9EZWNrIFRMUyBU
            ZXN0IEZpeHR1cmUwHhcNMjYxMjA0MDAyNTU2WhcNMjYxMjA1MDAyNTU2WjAjMSEw
            HwYDVQQDDBhMRU9EZWNrIFRMUyBUZXN0IEZpeHR1cmUwKjAFBgMrZXADIQADoQe/
            884Qvh1w3RjnS8CZZ+TWMJulDV8d3IZkElUxuKNTMFEwHQYDVR0OBBYEFP2Bpttk
            1vr39wLAeXGoLCXB3DyQMB8GA1UdIwQYMBaAFP2Bpttk1vr39wLAeXGoLCXB3DyQ
            MA8GA1UdEwEB/wQFMAMBAf8wBQYDK2VwA0EAvJ9NNbKDsAqw9Ql0l3BL0OsP+AEc
            IlU2gp0nPrIC2KE6Fi4uuapq0pidbYisLSbv1lwRJCPsUAf70F2BVuUBCQ==
            -----END CERTIFICATE-----

            """.utf8)
        let seed = Data((0..<32).map(UInt8.init))
        func ed25519PEM(seed: Data) -> Data {
            let size = UInt8(seed.count)
            let pkcs8Header = Data([0x30, 14 + size, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b,
                                    0x65, 0x70, 0x04, 2 + size, 0x04, size])
            return Data("-----BEGIN PRIVATE KEY-----\n\((pkcs8Header + seed).base64EncodedString())\n-----END PRIVATE KEY-----\n".utf8)
        }
        let ed25519Key = ed25519PEM(seed: seed)
        try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate + certificateBytes, key: ed25519Key)
        let windowsPEM = Data(String(decoding: ed25519Key, as: UTF8.self).replacingOccurrences(of: "\n", with: "\r\n").utf8)
        try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate, key: windowsPEM)
        do {
            try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate, key: ed25519PEM(seed: Data(repeating: 7, count: 32)))
            check(false, "Ed25519 TLS validation refuses an unrelated Ed25519 key")
        } catch ConfigurationFailure.mismatchedTLSKey {}
        do {
            try await ConfigurationTLSMaterial.validate(certificate: certificateBytes + ed25519Certificate, key: ed25519Key)
            check(false, "Ed25519 TLS validation must match the first certificate in the chain")
        } catch ConfigurationFailure.mismatchedTLSKey {}
        do {
            try await ConfigurationTLSMaterial.validate(certificate: ed25519Certificate, key: ed25519PEM(seed: seed.dropLast()))
            check(false, "Ed25519 TLS validation refuses a malformed PKCS#8 seed")
        } catch ConfigurationFailure.invalidTLSPrivateKey {}

        let parameters = root.appendingPathComponent("tls-fixture.dsa-parameters")
        _ = try await openssl(["dsaparam", "-out", parameters.path, "1024"])
        _ = try await openssl(["gendsa", "-out", key.path, parameters.path])
        _ = try await openssl(request + ["-key", key.path, "-out", certificate.path])
        let dsaCertificate = try Data(contentsOf: certificate)
        let dsaPrivateKey = try Data(contentsOf: key)
        let dsaPKCS8 = try await openssl(["pkcs8", "-topk8", "-nocrypt", "-in", key.path])
        for dsaKey in [dsaPrivateKey, dsaPKCS8] {
            do {
                try await ConfigurationTLSMaterial.validate(certificate: dsaCertificate, key: dsaKey)
                check(false, "TLS validation rejects a matching DSA pair regardless of its key encoding")
            } catch ConfigurationFailure.unsupportedTLSDSAKey {}
        }
        print("PASS TLS PEM validation for RSA, ECDSA, Ed25519, and unsupported DSA keys")
    }
}
