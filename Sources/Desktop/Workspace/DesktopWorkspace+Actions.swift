import Combine
import SwiftUI

extension DesktopWorkspace {
    func presentConfiguration(_ row: DesktopResourceRow, startsInYAML: Bool = false) {
        presentConfiguration(row, action: .editResource(startsInYAML: startsInYAML))
    }

    func presentConfiguration(_ row: DesktopResourceRow, action: DesktopConfigurationEdit.Action) {
        guard !readOnly, let connection, hasVisibleInventory, row.reference.uid != nil,
              row.reference.kind.configurationKind != nil, Self.validNamespace(row.namespace),
              namespace.contains(row.namespace),
              rows.contains(where: { $0.id == row.id }) else { return }
        dialogs.configurationEdit = .init(connection: connection, reference: row.reference, workspaceNamespace: namespace,
                                  action: action)
    }

    var configurationCreationBlock: String? {
        if readOnly { return studioText("此 Context 已启用只读模式。") }
        return inventoryAccess.authenticationIssue
    }

    func presentConfigurationCreation() {
        guard !closed, let connection, hasResourceBrowser, !batchMode, dialogs.configurationEdit == nil,
              kind.configurationKind != nil, configurationCreationBlock == nil else { return }
        dialogs.configurationCreationMessage = nil
        dialogs.configurationEdit = .init(connection: connection, reference: nil, workspaceNamespace: namespace, action: .create(kind))
    }

    func configurationIsCurrent(_ edit: DesktopConfigurationEdit) -> Bool {
        !closed && connection == edit.connection && namespace == edit.workspaceNamespace
            && kind == edit.kind && dialogs.configurationEdit?.id == edit.id
    }

    func canEditSelectedConfiguration(_ reference: DesktopResourceReference, in connection: DesktopConnection,
                                      namespace: DesktopNamespace) -> Bool {
        !closed && !readOnly && hasVisibleInventory && isInspectorVisible && !panes.sessionPaneExpanded
            && dialogs.configurationEdit == nil && self.connection == connection && self.namespace == namespace
            && namespace.contains(reference.namespace) && Self.validNamespace(reference.namespace)
            && kind == reference.kind && reference.kind.configurationKind != nil && reference.uid != nil
            && (inspectorTab == .data || inspectorTab == .overview)
            && selectedRow?.reference == reference && relationInspection == nil && foundInspection == nil && xrayRequest == nil
    }

    func completeConfiguration(_ edit: DesktopConfigurationEdit, reference: DesktopResourceReference,
                               key: ConfigurationKey?, createdTLS: Bool = false) {
        guard configurationIsCurrent(edit), reference.kind == edit.kind, namespace.contains(reference.namespace) else { return }
        dialogs.configurationEdit = nil
        let action: String
        if let creationKind = edit.creationKind?.configurationKind {
            let searchWasCleared = !resourceSearch.matches([reference.name])
            if searchWasCleared {
                search = ""
                searchMode = .contains
                invertSearch = false
            }
            warningsOnly = false
            applyLabels("")
            restoringNavigation = nil
            navigationIssue = nil
            pendingSelection = reference
            pendingSelectionTab = .data
            if !panes.compactResourceLayout { inspectSelection() }
            let target = "\(reference.namespace) / \(reference.name)"
            dialogs.configurationCreationMessage = studioText("已创建 \(target)。")
                + (searchWasCleared ? " " + studioText("已清除搜索以显示新资源。") : "")
            action = createdTLS ? studioText("新建 TLS Secret") : studioText("新建 ") + creationKind.title
        } else if case .removeKey = edit.action {
            action = studioText("删除键")
        } else {
            action = studioText("编辑配置")
        }
        configurationDidSave(reference, in: edit.connection, key: key, action: action)
    }

    func configurationDidSave(_ reference: DesktopResourceReference, in connection: DesktopConnection,
                              key: ConfigurationKey?, action: String = studioText("编辑配置")) {
        if let key {
            inspectorTab = .data
            dialogs.configurationFocus = .init(connection: connection, reference: reference, key: key)
        }
        let target = MaintenanceTarget(connection: connection, resource: reference)
        maintenance.record(action, target: target, detail: studioText("已保存"), failed: false)
        maintenance.workloadChanged.send(target)
    }

    func takeConfigurationFocus(for reference: DesktopResourceReference, in connection: DesktopConnection) -> ConfigurationKey? {
        guard let focus = dialogs.configurationFocus, reference == focus.reference, connection == focus.connection else { return nil }
        dialogs.configurationFocus = nil
        return focus.key
    }

