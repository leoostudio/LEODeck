## LEO Deck 0.2.16 公开测试版

- **查看 Deployment 副本状态。** 副本全部达标或已缩至零时，默认显示摘要。点按**明细**可查看就绪、可用和已更新的副本数。滚动更新、暂停或出现故障时，明细自动显示。控制器尚未确认新配置时，界面会提示等待并隐藏旧计数。
- **浏览大型资源列表。** 按 CPU 和内存多列排序时，每个 Pod 的指标只读取一次。Pod 指标和归属关系独立刷新。资源列表因 Watch 事件重新排序后，仍可跟踪选中的 Pod。
- **筛选 CronJob 和 Job。** 搜索结果的计数只包含匹配项，排除仅用于分组的父 CronJob。切换排序方向时，独立 Job 也会重新排序。

下载 `LEO-Deck-0.2.16-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.16 Public Preview

- **Inspect Deployment replicas.** Healthy Deployments and those scaled to zero show a summary. Choose **Details** to see ready, available, and updated counts. The counts appear automatically during rollouts, pauses, and failures. While the controller catches up with a configuration change, a waiting message replaces stale counts.
- **Browse large resource lists.** Sorting by CPU and memory together reads each Pod’s metrics once. Pod metrics and ownership information refresh independently. The selected Pod stays in focus when Watch events reorder the list.
- **Filter CronJobs and Jobs.** Search counts exclude parent CronJobs shown only to group matching Jobs. Standalone Jobs follow changes to the sort order.

Download `LEO-Deck-0.2.16-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.15](https://github.com/leoostudio/LEODeck/compare/v0.2.15...v0.2.16) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
