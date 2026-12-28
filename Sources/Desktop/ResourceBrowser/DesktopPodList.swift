import AppKit
import SwiftUI

extension DesktopResourceTable {
    private struct PodHoverNameColumn: NSViewRepresentable {
        let controller: PodHoverHelpController

        func makeNSView(context: Context) -> NSView {
            let view = PodHoverHelpAnchor()
            controller.nameColumn = view
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {}
    }

    fileprivate enum PodHoverKind {
        case identity, containers, versions

        var symbol: String {
            switch self {
            case .identity: "shippingbox"
            case .containers: "square.stack"
            case .versions: "tag"
            }
        }

        var preferredWidth: CGFloat { self == .identity ? 224 : 280 }
        var preferredHeight: CGFloat { self == .identity ? 158 : 220 }
    }

    fileprivate struct PodHoverDetail: Equatable {
        let value: String
        var label: String? = nil
        var count: Int? = nil
        var image: PodImageReference? = nil

        var accessibilityDescription: String {
            [label, value, count.map { "× \($0.formatted())" }].compactMap { $0 }.joined(separator: " · ")
        }

    }

    private struct PodHoverImageFields: View {
        let image: PodImageReference
        let showsTag: Bool
        let palette: WorkbenchPalette

        var body: some View {
            VStack(alignment: .leading, spacing: 7) {
                VStack(alignment: .leading, spacing: 3) {
                    fieldLabel(studioText("镜像地址"))
                    referenceText(image.repository)
                }
                if showsTag {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        fieldLabel(studioText("版本标签"))
                        if let tag = image.tag {
                            referenceText(tag)
                                .foregroundStyle(palette.configuration)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(palette.configuration.opacity(0.1), in: .rect(cornerRadius: 4))
                        } else {
                            Text(studioText("未指定镜像标签")).font(.caption).foregroundStyle(palette.muted)
                        }
                    }
                }
                if let digest = image.digest {
                    let parts = digest.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                    let hasAlgorithm = parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
                    let algorithm = hasAlgorithm ? parts[0].lowercased() : ""
                    let length = algorithm.dropFirst(3)
                    let label = if algorithm.hasPrefix("sha"), !length.isEmpty, length.allSatisfy(\.isNumber) { "SHA-\(length)" }
                        else if hasAlgorithm { algorithm.uppercased() }
                        else { studioText("镜像摘要") }
                    VStack(alignment: .leading, spacing: 3) {
                        fieldLabel(label)
                        referenceText(hasAlgorithm ? String(parts[1]) : digest, wrapEvery: 16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 7).padding(.vertical, 5)
                            .background(palette.well, in: .rect(cornerRadius: 5))
                    }
                }
            }
        }

        private func fieldLabel(_ value: String) -> some View {
            Text(verbatim: value).font(.caption2.weight(.semibold)).foregroundStyle(palette.muted)
        }

        private func referenceText(_ value: String, wrapEvery: Int = 18) -> some View {
            // Give long tags and digests a place to wrap without adding a visible hyphen.
            var result = ""
            var run = 0
            for character in value {
                if character.isLetter || character.isNumber {
                    if run == wrapEvery {
                        result.append("\u{200B}")
                        run = 0
                    }
                    run += 1
                } else {
                    run = 0
                }
                result.append(character)
            }
            return Text(verbatim: result)
                .font(.caption.monospaced())
                .foregroundStyle(palette.ink)
                .accessibilityLabel(Text(verbatim: value))
        }
    }

    private struct PodHoverHelp: NSViewRepresentable {
        let controller: PodHoverHelpController
        let kind: PodHoverKind
        let title: String
        let details: [PodHoverDetail]

        func makeNSView(context: Context) -> PodHoverHelpAnchor {
            let view = PodHoverHelpAnchor()
            view.controller = controller
            return view
        }

        func updateNSView(_ view: PodHoverHelpAnchor, context: Context) {
            if view.kind != kind || view.title != title || view.details != details {
                controller.anchorContentChanged(view)
                view.kind = kind
                view.title = title
                view.details = details
            }
        }

        static func dismantleNSView(_ view: PodHoverHelpAnchor, coordinator: ()) {
            view.controller?.unregister(view)
            view.controller = nil
        }
    }

