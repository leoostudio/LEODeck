import AppKit
import SwiftUI

struct LiveLogView: View {
    let openDesktopLog: ((MenuDesktopLogSelection) -> Void)?
    let uid: String?
    @ObservedObject var model: WorkbenchModel
    let scope: KubernetesLookupScope
    let target: KubernetesResource
    let containers: [String]
    let range: PodLogRange?

    @Environment(\.colorScheme) private var scheme
    @FocusState private var searchFocused: Bool
    @State private var container: String
    @State private var previous: Bool
    @State private var run = UUID()
    @State private var requested = true
    @State private var snapshot = CommandLogProcess.Snapshot()
    @State private var error: String?
    @State private var followTail = true
    @State private var jump = 0
    @State private var wrap = false
    @State private var showErrors = false
    @State private var filter = ""
    @State private var nextMatch = 0

    init(model: WorkbenchModel, scope: KubernetesLookupScope, target: KubernetesResource,
         containers: [String], initialContainer: String = "", previous: Bool = false, range: PodLogRange? = nil,
         uid: String? = nil, openDesktopLog: ((MenuDesktopLogSelection) -> Void)? = nil) {
        self.openDesktopLog = openDesktopLog
        self.uid = uid
        self.model = model
        self.scope = scope
        self.target = target
        self.containers = containers
        self.range = range
        _container = State(initialValue: initialContainer)
        _previous = State(initialValue: previous)
    }

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }
    private var session: UUID? {
        requested && model.panelVisible && model.kubernetesLookupScope == scope ? run : nil
    }
    private var running: Bool { session != nil && snapshot.status == nil && error == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                Picker(studioText("容器"), selection: $container) {
                    Text(studioText("默认容器")).tag("")
                    ForEach(containers, id: \.self) { Text($0).tag($0) }
                    if !container.isEmpty && !containers.contains(container) { Text(container).tag(container) }
                }
                .labelsHidden()
                .accessibilityLabel(studioText("容器"))
                Picker(studioText("容器实例"), selection: $previous) {
                    Text(studioText("当前")).tag(false)
                    Text(studioText("上次")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
                if let openDesktopLog, let uid, !uid.isEmpty, scope == model.kubernetesLookupScope {
                    DesktopLocalGuide(label: studioText("在桌面查看日志"), lines: [
                        scope.context.name + " · " + scope.namespace + "/" + target.name,
                        (container.isEmpty ? studioText("默认容器") : container) + " · " +
                            (previous ? studioText("上次") : studioText("当前"))
                    ], actionTitle: studioText("在桌面查看日志"), action: {
                        guard model.kubernetesLookupScope == scope else { return }
                        openDesktopLog(.init(scope: scope, target: target, container: container, previous: previous,
                                             range: range, uid: uid))
                    }, compact: true)
                }
                Button(running ? studioText("停止") : previous ? studioText("重新读取") : studioText("继续跟踪")) {
                    if running { requested = false } else { begin() }
                }
                .buttonStyle(.bordered)
            }
            HStack(spacing: 7) {
                Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f").accessibilityLabel(studioText("查找日志"))
                TextField(studioText("查找日志"), text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .focused($searchFocused)
                    .onSubmit { nextMatch += 1 }
                    .help(studioText("按回车跳到下一处"))
                Button {
                    followTail.toggle()
                    if followTail { jump += 1 }
                } label: {
                    Image(systemName: followTail ? "pause.fill" : "play.fill")
                }
                .help(followTail ? studioText("暂停自动滚动") : studioText("恢复自动滚动"))
                .accessibilityLabel(followTail ? studioText("暂停自动滚动") : studioText("恢复自动滚动"))
                Button {
                    jump += 1
                } label: {
                    Image(systemName: "arrow.down.to.line")
                }
                .help(studioText("跳到最新日志"))
                .accessibilityLabel(studioText("跳到最新日志"))
                Toggle(isOn: $wrap) { Image(systemName: "text.word.spacing") }
                    .toggleStyle(.button)
                    .help(studioText("自动换行"))
                    .accessibilityLabel(studioText("自动换行"))
                Menu {
                    Picker(studioText("Pod 日志级别颜色"), selection: Binding(
                        get: { model.podLogColor }, set: model.setPodLogColor
                    )) {
                        ForEach(PodLogColorMode.allCases) { Text($0.title).tag($0) }
                    }
                } label: {
                    Image(systemName: "paintpalette")
                }
                .menuIndicator(.hidden)
                .accessibilityLabel(studioText("Pod 日志级别颜色"))
                Button { model.copy(showErrors ? snapshot.stderr : snapshot.stdout) } label: {
                    Image(systemName: "doc.on.doc")
                }
                .disabled((showErrors ? snapshot.stderr : snapshot.stdout).isEmpty)
                .help(studioText("复制当前输出"))
                .accessibilityLabel(studioText("复制当前输出"))
            }
            .buttonStyle(.bordered)
            HStack(spacing: 5) {
                if running && (previous || snapshot.stdout.isEmpty) { ProgressView().controlSize(.mini) }
                StudioStatusLabel(connectionState.presentation)
                Spacer()
                if !snapshot.stderr.isEmpty {
                    Button(showErrors ? studioText("查看日志") : studioText("诊断信息")) {
                        showErrors.toggle()
                    }
                    .buttonStyle(.link)
                }
            }
            .font(.system(size: 11))
            if snapshot.truncated {
                Label(studioText("较早的输出已从缓冲区移除"), systemImage: "info.circle")
                    .font(.system(size: 10)).foregroundStyle(palette.muted)
            }

            let log = showErrors ? snapshot.stderr : snapshot.stdout
            let content = log.isEmpty ? emptyMessage : log
            ConsoleTextView(text: content, search: filter, wraps: wrap,
                            followsTail: followTail, jump: jump, nextMatch: nextMatch,
                            colorMode: log.isEmpty || showErrors ? .plain : model.podLogColor, scrolledAway: {
                followTail = false
            })
            .background(palette.well, in: RoundedRectangle(cornerRadius: 8))
            .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .controlSize(.small)
        .task(id: session) {
            guard let session else { return }
            await consume(session)
        }
        .onChange(of: container) { begin() }
        .onChange(of: previous) { begin() }
        .onChange(of: filter) { if !filter.isEmpty { followTail = false } }
        .onChange(of: model.panelVisible) { _, visible in
            if !visible && runningOrPending { requested = false }
        }
    }

    private var runningOrPending: Bool { requested && snapshot.status == nil && error == nil }

    private var connectionState: PodLogConnectionState {
        if model.kubernetesLookupScope != scope { return .scopeChanged }
        if error != nil { return .readFailed }
        if let status = snapshot.status {
            return .completion(exitStatus: status, previous: previous, hasOutput: !snapshot.stdout.isEmpty, diagnostics: snapshot.stderr)
        }
        if !requested { return .stopped }
        if previous { return .readingPrevious }
        return snapshot.stdout.isEmpty ? .connecting : .following
    }

    private var emptyMessage: String {
        if let error { return error }
        if !snapshot.stderr.isEmpty { return snapshot.stderr }
        if running { return studioText("等待日志输出…") }
        return studioText("暂无日志输出")
    }

    private func begin() {
        snapshot = .init()
        error = nil
        showErrors = false
        followTail = true
        requested = true
        run = UUID()
    }

    private func consume(_ request: UUID) async {
        guard !Task.isCancelled, session == request, model.kubernetesLookupScope == scope,
              let command = model.logCommand(for: target, container: container, previous: previous, range: range) else { return }
        do {
            let stream = try CommandLogProcess(command, recordsHistory: previous)
            defer { stream.stop() }
            var revision = -1
            while !Task.isCancelled && session == request && model.kubernetesLookupScope == scope {
                if let (next, updated) = stream.snapshot(after: revision) {
                    snapshot = updated
                    revision = next
                    if updated.status != nil { return }
                }
                try await Task.sleep(for: .milliseconds(120))
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled && session == request { self.error = error.localizedDescription }
        }
    }
}
