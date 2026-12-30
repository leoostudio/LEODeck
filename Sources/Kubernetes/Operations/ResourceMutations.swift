import Foundation

enum ResourceMutation: String, CaseIterable, Identifiable, Sendable {
    case editYAML, editIngress, delete, triggerCronJob, configureCronSchedule, suspendCronJob, resumeCronJob

    var editsManifest: Bool { self == .editYAML || self == .editIngress }
    var changesCronSchedule: Bool { self == .configureCronSchedule || scheduleSuspended != nil }

    var scheduleSuspended: Bool? {
        switch self {
        case .suspendCronJob: true
        case .resumeCronJob: false
        default: nil
        }
    }

    func applies(to row: DesktopResourceRow) -> Bool {
        supports(row.reference.kind) && (scheduleSuspended.map { $0 != row.cronSuspended } ?? true)
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .editYAML: studioText("编辑 YAML")
        case .editIngress: studioText("编辑 Ingress")
        case .delete: studioText("删除资源")
        case .triggerCronJob: studioText("手动触发 CronJob")
        case .configureCronSchedule: studioText("配置周期")
        case .suspendCronJob: studioText("暂停 CronJob")
        case .resumeCronJob: studioText("恢复 CronJob")
        }
    }

    var icon: String {
        switch self {
        case .editYAML: "pencil.and.list.clipboard"
        case .editIngress: "slider.horizontal.3"
        case .delete: "trash"
        case .triggerCronJob: "play.circle"
        case .configureCronSchedule: "calendar.badge.clock"
        case .suspendCronJob: "pause.circle"
        case .resumeCronJob: "play.circle"
        }
    }

    func supports(_ kind: DesktopResourceKind) -> Bool {
        switch self {
        case .editYAML: kind.configurationKind == nil
        case .editIngress: kind == .ingresses
        case .delete: true
        case .triggerCronJob, .configureCronSchedule, .suspendCronJob, .resumeCronJob: kind == .cronjobs
        }
    }
}

enum CustomResourceEditMode: Equatable, Sendable {
    case yaml, metadata
}

struct ResourceMutationRequest: Identifiable, Sendable {
    var fromCrashLoop = false
    let id = UUID()
    let action: ResourceMutation
    let target: MaintenanceTarget
    let workspaceNamespace: DesktopNamespace
    var ingressFocus: IngressEditFocus? = nil
    var customResourceEditMode: CustomResourceEditMode? = nil
    var clusterEditMode: ClusterResourceEditMode? = nil
    var singleUse: ResourceMutationApproval? = nil

    var needsServerPreflight: Bool { action.editsManifest }
    var title: String { clusterEditMode?.title ?? action.title }
}

/// Kept only by a live confirmation panel. Copies of a request share one
/// approval, and two windows cannot submit against the same UID concurrently.
@MainActor
final class ResourceMutationApproval {
    private static var submitting = Set<String>()
    private var approved: (UUID, ResourceMutationIdentity, Data)?
    private var closed = false
    private(set) var attempted = false

    func approve(_ review: ResourceYAMLReview) throws {
        guard !closed, approved == nil, review.serverPreflightPassed else { throw ResourceMutationFailure.changedScope }
        approved = (review.requestID, review.identity, review.patch)
    }

    func cancel() {
        closed = true
        approved = nil
    }

    fileprivate func consume(_ review: ResourceYAMLReview) throws {
        defer { cancel() }
        guard !closed, let approved, approved == (review.requestID, review.identity, review.patch),
              Self.submitting.insert(review.identity.uid).inserted else { throw ResourceMutationFailure.conflict }
        attempted = true
    }

    fileprivate func finish(_ uid: String) {
        if attempted { Self.submitting.remove(uid) }
    }
}

struct ResourceMutationPreview: Sendable {
    let requestID: UUID
    let identity: ResourceMutationIdentity
    let yaml: String?
    let original: Data?
    let job: Data?
    let jobName: String?
    var schedule: String? = nil
    var cronTiming: DesktopCronJobTiming? = nil
    var podController: String? = nil
    var clusterQuotaUsage: [String: String] = [:]
    var autoscaler: DesktopHPADetails?
}

struct ResourceMutationIdentity: Sendable, Equatable {
    let apiVersion: String
    let kind: String
    let uid: String
    let version: String
}

struct ResourceYAMLReview: Sendable {
    let requestID: UUID
    let identity: ResourceMutationIdentity
    let patch: Data
    let before: String
    let after: String
    let fields: [String]
    fileprivate(set) var editedJSON: Data?
    fileprivate var metadataOnly = false
    fileprivate var checkedCustomMode: CustomResourceEditMode?
    var implicitScalar: YAMLPosition?
    var ingressChanges: [IngressConfiguration.Change] = []
    fileprivate(set) var serverPreflightPassed = false
    fileprivate(set) var clusterEditMode: ClusterResourceEditMode?
    fileprivate(set) var clusterDifferences: [ClusterEditDifference] = []

    var customResourcePreflightPassed: Bool { serverPreflightPassed && clusterEditMode == nil }
}

struct ResourceMetadataDraft: Equatable, Sendable {
    var labels: [String: String]
    var annotations: [String: String]
}

enum ResourceMutationFailure: LocalizedError {
    case targetChanged, conflict, manifestUnverified, protectedFields, noChanges, invalidJob, changedScope
    case schedulePermissionDenied, scheduleUnverified, jobUnverified, invalidCronExpression, legacyCronTimeZone
    case invalidMetadataKeys

