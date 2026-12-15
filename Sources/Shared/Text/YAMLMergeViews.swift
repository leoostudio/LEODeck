import SwiftUI

/// The configuration editor supplies a formatter that masks Secret values
/// before any SwiftUI Text or accessibility label is created.
struct YAMLMergeChoicesView: View {
    let engine: YAMLMergeEngine
    @Binding var choices: YAMLMergeChoices
    var display: (String?) -> String? = { $0 }
    var resolved = false
    var locate: ((YAMLMergeChange) -> Void)?
    let apply: () -> Void

    var body: some View {
        let remaining = choices.remaining(engine)
        VStack(alignment: .leading, spacing: 9) {
            if engine.conflicts.isEmpty && engine.automatic.isEmpty && engine.remoteOnly.isEmpty {
                Text(studioText("与集群最新版本一致，无需保存。")).foregroundStyle(.secondary)
            }
            if !engine.conflicts.isEmpty && !resolved {
                Text(studioText("请逐项选择保留的值。应用选择后可继续手动编辑。"))
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Label(studioText("待处理 \(remaining) 项"), systemImage: "arrow.triangle.merge")
                    Spacer()
                    Button(studioText("应用选择"), action: apply)
                        .disabled(remaining != 0)
                        .accessibilityIdentifier("yamlApplyChoices")
                        #if DESKTOP_GUI_REGRESSION
                        .background { DesktopGUIRegression.probe(.yamlApply, message: String(remaining)) }
                        #endif
                }
            }
            ForEach(engine.conflicts) { change in
                VStack(alignment: .leading, spacing: 5) {
                    if let locate {
                        Button { locate(change) } label: {
                            Label { Text(verbatim: change.path).font(.callout.monospaced().bold()) } icon: {
                                Image(systemName: "scope")
                            }
                        }.buttonStyle(.borderless).help(studioText("跳转到字段"))
                    } else {
                        Text(verbatim: change.path).font(.callout.monospaced().bold()).textSelection(.enabled)
                    }
                    value(studioText("原值"), change.base)
                    value(studioText("本地草稿"), change.local, comparedTo: change.base)
                    value(studioText("最新版本"), change.remote, comparedTo: change.base)
                    let side = choices.decisions[change.id]
                    if resolved {
                        Label(side == .local ? studioText("采用本地") : studioText("采用集群"), systemImage: "checkmark")
                            .foregroundStyle(.secondary)
                    } else {
                        HStack {
                            choice(change, .local, studioText("采用本地"))
                                #if DESKTOP_GUI_REGRESSION
                                .background { DesktopGUIRegression.probe(.yamlLocal) }
                                #endif
                            choice(change, .remote, studioText("采用集群"))
                        }
                    }
                }
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: .rect(cornerRadius: 8))
            }
            summary(studioText("自动合并本地改动 \(engine.automatic.count) 项"), engine.automatic, local: true)
            summary(studioText("保留集群改动 \(engine.remoteOnly.count) 项"), engine.remoteOnly, local: false)
        }
        .controlSize(.small).font(.caption)
    }

    private func choice(_ change: YAMLMergeChange, _ side: YAMLMergeChoices.Side, _ title: String) -> some View {
        let selected = choices.decisions[change.id] == side
        return Button { choices.decisions[change.id] = side } label: {
            Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle")
        }
        .foregroundStyle(selected ? Color.accentColor : Color.primary)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func value(_ title: String, _ raw: String?, comparedTo base: String? = nil) -> some View {
        let text = display(raw) ?? studioText("（不存在）")
        return VStack(alignment: .leading, spacing: 3) {
            Text(title).foregroundStyle(.secondary)
            if text.contains(where: \.isNewline) || text.utf8.count > 1024 {
                YAMLComparedText(text: text, baseline: display(base)).frame(height: 125)
            } else {
                Text(verbatim: text).font(.caption.monospaced()).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func summary(_ title: String, _ changes: [YAMLMergeChange], local: Bool) -> some View {
        if !changes.isEmpty {
            DisclosureGroup(title) {
                ForEach(changes) { change in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: change.path).fontWeight(.medium).textSelection(.enabled)
                        value(studioText("原值"), change.base)
                        value(studioText("新值"), local ? change.local : change.remote)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Divider()
                }
            }
        }
    }
}

struct YAMLRecoveryPane: View {
    let recovery: DesktopYAMLDraftRecovery
    @Binding var choices: YAMLMergeChoices
    let resolved: Bool
    let locked: Bool
    let locate: (YAMLMergeChange) -> Void
    let apply: () -> Void
    @State private var comparison = Comparison.changes
    private enum Comparison { case changes, local, original, latest, firstDraft, firstOriginal }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(studioText("核对版本"), selection: $comparison) {
                Text(studioText("字段差异")).tag(Comparison.changes)
                Text(studioText("本地草稿")).tag(Comparison.local)
                Text(studioText("原始 YAML")).tag(Comparison.original)
                Text(studioText("最新版本")).tag(Comparison.latest)
                Text(studioText("首次草稿")).tag(Comparison.firstDraft)
                Text(studioText("首次原稿")).tag(Comparison.firstOriginal)
            }
            .controlSize(.small)
            if comparison == .changes {
                ScrollView {
                    YAMLMergeChoicesView(engine: recovery.engine, choices: $choices, resolved: resolved, locate: locate, apply: apply)
                        .disabled(locked).padding(8)
                }
                .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 6))
            } else {
                YAMLCodeView(text: source)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 205, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityIdentifier("resourceMutationComparison")
    }

    private var source: String {
        switch comparison {
        case .changes, .local: recovery.local
        case .original: recovery.original
        case .latest: recovery.latest
        case .firstDraft: recovery.firstDraft
        case .firstOriginal: recovery.firstOriginal
        }
    }
}

