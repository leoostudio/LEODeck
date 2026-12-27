import Combine
import SwiftUI

/// Animate only the 20pt indicator. The surrounding conversation and the
/// session list never need to refresh at the animation frame rate.
struct AIActivityWave: View {
    let stage: AIConversationAttempt.Stage
    let active: Bool
    var started: ContinuousClock.Instant? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var ready = false

    private var period: Double {
        switch stage {
        case .checking, .preparing: 1.45
        case .waiting: 1.2
        case .receiving, .validating: 0.9
        }
    }

    var body: some View {
        Group {
            if ready && active && contrast != .increased && !reduceMotion && !lowPower {
                TimelineView(.animation(minimumInterval: 1.0 / 24)) { tick in
                    let phase = tick.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                    Canvas { context, size in
                        for index in 0..<5 {
                            let amplitude = (1 + sin(2 * .pi * (phase - Double(index) * 0.16))) / 2
                            let height = 4 + amplitude * (12 - Double(abs(index - 2)) * 2)
                            let rect = CGRect(x: 1 + Double(index) * 4, y: (size.height - height) / 2,
                                              width: 2.5, height: height)
                            context.fill(Path(roundedRect: rect, cornerRadius: 1.25), with: .foreground)
                        }
                    }
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiWavePhase, message: String(phase)))
                    #endif
                }
            } else {
                Image(systemName: "waveform").font(.system(size: 15, weight: .medium))
            }
        }
        .frame(width: 20, height: 20)
        .foregroundStyle(contrast == .increased ? Color.primary : WorkbenchPalette(scheme: scheme).reference)
        .accessibilityHidden(true)
        .task(id: started) {
            ready = false
            if let started {
                do { try await Task.sleep(until: started.advanced(by: .milliseconds(300)), clock: .continuous) }
                catch { return }
            }
            ready = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}

struct AIResponseProgress: View {
    let attempt: AIConversationAttempt?
    let trace: AIConversationTimeline.Attempt?
    let started: ContinuousClock.Instant
    let label: String
    let appActive: Bool
    let docked: Bool
    let composerVisible: Bool
    @Binding var expandedID: UUID?
    let openTimeline: () -> Void
    let stop: () -> Void
    private var expanded: Bool { attempt != nil && expandedID == attempt?.id }
    @State private var visible = false
    @State private var seconds: Int64 = 0
    private var active: Bool { (docked || visible) && appActive && attempt?.stopped != true }

    static func hint(seconds: Int64, local: Bool, composerVisible: Bool) -> String? {
        if seconds >= 30 {
            return local ? studioText("本地模型仍在运行，可随时停止。")
                : studioText("等待较久，尚未自动重发。可停止本地等待，服务可能继续计费。")
        }
        return seconds >= 10 && !composerVisible ? studioText("可随时补充信息或排队提问。") : nil
    }