    func matches(_ target: DesktopConnection, workbench: WorkbenchModel) -> Bool {
        !closed && connection == target && workbench.contexts.contains(target.context)
            && workbench.connection(for: target.context) == target
    }

    func setBatchMode(_ enabled: Bool) {
        if enabled && !readOnly && !batchMode { dismissFoundResource() }
        batchMode = enabled && !readOnly
        if !batchMode { clearBatchMarks() }
    }

    func mark(_ row: DesktopResourceRow, enabled: Bool) {
        guard batchMode, !readOnly, hasVisibleInventory, row.reference.uid?.isEmpty == false,
              batchSelection.selectableIDs.contains(row.id),
              rows.contains(where: { $0.reference == row.reference }) else { return }
        batchAnchor = row.id
        if enabled { batchMarks.insert(row.id) } else { batchMarks.remove(row.id) }
    }

    func clearBatchMarks() {
        batchAnchor = nil
        if !batchMarks.isEmpty { batchMarks.removeAll() }
    }

    func markVisibleBatchRows() {
        guard batchMode, !readOnly, hasVisibleInventory else { return }
        batchMarks.formUnion(batchSelection.selectableIDs)
    }

    func markBatchSelection(throughRange: Bool) -> Bool {
        guard batchMode, !readOnly, hasVisibleInventory, let selection else { return false }
        let selectable = batchSelection.selectableIDs
        let visible = visibleRows.filter { selectable.contains($0.id) }
        guard let index = visible.firstIndex(where: { $0.id == selection }) else { return false }
        if throughRange, let anchor = visible.firstIndex(where: { $0.id == batchAnchor }) {
            batchMarks.formUnion(visible[min(anchor, index)...max(anchor, index)].map(\.id))
        } else {
            mark(visible[index], enabled: throughRange || !batchMarks.contains(selection))
        }
        return true
    }

    var batchSelection: BatchResourceSelection {
        .init(marks: batchMarks, visibleRows: visibleRows,
              matchingIDs: isBatchPage ? batchOutline.matchingIDs : nil)
    }

    func presentBatch(_ action: BatchAction, includingHidden: Bool = false) {
        guard batchMode, !readOnly, dialogs.batchRequest == nil, let connection, hasVisibleInventory else { return }
        // Keep the target list fixed so changes in the live table cannot add unreviewed resources.
        let selection = batchSelection
        let targets = selection.targets(for: action, in: rows, includingHidden: includingHidden)
        guard !targets.isEmpty else { return }
        let hidden = targets.filter { target in
            guard let uid = target.uid else { return false }
            return !selection.selectableIDs.contains(uid)
        }
        dialogs.batchRequest = .init(action: action, connection: connection, namespace: namespace, resources: targets,
                             hiddenResources: Set(hidden), excludedParentCount: selection.excludedParentCount)
    }

    func presentNodeMaintenance(_ action: NodeMaintenanceAction, for row: DesktopResourceRow) {
        guard !readOnly, let connection, hasVisibleInventory,
              row.reference.kind == .nodes, row.reference.uid != nil,
              rows.contains(where: { $0.reference == row.reference }) else { return }
        dialogs.nodeMaintenance = .init(action: action, target: .init(connection: connection, resource: row.reference))
    }

    var canCreateClusterNamespace: Bool {
        !closed && !changingContext && !readOnly && hasResourceBrowser && kind == .namespaces
            && configuredNamespaces.isEmpty && connection != nil
    }

    func canEditClusterResource(_ mode: ClusterResourceEditMode, row: DesktopResourceRow,
                                quota: DesktopResourceQuota? = nil) -> Bool {
        let target = quota?.reference ?? row.reference
        return !closed && !changingContext && !readOnly && hasResourceBrowser && hasVisibleInventory
            && !batchMode && row.reference.kind == kind && selectedRow?.reference == row.reference
            && target.uid?.isEmpty == false && mode.allows(target) && !row.namespaceTerminating
            && (target.namespace.isEmpty || canSelectNamespace(target.namespace))
            && (quota == nil || (kind == .namespaces && row.reference.name == target.namespace))
    }

    func presentClusterEdit(_ mode: ClusterResourceEditMode, row: DesktopResourceRow, quota: DesktopResourceQuota? = nil) {
        guard let connection, canEditClusterResource(mode, row: row, quota: quota) else { return }
        dialogs.resourceMutation = .init(action: .editYAML, target: .init(connection: connection, resource: quota?.reference ?? row.reference),
                                 workspaceNamespace: namespace, clusterEditMode: mode)
    }

