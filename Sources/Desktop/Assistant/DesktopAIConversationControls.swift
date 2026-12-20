import Combine
import SwiftUI

struct AIResponseProgress: View {
    let attempt: AIConversationAttempt
    let label: String
    var openTimeline: (() -> Void)? = nil
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var visible = false
    @State private var ready = false

    private var active: Bool { visible && scenePhase == .active && !attempt.stopped }
    private var animate: Bool { active && !reduceMotion && !lowPower }
    private var step: Int {
        switch attempt.stage {
        case .checking: 0
        case .preparing: 1
        case .waiting, .receiving: 2
        case .validating: 3
        }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if !ready || !animate {
                    Image(systemName: "waveform").frame(width: 26, height: 24).accessibilityHidden(true)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 24)) { time in
                        wave(time.date.timeIntervalSinceReferenceDate)
                    }.frame(width: 26, height: 24)
                }
                Text(verbatim: label).font(.callout.weight(.medium))
                Spacer(minLength: 0)
                if let openTimeline {
                    Button(action: openTimeline) { seconds }
                        .buttonStyle(.plain)
                        .accessibilityLabel(studioText("查看本轮时间线"))
                } else { seconds }
            }
            .foregroundStyle(contrast == .increased ? Color.primary : Color.accentColor)
            .animation(animate ? .easeInOut(duration: 0.16) : nil, value: ready)
            HStack(spacing: 4) {
                ForEach(0..<4) { index in
                    Capsule().fill((contrast == .increased ? Color.primary : Color.accentColor).opacity(index <= step ? 1 : 0.18))
                        .frame(height: 2)
                }
            }.accessibilityHidden(true)
            Text(verbatim: attempt.configuration.selectionLabel + " · V\(attempt.preview.plan.revision) · " + attempt.preview.plan.label)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            if active && (attempt.stage == .waiting || attempt.stage == .receiving) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let elapsed = attempt.started.duration(to: .now).components.seconds
                    if elapsed >= 30 {
                        Text(studioText("等待较久，尚未自动重发。可停止本地等待，服务可能继续计费。"))
                    } else if elapsed >= 10 {
                        Text(studioText("可以先写下一问，或切换会话。回复会保留在这里。"))
                    }
                }.font(.caption).foregroundStyle(.secondary).frame(minHeight: 16)
            } else {
                Color.clear.frame(height: 16).accessibilityHidden(true)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.06), in: .rect(cornerRadius: 9))
        .accessibilityElement(children: .contain)
        .animation(animate ? .easeInOut(duration: 0.15) : nil, value: attempt.stage)
        .onAppear { visible = true }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .onDisappear { visible = false }
        .task(id: attempt.id) {
            ready = false
            do { try await ContinuousClock().sleep(until: attempt.started.advanced(by: .milliseconds(180))) }
            catch { return }
            ready = true
        }
        .accessibilityIdentifier("aiDiagnosisProgress")
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    @ViewBuilder private var seconds: some View {
        if active {
            TimelineView(.periodic(from: .now, by: 1)) { _ in elapsedLabel }
        } else { elapsedLabel }
    }

    private var elapsedLabel: some View {
        Text(verbatim: "\(attempt.started.duration(to: .now).components.seconds) s")
            .font(.caption.monospacedDigit()).accessibilityHidden(true)
    }

    private func wave(_ t: Double) -> some View {
        HStack(spacing: 2) {
            ForEach(0..<5) { i in
                let amplitude = (1 + sin((t - Double(i) * 0.11) * 2 * Double.pi / 1.4)) / 2
                Capsule().frame(width: 3, height: 4 + (20 - Double(abs(i - 2)) * 6) * amplitude)
            }
        }.accessibilityHidden(true)
    }
}

struct AIConversationManager: View {
    @ObservedObject var assistant: DesktopAIAssistant
    var closePanel: (() -> Void)? = nil
    var searchRequest = 0
    @FocusState private var searchFocused: Bool
    @Environment(\.dismiss) private var dismiss

    private func finishPanel() {
        if let closePanel { closePanel() } else { dismiss() }
    }

