# 安装、连接与升级

[LEO Deck](../README.zh-CN.md) · [English](setup.md)

[安装](#安装) · [首次打开](#首次打开与工具依赖) · [连接集群](#连接-kubernetes-集群) · [Namespace 分组](#namespace-分组) · [AWS 认证](#aws-认证) · [常见问题](#常见问题) · [更新](#应用更新)

## 安装

LEO Deck 0.2.30 是公开测试版，适用于搭载 Apple 芯片（M 系列）且运行 macOS 26 或更新版本的 Mac。

[下载 DMG](https://github.com/leoostudio/LEODeck/releases/download/v0.2.30/LEO-Deck-0.2.30-arm64.dmg) · [发布说明和 SHA-256](https://github.com/leoostudio/LEODeck/releases/tag/v0.2.30) · [从源码构建](../README.zh-CN.md#构建和运行)

下载后，在终端进入 DMG 所在目录，运行以下命令。

```sh
shasum -a 256 LEO-Deck-0.2.30-arm64.dmg
```

将输出的校验值与上方发布页中的 **DMG SHA-256** 逐位核对。如果不一致，请停止安装并重新下载。确认一致后，打开 DMG，将 **LEO Deck.app** 拖到「应用程序」。复制完成后从「应用程序」打开应用。

## 首次打开与工具依赖

**首次打开受阻？** 测试版采用临时签名，未经 Apple 公证。请先[核对官方安装包](#安装)，从「应用程序」尝试启动。如果「系统设置 → 隐私与安全」出现「仍要打开」，可以在那里确认打开。[Apple 安全打开 App 指南](https://support.apple.com/zh-cn/102445)

**连接集群时无法读取配置？** 先在「设置 → 集群连接」中点「添加文件…」，重新选择 kubeconfig。如果 macOS 阻止访问配置所在的「桌面」「文稿」或「下载」，到「系统设置 → 隐私与安全 → 文件和文件夹」检查 LEO Deck 对该目录的授权，再重试。[Apple 文件访问指南](https://support.apple.com/zh-cn/guide/mac-help/mchld5a35146/mac)

Kubernetes 功能需要单独安装与集群版本兼容的 `kubectl`。[macOS 安装指南](https://kubernetes.io/docs/tasks/tools/install-kubectl-macos/) · [版本兼容规则](https://kubernetes.io/releases/version-skew-policy/#kubectl)

| 可选工具 | 用途 |
| --- | --- |
| [Helm](https://helm.sh/docs/intro/install/) | 浏览 Release、修订历史、清单和 values。 |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | 发现 AWS Profile 和使用 AWS SSO 登录。如果 EKS kubeconfig 调用 `aws` 进行认证，也需要安装它。 |
| [Docker CLI](https://docs.docker.com/desktop/setup/install/mac-install/) | 在 Docker 引擎运行时查看本地容器。 |
| [k9s](https://k9scli.io/topics/install/) | 在终端打开所选的上下文和命名空间。 |

应用会从进程的 `PATH` 以及 `/opt/homebrew/bin`、`/usr/local/bin` 等常见位置查找工具。可在**设置 → 集群连接**中指定 `kubectl` 路径和管理 kubeconfig 文件。

## 连接 Kubernetes 集群

1. 按 `⌘,` 打开设置，进入**集群连接**。点按**添加文件…**并选择 kubeconfig 文件，或添加、粘贴路径。拖动列表项调整加载顺序，再点按**保存并重新检测**。列表为空时，应用读取进程继承的 `KUBECONFIG`，默认路径为 `~/.kube/config`。如果 Context 需要信任确认，请先在**集群连接**中核对列出的配置来源与凭据插件，再允许连接。凭据插件可以执行本地命令。如果配置中指定了 `tls-server-name`，请先核对界面显示的 TLS 服务器名称。名称变更后需重新确认。
2. 在工作台工具栏选择 **Context** 和 **Namespace**，然后打开 **Pods** 等资源列表。
3. 在**设置 → 环境**中点选 Context 卡片，可设置其显示名称、颜色、图标、命名空间别名，以及新工作台的默认命名空间，点按「保存环境」后应用。开启**此 Context 只读**可限制 LEO Deck 内的操作，并停止应用对该目标的端口转发。集群仍根据当前凭据执行 Kubernetes 权限检查。也可以从工具栏的 **Context** 或 **Namespace** 菜单打开此设置。

如果**集群连接**中有未保存的修改，切换设置页或关闭设置窗口时，可以选择**保存并重新检测**、**放弃修改**或**继续编辑**。

## Namespace 分组

1. 在**设置 → 环境**选择 Context，进入 **Namespace**，先添加要使用的命名空间。
2. 切到**分组**，点**新建分组**，填写名称、选择颜色并勾选成员。同一命名空间可以加入多个组。点**保存环境**保留当前选择，或点**保存并使用**直接切到新组。
3. 在顶部 **Namespace** 选择器点组名查看整组资源。点右侧箭头展开成员，选择一个成员单独查看，再点工具栏的**返回全组**。搜索框支持组名、命名空间名称和别名。用 ↑ ↓ 选择结果，回车确认。搜索并打开当前组的成员时仍可返回全组。若要离开分组，展开**单个 Namespace** 直接选择。

编辑分组时，**全选匹配项**和**取消选择匹配项**只影响搜索结果，其他成员保持不变。从配置移除命名空间时会提示受影响的分组，保存后会删除因此清空的组。

每个窗口分别记住各 Context 的选择。要让新窗口直接使用某个组，在**新工作台默认范围**中选择该组并保存。从概览选择整组会打开 Pods 列表。菜单栏监控仍使用单个命名空间。分组保存在本机，删除分组会保留命名空间和集群资源。

## AWS 认证

打开**设置 → AWS 认证**并开启集成，即可配置 AWS CLI 路径、刷新本机 Profile，以及选择集成默认 Profile。应用会识别 kubeconfig 使用 `aws eks get-token` 的 context。如果使用自定义 AWS 凭据脚本，可选中对应 context 并手动启用集成。

kubeconfig 固定的 Profile 优先。其余 AWS context 可单独指定 Profile、继承集成默认值，或使用本机凭据链。SSO 按钮会复制对应 Profile 的登录命令并打开首选终端，粘贴即可登录。已有安装保留原有认证行为和已保存的 Profile。新安装默认关闭 AWS 认证。

## 常见问题

- **找不到上下文。** 使用相同的 kubeconfig 运行 `kubectl config get-contexts`。如果 `KUBECONFIG` 仅在终端里设置，请在应用设置中直接填写文件路径。
- **资源加载失败。** 替换占位符后，在终端运行 `kubectl --context '<context>' --namespace '<namespace>' get pods`，验证相同的上下文和命名空间。如果 kubeconfig 使用 AWS SSO 认证，请检查对应 Profile 的登录会话是否有效。

## 应用更新

从 **LEO Deck → 检查更新…** 可手动检查。应用运行期间默认每天通过 GitHub 检查一次，可在**设置 → 通用 → 更新**中更改自动检查设置，或选择接收测试版提醒。发现更新后，可打开对应发布页面自行下载和安装。

在同一处选择**连接 GitHub**，按提示在浏览器中完成设备授权，即可使用 GitHub 账号的 API 配额检查更新。令牌保存在 macOS 钥匙串中。断开连接会删除本机令牌并恢复匿名检查。如需撤销 GitHub 侧的授权，可前往 [GitHub 已授权应用](https://github.com/settings/applications)。
