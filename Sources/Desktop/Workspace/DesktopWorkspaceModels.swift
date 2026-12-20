import Combine
import Foundation
import Observation
import SwiftUI

/// A window owns at most one editing sheet. Keep only its identity here,
/// never the draft text or any material from a Secret.
final class StudioEditorSession: ObservableObject {
    @Published private(set) var pinnedLanguage: StudioLanguage?
    private(set) var draftID: UUID?

    var hasDraft: Bool { draftID != nil }

    func protect(_ id: UUID, active: Bool) {
        guard active else {
            guard draftID == id else { return }
            draftID = nil
            pinnedLanguage = nil
            return
        }
        guard draftID != id else { return }
        draftID = id
        pinnedLanguage = StudioLanguage.preference.resolved()
    }

    func protects(_ id: UUID?) -> Bool { id != nil && id == draftID }
}

struct DesktopConfigurationEdit: Identifiable {
    enum Action {
        case editResource(startsInYAML: Bool)
        case addKey
        case changeKey(ConfigurationKey)
        case removeKey(ConfigurationKey)
        case create(DesktopResourceKind)
    }

    let id = UUID()
    let connection: DesktopConnection
    let reference: DesktopResourceReference?
    let workspaceNamespace: DesktopNamespace
    let action: Action

    var creationKind: DesktopResourceKind? {
        if case .create(let kind) = action { return kind }
        return nil
    }

    var kind: DesktopResourceKind? { creationKind ?? reference?.kind }
}

struct DesktopConfigurationFocus {
    let id = UUID()
    let connection: DesktopConnection
    let reference: DesktopResourceReference
    let key: ConfigurationKey
}

struct DesktopTerminalAction: Identifiable {
    let id = UUID()
    let preset: CommandPreset
    let connection: DesktopConnection
    let namespace: String
    let resource: KubernetesResource
    let containers: [String]
    var reference: DesktopResourceReference? = nil
}

enum DesktopInspectorTab: String, CaseIterable, Identifiable {
    case overview = "概览"
    case data = "数据"
    case metadata = "元数据"
    case events = "事件"
    case yaml = "YAML"
    case describe = "Describe"
    case rollout = "发布"
    case relations = "关联资源"
    case ingressSettings = "Ingress 设置"
    case versions = "版本"
    case schema = "Schema"

    var id: Self { self }

    func title(in language: StudioLanguage = .preference) -> String {
        StudioTranslations.lookup(self == .describe ? "资源描述" : rawValue, language: language)
    }

    func configurationVersion(for row: DesktopResourceRow) -> String? {
        guard self == .data || self == .yaml, row.reference.kind.configurationKind != nil else { return nil }
        return row.resourceVersion
    }
}

struct DesktopResourceInspection: Identifiable {
    struct LoadKey: Equatable {
        let inspection: UUID
        let revision: Int
    }

    let id = UUID()
    var target: DesktopResourceReference
    let connection: DesktopConnection
    var row: DesktopResourceRow?
    var issue: String?
    var loadedRevision: Int?
    var focusPodResources = false

    func loadKey(revision: Int) -> LoadKey { .init(inspection: id, revision: revision) }
}

@Observable
final class DesktopWorkloadInspectorState {
    enum Section { case replicas, history, parameters, events, troubleshooting, relations, metadata, raw }

    let resource: DesktopResourceReference
    var openSections: Set<Section> = []
    var output: DesktopInspectorTab = .yaml
    var warningsOnly = false
    var expandedEvents: Set<DesktopResourceRow.ID> = []
    @ObservationIgnored var scrollOffsets: [DesktopInspectorTab: Double] = [:]

    init(resource: DesktopResourceReference) { self.resource = resource }
}

enum DesktopInspectionSource: Equatable {
    case finder, relation
}

enum DesktopSessionTab: String, CaseIterable, Identifiable {
    case logs = "容器日志"
    case terminal = "终端会话"
    case localTerminal = "本地终端"
    case forwards = "端口转发"
    case activity = "操作记录"

    var id: Self { self }
}

enum DesktopSessionIssueTarget: Hashable {
    case log(UUID, DesktopLogSession.Issue)
    case container(UUID)
    case localTerminal, localScope
    case forward(UUID)
    case activity(UUID)

