struct DesktopPodTroubleshooting {
    enum Issue: Equatable {
        case restartLoop, memory, imagePull, scheduling, containerConfiguration
        case readinessProbe, livenessProbe, startupProbe, notReady, pending, terminating, failed, other
    }

    enum Check: Equatable {
        case events, containers(String), previousLog(String)
    }

    let issue: Issue
    let check: Check

    init?(pod: PodResult, nodeAssigned: Bool, recentWarning: DesktopResourceRow?) {
        guard pod.presentationStatus.needsAttention else { return nil }
        let phase = pod.health?.phase ?? pod.phase
        let blocker = pod.containers.first { $0.name == pod.health?.blockingContainer }
        let reason = blocker?.health?.reason ?? pod.presentationStatus.title

        let memoryFailure = reason == "OOMKilled" || (reason == "CrashLoopBackOff" && blocker?.terminationReason == "OOMKilled")
        let terminatedFromMemoryPressure = phase == "Failed" ? pod.containers.first {
            $0.health?.participatesInReadiness == true && $0.health?.reason == "OOMKilled"
        } : nil
        if let container = (memoryFailure ? blocker : nil) ?? terminatedFromMemoryPressure {
            issue = .memory
            check = .containers(container.name)
            return
        }

        switch reason {
        case "ErrImagePull", "ImagePullBackOff", "InvalidImageName": issue = .imagePull
        case "CreateContainerConfigError": issue = .containerConfiguration
        case "CrashLoopBackOff":
            issue = .restartLoop
            check = blocker.flatMap { $0.restarts > 0 ? .previousLog($0.name) : nil } ?? .events
            return
        default:
            switch phase {
            case "Pending" where !nodeAssigned && (pod.schedulingBlocked || recentWarning?.name == "FailedScheduling"):
                issue = .scheduling
            case "Pending": issue = .pending
            case "Running": issue = Self.probeFailure(recentWarning) ?? .notReady
            case "Terminating": issue = .terminating
            case "Failed": issue = .failed
            default: issue = .other
            }
        }
        check = .events
    }

    private static func probeFailure(_ warning: DesktopResourceRow?) -> Issue? {
        guard warning?.name == "Unhealthy", let message = warning?.eventDetail?.message.lowercased() else { return nil }
        if message.hasPrefix("readiness probe failed") { return .readinessProbe }
        if message.hasPrefix("liveness probe failed") { return .livenessProbe }
        if message.hasPrefix("startup probe failed") { return .startupProbe }
        return nil
    }

    var instructions: (meaning: String, firstCheck: String, recovery: String) {
        let content: (StudioMessage, StudioMessage, StudioMessage) = switch issue {
        case .restartLoop:
            ("容器反复退出，Kubernetes 正在延长每次重试的间隔。",
             "先检查最近的重启事件和容器退出记录。需要更多上下文时，在 Pod 列表双击该行，再切到上次日志。",
             "刷新后确认容器已就绪，再观察一段时间，确认重启次数没有继续增加。")
        case .memory:
            ("Kubernetes 记录了容器因内存不足被终止（OOMKilled）。",
             "先看相应容器的内存限制和退出记录。有内存指标时，再看看用量是否接近限制。",
             "确认容器恢复就绪，并观察重启次数和退出记录，确认没有再次因内存不足退出。")
        case .imagePull:
            ("Kubernetes 无法下载容器镜像，容器还无法启动。",
             "先看事件里的下载错误，再按提示核对镜像地址、标签或镜像仓库访问权限。",
             "刷新后确认镜像拉取错误已消失，容器已启动并就绪。")
        case .scheduling:
            ("Kubernetes 暂时找不到符合条件的节点来运行这个 Pod。",
             "先看 FailedScheduling 事件，了解是否缺少 CPU、内存，或有节点条件不匹配。",
             "刷新后确认「运行位置」出现节点，再确认容器启动并就绪。")
        case .containerConfiguration:
            ("Kubernetes 无法用当前配置创建容器。",
             "先看事件。它通常会指出缺少哪个 ConfigMap、Secret 或配置键。",
             "刷新后确认配置错误已消失，容器已启动并就绪。")
        case .readinessProbe:
            ("就绪检查失败了。容器可能仍在运行，但 Pod 暂时还不能接收正常服务流量。",
             "先看事件里的检查地址、端口或超时信息，再对照同时段的容器日志。",
             "刷新后确认 Pod 已就绪。如果它是 Service 的后端，再确认端点已就绪。")
        case .livenessProbe:
            ("Kubernetes 的存活检查失败了。连续失败可能导致容器重启。",
             "先看事件里的检查失败原因，再用容器日志核对应用是否卡住或响应超时。",
             "确认容器已就绪，并观察存活检查错误和重启次数是否停止增加。")
        case .startupProbe:
            ("应用需要通过启动检查，Kubernetes 才会开始其他探针检查。当前启动检查失败了。",
             "先看事件里的检查失败原因，再看应用启动日志，确认应用是否已开始监听。",
             "确认容器完成启动并就绪，再观察是否仍有启动检查失败或反复重启。")
        case .notReady:
            ("Pod 里的容器可能已经运行，当前整个 Pod 仍未就绪。",
             "先看事件有没有就绪检查失败，再在「资源需求与容器」中确认哪个容器还未就绪。",
             "刷新后确认 Pod 已就绪。如果它是 Service 的后端，再确认端点已就绪。")
        case .pending:
            ("Pod 还在等待启动，可能正在分配节点、下载镜像或准备存储。",
             "先看事件里卡在哪一步。如果事件不可读，查看本页的节点和 Pod 条件。",
             "刷新后确认 Pod 已分配节点，容器已启动并就绪。")
        case .terminating:
            ("Kubernetes 正在结束这个 Pod，应用可能仍在处理退出。",
             "先看事件有没有退出或卸载存储失败，再核对所属工作负载是否在替换 Pod。",
             "确认旧 Pod 已移除。如果工作负载应继续提供服务，再确认替换 Pod 已就绪。")
        case .failed:
            ("这个 Pod 已经运行失败。事件和退出记录可以帮助判断失败原因。",
             "先看事件，再打开容器详情查看退出原因和退出码。",
             "如果工作负载创建了替换 Pod，确认它已就绪。一次性任务则应确认新一轮执行成功。")
        case .other:
            ("Pod 状态需要检查，现有信息还不足以定位原因。",
             "先对照事件和容器状态，找到最早出现异常的步骤。",
             "刷新后确认异常状态消失，并核对工作负载是否已恢复就绪或完成。")
        }
        return (studioText(content.0), studioText(content.1), studioText(content.2))
    }
}