    var maintenanceOutcome: MaintenanceRecord.Outcome {
        self == .scheduleUnverified || self == .jobUnverified || self == .manifestUnverified ? .attention : .failed
    }

    var errorDescription: String? {
        switch self {
        case .targetChanged: studioText("资源身份与所选目标不一致，可能已被替换。")
        case .conflict: studioText("资源在确认后已变更。请重新读取并核对目标。")
        case .manifestUnverified: studioText("无法核实修改是否生效。请重新读取并核对资源，避免重复提交。")
        case .protectedFields: studioText("请保留资源身份和受保护字段。状态由集群维护。")
        case .noChanges: studioText("没有需要保存的改动。")
        case .invalidJob: studioText("CronJob 缺少有效的 Job 模板。")
        case .changedScope: studioText("环境已切换，请重新选择资源。")
        case .schedulePermissionDenied: studioText("权限不足")
        case .scheduleUnverified: studioText("已提交调度变更，暂未能核实状态。请刷新资源。")
        case .jobUnverified: studioText("无法核实 Job 是否已创建。请先核对原 Job，避免重复触发。")
        case .invalidCronExpression: studioText("请输入有效的五段 Cron 表达式或 Kubernetes 支持的预设。")
        case .legacyCronTimeZone: studioText("请在 YAML 中将表达式里的 TZ 或 CRON_TZ 迁移到 spec.timeZone 后再配置周期。")
        case .invalidMetadataKeys: studioText("标签和注解的键必须填写，且同一组内不能重复。")
        }
    }
}

enum ResourceMutations {
    private static let editableMetadata = ["annotations", "labels"]
    private static let appliedConfiguration = "kubectl.kubernetes.io/last-applied-configuration"

    /// Captures the permitted target's UID and resource version for the confirmation and write.
    static func prepare(_ request: ResourceMutationRequest) async throws -> ResourceMutationPreview {
        let target = request.target
        let resource = target.resource
        guard request.action.supports(resource.kind), resource.uid?.isEmpty == false,
              KubernetesResourceName.valid(resource.name, kind: resource.kind),
              resource.kind.clusterScoped ? resource.namespace.isEmpty : KubernetesResourceKind.validNamespace(resource.namespace) else {
            throw ResourceMutationFailure.targetChanged
        }
        if request.customResourceEditMode != nil,
           request.action != .editYAML || !supportsCustomResourceEditing(resource) {
            throw ResourceMutationFailure.targetChanged
        }
        if let mode = request.clusterEditMode,
           request.action != .editYAML || request.customResourceEditMode != nil || !mode.allows(resource) {
            throw ResourceMutationFailure.targetChanged
        }
        switch request.action {
        case .editYAML, .editIngress:
            try await WorkloadMaintenance.requireAccess("patch", resource: resource.authorizedName, target: target)
            let object = try await readObject(target)
            let identity = try matchingIdentity(object, resource: resource)
            if request.clusterEditMode == .labels, resource.kind == .namespaces,
               fields(object["status"])["phase"] as? String == "Terminating" {
                throw ResourceMutationFailure.protectedFields
            }
            let original = try json(editableObject(object, resource: resource))
            let yaml = request.clusterEditMode == nil ? try await ConfigurationYAMLParser.renderResource(original) : nil
            let usage = request.clusterEditMode == .quota ? fields(object["status"])["used"] as? [String: String] : nil
            return .init(requestID: request.id, identity: identity, yaml: yaml, original: original, job: nil, jobName: nil,
                         clusterQuotaUsage: usage ?? [:],
                         autoscaler: request.clusterEditMode == .autoscaler
                            ? .init(spec: fields(object["spec"]), status: fields(object["status"])) : nil)
        case .delete:
            try await WorkloadMaintenance.requireAccess("delete", resource: resource.authorizedName, target: target)
            if resource.kind == .pods {
                let object = try await readObject(target)
                let identity = try matchingIdentity(object, resource: resource)
                let references = fields(object["metadata"])["ownerReferences"] as? [[String: Any]] ?? []
                let controller = references.first { $0["controller"] as? Bool == true }
                let qualified = (controller?["kind"] as? String).flatMap { kind in
                    (controller?["name"] as? String).map { kind + "/" + $0 }
                }
                return .init(requestID: request.id, identity: identity, yaml: nil, original: nil,
                             job: nil, jobName: nil, podController: qualified)
            }
            let identity = try await readIdentity(target)
            return .init(requestID: request.id, identity: identity, yaml: nil, original: nil, job: nil, jobName: nil)
        case .triggerCronJob:
            try await WorkloadMaintenance.requireAccess("create", resource: "jobs.batch", target: target)
            let object = try await readObject(target)
            let identity = try matchingIdentity(object, resource: resource)
            let jobName = String(resource.name.replacingOccurrences(of: ".", with: "-").prefix(42))
                + "-manual-" + request.id.uuidString.prefix(8).lowercased()
            let job = try jobManifest(object, target: resource, identity: identity, name: jobName)
            return .init(requestID: request.id, identity: identity, yaml: nil, original: nil, job: job, jobName: jobName,
                         cronTiming: .init(spec: fields(object["spec"]), status: fields(object["status"]),
                            created: fields(object["metadata"])["creationTimestamp"] as? String ?? ""))
        case .configureCronSchedule, .suspendCronJob, .resumeCronJob:
            guard try await WorkloadMaintenance.canAccess("patch", resource: resource.authorizedName, target: target) else {
                throw ResourceMutationFailure.schedulePermissionDenied
            }
            let object = try await readObject(target)
            let identity = try matchingIdentity(object, resource: resource)
            let spec = fields(object["spec"])
            if let suspended = request.action.scheduleSuspended, (spec["suspend"] as? Bool ?? false) == suspended {
                throw ResourceMutationFailure.noChanges
            }
            let schedule = spec["schedule"] as? String
            if request.action == .configureCronSchedule,
               let first = schedule?.split(whereSeparator: \.isWhitespace).first,
               first.hasPrefix("TZ=") || first.hasPrefix("CRON_TZ=") {
                throw ResourceMutationFailure.legacyCronTimeZone
            }
            return .init(requestID: request.id, identity: identity, yaml: nil, original: nil, job: nil, jobName: nil,
                         schedule: schedule, cronTiming: .init(spec: spec, status: fields(object["status"]),
                            created: fields(object["metadata"])["creationTimestamp"] as? String ?? ""))
        }
    }