    func presentResourceMutation(_ action: ResourceMutation, for row: DesktopResourceRow,
                                 ingressFocus: IngressEditFocus? = nil) {
        if action.changesCronSchedule, let connection {
            presentCronScheduleMutation(action, for: row, in: connection)
            return
        }
        guard !readOnly, let connection, hasVisibleInventory, row.reference.uid != nil,
              action.applies(to: row), rows.contains(where: { $0.reference == row.reference }),
              row.reference.kind.clusterScoped || namespace.contains(row.namespace) else { return }
        dialogs.resourceMutation = .init(action: action, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace, ingressFocus: ingressFocus)
    }

    func isCurrent(_ mutation: ResourceMutationRequest) -> Bool {
        guard !closed, dialogs.resourceMutation?.id == mutation.id, connection == mutation.target.connection else { return false }
        if mutation.customResourceEditMode != nil {
            return canEditInspectedCustomResource(mutation.target.resource) && namespace == mutation.workspaceNamespace
        }
        if let mode = mutation.clusterEditMode, let row = selectedRow, namespace == mutation.workspaceNamespace {
            let resource = mutation.target.resource
            switch mode {
            case .quota:
                return hasResourceBrowser && hasVisibleInventory && !changingContext && !readOnly
                    && kind == .namespaces && !row.namespaceTerminating && row.reference.name == resource.namespace
                    && canSelectNamespace(resource.namespace) && mode.allows(resource)
            case .labels, .autoscaler:
                return row.reference == resource && canEditClusterResource(mode, row: row)
            }
        } else if mutation.clusterEditMode != nil { return false }
        return mutation.target.resource.kind.clusterScoped || namespace == mutation.workspaceNamespace
    }

    func dismissCustomResourceMutation() {
        if dialogs.resourceMutation?.customResourceEditMode != nil, !dialogs.editorSession.protects(dialogs.resourceMutation?.id) { dialogs.resourceMutation = nil }
    }

    private func canEditInspectedCustomResource(_ reference: DesktopResourceReference) -> Bool {
        guard isCatalogInspectorVisible, let catalogInspection, catalogInspection.target.row?.reference == reference else {
            return false
        }
        return catalogAllowsEditing(catalogInspection.target, requested: catalogInspection.allowEditing)
    }

    func presentCustomResourceMutation(for row: DesktopResourceRow, mode: CustomResourceEditMode) {
        guard let connection, canEditInspectedCustomResource(row.reference) else { return }
        dialogs.resourceMutation = .init(action: .editYAML, target: .init(connection: connection, resource: row.reference),
                                 workspaceNamespace: namespace, customResourceEditMode: mode)
    }

    func presentMaintenance(_ action: MaintenanceAction, for row: DesktopResourceRow) {
        guard !readOnly, let connection, hasVisibleInventory, row.reference.uid != nil,
              action.supports(row.reference.kind), rows.contains(where: { $0.id == row.id }) else { return }
        dialogs.maintenanceRequest = MaintenanceRequest(action: action, target: .init(connection: connection, resource: row.reference),
                                                workspaceNamespace: namespace)
    }

    func presentForwardPreset(_ preset: DesktopForwardPreset, workbench: WorkbenchModel) async throws {
        guard let connection, preset.scope == connection.environmentScope,
              !workbench.isReadOnly(connection), matches(connection, workbench: workbench),
              namespace.contains(preset.namespace),
              let kind = DesktopResourceKind(rawValue: preset.kind), MaintenanceAction.forward.supports(kind) else {
            throw ResourceMutationFailure.changedScope
        }
        let originalNamespace = namespace
        let reference = DesktopResourceReference(kind: kind, name: preset.resource, namespace: preset.namespace, uid: nil)
        do {
            let row = try await DesktopResourceReader.row(reference, in: connection)
            guard !Task.isCancelled, matches(connection, workbench: workbench), namespace == originalNamespace,
                  !workbench.isReadOnly(connection), row.reference.uid != nil else {
                throw ResourceMutationFailure.changedScope
            }
            dialogs.maintenanceRequest = .init(action: .forward, target: .init(connection: connection, resource: row.reference),
                                       input: .forward(local: preset.local, remote: preset.remote, browserScheme: preset.browserScheme),
                                       workspaceNamespace: originalNamespace)
        } catch {
            if !Task.isCancelled {
                maintenance.record(MaintenanceAction.forward.title, target: .init(connection: connection, resource: reference),
                                   detail: error.localizedDescription, failed: true)
            }
            throw error
        }
    }
}
