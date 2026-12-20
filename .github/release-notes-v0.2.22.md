## LEO Deck 0.2.22 公开测试版

- **按会话切换 AI 服务。** 在输入框旁选择服务，保留草稿和旧回复。更改默认服务后，已有会话向新的联网服务发送诊断证据前需要再次确认。
- **连接本机 CLI。** 助手可发现 Codex CLI 和 Claude Code。首次连接需要确认，测试使用模拟数据，可能消耗额度。可选择是否记住该服务。
- **并排查看日志和对话。** 没有日志时，助手可占满控制台。打开日志后，宽窗口并排显示，窄窗口可切换标签。被遮住的终端不再接收键盘输入。
- **更快找到资源。** 侧栏支持用原名称和常用缩写搜索。即使没有列出命名空间的权限，也能从菜单栏选择当前环境已配置的命名空间。
- **避免混淆 AWS 身份。** 切换凭据配置后，菜单栏会取消旧查询并清除过期的身份信息。

下载 `LEO-Deck-0.2.22-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.22 Public Preview

- **Switch AI services per conversation.** Choose a service beside the editor while keeping the draft and earlier replies. If the default changes, an open conversation asks for confirmation before sharing diagnostic evidence with a new online service.
- **Connect a local CLI.** The assistant detects Codex CLI and Claude Code. The first connection test requires confirmation, uses sample data and may consume quota. Choose whether to remember the service.
- **Read logs alongside a conversation.** The assistant can fill the console when no logs are open. Open a log to see both in a wide window or switch tabs in a narrow one. Hidden terminals no longer accept keystrokes.
- **Find resources by familiar names.** Sidebar search accepts earlier names and common abbreviations. The menu bar lists configured namespaces for the current environment even without permission to list namespaces.
- **Check the current AWS identity.** Changing credential settings cancels the old lookup and clears stale identity details from the menu bar.

Download `LEO-Deck-0.2.22-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.21](https://github.com/leoostudio/LEODeck/compare/v0.2.21...v0.2.22) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
