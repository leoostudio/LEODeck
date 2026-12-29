## LEO Deck 0.2.29 公开测试版

- **本地 YAML 项目（Beta）。** 在「设置 → Beta 功能」开启「项目工作台」，从侧栏「YAML 项目」打开目录。按 `⌘P` 查找文件，用补全和行内提示检查 YAML，也可以切换到表单修改副本数、镜像或端口。源码和表单共用同一份草稿。
- **Kustomize 预览与导出。** 打开同时包含 base 和 overlay 的目录，选择渲染入口，保存后按 `⌘B`。核对渲染结果中的镜像和副本数，查看对应的源文件。预览会遮盖 Secret，导出其内容需单独确认。项目窗口不会向集群部署资源。
- **Pod 诊断目标模式。** 在 Pod 对话中输入问题，点发送旁的准星图标。经授权后，助手会核对与上次退出匹配的日志，或运行中容器最近 5 分钟的日志，每次最多 100 行。读不到日志时会说明证据缺口。日志和本机提取的发现留在这台 Mac，模型请求默认逐次预览。

下载 `LEO-Deck-0.2.29-arm64.dmg`，核对下方的 SHA-256 后，将 **LEO Deck.app** 拖到「应用程序」。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

## LEO Deck 0.2.29 Public Preview

- **Local YAML projects (Beta).** Enable **Project Workspace** in **Settings → Beta Features** and open a folder from **YAML Projects** in the sidebar. Press `⌘P` to find a file. Use completions and inline diagnostics, or switch to Form to edit replicas, images and ports. Source and Form share one draft.
- **Kustomize preview and export.** Open the folder containing both bases and overlays, choose a target, save and press `⌘B`. Check the resulting images and replica counts and jump to their sources when available. Previews mask Secrets, and exporting their contents requires separate confirmation. Project windows never deploy resources.
- **Goal mode for Pod diagnosis.** Enter a question in a Pod conversation and click the target beside Send. With your permission, the assistant checks up to 100 lines from the matching previous exit or the last five minutes of a running container. It flags missing evidence when logs are unavailable. Logs and locally extracted findings stay on your Mac. You can review each model request by default.

Download `LEO-Deck-0.2.29-arm64.dmg`, verify the SHA-256 below and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

[Changes since v0.2.28](https://github.com/leoostudio/LEODeck/compare/v0.2.28...v0.2.29) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