    private var status: some View {
        Text(verbatim: label).font(.system(size: 13, weight: .medium))
            .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                AIActivityWave(stage: attempt?.stage ?? .checking, active: active, started: started)
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiWave))
                    #endif
                if attempt != nil {
                    Button { expandedID = expanded ? nil : attempt?.id } label: {
                        HStack(spacing: 4) {
                            status
                            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 28).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? studioText("收起") : studioText("展开"))
                    #if DESKTOP_GUI_REGRESSION
                    .background(DesktopGUIRegression.probe(.aiProgressToggle))
                    #endif
                } else {
                    status
                }
                Spacer(minLength: 0)
                if seconds >= 2 {
                    Text(verbatim: "\(seconds) s")
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
                        .frame(minWidth: 32, alignment: .trailing)
                        #if DESKTOP_GUI_REGRESSION
                        .background(DesktopGUIRegression.probe(.aiElapsed, message: String(seconds)))
                        #endif
                }
                let stopTitle = attempt == nil ? studioText("停止采集") : studioText("停止等待")
                Button(action: stop) {
                    ViewThatFits(in: .horizontal) {
                        Label(stopTitle, systemImage: "stop.circle").fixedSize()
                        Image(systemName: "stop.circle").font(.system(size: 17)).frame(width: 28)
                    }.frame(height: 28).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(stopTitle)
                .help(stopTitle)
                .accessibilityIdentifier("aiStop")
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiStop))
                #endif
            }
            if expanded, let attempt {
                VStack(alignment: .leading, spacing: 4) {
                    // A stage is complete only when the timeline recorded its successor.
                    if let trace, trace.id == attempt.id {
                        WorkloadFilterLayout {
                            ForEach(trace.steps.dropLast(), id: \.phase) { step in
                                Label(step.phase == .checking && !trace.checksEvidence ? studioText("核对请求") : step.phase.label,
                                      systemImage: "checkmark").padding(.trailing, 5)
                            }
                        }
                    }
                    Text(verbatim: attempt.configuration.selectionLabel + " · V\(attempt.preview.plan.revision) · " + attempt.preview.plan.label)
                    Button(studioText("查看本轮时间线"), action: openTimeline)
                        .buttonStyle(.link)
                }
                .font(.caption).foregroundStyle(.secondary)
                .padding(.leading, 26)
                #if DESKTOP_GUI_REGRESSION
                .background(DesktopGUIRegression.probe(.aiProgressDetails))
                #endif
            }
            if let attempt, attempt.stage == .waiting || attempt.stage == .receiving,
               let hint = Self.hint(seconds: seconds, local: attempt.configuration.mode == .cli, composerVisible: composerVisible) {
                Text(verbatim: hint).font(.caption).foregroundStyle(.secondary).padding(.leading, 26)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .contain)
        .onAppear { visible = true }
        .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
        .onDisappear { visible = false }
        .task(id: active) {
            guard active else { return }
            // Read a monotonic clock on resume. No timer ticks for short operations.
            while !Task.isCancelled {
                let elapsed = started.duration(to: .now).components.seconds
                if elapsed >= 2 { seconds = elapsed }
                do { try await Task.sleep(until: started.advanced(by: .seconds(max(2, elapsed + 1))), clock: .continuous) }
                catch { return }
            }
        }
        .accessibilityIdentifier("aiDiagnosisProgress")
    }
}

