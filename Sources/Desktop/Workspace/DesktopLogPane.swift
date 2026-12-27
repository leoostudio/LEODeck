import AppKit
import SwiftUI

struct DesktopLogPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var assistant: DesktopAIAssistant
    @Binding var colorMode: PodLogColorMode
    let launchIssue: String?
    let launchError: String?
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var presentingUsage = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let session = workspace.logs.first(where: { $0.id == workspace.activeLog }) {
                let canAttach = !session.isGroup && workspace.canStartLogDiagnosis(session)
                DesktopLogView(session: session, colorMode: $colorMode, findRequest: workspace.logFindRequest,
                               searchFocusChanged: { workspace.logSearchFocused = $0 },
                               attachLog: canAttach ? { log in workspace.attachLogToAssistant(session, log: log) } : nil,
                               logAction: canAttach ? { log, action in
                                   guard workspace.canStartLogDiagnosis(session), workspace.activeLog == session.id,
                                         workspace.logs.contains(where: { $0 === session }), log.sessionID == session.id,
                                         log.previous == session.previous, log.container == session.container else { return }
                                   if action == .diagnose { workspace.openAIResource(session.target); return }
                                   if action == .attach || action == .followUp {
                                       guard workspace.canAttachLogToAssistant(session) else { return }
                                   }
                                   workspace.attachLogToAssistant(session, log: log)
                                   guard assistant.log?.capturedAt == log.capturedAt, assistant.scope?.pod == session.target,
                                         action == .explain || action == .followUp else { return }
                                   let prompt = action == .explain ? studioText("请解释所选日志中的错误、依据和下一步检查。")
                                       : studioText("结合所选错误，上一轮判断需要如何调整？")
                                   if assistant.question.trimmed.isEmpty || assistant.question == studioText("这段容器日志说明了什么？下一步先检查什么？") {
                                       assistant.question = prompt
                                   } else if !assistant.question.contains(prompt) {
                                       assistant.question += "\n" + prompt
                                   }
                               } : nil,
                               aiFocus: workspace.aiFocus, canAppend: workspace.canAttachLogToAssistant(session),
                               strictPrivacy: assistant.strictPrivacy(for: session.connection),
                               issueToReveal: revealedIssue(for: session), dismissIssue: workspace.dismissSessionIssue,
                               manageGroupUsage: { presentingUsage = true },
                               openGroupPod: { workspace.openGroupLogPod($0, in: session) }) {
                    sessionBar
                }
                    .id(session.id)
            } else {
                sessionBar
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(WorkbenchPalette(scheme: scheme).surface)
                Divider()
                ContentUnavailableView(studioText("暂无容器日志"), systemImage: "text.alignleft")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let launchIssue { launchNotice(launchIssue) }
            }
            if let launchError { launchNotice(launchError) }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onChange(of: workspace.activeLog) { presentingUsage = false }
        .onDisappear { presentingUsage = false }
    }

    private var sessionBar: some View {
        HStack(spacing: 6) {
            if !workspace.logs.isEmpty {
                ViewThatFits(in: .horizontal) {
                    logTabs.fixedSize(horizontal: true, vertical: false)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) { logTabs }
                            .scrollIndicators(.hidden)
                            .onChange(of: workspace.activeLog, initial: true) { _, id in
                                if let id { proxy.scrollTo(id) }
                            }
                    }
                }
            }
            Button(action: open) {
                Label(studioText("打开日志会话"), systemImage: "plus").labelStyle(.iconOnly)
                    .frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(launchIssue != nil)
            .help(launchIssue ?? studioText("打开日志会话"))
            .accessibilityIdentifier("desktopLogSessionAdd")
            Spacer(minLength: 0)
            DesktopGroupLogUsageButton(windowNumber: workspace.groupWindowNumber,
                                       active: workspace.logs.first { $0.id == workspace.activeLog },
                                       hasGroupTabs: workspace.logs.contains(where: \.isGroup), presented: $presentingUsage)
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("日志会话"))
    }

    private var logTabs: some View {
        HStack(spacing: 4) {
            ForEach(workspace.logs) { session in
                DesktopLogSessionTab(session: session, selected: workspace.activeLog == session.id,
                                     select: {
                    workspace.activeLog = session.id
                    workspace.aiFocus.log = session.id
                }, close: {
                    workspace.closeLog(session)
                    if workspace.logs.isEmpty { workspace.panes.sessionPaneExpanded = false }
                })
                .id(session.id)
            }
        }
    }

    private func launchNotice(_ message: String) -> some View {
        Text(message).font(.subheadline).foregroundStyle(WorkbenchPalette(scheme: scheme).warning)
            .textSelection(.enabled).padding(8)
    }

    private func revealedIssue(for session: DesktopLogSession) -> DesktopLogSession.Issue? {
        guard case .log(let id, let issue)? = workspace.sessionIssueDetail, id == session.id else { return nil }
        return issue
    }
}

