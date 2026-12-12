## LEO Deck 0.2.14 公开测试版

- 资源检查器和工具面板会提示如何开始操作、清除筛选或从读取错误中恢复。窄窗口中的自定义资源目录保留重试和 API 列表入口。
- 节点、命名空间、事件和 HPA 共用列表布局与状态筛选。节点标签、命名空间配额和 HPA 策略编辑会先显示服务端预检差异，供用户确认保存。
- 修复 Helm 在切换命名空间后显示旧发布列表的问题。配置了多个命名空间时，RBAC 对象视图会保留其他可读命名空间中的授权。
- 修复 PVC 列表加载后自动选择首项的问题。保存资源快照后会直接打开新快照，并改进本地 Job 日志归档的读取错误提示。

下载 `LEO-Deck-0.2.14-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.14 Public Preview

- Resource inspectors and tools now offer guidance for getting started, clearing filters, and recovering from read failures. Retry and API catalog controls stay accessible in narrow windows.
- Nodes, namespaces, events, and autoscalers share a list layout and status filters. Node label, namespace quota, and HPA policy editors show server dry-run differences before you confirm a save.
- Helm refreshes its release list when you switch namespaces. RBAC subject browsing keeps grants from readable namespaces when access to another configured namespace is denied.
- PVC inventories keep the initial selection empty. Saving a resource snapshot opens the new snapshot directly. Local Job log archives provide clearer read errors.

Download `LEO-Deck-0.2.14-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.13](https://github.com/leoostudio/LEODeck/compare/v0.2.13...v0.2.14) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