    static func validateYAML(_ yaml: String, preview: ResourceMutationPreview, cache: YAMLParseCache? = nil) async throws {
        _ = try await validatedObjects(yaml, preview: preview, cache: cache)
    }

    static func canEditCustomResource(_ target: MaintenanceTarget) async throws -> Bool {
        guard supportsCustomResourceEditing(target.resource) else { return false }
        return try await WorkloadMaintenance.canAccess("patch", resource: target.resource.authorizedName, target: target)
    }

    private static func supportsCustomResourceEditing(_ resource: DesktopResourceReference) -> Bool {
        guard resource.uid?.isEmpty == false, case .discovered(let api) = resource.kind else { return false }
        return !api.group.isEmpty && (api.group != "apiextensions.k8s.io" || api.name != "customresourcedefinitions")
    }

    static func editableMetadata(in preview: ResourceMutationPreview) throws -> ResourceMetadataDraft {
        guard let original = preview.original else { throw ResourceMutationFailure.targetChanged }
        let metadata = fields(try object(original)["metadata"])
        return .init(labels: metadata["labels"] as? [String: String] ?? [:],
                     annotations: metadata["annotations"] as? [String: String] ?? [:])
    }

    static func clusterDraft(_ mode: ClusterResourceEditMode, preview: ResourceMutationPreview) throws -> ClusterResourceDraft {
        guard let original = preview.original else { throw ResourceMutationFailure.targetChanged }
        return try .init(mode: mode, object: object(original))
    }

    static func review(_ draft: ClusterResourceDraft, preview: ResourceMutationPreview) throws -> ResourceYAMLReview {
        guard let original = preview.original else { throw ResourceMutationFailure.targetChanged }
        let before = try object(original)
        let (after, differences) = try draft.edited(before)
        let key = draft.mode == .labels ? "metadata.labels" : draft.mode == .quota ? "spec.hard" : "spec"
        let path = key.split(separator: ".").map(String.init)
        func value(in object: [String: Any]) -> Any? {
            path.reduce(object as Any?) { fields($0)[$1] }
        }
        guard !differences.isEmpty,
              let patch = change(at: "/" + path.joined(separator: "/"), from: value(in: before), to: value(in: after)) else {
            throw ResourceMutationFailure.noChanges
        }
        var review = try manifestReview(preview, changes: [patch], fields: [key], before: "", after: "")
        review.clusterEditMode = draft.mode
        review.clusterDifferences = differences
        return review
    }

    static func review(_ draft: ResourceMetadataDraft, preview: ResourceMutationPreview) async throws -> ResourceYAMLReview {
        guard let original = preview.original else { throw ResourceMutationFailure.targetChanged }
        var edited = try object(original)
        var metadata = fields(edited["metadata"])
        metadata["labels"] = draft.labels
        metadata["annotations"] = draft.annotations
        edited["metadata"] = metadata
        return try await review(ConfigurationYAMLParser.renderResource(json(edited)), preview: preview)
    }

    private static func validatedObjects(_ source: String, preview: ResourceMutationPreview, cache: YAMLParseCache?) async throws
        -> (before: [String: Any], after: [String: Any], metadata: [String: Any], implicit: YAMLPosition?) {
        guard let original = preview.original else { throw ResourceMutationFailure.targetChanged }
        let before = try object(original)
        let yaml = try await (cache ?? YAMLParseCache()).parse(source)
        let after = try object(yaml.data)
        let previousMetadata = fields(before["metadata"])
        func protectedField(_ path: [String]) -> YAMLDiagnostic {
            yaml.diagnostic(ResourceMutationFailure.protectedFields, at: path)
        }
        guard let metadata = after["metadata"] as? [String: Any] else { throw protectedField(["metadata"]) }
        for key in ["apiVersion", "kind"] where !equal(before[key], after[key]) {
            throw protectedField([key])
        }
        for key in ["name", "namespace"] where !equal(previousMetadata[key], metadata[key]) {
            throw protectedField(["metadata", key])
        }
        if after.keys.contains("status") { throw protectedField(["status"]) }
        if let key = metadata.keys.sorted().first(where: { !["name", "namespace"].contains($0) && !editableMetadata.contains($0) }) {
            throw protectedField(["metadata", key])
        }
        if fields(metadata["annotations"])[appliedConfiguration] != nil {
            throw protectedField(["metadata", "annotations", appliedConfiguration])
        }
        for section in editableMetadata {
            guard let value = metadata[section], !(value is [String: String]) else { continue }
            let path = ["metadata", section]
            guard let map = value as? [String: Any] else {
                throw yaml.diagnostic(studioText("字段需要键值映射。"), at: path)
            }
            let badKey = map.keys.sorted().first { !(map[$0] is String) }
            throw yaml.diagnostic(studioText("字段需要字符串。请给数字或布尔值加引号。"),
                                  at: path + (badKey.map { [$0] } ?? []))
        }
        return (before, after, metadata, yaml.implicit)
    }

