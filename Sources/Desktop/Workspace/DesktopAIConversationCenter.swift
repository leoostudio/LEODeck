import AppKit
import Combine
import SwiftUI

extension DesktopWorkspace {
    func showAIConversationCenter() {
        guard !closed, shows(.aiAssistant), NSApp.modalWindow == nil,
              let controller = DesktopWindowController.aiWorkbenches.first(where: { $0.workspace === self }),
              !controller.isShowingQuickStart, let owner = controller.window, owner.attachedSheet == nil else { return }
        controller.closeResourceFinder()
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        sheet.identifier = DesktopAIConversationCenter.sheetID
        sheet.title = studioText("AI 会话中心")
        let center = DesktopAIConversationCenter(origin: self) { [weak sheet] in
            if let sheet { sheet.sheetParent?.endSheet(sheet) }
        }
        let content = NSHostingController(rootView: center.studioLocalized())
        content.sizingOptions = []
        sheet.contentViewController = content
        sheet.setContentSize(NSSize(width: 540, height: 410))
        owner.beginSheet(sheet)
    }
}

extension DesktopWindowController {
    fileprivate static var aiWorkbenches: [DesktopWindowController] {
        NSApp.windows.compactMap { $0.windowController as? DesktopWindowController }
            .filter { !$0.workspace.closed && $0.workspace.shows(.aiAssistant) }
    }

    // Resolve the live session in its owning window. No drafts, evidence, or chat history
    // are transferred to the workspace that opened the center.
    static func revealAIConversation(in target: DesktopWorkspace, id: UUID,
                                     from origin: DesktopWorkspace, dismiss: () -> Void) -> Bool {
        guard NSApp.modalWindow == nil, !origin.closed, origin.shows(.aiAssistant),
              let controller = aiWorkbenches.first(where: { $0.workspace === target }),
              let window = controller.window, !controller.isShowingQuickStart,
              window.attachedSheet == nil ||
                (target === origin && window.attachedSheet?.identifier == DesktopAIConversationCenter.sheetID),
              let item = target.aiAssistant.sessions.first(where: { $0.id == id }),
              !item.expired, !item.archived, let scope = item.scope,
              target.matchesAIEnvironment(scope) else { return false }
        dismiss()
        controller.closeResourceFinder()
        target.resumeAIConversation(item)
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        return true
    }
}

private struct DesktopAIConversationCenter: View {
    static let sheetID = NSUserInterfaceItemIdentifier("desktopAIConversationCenter")
    @ObservedObject var origin: DesktopWorkspace
    let close: () -> Void
    @State private var windows = [DesktopWorkspace]()
    @State private var unavailable = false

    private func updateWindows() {
        windows = DesktopWindowController.aiWorkbenches.map(\.workspace).sorted {
            ($0 === origin ? 0 : $0.groupWindowNumber ?? .max) < ($1 === origin ? 0 : $1.groupWindowNumber ?? .max)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(studioText("所有工作台窗口"), systemImage: "macwindow.on.rectangle")
                    .font(.headline)
                DesktopLocalGuide(label: studioText("核对会话来源"), lines: [
                    studioText("先核对窗口、环境和最近活动时间。回到原窗口后，在证据页查看采集时间。"),
                    studioText("隐藏会话与本机存档分开管理。恢复后不会自动发送历史摘要。")
                ])
                Spacer()
                Button(studioText("完成"), action: close).keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(windows, id: \.groupWindowNumber) { workspace in
                        WindowSessions(workspace: workspace, assistant: workspace.aiAssistant,
                                       local: workspace === origin) { id in
                            unavailable = !DesktopWindowController.revealAIConversation(
                                in: workspace, id: id, from: origin, dismiss: close)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            if unavailable {
                Text(studioText("无法跳转。请关闭目标窗口中的对话框或返回工作台，并确认会话仍可用。"))
                    .foregroundStyle(.orange)
            } else {
                Text(studioText("选择会话可返回原窗口。此处不显示隐藏的会话和本机存档。"))
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .padding(16)
        .accessibilityIdentifier("desktopAIConversationCenter")
        .onAppear(perform: updateWindows)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            updateWindows()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { notification in
            if let controller = (notification.object as? NSWindow)?.windowController as? DesktopWindowController {
                windows.removeAll { $0 === controller.workspace }
            }
        }
        .onChange(of: origin.shows(.aiAssistant)) { if !origin.shows(.aiAssistant) { close() } }
    }

    private struct WindowSessions: View {
        @ObservedObject var workspace: DesktopWorkspace
        @ObservedObject var assistant: DesktopAIAssistant
        let local: Bool
        let jump: (UUID) -> Void

        var body: some View {
            if let number = workspace.groupWindowNumber, !workspace.closed, workspace.shows(.aiAssistant) {
                let items = AIConversationSession.visibleByActivity(assistant.sessions)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(local ? studioText("本窗口 #\(number)") : studioText("窗口 #\(number)"))
                            .fontWeight(.semibold).fixedSize()
                        if let context = workspace.contextName {
                            Text(verbatim: context + " / " + workspace.namespace.title)
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        }
                    }
                    if items.isEmpty {
                        Text(studioText("没有可继续的会话")).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(items) { item in
                        let status = item.activityStatus
                        Button { jump(item.id) } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.isInspection ? "waveform.path.ecg" : item.mode.symbol)
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: item.displayTitle).fontWeight(.medium)
                                    HStack(spacing: 6) {
                                        if let scope = item.scope, scope.title != item.displayTitle {
                                            Text(verbatim: scope.title)
                                        }
                                        Text(item.touched, format: .dateTime.month().day().hour().minute())
                                            .fixedSize()
                                    }.font(.caption).foregroundStyle(.secondary)
                                }
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                Label(status.label, systemImage: status.symbol)
                                    .font(.caption).foregroundStyle(status.color).fixedSize()
                                Image(systemName: "arrow.up.forward.square").foregroundStyle(Color.accentColor)
                            }
                            .padding(8)
                            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help([item.displayTitle, item.scope?.title].compactMap { $0 }.joined(separator: " · "))
                        .accessibilityIdentifier("desktopAIConversationJump.\(item.id.uuidString)")
                    }
                }
            }
        }
    }
}