    fileprivate final class PodHoverHelpAnchor: NSView {
        weak var controller: PodHoverHelpController?
        var kind: PodHoverKind = .identity
        var title = ""
        var details: [PodHoverDetail] = []

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { controller?.register(self) }
            else { controller?.unregister(self) }
        }
    }

    @MainActor final class PodHoverHelpController {
        private let anchors = NSHashTable<PodHoverHelpAnchor>.weakObjects()
        private weak var hovered: PodHoverHelpAnchor?
        private weak var panelAnchor: PodHoverHelpAnchor?
        fileprivate weak var nameColumn: NSView?
        private var panel: NSView?
        private var monitor: Any?
        private var pendingShow: Task<Void, Never>?
        private var pendingClose: Task<Void, Never>?
        var enabled = true {
            didSet { if !enabled { dismiss() } }
        }

        fileprivate func register(_ anchor: PodHoverHelpAnchor) {
            anchors.add(anchor)
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .mouseEntered, .mouseExited,
                                                                    .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] event in
                    guard let self else { return event }
                    return track(event)
                }
            }
        }

        fileprivate func unregister(_ anchor: PodHoverHelpAnchor) {
            anchorContentChanged(anchor)
            anchors.remove(anchor)
            if anchors.count == 0, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        fileprivate func anchorContentChanged(_ anchor: PodHoverHelpAnchor) {
            if hovered === anchor || panelAnchor === anchor { dismiss() }
        }

        private func track(_ event: NSEvent) -> NSEvent? {
            guard enabled, let window = event.window else { return event }
            if let panel, panel.window === window, panel.bounds.contains(panel.convert(event.locationInWindow, from: nil)) {
                if event.type != .mouseExited {
                    cancelShow()
                    cancelClose()
                    hovered = panelAnchor
                }
                if event.type == .scrollWheel, let scrollView = previewScrollView(in: panel) {
                    let clip = scrollView.contentView
                    let lineHeight = event.hasPreciseScrollingDeltas ? 1 : scrollView.verticalLineScroll
                    let delta = event.scrollingDeltaY * lineHeight
                    var visible = clip.bounds
                    visible.origin.y += clip.isFlipped ? -delta : delta
                    clip.scroll(to: clip.constrainBoundsRect(visible).origin)
                    scrollView.reflectScrolledClipView(clip)
                    return nil
                }
                return event
            }
            if event.type == .scrollWheel { dismiss(); return event }
            let anchor = anchors.allObjects.first {
                $0.window === window && !$0.isHiddenOrHasHiddenAncestor
                    && $0.bounds.intersection($0.visibleRect).contains($0.convert(event.locationInWindow, from: nil))
            }
            if event.type == .leftMouseDown || event.type == .rightMouseDown {
                if hovered !== anchor { dismiss() }
                return event
            }
            guard let anchor else {
                cancelShow()
                hovered = nil
                if panel == nil { dismiss() }
                else if let panel, pendingClose == nil {
                    let cardBounds = panel.convert(panel.bounds, to: nil)
                    let path = panelAnchor.map { cardBounds.union($0.convert($0.bounds, to: nil)) }
                    let delay: Duration = path?.contains(event.locationInWindow) == true ? .milliseconds(400) : .milliseconds(180)
                    pendingClose = Task { [weak self] in
                        try? await Task.sleep(for: delay)
                        if !Task.isCancelled { self?.dismiss() }
                    }
                }
                return event
            }
            cancelClose()
            guard hovered !== anchor else { return event }
            cancelShow()
            hovered = anchor
            if panelAnchor === anchor { return event }
            pendingShow = Task { [weak self, weak anchor] in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled, let self, let anchor, anchor.window != nil else { return }
                show(anchor)
            }
            return event
        }

        private func previewScrollView(in view: NSView) -> NSScrollView? {
            if let scrollView = view as? NSScrollView { return scrollView }
            for child in view.subviews {
                if let scrollView = previewScrollView(in: child) { return scrollView }
            }
            return nil
        }

        private func cancelShow() {
            pendingShow?.cancel()
            pendingShow = nil
        }

        private func cancelClose() {
            pendingClose?.cancel()
            pendingClose = nil
        }

        private func dismiss() {
            cancelShow()
            cancelClose()
            hovered = nil
            panel?.removeFromSuperview()
            panel = nil
            panelAnchor = nil
        }

        private func show(_ anchor: PodHoverHelpAnchor) {
            pendingShow = nil
            guard let windowContent = anchor.window?.contentView, let nameColumn,
                  nameColumn.window === anchor.window else { return }
            let attachment = anchor.convert(anchor.bounds, to: windowContent)
            let scrollView = anchor.enclosingScrollView
            let viewport = scrollView.map { $0.contentView.convert($0.contentView.bounds, to: windowContent) }
                ?? windowContent.bounds
            let column = nameColumn.convert(nameColumn.bounds, to: windowContent).insetBy(dx: 4, dy: 0)
            let panelArea = scrollView == nil ? column : viewport.intersection(windowContent.bounds).insetBy(dx: 8, dy: 0)
            // Leave room for the trailing restart column when the card expands into the list.
            let panelMaxX = max(column.maxX, panelArea.maxX - 40)
            let width = min(anchor.kind.preferredWidth, panelMaxX - panelArea.minX)
            guard width > 0 else { return }
            let row = if let table = scrollView?.documentView as? NSTableView,
                         case let index = table.row(at: anchor.convert(CGPoint(x: anchor.bounds.midX, y: anchor.bounds.midY), to: table)),
                         index >= 0 {
                table.convert(table.rect(ofRow: index), to: windowContent)
            } else {
                attachment.insetBy(dx: 0, dy: -18)
            }
            let dark = anchor.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let palette = WorkbenchPalette(scheme: dark ? .dark : .light)
            let isIdentity = anchor.kind == .identity
            let isContainerPreview = anchor.kind == .containers
            let tint = isIdentity ? palette.reference : palette.configuration
            let heading = HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: anchor.kind.symbol).accessibilityHidden(true)
                Text(verbatim: anchor.title).accessibilityAddTraits(.isHeader)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(tint.opacity(0.09))
            .fixedSize(horizontal: false, vertical: true)
            let detailSpacing: CGFloat = if isIdentity { 4 } else if isContainerPreview { 18 } else { 10 }
            let details = VStack(alignment: .leading, spacing: detailSpacing) {
                ForEach(Array(anchor.details.enumerated()), id: \.offset) { _, detail in
                    VStack(alignment: .leading, spacing: 5) {
                        if let label = detail.label {
                            HStack(alignment: .firstTextBaseline) {
                                Text(verbatim: label)
                                    .font(.caption.weight(isContainerPreview ? .bold : .semibold))
                                    .foregroundStyle(tint)
                                if let count = detail.count {
                                    Spacer(minLength: 8)
                                    Text(verbatim: "× \(count.formatted())")
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(tint)
                                        .fixedSize()
                                }
                            }
                        }
                        if let image = detail.image {
                            PodHoverImageFields(image: image, showsTag: detail.count == nil, palette: palette)
                        } else if detail.value != detail.label {
                            Text(verbatim: detail.value).font(.caption).foregroundStyle(palette.muted)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .fixedSize(horizontal: false, vertical: true)
            let preview = VStack(spacing: 0) { heading; details }
            let idealHeight = NSHostingView(rootView: preview.frame(width: width)).fittingSize.height
            let preferredHeight = min(idealHeight, anchor.kind.preferredHeight)
            let gap: CGFloat = 4
            let flipped = windowContent.isFlipped
            let below = (flipped ? viewport.maxY - row.maxY : row.minY - viewport.minY) - 2 * gap
            let above = (flipped ? row.minY - viewport.minY : viewport.maxY - row.maxY) - 2 * gap
            let placeBelow = preferredHeight <= below || below >= above
            let height = min(preferredHeight, placeBelow ? below : above)
            guard height > 0 else { return }

            let shape = RoundedRectangle(cornerRadius: 8)
            let headingHeight = NSHostingView(rootView: heading.frame(width: width)).fittingSize.height
            let card = NSHostingView(rootView: Group {
                if idealHeight <= height {
                    preview
                } else if headingHeight <= height - 30 {
                    VStack(spacing: 0) {
                        heading
                        ScrollView { details }.scrollIndicators(.visible)
                    }
                } else {
                    ScrollView { preview }.scrollIndicators(.visible)
                }
            }
            .frame(width: width, height: height, alignment: .topLeading)
            .background(palette.surface)
            .clipShape(shape)
            .overlay { shape.strokeBorder(tint.opacity(0.26)) }
            .accessibilityElement(children: .contain))
            card.wantsLayer = true
            card.shadow = NSShadow()
            card.layer?.shadowOpacity = 0.14
            card.layer?.shadowRadius = 5
            card.layer?.shadowOffset = CGSize(width: 0, height: -2)

            let x = min(max(attachment.minX, panelArea.minX), panelMaxX - width)
            let y = if placeBelow { flipped ? row.maxY + gap : row.minY - height - gap }
                else { flipped ? row.minY - height - gap : row.maxY + gap }
            card.frame = CGRect(x: x, y: y, width: width, height: height)
            panel?.removeFromSuperview()
            windowContent.addSubview(card, positioned: .above, relativeTo: nil)
            panel = card
            panelAnchor = anchor
        }
    }

    private struct PodListColumnWidths {
        let status: CGFloat
        let number: CGFloat

        var hierarchyIndent: CGFloat { status >= 120 ? 14 : 10 }

        init(availableWidth: CGFloat) {
            if availableWidth >= 445 {
                status = 122
                number = 46
            } else if availableWidth >= 380 {
                status = 78
                number = 46
            } else {
                status = 60
                number = 34
            }
        }
    }

    private var podDisclosureWidth: CGFloat { 12 }
    private var podNameSpacing: CGFloat { 7 }
    private var podColumnSpacing: CGFloat { 6 }
    private var podRowVerticalPadding: CGFloat { 2 }
    private var podWorkloadSpacing: CGFloat { 8 }

    var podList: some View {
        let grouped = workspace.groupPodsByWorkload
        let sections = grouped ? workspace.podListSections : []
        let path = podDisclosurePath(in: sections, visible: rows)
        let location = PodLocation(selection: workspace.selection, path: path?.map(\.id), grouped: grouped)
        let columnWidths = PodListColumnWidths(availableWidth: width)
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                podColumns(widths: columnWidths, measuresNameColumn: true) {
                    podColumnHeader(studioText("名称"), kind: nil)
                } status: {
                    podColumnHeader(studioText("状态"), kind: .status)
                } readiness: {
                    podColumnHeader(studioText("就绪"), kind: .ready)
                } restarts: {
                    podColumnHeader(studioText("重启"), kind: .restarts)
                }
                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                .padding(.horizontal, 20).padding(.vertical, 6)
                .background(palette.well)
                Divider()
                List(selection: resourceSelection(preservingGroupedPod: true)) {
                    if grouped {
                        ForEach(sections) { section in
                            Section {
                                ForEach(section.items) { item in
                                    switch item {
                                    case .group(let group):
                                        podWorkloadRows(group, widths: columnWidths,
                                                        spacingBefore: item.id == section.items.first?.id ? 0 : podWorkloadSpacing)
                                    case .pod(let row): podItem(row, widths: columnWidths)
                                    }
                                }
                            } header: {
                                Text(section.id.title)
                                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                    .textCase(nil).accessibilityAddTraits(.isHeader)
                            }
                        }
                    } else {
                        ForEach(rows) { row in
                            podItem(row, widths: columnWidths)
                        }
                    }
                }
                .listStyle(.plain)
                .background { resourceScrollTracker }
                // Grouping reparents rows. Recreate the native list so it doesn't mutate the selection during the move.
                .id(workspace.groupPodsByWorkload)
                .id(workspace.podListIdentity)
                // A scope switch can restore a different selection and section tree in the same update.
                .id(workspace.namespace)
                .focused(resourceTableFocused)
                .accessibilityIdentifier("desktopResourceTable")
                .contextMenu(forSelectionType: DesktopResourceRow.ID.self) { ids in
                    if let row = rows.first(where: { ids.contains($0.id) }) { resourceContextActions(row) }
                }
                .onKeyPress(.return) {
                    guard let selection = workspace.selection, rows.contains(where: { $0.id == selection }) else { return .ignored }
                    workspace.inspectSelection()
                    return .handled
                }
            }
            .onAppear {
                let locating = workspace.relatedPodTarget != nil
                if locating || savedResourceScrollOffset == nil {
                    revealGroupedPod(path, with: proxy, respectingDisclosure: !locating)
                }
            }
            .onChange(of: workspace.relatedPodTarget) { _, target in
                if let target, workspace.selectedRow?.reference == target { revealGroupedPod(path, with: proxy) }
            }
            .onChange(of: location) { old, new in
                let locating = workspace.relatedPodTarget != nil && workspace.relatedPodTarget == workspace.selectedRow?.reference
                revealGroupedPod(path, with: proxy, respectingDisclosure: old.selection == new.selection && !locating)
            }
        }
    }

    @ViewBuilder private func podWorkloadRows(_ group: DesktopPodGroup, widths: PodListColumnWidths,
                                              spacingBefore: CGFloat) -> some View {
        let showsNamespace = group.members.totalCount == 1
        let expanded = isPodGroupExpanded(group.disclosure)
        podGroupHeader(group, widths: widths, expanded: expanded, spacingBefore: spacingBefore)
        if expanded {
            ForEach(group.revisions) { revision in
                let revisionExpanded = isPodGroupExpanded(revision.disclosure)
                podRevisionHeader(revision, widths: widths, expanded: revisionExpanded)
                if revisionExpanded {
                    ForEach(revision.members.prioritizedPods) { row in
                        podItem(row, widths: widths, group: group, revisionTitle: revision.title,
                                depth: 2, showsNamespace: showsNamespace)
                    }
                }
            }
            ForEach(group.directPods) { row in
                podItem(row, widths: widths, group: group, depth: 1, showsNamespace: showsNamespace)
            }
        }
    }

    private struct PodLocation: Equatable {
        let selection: DesktopResourceRow.ID?
        let path: [DesktopResourceReference]?
        let grouped: Bool
    }

    private func podDisclosurePath(in sections: [DesktopPodGroup.Section],
                                   visible rows: [DesktopResourceRow]) -> [DesktopPodGroup.Disclosure]? {
        guard let selection = workspace.selection, rows.contains(where: { $0.id == selection }) else { return nil }
        for section in sections {
            for item in section.items {
                if case .group(let group) = item, let path = group.disclosurePath(to: selection) { return path }
            }
        }
        return []
    }

    private func podDisclosureOverride(for id: DesktopResourceReference) -> Bool? {
        filteringPods ? filteredPodDisclosure[id] : podDisclosure[id]
    }

    private func isPodGroupExpanded(_ group: DesktopPodGroup.Disclosure) -> Bool {
        group.isExpanded(whenFiltering: filteringPods, override: podDisclosureOverride(for: group.id))
    }

    private func setPodGroupExpanded(_ expanded: Bool, for id: DesktopResourceReference) {
        if filteringPods { filteredPodDisclosure[id] = expanded }
        else { podDisclosure[id] = expanded }
    }

    private func revealGroupedPod(_ path: [DesktopPodGroup.Disclosure]?, with proxy: ScrollViewProxy,
                                  respectingDisclosure: Bool = false) {
        guard let path, let selection = workspace.selection else { return }
        if respectingDisclosure && path.contains(where: { podDisclosureOverride(for: $0.id) == false }) { return }
        for group in path where !isPodGroupExpanded(group) {
            setPodGroupExpanded(true, for: group.id)
        }
        // Wait for the native list to finish reconciling selection and disclosure before scrolling.
        let grouped = workspace.groupPodsByWorkload
        let scope = workspace.listScopeGeneration
        Task { @MainActor in
            guard workspace.selection == selection, workspace.listScopeGeneration == scope,
                  workspace.usesPodList, workspace.groupPodsByWorkload == grouped else { return }
            proxy.scrollTo(selection)
            workspace.didRevealRelatedPod(workspace.selectedRow?.reference)
        }
    }

    private var podRowInsets: EdgeInsets { .init(top: 0, leading: 12, bottom: 0, trailing: 12) }

    private func podColumnHeader(_ title: String, kind: DesktopResourceColumn.Kind?) -> some View {
        let active = workspace.sortOrder.first
        let selected = active?.column?.kind == kind
        let descending = selected && active?.order == .reverse
        return Button {
            let column = kind.map { DesktopResourceColumn(kind: $0) }
            workspace.sortOrder = [.init(column: column, order: selected && !descending ? .reverse : .forward)]
        } label: {
            HStack(spacing: 2) {
                Text(title)
                if selected {
                    Image(systemName: descending ? "chevron.down" : "chevron.up")
                        .font(.caption2).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(studioText("按\(title)排序"))
        .help(studioText("按\(title)排序"))
    }

    private func podColumns<Name: View, Status: View, Readiness: View, Restarts: View>(
        widths: PodListColumnWidths, measuresNameColumn: Bool = false,
        @ViewBuilder name: () -> Name, @ViewBuilder status: () -> Status,
        @ViewBuilder readiness: () -> Readiness, @ViewBuilder restarts: () -> Restarts
    ) -> some View {
        HStack(spacing: podColumnSpacing) {
            name().frame(minWidth: 0, maxWidth: .infinity, alignment: .leading).layoutPriority(1)
                .background {
                    if measuresNameColumn { PodHoverNameColumn(controller: podHoverHelp) }
                }
            status().frame(width: widths.status, alignment: .leading)
            readiness().lineLimit(1).minimumScaleFactor(0.7).frame(width: widths.number, alignment: .center)
            restarts().lineLimit(1).minimumScaleFactor(0.7).frame(width: widths.number, alignment: .center)
        }
        .frame(maxWidth: .infinity)
    }

    private func podGroupHeader(_ group: DesktopPodGroup, widths: PodListColumnWidths,
                                expanded: Bool, spacingBefore: CGFloat) -> some View {
        let count = podGroupCountTitle(group.members)
        let ownerKind = group.owner.kind.presetKind?.title ?? (group.owner.kind == .jobs ? "Job" : group.owner.kind.title)
        let kindTint = podGroupTint(group.owner.kind)
        let compact = widths.status < 120
        let groupDetails = [ownerKind + " · " + group.owner.namespace, count]
        let heading = podItemTitle(group.owner.name, details: groupDetails).fontWeight(.semibold)
        return podDisclosureHeader(group.disclosure, members: group.members, widths: widths,
                                   expanded: expanded, spacingBefore: spacingBefore, markerTint: expanded ? kindTint : nil) {
            HStack(spacing: podNameSpacing) {
                podNameIcon(podGroupSymbol(group.owner.kind), tint: kindTint, compact: compact)
                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            heading
                            resourceMetadataBadge(ownerKind, tint: kindTint)
                            podGroupCount(count)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        HStack(spacing: 5) {
                            heading
                            podGroupCount(count)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        heading
                    }
                    podGroupImages(group.members.imageVersions, namespace: group.owner.namespace)
                    if group.deploymentOwnershipUnknown {
                        Text(studioText("Deployment 归属未知"))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
        }
        .accessibilityIdentifier("desktopPodGroup-" + (group.owner.uid ?? group.owner.name))
    }

    private func podRevisionHeader(_ revision: DesktopPodGroup.Revision, widths: PodListColumnWidths, expanded: Bool) -> some View {
        let count = podGroupCountTitle(revision.members)
        let heading = podItemTitle(revision.title, details: [revision.id.name, count])
            .fontWeight(.semibold)
            .accessibilityLabel(revision.title + " · " + count)
        return podDisclosureHeader(revision.disclosure, members: revision.members, widths: widths,
                                   expanded: expanded, isRevision: true) {
            HStack(spacing: podNameSpacing) {
                podNameIcon("square.on.square", tint: palette.network, compact: widths.status < 120)
                VStack(alignment: .leading, spacing: 3) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            heading
                            podGroupCount(count).accessibilityHidden(true)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        heading
                    }
                    podGroupImages(revision.members.imageVersions, namespace: "")
                }
            }
        }
        .accessibilityIdentifier("desktopPodRevision-" + (revision.id.uid ?? revision.id.name))
    }

    private func podGroupCountTitle(_ members: DesktopPodGroup.Members) -> String {
        let visible = members.pods.count.formatted()
        let total = members.totalCount.formatted()
        if filteringPods || members.pods.count != members.totalCount { return studioText("匹配 \(visible)/\(total)") }
        return studioText("\(total) 个 Pod")
    }

    private func podDisclosureHeader<Name: View>(_ disclosure: DesktopPodGroup.Disclosure, members: DesktopPodGroup.Members,
                                                  widths: PodListColumnWidths, expanded: Bool, isRevision: Bool = false,
                                                  spacingBefore: CGFloat = 0, markerTint: Color? = nil,
                                                  @ViewBuilder name: () -> Name) -> some View {
        let states = members.states
        let ready = states[.ready, default: 0].formatted()
        let visible = members.pods.count.formatted()
        let restarts = members.pods.reduce(0) { $0 + $1.restarts }
        let indent = isRevision ? widths.hierarchyIndent : 0
        let canOpenLogs = offersGroupLogs(disclosure.id)
        return Button { setPodGroupExpanded(!expanded, for: disclosure.id) } label: {
            podColumns(widths: widths) {
                HStack(spacing: podNameSpacing) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .frame(width: podDisclosureWidth)
                        .background(alignment: .leading) {
                            if let markerTint {
                                Capsule()
                                    .fill(markerTint.opacity(contrast == .increased ? 1 : 0.76))
                                    .frame(width: 2, height: 12)
                                    .offset(x: -4)
                                    .allowsHitTesting(false)
                            }
                        }
                        .accessibilityHidden(true)
                    name()
                        .padding(.trailing, canOpenLogs ? DesktopGroupLogTarget.shortcutWidth : 0)
                        .background {
                            if canOpenLogs {
                                DesktopGroupLogTarget(owner: disclosure.id) {
                                    setPodGroupExpanded(!expanded, for: disclosure.id)
                                }
                            }
                        }
                }
                .padding(.leading, indent)
            } status: {
                podStatusSummary(states, width: widths.status)
            } readiness: {
                if states[.completed] == members.pods.count { emptyPodValue(studioText("就绪不适用")) }
                else {
                    Text("\(ready)/\(visible)").monospacedDigit()
                        .help(studioText("已就绪 Pod / 当前显示 Pod"))
                        .accessibilityLabel(studioText("已就绪 Pod \(ready)/\(visible)"))
                }
            } restarts: {
                podItemRestarts(restarts)
            }
            .padding(.vertical, isRevision ? 3 : 5).frame(minHeight: isRevision ? 32 : 42).contentShape(Rectangle())
            .padding(.vertical, podRowVerticalPadding)
        }
        .buttonStyle(.plain)
        .padding(.top, spacingBefore)
        .listRowInsets(podRowInsets).selectionDisabled()
        .contextMenu { groupLogActions(disclosure.id) }
        .accessibilityActions {
            if canOpenLogs { Button(studioText("查看组日志")) { workspace.openGroupLog(disclosure.id) } }
        }
        .accessibilityValue(studioText(expanded ? "已展开" : "已折叠"))
        .accessibilityHint(studioText(expanded ? "折叠 Pod 组" : "展开 Pod 组")
                           + (canOpenLogs ? " · " + studioText("双击名称查看组日志") : ""))
    }

    private func podStatusSummary(_ counts: [DesktopPodState: Int], width: CGFloat) -> some View {
        let states = DesktopPodState.allCases.filter { counts[$0] != nil }
        let columns = width >= 120 ? 3 : 2
        let spacing: CGFloat = 4
        let cellWidth = (width - CGFloat(columns - 1) * spacing) / CGFloat(columns)
        let rowCount = (states.count + columns - 1) / columns
        // Lay out all status marks with the native list row so scrolling cannot leave a lazy cell at the wrong origin.
        return Grid(alignment: .leading, horizontalSpacing: spacing, verticalSpacing: 3) {
            ForEach(0..<rowCount, id: \.self) { row in
                GridRow {
                    ForEach(states.dropFirst(row * columns).prefix(columns), id: \.self) { state in
                        DesktopPodStatusMark(state: state, count: counts[state])
                            .frame(width: cellWidth, alignment: .leading)
                    }
                }
            }
        }
        .font(.caption)
    }

    private func podGroupSymbol(_ kind: DesktopResourceKind) -> String {
        switch kind {
        case .statefulsets: "externaldrive"
        case .daemonsets: "point.3.connected.trianglepath.dotted"
        case .jobs: "checklist"
        default: kind.symbol
        }
    }

    private func podGroupTint(_ kind: DesktopResourceKind) -> Color {
        switch kind {
        case .deployments, .jobs: palette.configuration
        case .statefulsets, .daemonsets: palette.network
        default: palette.reference
        }
    }

    private func podItemTitle(_ value: String, details: [String]) -> some View {
        Text(value).font(.callout).lineLimit(1).minimumScaleFactor(0.9).truncationMode(.middle)
            .background {
                PodHoverHelp(controller: podHoverHelp, kind: .identity, title: value, details: details.map { PodHoverDetail(value: $0) })
            }
    }

    private func podGroupCount(_ value: String) -> some View {
        Text(value).font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
    }

    private func podNameIcon(_ symbol: String, tint: Color, compact: Bool) -> some View {
        DesktopResourceIdentityIcon(symbol: symbol, tint: tint, compact: compact)
    }

    func resourceMetadataBadge(_ title: String, symbol: String? = nil, suffix: String? = nil,
                                       tint: Color, monospaced: Bool = false) -> some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol).font(.caption2).accessibilityHidden(true) }
            Text(title).fontDesign(monospaced ? .monospaced : .default).lineLimit(1).truncationMode(.middle)
            if let suffix { Text(suffix).monospacedDigit().fixedSize() }
        }
        .font(.caption.weight(.medium)).foregroundStyle(tint)
        .padding(.horizontal, 5).padding(.vertical, 1)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }

    func resourceNamespaceBadge(_ namespace: String) -> some View {
        let label = studioText("命名空间") + " · " + namespace
        return resourceMetadataBadge(namespace, symbol: "square.stack", tint: palette.network)
            .help(label).accessibilityLabel(label)
    }

    private func podGroupImages(_ versions: [DesktopPodGroup.ImageVersion], namespace: String) -> some View {
        let imageHelp = versions.map { version in
            let tag = version.image.map { $0.tag ?? studioText("未指定镜像标签") }
            return PodHoverDetail(value: version.image?.fullName ?? version.label, label: tag ?? version.label,
                                  count: version.count, image: version.image)
        }
        let scope = namespace.isEmpty ? "" : studioText("命名空间") + " · " + namespace + " · "
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                podVersionsLine(versions, limit: 2)
                if !namespace.isEmpty { resourceNamespaceBadge(namespace) }
            }
            .fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 2).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1, showsIcon: false).fixedSize(horizontal: true, vertical: false)
            podVersionsLine(versions, limit: 1, showsIcon: false, showsCount: false).fixedSize(horizontal: true, vertical: false)
            if let first = versions.first {
                let more = versions.count - 1
                resourceMetadataBadge(first.label, suffix: more > 0 ? "+\(more.formatted())" : nil,
                                      tint: first.image == nil ? palette.muted : palette.configuration, monospaced: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(scope + studioText("镜像版本") + " · "
                            + versions.map { "\($0.label) × \($0.count.formatted())" }.joined(separator: " · "))
        .accessibilityIdentifier("desktopPodGroupImageVersions")
        .background { PodHoverHelp(controller: podHoverHelp, kind: .versions, title: studioText("镜像版本"), details: imageHelp) }
    }

    private func podVersionsLine(_ versions: [DesktopPodGroup.ImageVersion], limit: Int,
                                 showsIcon: Bool = true, showsCount: Bool = true) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(versions.prefix(limit).enumerated()), id: \.offset) { index, version in
                let count = versions.count > 1 && showsCount ? "×\(version.count.formatted())" : nil
                resourceMetadataBadge(version.label, symbol: showsIcon && index == 0 ? "tag" : nil, suffix: count,
                                      tint: version.image == nil ? palette.muted : palette.configuration, monospaced: true)
            }
            if versions.count > limit {
                resourceMetadataBadge("+\((versions.count - limit).formatted())", tint: palette.muted).fixedSize()
            }
        }
    }

    private func podItem(_ row: DesktopResourceRow, widths: PodListColumnWidths, group: DesktopPodGroup? = nil,
                         revisionTitle: String? = nil, depth: Int = 0, showsNamespace: Bool = true) -> some View {
        let state = DesktopPodState(row)
        let workload = group?.owner
        let replica = workload?.kind == .deployments && row.controllerOwner?.kind == .replicasets ? row.controllerOwner : nil
        let ownershipRevision = DesktopPodGroup.ownershipRevision(for: row, workload: workload, replicaSets: workspace.podReplicaSets)
        let confirmedRevision = ownershipRevision.number
        let confirmedRevisionTitle = confirmedRevision.map { studioText("修订 #\($0.formatted())") } ?? revisionTitle
        let indent = depth > 0 ? podDisclosureWidth + podNameSpacing + CGFloat(depth) * widths.hierarchyIndent : 0
        let namespace = showsNamespace && workspace.namespace.isAggregate ? row.namespace : nil
        let customLabel = row.labels[subtitleLabel].map { "\(subtitleLabel)=\($0)" }
        let revision = replica.map { owner in
            row.labels["pod-template-hash"].flatMap { owner.name.hasSuffix("-" + $0) ? $0 : nil } ?? owner.name
        }
        let owner = row.controllerOwner.map { ($0.kind.presetKind?.title ?? $0.kind.title) + "/" + $0.name }
        let namespaceDetail = studioText("命名空间") + " · " + row.namespace
        let workloadDetail = workload.map { studioText("所属工作负载") + " · " + $0.name }
        let displayedRevision = confirmedRevisionTitle ?? replica?.name
        let ancestry = [namespaceDetail, workloadDetail, confirmedRevisionTitle].compactMap { $0 }
        let context = ancestry + [owner, customLabel].compactMap { $0 }
        let showsOwnership = workload != nil && workspace.selection == row.id
        return podColumns(widths: widths) {
            HStack(spacing: podNameSpacing) {
                podNameIcon("shippingbox", tint: palette.reference, compact: widths.status < 120)
                VStack(alignment: .leading, spacing: 3) {
                    podItemTitle(row.name, details: context)
                        .fontWeight(.medium)
                        .accessibilityLabel(([row.name] + ancestry).joined(separator: " · "))
                    let imageSubtitle = podImageSubtitle(row.pod, namespace: namespace, revision: revision,
                                                         replica: replica?.name, customLabel: customLabel,
                                                         showsHoverHelp: !showsOwnership)
                    if let group {
                        ZStack(alignment: .leading) {
                            // Reserve the subtitle line when a grouped Pod has no image details.
                            Text(verbatim: " ").font(.caption.weight(.medium)).padding(.vertical, 1).hidden()
                            imageSubtitle.opacity(showsOwnership ? 0 : 1)
                                .allowsHitTesting(!showsOwnership)
                                .accessibilityHidden(showsOwnership)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .overlay(alignment: .leading) {
                            if showsOwnership {
                                podOwnershipSubtitle(group, namespace: workspace.namespace.isAggregate ? row.namespace : nil,
                                                     revisionTitle: displayedRevision,
                                                     revision: ownershipRevision)
                                    .background {
                                        let details = [namespaceDetail, workloadDetail, displayedRevision].compactMap { $0 }
                                        PodHoverHelp(controller: podHoverHelp, kind: .identity, title: row.name,
                                                     details: details.map { PodHoverDetail(value: $0) })
                                    }
                            }
                        }
                    } else {
                        imageSubtitle
                    }
                }
            }
            .padding(.leading, indent)
        } status: {
            DesktopPodStatusMark(state: state, detail: widths.status >= 120 ? row.presentationStatus.title : nil,
                                 showsLabel: widths.status >= 75)
                .font(.caption.weight(.medium)).minimumScaleFactor(0.82)
                .help(row.presentationStatus.title)
        } readiness: {
            if !row.ready.isEmpty, state != .completed { podReadiness(row.ready) }
            else { emptyPodValue(studioText(state == .completed ? "就绪不适用" : "就绪数据不可用")) }
        } restarts: {
            podItemRestarts(row.restarts)
        }
        .padding(.vertical, 3).frame(minHeight: 31).contentShape(Rectangle())
        .padding(.vertical, podRowVerticalPadding)
        .background { DesktopResourceRowIdentity(id: row.id) }
        .accessibilityHint(studioText("单击检查 Pod，双击查看日志"))
        .accessibilityAction(named: Text(studioText("检查资源"))) { inspectPod(row) }
        .accessibilityAction(named: Text(studioText("查看日志"))) { workspace.openPodRowLog(row) }
        .listRowInsets(podRowInsets).tag(row.id).id(row.id)
        .accessibilityIdentifier("desktopPodItem-" + row.id)
    }

    private func podOwnershipSubtitle(_ group: DesktopPodGroup, namespace: String?,
                                      revisionTitle: String?, revision: DesktopPodGroup.OwnershipRevision) -> some View {
        let qualifiedName = namespace.map { $0 + "/" + group.owner.name } ?? group.owner.name
        let fullPath = [qualifiedName, revisionTitle].compactMap { $0 }.joined(separator: " › ")
        return ViewThatFits(in: .horizontal) {
            Text(verbatim: fullPath).fixedSize(horizontal: true, vertical: false)
            if let revisionTitle, revision.number == nil {
                HStack(spacing: 2) {
                    compactPodOwnershipName(group, showsNamespace: namespace != nil, revision: revision)
                    Text(verbatim: "› " + revisionTitle).truncationMode(.middle)
                }
            } else {
                compactPodOwnershipName(group, showsNamespace: namespace != nil, revision: revision)
            }
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .padding(.vertical, 1)
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    private func compactPodOwnershipName(_ group: DesktopPodGroup, showsNamespace: Bool,
                                         revision: DesktopPodGroup.OwnershipRevision) -> some View {
        let compact = group.compactOwnershipPaths(showsNamespace: showsNamespace, revision: revision)
        let suffix = revision.number.map { "›#" + $0.formatted() } ?? ""
        var seen: Set<String> = []
        let distinctPaths = compact.paths.filter { seen.insert($0).inserted }
        return ViewThatFits(in: .horizontal) {
            ForEach(distinctPaths, id: \.self) { path in
                Text(verbatim: path + suffix)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Text(verbatim: compact.fallback + suffix)
                .allowsTightening(true)
                .minimumScaleFactor(0.8)
                .truncationMode(.head)
        }
        .font(.caption2.weight(.medium))
    }

    @ViewBuilder func podImageSubtitle(_ pod: PodResult?, namespace: String? = nil, revision: String? = nil,
                                              replica: String? = nil, customLabel: String? = nil,
                                              showsHoverHelp: Bool = true) -> some View {
        let applicationContainers = pod?.applicationContainers ?? []
        let image = pod?.primaryApplicationContainer?.declaredImage
        let replicaLabel = replica.map { "ReplicaSet · " + $0 }
        if let image {
            let context = [namespace, replicaLabel, customLabel].compactMap { $0 }.joined(separator: " · ")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    podImageTag(image, containers: applicationContainers, showsHoverHelp: showsHoverHelp)
                    podItemContext(namespace: namespace, revision: revision, replicaLabel: replicaLabel, customLabel: customLabel)
                }
                .fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 4) {
                    podImageTag(image, containers: applicationContainers, context: context, showsHoverHelp: showsHoverHelp)
                    if let namespace { resourceNamespaceBadge(namespace).fixedSize() }
                }
                .fixedSize(horizontal: true, vertical: false)
                podImageTag(image, containers: applicationContainers, context: context, showsHoverHelp: showsHoverHelp)
                    .fixedSize(horizontal: true, vertical: false)
                podImageTag(image, containers: applicationContainers, context: context, compact: true, showsHoverHelp: showsHoverHelp)
            }
        } else {
            podItemContext(namespace: namespace, revision: revision, replicaLabel: replicaLabel, customLabel: customLabel)
        }
    }

    @ViewBuilder private func podItemContext(namespace: String?, revision: String?, replicaLabel: String?, customLabel: String?) -> some View {
        if namespace != nil || revision != nil || customLabel != nil {
            HStack(spacing: 4) {
                if let namespace { resourceNamespaceBadge(namespace) }
                if let revision, let replicaLabel {
                    resourceMetadataBadge(revision, symbol: "square.on.square", tint: palette.network, monospaced: true)
                        .help(replicaLabel).accessibilityLabel(replicaLabel)
                }
                if let customLabel {
                    resourceMetadataBadge(customLabel, tint: palette.muted, monospaced: true).help(customLabel)
                }
            }
        }
    }

    private func podImageTag(_ image: PodImageReference, containers: [PodResult.Container], context: String = "",
                             compact: Bool = false, showsHoverHelp: Bool) -> some View {
        let more = containers.count - 1
        var details = containers.map { container in
            let reference = container.declaredImage
            return PodHoverDetail(value: reference?.fullName ?? studioText("镜像未知"), label: container.name, image: reference)
        }
        if !context.isEmpty { details.append(PodHoverDetail(value: context)) }
        let label = studioText("容器镜像")
        let title = if compact, let tag = image.tag { tag }
            else if compact, image.digest != nil { image.compactVersion }
            else { image.compactName }
        return resourceMetadataBadge(title, symbol: compact ? nil : "tag", suffix: more > 0 ? "+\(more.formatted())" : nil,
                                     tint: palette.configuration, monospaced: true)
            .background {
                if showsHoverHelp { PodHoverHelp(controller: podHoverHelp, kind: .containers, title: label, details: details) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label + " · " + details.map(\.accessibilityDescription).joined(separator: "\n"))
            .accessibilityIdentifier("desktopPodItemImage")
    }

    private func emptyPodValue(_ label: String) -> some View {
        Text("—").foregroundStyle(.tertiary).accessibilityLabel(label).help(label)
    }

    @ViewBuilder private func podItemRestarts(_ count: Int) -> some View {
        if count > 0 {
            let value = count.formatted()
            let label = studioText("重启 \(value)")
            Label(value, systemImage: "arrow.counterclockwise")
                .font(.caption.monospacedDigit()).foregroundStyle(palette.warning)
                .help(label).accessibilityLabel(label)
        } else { emptyPodValue(studioText("重启 \(count.formatted())")) }
    }

    private func inspectPod(_ row: DesktopResourceRow) {
        workspace.selection = row.id
        workspace.inspectSelection(tab: .overview)
    }

    func podReadiness(_ value: String) -> some View {
        Text(value).monospacedDigit().foregroundStyle(.secondary)
            .help(studioText("就绪容器 / 应用容器"))
            .accessibilityLabel(studioText("容器就绪 \(value)"))
    }

    func podRestartMark(_ count: Int) -> some View {
        let value = count.formatted()
        let label = studioText("重启 \(value)")
        return Label(value, systemImage: "arrow.counterclockwise")
            .font(.caption.monospacedDigit()).foregroundStyle(palette.warning).fixedSize()
            .help(label).accessibilityLabel(label)
    }
}
