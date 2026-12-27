## LEO Deck 0.2.26 公开测试版

- **扩展资源搜索。** 按 `⌘K`，可在当前 Context 中搜索已启用的内置类型，或按需加载更多 API 类型。试试 `ns:qa image:nginx`，查找指定命名空间中使用该镜像的资源。搜索不索引 Secret 值。
- **创建、复制与 Apply。** 在可写工作台按 `⇧⌘N`，从模板、YAML 或 JSON 开始，也可右键复制已有对象。默认「仅创建」拒绝覆盖同名资源。选择 Apply 可更新已有对象。按 `⌘Return` 预检并核对每项变更。停止批次不会撤销已完成的写入。
- **操作保护。** 在「设置 → 环境」为各个 Context 配置删除、批量操作、缩容至零和集群级变更的确认要求。删除前可查看关联资源和风险提示。修复了部分带冒号的系统角色无法打开的问题。
- **本页建议。** 启用 AI 助手后，可在快捷助手中查看与当前筛选结果或检查器分区有关的建议。浏览建议不会发起模型请求。切换对象时，草稿和待确认的材料仍保留在原会话。

下载 `LEO-Deck-0.2.26-arm64.dmg`，核对下方的 SHA-256 后，将 **LEO Deck.app** 拖到**应用程序**。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

在**设置 → 通用 → 更新**中启用**检查更新时包含测试版**，即可收到预发布通知。

## LEO Deck 0.2.26 Public Preview

- **Extended resource search.** Press `⌘K` to search enabled built-in types in the current context or load more API types on demand. Try `ns:qa image:nginx` to find resources using that image in a specific namespace. Search excludes Secret values.
- **Create, duplicate and apply resources.** Press `⇧⌘N` in a writable workspace to start from a template, YAML or JSON. You can also right-click an existing resource to duplicate it. **Create Only** rejects existing names by default. Select **Apply** to update existing objects. Press `⌘Return` to review each change in a server dry run. Stopping a batch leaves completed writes in place.
- **Operation protection.** In **Settings → Environment**, configure confirmations for deletions, batch actions, scaling to zero and cluster-wide changes per context. Review related resources and warnings before deletion. This release also fixes opening system roles with colons in their names.
- **Page suggestions.** Enable AI Assistant and open Quick Assistant for suggestions based on filtered results or the current inspector section. Browsing suggestions makes no model requests. Drafts and pending approvals stay in the original conversation as you switch objects.

Download `LEO-Deck-0.2.26-arm64.dmg`, verify the SHA-256 below and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to receive preview notifications.

[Changes since v0.2.25](https://github.com/leoostudio/LEODeck/compare/v0.2.25...v0.2.26) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
