## LEO Deck 0.2.2 公开测试版

- 工作台底部新增状态栏，可查看连接与刷新状态、资源数量和上次更新时间，也可在此重试读取或打开日志与会话。Context 管理入口移至工具栏的 Context 菜单。
- 「设置 → 工具」中的 kubeconfig 支持一次选择多个文件、粘贴路径和拖动排序。文件按列表顺序加载。
- 「设置 → 通用 → Beta 功能」可分别开启集群、RBAC、更多资源和工具入口。四项默认隐藏。
- 设置将菜单栏、快操作、工具和终端分为独立页面。中英文 README 补充了安装、连接集群和应用更新说明。

下载 `LEO-Deck-0.2.2-arm64.dmg`，打开后将 LEO Deck 拖到「应用程序」。安装包适用于搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。连接集群需要本机的 `kubectl` 和 kubeconfig。此测试包使用临时签名，未经 Apple 公证，macOS 可能阻止打开。

在「设置 → 通用 → 更新」开启「检查更新时包含测试版」，即可接收预发布提醒。

## LEO Deck 0.2.2 Public Preview

- The workspace status bar shows connection and refresh status, resource counts, and the last update time. It also lets you retry a read or open Logs & Sessions. Manage Context is now in the toolbar’s Context menu.
- Under **Settings → Tools**, select multiple kubeconfig files, paste paths, and drag entries to change their load order.
- Enable Cluster, RBAC, More Resources, and Tools independently under **Settings → General → Beta Features**. All four are hidden by default.
- Settings now has dedicated pages for Menu Bar, Quick Actions, Tools, and Terminal. The English and Simplified Chinese READMEs cover installation, cluster setup, and app updates.

Download `LEO-Deck-0.2.2-arm64.dmg`, open it, and drag LEO Deck into Applications. The preview requires Apple Silicon and macOS 26 or later. Connecting to a cluster requires a local `kubectl` and kubeconfig. The app is ad hoc signed and has no Apple notarization, so macOS may block it from opening.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.1](https://github.com/leoostudio/LEODeck/compare/v0.2.1...v0.2.2) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