    var tab: DesktopSessionTab {
        switch self {
        case .log: .logs
        case .container: .terminal
        case .localTerminal, .localScope: .localTerminal
        case .forward: .forwards
        case .activity: .activity
        }
    }
}

struct DesktopActivityDetailRequest: Equatable {
    let recordID: MaintenanceRecord.ID
    private let token = UUID()
}

struct DesktopSessionIssue: Identifiable, Equatable {
    let target: DesktopSessionIssueTarget
    let title: String
    var scope: String? = nil
    let reason: String
    let severity: StudioStatusSeverity
    var date: Date? = nil
    var id: DesktopSessionIssueTarget { target }

    private struct DuplicateKey: Hashable {
        let tab: DesktopSessionTab
        let title: String
        let scope: String?
        let reason: String
        let severity: StudioStatusSeverity
        let second: TimeInterval
    }

    private var duplicateKey: DuplicateKey? {
        guard let date else { return nil }
        return .init(tab: target.tab, title: title, scope: scope, reason: reason, severity: severity,
                     second: floor(date.timeIntervalSinceReferenceDate))
    }

    static func duplicateOrdinals(in issues: [Self]) -> [ID: Int] {
        let groups = Dictionary(grouping: issues, by: \.duplicateKey)
        var ordinals: [ID: Int] = [:]
        for (key, matches) in groups where key != nil && matches.count > 1 {
            for (index, issue) in matches.enumerated() {
                ordinals[issue.id] = index + 1
            }
        }
        return ordinals
    }
}

@MainActor @Observable
final class DesktopDialogs {
    var groupLogs: DesktopGroupLogRequest?
    var batchRequest: BatchResourceRequest?
    var nodeMaintenance: NodeMaintenanceRequest?
    var podRebuild: PodRebuildRequest?
    var resourceMutation: ResourceMutationRequest? {
        didSet {
            if let id = oldValue?.id, resourceMutation?.id != id { editorSession.protect(id, active: false) }
        }
    }
    var configurationEdit: DesktopConfigurationEdit? {
        didSet {
            if let id = oldValue?.id, configurationEdit?.id != id { editorSession.protect(id, active: false) }
        }
    }
    var terminalAction: DesktopTerminalAction?
    var containerRequest: DesktopContainerRequest?
    var maintenanceRequest: MaintenanceRequest?
    var menuBarMaintenanceChoice: MenuBarMaintenanceChoice?
    var snapshotRequest: DesktopSnapshotRequest?
    var podActionError: String?
    var preferredConfigurationKeyWidth: CGFloat?
    var configurationCreationMessage: String?
    var configurationFocus: DesktopConfigurationFocus?
    let editorSession = StudioEditorSession()
}

struct DesktopPaneState: Equatable {
    var sessionsVisible = false
    var showingInspector = true
    var showingAssistant = false
    var assistantTabSelected = false
    var compactSessionLayout = false
    var assistantFocused = false
    var assistantShare: CGFloat = 0.52
    var tabbedAssistant: Bool { compactSessionLayout || assistantFocused || sessionPaneExpanded }
    static let assistantWidthKey = "desktop.ai.sidebarWidth"
    var preferredAssistantWidth: CGFloat?
    func rememberAssistantWidth() {
        UserDefaults.standard.set(preferredAssistantWidth.map { Double($0) }, forKey: Self.assistantWidthKey)
    }

    func assistantWidth(in width: CGFloat) -> CGFloat {
        let preferred = preferredAssistantWidth ?? min(480, floor(width * 0.4))
        return min(max(420, preferred), max(0, min(640, width - 440)))
    }

    func logPaneWidth(_ width: CGFloat) -> CGFloat {
        min(max(0, width - 460), max(400, floor(width * (1 - assistantShare))))
    }

    mutating func resizeAssistant(width: CGFloat, logs: CGFloat) {
        guard width >= 860 else { return }
        assistantShare = 1 - min(width - 460, max(400, logs)) / width
    }
    var compactResourceLayout = false
    var compactInspectorOpen = false
    var catalogInspectorCompactLayout = false
    var showingSidebar = true
    var sidebarHasRoom = false
    var prefersSidebarLabels = UserDefaults.standard.object(forKey: "desktop.sidebarLabels") as? Bool ?? true {
        didSet { UserDefaults.standard.set(prefersSidebarLabels, forKey: "desktop.sidebarLabels") }
    }
    var sessionPaneExpanded = false
}
