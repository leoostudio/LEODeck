## LEO Deck 0.2.11 公开测试版

- **自定义资源与 API 目录。** 在桌面侧栏浏览 CRD 定义、版本、Schema 和实例，按状态筛选并查看详情。切换到**全部 API**查看集群发现的资源类型。实例编辑会检查权限，并提供服务端校验。
- **Job 和 CronJob 日志归档。** 在应用内从 CronJob 手动触发 Job 时，会自动归档 Pod 日志。可为 CronJob 启用后续运行的日志采集，应用保持运行并连接集群时会将日志保存到本机。即使 Job 已被集群回收，也可以打开已归档的日志，并按保留期限和容量管理本机副本。
- **Pod 维护。** 可以驱逐由支持的控制器管理的 Pod，并跟踪替代副本的就绪情况，也可以重启所属工作负载。操作前会显示低副本数和更新策略等影响恢复的条件。
- **跨 kubeconfig 的环境设置。** 可以调整多个 kubeconfig 文件的加载顺序。Context 偏好和 AWS Profile 按实际连接保存。可在目标 Context 导入 Namespace 默认值、别名和样式，并在应用前预览冲突。
- **ConfigMap 与 Secret 编辑。** 支持单独删除键，复制带资源身份及版本校验的修改或删除命令。Secret 修改模板使用占位值或本地文件路径，避免把现有 Secret 值写入剪贴板。

下载 `LEO-Deck-0.2.11-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.11 Public Preview

- **Custom Resources and API catalog.** Browse CRD definitions, versions, schemas, and instances from the desktop sidebar. Filter instances by status, or switch to **All APIs** to see the resource types discovered in the cluster. Instance editing checks permissions and offers server-side validation.
- **Job and CronJob log archives.** When you trigger a Job from a CronJob in the app, LEO Deck automatically archives its Pod logs. You can also enable capture for upcoming CronJob runs while the app is running and connected. Previously captured logs remain available after the cluster removes a Job. Manage local copies by age and storage limit.
- **Pod maintenance.** Evict a Pod managed by a supported controller and track replacement readiness, or restart its owning workload. The confirmation shows conditions that affect recovery, including low replica counts and workload update strategies.
- **Environment settings across kubeconfig files.** Reorder kubeconfig files and keep context preferences and AWS profiles scoped to the actual connection. Import namespace defaults, aliases, and styles into a target context, with a preview of conflicts before applying changes.
- **ConfigMap and Secret editing.** Delete individual keys and copy patch or delete commands with resource identity and version checks. Secret patch templates use placeholders or local file paths to keep existing Secret values off the clipboard.

Download `LEO-Deck-0.2.11-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.10](https://github.com/leoostudio/LEODeck/compare/v0.2.10...v0.2.11) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
