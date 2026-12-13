import AppKit
import SwiftUI

private struct StudioLocalizedView: ViewModifier {
    @ObservedObject var editor: StudioEditorSession
    @AppStorage(StudioLanguage.defaultsKey) private var language = StudioLanguage.system

    func body(content: Content) -> some View {
        content
            .environment(\.locale, language.locale)
            // Changing the host identity would destroy editor @State, including hidden menu-bar drafts.
            .id(editor.pinnedLanguage ?? language.resolved())
    }
}

extension View {
    func studioLocalized(protecting editor: StudioEditorSession = .init()) -> some View {
        modifier(StudioLocalizedView(editor: editor))
    }
}

extension StudioEditorSession {
    @MainActor static func confirmDiscard(count: Int, quitting: Bool) -> Bool {
        guard count > 0 else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = studioText("放弃未保存的修改？")
        alert.informativeText = quitting
            ? studioText("退出会丢失 \(count) 份尚未保存的草稿。")
            : studioText("关闭此窗口会丢失尚未保存的草稿。")
        alert.addButton(withTitle: studioText("取消"))
        alert.addButton(withTitle: quitting ? studioText("放弃修改并退出") : studioText("放弃修改并关闭"))
            .hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}
