## LEO Deck 0.2.15 公开测试版

- **批量操作的默认范围有变。** 现在只处理可见且符合筛选条件的标记。要在本次操作中包含被筛选或折叠隐藏的标记，请选择**同时纳入隐藏标记…**。仅用于分组的父 CronJob 始终排除在外。手动触发 Job 后若显示**等待核实**，可先核对原 Job，避免重复创建。
- **保留编辑草稿。** 保存 YAML 遇到版本冲突时，可对照原始版本、本地草稿和最新版本，将修改合并到最新版本后再预览。关闭窗口或退出应用前会提示确认放弃未保存的修改。
- **查找和筛选资源。** `⌘K` 优先显示名称完全匹配的资源，遇到多个同名结果时会提示核对目标。**清除全部筛选**可一次恢复完整列表。筛选隐藏选中的 Pod 后，工作台会取消选中，避免对旧目标执行操作。
- **切换命名空间。** 当前环境尚未配置命名空间时，可只在当前窗口临时切换，也可将命名空间保存到环境设置。侧栏文字可手动收起，窄窗口会自动切换到图标。
- **查看日志和使用终端。** 在日志搜索框按回车或 `⇧↩` 可逐处跳转。终端会预览多行或含控制字符的粘贴内容，允许去掉末尾换行，并整段拒绝超过 64 KiB 的粘贴。关闭仍有活跃终端的窗口前会提示确认。
- **管理 AI 助手密钥。** 更换服务商或移除本地密钥时会提示确认。若旧密钥未能从本机钥匙串移除，可重试清理。移除本地副本不会吊销服务商端的密钥。

下载 `LEO-Deck-0.2.15-arm64.dmg`，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.15 Public Preview

- **Batch actions now default to visible marks that match the filters.** Choose **Include Hidden Marks…** to include filtered or collapsed items for one action. Parent CronJobs shown only for grouping stay excluded. If a manual Job is awaiting verification, check the original Job before triggering another one.
- **Keep your drafts.** After a YAML conflict, compare the original, your draft, and the latest version. Merge your edits into the latest version and review them before saving. Closing a window or quitting now prompts you before discarding unsaved edits.
- **Find and filter resources.** `⌘K` puts exact names first and asks you to confirm when several resources share a name. **Clear All Filters** restores the full list. Filtering out a selected Pod clears the selection so actions cannot target it by accident.
- **Switch namespaces.** When the environment has no configured namespaces, switch temporarily in one window or save a namespace to the environment. You can hide sidebar labels, and narrow windows switch to icons automatically.
- **Navigate logs and review terminal input.** Press Return or `⇧↩` in log search to move between matches. Terminals preview pastes containing multiple lines or control characters, let you strip trailing newlines, and reject pastes over 64 KiB in full. Closing a window with active terminals asks for confirmation.
- **Manage AI assistant keys.** Review changes before replacing a provider’s local key or removing it. If Keychain cleanup fails, you can retry. Removing a local copy leaves the key valid with the provider.

Download `LEO-Deck-0.2.15-arm64.dmg` and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.14](https://github.com/leoostudio/LEODeck/compare/v0.2.14...v0.2.15) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
