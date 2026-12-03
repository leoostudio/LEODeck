## LEO Deck 0.2.4 公开测试版

- 工作台支持宽表格和三栏布局。宽表格为可配置列留出空间，三栏布局将资源列表和检查器并排显示。窗口较窄时，检查器可以单独打开。
- 从侧栏的**更多资源与功能**搜索导航项，并将常用资源或工具固定到侧栏。从工具栏或按 `⌘K` 可打开**查找资源**。
- 在检查器中直接打开关联的 ReplicaSet、Pod、Job 和 Service，并返回原资源。工作负载概览补充了发布策略、运行状态和调度等信息。
- ConfigMap 和 Secret 增加了**数据**和**元数据**视图。Secret 默认只列出键名，选择显示后才读取对应的值。
- 按功能重组 Swift 源码，更新开发者指南，并扩充 Secret 按键读取的冒烟测试。

下载 `LEO-Deck-0.2.4-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。Kubernetes 功能需要本机的 `kubectl` 和 kubeconfig。该测试包采用临时签名，未经 Apple 公证，macOS 可能阻止打开。

在**设置 → 通用 → 更新**开启**检查更新时包含测试版**，即可接收预发布提醒。

## LEO Deck 0.2.4 Public Preview

- Switch between a wide table with configurable columns and a three-column layout with the resource list next to the inspector. In narrow windows, open the inspector on its own.
- Search **More Resources and Tools** and pin frequently used resources or tools to the sidebar. Open **Find Resources** from the toolbar or with `⌘K`.
- Open related ReplicaSets, Pods, Jobs, and Services directly in the inspector and go back to the original resource. Workload overviews surface rollout strategy, runtime status, and scheduling details.
- ConfigMaps and Secrets have dedicated **Data** and **Metadata** tabs. Secrets list key names by default and fetch a value when you choose to reveal that key.
- Swift sources are grouped by feature, with an updated contributor guide and smoke test coverage for reading individual Secret keys.

Download `LEO-Deck-0.2.4-arm64.dmg` and drag **LEO Deck.app** to **Applications**. The preview requires Apple Silicon and macOS 26 or later. Kubernetes features require a local `kubectl` and kubeconfig. The app is ad hoc signed and has no Apple notarization, so macOS may block it from opening.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.3](https://github.com/leoostudio/LEODeck/compare/v0.2.3...v0.2.4) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
