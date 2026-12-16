## LEO Deck 0.2.18 公开测试版

- **在菜单栏查看集群健康。** 「健康」显示所选命名空间的 Pod 就绪情况和整个集群的节点状态。点按卡片查看趋势和异常。没有节点读取权限时，仍可查看有权限的 Pod。
- **跟踪持续异常。** 看板会立即显示异常，达到设定时长后再按控制器和原因合并告警。可以为一组告警定时静音，或静音至本次异常结束。
- **按需开启后台监控。** 默认只在查看「健康」或「告警」时采集。在**设置 → 监控与通知**中可开启后台监控，选择标准或节能模式，调整本地历史保留时间。系统通知默认关闭，启用后默认隐藏资源详情。
- **保留未保存的连接修改。** 离开「集群连接」或关闭设置窗口时，可以选择保存并重新检测、放弃修改或继续编辑。

下载 `LEO-Deck-0.2.18-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.18 Public Preview

- **Check cluster health from the menu bar.** Health shows Pod readiness in the selected namespace and node status across the cluster. Click a card to see trends and issues. You can still see authorized Pod data without permission to list nodes.
- **Track persistent issues.** Issues appear on the dashboard immediately. After the duration you set, Alerts groups them by controller and reason. Mute a group for a fixed time or until the issue ends.
- **Choose when to monitor.** By default, data collection runs while Health or Alerts is open. In **Settings → Monitoring & Notifications**, enable background monitoring, choose standard or energy saving mode, and set how long to keep local history. System notifications are off by default and hide resource details unless you opt in.
- **Review unsaved connection changes.** When leaving Cluster Connection or closing Settings, choose Save and Scan Again, Discard Changes, or Continue Editing.

Download `LEO-Deck-0.2.18-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.17](https://github.com/leoostudio/LEODeck/compare/v0.2.17...v0.2.18) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