    static func review(_ yaml: String, preview: ResourceMutationPreview, cache: YAMLParseCache? = nil) async throws -> ResourceYAMLReview {
        let validated = try await validatedObjects(yaml, preview: preview, cache: cache)
        let before = validated.before
        var after = validated.after
        var metadata = validated.metadata
        let previousMetadata = fields(before["metadata"])
        let identityKeys = Set(["apiVersion", "kind", "metadata"])
        var changes: [[String: Any]] = []
        var changedFields: [String] = []
        for key in try YAMLMergeEngine.distinctKeys(before, after) where !identityKeys.contains(key) {
            let count = changes.count
            try collectChanges(at: "/" + pointer(key), from: before[key], to: after[key], into: &changes)
            if changes.count != count { changedFields.append(key) }
        }
        // A CR can have a literal top-level key named "metadata.labels".
        // Authorize the metadata form from patch construction, not display labels.
        let metadataOnly = changes.isEmpty
        for key in editableMetadata {
            let old = fields(previousMetadata[key])
            let new = fields(metadata[key])
            // Missing and empty maps have identical editable content. Member
            // removals keep an existing map (and any hidden annotations) intact.
            if new.isEmpty { metadata[key] = previousMetadata[key] == nil ? nil : new }
            let members = try YAMLMergeEngine.distinctKeys(old, new)
            let memberChanges = members.compactMap { member in
                change(at: "/metadata/" + key + "/" + pointer(member), from: old[member], to: new[member])
            }
            guard !memberChanges.isEmpty else { continue }
            if key == "labels", ["Node", "Namespace"].contains(preview.identity.kind) {
                if preview.identity.kind == "Namespace", (metadata["name"] as? String)?.hasPrefix("kube-") == true {
                    throw ResourceMutationFailure.protectedFields
                }
                for member in members where ClusterResourceDraft.reserved(member) {
                    guard old[member] as? String == new[member] as? String else { throw ResourceMutationFailure.protectedFields }
                }
            }
            // A missing map must be created as a whole. Existing maps preserve hidden annotations.
            if previousMetadata[key] == nil {
                changes.append(["op": "add", "path": "/metadata/" + key, "value": new])
            } else { changes += memberChanges }
            changedFields.append("metadata." + key)
        }
        guard !changes.isEmpty else { throw ResourceMutationFailure.noChanges }
        after["metadata"] = metadata
        let edited = try json(after)
        let rendered = try await ConfigurationYAMLParser.renderResource(edited)
        var review = try manifestReview(preview, changes: changes, fields: changedFields, before: preview.yaml ?? "", after: rendered)
        review.editedJSON = edited
        review.metadataOnly = metadataOnly
        review.implicitScalar = validated.implicit
        return review
    }

    static func review(_ draft: IngressDraft, preview: ResourceMutationPreview) async throws -> ResourceYAMLReview {
        guard preview.identity.apiVersion == IngressConfiguration.apiVersion, draft.original == preview.original else {
            throw ResourceMutationFailure.targetChanged
        }
        try draft.validate()
        let original = try object(draft.original)
        let before = fields(original["spec"])
        let after = fields(try object(draft.document)["spec"])
        let keys = IngressConfiguration.editableFields.filter { !equal(before[$0], after[$0]) }
        let changes: [[String: Any]]
        if original["spec"] == nil, !keys.isEmpty {
            changes = [["op": "add", "path": "/spec", "value": after]]
        } else {
            changes = keys.compactMap { change(at: "/spec/" + $0, from: before[$0], to: after[$0]) }
        }
        guard !changes.isEmpty else { throw ResourceMutationFailure.noChanges }
        let contents = Set(keys)
        let beforeYAML = try await ConfigurationYAMLParser.renderResource(json(["spec": before.filter { contents.contains($0.key) }]))
        let afterYAML = try await ConfigurationYAMLParser.renderResource(json(["spec": after.filter { contents.contains($0.key) }]))
        var review = try manifestReview(preview, changes: changes, fields: keys.map { "spec." + $0 },
                                        before: beforeYAML, after: afterYAML)
        review.ingressChanges = draft.configuration.changes(from: IngressConfiguration(spec: before))
        return review
    }

    private static func manifestReview(_ preview: ResourceMutationPreview, changes: [[String: Any]], fields: [String],
                                       before: String, after: String) throws -> ResourceYAMLReview {
        let identity = preview.identity
        let patch = try json([
            ["op": "test", "path": "/metadata/uid", "value": identity.uid],
            ["op": "test", "path": "/metadata/resourceVersion", "value": identity.version]
        ] + changes)
        return .init(requestID: preview.requestID, identity: identity, patch: patch, before: before, after: after, fields: fields)
    }

