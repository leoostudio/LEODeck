import AppKit
import SwiftUI

struct DesktopLogPane: View {
    @ObservedObject var workspace: DesktopWorkspace
    @ObservedObject var assistant: DesktopAIAssistant
    let aiBrand: AIProviderBrand?
    @Binding var colorMode: PodLogColorMode
    let launchIssue: String?
    let launchError: String?
    let open: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let session = workspace.logs.first(where: { $0.id == workspace.activeLog }) {
                let canAttach = workspace.canStartLogDiagnosis(session)
                DesktopLogView(session: session, colorMode: $colorMode, findRequest: workspace.logFindRequest,
                               searchFocusChanged: { workspace.logSearchFocused = $0 },
                               attachLog: canAttach ? { log in workspace.attachLogToAssistant(session, log: log) } : nil,
                               aiBrand: aiBrand, strictPrivacy: assistant.strictPrivacy(for: session.connection),
                               issueToReveal: revealedIssue(for: session), dismissIssue: workspace.dismissSessionIssue) {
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
    }

    private var sessionBar: some View {
        HStack(spacing: 6) {
            if !workspace.logs.isEmpty {
                ViewThatFits(in: .horizontal) {
                    podTabs.fixedSize(horizontal: true, vertical: false)
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal) { podTabs }
                            .scrollIndicators(.hidden)
                            .onChange(of: workspace.activeLog, initial: true) { _, id in
                                if let id { proxy.scrollTo(id) }
                            }
                    }
                }
            }
            Button(action: open) {
                Label(studioText("打开日志会话"), systemImage: "plus").labelStyle(.iconOnly)
                    .frame(minWidth: 20, minHeight: 20)
            }
            .buttonStyle(.borderless)
            .disabled(launchIssue != nil)
            .help(launchIssue ?? studioText("打开日志会话"))
            .accessibilityIdentifier("desktopLogSessionAdd")
            Spacer(minLength: 0)
        }
        .font(.caption)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(studioText("日志会话"))
    }

    private var podTabs: some View {
        HStack(spacing: 4) {
            ForEach(workspace.logs) { session in
                DesktopLogSessionTab(session: session, selected: workspace.activeLog == session.id,
                                     select: { workspace.activeLog = session.id }, close: {
                    workspace.closeLog(session)
                    if workspace.logs.isEmpty { workspace.panes.sessionPaneExpanded = false }
                })
                .id(session.id)
            }
        }
    }

    private func launchNotice(_ message: String) -> some View {
        Text(message).font(.caption).foregroundStyle(WorkbenchPalette(scheme: scheme).warning)
            .textSelection(.enabled).padding(8)
    }

    private func revealedIssue(for session: DesktopLogSession) -> DesktopLogSession.Issue? {
        guard case .log(let id, let issue)? = workspace.sessionIssueDetail, id == session.id else { return nil }
        return issue
    }
}
