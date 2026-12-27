import AppKit
import SwiftUI

extension DesktopInspector {
    private var batchDisplayTime: DesktopBatchDisplayTime {
        .init(timeZone: workbench.batchDisplayTimeZone(for: connection), locale: locale)
    }

    var batchHeader: some View {
        let kind = row.reference.kind
        let cron = kind == .cronjobs
        let tint = cron ? palette.configuration : palette.reference
        let scope = [cron ? "CronJob" : "Job", row.namespace, connection.context.name].joined(separator: " / ")
        return VStack(alignment: .leading, spacing: 10) {
            workloadHeading(symbol: cron ? "calendar" : "checklist", tint: tint, scope: scope) { resourceActions }
            if let timing = row.cronTiming {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) { cronScheduleControls }.fixedSize()
                    VStack(alignment: .leading, spacing: 6) { cronScheduleControls }
                }
                Text(timing.cadenceDescription(language: .preference))
                    .font(.callout).foregroundStyle(palette.muted).textSelection(.enabled)
                if workspace.panes.compactResourceLayout || !isListSelection {
                    DesktopBatchTimeZonePicker(workbench: workbench, connection: connection)
                        .id(connection.environmentScope)
                }
                cronTimeSummary(timing)
            } else if let job = row.jobRun {
                headerStatus
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 82), alignment: .topLeading)], spacing: 6) {
                    jobMetric("完成数", value: job.completion, status: .succeeded)
                    jobMetric("活动 Pod", value: (job.active ?? 0).formatted(), status: .running)
                    jobMetric("失败 Pod", value: (job.failed ?? 0).formatted(), status: .failed)
                }
            }
        }
        .controlSize(.small)
        .accessibilityIdentifier("desktopBatchInspectorHeader")
        #if DESKTOP_GUI_REGRESSION
        .background { DesktopGUIRegression.probe(.batchHeader) }
        #endif
    }

    @ViewBuilder private var cronScheduleControls: some View {
        DesktopCronScheduleSwitch(workspace: workspace, row: row, connection: connection)
        let action = ResourceMutation.configureCronSchedule
        let blocked = workspace.cronScheduleChangeBlock(for: row, in: connection)
        Button { workspace.presentResourceMutation(action, for: row) } label: {
            Label(action.title + "…", systemImage: action.icon)
        }
        .buttonStyle(InspectorActionStyle())
        .disabled(blocked != nil)
        .help(blocked ?? action.title)
        .accessibilityIdentifier("desktopCronConfigureCadence")
        if isListSelection {
            Button { workspace.presentResourceMutation(.triggerCronJob, for: row) } label: {
                Label(studioText("立即执行…"), systemImage: ResourceMutation.triggerCronJob.icon)
            }
            .buttonStyle(InspectorActionStyle())
            .disabled(workspace.readOnly || row.reference.uid == nil || workspace.dialogs.resourceMutation != nil)
            .accessibilityIdentifier("desktopCronJobRunNow")
        }
    }

    private func cronTimeSummary(_ timing: DesktopCronJobTiming) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 146), alignment: .topLeading)], spacing: 6) {
            DesktopCronNextTime(timing: timing, time: batchDisplayTime, compact: false,
                               unverified: workspace.unverifiedCronSchedules.contains(row.reference))
            DesktopCronRecentTime(latest: cronHistory?.latest(for: timing), time: batchDisplayTime,
                                  compact: false, issue: cronHistoryIssue)
                .accessibilityIdentifier("desktopCronJobLastStart")
        }
    }

    private enum BatchAnchor: Hashable { case parameters, relations, events, raw }

    var batchOverview: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let timing = row.cronTiming {
                        if case .job(let latest) = cronHistory?.latest(for: timing), latest.batchStatus != .succeeded {
                            if latest.batchStatus == .failed || latest.jobRun?.failureTarget == true {
                                batchFailure(latest, latestRun: true)
                            } else {
                                cronRunLink(latest)
                            }
                        }
                        workloadSection(.parameters, title: "调度设置", symbol: "calendar") { cronSettings(timing) }
                            .id(BatchAnchor.parameters)
                        if workspace.shows(.aiAssistant) {
                            TimelineView(.periodic(from: .now, by: 15)) { context in
                                DesktopLocalGuide(label: studioText("核对调度窗口"),
                                                  lines: row.batchWindow(at: context.date, runs: cronHistory?.runs))
                            }
                        }
                        DesktopCronLogTracking(archive: workbench.batchLogArchive, cron: row.reference, connection: connection)
                        if case .cronJob(let schedule) = row.workloadDetails { cronRetention(schedule) }
                        workloadSection(.history, title: "执行记录", symbol: "clock.arrow.circlepath") { cronRuns }
                            .id(BatchAnchor.relations)
                            .accessibilityIdentifier("desktopBatchRunHistory")
                    } else if let job = row.jobRun {
                        if row.batchStatus == .failed || (row.batchStatus != .succeeded && job.failureTarget) {
                            batchFailure(row, latestRun: false)
                        }
                        jobExecutionTime(job)
                        workloadSection(.relations, title: "关联 Pods", symbol: "shippingbox") { batchPodLinks }
                            .id(BatchAnchor.relations)
                            .accessibilityIdentifier("desktopBatchPods")
                        workloadSection(.parameters, title: "来源及配置", symbol: "point.3.connected.trianglepath.dotted") {
                            field(studioText("来源"), row.jobSource)
                            if let comparison = workspace.jobComparison(for: row) {
                                DesktopJobHistoryView(comparison: comparison)
                            }
                            if let owner = row.owner {
                                resourceLink(studioText(owner.kind == .cronjobs ? "上级 CronJob" : "上级资源"), target: owner)
                            }
                            if let images = nonemptyList(job.images) { field(studioText("容器镜像"), images) }
                        }
                        .id(BatchAnchor.parameters)
                    }
                    batchTroubleshooting
                    batchEvents.id(BatchAnchor.events)
                    if !row.labels.isEmpty || !row.annotations.isEmpty {
                        workloadSection(.metadata, title: "标签与注解", symbol: "tag") {
                            metadataFields("Labels", row.labels)
                            metadataFields("Annotations", row.annotations)
                        }
                    }
                    batchRawOutput.id(BatchAnchor.raw)
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background { workloadScrollTracker(contentReady: request.usesBatchRuns
                    ? cronHistory != nil || cronHistoryIssue != nil : matchesLoadedRequest) }
            }
            .accessibilityIdentifier("desktopBatchInspectorDetails")
            .onChange(of: workloadState.output) { _, format in
                if workloadState.openSections.contains(.raw) {
                    workspace.aiFocus.focusOutput(format, in: row.reference)
                }
            }
            .onChange(of: workspace.aiFocus.jump, initial: true) { _, jump in
                guard let jump, jump.source == row.reference else { return }
                if jump.section == .summary {
                    workspace.aiFocus.jump = nil
                    workspace.aiFocus.focusOutput(nil, in: row.reference)
                    workloadState.openSections.remove(.raw)
                    proxy.scrollTo(BatchAnchor.parameters, anchor: .top)
                    return
                }
                guard jump.section == .schedule || jump.section == .jobSource else { return }
                workspace.aiFocus.jump = nil
                workloadState.openSections.insert(.parameters)
                proxy.scrollTo(BatchAnchor.parameters, anchor: .top)
            }
            .onChange(of: workspace.inspectorTab, initial: true) { _, target in
                switch target {
                case .events:
                    workspace.aiFocus.focus(.events, in: row.reference)
                    workloadState.openSections.insert(.events)
                    proxy.scrollTo(BatchAnchor.events, anchor: .top)
                case .relations:
                    workspace.aiFocus.focus(.references, in: row.reference)
                    workloadState.openSections.insert(row.reference.kind == .cronjobs ? .history : .relations)
                    proxy.scrollTo(BatchAnchor.relations, anchor: .top)
                case .yaml, .describe:
                    workspace.aiFocus.focusOutput(target, in: row.reference)
                    workloadState.output = target
                    workloadState.openSections.insert(.raw)
                    proxy.scrollTo(BatchAnchor.raw, anchor: .top)
                default: return
                }
                workspace.inspectorTab = .overview
            }
        }
    }

    private func cronSettings(_ timing: DesktopCronJobTiming) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            if !timing.expression.isEmpty { field(studioText("调度表达式"), timing.expression).monospaced() }
            field(studioText("调度时区"), timing.timeZoneName ?? studioText("控制器本地时区"))
            if case .cronJob(let schedule) = row.workloadDetails {
                field(studioText("运行中 Job"), (schedule.active ?? 0).formatted()).monospacedDigit()
                field(studioText("并发策略"), schedule.concurrencyPolicy ?? "Allow")
                field(studioText("允许延迟启动"), schedule.startingDeadline.map { studioText("\($0.formatted()) 秒") }
                      ?? studioText("未设置"))
                if let successful = schedule.lastSuccessful {
                    field(studioText("最近一次成功"), batchDisplayTime.full(successful)).monospacedDigit()
                }
            }
            if let scheduled = timing.lastScheduled {
                field(studioText("最近一次调度"), batchDisplayTime.full(scheduled))
                    .monospacedDigit().accessibilityIdentifier("desktopCronJobLastSchedule")
            }
        }
    }

    private func cronRetention(_ schedule: DesktopWorkloadDetails.Schedule) -> some View {
        let history = cronHistory
        return VStack(alignment: .leading, spacing: 7) {
            sectionTitle(studioText("历史保留"), symbol: "archivebox")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128), alignment: .topLeading)], spacing: 7) {
                retentionCard(.succeeded, count: history?.succeededCount, limit: schedule.successfulHistoryLimit)
                retentionCard(.failed, count: history?.failedCount, limit: schedule.failedHistoryLimit)
            }
            if let ttl = schedule.historyTTL {
                Text(studioText("模板设置了完成后 \(ttl.formatted()) 秒清理，实际保留数量可能低于上限。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("desktopCronHistoryRetention")
    }

    private func retentionCard(_ status: DesktopBatchStatus, count: Int?, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(status.title, systemImage: status.symbol).font(.caption.weight(.medium))
                .foregroundStyle(status.color(palette))
            Text(count.map { studioText("\($0.formatted()) 条可见") }
                 ?? studioText(cronHistoryIssue == nil ? "正在读取…" : "数量不可用"))
                .font(.callout.weight(.semibold)).monospacedDigit()
            Text(limit == 0 ? studioText("上限 0 · 不保留") : studioText("上限 \(limit.formatted()) 条"))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(8)
        .background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("desktopCronRetention-" + status.rawValue)
    }

    private var cronHistory: DesktopResourceRelations.CronJobRunHistory? {
        if request.usesBatchRuns { return workspace.batchRunHistory(for: row.reference, in: connection) }
        guard let content = activeContent, !content.isPreview, content.request.lastCronSchedule == row.cronTiming?.lastScheduled else {
            return nil
        }
        return content.cronJobRunHistory
    }

    private var cronHistoryIssue: String? {
        request.usesBatchRuns ? workspace.batchJobHistoryIssue : activeContent?.error
    }

    @ViewBuilder private var cronRuns: some View {
        if let history = cronHistory {
            if history.runs.isEmpty { Text(studioText("暂无保留的执行记录")).foregroundStyle(.secondary) }
            ForEach(history.runs) { cronRunLink($0) }
        } else if let issue = cronHistoryIssue {
            errorLabel(issue)
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small)
        }
        DesktopCronArchivedRuns(archive: workbench.batchLogArchive, cron: row.reference, connection: connection,
                                liveUIDs: Set(cronHistory?.runs.compactMap(\.reference.uid) ?? [])) { batchArchiveRun = $0 }
    }

    private func openCronRun(_ run: DesktopResourceRow, events: Bool = false) {
        workspace.inspectRelation(run.reference, from: row.reference, in: connection)
        if events && workspace.relationInspection?.target == run.reference {
            workspace.inspectorTab = .events
        }
    }

    private func cronRunLink(_ run: DesktopResourceRow) -> some View {
        let started = run.jobRun?.started
        let time = started ?? DesktopCronJobTiming.timestamp(run.created)
        let detail = time.map { (started == nil ? studioText("创建于") + " " : "") + batchDisplayTime.full($0) }
        return Button { openCronRun(run) } label: {
            HStack(spacing: 8) {
                if let status = run.batchStatus { DesktopBatchStatusGlyph(status: status, showsTitle: true) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(run.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    Text([run.jobSource, detail].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 3)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(palette.reference)
                    .accessibilityHidden(true)
            }
            .padding(8).background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(run.name)
        .accessibilityIdentifier("desktopBatchRun-" + run.id)
    }

    private func batchFailure(_ run: DesktopResourceRow, latestRun: Bool) -> some View {
        let failed = run.batchStatus == .failed
        let tint = failed ? palette.critical : palette.warning
        let title: StudioMessage = failed ? (latestRun ? "最近执行失败" : "Job 失败") : "失败收尾中"
        let reason = run.jobRun?.failureReason
        let message = run.jobRun?.failureMessage
        return VStack(alignment: .leading, spacing: 6) {
            Label(studioText(title), systemImage: failed ? "xmark.octagon" : "exclamationmark.triangle")
                .font(.callout.weight(.semibold)).foregroundStyle(tint)
            if latestRun {
                Text(run.name).font(.callout.weight(.medium)).textSelection(.enabled)
            }
            if let guidance = DesktopBatchTroubleshooting.job(reason: reason, message: message) { batchGuidance(guidance) }
            if let reason, !reason.isEmpty { Text(reason).font(.callout.monospaced()).textSelection(.enabled) }
            if let message, !message.isEmpty { Text(message).font(.callout).textSelection(.enabled) }
            if reason?.isEmpty != false && message?.isEmpty != false {
                Text(studioText("控制器未提供失败原因")).font(.callout).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { batchFailureActions(run, latestRun: latestRun) }.fixedSize()
                VStack(alignment: .leading, spacing: 5) { batchFailureActions(run, latestRun: latestRun) }
            }
            .buttonStyle(.link)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
        .background(tint.opacity(0.12), in: .rect(cornerRadius: 8))
        .accessibilityIdentifier(latestRun ? "desktopCronLatestJobFailure" : "desktopBatchJobFailure")
    }

    private var batchTroubleshooting: some View {
        let cron = row.reference.kind == .cronjobs
        let topics = cron ? DesktopBatchTroubleshooting.scheduleTopics : DesktopBatchTroubleshooting.jobTopics
        return workloadSection(.troubleshooting, title: cron ? "调度排查" : "执行失败排查", symbol: "wrench.and.screwdriver") {
            ForEach(topics, id: \.self) { topic in
                batchGuidance(topic)
            }
            Button(studioText(cron ? "查看 CronJob 事件" : "查看 Job 事件")) { workspace.inspectorTab = .events }
                .buttonStyle(.link)
        }
        .accessibilityIdentifier("desktopBatchTroubleshooting")
    }

    func batchGuidance(_ topic: DesktopBatchTroubleshooting) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(studioText(topic.title)).font(.caption.weight(.semibold))
            VStack(alignment: .leading, spacing: 3) {
                Text(studioText(topic.resolution))
                if let prevention = topic.prevention { Text(studioText(prevention)) }
            }
            .foregroundStyle(.secondary)
        }
        .font(.caption).fixedSize(horizontal: false, vertical: true)
        .accessibilityIdentifier(topic == .clusterAlreadyExists ? "desktopBatchClusterAlreadyExists" : "desktopBatchGuidance")
    }

    @ViewBuilder private func batchFailureActions(_ run: DesktopResourceRow, latestRun: Bool) -> some View {
        if latestRun {
            Button(studioText("查看 Job")) { openCronRun(run) }
            Button(studioText("查看该 Job 的事件")) { openCronRun(run, events: true) }
        } else {
            Button(studioText("查看事件")) { workspace.inspectorTab = .events }
            Button(studioText("关联 Pods")) { workspace.inspectorTab = .relations }
        }
    }

    @ViewBuilder private var batchPodLinks: some View {
        DesktopBatchJobArchiveLink(archive: workbench.batchLogArchive, job: row.reference, connection: connection) {
            batchArchiveRun = $0
        }
        if let content = activeContent, content.request.jobPods {
            if let issue = content.jobPodsError { errorLabel(issue) }
            else if content.jobPods.isEmpty { emptyInventory("暂无关联 Pod", preview: content.isPreview) }
            ForEach(content.jobPods) { pod in
                Button { workspace.inspectRelation(pod.reference, from: row.reference, in: connection) } label: {
                    HStack(spacing: 8) {
                        Text(pod.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        StudioStatusLabel(pod.presentationStatus)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(palette.reference)
                    }
                    .padding(8).background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(pod.name)
                .accessibilityIdentifier("desktopBatchPod-" + pod.id)
            }
        } else {
            ProgressView(studioText("正在读取…")).controlSize(.small)
        }
    }

    private var batchEvents: some View {
        @Bindable var state = workloadState
        return workloadSection(.events, title: row.reference.kind == .cronjobs ? "CronJob 事件" : "Job 事件",
                               symbol: "clock.arrow.circlepath") {
            inlineEventTimeline(warningsOnly: $state.warningsOnly, expandedEvents: $state.expandedEvents)
        }
    }

    private var batchRawOutput: some View {
        @Bindable var state = workloadState
        return workloadSection(.raw, title: "原始输出", symbol: "doc.text") {
            formatPicker(tabs: [.yaml, .describe], selection: $state.output, identifier: "desktopInspectorOutputFormat")
            if state.openSections.contains(.raw) {
                rawOutput(state.output)
                    .frame(height: 280, alignment: .topLeading)
            }
        }
    }

    private func jobDuration(_ job: DesktopWorkloadDetails.JobRun) -> String? {
        guard let start = job.started, let finish = job.finished, finish >= start else { return nil }
        return Duration.seconds(finish.timeIntervalSince(start))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated).locale(locale))
    }

    func jobExecutionTime(_ job: DesktopWorkloadDetails.JobRun) -> some View {
        workloadFacts(studioText("执行时间"), symbol: "clock", fields: [
            (studioText("开始时间"), job.started.map(batchDisplayTime.full) ?? studioText("启动时间未记录")),
            (studioText("完成时间"), job.finished.map(batchDisplayTime.full) ?? "—"),
            (studioText("持续时间"), jobDuration(job) ?? "—")
        ])
    }

    private func jobMetric(_ label: String, value: String, status: DesktopBatchStatus) -> some View {
        let tint = status == .failed ? palette.warning : status.color(palette)
        return VStack(alignment: .leading, spacing: 4) {
            Label(StudioTranslations.lookup(label), systemImage: status == .failed ? "exclamationmark.triangle" : status.symbol)
                .font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout.weight(.semibold)).monospacedDigit().foregroundStyle(tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(7)
        .background(.quaternary.opacity(0.40), in: .rect(cornerRadius: 7))
        .accessibilityElement(children: .combine)
    }
}
