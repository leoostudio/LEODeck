# 开发、测试与打包

[LEO Deck](../README.zh-CN.md) · [English](development.md)

LEO Deck 使用 SwiftUI 和 AppKit，无第三方 Swift 包依赖。请使用包含 macOS 26 或更新 SDK 的完整 Xcode，打开 `LEODeck.xcodeproj` 运行共享 scheme `LEODeck`，或[从命令行构建和运行](../README.zh-CN.md#构建和运行)。

[冒烟测试](#冒烟测试) · [桌面测试](#原生桌面测试) · [Kubernetes 测试](#kubernetes-端到端测试) · [打包 DMG](#apple-芯片-dmg) · [发布公开测试版](#发布公开测试版) · [项目结构](#项目结构)

## 更新检查与 GitHub OAuth

Xcode 项目默认使用 LEO Deck 的公开 GitHub OAuth Client ID。若使用自己已启用 **Device Flow** 的 OAuth App，可向 `xcodebuild` 传入 `LEODECK_GITHUB_OAUTH_CLIENT_ID=<client-id>`，或在运行 `scripts/package-arm64.command` 时设置同名环境变量。将该值设为空可构建仅支持匿名检查的版本。[GitHub OAuth App 设置说明](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/creating-an-oauth-app)

## 测试和打包

### 冒烟测试

```sh
./scripts/test-maintenance.command
```

测试需要 Xcode 和可从 `PATH` 找到的 Python 3。测试夹具模拟 `kubectl` 和 Helm，覆盖资源操作、故障排查等应用逻辑，无需真实集群或凭据。推送到 `main` 或发起以 `main` 为目标的拉取请求时，[GitHub Actions](../.github/workflows/ci.yml) 会执行 Debug 构建和冒烟测试。两种任务都构建 arm64 应用。推送时在 Intel Mac 上运行冒烟测试，拉取请求则在 Apple 芯片 Mac 上运行。

使用 `LEODECK_INSPECT_CODEX="$(command -v codex)" ./scripts/test-maintenance.command` 可验证签名、空钥匙串命名空间及文件回退。测试使用临时目录和模拟凭据，不发送模型请求。

如需单独验证真实 Codex，运行 `LEODECK_TEST_REAL_CODEX="$(command -v codex)" ./scripts/test-maintenance.command`。仅在明确指定本机已登录的官方 CLI 路径时使用。该模式会消耗模型额度，发送一次模拟接入测试和三次模拟故障诊断，设置写入临时目录，不使用真实集群数据。常规回归不会调用真实模型。

运行 `LEODECK_TEST_CODEX_HTTPS=1 ./scripts/test-maintenance.command` 可额外验证 Codex 模型请求沙箱内的 DNS 和 HTTPS。测试夹具向 `https://chatgpt.com/robots.txt` 发送匿名 HEAD 请求，需要网络和 macOS 的 `sandbox-exec`。常规冒烟测试在本机检查 DNS socket 的权限范围。

如需在没有 AWS CLI 的环境中验证真实集群，用已就绪的临时 kind 集群运行 `LEODECK_TEST_KIND_KUBECONFIG=/path/to/cluster.kubeconfig ./scripts/test-maintenance.command`。测试会检查 context 发现、资源列表、日志、端口转发和内置终端。

已安装 `kubectl` 时，运行 `LEODECK_TEST_KUBECTL="$(command -v kubectl)" ./scripts/test-maintenance.command` 可验证 Kustomize 本地渲染、补丁变更和文件访问限制。测试使用临时项目文件，无需连接集群。

### 原生桌面测试

在已登录的 macOS 桌面会话中运行 `./scripts/test-desktop-ui.command`。脚本构建独立测试应用，并使用离线夹具在简体中文和英文下操作窄窗口工作台与编辑对话框。[桌面测试覆盖范围与手动检查](../Tests/Manual/DesktopGUI.md)

如需单独验证搜索、创建或操作保护，见[桌面专项测试选项](../Tests/Manual/DesktopGUI.md#focused-workspace-checks)。

运行 `LEODECK_TEST_PAGE_GUIDANCE_ONLY=1 ./scripts/test-desktop-ui.command` 可单独检查本页建议。另见[页面建议验收清单](../Tests/Manual/AIPageGuidance.md)和 [Kubernetes 验收记录](../Tests/Manual/Phase1Acceptance.md)。

### Kubernetes 端到端测试

需要 macOS 26 或更新版本、完整 Xcode、Python 3、正在运行的本地 Docker 引擎，以及兼容 Kubernetes 1.34 的 `kubectl`。确认 `docker`、`kubectl`、`python3`、`xcrun` 和 `curl` 都在 `PATH` 中。在仓库根目录按场景选择一条命令。

| 场景 | 命令 |
| --- | --- |
| 默认回归测试 | `./scripts/test-kind-e2e.command` |
| 两个集群之间的工作台隔离 | `./scripts/test-kind-e2e.command --two-clusters` |
| CrashLoopBackOff 排查与恢复 | `./scripts/test-kind-e2e.command --crashloop` |

脚本下载并校验固定版本的 kind，创建 Kubernetes 1.34 临时集群，退出时清理集群和专用 kubeconfig。

**默认回归。** 使用受限服务账号，在两个命名空间验证权限撤销与恢复、通过选中连接新增和修改 Secret、Pod 日志重连与上次实例日志，以及 CronJob 暂停、手动触发和恢复。还会验证系统角色、清单创建与更新、CRD 发现、同名对象替换后的 UID，以及 PVC 和 Pod 删除影响分析。

**工作台隔离。** 脚本启动两个临时集群，从不同工作台分别写入同名 ConfigMap，核对两个对象的 UID 和内容是否各不相同。

**CrashLoopBackOff。** 测试移除模拟配置引用并观察实际崩溃。先验证写入被拒绝，再授予受限账号对指定 Deployment 的 patch 权限。工作台通过预检、补丁和回读恢复引用。经过五分钟稳定观察后，测试经由 API Server 代理访问临时 HTTP 服务，核对响应副本和复盘结果。本地模拟模型用于检查错误退出码、证据不足、提交后失效和时间线脱敏，全程不调用外部模型。

要在 GitHub 上运行默认回归，打开 [Kubernetes end-to-end tests](https://github.com/leoostudio/LEODeck/actions/workflows/kind-e2e.yml) 并选择 **Run workflow**。运行摘要会列出通过的场景和清理结果。

### Apple 芯片 DMG

首次打包时，用 Python 3.9 或更新版本安装 `dmgbuild` 到项目的本地虚拟环境。

```sh
python3 -m venv .build/dmg-tools
.build/dmg-tools/bin/python -m pip install dmgbuild==1.6.5
./scripts/package-arm64.command
```

脚本会构建 `arm64` Release 应用、校验架构和临时签名，并在 `.build/Distribution` 生成 DMG 和 `-preview.png` 安装窗口预览。可用 `LEODECK_DMG_OUTPUT_DIR` 指定输出目录。面向公众分发的安装包应进行 Developer ID 签名和 Apple 公证。

### 发布公开测试版

1. 更新 Xcode 的 `MARKETING_VERSION`，准备 `.github/release-notes-v<版本号>.md`，将两者一起推送到 `main`。核对中英文安装指南中的下载链接和校验说明。
2. [主分支 CI](https://github.com/leoostudio/LEODeck/actions/workflows/ci.yml) 通过后，打开 [Publish LEO Deck preview](https://github.com/leoostudio/LEODeck/actions/workflows/release.yml)，选择 **Run workflow** 和 `main`。输入不带 `v` 的版本号，例如 `0.2.31`。**commit** 留空会使用触发时的主分支提交，也可以填写已通过主分支推送 CI 的完整 40 位提交 SHA。
3. 工作流运行冒烟测试，构建 arm64 DMG，核对上传后的文件大小和 SHA-256，再发布预发布版本。完成后在 [Releases 页面](https://github.com/leoostudio/LEODeck/releases) 核对标签和下载链接。重试可以继续处理同一提交的预发布草稿，已发布的版本不会被覆盖。

## 项目结构

[开发者指南](../CONTRIBUTING.md#source-map)列出了各功能目录，以及资源读取、实时监视和写入操作的代码入口。

| 路径 | 内容 |
| --- | --- |
| [`Sources/App`](../Sources/App) | 应用生命周期、菜单和更新检查 |
| [`Sources/Desktop`](../Sources/Desktop) · [`Sources/MenuBar`](../Sources/MenuBar) | 桌面工作台、设置和菜单栏界面 |
| [`Sources/Kubernetes`](../Sources/Kubernetes) · [`Sources/Shared`](../Sources/Shared) | Kubernetes 操作、命令执行和共享模型 |
| [`Sources/Resources`](../Sources/Resources) | 应用资源和英文翻译 |
| [`docs`](./) | 中英文指南、[原始截图](images/)和[桌面与窄屏展示图](showcase/) |
| [`Tests`](../Tests) · [`scripts`](../scripts) | 冒烟测试、测试夹具和打包脚本 |
