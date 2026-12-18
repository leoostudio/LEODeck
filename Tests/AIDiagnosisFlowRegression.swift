import Foundation

@MainActor
enum AIDiagnosisFlowRegression {
    static func run() async throws {
        let metadata = ["name": "checkout-api", "namespace": "team-blue", "uid": "initial", "resourceVersion": "1"]
        let spec: [String: Any] = ["containers": [["name": "worker-test"]]]
        guard let row = DesktopResourceRow(kind: .pods, object: ["metadata": metadata, "spec": spec,
                                                                "status": ["phase": "Pending"]]) else {
            throw DesktopReadError("Missing AI fixture row")
        }
        let snapshot = try AIPodSnapshot.pod(row: row, warnings: [])
        let context = KubernetesContext(name: "fixture", context: .init(cluster: "demo", user: "fixture", namespace: "team-blue"))
        let connection = DesktopConnection(context: context, executable: "/usr/bin/false", environment: [:])
        let scope = AIPodScope(connection: connection, workspaceNamespace: .named("team-blue"), pod: row.reference)
        let configuration = try AIModelConfiguration(address: "https://model.example.invalid/v1/chat/completions", model: "fixture")
        let builder = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: .init(strict: true))
        let request = try builder.build(configuration: .api(configuration),
            question: "checkout-api team-blue worker-test 10.0.0.1 --password exampleValue", evidence: snapshot.evidence,
            notices: [], logTime: nil, history: [], changes: [], language: .english)
        let payload = request.messages.last!.content
        MaintenanceSmoke.check(["team-blue", "checkout-api", "worker-test", "10.0.0.1", "exampleValue"]
            .allSatisfy { !payload.contains($0) }, "strict privacy masks identifiers and credentials in all request fields")
        let response = #"{"summary":"checkout-api at 10.0.0.1","evidenceIDs":["S1"],"nextSteps":["Check worker-test"]}"#
        let diagnosis = try AIDiagnosis.decode(response, allowedIDs: ["S1"], mask: builder.mask)
        MaintenanceSmoke.check(!diagnosis.summary.contains("checkout-api") && !diagnosis.summary.contains("10.0.0.1")
            && !diagnosis.nextSteps[0].contains("worker-test"), "strict privacy masks model outputs reused in later turns")
        let blocked = AIRequestBuilder(scope: scope, snapshot: snapshot, policy: .init(offlineOnly: true))
        let network = try blocked.build(configuration: .api(configuration), question: "Check", evidence: snapshot.evidence,
                                        notices: [], logTime: nil, history: [], changes: [], language: .english)
        MaintenanceSmoke.check(!network.canSend && network.issue != nil, "offline policy blocks network requests")
        let defaultsName = "AIDiagnosisFlowRegression." + UUID().uuidString
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let policy = AIPrivacyPolicy(strict: true, offlineOnly: true, confirmExternal: true)
        policy.save(connection, to: defaults)
        let other = DesktopConnection(context: .init(name: "fixture", context: .init(cluster: "other", user: "fixture")),
                                      executable: "/usr/bin/false", environment: [:])
        MaintenanceSmoke.check(AIPrivacyPolicy.load(connection, from: defaults) == policy
            && AIPrivacyPolicy.load(other, from: defaults) == .init(), "privacy policy survives reopening and is cluster-specific")
        func scoped(_ path: String, _ server: String) -> DesktopConnection {
            var result = connection
            result.preferenceScope = .init(kubeconfig: path, context: "fixture", cluster: "demo", user: "fixture",
                                           definitionSources: nil, preferenceTarget: server)
            return result
        }
        policy.save(scoped("first", "server-a"), to: defaults)
        MaintenanceSmoke.check(AIPrivacyPolicy.load(scoped("second", "server-a"), from: defaults) == policy
            && AIPrivacyPolicy.load(scoped("first", "server-b"), from: defaults) == .init(),
            "a verified cluster keeps its policy across aliases without applying it to a replacement server")

