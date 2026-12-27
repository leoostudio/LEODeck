import Foundation

enum ContextHistoryRegression {
    typealias History = DesktopUsageHistory

    static func verify(pod: History.Scope, scaler: DesktopResourceRow) throws {
        func target(_ uid: String, revision: String = "4") throws -> DesktopResourceRow {
            guard let row = DesktopResourceRow(kind: .deployments, object: [
                "metadata": ["name": "api", "namespace": "qa", "uid": uid, "resourceVersion": revision]
            ]) else { throw DesktopReadError("Missing HPA target fixture") }
            return row
        }
        func scope(_ target: DesktopResourceRow) throws -> History.Scope {
            guard let scope = History.Scope(row: scaler, context: "local", target: target) else {
                throw DesktopReadError("Single CPU history needs a resolved workload")
            }
            return scope
        }
        let original = try scope(target("first"))
        let replaced = try scope(target("second"))
        let updated = try scope(target("first", revision: "5"))
        let times = (0...20).map { String(format: "2025-01-01T00:%02d:00Z", $0) }
        func data(_ identity: History.Scope, peak: ClosedRange<Int> = 5...15, reset: Bool = false) throws -> Data {
            let samples: [[String: Any]] = times.enumerated().map { index, time in
                if identity.kind == "Pod" {
                    return ["time": time, "cpuMilli": index == 10 ? 190 : 90, "memoryMiB": 80,
                            "restarts": reset && index == 14 ? 0 : 5 + index / 10]
                }
                return ["time": time, "replicas": 4, "utilizationPercent": index == 20 ? 25 : 90]
            }
            return try JSONSerialization.data(withJSONObject: [
                "scope": JSONSerialization.jsonObject(with: JSONEncoder().encode(identity)),
                "restartMode": "cumulative", "intervalSeconds": 60, "peakStart": times[peak.lowerBound], "peakEnd": times[peak.upperBound],
                "samples": samples
            ])
        }
        let series = try data(original)
        guard History.Scope(row: scaler, context: "local") == nil,
              (try? History.validate(series, for: replaced, created: nil)) == nil,
              (try? History.validate(series, for: updated, created: nil)) == nil,
              (try? History.validate(series, for: pod, created: nil)) == nil else {
            throw DesktopReadError("HPA history crossed a workload, revision or target UID boundary")
        }
        let usable = try History.validate(series, for: original, created: nil)
        let forecast = usable.forecast(target: 50, window: 60, limits: 1...10)
        let short = try History.validate(data(original, peak: 8...10), for: original, created: nil)
        guard usable.canPreview, usable.peakCount == 11, forecast?.raw == 2, forecast?.stabilized == 4,
              usable.forecast(target: 50, window: 1800, limits: 1...10) == nil, !short.canPreview,
              short.forecast(target: 50, window: 60, limits: 1...10) == nil else {
            throw DesktopReadError("HPA preview failed coverage or stabilization safeguards")
        }
        let complete = try History.validate(data(pod), for: pod, created: nil)
        let peakOnly = try History.validate(data(pod, peak: 0...20), for: pod, created: nil)
        let reset = try History.validate(data(pod, reset: true), for: pod, created: nil)
        guard complete.canPreview, complete.cpu?.p95 == 90, complete.cpu?.max == 190, complete.restarts == 2,
              !peakOnly.canPreview, reset.restarts == nil else {
            throw DesktopReadError("Pod peak coverage or cumulative restart delta was misleading")
        }
        print("PASS Pod peak coverage and restart resets, comparable Job templates and HPA target UID and revision")
    }
}
