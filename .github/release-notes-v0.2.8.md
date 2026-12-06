## LEO Deck 0.2.8 公开测试版

- 集群概览集中显示节点、工作负载、告警事件和资源用量。桌面工作区支持管理侧栏，并可跨当前 Context 中配置的命名空间浏览资源。
- 更新了 Pod、Deployment 和批处理资源的详情视图。CronJob 可查看最近的执行记录和预计调度时间，批处理页面支持按 Context 选择显示时区。
- 更新了日志、容器终端和端口转发的会话界面。Pod 日志支持查找、独立暂停滚动、切换当前或上次实例，以及导出日志。
- ConfigMap 和 Secret 可按键查看和编辑值。配置页面会根据值的格式提供对应的编辑方式。
- 修复了命名空间权限变化后仍显示旧资源、从菜单栏打开日志时丢失命名空间，以及 CronJob 已提交但待核实却显示失败的问题。

下载 `LEO-Deck-0.2.8-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.8 Public Preview

- The cluster overview brings together nodes, workloads, warning events, and resource usage. Customize the desktop sidebar and browse across namespaces configured for the current context.
- Updated the Pod, Deployment, and batch resource inspectors. Review recent CronJob runs and estimated schedules, and choose a display time zone for each context.
- Updated log, container terminal, and port forwarding sessions. Search and export Pod logs, pause scrolling while logs continue to arrive, and switch between current and previous container instances.
- Inspect and edit individual ConfigMap and Secret keys with editing controls suited to their value format.
- Fixed stale resource data after namespace access changes, lost namespace selection when opening logs from the menu bar, and misleading failure status when a CronJob change was submitted but could not be verified.

Download `LEO-Deck-0.2.8-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.7](https://github.com/leoostudio/LEODeck/compare/v0.2.7...v0.2.8) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
