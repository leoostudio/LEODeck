## LEO Deck 0.2.25 公开测试版

- **AI 工作台。** 从导航栏打开工作台，或通过工具栏打开快捷助手。两种视图共享当前窗口的会话、草稿和运行中的任务。返回后可以继续查看原来的页面和控制台会话。
- **只读调查。** 在 Pod 会话中，可测试当前服务是否支持调查，再选择本次允许的读取范围。每次调查最多发出三次模型请求和执行两项补充检查。读取上次退出的日志和发送日志分别需要确认，含日志的请求仍需预览。调查轨迹显示各步骤及耗时。
- **更易跟进诊断。** 进度波形会随请求阶段更新，等待审批时暂停。回复保留结论、引用和警告，展开「下一步」可查看建议和可用的只读检查。

下载 `LEO-Deck-0.2.25-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.25 Public Preview

- **AI Workbench.** Open the workbench from the navigation sidebar or use Quick Assistant from the toolbar. Both views share conversations, drafts and running tasks in the current window. Return to resume the previous page and console session.
- **Read-only investigation.** In a Pod conversation, test provider support and choose which reads to allow for the investigation. Each run makes up to three model requests and two additional checks. Reading a previous exit log and sending it require separate approvals. Requests with logs require review. Open the investigation trace to see steps and timings.
- **Easier diagnostic follow-up.** The progress waveform updates as a request runs and pauses while waiting for approval. Answers keep conclusions, citations and warnings visible. Expand **Next steps** to see suggestions and available read-only checks.

Download `LEO-Deck-0.2.25-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.24](https://github.com/leoostudio/LEODeck/compare/v0.2.24...v0.2.25) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
