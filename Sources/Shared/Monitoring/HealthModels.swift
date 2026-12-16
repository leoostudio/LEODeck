import Foundation

struct HealthSettings: Codable, Equatable, Sendable {
    var background = false
    var economy = false
    var showBadge = true
    var showStatus = true
    var history = true
    var retentionHours = 24
    var notify = false
    var critical = true
    var warning = false
    var recovery = false
    var disconnected = false
    var repeatMinutes = 0
    var hideDetails = true

    var crashSeconds = 60
    var imageSeconds = 120
    var schedulingSeconds = 120
    var unreadySeconds = 180
    var restartCount = 3
    var nodeSeconds = 60
    var pressureSeconds = 180
}

struct HealthSample: Codable, Equatable, Sendable {
    let date: Date
    let ready: Int
    let total: Int
    let failures: Int
    let restarts: Int
}

struct HealthSummary: Equatable, Sendable {
    var updatedAt: Date?
    var error: String?
    var ready = 0
    var total = 0
    var waiting = 0
    var failures = 0
    var unknown = 0
    var completed = 0
    var terminating = 0
    var cordoned = 0
    var pressure = 0
    var affectedPods = 0
    var restarts = 0
    var available: Bool { updatedAt != nil && error == nil }
}

struct HealthAlert: Identifiable, Equatable, Sendable {
    let id: String
    let resource: DesktopResourceReference
    var reason: String
    var severity: StudioStatusSeverity
    var since: Date
    var recoveredAt: Date?
    var mutedUntil: Date?
    var node: String?
    var restarts = 0
    var members: [DesktopResourceReference] = []
    var relatedPods: [DesktopResourceReference] = []
}