struct YAMLReviewView: View {
    let review: ResourceYAMLReview
    let changes: [YAMLMergeChange]
    let touchesRemote: Bool
    @Binding var overwriteApproved: Bool
    @State private var mode = Mode.fields
    @Environment(\.colorScheme) private var scheme
    private enum Mode { case fields, yaml, patch }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker(studioText("预览改动"), selection: $mode) {
                    Text(studioText("字段差异")).tag(Mode.fields)
                    Text("YAML").tag(Mode.yaml)
                    Text("JSON Patch").tag(Mode.patch)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                if review.serverPreflightPassed {
                    Label(studioText("服务端校验通过"), systemImage: "checkmark.circle")
                        .font(.caption).foregroundStyle(WorkbenchPalette(scheme: scheme).positive)
                }
            }
            if let position = review.implicitScalar {
                Label(studioText("草稿第 \(position.line) 行有未加引号的值被解析为数字或布尔值。需要文本时请加引号。"),
                      systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
            }
            if touchesRemote {
                Toggle(studioText("我已核对并确认覆盖集群改动"), isOn: $overwriteApproved)
                    .toggleStyle(.checkbox).font(.callout).foregroundStyle(.orange)
                    .accessibilityIdentifier("yamlApproveOverwrite")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.yamlApprove, message: String(overwriteApproved)) }
                    #endif
            }
            switch mode {
            case .fields:
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(changes) { change in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: change.path).font(.callout.monospaced().bold())
                                if let before = change.base { line(before, added: false) }
                                if let after = change.local { line(after, added: true) }
                            }
                            Divider()
                        }
                    }
                    .textSelection(.enabled).padding(8)
                }
                .accessibilityIdentifier("yamlReviewFields")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.yamlChanges, message: changes.map(\.id).joined(separator: ",")) }
                #endif
            case .yaml:
                HSplitView {
                    VStack(alignment: .leading) {
                        Text(studioText("原始 YAML")).font(.caption.bold())
                        YAMLComparedText(text: review.before, baseline: review.after)
                    }.frame(minWidth: 220).padding(.trailing, 5)
                    VStack(alignment: .leading) {
                        Text(studioText("修改后 YAML")).font(.caption.bold())
                        YAMLComparedText(text: review.after, baseline: review.before)
                    }.frame(minWidth: 220).padding(.leading, 5)
                }
            case .patch:
                YAMLCodeView(text: prettyPatch)
            }
        }
        .frame(minHeight: 205)
    }

    private var prettyPatch: String {
        guard let object = try? JSONSerialization.jsonObject(with: review.patch),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        else { return String(decoding: review.patch, as: UTF8.self) }
        return String(decoding: data, as: UTF8.self)
    }

    private func line(_ value: String, added: Bool) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let color = added ? palette.positive : palette.critical
        return Text(verbatim: (added ? "+ " : "− ") + value)
            .font(.callout.monospaced()).foregroundStyle(color)
            .padding(6).frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.09), in: .rect(cornerRadius: 5))
    }
}

