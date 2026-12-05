## LEO Deck 0.2.7 公开测试版

- 重整桌面工作区。Pods 可按工作负载分组，Deployment 与 ReplicaSet 可查看版本和关联 Pods，CronJob 与 Job 可一起浏览和筛选。资源列表恢复各作用域的浏览位置，并区分权限不足、认证失效和暂时超时。
- 重整设置中的集群连接、环境和 AWS 认证。Context 与 Namespace 支持自定义颜色和图标。关闭 AWS 认证会停用应用中的身份查询和 SSO 快捷操作。
- AI 助手测试功能支持已登录的 Codex CLI 或 Claude Code，并提供模型 API 预设。Codex 需要保存在 `~/.codex/auth.json` 中的有效文件凭据。
- TLS Secret 预览支持 Ed25519 密钥，并明确提示不支持 DSA。更新了 macOS 安装镜像的布局。

下载 `LEO-Deck-0.2.7-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.7 Public Preview

- Browse Pods by workload, inspect Deployment revisions and related ReplicaSets and Pods, and filter CronJobs and Jobs in a shared view. Resource lists restore each scope’s browsing position and distinguish permission denials, expired credentials, and transient timeouts.
- Use the reorganized Cluster Connection, Environment, and AWS Authentication settings to configure connections and customize Context and Namespace colors and icons. Turning off AWS authentication also disables the app’s AWS identity and SSO shortcuts.
- The AI Assistant beta supports signed-in Codex CLI or Claude Code and offers model API presets. Codex requires a valid file-based sign-in in `~/.codex/auth.json`.
- TLS Secret previews support Ed25519 and report unsupported DSA keys. The macOS disk image has an updated installer layout.

Download `LEO-Deck-0.2.7-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.6](https://github.com/leoostudio/LEODeck/compare/v0.2.6...v0.2.7) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
