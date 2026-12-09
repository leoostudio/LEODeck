## LEO Deck 0.2.10 公开测试版

- Ingress 检查器按主机展示路由、TLS 和后端状态，并支持在提交前预览路由和 TLS 修改。Service 列表显示端点就绪情况。
- 持久卷声明（PVC）工作台显示绑定、Pod 引用和可读取的 Kubelet 容量指标。从 Pod 的关联资源打开 PVC 时也会加载这些信息。
- Pod 列表更新了工作负载分组和状态筛选。日志支持切换时间戳显示，终端批量处理输出，资源 Watch 合并短时间内的事件以减少界面刷新。
- Finder 改进了键盘选择。Pulse 更新了布局和命令历史筛选，并在详情页显示集群认证错误。
- 更新检查支持通过设备授权连接 GitHub 账号。授权超时时会在设备码有效期内重试。

下载 `LEO-Deck-0.2.10-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.10 Public Preview

- The Ingress inspector groups routes by host, shows TLS and backend status, and previews route and TLS edits before submission. The Service list shows endpoint readiness.
- The PersistentVolumeClaim (PVC) workbench shows binding status, Pod references, and available Kubelet volume metrics. The same information loads when you open a PVC from a Pod's related resources.
- The Pod list updates workload grouping and status filters. Logs offer selectable timestamp display, terminals batch output, and resource watches combine bursts of events to reduce interface updates.
- Finder improves keyboard selection. Pulse updates its layout and command history filters, and surfaces cluster authentication errors in detail views.
- Update checks can use a GitHub account through device authorization. Authorization polling retries network timeouts while the device code is valid.

Download `LEO-Deck-0.2.10-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.9](https://github.com/leoostudio/LEODeck/compare/v0.2.9...v0.2.10) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
