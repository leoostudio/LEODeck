import AppKit
import SwiftUI

extension DesktopInspector {
    func inlineEventTimeline(warningsOnly: Binding<Bool>, expandedEvents: Binding<Set<DesktopResourceRow.ID>>,
                                     previewLimit: Int? = nil, showsMessages: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let content = activeContent, content.request.inlineEvents {
                if let issue = content.inlineEventsError { errorLabel(issue) }
                if content.events.isEmpty && content.inlineEventsError == nil {
                    emptyInventory("没有相关事件", preview: content.isPreview)
                } else if !content.events.isEmpty {
                    if previewLimit == nil {
                        Toggle(studioText("仅 Warning"), isOn: warningsOnly).toggleStyle(.button).controlSize(.small)
                            .accessibilityIdentifier("desktopEventWarningsOnly")
                    }
                    let events = previewLimit != nil || showsMessages
                        ? content.events.filter(\.warning) + content.events.filter { !$0.warning } : content.events
                    let shown: [DesktopResourceRow] = if let previewLimit {
                        Array(events.prefix(previewLimit))
                    } else {
                        warningsOnly.wrappedValue ? events.filter(\.warning) : events
                    }
                    if shown.isEmpty { emptyInventory("没有 Warning 事件", preview: content.isPreview) }
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(shown) { event in
                            Divider()
                            eventTimelineItem(event, allowNavigation: false, expansion: expandedEvents,
                                              showsMessage: showsMessages)
                        }
                    }
                }
            } else {
                ProgressView(studioText("正在读取事件…")).controlSize(.small)
            }
        }
        .accessibilityIdentifier("desktopEventTimeline")
    }

    var relations: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if isListSelection {
                    Button { workspace.openXRay(row) } label: {
                        Label(studioText("展开依赖树"), systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .accessibilityIdentifier("desktopOpenXRay")
                }
                if row.reference.kind == .replicasets {
                    replicaController
                    workloadPodsSection(preview: false)
                }
                if let content = activeContent {
                    if !row.reference.kind.hasReplicaWorkbench, let issue = content.relations.issue ?? content.error { errorLabel(issue) }
                    if let subjects = row.access?.subjects {
                        subjectLinks(subjects)
                    }
                    if content.relations.links.isEmpty && content.relations.issue == nil && content.error == nil
                        && (row.access?.principals.isEmpty ?? true) && !row.reference.kind.hasReplicaWorkbench {
                        emptyInventory("没有关联资源", preview: content.isPreview)
                    }
                    let links = content.relations.links.filter { link in
                        if row.reference.kind == .replicasets { return link.label != "上级资源" && link.label != "下级资源" }
                        return true
                    }
                    relationGroups(links)
                } else if !row.reference.kind.hasReplicaWorkbench {
                    ProgressView(studioText("正在读取…")).controlSize(.small)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background { replicaScrollTracker }
        }
        .accessibilityIdentifier("desktopRelations")
    }

    @ViewBuilder var replicaScrollTracker: some View {
        if row.reference.kind == .replicasets {
            workloadScrollTracker(contentReady: activeContent.map { !$0.isPreview || $0.error != nil } ?? false)
        }
    }

    func workloadScrollTracker(contentReady: Bool) -> some View {
        let state = workloadState
        let tab = self.tab
        return DesktopResourceScrollTracker(offset: state.scrollOffsets[tab], ready: contentReady, canClampOffset: true,
                                            findsNearbyTable: false) { offset in
            workspace.saveWorkloadInspectorScroll(offset, tab: tab, state: state)
        }
    }

    func relationGroups(_ links: [DesktopResourceRelation]) -> some View {
        let groups = Dictionary(grouping: links, by: \.label)
        return ForEach(groups.keys.sorted {
            relationOrder($0) == relationOrder($1) ? $0 < $1 : relationOrder($0) < relationOrder($1)
        }, id: \.self) { label in
            let category = DesktopRelationCategory(label: label)
            VStack(alignment: .leading, spacing: 6) {
                Label(relationGroupTitle(label), systemImage: category.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(category.color(in: palette))
                    .accessibilityAddTraits(.isHeader)
                ForEach(groups[label] ?? []) { link in
                    relationRow(link.target, color: category.color(in: palette))
                }
            }
        }
    }

    private func relationOrder(_ label: String) -> Int {
        switch label {
        case "上级资源": 0
        case "下级资源": 1
        default: 2
        }
    }

    private func relationGroupTitle(_ label: String) -> String {
        guard label == "下级资源" else { return StudioTranslations.lookup(label) }
        switch row.reference.kind {
        case .deployments: return studioText("管理的 ReplicaSet")
        case .replicasets, .jobs: return studioText("管理的 Pod")
        case .cronjobs: return studioText("关联 Job")
        default: return StudioTranslations.lookup(label)
        }
    }

    func relationRow(_ target: DesktopResourceReference, color: Color) -> some View {
        relationRow(target, color: color, subtitle: [target.kind.title, target.namespace].filter { !$0.isEmpty }.joined(separator: " · ")) {
            EmptyView()
        }
    }

    @ViewBuilder func relationRow<Trailing: View>(_ target: DesktopResourceReference, color: Color, subtitle: String,
                                                          lineLimit: Int? = 2,
                                                          @ViewBuilder trailing: () -> Trailing) -> some View {
        let linksEnabled = workspace.showsResource(target.kind)
        let details = HStack(alignment: .center, spacing: 8) {
            Image(systemName: target.kind.symbol).foregroundStyle(color).frame(width: 17)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(target.name).font(.callout.weight(.medium))
                    .lineLimit(lineLimit).truncationMode(.middle).help(target.name)
                Text(subtitle)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(lineLimit).truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
            if linksEnabled {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(color)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.40), in: RoundedRectangle(cornerRadius: 6))
        if linksEnabled {
            Button { workspace.inspectRelation(target, from: row.reference, in: connection) } label: {
                details.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("desktopInspectRelation-\(target.kind.rawValue)-\(target.name)")
        } else {
            details.textSelection(.enabled)
        }
    }

    @ViewBuilder var events: some View {
        if let content = activeContent {
            if !content.text.isEmpty {
                structuredPanel(raw: content.text, identifier: "desktopEvents") {
                    eventTimeline(content)
                }
            } else {
                eventTimeline(content)
            }
        } else {
            ProgressView(studioText("正在读取事件…")).controlSize(.small).padding(12)
        }
    }

    private func eventTimeline(_ content: Content) -> some View {
        let visibleEvents = warningsOnly ? content.events.filter(\.warning) : content.events
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if let error = content.error {
                    errorLabel(error)
                }
                if content.events.isEmpty && content.error == nil {
                    emptyInventory("没有相关事件", preview: content.isPreview)
                } else if !content.events.isEmpty {
                    Toggle(studioText("仅 Warning"), isOn: $warningsOnly)
                        .toggleStyle(.button).controlSize(.small)
                        .accessibilityIdentifier("desktopEventWarningsOnly")
                    if visibleEvents.isEmpty && content.error == nil {
                        emptyInventory("没有 Warning 事件", preview: content.isPreview)
                    }
                    ForEach(visibleEvents) { event in
                        Divider()
                        eventTimelineItem(event, allowNavigation: false)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("desktopEventTimeline")
    }

    func eventTimelineItem(_ event: DesktopResourceRow, allowNavigation: Bool,
                                   expansion: Binding<Set<DesktopResourceRow.ID>>? = nil,
                                   showsMessage: Bool = false) -> some View {
        let expansion = expansion ?? $expandedEvents
        let detail = event.eventDetail
        let message = detail?.message ?? event.summary
        let time = detail?.lastObserved?.formatted(.dateTime.year().month().day().hour().minute().second().locale(locale)) ?? event.created
        let metadata = [
            time,
            detail?.count.map { studioText("发生 \($0.formatted()) 次") } ?? "",
            detail?.source ?? ""
        ].filter { !$0.isEmpty }.joined(separator: " · ")
        let status = StudioStatusLabel(event.presentationStatus, prominent: true).font(.caption.weight(.medium))
        let title = Text(event.name).font(.callout.weight(.semibold)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)

        return VStack(alignment: .leading, spacing: 6) {
            if showsMessage {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) { status; title }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) { status; title }
                }
            } else {
                status
                title
            }
            if let detail, !detail.targetName.isEmpty, !showsMessage || detail.target?.uid != row.reference.uid {
                if allowNavigation, let target = detail.target {
                    resourceLink(studioText("关联资源"), target: target)
                } else {
                    Label(detail.targetName, systemImage: "link").foregroundStyle(palette.reference)
                        .font(.caption).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !metadata.isEmpty {
                Label(metadata, systemImage: "clock").font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isBatchWorkload,
               let topic = DesktopBatchTroubleshooting.event(reason: detail?.reason, message: message, for: row.reference.kind) {
                batchGuidance(topic)
            }
            if !message.isEmpty && showsMessage {
                Text(message).font(.callout).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !message.isEmpty {
                DisclosureGroup(isExpanded: Binding(get: { expansion.wrappedValue.contains(event.id) }, set: {
                    if $0 { expansion.wrappedValue.insert(event.id) }
                    else { expansion.wrappedValue.remove(event.id) }
                })) {
                    Text(message).font(.caption).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                } label: {
                    if expansion.wrappedValue.contains(event.id) {
                        Text(studioText("事件消息")).font(.caption)
                    } else {
                        Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }
}
