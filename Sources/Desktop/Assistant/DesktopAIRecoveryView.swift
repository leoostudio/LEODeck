import SwiftUI

extension DesktopAIAssistantPane {
    func freshness(_ snapshot: AIPodSnapshot) -> some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let seconds = max(0, Int(context.date.timeIntervalSince(snapshot.capturedAt)))
            let historical = assistant.historicalMode || assistant.expired
            let time = seconds < 60 ? "\(seconds)s" : snapshot.capturedAt.formatted(date: .omitted, time: .shortened)
            Label(historical ? studioText("历史") + " · " + time : time,
                  systemImage: assistant.needsReview ? "clock.badge.exclamationmark" : "clock")
                .font(.caption.monospacedDigit())
                .foregroundStyle(assistant.needsReview ? palette.warning : palette.muted)
                .lineLimit(1)
                .help(studioText("证据采集于 \(snapshot.capturedAt.formatted())"))
        }
    }

    func openFailure(_ target: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(studioText("未打开") + " " + target + " · " + studioText("8 个会话都在使用"),
                  systemImage: "exclamationmark.triangle").foregroundStyle(palette.warning)
            HStack {
                Button(studioText("管理会话")) { showingSessions = true }
                Button(studioText("返回原会话"), action: assistant.dismissOpenFailure)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        .background(palette.warning.opacity(0.08)).padding(.bottom, 4)
    }

    func logChoice(_ log: AILogEvidence) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(studioText("旧日志未附加") + " · " + log.container + " · " + log.capturedAt.formatted(),
                  systemImage: "paperclip").font(.caption)
            HStack {
                Button(studioText("重新附加"), action: assistant.restoreDetachedLog)
                Button(studioText("丢弃旧日志"), action: assistant.discardDetachedLog)
            }.disabled(assistant.phase != .idle || assistant.current.hasTask)
        }
    }

    func failureCard(_ attempt: AIConversationAttempt) -> some View {
        let retryable = assistant.retry?.id == attempt.id
        return VStack(alignment: .leading, spacing: 6) {
            questionBubble(attempt.preview.input.question)
            Label(attempt.stopped ? studioText("已停止等待") : attempt.statusLabel,
                  systemImage: attempt.stopped ? "stop.circle" : "exclamationmark.circle")
                .font(.callout.weight(.medium)).foregroundStyle(attempt.stopped ? palette.muted : palette.warning)
                .accessibilityIdentifier("aiAssistantIssue")
            DesktopLocalGuide(label: studioText("核对恢复方式"), lines: [
                attempt.preview.input.capturedAt.formatted(),
                retryable ? studioText("重试前比较原问题与当前对象、范围和采集时间。需要最新状态时先更新证据。")
                    : studioText("原证据已不可直接重试。更新后请核对对象、范围与问题，再决定是否发送。"),
                studioText("停止本机等待无法撤回已发出的请求。")
            ])
            if let reason = attempt.reason { Text(verbatim: reason).textSelection(.enabled) }
            Text(verbatim: attempt.configuration.selectionLabel + " · " + attempt.preview.input.capturedAt.formatted())
                .font(.caption).foregroundStyle(.secondary)
            if !assistant.question.isEmpty && assistant.current.restoredQuestion != attempt.turnID {
                Text(studioText("编辑将在新会话中打开，保留当前草稿。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            WorkloadFilterLayout {
                if retryable {
                    Button(studioText("预览并重试")) { reviewRetry(attempt.id) }
                } else {
                    Button(studioText("更新证据并预览")) { assistant.recoverFailure(attempt.id, refresh: true) }
                }
                Menu {
                    Button(studioText("检查服务"), action: openSettings)
                    Button(studioText("编辑问题")) { assistant.recoverFailure(attempt.id) }
                    if retryable {
                        Button(studioText("更新证据并预览")) { assistant.recoverFailure(attempt.id, refresh: true) }
                    }
                    if assistant.current.mode != .general,
                       !DesktopAIAssistant.requiresLiveEvidence(attempt.preview.input.question),
                       assistant.snapshot?.capturedAt == attempt.preview.input.capturedAt {
                        Button(studioText("分析原快照一次")) { assistant.recoverFailure(attempt.id, historical: true) }
                    }
                    Button(studioText("时间线")) { timelineFocus = attempt.id; assistant.page = .timeline }
                    Divider()
                    Button(studioText("放弃这条问题"), role: .destructive) { assistant.discardFailure(attempt.id) }
                } label: { Label(studioText("更多"), systemImage: "ellipsis.circle") }
                .fixedSize()
            }.disabled(assistant.phase != .idle || assistant.current.hasTask || assistant.expired || assistant.failedTarget != nil)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((attempt.stopped ? palette.muted : palette.warning).opacity(0.06), in: .rect(cornerRadius: 8))
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.aiFailure, message: attempt.id.uuidString) }
        #endif
    }
}