/// Keep the anchor outside the scrolling tabs, including when another window
/// owns all the live streams and this window has no log tabs.
private struct DesktopGroupLogUsageButton: View {
    let windowNumber: Int?
    let active: DesktopLogSession?
    let hasGroupTabs: Bool
    @ObservedObject private var usage = DesktopGroupLogUsage.shared
    @Binding var presented: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if hasGroupTabs || usage.used > 0 || presented {
            let limit = DesktopGroupLogCollector.liveLimit
            let palette = WorkbenchPalette(scheme: scheme)
            let title = studioText("组日志实时用量")
            let value = studioText("已用 \(usage.used.formatted()) / \(limit.formatted())")
            Button { presented.toggle() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "waveform")
                    Text("\(usage.used)/\(limit)").monospacedDigit()
                }
                .foregroundStyle(usage.used >= limit ? palette.warning : palette.reference)
                .frame(minWidth: 54, minHeight: 20)
                .contentShape(Rectangle())
            }
            .fixedSize()
            .buttonStyle(.borderless)
            .help(title + " · " + value)
            .accessibilityLabel(title)
            .accessibilityValue(value)
            .accessibilityHint(studioText("查看、跳转或停止占用实时额度的组日志会话"))
            .accessibilityIdentifier("desktopGroupLogUsage")
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.groupUsage(windowNumber), message: String(usage.used)) }
            #endif
            .popover(isPresented: $presented) {
                DesktopGroupLogUsagePanel(usage: usage, windowNumber: windowNumber, active: active)
            }
        }
    }
}

/// Show the impact of releasing streams without having to dismiss the list.
private struct DesktopPendingGroupUsage: View {
    @ObservedObject var session: DesktopLogSession
    let used: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let hint = session.liveCapacityHint(used: used) {
            let ready = hint.shortfall == 0
            let palette = WorkbenchPalette(scheme: scheme)
            let message = ready
                ? studioText("本次需 \(hint.needed) 路，额度已足够。关闭列表后可手动重试。")
                : studioText("本次需 \(hint.needed) 路，还需从其他会话释放 \(hint.shortfall) 路。")
            Label(message, systemImage: ready ? "checkmark.circle" : "exclamationmark.triangle")
                .foregroundStyle(ready ? palette.positive : palette.warning)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12).padding(.bottom, 8)
                .accessibilityIdentifier("desktopGroupPendingUsage")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.panelShortfall(session.id), message: message) }
                #endif
        }
    }
}

private struct DesktopGroupLogUsagePanel: View {
    @ObservedObject var usage: DesktopGroupLogUsage
    let windowNumber: Int?
    let active: DesktopLogSession?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var stopPause: UUID?
    @State private var unavailableRun: UUID?

    private var palette: WorkbenchPalette { WorkbenchPalette(scheme: scheme) }