    @State private var query = ""
    private enum ListMode { case active, hidden, history }
    @State private var listMode = ListMode.active
    @State private var archiveMode = AIChatMode.general
    @State private var restoring: UUID?
    @AppStorage(AIConversationArchive.daysKey) private var retention = 0
    @State private var remove: AIConversationSession?
    @State private var history = [AIConversationArchive.Session]()
    @State private var historyError: String?
    @State private var loading = false
    @State private var readID = UUID()

    @State private var removeArchive: UUID?
    @AppStorage(AIEvidenceText.customKeysDefaultsKey) private var customKeys = ""

    private var policy: AIPrivacyPolicy {
        .init(strict: assistant.strictPrivacy, offlineOnly: assistant.offlineOnly, confirmExternal: assistant.confirmExternal)
    }

    private func resetHistory() {
        readID = UUID()
        history.removeAll()
        historyError = nil
        removeArchive = nil
        loading = false
        restoring = nil
    }

    private func reloadHistory() {
        resetHistory()
        loading = listMode == .history && assistant.archiveEnabled
    }

    private func searchable(_ item: AIConversationSession) -> [AIDiagnosisTurn] {
        guard !item.expired else { return [] }
        return item.turns.filter {
            $0.allowedForMemory && !$0.relatedEvidence && $0.privacy == policy && $0.customKeys == customKeys
                && !item.omitted.contains($0.id) && $0.sources.isDisjoint(with: item.omitted)
        }
    }

    private func matchingEntries(_ session: AIConversationArchive.Session) -> [AIConversationArchive.Entry] {
        // An encrypted write may still be queued after an exclusion or a deletion.
        let live = assistant.sessions.first { $0.id == session.id }
        let allowed = live.map { Set(searchable($0).map(\.id)).union($0.restoredEntries.map(\.id)) }
        return session.entries.filter { entry in
            guard allowed?.contains(entry.id) != false else { return false }
            return query.isEmpty || entry.question.localizedCaseInsensitiveContains(query)
                || entry.summary.localizedCaseInsensitiveContains(query)
        }
    }

    private struct ArchiveMatch: Identifiable {
        let id: UUID
        let updated: Date
        let entries: [AIConversationArchive.Entry]
    }

    private var matchingHistory: [ArchiveMatch] {
        history.compactMap { session in
            let entries = matchingEntries(session)
            return entries.isEmpty ? nil : ArchiveMatch(id: session.id, updated: session.updated, entries: entries)
        }
    }

    private var matches: [AIConversationSession] {
        assistant.sessions.filter { item in
            item.archived == (listMode == .hidden) && (query.isEmpty || item.displayTitle.localizedCaseInsensitiveContains(query)
                || item.scope?.title.localizedCaseInsensitiveContains(query) == true
                || item.activityStatus.label.localizedCaseInsensitiveContains(query)
                || item.snapshot?.status.title.localizedCaseInsensitiveContains(query) == true
                || item.snapshot?.guide?.instructions.meaning.localizedCaseInsensitiveContains(query) == true
                || searchable(item).contains { $0.input.question.localizedCaseInsensitiveContains(query)
                    || $0.diagnosis.summary.localizedCaseInsensitiveContains(query) })
        }.sorted { $0.pinned == $1.pinned ? $0.touched > $1.touched : $0.pinned }
    }

