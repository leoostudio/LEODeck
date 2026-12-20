## LEO Deck 0.2.21 公开测试版

- **按范围提问。** 按 ⇧⌘I 打开 AI 助手。未连接集群时也可使用通用对话。集群对话仅自动附加状态统计，排查具体资源时可预览证据和完整请求。
- **继续排查。** 在会话中心切回原工作台，沿时间线检查引用、重试失败的问题或从某轮创建分支。可选的本机加密存档保留脱敏问题和回答摘要，默认关闭。
- **按需开启巡检。** 每 5 分钟只读检查集群，在发现异常时提供本机建议。自动分析需要单独授权离线 CLI，不会自动调用联网模型。
- **核对模型接入。** 可跟随 Codex 配置、检测本机环境或选择自定义服务。支持 Responses 和 Chat Completions，兼容的 HTTPS 服务可启用流式接收。
- **更准确地识别资源变化。** 同一原因的不同事件可分别更新。写入后若连接中断，应用会提示刷新核对实际结果。

下载 `LEO-Deck-0.2.21-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.21 Public Preview

- **Choose what you share.** Press ⇧⌘I to open AI Assistant. General chat works without a cluster. Cluster chat attaches aggregate counts. For resource investigations, review the evidence and full request before sending.
- **Resume an investigation.** Return to the original workspace from the conversation center. Use the timeline to check references, retry a question or branch from an answer. Optional encrypted local storage keeps redacted questions and answer summaries. It is off by default.
- **Opt in to read-only checks.** Every five minutes, LEO Deck checks for anomalies and offers local troubleshooting suggestions. Automatic analysis requires separate approval for an offline CLI and never calls a hosted model.
- **Review your model connection.** Follow Codex configuration, check the local environment or select a custom service. Responses and Chat Completions support optional streaming over HTTPS.
- **Track resource changes.** Events with the same reason update independently. If the connection drops during a write, LEO Deck prompts you to refresh and check the result.

Download `LEO-Deck-0.2.21-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.20](https://github.com/leoostudio/LEODeck/compare/v0.2.20...v0.2.21) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
