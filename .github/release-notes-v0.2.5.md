## LEO Deck 0.2.5 公开测试版

- 在 Pod 检查器或容器日志中打开 AI 助手。可在发送前预览并选择证据，在诊断中打开引用。支持配置 API 或本地 CLI。
- 工作台新增命令记录，可查看执行结果、耗时和趋势，按 Context、时间和状态筛选。
- 优化跨命名空间查找、键盘选择和批量操作。修复快速修改查询时打开旧结果的问题。
- 在连接前审核需要信任确认的 kubeconfig。工作台、复制出的命令和终端同步使用扫描时确认的快照。应用运行期间，新开的 zsh 会话使用独立副本。
- 修复上一次容器日志重读、命令退出状态和菜单栏的连接状态提示。

下载 `LEO-Deck-0.2.5-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。Kubernetes 功能需要本机的 `kubectl` 和 kubeconfig。测试包采用临时签名，未经 Apple 公证，macOS 可能阻止打开。

在**设置 → 通用 → 更新**开启**检查更新时包含测试版**，即可接收预发布提醒。

## LEO Deck 0.2.5 Public Preview

- Open the AI assistant from the Pod inspector or container logs. Preview and select evidence before sending it, then open citations from the diagnosis. Configure an API or a local CLI.
- Review command results, duration, and trends in the new Command History page. Filter by context, time, or status.
- Improved cross-namespace search, keyboard selection, and batch operations. Finder now discards stale detail requests when the query changes.
- Review kubeconfig definitions that require trust before connecting. The workspace, copied commands, and terminal synchronization use the captured configuration. New zsh sessions use an independent copy while the app is running.
- Fixed stale output when rereading previous-container logs, command exit reporting, and connection status in the menu bar.

Download `LEO-Deck-0.2.5-arm64.dmg` and drag **LEO Deck.app** to **Applications**. The preview requires Apple Silicon and macOS 26 or later. Kubernetes features require a local `kubectl` and kubeconfig. The app is ad hoc signed and has no Apple notarization, so macOS may block it from opening.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.4](https://github.com/leoostudio/LEODeck/compare/v0.2.4...v0.2.5) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