    var body: some View {
        let sessions = matches
        let archive = matchingHistory
        let header = closePanel == nil ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        VStack(alignment: .leading, spacing: 12) {
            header {
                Text(studioText("管理会话")).font(.headline)
                HStack {
                    if closePanel == nil { Spacer() }
                    Button(studioText("新建会话")) { assistant.newConversation(); finishPanel() }
                        .disabled(assistant.sessions.count >= 8)
                    if closePanel != nil { Spacer(minLength: 0) }
                    Button(studioText("完成")) { finishPanel() }.keyboardShortcut(closePanel == nil ? .cancelAction : nil)
                }
            }
            if assistant.sessions.count >= 8 {
                Text(studioText("当前窗口已有 8 个会话，请删除不需要的会话后再新建。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField(closePanel == nil ? studioText("搜索资源、问题或结论") : studioText("搜索会话"), text: $query)
                .focused($searchFocused)
                .onChange(of: searchRequest, initial: true) { if searchRequest > 0 { searchFocused = true } }
                .help(studioText("搜索资源、异常、进度或问题"))
                .accessibilityLabel(studioText("搜索资源、异常、进度或问题"))
            Picker(studioText("会话列表"), selection: $listMode) {
                Text(studioText("进行中")).tag(ListMode.active)
                Text(studioText("已隐藏")).tag(ListMode.hidden)
                if retention > 0 { Text(studioText("加密存档")).tag(ListMode.history) }
            }.pickerStyle(.segmented).labelsHidden()
            .accessibilityIdentifier("aiConversationLists")
            #if DESKTOP_GUI_REGRESSION
            .background(DesktopGUIRegression.probe(.aiConversationLists))
            #endif
            if listMode == .history {
                Picker(studioText("存档范围"), selection: $archiveMode) {
                    ForEach(AIChatMode.allCases.filter { assistant.archiveScope(for: $0) != nil }) { mode in
                        Label(mode.title, systemImage: mode.symbol).tag(mode)
                    }
                }.accessibilityIdentifier("aiArchiveScope")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if listMode == .history {
                        archiveSection(archive)
                    } else {
                        if sessions.isEmpty { Text(studioText("没有匹配的会话")).foregroundStyle(.secondary) }
                        ForEach(sessions) { item in
                            sessionRow(item)
                            Divider()
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if listMode != .history {
                Text(retention == 0 ? studioText("当前仅保存在内存中。可前往 AI 助手设置开启本机会话存档。")
                     : studioText("隐藏的会话仍占用名额。关闭窗口后，可在加密存档中恢复通用和集群对话。"))
                    .foregroundStyle(.secondary).font(.caption)
            }
        }
        .padding(closePanel == nil ? 18 : 10)
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: closePanel == nil ? 480 : 220, idealWidth: closePanel == nil ? 480 : 240,
               maxWidth: closePanel == nil ? 480 : 315, minHeight: closePanel == nil ? 460 : 0,
               maxHeight: closePanel == nil ? 460 : .infinity, alignment: .topLeading)
        .task(id: readID) {
            guard loading else { return }
            let token = readID
            do {
                if let restoring {
                    let opened = try await assistant.restoreArchive(restoring, for: archiveMode)
                    guard !Task.isCancelled, token == readID else { return }
                    loading = false
                    self.restoring = nil
                    if opened { finishPanel() }
                    else { historyError = studioText("没有可查看的本地记录。") }
                    return
                }
                let sessions = try await assistant.archivedSessions(for: archiveMode)
                guard !Task.isCancelled, token == readID else { return }
                history = sessions
                if sessions.isEmpty { historyError = studioText("没有可查看的本地记录。") }
            } catch { if !Task.isCancelled, token == readID { historyError = error.localizedDescription } }
            if !Task.isCancelled, token == readID { loading = false; restoring = nil }
        }
        .onReceive(NotificationCenter.default.publisher(for: AIConversationArchive.didChange).receive(on: RunLoop.main)) { _ in
            if !assistant.archiveEnabled { listMode = .active }
            reloadHistory()
        }
        .onChange(of: listMode) {
            if listMode == .history { archiveMode = assistant.current.mode }
            reloadHistory()
        }
        .onChange(of: archiveMode) { reloadHistory() }
        .onChange(of: assistant.current.id) { listMode = .active; resetHistory() }
        .onChange(of: assistant.scope) { listMode = .active; resetHistory() }
        .onChange(of: assistant.expired) { resetHistory() }
        .onChange(of: assistant.omitted) { reloadHistory() }
        .onChange(of: policy) { reloadHistory() }
        .onChange(of: customKeys) { reloadHistory() }
        .alert(studioText("删除这份加密存档？"),
               isPresented: Binding(get: { removeArchive != nil }, set: { if !$0 { removeArchive = nil } }),
               presenting: removeArchive) { id in
            Button(studioText("删除"), role: .destructive) { deleteArchive(id) }
            Button(studioText("取消"), role: .cancel) {}
        }
        .alert(studioText("删除会话、关联分支及其本地存档？"), isPresented: Binding(
            get: { remove != nil }, set: { if !$0 { remove = nil } }), presenting: remove) { item in
            Button(studioText("删除"), role: .destructive) {
                resetHistory()
                assistant.deleteSession(item)
            }
            Button(studioText("取消"), role: .cancel) {}
        }
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiSessionsPanel))
        #endif
    }

    private func sessionRow(_ item: AIConversationSession) -> some View {
        let current = item === assistant.current
        let status = current ? studioText("当前会话") : (item.unread ? studioText("未读回复") : "")
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: current ? "checkmark.circle.fill" : (item.unread ? "circle.fill" : "bubble.left"))
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                    .help(status.isEmpty ? item.displayTitle : status)
                TextField(item.mode == .resource ? (item.scope?.pod.name ?? "") : item.mode.title, text: Binding(get: { item.title }, set: { item.title = String($0.prefix(80)) }))
                    .textFieldStyle(.roundedBorder).accessibilityLabel(studioText("重命名会话"))
                Button(studioText("打开")) {
                    assistant.select(item)
                    if assistant.current === item { assistant.page = .conversation }
                    if closePanel == nil { finishPanel() }
                }
                    .accessibilityLabel(studioText("打开") + " · " + item.displayTitle)
                    .accessibilityValue(status)
                    .accessibilityAddTraits(current ? .isSelected : [])
                Menu {
                    Button(item.pinned ? studioText("取消置顶") : studioText("置顶")) { item.pinned.toggle() }
                    Button(item.archived ? studioText("取消隐藏") : studioText("隐藏会话")) { item.archived.toggle() }
                        .disabled(item === assistant.current || item.phase != .idle)
                    Button(studioText("删除"), role: .destructive) { remove = item }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
                    .accessibilityLabel(studioText("更多操作") + " · " + item.displayTitle)
                    .help(studioText("更多操作"))
            }
            ViewThatFits(in: .horizontal) {
                HStack { sessionScope(item); Spacer(minLength: 2); sessionDetails(item) }
                VStack(alignment: .leading, spacing: 3) { sessionScope(item); sessionDetails(item) }
            }.font(.caption).foregroundStyle(.secondary)
            let progress = item.activityStatus
            HStack(spacing: 5) {
                Label(progress.label, systemImage: progress.symbol).foregroundStyle(progress.color)
                if item.mode == .resource, let status = item.snapshot?.status {
                    Text(verbatim: status.title).lineLimit(1).foregroundStyle(.secondary)
                }
            }.font(.caption)
            if let last = searchable(item).last { Text(verbatim: last.input.question).lineLimit(1) }
        }
        .padding(6)
        .background(current ? Color.accentColor.opacity(0.09) : Color.clear, in: .rect(cornerRadius: 7))
    }

    private func sessionScope(_ item: AIConversationSession) -> some View {
        HStack(spacing: 4) {
            if item.pinned { Image(systemName: "pin.fill").accessibilityLabel(studioText("置顶")) }
            if item.parent != nil { Image(systemName: "arrow.triangle.branch").accessibilityLabel(studioText("分支")) }
            Text(verbatim: item.scope?.title ?? "").lineLimit(1).truncationMode(.middle)
                .help(item.scope?.title ?? "")
        }
    }

    private func sessionDetails(_ item: AIConversationSession) -> some View {
        HStack {
            if item.phase != .idle { Text(verbatim: item.progressText) }
            else if !item.question.isEmpty && item.activityStatus.label != studioText("草稿") { Text(studioText("草稿")) }
            Text(verbatim: "\(item.turns.count + item.restoredEntries.count) · \(sessionDate(item.touched))")
        }
    }

    private func sessionDate(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().locale(StudioLanguage.preference.locale))
    }

