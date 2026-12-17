## LEO Deck 0.2.19 公开测试版

- **合并查看多个副本的日志。** 在 Pods 或 Deployments 列表中双击工作负载或修订名称，即可按时间查看组日志。滚动更新时，选择 Deployment 可同时查看新旧副本。点击行首的 Pod 名称可打开该副本的日志。
- **跨窗口管理实时跟踪。** 点击日志栏的用量数字，查看哪些组正在占用共享的 10 路实时连接。可以跳回原标签，也可以停止跟踪并保留已读取的日志。
- **从健康看板排查异常。** 菜单栏并排显示 Pod 和节点状态，优先列出待处理告警。展开异常组，选择受影响的副本，按提示查看事件或重启前的容器日志。
- **回看异常经过。** 趋势图标出首次发现异常的时间，并显示采样覆盖时长和间断次数。打开告警时间线可查看触发、静音和恢复记录。

下载 `LEO-Deck-0.2.19-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.19 Public Preview

- **Read logs across replicas.** Double-click a workload or revision name in Pods or Deployments to merge logs by timestamp. During a rollout, select the Deployment to see old and new replicas together. Click the Pod name on a line to open its log tab.
- **Manage live streams across windows.** Click the usage count in the log pane to see which groups are using the 10 shared live streams. Jump back to a tab or stop following a group while keeping its existing output.
- **Investigate issues from Health.** The menu bar shows Pods and nodes side by side, with active alerts listed first. Expand a group, select an affected replica and follow the suggested checks to inspect Pod events or a restarted container’s previous logs.
- **Review an incident.** Trend charts mark when monitoring first detected each issue and show sample coverage and gaps. Open the alert timeline to see when the alert fired, when mute settings changed and when the issue cleared.

Download `LEO-Deck-0.2.19-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.18](https://github.com/leoostudio/LEODeck/compare/v0.2.18...v0.2.19) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
