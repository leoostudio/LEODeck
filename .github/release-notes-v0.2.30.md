## LEO Deck 0.2.30 公开测试版

- **跨资源排查。** 在 Pod、工作负载、Service 或 Ingress 对话中，点发送旁的准星图标，选择「仅定位原因」或「引导修复」。排查 Service 无就绪端点时，可授权助手在本机对照 EndpointSlice、匹配的 Pod 和命名端口。助手不会修改流量目标。
- **从故障 Pod 预览修复。** 遇到配置引用缺失、OOMKilled、镜像拉取失败或探针异常时，点「核对修订并预览」。证据和修订匹配时，可预览所属 Deployment 的单项变更。服务端预检通过后，仍需核对差异、确认风险并输入资源名。提交结果不明时只读核查，不会自动重试。
- **验证恢复与交接。** 单独授权后，每 15 秒只读检查 Pod、Deployment 或带选择器的 Service，最长 15 分钟。连续稳定 5 分钟后，请自行验证业务。可预览并复制省略对象名和原始日志的交接摘要。
- **控制证据范围。** 读取证据和向模型发送材料可分别授权、逐项撤销。选择「仅在本机检查，不调用模型」可跳过模型请求。目标模式的日志和提取结果保留在本机。
- **YAML 项目（Beta）。** 如果 overlay 引用了项目外的本地依赖目录，点「检查根目录…」，确认后再扫描共同上级目录。标签、草稿、渲染目标和 Context 会保留。下次渲染需重新授权。

下载 `LEO-Deck-0.2.30-arm64.dmg`，核对下方的 SHA-256 后，将 **LEO Deck.app** 拖到「应用程序」。需要搭载 Apple 芯片且运行 macOS 26 或更新版本的 Mac。测试包采用临时签名，未经 Apple 公证。

## LEO Deck 0.2.30 Public Preview

- **Investigate related resources.** Click the target beside Send in a Pod, workload, Service or Ingress conversation. Choose **Diagnose only** or **Guided repair**. For a Service with no ready endpoints, authorize a local comparison of EndpointSlices, matching Pods and named ports. Traffic routing stays unchanged.
- **Preview a repair from a failing Pod.** Choose **Check revisions and preview** for a missing configuration reference, OOMKilled, image pull failure or probe failure. When evidence matches the rollout, review a single change to the owning Deployment. A successful server dry run still requires you to review the diff, acknowledge the risk and enter the resource name. An unknown outcome triggers read-only checks without an automatic retry.
- **Verify recovery and hand off.** Separately authorize read-only checks of a Pod, Deployment or selector-based Service every 15 seconds for up to 15 minutes. Test the application after five stable minutes. Preview and copy a handoff summary that omits object names and raw logs.
- **Control evidence sharing.** Grant and revoke permissions to read evidence and send it to a model separately. Choose **Run local checks without calling a model** to skip model requests. Goal mode keeps logs and extracted findings on your Mac.
- **YAML projects (Beta).** When an overlay references a local dependency directory outside the project, choose **Review Root…** and confirm the proposed parent folder before scanning. Tabs, drafts, render target and context stay in place. The next build asks for permission again.

Download `LEO-Deck-0.2.30-arm64.dmg`, verify the SHA-256 below and drag **LEO Deck.app** into **Applications**. The preview requires Apple Silicon and macOS 26 or later. The app is ad hoc signed and has no Apple notarization.

[Changes since v0.2.29](https://github.com/leoostudio/LEODeck/compare/v0.2.29...v0.2.30) · [Report an issue](https://github.com/leoostudio/LEODeck/issues)