    @MainActor
    static func validateOnServer(_ review: ResourceYAMLReview, request: ResourceMutationRequest,
                                 preview: ResourceMutationPreview, validate: () throws -> Void) async throws -> ResourceYAMLReview {
        guard let original = preview.original, request.needsServerPreflight, request.action.supports(request.target.resource.kind),
              review.requestID == request.id, preview.requestID == request.id,
              review.identity == preview.identity, request.target.resource.uid == review.identity.uid,
              request.clusterEditMode == review.clusterEditMode,
              request.clusterEditMode != nil || request.action == .editIngress || review.editedJSON != nil,
              request.clusterEditMode?.allows(request.target.resource) ?? true,
              request.customResourceEditMode == nil || supportsCustomResourceEditing(request.target.resource) else {
            throw ResourceMutationFailure.targetChanged
        }
        if request.customResourceEditMode == .metadata, !review.metadataOnly {
            throw ResourceMutationFailure.protectedFields
        }
        try validate()
        let target = request.target
        guard try await readIdentity(target) == review.identity else { throw ResourceMutationFailure.conflict }
        try validate()
        let response = try await patch(target, review: review, dryRun: true)
        if let expected = review.editedJSON {
            try await verifyDryRun(response, target: target, original: original, expected: expected,
                                   identity: review.identity)
        }
        try Task.checkCancellation()
        try validate()
        var validated = review
        validated.checkedCustomMode = request.customResourceEditMode
        validated.serverPreflightPassed = true
        return validated
    }

    @MainActor
    private static func patch(_ target: MaintenanceTarget, review: ResourceYAMLReview, dryRun: Bool) async throws -> Data {
        var arguments = ["patch", target.resource.versionedName(review.identity.apiVersion), "--type=json", "--patch-file=/dev/stdin"]
        if dryRun { arguments += ["--dry-run=server", "-o", review.editedJSON == nil ? "name" : "json"] }
        try Task.checkCancellation()
        let result: CommandResult
        do {
            result = try await CommandRunner.runInMemory(target.command(arguments), input: review.patch, timeout: 20,
                                                         outputLimit: ConfigurationYAMLFile.maximumBytes)
        } catch is CancellationError {
            if dryRun { throw CancellationError() }
            // The child may have sent its request before cancellation.
            throw ResourceMutationFailure.manifestUnverified
        } catch {
            guard !dryRun, (error as? CocoaError)?.code == .fileReadUnknown else { throw error }
            throw WorkloadMaintenance.WriteUnverified()
        }
        if result.timedOut || result.truncated || !result.exitedNormally {
            if dryRun { throw DesktopReadError(result: result) }
            throw WorkloadMaintenance.WriteUnverified()
        }
        if result.succeeded { return result.stdout }
        let message = result.errorText.lowercased()
        if DesktopAccessDenial(diagnostic: message) != nil { throw DesktopReadError(result: result) }
        if message.contains("(notfound)") { throw ResourceMutationFailure.targetChanged }
        if !dryRun, WorkloadMaintenance.lostWriteReply(message) {
            throw WorkloadMaintenance.WriteUnverified()
        }
        // Some API servers report a failed JSON Patch test as a generic 422.
        // Check identity without retrying the patch. A replaced UID is never a merge candidate.
        if message.contains("(conflict)") || message.contains("(invalid)") || message.contains("422")
            || message.contains("the server rejected our request") || message.contains("test failed")
            || message.contains("testing value") || message.contains("test operation") || message.contains("object has been modified") {
            let current: ResourceMutationIdentity?
            do { current = try await readIdentity(target) }
            catch is DesktopReadError { current = nil }
            if message.contains("(conflict)") || (current != nil && current != review.identity) {
                throw ResourceMutationFailure.conflict
            }
        }
        let summary = studioText(dryRun ? "服务端校验失败。" : "提交失败。")
        throw DesktopReadError(result.errorText.isEmpty ? summary : summary + "\n" + result.errorText.prefix(1_200))
    }

    // A successful exit alone does not mean the server kept the submitted
    // fields. Unknown CR fields may be pruned or changed by admission.
    private static func verifyDryRun(_ data: Data, target: MaintenanceTarget, original: Data,
                                     expected: Data, identity: ResourceMutationIdentity) async throws {
        let returned = try object(data)
        let actual = try matchingIdentity(returned, resource: target.resource)
        guard actual.apiVersion == identity.apiVersion else { throw ResourceMutationFailure.targetChanged }
        var projected = editableObject(returned, resource: target.resource)
        let proposed = try object(expected)
        // Kubernetes omits empty labels and annotations after removing the last key.
        var metadata = fields(projected["metadata"])
        for key in editableMetadata where metadata[key] == nil && fields(proposed["metadata"])[key] != nil {
            metadata[key] = [String: String]()
        }
        projected["metadata"] = metadata
        guard matches(proposed, actual: projected, original: try object(original)) else {
            throw DesktopReadError(studioText("服务端预检返回的字段与草稿不一致，请检查字段类型和默认值。"))
        }
    }

