## LEO Deck 0.2.9 公开测试版

- 跨命名空间读取收到权限拒绝时，立即清除受影响的聚合列表和 Finder 中对应命名空间的旧数据，保留其他命名空间的独立缓存。
- Pod 日志重连时去除服务器重放的记录，并保留与断线边界时间戳相同的新记录。
- 修复 CronJob 暂停和恢复时 `kubectl` 拒绝解析补丁的问题。提交后会读取集群中的调度状态进行核对。

下载 `LEO-Deck-0.2.9-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.9 Public Preview

- When a cross-namespace read is denied, LEO Deck invalidates the affected aggregate list and the denied namespace's Finder results. Independent caches for other namespaces are retained.
- Pod log reconnections discard replayed records and preserve new records with the same timestamp as the reconnect boundary.
- Fixed a patch parsing error that prevented `kubectl` from suspending or resuming CronJobs. The app reads back the cluster's schedule state after submitting the change.

Download `LEO-Deck-0.2.9-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.8](https://github.com/leoostudio/LEODeck/compare/v0.2.8...v0.2.9) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
