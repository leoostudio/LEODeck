# LEO Deck

[English](README.md) · [下载 v0.2.30 DMG](https://github.com/leoostudio/LEODeck/releases/download/v0.2.30/LEO-Deck-0.2.30-arm64.dmg) · [快速开始](#快速开始) · [常用操作](#常用操作) · [发布说明与 SHA-256](https://github.com/leoostudio/LEODeck/releases/tag/v0.2.30) · [反馈问题](https://github.com/leoostudio/LEODeck/issues)

LEO Deck 是一款开源的 macOS 原生 Kubernetes 客户端。通过菜单栏发现异常，在工作台对照退出记录、上次日志和部署变更。内置排查步骤无需接入 AI。

**Apple 芯片 · macOS 26+ · 公开测试版**。连接集群需要本机的 `kubectl` 和 kubeconfig。测试版采用临时签名，未经 Apple 公证。

<a href="docs/images/zh-CN/workbench.png"><picture><source media="(max-width: 600px)" srcset="docs/showcase/zh-CN/workbench-mobile.webp"><img src="docs/showcase/zh-CN/workbench.webp" alt="LEO Deck 原生 Kubernetes 工作台显示 api-01 上次退出前的日志，提示缺少 REDIS_URL。"></picture></a>

**为什么 `api-01` 反复重启？** 工作台显示容器已重启 4 次，上次退出码为 1。上次日志提示缺少 `REDIS_URL`。点「开始排查」，[对比部署修订中的配置引用](docs/troubleshooting.zh-CN.md#发布后反复重启的例子)，检查这次发布是否移除了必需的配置。

*截图使用模拟数据，工作台与菜单栏分别演示不同场景。点击展示图可查看原始截图。*

## 快速开始

1. [校验下载的 DMG](docs/setup.zh-CN.md#安装)，将 **LEO Deck.app** 拖到「应用程序」。复制完成后从「应用程序」启动。[首次打开与 kubectl 安装说明](docs/setup.zh-CN.md#首次打开与工具依赖)
2. 按 `⌘,` 打开 [设置 → 集群连接](docs/setup.zh-CN.md#连接-kubernetes-集群)，选择「添加文件…」，选中已有的 kubeconfig，再点「保存并重新检测」。如果出现信任提示，先核对配置来源和可能执行本机命令的凭据插件。
3. 在工具栏选择 **Context** 和 **Namespace**，打开 **Pods**。选中一个 Pod，在右侧查看就绪状态和重启次数。首次体验可以在 **设置 → 环境** 启用「此 Context 只读」。

## 在菜单栏查看集群健康

菜单栏左栏显示当前命名空间的 Pod，右栏显示整个集群的节点。图中 3 个节点全部就绪，`qa` 中的 4 个 Pod 却只有 2 个就绪。

<a href="docs/images/zh-CN/menu.png"><picture><source media="(max-width: 600px)" srcset="docs/showcase/zh-CN/menu-mobile.webp"><img src="docs/showcase/zh-CN/menu.webp" alt="菜单栏健康面板里，api-01 已触发告警，api-02-worker 的镜像拉取异常仍在观察中"></picture></a>

默认按需采集。要在收起菜单后继续监控，请打开 **设置 → 监控与通知**。系统通知需单独开启。[查看告警规则和趋势说明](docs/monitoring.zh-CN.md)

## 在概览中排查节点问题

多个 Pod 同时出现异常时，打开「概览」，点击机架中的节点或节点卡片，[对照节点状态变化、关联 Pod 和警告事件](docs/workspace.zh-CN.md#在概览中巡检节点)，看看异常 Pod 是否集中在同一台主机。节点用量覆盖整个集群，卡片上的 Pod 数量取自当前选中的命名空间。

最近一小时的时间条会留出未采样的分钟。需要查看主机启动时间和磁盘 I/O 时，在「集群资源 → 接入主机指标」选择 Kubernetes 或 Prometheus 并连接。连接仅在本次概览中生效。

## 常用操作

| 想做什么 | 从哪里开始 |
| --- | --- |
| [一起查看多个命名空间](docs/setup.zh-CN.md#namespace-分组) | 在「设置 → 环境 → Namespace → 分组」新建分组。在工具栏选中分组，展开查看单个成员后，点「返回全组」恢复整组视图。 |
| [区分不同命名空间下的同名 Pod](docs/workspace.zh-CN.md#跨命名空间查找) | 在资源列表按 `⌘K`，输入名称，选中目标命名空间的结果。 |
| [按镜像、节点或标签查找资源](docs/workspace.zh-CN.md#扩展搜索) | 按 `⌘K`，扩大搜索范围，试试 `ns:qa image:nginx`。 |
| [编辑本地 YAML 项目](docs/workspace.zh-CN.md#项目工作台)（Beta） | 在「设置 → Beta 功能」开启「项目工作台」。从侧栏「YAML 项目」打开包含 base 和 overlay 的目录。用源码或表单编辑，保存后按 `⌘B` 在本机预览 Kustomize 渲染结果。项目窗口不会部署资源。 |
| [处理项目外的 Kustomize 依赖](docs/workspace.zh-CN.md#项目工作台) | 如果只打开了 overlay，点「检查根目录…」，核对建议的上级目录后再确认扫描。已打开的标签和草稿会保留，下次渲染时需重新授权。 |
| [创建或更新资源](docs/workspace.zh-CN.md#创建或应用资源) | 在可写工作台按 `⇧⌘N`，从模板开始或导入 YAML。核对服务端预检结果后，再确认「仅创建」或 Apply。 |
| [设置操作确认规则](docs/workspace.zh-CN.md#操作保护) | 在「设置 → 环境」选择 Context，展开「操作保护」，配置删除、批量操作和缩容至零的确认要求。 |
| [查找 Pod 引用的资源](docs/workspace.zh-CN.md#查看依赖树) | 右键选择「展开依赖树」，在 XRay 中点击关联对象。 |
| [对照新旧副本的日志](docs/workspace.zh-CN.md#对照多副本日志) | 双击 Deployment 名称合并日志，点日志行首的 Pod 名称查看单个副本。 |
| [排查重启、内存不足和镜像拉取失败](docs/troubleshooting.zh-CN.md) | 在检查器点「开始排查」，按故障类型检查退出记录、日志或事件。 |
| [预览 YAML 变更](docs/workspace.zh-CN.md#预览-yaml-与解决冲突) | 在支持的普通资源编辑器中按 `⌘Return`，先看服务端试运行结果和差异，再决定是否保存。 |
| [连接 EKS 或排查认证问题](docs/setup.zh-CN.md#aws-认证) | 核对 kubeconfig 使用的 AWS Profile 和 SSO 会话。 |

还可以查看[终端集成](docs/workspace.zh-CN.md#终端集成)、[自定义资源、Helm 和 RBAC](docs/workspace.zh-CN.md#其他工作台功能)以及[更新设置](docs/setup.zh-CN.md#应用更新)。

## 可选的 AI 辅助诊断

AI 助手默认关闭。在 **设置 → Beta 功能** 中开启后，打开快捷助手即可查看[本页建议](docs/ai.zh-CN.md#跟随当前页面的建议)。浏览建议只使用本机数据，不会创建模型会话。

点击「概览」底部输入框旁的时钟，即可[继续会话或查看待确认项](docs/ai.zh-CN.md#ai-会话与全局对话)。输入问题后按回车会先打开草稿，确认后再发送。

在 Pod、工作负载、Service 或 Ingress 对话中，点发送按钮旁的准星图标进入[目标模式](docs/ai.zh-CN.md#ai-辅助诊断)，选择「仅定位原因」或「引导修复」。例如，询问「这个 Service 为什么没有就绪端点？」并授权后，助手会在本机对照 EndpointSlice 和匹配的 Pod，不会修改流量目标。

从故障 Pod 进入「核对修订并预览」，证据充分时可查看所属 Deployment 的单项修复方案。核对服务端预检结果和差异、确认风险并输入 Deployment 名称后，才能提交一次。可单独授权只读观察恢复情况，连续稳定 5 分钟后再验证业务。

目标模式下，日志和从中提取的发现都留在本机。选择「仅在本机检查，不调用模型」可跳过模型请求。

要通过联网 CLI、模型 API 或离线 CLI 分析具体日志，请在日志页选中片段，发送前核对接收方和完整请求。自动脱敏可能遗漏业务信息。

[查看证据与隐私](docs/ai.zh-CN.md) · [配置模型服务与排查接入问题](docs/ai-setup.zh-CN.md)

## 构建和运行

使用包含 macOS 26 或更新 SDK 的完整 Xcode。在仓库根目录运行以下命令。

```sh
xcodebuild -project LEODeck.xcodeproj -scheme LEODeck \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/Debug build
open '.build/Debug/Build/Products/Debug/LEO Deck.app'
```

[测试、打包与项目结构](docs/development.zh-CN.md) · [贡献指南](CONTRIBUTING.md) · [安全报告](SECURITY.md) · [行为准则](CODE_OF_CONDUCT.md)

由 [LEOStudio](https://github.com/leoostudio) 维护，采用 [Apache-2.0](LICENSE) 许可。