    /// Accept new default fields but reject a dropped, changed or resurrected
    /// value. Lists are ordered, so defaults inside a new container are fine
    /// while reordering or replacing its existing contents is not.
    private static func matches(_ expected: Any?, actual: Any?, original: Any?) -> Bool {
        if let proposed = expected as? [String: Any], let result = actual as? [String: Any] {
            let old = fields(original)
            guard (try? YAMLMergeEngine.distinctKeys(proposed, result)) != nil else { return false }
            for key in old.keys where proposed[key] == nil && result[key] != nil { return false }
            for (key, value) in proposed where !matches(value, actual: result[key], original: old[key]) { return false }
            return true
        }
        if let proposed = expected as? [Any], let result = actual as? [Any] {
            guard proposed.count == result.count else { return false }
            let old = original as? [Any] ?? []
            // An insertion shifts the old indices. Never attribute fields of
            // another named member to the newly inserted item.
            var named: [String: Any] = [:]
            for entry in old {
                guard let name = fields(entry)["name"] as? String, named[name] == nil else {
                    named.removeAll()
                    break
                }
                named[name] = entry
            }
            return proposed.indices.allSatisfy { index in
                var previous: Any? = old.indices.contains(index) ? old[index] : nil
                if !named.isEmpty, let name = fields(proposed[index])["name"] as? String { previous = named[name] }
                return matches(proposed[index], actual: result[index], original: previous)
            }
        }
        return equal(expected, actual)
    }

    private static func verifyManifestWrite(_ target: MaintenanceTarget, review: ResourceYAMLReview,
                                            original: Data?) async throws {
        guard let updated = try? await readObject(target) else { throw ResourceMutationFailure.manifestUnverified }
        let identity = try matchingIdentity(updated, resource: target.resource)
        guard identity.apiVersion == review.identity.apiVersion, identity.version != review.identity.version,
              let operations = try JSONSerialization.jsonObject(with: review.patch) as? [[String: Any]] else {
            throw ResourceMutationFailure.manifestUnverified
        }
        // The version alone may have advanced due to status updates. Verify every
        // submitted value, including removals, without comparing unrelated fields.
        let before = try original.map(object)
        for operation in operations where operation["op"] as? String != "test" {
            guard let path = operation["path"] as? String else { throw ResourceMutationFailure.manifestUnverified }
            let keys = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
            func value(in document: [String: Any]?) -> Any? {
                keys.reduce(document as Any?) { parent, segment in
                    let key = segment.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                    return fields(parent)[key]
                }
            }
            guard matches(operation["value"], actual: value(in: updated), original: value(in: before)) else {
                throw ResourceMutationFailure.manifestUnverified
            }
        }
    }

    @MainActor
    static func execute(_ request: ResourceMutationRequest, preview: ResourceMutationPreview,
                        review: ResourceYAMLReview?, scheduleExpression: String? = nil,
                        onVerifiedSchedule: (DesktopResourceRow) -> Void = { _ in },
                        onCreatedJob: (DesktopResourceRow, MaintenanceTarget) -> Void = { _, _ in },
                        validate: () throws -> Void) async throws -> String {
        defer { request.singleUse?.cancel() }
        guard request.id == preview.requestID, request.target.resource.uid == preview.identity.uid else {
            throw ResourceMutationFailure.targetChanged
        }
        try validate()
        let target = request.target
        switch request.action {
        case .editYAML, .editIngress:
            guard let review, review.requestID == request.id, review.identity == preview.identity,
                  review.clusterEditMode == request.clusterEditMode,
                  review.checkedCustomMode == request.customResourceEditMode,
                  request.action != .editIngress || review.editedJSON == nil else {
                throw ResourceMutationFailure.targetChanged
            }
            if request.needsServerPreflight, !review.serverPreflightPassed {
                throw ResourceMutationFailure.targetChanged
            }
            if let approval = request.singleUse {
                guard try await readIdentity(target) == review.identity else { throw ResourceMutationFailure.conflict }
                try Task.checkCancellation()
                try validate()
                try approval.consume(review)
            }
            defer { request.singleUse?.finish(review.identity.uid) }
            do {
                _ = try await patch(target, review: review, dryRun: false)
            } catch is WorkloadMaintenance.WriteUnverified {
                // A later matching read cannot prove who submitted the change.
                if request.singleUse != nil { throw ResourceMutationFailure.manifestUnverified }
                // A timeout or disconnect may follow an accepted write. Only read back.
            }
            try await verifyManifestWrite(target, review: review, original: preview.original)
            return studioText("已保存并核对资源新版本")
        case .delete:
            let command = try deletionCommand(request, preview: preview)
            try await WorkloadMaintenance.runWrite(target.command(command.arguments), input: command.input)
            return studioText("已提交普通删除")
        case .triggerCronJob:
            guard let job = preview.job, let name = preview.jobName else { throw ResourceMutationFailure.invalidJob }
            let current = try await readIdentity(target)
            guard current == preview.identity else { throw ResourceMutationFailure.conflict }
            try validate()
            let path = "/apis/batch/v1/namespaces/" + target.resource.namespace + "/jobs"
            let output: Data
            do {
                output = try await WorkloadMaintenance.runWrite(target.command(["create", "--raw", path, "-f", "-"]), input: job)
            } catch is WorkloadMaintenance.WriteUnverified {
                throw ResourceMutationFailure.jobUnverified
            }
            guard let created = try? object(output), created["kind"] as? String == "Job",
                  let row = DesktopResourceRow(kind: .jobs, object: created),
                  matchesManualJob(row, name: name, owner: target.resource) else { throw ResourceMutationFailure.jobUnverified }
            onCreatedJob(row, target)
            return studioText("已创建 Job \(name)")
        case .configureCronSchedule, .suspendCronJob, .resumeCronJob:
            let field: String
            let value: Any
            if let suspended = request.action.scheduleSuspended {
                field = "suspend"
                value = suspended
            } else {
                guard let scheduleExpression, DesktopCronJobTiming.isValidExpression(scheduleExpression) else {
                    throw ResourceMutationFailure.invalidCronExpression
                }
                let expression = DesktopCronJobTiming.normalizedExpression(scheduleExpression)
                guard expression != preview.cronTiming?.expression else { throw ResourceMutationFailure.noChanges }
                field = "schedule"
                value = expression
            }
            let patch = try json([
                ["op": "test", "path": "/metadata/uid", "value": preview.identity.uid],
                ["op": "test", "path": "/metadata/resourceVersion", "value": preview.identity.version],
                ["op": "add", "path": "/spec/" + field, "value": value]
            ])
            let name = target.resource.versionedName(preview.identity.apiVersion)
            do {
                try await WorkloadMaintenance.runWrite(target.command(["patch", name, "--type=json", "--patch-file=/dev/stdin"]), input: patch)
            } catch is WorkloadMaintenance.WriteUnverified {
                // The server may have applied the change before the reply was lost.
            }
            guard let updated = try? await DesktopResourceReader.row(target.resource, in: target.connection),
                  updated.reference == target.resource, let timing = updated.cronTiming else {
                throw ResourceMutationFailure.scheduleUnverified
            }
            let detail: String
            if let suspended = request.action.scheduleSuspended {
                guard timing.suspended == suspended else { throw ResourceMutationFailure.scheduleUnverified }
                detail = studioText(suspended ? "已暂停 CronJob 调度" : "已恢复 CronJob 调度")
            } else {
                guard timing.expression == value as? String else { throw ResourceMutationFailure.scheduleUnverified }
                detail = studioText("已保存并核对调用周期")
            }
            onVerifiedSchedule(updated)
            return detail
        }
    }

