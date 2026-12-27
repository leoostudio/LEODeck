import Foundation

@MainActor
enum ContextToolRegression {
    static func run() async throws {
        let document = """
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: api
        spec:
          replicas: 1
        """
        let other = document.replacingOccurrences(of: "name: api", with: "name: api\n  namespace: ops")
        let custom = document.replacingOccurrences(of: "apps/v1", with: "custom.example.org/v1")
        let old = [document, other, custom].joined(separator: "\n---\n")
        let result = try await DesktopHelmComparison.compare(previous: old,
            current: old.replacingOccurrences(of: "replicas: 1", with: "replicas: 2"),
            tab: .manifest, releaseNamespace: "qa")
        guard result.paths.count == 3, result.workloads.count == 2,
              Set(result.workloads.map(\.namespace)) == ["qa", "ops"],
              result.workloads.allSatisfy({ $0.kind == .deployments && $0.name == "api" && $0.uid == nil }) else {
            throw DesktopReadError("Helm matches must distinguish namespace and API group")
        }
        let copy = document.replacingOccurrences(of: "replicas: 1", with: "selector:\n    matchLabels:\n      app: never-render")
        let changes = try await DesktopChangeChecklist.compareCopy(copy, copy.replacingOccurrences(of: "never-render", with: "private-label"))
        guard changes.contains(where: { $0.contains("spec.selector.matchLabels.app") }),
              !changes.joined().contains("never-render"), !changes.joined().contains("private-label"),
              (try? await DesktopChangeChecklist.compareCopy(copy, old)) == nil else {
            throw DesktopReadError("Duplicate preview must compare a single manifest using paths only")
        }
        print("PASS duplicate selector differences contain paths only and reject multi-document input")
        let pod = DesktopResourceReference(kind: .pods, name: "api", namespace: "qa", uid: "pod-1")
        let node = DesktopResourceReference(kind: .nodes, name: "worker", namespace: "", uid: "node-1")
        let yaml = MenuBarResourceRoute(kind: .pods, selecting: pod, showYAML: true)
        guard yaml.isValid(in: "qa"), !yaml.isValid(in: "ops"),
              !MenuBarResourceRoute(kind: .nodes, selecting: node, showYAML: true).isValid(in: "qa"),
              !MenuBarResourceRoute(kind: .pods, selecting: pod, showEvents: true, showYAML: true).isValid(in: "qa"),
              !MenuBarResourceRoute(kind: .pods, showYAML: true).isValid(in: "qa") else {
            throw DesktopReadError("Pod YAML handoff scope or destination")
        }
        let now = Date(timeIntervalSince1970: 900)
        func sample(_ offset: Double, _ boundary: Bool?) -> HealthSample {
            .init(date: now.addingTimeInterval(offset), ready: 1, total: 1, failures: 0, restarts: 0, startsSegment: boundary)
        }
        let history = [sample(-800, nil), sample(-100, nil), sample(-80, true), sample(-5, false)]
        guard MenuBarObservations.gaps(history, from: now.addingTimeInterval(-500), to: now, fallback: 60) == [2, 1] else {
            throw DesktopReadError("Health gaps must respect explicit segment boundaries")
        }
        let finding = HealthAlert(id: "pod", resource: pod, reason: "test", severity: .failure,
                                  since: now.addingTimeInterval(-10), members: [pod])
        var host = HealthAlert(id: "node", resource: node, reason: "test", severity: .failure,
                               since: now.addingTimeInterval(-20), relatedPods: [pod])
        guard MenuBarObservations.overlap(finding, node: host, end: now) == (finding.since...now),
              MenuBarObservations.overlap(finding, node: host, end: host.since) == nil else {
            throw DesktopReadError("Health correlation may only show overlapping time")
        }
        host.relatedPods = [.init(kind: .pods, name: "api", namespace: "qa", uid: "pod-2")]
        guard MenuBarObservations.overlap(finding, node: host, end: now) == nil else {
            throw DesktopReadError("Health correlation must reject replaced Pod UIDs")
        }
        print("PASS Helm workload identity, Pod inspector handoff, trend gaps and same-node incident windows")
    }
}
