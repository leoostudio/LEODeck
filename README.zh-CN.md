# LEO Deck

[English](README.md) · [版本下载](https://github.com/leoostudio/LEODeck/releases) · [问题反馈](https://github.com/leoostudio/LEODeck/issues)

LEO Deck 是面向 macOS 26 及以上版本的开源 Kubernetes 客户端。通过原生桌面工作台和菜单栏，你可以使用本机的 `kubectl` 与现有 kubeconfig 连接集群、浏览资源和排查问题。

## 功能

- **浏览集群资源。** 切换上下文和命名空间，通过宽表格或三栏布局浏览内置资源及集群 API 发现的资源。可固定常用资源入口，并直接在检查器中打开关联对象。按 `⌘N` 可打开新的工作台窗口。
- **浏览自定义资源。** 从桌面侧栏打开**自定义资源**，查看 CRD 定义和实例，或切换到**全部 API**浏览完整的 API 资源目录。
- **跨命名空间查找资源。** 点击右上角的**查找资源**，或按 `⌘K`。按名称和标签筛选支持的资源类型，恢复当前 Context 的最近搜索，并在检查器中打开结果。
- **排查 Pod 问题。** 在异常 Pod 的检查器中点击**开始排查**或展开**查看排查步骤**，按引导检查事件、容器详情或上次日志，并确认恢复。也可以实时查看日志、打开交互式容器终端，并为支持的 Pod 和 Service 管理本地端口转发。
- **维护工作负载和 YAML。** 查看发布状态，对支持的工作负载执行重启、扩缩容和回滚。查看 CronJob 执行记录和下次预计调度时间，并在权限允许时手动触发 Job。可查看或编辑支持的资源 YAML，并在本地保存和对比快照。
- **查看 Helm、权限和指标。** 以只读方式浏览 Helm Release、修订历史、清单和 values。可查看 RBAC 绑定、检查权限，并在集群提供指标 API 时查看 Pod 和节点指标。
- **菜单栏健康看板。** 查看 Pod 和节点状态，在「告警」中追踪异常，在「命令」中搜索和固定常用操作。在**设置 → 通用**中可选择简体中文、英文或跟随系统。

集群、RBAC、工具和 AI 助手默认关闭，可在**设置 → Beta 功能**中分别开启。AI 助手关闭时仍可使用内置的 Pod 排查步骤。

在**设置 → AI 助手 → 联网 CLI** 中选择检测到的 Codex CLI 或 Claude Code，然后点**测试并启用**。测试会复用 CLI 的登录状态，只发送模拟数据。Codex 需要保存在 `~/.codex/auth.json` 中的有效文件凭据。登录过期后，请先在终端重新登录，再进行测试。**模型 API** 提供 DeepSeek、OpenAI、Google Gemini、OpenRouter、Z.ai、智谱 BigModel 和硅基流动预设。**离线 CLI** 在断网沙箱中运行本地模型。

首次检测到唯一可用的 Codex 时会自动选中，点击按钮后才发送模拟请求。底栏显示测试阶段、耗时和结果。Codex 需支持 `exec --output-schema`。模型响应后还会在本机校验诊断和证据引用。取消或测试失败会保留原接入。**重试诊断**会重新发送模拟请求。**重试保存**仅重试写入已验证的配置，CLI 发生变化后需重新测试。

Claude Code 需要支持 `--json-schema` 的官方签名原生版本。若没有 `auth status` 命令，将通过模拟诊断检查登录状态。登录过期时，请在终端打开 Claude Code，执行 `/login`。

**模型 API** 和**离线 CLI** 可在 AI 助手关闭时点击**测试诊断**。测试会校验诊断和证据引用，点击**保存为默认**或**保存并启用**才会切换接入。联网测试可能消耗额度。修改 API 地址会清空新输入的密钥，只有地址与已保存地址完全一致时才能复用密钥。使用预设地址和默认模型时，OpenAI、Gemini 请求 JSON Schema，DeepSeek、Z.ai、智谱和硅基流动请求 JSON 对象。OpenRouter、自定义地址或修改后的模型使用基础 Chat Completions 请求。

离线 CLI 参数每行一个，无需引号。用 `{model}` 或 `--model={model}` 传入所选 GGUF 文件路径。可执行文件需从标准输入读取请求，向标准输出写入一个诊断 JSON 对象。日志请写入标准错误。

### 在底部日志中查看多个副本

将鼠标移到 Pods 列表中的工作负载或修订名称上，或移到 Deployments 列表中的 Deployment 或 ReplicaSet 名称上，点击出现的日志图标即可在底部查看组日志。也可双击名称或右键选择**查看组日志**。单击 Pod 分组名称仍可展开或收起，点箭头可立即切换。双击具体 Pod 仍单独打开它的日志。

- 分组包含筛选隐藏的副本。Deployment 覆盖滚动更新中的新旧副本，修订只包含对应 ReplicaSet。右键**全部组日志…**可确认合并当前列表中同一命名空间下匹配的多个 Deployment。
- 默认快照读取每个 Pod 默认容器最近 200 行，按时间合并。在**日志设置**中可切换时间范围、全部常规容器或实时跟踪。
- 所有窗口的组日志共享 5 路快照读取和 10 路实时跟踪，每个容器占一路。快照超额后自动排队，单 Pod 标签独立运行。收起窗格仍会占用实时额度，停止接收或关闭标签可释放额度。
- 点击底部日志标签栏的波形和用量数字（如 **6/10**），查看所有窗口正在占用实时额度的组日志。尚未输出内容的实时连接也计入用量。可按窗口编号、集群上下文、命名空间和资源名称核对会话。悬停可查看完整名称和合并组成员。
- 每个会话的计时从本次跟踪首次占用额度开始，按时、分、秒显示。收起面板、切换窗口、扩缩容和部分重试都保留计时，包括同一次跟踪中等待副本恢复的时间。整组重新连接会从零计时。
- 点击会话名称或旁边的箭头可跳转到原日志标签。目标窗口最小化或面板收起时会自动恢复，保留搜索、来源筛选和实时连接。若目标窗口正在显示对话框或快速开始页，请先在该窗口返回工作台。
- 点击对应行的**停止跟踪**会释放该会话的全部实时额度，保留标签和已读取的日志。要恢复跟踪，请在原标签中重新连接。
- 实时跟踪约每 15 秒检查一次副本变化。额度不足时，日志下方和**管理实时用量**列表会显示本次需要几路、还需释放几路。例如已用 9/10 路，新组需要 3 路，就需释放 2 路。重试失败项只计算失败的来源。
- 停止不再需要的其他会话后，缺口会自动更新。看到额度足够的提示后，收起列表并点**重试实时跟踪**或**重试失败项**。如果单个组本身就超过 10 路，请改用快照或减少容器数量。
- 点击日志行开头的 Pod 名称可打开或复用单 Pod 标签，查看上次实例或附加到 AI 诊断。也可在**全部 Pod**菜单按来源或修订筛选，选中 Pod 后点旁边的箭头跳转。筛选只改变显示范围。个别来源不可用时，可单独重试失败项。
- 缓冲区满时会移除旧记录，复制或导出仅包含当前保留的日志。

### AI 辅助诊断

启用后，右键点击 Pod、工作负载、Service、Ingress、PVC、节点或命名空间，选择**AI 辅助诊断**。也可以从集群概览的异常项或容器日志进入。打开面板会只读采集资源、关联状态和告警。Pod 可使用现有的新鲜指标。只有点击发送才会请求模型。

- **概览**提供本地排障步骤、建议问题和快照对比。刷新后请重新附加需要更新的日志。发送前会复核资源身份，状态变化或快照超过 30 秒时可更新证据或分析原快照。
- **证据**可设置当前集群的模型、严格脱敏、联网确认或仅离线模式。可在 AI 设置中保留多套 API 配置和添加敏感字段名。发送前请检查完整预览，自动脱敏可能遗漏业务敏感信息。超过 24 KiB 时先精简历史和较早事件，选中的日志不会因请求容量限制再次缩短。
- **对话**区分模型观察和可能原因。点击引用可复查来源。合规的引用不能保证推断正确，请结合实际状态验证。可导出最近一次诊断，也可在「证据」中手动保存本机记录，每个资源最多 10 份。记录保存在本机偏好设置，不参与模型请求，可在 AI 设置中清除。

### 排查容器重启、内存不足与镜像拉取失败

选中异常 Pod，在检查器点击**开始排查**。即使没有启用 AI，也可以走完整个流程。每个工作区一次保留一个排查任务。收起右栏后可以继续，切换 Context 或命名空间会清除进度。

多个容器异常时先选择故障容器。根据现象进行检查。

- **CrashLoopBackOff**。核对上次退出记录、探针和启动错误。日志页和排查面板都会尝试核对退出实例。无法核实的片段仅供参考。同一 Pod 再次重启后，需明确选择分析原快照或重新采集日志。AI 的建议可打开受支持的只读检查，证据过期后需先更新。
- **OOMKilled**。对照内存请求、限制、最近采样及修订间的限制变化。仅凭退出码 137 或重启后的用量无法判断内存泄漏。
- **ImagePullBackOff、ErrImagePull、InvalidImageName**。先核对拉取事件和镜像版本，区分仓库权限、路径、平台、证书与网络问题。**CreateContainerConfigError** 则先核查配置来源与键。这些分支不要求读取应用日志。

CrashLoopBackOff 面板将**已确认事实**、**可能原因**与**缺失证据**分开显示。来源编号 S、L、E、R 分别指向退出状态、上次日志、告警和修订。例如，上次实例报告缺少 `REDIS_URL`，同一容器的新修订又移除了对应必需引用时，面板会给出待核实的候选。请核对引用对象、键和应用要求。排障流程不会读取 Secret 值，也不会将本地关联结果自动附加到模型请求。点击**我已核实此根因**只记录本轮判断，支持撤销。更新证据或切换容器后需重新确认。

展开**故障时间线**可按时间倒序查看最近 64 条记录。集群时间来自 ReplicaSet 的创建、容器退出和关联告警。本机时间用于标记证据采集、变更回执、验证和重新计时，用户操作单独标记。ReplicaSet 可能被复用，创建时间不能证明故障起因。Markdown 复盘按轮次和时间顺序记录，时间线仅保留 AI 核对统计。

**证据核对**在本机逐条检查 AI 摘要、观察和推测。点击引用查看本次请求中的证据。核对支持退出码、终止原因、重启数、缺失变量、临近告警和修订就绪数等明确表述。复杂表述或引用不足会显示**证据不足**。例如，S1 显示退出码 1，AI 却报告 137 时会显示**存在冲突**。证据编号只在对应请求中有效。快照满 30 秒、目标变化或提交修复后，请更新证据并重新分析。**有证据支持**仍需人工判断，AI 无法确认根因或授权写入。

1. 核对故障容器、退出码、时间和事件。按需读取上次日志的末尾 100 行，采集前后核对 Pod UID 和退出记录。要交给 AI，请勾选附加日志，在底部**证据**页检查脱敏结果、模型及请求内容，再手动发送。修订快照只包含版本和就绪统计，模板差异留在本机。
2. 对有明确归属的 Deployment，比对当前修订和上一份可用修订。若启动日志提示缺少环境变量，核对对应引用及依赖是否仍可用。上一修订的就绪数不能证明历史稳定。仅在已核实日志提示缺失变量、上一修订存在匹配的必需直接引用且两版均无 envFrom 时，才可预览补回该 Secret 或 ConfigMap 键引用，检查 YAML 差异和服务端预检结果后确认。模板回滚会影响整个 Deployment，需单独确认。GitOps 管理的服务建议在配置源修复。只读模式可选择**已在其他地方处理，验证恢复**。
3. 开始验证后约每 15 秒检查一次，最多 15 分钟。目标副本全部就绪、发布完成且连续 5 分钟没有新增重启才算稳定。副本、发布或重启计数变化以及采样中断会重新计时。没有可确认的 Deployment 时，只跟踪原 Pod 的 UID。出现不同类型的受支持故障时暂停观察，选择异常副本即可继续排查。新一轮保留之前的摘要，重新采集证据，不继承日志和写入请求。
4. 可选查验匹配 Service 的就绪端点。请实际测试业务流程，记录通过、失败或未验证，并按需导出 Markdown 复盘。根因默认未确认，可在复盘中选择自己核实的原因。工具不会主动向业务发送请求。结束任务不会撤销集群变更。

### 菜单栏监控与通知

「健康」左栏显示所选 Context 和命名空间的 Pod，右栏显示整个集群的节点。Pod 就绪统计排除已成功完成和终止中的 Pod。节点关联的 Pod 仅来自所选命名空间。点击任一栏查看趋势和异常详情。缺少节点读取权限时，仍可查看有权限的 Pod。

看板优先列出最多四组异常，待处理告警排在观察中和已静音的异常之前。展开一行可查看建议的排障操作、打开详情或静音 30 分钟。同组 Pod 可切换，原目标被替换后需重新选择。在「告警」中查看全部分组和恢复记录。

- 趋势图上方的三角标记表示监控首次发现异常的时间，可能晚于实际故障发生时间。详情图中悬停标记可查看具体时间和原因，点击标记或下方说明可打开详情。相邻标记合并时，点击后可逐条查看。标记来自当前异常和本地保留的已恢复告警，采集空档不补录。
- 镜像拉取和调度失败优先查看该 Pod 的事件。确认容器发生重启时，可直接查看该容器的上次日志。遇到 OOMKilled 时，先检查内存限制和退出记录。事件和日志沿用工作台已有的读取流程，展开看板不会预取。

两栏各自显示最近成功采样时间。打开趋势后，可查看所选时段的样本数、估计覆盖时长和间断次数。覆盖时长只累计相邻连续分钟样本间的时间，间断需有前后样本佐证。零散采样时，即使间断次数为零，也可能只覆盖了很短的时间。

「节点关联」仅在异常节点上也有当前命名空间的异常 Pod 时出现。点击节点或具体副本可进入对应详情。节点详情可切换异常 Pod 和全部关联 Pod。调度位置只提供排查线索，故障原因仍需结合事件和日志确认。

告警详情的时间线记录首次发现、首次达到告警条件、静音状态变化和确认恢复。触发时间与系统通知投递状态相互独立。每次异常最多保留最近 8 条静音变化，旧记录只显示已有时间。开启历史记录后，已打开的告警在确认恢复时会显示同一次异常的恢复记录。

默认只在查看「健康」或「告警」时采集。要在收起面板后继续监控，请打开**设置 → 监控与通知**。标准模式优先复用工作台的同范围 Watch，无法监听时可回退到轮询。节能模式每两分钟检查一次。应用退出或 Mac 休眠时采集暂停。

- 异常会立即显示在看板上。持续达到规则时长后才计入告警，按控制器身份和原因合并。频繁重启按同一个 Pod 内各容器近十分钟新增的重启次数累计。断连、权限不足和资源消失均不会被当作恢复。
- 系统通知默认关闭，需启用后台监控和 macOS 通知权限。默认隐藏资源详情。可按告警组定时静音，或静音至本次异常结束。
- 本地趋势默认保留 24 小时，可缩短到 1 小时或关闭。每分钟最多保存一个汇总点。近一小时重启仅累计监控期间观察到的增量，采集中断期间不做推算。已恢复记录包含资源名、UID、原因和时间。可在「健康趋势」中清除记录，静音设置独立保留。

## 安装

LEO Deck 0.2.20 是公开测试版，适用于搭载 Apple 芯片（M 系列）且运行 macOS 26 或更新版本的 Mac。打开 DMG，将 **LEO Deck.app** 拖到**应用程序**，复制完成后从**应用程序**打开。[下载 DMG](https://github.com/leoostudio/LEODeck/releases/download/v0.2.20/LEO-Deck-0.2.20-arm64.dmg) · [发布说明和 SHA-256](https://github.com/leoostudio/LEODeck/releases/tag/v0.2.20) · [从源码构建](#构建和运行)

**首次打开受阻？** 测试版采用临时签名，未经 Apple 公证。请先确认安装包来自官方 GitHub 发布页，并核对 SHA-256。从**应用程序**尝试打开后，如果「系统设置 → 隐私与安全」出现**仍要打开**，可以在那里确认打开。[Apple 安全打开 App 指南](https://support.apple.com/zh-cn/102445)

**连接集群时无法读取配置？** 先用应用设置里的**添加文件…**重新选择 kubeconfig。如果 macOS 阻止访问配置所在的「桌面」「文稿」或「下载」，到「系统设置 → 隐私与安全 → 文件和文件夹」检查 LEO Deck 对该目录的授权，再重试。[Apple 文件访问指南](https://support.apple.com/zh-cn/guide/mac-help/mchld5a35146/mac)

Kubernetes 功能需要单独安装与集群版本兼容的 `kubectl`。[macOS 安装指南](https://kubernetes.io/docs/tasks/tools/install-kubectl-macos/) · [版本兼容规则](https://kubernetes.io/releases/version-skew-policy/#kubectl)

| 可选工具 | 用途 |
| --- | --- |
| [Helm](https://helm.sh/docs/intro/install/) | 浏览 Release、修订历史、清单和 values。 |
| [AWS CLI](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) | 发现 AWS Profile 和使用 AWS SSO 登录。如果 EKS kubeconfig 调用 `aws` 进行认证，也需要安装它。 |
| [Docker CLI](https://docs.docker.com/desktop/setup/install/mac-install/) | 在 Docker 引擎运行时查看本地容器。 |
| [k9s](https://k9scli.io/topics/install/) | 在终端打开所选的上下文和命名空间。 |

应用会从进程的 `PATH` 以及 `/opt/homebrew/bin`、`/usr/local/bin` 等常见位置查找工具。可在**设置 → 集群连接**中指定 `kubectl` 路径和管理 kubeconfig 文件。

## 连接 Kubernetes 集群

1. 按 `⌘,` 打开设置，进入**集群连接**。点按**添加文件…**并选择 kubeconfig 文件，或添加、粘贴路径。拖动列表项调整加载顺序，再点按**保存并重新检测**。列表为空时，应用读取进程继承的 `KUBECONFIG`，默认路径为 `~/.kube/config`。如果 Context 需要信任确认，请先在**集群连接**中核对列出的配置来源与凭据插件，再允许连接。凭据插件可以执行本地命令。
2. 在工作台工具栏选择 **Context** 和 **Namespace**，然后打开 **Pods** 等资源列表。
3. 在**设置 → 环境**中点选 Context 卡片，可设置其显示名称、颜色、图标、命名空间别名，以及新工作台的默认命名空间，点按「保存环境」后应用。开启**此 Context 只读**可限制 LEO Deck 内的操作，并停止应用对该目标的端口转发。集群仍根据当前凭据执行 Kubernetes 权限检查。也可以从工具栏的 **Context** 或 **Namespace** 菜单打开此设置。

如果**集群连接**中有未保存的修改，切换设置页或关闭设置窗口时，可以选择**保存并重新检测**、**放弃修改**或**继续编辑**。

### 筛选和操作资源

- 宽窗口可通过侧栏顶部按钮收起或显示资源名称，窗口缩窄时自动切换为图标。
- 按 `⌘K` 查找 Pods、Deployments 或 Services。选择已配置的命名空间时，仅检索当前环境中列出的范围。完全匹配的结果排在前面。同名资源有多项时，核对资源类型和命名空间，再按回车确认。
- **全部状态**只重置状态按钮。**清除全部筛选**同时移除名称、标签和**仅异常**等条件。如果筛选隐藏了选中的资源，可以点选其他行，或在搜索框按回车查看首个匹配项。
- 在 Deployment 的**副本状态**中，点按**明细**可查看就绪、可用和已更新的副本数。滚动更新期间或副本数未达目标时，这些数字会自动显示。
- 批量操作默认只处理可见且匹配的标记。需要扩大本次范围时，选择**同时纳入隐藏标记…**。仅用于分组的父 CronJob 不参与操作。手动触发 Job 后若显示**等待核实**，先核对原 Job，避免重复创建。
- 拖动桌面 YAML 编辑窗口右下角可调整宽度和高度。合并冲突和对照 YAML 时，可拖动两栏之间的分隔线调整栏宽。
- 在 YAML 编辑器中按 `⌘F` 查找或替换，按 `Tab` 和 `Shift Tab` 调整缩进。工具栏上下箭头可在修改行之间跳转。普通资源按 `⌘Return` 预览，服务端会先试运行补丁。如果试运行结果丢失或改写了要提交的值，应用会阻止保存。可切换字段差异、完整 YAML 和 JSON Patch，确认后才提交。
- 遇到版本冲突时，点按**重新读取并核对**。应用会在最新版本上合并互不冲突的字段。逐项选择**采用本地**或**采用集群**，点按**应用选择**后可以继续编辑，再次预览后保存。合并时可在左侧查看首次草稿。资源被同名替换后，旧草稿不能直接提交。
- 完整编辑 ConfigMap 或 Secret 遇到冲突时，点按**重新读取并合并**，按键处理差异。Secret 值默认隐藏。草稿只保留在当前编辑会话中。若保存结果待确认，请先重新读取，核对实际改动后再决定是否提交。
- 合并后，若草稿会覆盖集群改动，需要在预览中勾选确认。再次冲突时，请重新核对并确认。快速编辑或删除单个配置键时，重新读取发现该键的值已变化，也会要求确认。

### AWS 认证

打开**设置 → AWS 认证**并开启集成，即可配置 AWS CLI 路径、刷新本机 Profile，以及选择集成默认 Profile。应用会识别 kubeconfig 使用 `aws eks get-token` 的 context。如果使用自定义 AWS 凭据脚本，可选中对应 context 并手动启用集成。

kubeconfig 固定的 Profile 优先。其余 AWS context 可单独指定 Profile、继承集成默认值，或使用本机凭据链。SSO 按钮会复制对应 Profile 的登录命令并打开首选终端，粘贴即可登录。已有安装保留原有认证行为和已保存的 Profile。新安装默认关闭 AWS 认证。

### 常见问题

- **找不到上下文。** 使用相同的 kubeconfig 运行 `kubectl config get-contexts`。如果 `KUBECONFIG` 仅在终端里设置，请在应用设置中直接填写文件路径。
- **资源加载失败。** 替换占位符后，在终端运行 `kubectl --context '<context>' --namespace '<namespace>' get pods`，验证相同的上下文和命名空间。如果 kubeconfig 使用 AWS SSO 认证，请检查对应 Profile 的登录会话是否有效。

## 终端集成

按 `⌘⇧T`，或从**显示 → 打开本地终端**启动工作台内的 zsh 会话。会话会跟随当前 Context 和选定的具体命名空间。Context 处于只读模式或工作台正在浏览所有命名空间时，会话会暂停 Kubernetes 连接。

终端粘贴多行文本时会先显示预览，可去掉末尾换行再粘贴。超过 64 KiB 的内容会整段拒绝。终端获得焦点时，Control 组合键优先发送到终端。

请在 LEO Deck 运行期间执行应用生成的 Kubernetes 命令。命令使用生成时对应 Context 的配置快照。

如果希望新开的 zsh 会话加载所选 Kubernetes 环境，请在**设置 → 终端**中复制设置命令并运行一次。LEO Deck 运行期间，新终端会加载已审核的 kubeconfig 副本。选中 AWS Context 时，还会加载对应的认证设置。命令会在 `.zshrc` 中加入一行，用于加载应用管理的 `environment.zsh`。删除这一行即可停用集成。

应用偏好设置、终端集成文件和保存的资源快照位于 `~/Library/Application Support/Superloo Workbench/`。

## 应用更新

从 **LEO Deck → 检查更新…** 可手动检查。应用运行期间默认每天通过 GitHub 检查一次，可在**设置 → 通用 → 更新**中更改自动检查设置，或选择接收测试版提醒。发现更新后，可打开对应发布页面自行下载和安装。

在同一处选择**连接 GitHub**，按提示在浏览器中完成设备授权，即可使用 GitHub 账号的 API 配额检查更新。令牌保存在 macOS 钥匙串中。断开连接会删除本机令牌并恢复匿名检查。如需撤销 GitHub 侧的授权，可前往 [GitHub 已授权应用](https://github.com/settings/applications)。

## 构建和运行

请使用包含 macOS 26 或更新 SDK 的完整 Xcode。应用采用 SwiftUI 和 AppKit，无第三方 Swift 包依赖。

在 Xcode 中打开 `LEODeck.xcodeproj` 并运行共享 scheme `LEODeck`，也可以在仓库根目录执行以下命令。

```sh
xcodebuild -project LEODeck.xcodeproj -scheme LEODeck \
  -configuration Debug -destination 'platform=macOS' \
  -derivedDataPath .build/Debug build
open '.build/Debug/Build/Products/Debug/LEO Deck.app'
```

Xcode 项目默认使用 LEO Deck 的公开 GitHub OAuth Client ID。若使用自己已启用 **Device Flow** 的 OAuth App，可向 `xcodebuild` 传入 `LEODECK_GITHUB_OAUTH_CLIENT_ID=<client-id>`，或在运行 `scripts/package-arm64.command` 时设置同名环境变量。将该值设为空可构建仅支持匿名检查的版本。[GitHub OAuth App 设置说明](https://docs.github.com/en/apps/oauth-apps/building-oauth-apps/creating-an-oauth-app)

## 测试和打包

### 冒烟测试

```sh
./scripts/test-maintenance.command
```

测试需要 Xcode 和可从 `PATH` 找到的 Python 3。测试夹具模拟 `kubectl` 和 Helm，覆盖资源操作、故障排查等应用逻辑，无需真实集群或凭据。推送到 `main` 或发起以 `main` 为目标的拉取请求时，[GitHub Actions](.github/workflows/ci.yml) 会执行 Debug 构建和冒烟测试。

如需单独验证真实 Codex，运行 `LEODECK_TEST_REAL_CODEX="$(command -v codex)" ./scripts/test-maintenance.command`。仅在明确指定本机已登录的官方 CLI 路径时使用。该模式会消耗模型额度，发送一次模拟接入测试和三次模拟故障诊断，设置写入临时目录，不使用真实集群数据。常规回归不会调用真实模型。

运行 `LEODECK_TEST_CODEX_HTTPS=1 ./scripts/test-maintenance.command` 可额外验证 Codex 模型请求沙箱内的 DNS 和 HTTPS。测试夹具向 `https://chatgpt.com/robots.txt` 发送匿名 HEAD 请求，需要网络和 macOS 的 `sandbox-exec`。常规冒烟测试在本机检查 DNS socket 的权限范围。

如需在没有 AWS CLI 的环境中验证真实集群，用已就绪的临时 kind 集群运行 `LEODECK_TEST_KIND_KUBECONFIG=/path/to/cluster.kubeconfig ./scripts/test-maintenance.command`。测试会检查 context 发现、资源列表、日志、端口转发和内置终端。

### 原生桌面测试

在已登录的 macOS 桌面会话中运行 `./scripts/test-desktop-ui.command`。脚本构建独立测试应用，并使用离线夹具在简体中文和英文下操作窄窗口工作台与编辑对话框。[桌面测试覆盖范围与手动检查](Tests/Manual/DesktopGUI.md)

### Kubernetes 端到端测试

需要 macOS 26 或更新版本、Xcode、Python 3、正在运行的本地 Docker 引擎，以及兼容 Kubernetes 1.34 的 `kubectl`。在仓库根目录运行以下命令。

```bash
./scripts/test-kind-e2e.command
```

要单独验证 CrashLoopBackOff，运行 `./scripts/test-kind-e2e.command --crashloop`。脚本在临时集群移除合成配置引用，复现真实崩溃，再通过工作区的预检、补丁和回读流程恢复引用。受限账号仅在验证拒绝写入后获得指定 Deployment 的 patch 权限。测试使用实际五分钟的稳定窗口，由测试程序通过 API Server 代理访问临时 HTTP 服务，核对新副本和复盘结果。运行结束后清理测试集群和专用凭据。测试还会将实际预览交给本地模拟模型，检查错误退出码、缺失证据、提交后失效和时间线脱敏，全程不调用外部模型。

脚本下载并校验固定版本的 kind，创建 Kubernetes 1.34 集群和两个测试命名空间，然后用受限服务账号验证权限撤销与恢复、使用选中连接新增和修改 Secret、Pod 日志重连和上一实例日志，以及 CronJob 暂停、手动触发和恢复。脚本退出时会删除集群和专用 kubeconfig。

也可以打开 GitHub 的 [Kubernetes end-to-end tests](https://github.com/leoostudio/LEODeck/actions/workflows/kind-e2e.yml)，选择 **Run workflow** 手动运行。运行摘要会列出通过的测试，并确认集群节点和临时 kubeconfig 已清理。

### Apple 芯片 DMG

首次打包时，用 Python 3.9 或更新版本安装 `dmgbuild` 到项目的本地虚拟环境。

```sh
python3 -m venv .build/dmg-tools
.build/dmg-tools/bin/python -m pip install dmgbuild==1.6.5
./scripts/package-arm64.command
```

脚本会构建 `arm64` Release 应用、校验架构和临时签名，并在 `.build/Distribution` 生成 DMG 和 `-preview.png` 安装窗口预览。可用 `LEODECK_DMG_OUTPUT_DIR` 指定输出目录。面向公众分发的安装包应进行 Developer ID 签名和 Apple 公证。

## 项目结构

[开发者指南](CONTRIBUTING.md#source-map)列出了各功能目录，以及资源读取、实时监视和写入操作的代码入口。

| 路径 | 内容 |
| --- | --- |
| [`Sources/App`](Sources/App) | 应用生命周期、菜单和更新检查 |
| [`Sources/Desktop`](Sources/Desktop) · [`Sources/MenuBar`](Sources/MenuBar) | 桌面工作台、设置和菜单栏界面 |
| [`Sources/Kubernetes`](Sources/Kubernetes) · [`Sources/Shared`](Sources/Shared) | Kubernetes 操作、命令执行和共享模型 |
| [`Sources/Resources`](Sources/Resources) | 应用资源和英文翻译 |
| [`Tests`](Tests) · [`scripts`](scripts) | 冒烟测试、测试夹具和打包脚本 |

## 社区与许可

LEO Deck 由 LEOStudio 维护，采用 Apache-2.0 许可。[LEOStudio](https://github.com/leoostudio) · [许可证](LICENSE) · [贡献指南](CONTRIBUTING.md) · [行为准则](CODE_OF_CONDUCT.md) · [安全报告流程](SECURITY.md)