    static func matchesManualJob(_ row: DesktopResourceRow, name: String, owner: DesktopResourceReference) -> Bool {
        owner.kind == .cronjobs && owner.uid?.isEmpty == false && row.reference.kind == .jobs
            && row.reference.uid?.isEmpty == false && row.reference.name == name && row.namespace == owner.namespace
            && row.isManuallyTriggeredJob && row.cronJobOwner == owner
    }

    static func configurationDeletionTerminalCommand(_ request: ResourceMutationRequest, preview: ResourceMutationPreview) -> String? {
        let target = request.target
        guard target.resource.kind.configurationKind != nil,
              let command = try? deletionCommand(request, preview: preview) else { return nil }
        return command.terminalCommand(in: target.connection, namespace: target.resource.namespace)
    }

    private static func deletionCommand(_ request: ResourceMutationRequest, preview: ResourceMutationPreview) throws -> ResourceDeletionCommand {
        let resource = request.target.resource
        guard request.action == .delete, request.id == preview.requestID, resource.uid == preview.identity.uid else {
            throw ResourceMutationFailure.targetChanged
        }
        return try ResourceDeletionCommand(path: resource.apiPath(apiVersion: preview.identity.apiVersion),
                                           uid: preview.identity.uid, resourceVersion: preview.identity.version,
                                           propagationPolicy: "Background")
    }

    private static let identityJSONPath = #"jsonpath={.apiVersion}{"\n"}{.kind}{"\n"}{.metadata.name}{"\n"}{.metadata.namespace}{"\n"}{.metadata.uid}{"\n"}{.metadata.resourceVersion}"#

    private static func readIdentity(_ target: MaintenanceTarget) async throws -> ResourceMutationIdentity {
        let result = try await DesktopResourceReader.read(target.command(["get", target.resource.qualifiedName, "-o", identityJSONPath]))
        let fields = String(decoding: result, as: UTF8.self).trimmingCharacters(in: .newlines)
            .split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 6 else { throw ResourceMutationFailure.targetChanged }
        return try matchingIdentity(["apiVersion": fields[0], "kind": fields[1],
                                     "metadata": ["name": fields[2], "namespace": fields[3],
                                                  "uid": fields[4], "resourceVersion": fields[5]]], resource: target.resource)
    }

    private static func readObject(_ target: MaintenanceTarget) async throws -> [String: Any] {
        try await object(DesktopResourceReader.read(target.command(["get", target.resource.qualifiedName, "-o", "json"]),
                                                    outputLimit: ConfigurationYAMLFile.maximumBytes))
    }

    private static func matchingIdentity(_ object: [String: Any], resource: DesktopResourceReference) throws -> ResourceMutationIdentity {
        let metadata = fields(object["metadata"])
        guard let apiVersion = object["apiVersion"] as? String, resource.kind.matchesAPIVersion(apiVersion),
              let kind = object["kind"] as? String, kind == resource.kind.objectKind,
              metadata["name"] as? String == resource.name,
              (metadata["namespace"] as? String ?? "") == resource.namespace,
              let uid = metadata["uid"] as? String, uid == resource.uid,
              let version = metadata["resourceVersion"] as? String, !version.isEmpty else {
            throw ResourceMutationFailure.targetChanged
        }
        return .init(apiVersion: apiVersion, kind: kind, uid: uid, version: version)
    }

