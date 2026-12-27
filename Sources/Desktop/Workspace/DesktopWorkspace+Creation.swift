import Foundation

struct DesktopResourceCreation: Identifiable {
    enum Source {
        case blank, file, clipboard, template(DesktopResourceKind), duplicate(DesktopResourceReference)
    }

    let id = UUID()
    let connection: DesktopConnection
    let generation: UUID
    let namespace: DesktopNamespace
    let configured: [String]
    let accessIdentity: UUID
    let source: Source
}

extension DesktopWorkspace {
    var canPresentResourceCreation: Bool {
        !closed && !changingContext && connection != nil && !readOnly && !batchMode && resourceFinder == nil
            && inventoryAccess.authenticationIssue == nil && !dialogs.editorSession.hasDraft
            && dialogs.resourceCreation == nil && dialogs.configurationEdit == nil && dialogs.resourceMutation == nil
    }

    func presentResourceCreation(_ source: DesktopResourceCreation.Source) {
        guard canPresentResourceCreation, let connection else { return }
        if case .duplicate(let target) = source {
            guard hasVisibleInventory, target.uid?.isEmpty == false, rows.contains(where: { $0.reference == target }),
                  target.kind.clusterScoped || namespace.contains(target.namespace) else { return }
        }
        dialogs.resourceCreation = .init(connection: connection, generation: connectionGeneration, namespace: namespace,
                                         configured: configuredNamespaces, accessIdentity: inventoryAccess.identity, source: source)
    }

    func creationIsCurrent(_ request: DesktopResourceCreation, workbench: WorkbenchModel) -> Bool {
        dialogs.resourceCreation?.id == request.id && !changingContext && !readOnly
            && !workbench.isReadOnly(request.connection) && matches(request.connection, workbench: workbench)
            && request.generation == connectionGeneration && request.namespace == namespace
            && request.configured == configuredNamespaces && request.accessIdentity == inventoryAccess.identity
            && workbench.preferences.configuredNamespaces(in: request.connection.environmentScope).sorted() == request.configured
            && inventoryAccess.authenticationIssue == nil
    }

    func openCreated(_ reference: DesktopResourceReference, request: DesktopResourceCreation, workbench: WorkbenchModel,
                     created: Bool) {
        guard creationIsCurrent(request, workbench: workbench), reference.uid?.isEmpty == false,
              showsResource(reference.kind), canNavigate(toNamespace: reference.namespace) else { return }
        let cleared = !resourceSearch.matches([reference.name])
        dialogs.resourceCreation = nil
        closeBatchArchive()
        panes.sessionPaneExpanded = false
        navigate(to: reference, awaitingRefresh: true)
        let target = reference.kind.objectKind + "/" + reference.name
        dialogs.configurationCreationMessage = (created ? studioText("已创建 \(target)。") : studioText("已核实") + " · " + target)
            + (cleared ? " " + studioText("已清除搜索以显示新资源。") : "")
        showSessions(.activity)
    }
}
