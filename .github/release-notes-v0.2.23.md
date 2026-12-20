## LEO Deck 0.2.23 公开测试版

- **配置 AI 服务。** 设置顶部显示当前服务、集群和上次验证时间。用服务商卡片或「已保存的 API」切换草稿。选择「仅测试」后，可以把通过验证的配置应用到当前集群，或设为全局默认。
- **保留草稿和共用密钥。** 重复点选当前服务商不会清空模型、密钥或测试结果。更换默认 API 时，仍有集群使用的旧密钥会保留。改写分支问题时，若接收服务发生变化，发送前会要求确认。
- **查看请求时间线。** 调整了对话、筛选和请求详情的字号及按钮布局。会话存档和证据脱敏选项集中在「会话与隐私」中。
- **保持操作目标。** Job 刷新后不再符合筛选条件时，清除原选择，不会自动选中其他 Job，也不会关闭独立的查找预览。
- **核对连接。** kubeconfig 指定或更改 TLS 服务器名称时需要确认。命名空间覆盖文件缺失时，外部 zsh 保留原环境，避免误用基础配置的命名空间。

下载 `LEO-Deck-0.2.23-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.23 Public Preview

- **Configure AI services.** Settings shows the active provider, cluster and last verification time. Pick a provider tile or a saved API to start a draft. Choose **Test only**, then apply the verified connection to this cluster or set it as the global default.
- **Keep drafts and shared keys.** Selecting the same tile again preserves the model, key and test result. Replacing the default API keeps keys still used by clusters. Editing a question in a branch prompts for confirmation if the receiving service changes.
- **Review request history.** Conversation text, timeline filters and request details have updated typography and controls. Archive and redaction options are together under **Conversations & Privacy**.
- **Keep actions on the intended Job.** When a refreshed Job stops matching a filter, the selection clears without selecting another Job or closing a separate Finder preview.
- **Review connection settings.** Adding or changing a custom TLS server name in kubeconfig requires approval. If the namespace overlay file is missing, external zsh sessions keep their existing environment.

Download `LEO-Deck-0.2.23-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.22](https://github.com/leoostudio/LEODeck/compare/v0.2.22...v0.2.23) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
