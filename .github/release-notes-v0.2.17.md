## LEO Deck 0.2.17 公开测试版

- **从资源或日志开始 AI 辅助诊断。** 右键点按资源、打开集群概览中的异常项，或选中一段容器日志，即可查看本地排障建议、关联状态和告警。点按发送后才会请求模型。收到回复后，可点按引用核对原始证据。
- **按集群控制发送内容。** 可为不同集群选择模型、启用严格脱敏、要求联网前确认，或只允许离线推理。自动脱敏可能遗漏敏感信息，请在发送前检查完整预览。
- **编辑和预览 YAML。** 按 `⌘F` 查找或替换文本，用工具栏箭头跳转到修改行。编辑普通资源时，按 `⌘Return` 预览字段差异、完整 YAML 或 JSON Patch。若服务端试运行丢弃或改写了要提交的值，应用会阻止保存。
- **合并并发修改。** 重新读取后，互不冲突的字段会自动合并。其余差异可逐项选择**采用本地**或**采用集群**。ConfigMap 和 Secret 支持按键合并，Secret 值默认隐藏。覆盖集群改动前需要再次确认。

下载 `LEO-Deck-0.2.17-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.17 Public Preview

- **Start an AI-assisted diagnosis from a resource or log excerpt.** Right-click a resource, open an issue in the cluster overview, or select container logs to review local troubleshooting steps, related status, and warnings. The assistant contacts the model only when you send a request. Follow citations in the response to check the evidence.
- **Control what you send for each cluster.** Choose a model, enable strict redaction, require confirmation before online requests, or allow only offline inference. Check the full preview before sending because automatic redaction can miss sensitive data.
- **Edit and preview YAML.** Press `⌘F` to find or replace text and use the toolbar arrows to jump between changes. For ordinary resources, press `⌘Return` to review field differences, full YAML, or JSON Patch. If the server drops or rewrites a proposed value during the dry run, the editor blocks the save.
- **Merge concurrent edits.** Reload to merge independent changes automatically. Choose **Keep Mine** or **Keep Cluster** for each remaining conflict. Resolve ConfigMap and Secret changes by key, with Secret values hidden by default. Overwriting cluster changes requires confirmation.

Download `LEO-Deck-0.2.17-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.16](https://github.com/leoostudio/LEODeck/compare/v0.2.16...v0.2.17) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