        var evidence = [AIEvidence(id: "S1", kind: .status, title: "Status", text: String(repeating: "x", count: 4096))]
        for i in 1...15 {
            evidence.append(.init(id: "E\(i)", kind: .event, title: "FailedScheduling", text: String(repeating: "e", count: 512)))
        }
        evidence.append(.init(id: "L1", kind: .log, title: "Selection", text: String(repeating: "z", count: 8192)))
        let answer = AIDiagnosis(summary: String(repeating: "a", count: 2600), evidenceIDs: ["S1"], nextSteps: [], missingInformation: nil)
        let turn = AIDiagnosisTurn(configuration: .api(configuration), input: request.input, diagnosis: answer, log: nil)
        let full = try builder.build(configuration: .api(configuration), question: String(repeating: "q", count: 2048),
                                     evidence: evidence, notices: [], logTime: Date(), history: [turn, turn],
                                     changes: [], language: .simplifiedChinese)
        let body = try AIChatCompletionsClient.requestData(model: configuration.model, messages: full.messages)
        MaintenanceSmoke.check(full.canSend && full.requiresConfirmation && !request.requiresConfirmation
            && full.byteCount == body.count && body.count <= AIModelLimits.request
            && full.historyCount == 0 && full.input.evidence.count < evidence.count && full.input.evidence.last == evidence.last
            && full.input.evidence.first == evidence.first && full.notices.count >= 2,
            "actual encoded budget drops old turns then low-priority warnings while keeping selected logs and state")
        let preset = AIAPIPreset.openAI
        let strict = try AIModelConfiguration(address: preset.endpoint, model: preset.model, credentialID: UUID())
        let preview = try builder.build(configuration: .api(strict), question: String(repeating: "q", count: 2048),
                                        evidence: evidence, notices: [], logTime: Date(), history: [turn, turn],
                                        changes: [], language: .simplifiedChinese)
        let encoded = try AIChatCompletionsClient.requestData(model: strict.model, messages: preview.messages, configuration: strict)
        let generic = try AIChatCompletionsClient.requestData(model: strict.model, messages: preview.messages)
        MaintenanceSmoke.check(preview.canSend && preview.byteCount == encoded.count && encoded.count > generic.count
            && preview.historyCount == 0 && preview.input.evidence.last == evidence.last && preview.input.evidence.first == evidence.first,
            "preview includes the schema in the wire budget before trimming events")
        let escaped = AIEvidence(id: "L1", kind: .log, title: "Selection", text: String(repeating: "\"", count: 8192))
        let oversized = try builder.build(configuration: .api(configuration), question: "Check", evidence: [escaped],
                                           notices: [], logTime: Date(), history: [], changes: [], language: .english)
        MaintenanceSmoke.check(!oversized.fits && !oversized.canSend && oversized.input.evidence == [escaped],
                               "escaped payload must never silently shorten a user selection")
        MaintenanceSmoke.check(DesktopResourceKind.secrets.aiResourceTitle == nil && DesktopResourceKind.configmaps.aiResourceTitle == nil,
                               "configuration values are not supported AI targets")
        let kinds: [DesktopResourceKind] = [.deployments, .replicasets, .statefulsets, .daemonsets, .jobs, .cronjobs,
                                             .services, .ingresses, .persistentvolumeclaims, .nodes, .namespaces]
        for kind in kinds {
            var info = metadata
            if kind.clusterScoped { info.removeValue(forKey: "namespace") }
            let obj: [String: Any] = ["metadata": (info as [String: Any]).merging(["annotations": ["data": "excluded-field"]] as [String: Any]) { a, _ in a },
                                      "spec": ["replicas": 3], "status": ["phase": "Pending"]]
            guard let resource = DesktopResourceRow(kind: kind, object: obj) else { throw DesktopReadError("Missing \(kind.title) fixture") }
            let status = AIResourceDiagnosis.status(resource)
            MaintenanceSmoke.check(kind.aiResourceTitle != nil && !status.text.contains("excluded-field") && status.id == "S1",
                                   "allowlisted \(kind.title) diagnostic omits arbitrary annotations")
        }
        print("PASS AI cluster privacy, serialized request budgets, evidence retention and resource summaries")
    }
}
