# LEO Deck

[English](README.md)

LEO Deck 是原生 macOS Kubernetes 桌面和菜单栏工具。可以在同一工作台中切换上下文和命名空间，浏览资源与事件，查看 Pod 日志，以及管理端口转发。应用也支持交互式 Pod 终端、工作负载维护和只读 Helm Release 浏览。

## 环境要求

- 运行应用需要 macOS 26 或更新版本。
- 从源码构建需要包含 macOS 26 或更新 SDK 的完整 Xcode。应用使用 SwiftUI、AppKit 等 Apple 框架，无第三方 Swift 包依赖。
- 本地冒烟测试需要 Python 3。测试夹具使用标准库模拟 Kubernetes 和 Helm 命令。

首版源码已在 Xcode 27.2 和 macOS 27.2 SDK 上通过构建与冒烟测试。

| 工具 | 用途 |
| --- | --- |
| [`kubectl`](https://kubernetes.io/docs/tasks/tools/install-kubectl-macos/) | Kubernetes 功能必需，客户端版本需符合[集群版本兼容规则](https://kubernetes.io/releases/version-skew-policy/#kubectl)。 |
| [Helm](https://helm.sh/docs/intro/install/) | 选装，用于浏览 Release、修订历史、清单和 values。 |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | AWS 配置档发现、SSO 等功能需要它，调用 `aws` 的 EKS kubeconfig 也需要它。 |
| [Docker CLI](https://docs.docker.com/desktop/setup/install/mac-install/) | 选装，用于查看正在运行的 Docker 引擎中的本地容器。 |
| [k9s](https://k9scli.io/topics/install/) | 选装，用于在终端打开所选上下文和命名空间。 |

按需单独安装这些工具。应用从进程的 `PATH` 及 `/opt/homebrew/bin`、`/usr/local/bin` 等常见路径查找。可以在设置中指定 `kubectl` 和 `aws` 的可执行文件路径。缺失工具只影响依赖它的功能。

## 构建和运行

用 Xcode 打开 `LEOStudio.xcodeproj`，选择共享 scheme `LEOStudio` 后运行。也可以在仓库根目录执行：

```sh
xcodebuild -project LEOStudio.xcodeproj -scheme LEOStudio \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/Debug build
open '.build/Debug/Build/Products/Debug/LEO Deck.app'
```

应用使用继承的 `KUBECONFIG` 或默认的 `~/.kube/config`，也可以在设置中指定路径。请使用可信的 kubeconfig，其中的凭据插件可能执行本地命令。在工作台选择上下文和命名空间，操作权限取决于所用的 Kubernetes 凭据。如果仅需查看资源，可先使用只读上下文。

终端集成需手动启用。在设置中复制并运行所提供的命令，会在 `.zshrc` 加入加载应用管理的 `environment.zsh` 的语句。现有设置和集成文件位于 `~/Library/Application Support/Superloo Workbench/`。

## 测试和打包

```sh
./scripts/test-maintenance.command
./scripts/package-arm64.command
```

冒烟测试使用本地夹具，无需真实集群、凭据、`kubectl` 或 Helm。第二条命令用本地临时签名生成适用于 Apple Silicon（`arm64`）的 DMG，输出到 `.build/Distribution/`。公开分发安装包需要单独进行 Developer ID 签名和 Apple 公证。

## 社区与许可

项目由 [LEOStudio](https://github.com/leoostudio) 维护，采用 [Apache-2.0](LICENSE) 许可。参阅[贡献指南](CONTRIBUTING.md)、[行为准则](CODE_OF_CONDUCT.md)和[安全报告流程](SECURITY.md)。
