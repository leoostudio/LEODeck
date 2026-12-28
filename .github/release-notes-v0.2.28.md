## LEO Deck 0.2.28 公开测试版

- **Namespace 分组。** 在「设置 → 环境 → Namespace → 分组」选择常用的命名空间，保存后即可在工具栏切换。打开单个成员后，点「返回全组」恢复整组视图。不同窗口可以独立选择范围。导入新的默认命名空间时，原默认命名空间会保留在已加入的组中。
- **节点巡检。** 在「概览」点击机架中的节点或节点卡片，对照节点状态变化、当前命名空间的关联 Pod 和近 30 分钟的警告事件。最近一小时的时间条会标出采样空档。
- **可选的主机指标。** 在「集群资源 → 接入主机指标」连接 Kubernetes 或集群内的 Prometheus，查看主机启动时间和磁盘读写速率。连接仅对本次概览生效。Kubernetes 方式只适合已有 `nodes/proxy` 权限的用户，请勿为监控单独授予该权限。
- **概览中的 AI 会话。** 启用 AI 助手后，点击底部输入框旁的时钟即可继续会话，待确认项排在前面。输入问题后按回车会打开草稿，确认前不会发送。

下载 `LEO-Deck-0.2.28-arm64.dmg`，核对下方的 SHA-256 后，将 **LEO Deck.app** 拖到「应用程序」。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

## LEO Deck 0.2.28 Public Preview

- **Namespace groups.** Choose namespaces under **Settings → Environment → Namespace → Groups**, then switch groups in the toolbar. Open one member and choose **Back to Group** to see the entire group again. Each window keeps its own selection. Importing a new default namespace preserves the previous default’s group membership.
- **Node inspection.** Select a node in the rack or on a card in **Overview**. Compare node condition changes, related Pods in the selected namespace and warnings from the last 30 minutes. Gaps in the hour of history show when no samples were collected.
- **Optional host metrics.** Under **Cluster resources → Connect host metrics**, choose Kubernetes or an in-cluster Prometheus service to see host boot time and disk throughput for this Overview session. Use Kubernetes only with existing `nodes/proxy` access. Avoid granting it solely for monitoring.
- **AI conversations in Overview.** With AI Assistant enabled, click the clock beside the question field to resume a conversation. Pending approvals appear first. Press Return to review a draft before sending.

Download `LEO-Deck-0.2.28-arm64.dmg`, verify the SHA-256 below and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

[Changes since v0.2.27](https://github.com/leoostudio/LEODeck/compare/v0.2.27...v0.2.28) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
