## LEO Deck 0.2.6 公开测试版

- Pod 检查器新增内置排查步骤，可查看事件、容器状态和上次日志。Pod 列表支持按工作负载分组，AI 助手可在 Beta 功能中单独开启。
- 在 Deployment 下展开 ReplicaSet 修订，在批处理页一起查看 CronJob 及其 Job。修复按名称筛选后按回车打开错误资源，以及只具备部分列表权限时失效导航卡住的问题。
- 在 ConfigMap 和 Secret 检查器中预览单个键的修改，并可从桌面工作台创建 TLS Secret。更换证书或私钥文件失败后，需重新选择文件才能预览。
- 在底部会话区集中查看日志、终端、端口转发和操作记录，直接定位会话中的异常。命令记录加入最近 15 分钟和半小时两个筛选范围，并按窗口宽度调整详情布局。
- 从日志打开 AI 助手时会提供与日志对应的默认问题，引用会定位到实际发送的日志行。

下载 `LEO-Deck-0.2.6-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。Kubernetes 功能需要本机的 `kubectl` 和 kubeconfig。测试包采用临时签名，未经 Apple 公证，macOS 可能阻止打开。

在**设置 → 通用 → 更新**开启**检查更新时包含测试版**，即可接收预发布提醒。

## LEO Deck 0.2.6 Public Preview

- Follow built-in troubleshooting steps in the Pod inspector to check events, container status, and previous logs. Group Pods by workload and enable the AI assistant separately under Beta Features.
- Expand ReplicaSet revisions under a Deployment and browse CronJobs and their Jobs together. Fixed Return opening the wrong result after filtering by name and unresolved navigation when list permissions are limited.
- Preview changes to individual ConfigMap and Secret keys and create TLS Secrets from the desktop workspace. If a replacement certificate or key cannot be read, select the file again before previewing.
- Find logs, terminals, port forwards, and operation records in the bottom session area, and jump directly to session issues. Command History adds 15- and 30-minute filters and adapts the detail layout to the window width.
- Analyzing logs pre-fills a log-specific question, and citations locate the log lines sent to the model.

Download `LEO-Deck-0.2.6-arm64.dmg` and drag **LEO Deck.app** to **Applications**. The preview requires Apple Silicon and macOS 26 or later. Kubernetes features require a local `kubectl` and kubeconfig. The app is ad hoc signed and has no Apple notarization, so macOS may block it from opening.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.5](https://github.com/leoostudio/LEODeck/compare/v0.2.5...v0.2.6) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