/// Read-only comparison panes reuse the editor's line markers without
/// creating another editable session or showing its commands.
private struct YAMLComparedText: View {
    let text: String
    let baseline: String?
    @State private var lines = IndexSet()

    var body: some View {
        YAMLCodeView(text: .constant(text), changes: lines)
            .task(id: [text, baseline]) {
                lines = []
                guard let baseline else { return }
                let worker = Task.detached(priority: .utility) { YAMLLineChanges.compare(baseline, text) }
                let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
                if !Task.isCancelled { lines = result }
            }
    }
}

/// Keep the sheet identity and editor session intact while changing size.
/// The native sheet stays attached to the top centre of the workbench.
struct YAMLSheetLayout: ViewModifier {
    var minimum = CGSize(width: 610, height: 455)
    var preferred = CGSize(width: 960, height: 680)

    func body(content: Content) -> some View {
        content
            .frame(minWidth: minimum.width, idealWidth: preferred.width, maxWidth: .infinity,
                   minHeight: minimum.height, idealHeight: preferred.height, maxHeight: .infinity)
            .overlay(alignment: .bottomTrailing) {
                YAMLSheetGrip(minimum: minimum, preferred: preferred)
                    .frame(width: 19, height: 19).padding(3)
                    .help(studioText("拖动调整编辑窗口大小"))
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.yamlGrip) }
                    #endif
            }
    }
}

private struct YAMLSheetGrip: NSViewRepresentable {
    let minimum: CGSize
    let preferred: CGSize

    func makeNSView(context: Context) -> Grip {
        let view = Grip()
        view.minimum = minimum
        view.preferred = preferred
        return view
    }

    func updateNSView(_ nsView: Grip, context: Context) {}

    final class Grip: NSView {
        var minimum = CGSize.zero
        var preferred = CGSize.zero
        private var drag: (anchor: NSPoint, frame: NSRect)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self, let sheet = window, let parent = sheet.sheetParent else { return }
                sheet.styleMask.insert(.resizable)
                sheet.contentMinSize = minimum
                let size = CGSize(width: max(minimum.width, min(preferred.width, parent.frame.width - 32)),
                                  height: max(minimum.height, min(preferred.height, parent.contentLayoutRect.height - 16)))
                resize(sheet, from: sheet.frame, to: size)
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.secondaryLabelColor.setStroke()
            for length in [5.0, 9.0, 13.0] {
                let path = NSBezierPath()
                path.move(to: NSPoint(x: bounds.maxX - length - 3, y: 3))
                path.line(to: NSPoint(x: bounds.maxX - 3, y: length + 3))
                path.lineWidth = 1.3
                path.stroke()
            }
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
        }

        // Keep the start of a resize gesture even when the click also activates the sheet.
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            drag = (window.convertPoint(toScreen: event.locationInWindow), window.frame)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window, let drag else { return }
            let point = window.convertPoint(toScreen: event.locationInWindow)
            let size = CGSize(width: drag.frame.width + 2 * (point.x - drag.anchor.x),
                              height: drag.frame.height - (point.y - drag.anchor.y))
            resize(window, from: drag.frame, to: size)
        }

        override func mouseUp(with event: NSEvent) { drag = nil }

        private func resize(_ window: NSWindow, from frame: NSRect, to size: CGSize) {
            let visible = window.screen?.visibleFrame ?? window.sheetParent?.screen?.visibleFrame ?? frame
            let width = max(minimum.width, min(size.width, visible.width))
            let height = max(minimum.height, min(size.height, frame.maxY - visible.minY))
            // Keep the resize grip reachable even when the parent is close to
            // the side of a display or straddles two screens.
            let x = max(visible.minX, min(frame.midX - width / 2, visible.maxX - width))
            let rect = NSRect(x: x, y: frame.maxY - height, width: width, height: height)
            window.setFrame(rect.integral, display: true)
        }
    }
}