    private func deleteArchive(_ id: UUID) {
        guard history.contains(where: { $0.id == id }) else { return }
        let token = readID
        let mode = archiveMode
        Task {
            do {
                guard token == readID else { return }
                try await assistant.removeArchive(id, for: mode)
                if token == readID { history.removeAll { $0.id == id } }
            } catch { if token == readID { historyError = error.localizedDescription } }
        }
    }

    @ViewBuilder private func archiveSection(_ archive: [ArchiveMatch]) -> some View {
        Text(archiveMode == .resource ? studioText("只读，不会自动发送给模型。")
             : studioText("仅显示当前环境和命名空间的记录。恢复后可继续提问，历史摘要不会自动发送给模型。"))
            .font(.caption).foregroundStyle(.secondary)
        if loading { ProgressView().controlSize(.small) }
        if let historyError {
            Text(verbatim: historyError)
            Button(studioText("重试"), action: reloadHistory)
        } else if archive.isEmpty && !loading { Text(studioText("没有匹配的会话")).foregroundStyle(.secondary) }
        ForEach(archive) { session in
            HStack {
                Text(sessionDate(session.updated)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if archiveMode != .resource {
                    Button(studioText("恢复对话")) {
                        readID = UUID()
                        restoring = session.id
                        historyError = nil
                        loading = true
                    }.disabled(loading).accessibilityIdentifier("aiRestoreConversation")
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiRestoreConversation))
                    #endif
                }
            }
            DisclosureGroup {
                ForEach(session.entries) { entry in
                    Text(verbatim: entry.question).bold()
                    Text(verbatim: entry.summary).textSelection(.enabled)
                    Divider()
                }
                Button(studioText("删除这份存档"), role: .destructive) {
                    removeArchive = session.id
                }
            } label: {
                Text(verbatim: session.entries.last?.question ?? "").lineLimit(2)
            }
            Divider()
        }
    }
}

