## LEO Deck 0.2.24 公开测试版

- **选择诊断材料。** 打开资源诊断时先查看状态。提交问题后，可以逐项允许读取告警、关联状态或与指定退出记录匹配的上次日志。选择「仅用已有信息」可跳过补充读取。采集后，在对话内核对接收方和脱敏请求，再确认发送。
- **直接查看当前状态。** 简单的状态查询可在本机完成，无需配置模型。概念问题可以不附带集群证据。实时诊断遇到过期快照时会按授权范围重新核对，证据有变化时请再次确认。
- **在分析中补充或改方向。** 采集时按 ⌘Enter 补充本轮，或选「下一问」排队。请求发出后，补充内容会留待下次确认。可以撤回排队消息，也可选择「停止并重查」。停止本地等待后，服务仍可能计费。
- **回看执行轨迹。** 打开「时间线 → 执行轨迹」，查看证据检查、kubectl 只读操作、模型响应和校验各自的耗时。可以筛选异常、查看重试或回放。回放只使用本机会话记录，不会再次请求集群或模型。

下载 `LEO-Deck-0.2.24-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.24 Public Preview

- **Choose diagnostic evidence.** Start with resource status. Approve warnings, related status or the previous log for a specific container exit, or choose **Use existing data only**. After collection, review the destination and redacted request in the conversation before sending.
- **Check status locally.** Simple status checks work without a configured model. Definition questions can omit cluster evidence. Live diagnosis refreshes stale snapshots within the approved scope and asks you to review changes.
- **Add details or change direction.** Press ⌘Enter during collection to add to the current question, or select **Queue next**. Once a request has gone out, new details wait for review. Withdraw queued messages or choose **Stop and reassess**. The provider may still bill for a request after you stop waiting.
- **Replay a request.** Open **Timeline → Execution trace** to see elapsed times for evidence checks, read-only kubectl calls, model responses and validation. Filter issues, inspect retries or replay the recorded steps without contacting the cluster or model again.

Download `LEO-Deck-0.2.24-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.23](https://github.com/leoostudio/LEODeck/compare/v0.2.23...v0.2.24) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
