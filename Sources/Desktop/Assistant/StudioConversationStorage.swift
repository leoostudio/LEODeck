import SwiftUI

/// Saving transcripts is a separate opt-in from enabling AI or manually saving a report.
struct StudioConversationStorage: View {
    @AppStorage(AIConversationArchive.daysKey) private var days = 0
    @State private var proposed: Int?
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Section(studioText("会话与记忆")) {
            Picker(studioText("本机会话存档"), selection: Binding(get: { days }, set: { value in
                if value != days { proposed = value }
            })) {
                Text(studioText("仅内存")).tag(0)
                Text(studioText("加密保存 24 小时")).tag(1)
                Text(studioText("加密保存 7 天")).tag(7)
                Text(studioText("加密保存 30 天")).tag(30)
            }
            .accessibilityIdentifier("aiConversationRetention")
            Text(studioText("默认仅保存在内存中。启用后加密保存脱敏问题和回答摘要。重启后，从「管理会话」的「加密存档」恢复通用和集群对话。资源存档核验身份后可只读查看。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(studioText("关闭并清除本机会话存档…"), role: .destructive) { proposed = 0 }
                    .accessibilityIdentifier("aiEraseConversationArchive")
                if busy { ProgressView().controlSize(.small) }
            }
            if let message { Text(verbatim: message).font(.caption).textSelection(.enabled) }
        }
        .disabled(busy)
        .confirmationDialog(title, isPresented: Binding(get: { proposed != nil }, set: {
            if !$0 { proposed = nil }
        }), titleVisibility: .visible, presenting: proposed) { value in
            if value == 0 {
                Button(studioText("关闭并清除"), role: .destructive) { apply(0) }
            } else {
                Button(studioText("确认保留期限")) { apply(value) }
            }
            Button(studioText("取消"), role: .cancel) {}
        } message: { value in
            if value == 0 {
                Text(studioText("将删除所有集群的加密会话存档和本机密钥。当前窗口中的对话和单独保存的诊断报告不受影响。"))
            } else {
                Text(studioText("密钥保存在本机钥匙串。存档不含原始证据、日志附件、草稿或私密单轮。缩短期限会立即清理较早记录。"))
            }
        }
    }

    private var title: String {
        proposed == 0 ? studioText("关闭并删除所有会话存档？") : studioText("在这台 Mac 上加密保存会话？")
    }

    private func apply(_ value: Int) {
        busy = true
        message = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                if value == 0 {
                    try await AIConversationArchive.shared.erase()
                    message = studioText("已清除会话存档，仅在内存中保留对话。")
                } else {
                    try await AIConversationArchive.shared.setRetention(value)
                    message = studioText("已启用本机加密会话存档。")
                }
            } catch {
                message = (error as? AIConversationArchive.Failure)?.localizedDescription
                    ?? AIConversationArchive.Failure.storage.localizedDescription
            }
        }
    }
}
