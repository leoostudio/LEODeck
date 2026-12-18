## LEO Deck 0.2.20 公开测试版

- **从 Pod 检查器开始排查。** 点击**开始排查**，按故障类型核对容器反复重启、内存不足、镜像拉取失败或配置错误。无需启用 AI。
- **核对证据并跟踪恢复。** 排查 CrashLoopBackOff 时，可对照退出记录、上次日志、告警和修订。若满足修复条件，可预览缺失的配置引用，确认后再补回。修复后可跟踪副本就绪情况和重启次数，连续稳定 5 分钟后导出 Markdown 复盘。
- **检查 AI 诊断。** 用模拟数据测试 Codex、Claude Code、模型 API 或离线 CLI。排查时可在本机逐条核对 AI 的引用，找出与证据冲突或缺少依据的判断。
- **管理组日志的实时连接。** 用量列表显示每个会话已跟踪多久。连接不足时，可查看还需释放几路，停止其他会话后缺口会自动更新。

下载 `LEO-Deck-0.2.20-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.20 Public Preview

- **Investigate a Pod from the inspector.** Click **Investigate** to check repeated restarts, out-of-memory terminations, image pull failures or configuration errors. These checks work with AI Assistant off.
- **Trace a crash and verify recovery.** Compare exit details, previous logs, warnings and revisions for a Pod in CrashLoopBackOff. When a missing configuration reference can be restored, review the proposed change before confirming it. Track readiness and restarts through a five-minute stability window and export a Markdown incident report.
- **Check AI diagnoses.** Test Codex, Claude Code, a model API or an offline CLI with sample data. During an investigation, local checks flag claims that conflict with the cited evidence or lack support.
- **Manage live group logs.** See how long each session has been following logs and how many more streams you need to free. The count updates as you stop other sessions.

Download `LEO-Deck-0.2.20-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.19](https://github.com/leoostudio/LEODeck/compare/v0.2.19...v0.2.20) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
