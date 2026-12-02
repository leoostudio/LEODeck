## LEO Deck 0.2.3 公开测试版

- 从侧栏或按 `⌘K` 打开**查找资源**，按类型、名称和标签跨命名空间筛选资源，在检查器中打开匹配项，并恢复当前 Context 的最近搜索。
- **设置 → 环境**集中管理 Context 显示名称、只读模式、命名空间别名和新工作台的默认命名空间。
- **设置 → AWS / EKS 集成**可配置 AWS CLI、管理各 Context 的 Profile 并复制 SSO 登录命令。应用会识别使用 `aws eks get-token` 的 kubeconfig。升级后，已有的默认 Profile 和 AWS CLI 路径会迁移到此页面。
- 使用 `⌘⇧T` 打开工作台内置的本地 zsh 终端，会话会跟随当前 Context 和具体命名空间。容器终端改进了输入焦点、粘贴和光标显示。
- CronJob 检查器显示最近的调度和 Job 启动时间、下次预计调度时间，以及权限允许时的**立即执行**操作。

下载 `LEO-Deck-0.2.3-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。Kubernetes 功能需要本机的 `kubectl` 和 kubeconfig。该测试包采用临时签名，未经 Apple 公证，macOS 可能阻止打开。

在**设置 → 通用 → 更新**开启**检查更新时包含测试版**，即可接收预发布提醒。

## LEO Deck 0.2.3 Public Preview

- Open **Find Resources** from the sidebar or with `⌘K` to filter resources across namespaces by type, name, and labels. Open results in the inspector or restore a recent search for your context.
- Use **Settings → Environment** to manage context display names, read-only mode, namespace aliases, and the default namespace for new workspaces.
- **Settings → AWS / EKS Integration** configures the AWS CLI, manages per-context profiles, and copies SSO login commands. The app detects kubeconfigs that use `aws eks get-token`. Existing default profiles and AWS CLI paths move to this page on upgrade.
- Open a local zsh terminal with `⌘⇧T`. It follows the workspace context and selected namespace. The container terminal improves input focus, paste, and cursor rendering.
- The CronJob inspector shows the last schedule and Job start, estimates the next schedule, and offers **Run Now** where permitted.

Download `LEO-Deck-0.2.3-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. Kubernetes features require a local `kubectl` and kubeconfig. The app is ad hoc signed and has no Apple notarization, so macOS may block it from opening.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.2](https://github.com/leoostudio/LEODeck/compare/v0.2.2...v0.2.3) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
