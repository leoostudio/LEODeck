import Foundation

enum StudioStatusSeverity: Int, Sendable {
    case neutral, healthy, attention, failure
}

struct StudioStatus: Equatable, Sendable {
    let title: String
    let severity: StudioStatusSeverity

    var needsAttention: Bool { severity == .attention || severity == .failure }

    static func event(_ type: String) -> Self {
        .init(title: type.isEmpty ? studioText("未知") : type, severity: type == "Warning" ? .attention : .neutral)
    }

    static func resource(_ title: String, warning: Bool) -> Self {
        let severity: StudioStatusSeverity = switch title {
        case "Failed", "Error", "Lost", "Evicted", "NotReady", studioText("失败"): .failure
        case "Pending", "Released", "SchedulingDisabled", "Terminating", "Suspended": .attention
        case "Running", "Succeeded", "Complete", "Completed", "Bound", "Active", "Ready",
             studioText("就绪"), studioText("已完成"): .healthy
        case "", "Unknown", "–", "—", studioText("未知"): .neutral
        default: warning ? .attention : .neutral
        }
        return .init(title: title.isEmpty ? studioText("未知") : title, severity: severity)
    }
}

struct PodContainerStatus: Sendable {
    private static let failureReasons: Set<String> = [
        "CrashLoopBackOff", "ImagePullBackOff", "ErrImagePull", "CreateContainerConfigError",
        "CreateContainerError", "RunContainerError", "OOMKilled", "Error", "Evicted",
        "ContainerCannotRun", "InvalidImageName", "NodeLost", "Failed"
    ]

    let name: String
    let state: String?
    let reason: String?
    let exitCode: Int?
    let ready: Bool?
    var participatesInReadiness = true
    var isInitialization = false

    var presentationStatus: StudioStatus {
        let severity = Self.severity(state: state, reason: reason, exitCode: exitCode, ready: ready)
        let title: String
        if let reason, !reason.isEmpty { title = reason }
        else if let exitCode, exitCode != 0 { title = studioText("退出码 \(exitCode)") }
        else if state == "Running" && ready == false { title = studioText("未就绪") }
        else { title = state ?? studioText("未知") }
        return .init(title: title, severity: severity)
    }

    fileprivate static func severity(state: String?, reason: String?, exitCode: Int? = nil, ready: Bool?) -> StudioStatusSeverity {
        if let reason, failureReasons.contains(reason) { return .failure }
        if let exitCode, exitCode != 0 { return .failure }
        switch state {
        case "Failed": return .failure
        case "Succeeded": return .healthy
        case "Terminated": return exitCode == 0 || reason == "Completed" ? .healthy : .neutral
        case "Running": return ready.map { $0 ? .healthy : .attention } ?? .neutral
        case "Pending", "Waiting", "Terminating": return .attention
        default: return .neutral
        }
    }
}

struct PodHealth: Sendable {
    let phase: String
    let status: StudioStatus
    let blockingContainer: String?

    init(phase: String, reason: String?, readyCondition: String?, applicationReady: Bool?, containers: [PodContainerStatus]) {
        self.phase = phase
        let reason = reason.flatMap { $0.isEmpty ? nil : $0 }
        if phase == "Succeeded" || phase == "Terminating" || phase == "Failed" {
            status = .init(title: phase == "Failed" ? reason ?? phase : phase,
                           severity: PodContainerStatus.severity(state: phase, reason: nil, ready: nil))
            blockingContainer = nil
            return
        }

        let ready: Bool?
        switch readyCondition {
        case "True": ready = true
        case "False": ready = false
        case nil: ready = applicationReady
        default: ready = nil
        }
        let severity = PodContainerStatus.severity(state: phase, reason: reason, ready: ready)
        let active = containers.filter(\.participatesInReadiness)
        let candidates = (active.filter(\.isInitialization) + active.filter { !$0.isInitialization })
            .map { ($0.name, $0.presentationStatus) }
        let blocking = candidates.first { $0.1.severity == .failure } ?? candidates.first { $0.1.severity == .attention }
        if let blocking, blocking.1.severity.rawValue >= severity.rawValue,
           reason == nil || blocking.1.severity.rawValue > severity.rawValue {
            status = blocking.1
            blockingContainer = blocking.0
        } else {
            let title = reason ?? (phase == "Running" && ready == false ? studioText("未就绪") : phase)
            status = .init(title: title, severity: severity)
            blockingContainer = nil
        }
    }
}