    private static func editableObject(_ original: [String: Any], resource: DesktopResourceReference) -> [String: Any] {
        var editable = original
        editable.removeValue(forKey: "status")
        let previous = fields(original["metadata"])
        var metadata: [String: Any] = ["name": resource.name]
        if !resource.namespace.isEmpty { metadata["namespace"] = resource.namespace }
        for key in editableMetadata where previous[key] != nil {
            var values = fields(previous[key])
            if key == "annotations" { values.removeValue(forKey: appliedConfiguration) }
            metadata[key] = values
        }
        editable["metadata"] = metadata
        return editable
    }

    private static func jobManifest(_ object: [String: Any], target: DesktopResourceReference,
                                    identity: ResourceMutationIdentity, name: String) throws -> Data {
        let template = fields(fields(object["spec"])["jobTemplate"])
        guard let spec = template["spec"] as? [String: Any], spec["template"] != nil else { throw ResourceMutationFailure.invalidJob }
        let metadata = fields(template["metadata"])
        var annotations = fields(metadata["annotations"])
        annotations["cronjob.kubernetes.io/instantiate"] = "manual"
        return try json(["apiVersion": "batch/v1", "kind": "Job",
            "metadata": ["name": name, "namespace": target.namespace, "annotations": annotations,
                         "labels": fields(metadata["labels"]),
                         "ownerReferences": [["apiVersion": identity.apiVersion, "kind": identity.kind,
                                              "name": target.name, "uid": identity.uid, "controller": true]]],
            "spec": spec])
    }

    private static func fields(_ value: Any?) -> [String: Any] { value as? [String: Any] ?? [:] }

    private static func object(_ data: Data) throws -> [String: Any] {
        try YAMLMergeEngine.object(data)
    }

    private static func json(_ value: Any) throws -> Data {
        // kubectl reads patch files through a YAML decoder that rejects escaped JSON Pointer slashes.
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
    }

    private static func equal(_ first: Any?, _ second: Any?) -> Bool {
        if first == nil || second == nil { return first == nil && second == nil }
        return first.flatMap { try? json($0) } == second.flatMap { try? json($0) }
    }

    private static func change(at path: String, from first: Any?, to second: Any?) -> [String: Any]? {
        guard !equal(first, second) else { return nil }
        guard let second else { return ["op": "remove", "path": path] }
        return ["op": first == nil ? "add" : "replace", "path": path, "value": second]
    }

    // JSON Patch requires an existing parent. Recurse only through maps present
    // in both documents, and replace arrays atomically under the version test.
    private static func collectChanges(at path: String, from first: Any?, to second: Any?, into changes: inout [[String: Any]]) throws {
        if let old = first as? [String: Any], let new = second as? [String: Any] {
            for key in try YAMLMergeEngine.distinctKeys(old, new) {
                try collectChanges(at: path + "/" + pointer(key), from: old[key], to: new[key], into: &changes)
            }
        } else if let operation = change(at: path, from: first, to: second) {
            changes.append(operation)
        }
    }

    private static func pointer(_ key: String) -> String {
        key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
    }
}

extension DesktopResourceKind {
    var objectKind: String {
        switch self {
        case .pods: "Pod"
        case .deployments: "Deployment"
        case .replicasets: "ReplicaSet"
        case .statefulsets: "StatefulSet"
        case .daemonsets: "DaemonSet"
        case .jobs: "Job"
        case .cronjobs: "CronJob"
        case .services: "Service"
        case .ingresses: "Ingress"
        case .persistentvolumeclaims: "PersistentVolumeClaim"
        case .configmaps: "ConfigMap"
        case .secrets: "Secret"
        case .nodes: "Node"
        case .namespaces: "Namespace"
        case .events: "Event"
        case .horizontalpodautoscalers: "HorizontalPodAutoscaler"
        case .serviceaccounts: "ServiceAccount"
        case .roles: "Role"
        case .rolebindings: "RoleBinding"
        case .clusterroles: "ClusterRole"
        case .clusterrolebindings: "ClusterRoleBinding"
        case .discovered(let api): api.kind
        }
    }
}

private extension DesktopResourceKind {
    var apiResource: String {
        if case .discovered(let api) = self { return api.name }
        return rawValue
    }

    func matchesAPIVersion(_ apiVersion: String) -> Bool {
        if case .discovered(let api) = self { return apiVersion == api.groupVersion }
        let parts = apiVersion.split(separator: "/", omittingEmptySubsequences: false)
        let version = String(parts.last ?? "")
        guard KubernetesResourceKind.validName(version) else { return false }
        return apiGroup.isEmpty ? parts.count == 1 : parts.count == 2 && parts[0] == apiGroup
    }
}

private extension DesktopResourceReference {
    var authorizedName: String {
        (kind.apiGroup.isEmpty ? kind.apiResource : kind.apiResource + "." + kind.apiGroup) + "/" + name
    }

    func versionedName(_ apiVersion: String) -> String {
        if kind.apiGroup.isEmpty { return kind.apiResource + "." + apiVersion + "./" + name }
        let version = apiVersion.split(separator: "/").last ?? ""
        return kind.apiResource + "." + version + "." + kind.apiGroup + "/" + name
    }

    func apiPath(apiVersion: String) -> String {
        let base = kind.apiGroup.isEmpty ? "/api/" : "/apis/"
        let scope = kind.clusterScoped ? "/" : "/namespaces/" + namespace + "/"
        return base + apiVersion + scope + kind.apiResource + "/" + KubernetesResourceName.pathSegment(name)
    }
}

extension DesktopResourceReference {
    var qualifiedName: String { kind.group == .discovered ? kind.rawValue + "/" + name : authorizedName }
}
