## LEO Deck 0.2.13 公开测试版

- 新增快速入门。首次启动时可检查 kubeconfig 信任和所选 Namespace 的 Pods 读取权限，验证后直接打开 Pods。也可从「帮助 → 快速入门」重新打开。
- 改版菜单栏工作台。支持搜索常用操作，并在当前 Context 和 Namespace 中打开资源、告警事件或维护目标选择器。
- 新增节点、命名空间、事件与 HPA 专用视图。可检查节点指标、配额、事件和伸缩历史，并通过服务端预检新建命名空间、编辑标签、配额和 HPA 策略。
- 更新自定义资源目录及详情，改进 ConfigMap 和 Secret 编辑。支持向空 Secret 添加首个键，处理含斜杠的 Base64 值，并可复制不含实际值的 Secret 补丁模板。
- 修复无硬上限的配额导致配额列表加载失败的问题。事件读取权限失效后，伸缩历史会隐藏对应的缓存记录。

下载 `LEO-Deck-0.2.13-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.13 Public Preview

- Quick Start checks kubeconfig trust and Pod list access in the selected namespace before opening Pods. Reopen it from **Help → Quick Start**.
- The redesigned menu bar supports search and opens resources, warning events, and maintenance target selection in the current context and namespace.
- Dedicated views for nodes, namespaces, events, and HPAs show node metrics, quotas, events, and scaling history. Namespace creation and structured edits to labels, quotas, and scaling policies use server-side dry runs.
- Updated the custom resource catalog and improved ConfigMap and Secret editing. You can add the first key to an empty Secret, save Base64 values containing slashes, and copy a Secret patch template with placeholders.
- Quotas without hard limits no longer break quota inventory. Cached scaling events are hidden when event access is revoked.

Download `LEO-Deck-0.2.13-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.12](https://github.com/leoostudio/LEODeck/compare/v0.2.12...v0.2.13) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