struct AIConversationManager: View {
    @ObservedObject var assistant: DesktopAIAssistant
    struct Rail {
        let close: () -> Void
        let manage: () -> Void
        let center: () -> Void
        let activityVisible: Bool
    }
    var searchRequest = 0
    var rail: Rail? = nil
    var openSession: ((AIConversationSession) -> Void)?
    @FocusState private var searchFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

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
        Group {
            if let rail {
                sidebar(rail)
            } else {
                managementSheet
            }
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

    private func sidebar(_ rail: Rail) -> some View {
        let palette = WorkbenchPalette(scheme: scheme)
        let sessions = matches
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(studioText("AI 会话")).font(.headline)
                Spacer()
                Button(action: rail.close) {
                    Label(studioText("收起"), systemImage: "sidebar.left").labelStyle(.iconOnly)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }.help(studioText("收起"))
            }
            Button {
                query = ""
                assistant.newConversation()
            } label: {
                Label(studioText("新建会话"), systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(palette.surface, in: .rect(cornerRadius: 8))
                    .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(palette.border) }
                    .contentShape(Rectangle())
            }
            .disabled(assistant.sessions.count >= 8)
            .help(assistant.sessions.count >= 8 ? studioText("当前窗口已有 8 个会话，请删除不需要的会话后再新建。") : studioText("新建会话"))
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                TextField(studioText("搜索会话"), text: $query)
                    .textFieldStyle(.plain).foregroundStyle(.primary)
                    .focused($searchFocused)
                    .onChange(of: searchRequest, initial: true) { if searchRequest > 0 { searchFocused = true } }
                    .help(studioText("搜索资源、异常、进度或问题"))
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }.accessibilityLabel(studioText("清除搜索"))
                } else {
                    Text("⌘K").font(.caption)
                }
            }
            .foregroundStyle(.secondary).padding(7)
            .background(.primary.opacity(0.045), in: .rect(cornerRadius: 7))
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        if sessions.isEmpty {
                            Text(studioText("没有匹配的会话")).foregroundStyle(.secondary)
                        }
                        ForEach(sessions) { item in
                            if sessions.first(where: { $0.pinned == item.pinned }) === item {
                                Text(item.pinned ? studioText("置顶") : studioText("最近"))
                                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    .padding(.leading, 7).padding(.vertical, 4)
                            }
                            sidebarRow(item, activityVisible: rail.activityVisible).id(item.id)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: assistant.current.id, initial: true) { proxy.scrollTo(assistant.current.id) }
            }
            Divider()
            Button(action: rail.manage) {
                HStack {
                    Label(studioText("管理会话"), systemImage: "folder")
                    Spacer()
                    Text(verbatim: "\(assistant.sessions.count) / 8").monospacedDigit()
                }.contentShape(Rectangle())
            }.accessibilityIdentifier("aiManageSessions")
            Button(action: rail.center) {
                Label(studioText("AI 会话中心"), systemImage: "macwindow.on.rectangle")
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(palette.background)
        .accessibilityIdentifier("aiSessionSidebar")
    }

    private func sidebarRow(_ item: AIConversationSession, activityVisible: Bool) -> some View {
        let current = item === assistant.current
        let progress = item.activityStatus
        let running = item.phase != .idle && item.investigation?.phase != .awaitingApproval
        return HStack(spacing: 3) {
            Button {
                query = ""
                assistant.select(item)
                if assistant.current === item { assistant.page = .conversation }
            } label: {
                HStack(spacing: 7) {
                    if running && !current {
                        AIActivityWave(stage: item.pending?.stage ?? .checking, active: activityVisible,
                                       started: item.pending?.started)
                    } else {
                        Image(systemName: item.parent == nil ? item.mode.symbol : "arrow.triangle.branch")
                            .frame(width: 20).foregroundStyle(current ? Color.accentColor : .secondary)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: item.displayTitle).fontWeight(current ? .semibold : .medium)
                            .lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 4) {
                            Text(verbatim: progress.label).foregroundStyle(progress.color)
                            Text(verbatim: "· " + item.touched.formatted(.dateTime.hour().minute().locale(StudioLanguage.preference.locale)))
                                .foregroundStyle(.secondary)
                        }.font(.caption).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if item.unread {
                        Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                            .accessibilityLabel(studioText("未读回复"))
                    }
                }
                .contentShape(Rectangle())
            }
            .help([item.displayTitle, item.scope?.title, item.progressText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
            .accessibilityAddTraits(current ? .isSelected : [])
            sessionMenu(item)
        }
        .padding(.horizontal, 7).padding(.vertical, 8)
        .background(current ? Color.accentColor.opacity(0.13) : Color.clear, in: .rect(cornerRadius: 8))
    }

    private var managementSheet: some View {
        let sessions = matches
        let archive = matchingHistory
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(studioText("管理会话")).font(.headline)
                Spacer()
                Button(studioText("新建会话")) { assistant.newConversation(); dismiss() }
                    .disabled(assistant.sessions.count >= 8)
                Button(studioText("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if assistant.sessions.count >= 8 {
                Text(studioText("当前窗口已有 8 个会话，请删除不需要的会话后再新建。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField(studioText("搜索资源、问题或结论"), text: $query)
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
        .padding(18)
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(width: 480, height: 460, alignment: .topLeading)
        .task(id: readID) {
            guard loading else { return }
            let token = readID
            do {
                if let restoring {
                    let opened = try await assistant.restoreArchive(restoring, for: archiveMode)
                    guard !Task.isCancelled, token == readID else { return }
                    loading = false
                    self.restoring = nil
                    if opened { dismiss() }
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
    }

    private func sessionMenu(_ item: AIConversationSession) -> some View {
        Menu {
            Button(item.pinned ? studioText("取消置顶") : studioText("置顶")) { item.pinned.toggle() }
            Button(item.archived ? studioText("取消隐藏") : studioText("隐藏会话")) { item.archived.toggle() }
                .disabled(item === assistant.current || item.phase != .idle || item.hasTask || !item.queue.isEmpty)
            Button(studioText("删除"), role: .destructive) { remove = item }
        } label: { Image(systemName: "ellipsis").frame(width: 20, height: 20) }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel(studioText("更多操作") + " · " + item.displayTitle)
            .help(studioText("更多操作"))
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
                    if let openSession { openSession(item) }
                    else {
                        assistant.select(item)
                        if assistant.current === item { assistant.page = .conversation }
                    }
                    dismiss()
                }
                    .accessibilityLabel(studioText("打开") + " · " + item.displayTitle)
                    .accessibilityValue(status)
                    .accessibilityAddTraits(current ? .isSelected : [])
                sessionMenu(item)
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
            Text(verbatim: "\(item.turns.count + item.restoredEntries.count + item.localAnswers.count) · \(sessionDate(item.touched))")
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

    /// Reflect the frozen request when one exists, not an unrelated next draft.
    private var taskPreview: AIRequestPreview? {
        let state = assistant.current
        if let run = state.investigation, run.active {
            guard let frozen = run.approval, frozen.plan.sessionID == state.id,
                  frozen.policy == assistant.policy else { return nil }
            return frozen
        }
        if let frozen = state.pending?.preview ?? state.approval {
            return frozen.plan.sessionID == state.id && frozen.policy == assistant.policy ? frozen : nil
        }
        return configuration.flatMap {
            assistant.preview(for: $0, historical: state.submission?.historical, work: state.submission)
        }
    }

    private func reusable(_ turn: AIDiagnosisTurn, in plan: AIMemoryPlan?) -> Bool {
        guard let plan, plan.sessionID == assistant.current.id, plan.included.contains(turn.id),
              !assistant.expired, !turn.relatedEvidence, turn.allowedForMemory,
              !assistant.omitted.contains(turn.id), turn.sources.isDisjoint(with: assistant.omitted),
              turn.privacy == assistant.policy, turn.customKeys == assistant.customKeys,
              !turn.input.evidence.contains(where: { assistant.excluded.contains($0.kind) }) else { return false }
        return turn.input.logCapturedAt == nil || turn.input.logCapturedAt == assistant.log?.capturedAt
    }

    private func limits(_ plan: AIMemoryPlan?) -> String {
        let state = assistant.current
        var rules = [String]()
        if state.mode != .general { rules.append(studioText("只读")) }
        if assistant.offlineOnly { rules.append(studioText("仅允许离线 CLI")) }
        if assistant.strictPrivacy { rules.append(studioText("严格脱敏")) }
        if !(state.submission?.remember ?? plan?.remember ?? state.remember) { rules.append(studioText("仅本轮可见")) }
        if !(state.submission?.history ?? state.includeHistory) { rules.append(studioText("不附带历史")) }
        if state.submission?.historical ?? plan?.historical ?? assistant.historicalMode { rules.append(studioText("分析原快照")) }
        if !assistant.excluded.isEmpty {
            let types = AIEvidence.Kind.allCases.filter { assistant.excluded.contains($0) }.map(\.title)
            rules.append(studioText("已排除") + " " + types.joined(separator: " / "))
        }
        return rules.joined(separator: " · ")
    }

    /// This projection is never stored, fed into a prompt or exported. A private turn
    /// may be edited while pending but cannot contribute text to the memory panel.
    @ViewBuilder private func taskSummary(_ preview: AIRequestPreview?) -> some View {
        let state = assistant.current
        let investigating = state.investigation?.active == true
        let active = investigating || state.hasTask || state.pending != nil
        let last = state.turns.last.flatMap {
            reusable($0, in: preview?.plan) && state.conversationEntries.last?.id == $0.id ? $0 : nil
        }
        let privateTurn = !(state.submission?.remember ?? preview?.plan.remember ?? state.remember)
        let current = !privateTurn && active ? preview?.input.question : nil
        let goal = investigating ? (current ?? state.investigation?.stage)
            : active ? (state.taskPlan?.goal ?? current) : last?.input.question
        let local = !active && state.localAnswers.last.map { $0.date > (state.turns.last?.createdAt ?? .distantPast) } == true
        if !state.expired && (active || last != nil || local) {
            let status = state.activityStatus
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(studioText("本轮目标")).font(.callout.weight(.medium))
                    Spacer(minLength: 2)
                    Label(status.label, systemImage: status.symbol).font(.caption).foregroundStyle(status.color)
                }
                if let goal, !goal.isEmpty {
                    Text(verbatim: goal).font(.callout).lineLimit(3).textSelection(.enabled)
                } else if local {
                    Text(studioText("核对最新状态")).font(.callout)
                }
                let constraints = limits(preview?.plan)
                if !constraints.isEmpty {
                    Text(verbatim: constraints).font(.caption).foregroundStyle(.secondary)
                }
                if let last, !investigating && !privateTurn && !state.recoveryConfirmed {
                    if let missing = last.diagnosis.missingInformation {
                        Label(missing, systemImage: "questionmark.circle")
                            .lineLimit(3).font(.callout).foregroundStyle(.secondary)
                    }
                    let items = state.verification.checklist(turns: [last], omitted: state.omitted,
                        policy: assistant.policy, customKeys: assistant.customKeys, expired: assistant.expired)
                    if !items.isEmpty && state.scope?.isPod == true {
                        let pending = items.filter(\.unresolved).count
                        Text(pending == 0 ? studioText("已核验") : studioText("待核验 \(pending) 项"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let work = state.submission, state.phase == .idle, state.taskPlan != nil || state.approval != nil {
                    Button(studioText("撤回并编辑")) {
                        guard assistant.current === state, state.submission?.id == work.id,
                              state.phase == .idle, state.question.isEmpty, !state.expired else { return }
                        assistant.cancelApproval()
                        state.page = .conversation
                        finishPanel()
                    }
                    .buttonStyle(.link)
                    .disabled(!state.question.isEmpty)
                    .help(state.question.isEmpty ? studioText("撤回并编辑") : studioText("请先处理当前草稿，避免覆盖。"))
                    .accessibilityIdentifier("aiTaskEdit")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
        }
    }

    private func copyDraft(_ turn: AIDiagnosisTurn) {
        guard assistant.current.question.isEmpty, assistant.phase == .idle, !assistant.current.hasTask,
              assistant.turns.contains(where: { $0.id == turn.id }), reusable(turn, in: taskPreview?.plan) else { return }
        assistant.question = turn.input.question
        assistant.page = .conversation
        finishPanel()
    }

    var body: some View {
        let layout = closePanel == nil ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading))
        let preview = taskPreview
        let plan = preview?.plan
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(studioText("本轮上下文")).font(.headline)
                Spacer()
                Button(studioText("完成")) { finishPanel() }.keyboardShortcut(closePanel == nil ? .cancelAction : nil)
            }
            ScrollView {
                taskSummary(preview)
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
                                    let visible = reusable(turn, in: plan)
                                    Text(verbatim: visible ? "#\(turn.number) · \(turn.input.question)" : "#\(turn.number)").lineLimit(2)
                                    if visible {
                                        Button(studioText("复制到草稿")) { copyDraft(turn) }
                                            .font(.caption).buttonStyle(.link)
                                            .disabled(!assistant.question.isEmpty)
                                            .help(assistant.question.isEmpty ? studioText("复制到草稿") : studioText("请先处理当前草稿，避免覆盖。"))
                                            .accessibilityIdentifier("aiTaskCopy.\(turn.number)")
                                    }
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
                .disabled(assistant.phase != .idle || assistant.current.hasTask)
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
