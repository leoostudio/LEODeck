## LEO Deck 0.2.1 公开测试版

这是 LEO Deck 的首个公开测试版本。LEO Deck 是原生 macOS Kubernetes 客户端，提供桌面工作台和菜单栏入口。

- 使用现有 kubeconfig 切换集群和命名空间，浏览 Kubernetes 资源、事件与 Helm 发布。
- 查看 Pod 日志和详情，打开容器终端，管理本地端口转发。支持在凭据允许的范围内维护工作负载和编辑 YAML。
- 应用菜单可手动检查更新，应用运行时也会每日自动检查。在「设置 → 通用 → 更新」开启「检查更新时包含测试版」，即可收到预发布提醒。下载和安装由用户完成。

**安装**：需要 Apple Silicon（M 系列）和 macOS 26 或更新版本。下载 `LEO-Deck-0.2.1-arm64.dmg`，打开后将 LEO Deck 拖到「应用程序」。Kubernetes 功能需要本机安装 `kubectl` 并配置 kubeconfig。

该测试包使用临时签名，未经 Apple 公证，macOS 可能阻止直接启动。欢迎通过 [Issues](https://github.com/leoostudio/LEODeck/issues) 反馈，并注明 macOS 版本及复现步骤。

## LEO Deck 0.2.1 Public Preview

This is the first public preview of LEO Deck, a native Kubernetes client for the Mac desktop and menu bar.

- Browse Kubernetes resources, events, and Helm releases using your existing kubeconfig.
- View Pod logs and details, open container terminals, manage port forwards, and perform workload or YAML operations within your Kubernetes permissions.
- Check for updates manually or let LEO Deck check daily while it is running. Enable **Include Prereleases When Checking for Updates** under **Settings → General → Update** to see preview releases. Downloads and installation are manual.

**Installation**: Apple Silicon and macOS 26 or later are required. Download `LEO-Deck-0.2.1-arm64.dmg`, open it, and drag LEO Deck into Applications. Kubernetes features require a local `kubectl` and kubeconfig.

This preview uses ad hoc signing and has not been notarized by Apple. macOS may block it from opening. Please report issues through [GitHub Issues](https://github.com/leoostudio/LEODeck/issues) with your macOS version and reproduction steps.