    var body: some View {
        let limit = DesktopGroupLogCollector.liveLimit
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label(studioText("组日志实时用量"), systemImage: "waveform")
                    .font(.callout.weight(.semibold))
                if let windowNumber {
                    Text(studioText("本窗口 #\(windowNumber)")).foregroundStyle(palette.muted)
                }
                Spacer(minLength: 0)
                Text(studioText("已用 \(usage.used.formatted()) / \(limit.formatted())"))
                    .monospacedDigit().foregroundStyle(usage.used >= limit ? palette.warning : palette.reference)
            }
            .padding(.horizontal, 12).padding(.vertical, 10)
            if let active, active.isGroup {
                DesktopPendingGroupUsage(session: active, used: usage.used)
            }
            Divider()
            if usage.entries.isEmpty {
                Text(studioText("当前没有组日志占用实时额度"))
                    .frame(maxWidth: .infinity).padding(.vertical, 20)
            } else {
                ScrollView {
                    // One tick for the visible list. The usage ledger and log
                    // readers never need to publish updates just to advance time.
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let now = ContinuousClock.now
                        VStack(spacing: 0) {
                            ForEach(usage.entries) { entry in
                                row(entry, now: now)
                                Divider()
                            }
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: min(CGFloat(usage.entries.count), 4.25) * 72)
            }
            Text(unavailableRun != nil
                 ? studioText("无法跳转。请在目标窗口关闭对话框或返回工作台，并确认会话仍在跟踪。")
                 : studioText("所有窗口共享额度，每个容器占一路。停止跟踪会保留标签和已读取的日志。"))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(unavailableRun != nil ? palette.warning : palette.muted)
                .padding(.horizontal, 12).padding(.vertical, 10)
        }
        .frame(width: 410)
        .font(.caption)
        .background(palette.surface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("desktopGroupLogUsagePanel")
        // Removing a row or restoring an older group in the middle of the
        // list can move another stop button under the pointer.
        .onChange(of: usage.entries.map(\.id)) { old, new in
            if !new.starts(with: old) { stopPause = UUID() }
            if let unavailableRun, !new.contains(unavailableRun) { self.unavailableRun = nil }
        }
        .task(id: stopPause) {
            guard let pause = stopPause else { return }
            do { try await Task.sleep(for: .seconds(NSEvent.doubleClickInterval)) } catch { return }
            if stopPause == pause { stopPause = nil }
        }
    }

    private func row(_ entry: DesktopGroupLogUsage.Entry, now: ContinuousClock.Instant) -> some View {
        let window = entry.windowNumber.map { studioText("窗口 #\($0)") }
        let scope = entry.context + " / " + entry.namespace
        let owners = entry.owners.count > 1 ? entry.owners.joined(separator: ", ") : nil
        let source = [entry.kind, owners].compactMap { $0 }.joined(separator: " · ")
        let streams = studioText("\(entry.count.formatted()) 路")
        let detail = [entry.title, window, source, scope].compactMap { $0 }.joined(separator: "\n")
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Button {
                        if DesktopWindowController.revealGroupLog(entry) { dismiss() }
                        else { unavailableRun = entry.id }
                    } label: {
                        HStack(spacing: 4) {
                            Text(entry.title).font(.callout.weight(.semibold))
                            Image(systemName: "arrow.up.forward.square").fixedSize()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.reference)
                    .help(studioText("跳转到日志会话") + " · " + detail)
                    .accessibilityLabel([studioText("跳转到日志会话"), detail].joined(separator: " · "))
                    .accessibilityIdentifier("desktopGroupLogUsageJump.\(entry.sessionID.uuidString)")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.jumpGroupUsage(entry.sessionID)) }
                    #endif
                    if entry.sessionID == active?.id {
                        Text(studioText("当前标签")).fixedSize().foregroundStyle(palette.reference)
                    }
                }
                HStack(spacing: 6) {
                    if let window { Text(window).fixedSize() }
                    Text(source)
                }.foregroundStyle(palette.muted)
                Text(scope).foregroundStyle(palette.muted)
            }
            .lineLimit(1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(detail)
            .accessibilityElement(children: .contain)
            VStack(alignment: .trailing, spacing: 4) {
                Text(streams)
                let text = entry.elapsedText(at: now)
                let duration = studioText("已跟踪 \(text)")
                HStack(spacing: 3) {
                    Image(systemName: "timer")
                    Text(text)
                }
                .foregroundStyle(palette.muted)
                .help(duration)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(duration)
                .accessibilityIdentifier("desktopGroupLogElapsed.\(entry.sessionID.uuidString)")
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.groupElapsed(entry.sessionID), message: text) }
                #endif
            }
            .monospacedDigit().fixedSize()
            Button(studioText("停止跟踪")) {
                guard stopPause == nil else { return }
                stopPause = UUID()
                unavailableRun = nil
                usage.stop(entry)
            }
            .buttonStyle(.bordered).controlSize(.small).fixedSize()
            .disabled(stopPause != nil)
            .help(studioText("停止跟踪") + " · " + detail)
            .accessibilityLabel([studioText("停止跟踪"), detail, streams].joined(separator: " · "))
            .accessibilityIdentifier("desktopGroupLogUsageStop.\(entry.sessionID.uuidString)")
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.stopGroupUsage(entry.sessionID)) }
            #endif
        }
        .padding(.horizontal, 12)
        .frame(height: 71)
    }
}