struct AIConversationMemoryPanel: View {
    @ObservedObject var assistant: DesktopAIAssistant
    let configuration: AIProviderConfiguration?
    var closePanel: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    private func finishPanel() {
        if let closePanel { closePanel() } else { dismiss() }
    }

    @State private var forget: UUID?

    var body: some View {
        let layout = closePanel == nil ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
        let plan = configuration.flatMap { assistant.preview(for: $0)?.plan }
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(studioText("本轮上下文")).font(.headline)
                Spacer()
                Button(studioText("完成")) { finishPanel() }.keyboardShortcut(closePanel == nil ? .cancelAction : nil)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Button {
                        assistant.includeHistory = false
                        assistant.remember = false
                        assistant.compare = false
                        assistant.comparisonVersion = nil
                        assistant.reference = nil
                        assistant.related.removeAll()
                    } label: {
                        Label(studioText("私密单轮"), systemImage: "lock.shield")
                    }
                    Text(studioText("私密单轮关闭以下两项，问题和所选证据仍会发送给当前服务。")).font(.caption).foregroundStyle(.secondary)
                    Toggle(studioText("附带可用的历史问答和变化"), isOn: $assistant.includeHistory)
                    Toggle(studioText("允许后续问答引用本轮"), isOn: $assistant.remember)
                    if assistant.current.mode != .general { Toggle(studioText("沿用原快照，直到手动刷新"), isOn: $assistant.locked) }
                    if assistant.priorSnapshot != nil {
                        Toggle(studioText("对比历史快照"), isOn: $assistant.compare)
                            .disabled(!assistant.includeHistory || assistant.excluded.contains(.status))
                    }
                    if assistant.compare && assistant.includeHistory && !assistant.excluded.contains(.status) {
                        versionPicker
                    }
                    if assistant.reference != nil {
                        Button(studioText("取消引用")) { assistant.reference = nil }
                    }
                    if let plan {
                        let revision = assistant.current.mode == .general ? "" : "V\(plan.revision) · "
                        Text(verbatim: revision + studioText("完整问答") + " \(plan.full.count)   ·   " + studioText("历史摘要") + " \(plan.summarized.count)")
                    }
                    Text(studioText("固定问答会优先保留。排除会影响所有分支和依赖它的后续问答。"))
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(memoryGroups(plan)) { group in
                        Text(verbatim: group.title + " · \(group.turns.count)").font(.subheadline.bold())
                        ForEach(group.turns) { turn in
                            Divider()
                            layout {
                                VStack(alignment: .leading) {
                                    Text(verbatim: "#\(turn.number) · \(turn.input.question)").lineLimit(2)
                                    Text(verbatim: "V\(turn.revision) · " + (plan?.reasons[turn.id]?.title ?? "—"))
                                        .foregroundStyle(.secondary).font(.caption)
                                }
                                HStack {
                                    Spacer()
                                    if let reason = plan?.reasons[turn.id], [.full, .summary, .budget].contains(reason) {
                                        Button(assistant.pinnedTurns.contains(turn.id) ? studioText("取消固定") : studioText("固定")) {
                                            assistant.togglePin(turn.id)
                                        }
                                        Button(studioText("引用")) { assistant.reference = turn.id; finishPanel() }
                                    }
                                    if !assistant.omitted.contains(turn.id), turn.allowedForMemory {
                                        Button(studioText("排除")) { forget = turn.id }
                                    }
                                }
                            }
                        }
                    }
                    if assistant.current.mode == .resource { relatedOptions }
                }.frame(maxWidth: .infinity, alignment: .leading)
                .disabled(assistant.phase != .idle)
            }
        }
        .padding(closePanel == nil ? 18 : 12)
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(minWidth: closePanel == nil ? 460 : 260, idealWidth: closePanel == nil ? 460 : 290,
               maxWidth: closePanel == nil ? 460 : 315, minHeight: closePanel == nil ? 440 : 0,
               maxHeight: closePanel == nil ? 440 : .infinity, alignment: .topLeading)
        .alert(studioText("从所有分支的后续上下文中排除？"), isPresented: Binding(
            get: { forget != nil }, set: { if !$0 { forget = nil } }), presenting: forget) { id in
            Button(studioText("排除"), role: .destructive) { assistant.excludeTurn(id) }
            Button(studioText("取消"), role: .cancel) {}
        }
        #if DESKTOP_GUI_REGRESSION
        .background(DesktopGUIRegression.probe(.aiMemoryPanel))
        #endif
    }

    private struct MemoryGroup: Identifiable {
        let id: Int
        let title: String
        let turns: [AIDiagnosisTurn]
    }

    private func memoryGroups(_ plan: AIMemoryPlan?) -> [MemoryGroup] {
        let groups = Dictionary(grouping: assistant.turns.reversed()) { turn in
            switch plan?.reasons[turn.id] {
            case .full: 0
            case .summary: 1
            default: 2
            }
        }
        return [studioText("带入原文"), studioText("压缩为摘要"), studioText("本轮不带入")].enumerated().compactMap { index, title in
            guard let turns = groups[index] else { return nil }
            return MemoryGroup(id: index, title: title, turns: turns)
        }
    }

    private var versionPicker: some View {
        let previous = assistant.current.revisions.keys.filter { $0 < assistant.current.revision }.sorted(by: >)
        return Picker(studioText("对比基准"), selection: $assistant.comparisonVersion) {
            Text(studioText("自动选择上一版")).tag(nil as Int?)
            ForEach(previous, id: \.self) { version in
                if let snapshot = assistant.current.revisions[version] {
                    Text(verbatim: "V\(version) · " + snapshot.capturedAt.formatted(date: .omitted, time: .standard))
                        .tag(Optional(version))
                }
            }
        }
    }

    @ViewBuilder private var relatedOptions: some View {
        Divider()
        Text(studioText("关联资源")).bold()
        Text(studioText("仅附加同一环境已打开资源的状态，发送前须确认，不带入后续问答。"))
            .font(.caption).foregroundStyle(.secondary)
        ForEach(assistant.related) { link in
            HStack {
                Text(verbatim: link.scope.title)
                Spacer()
                Button(studioText("移除")) { assistant.related.removeAll { $0.id == link.id } }
            }
        }
        ForEach(assistant.sessions) { other in
            if other.mode == .resource, let scope = other.scope, scope != assistant.scope, scope.connection == assistant.scope?.connection,
               scope.workspaceNamespace == assistant.scope?.workspaceNamespace,
               let snapshot = other.snapshot, !other.expired, !other.archived, !other.excluded.contains(.status),
               !assistant.related.contains(where: { $0.scope == scope }) {
                Button {
                    let link = AIRelatedSnapshot(id: other.id, scope: scope, snapshot: snapshot)
                    if assistant.related.isEmpty { assistant.beginRelatedAnalysis(link) }
                    else { assistant.related.append(link) }
                } label: {
                    let prefix = assistant.related.isEmpty ? studioText("新建关联分析") + " · " : ""
                    Label(prefix + scope.title + " · " + snapshot.capturedAt.formatted(date: .omitted, time: .standard), systemImage: "plus")
                }.disabled(assistant.related.count >= 2 || (assistant.related.isEmpty && assistant.sessions.count >= 8))
            }
        }
    }
}
