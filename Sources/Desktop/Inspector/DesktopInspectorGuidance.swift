import SwiftUI

struct DesktopInspectorGuidance {
    let title: String
    let icon: String
    let what: String
    let can: String
    let start: String
}

enum DesktopInspectorGuidanceState: Equatable {
    case ready, empty, filtered, loading, noContext
    case unavailable(String), permissionDenied(String)

    fileprivate var isReadProblem: Bool {
        switch self {
        case .unavailable, .permissionDenied: true
        default: false
        }
    }

    var localReadRecovery: String? {
        guard case .permissionDenied = self else { return nil }
        return studioText("请检查此 Mac 上本地记录目录的读取权限，然后重试。")
    }
}

extension View {
    func inspectorGuidancePlacement(for state: DesktopInspectorGuidanceState) -> some View {
        GeometryReader { viewport in
            let padding: CGFloat = 16
            let offset = state.isReadProblem ? 0 : viewport.size.height * 0.14
            ScrollView {
                self
                    .frame(maxWidth: 360)
                    .frame(maxWidth: .infinity)
                    // Reserve more space below the centered card so it sits slightly above the midpoint.
                    .frame(minHeight: max(0, viewport.size.height - 2 * padding - offset),
                           alignment: state.isReadProblem ? .top : .center)
                    .padding([.horizontal, .top], padding)
                    .padding(.bottom, padding + offset)
            }
            .scrollBounceBehavior(.basedOnSize)
            #if DESKTOP_GUI_REGRESSION
            .background { DesktopGUIRegression.probe(.inspectorViewport, state: state) }
            #endif
        }
    }
}

struct DesktopInspectorGuidanceView: View {
    let guide: DesktopInspectorGuidance
    let state: DesktopInspectorGuidanceState
    var compact = false
    var stateDetail: String? = nil

    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false
    @State private var showsDiagnostic = false

    private var palette: WorkbenchPalette { .init(scheme: scheme) }

    private var icon: String {
        switch state {
        case .ready, .loading: guide.icon
        case .empty: "tray"
        case .filtered: "line.3.horizontal.decrease"
        case .noContext: "server.rack"
        case .unavailable: "exclamationmark.triangle"
        case .permissionDenied: "lock"
        }
    }

    private var title: String {
        switch state {
        case .ready: guide.title
        case .empty: studioText("当前范围内暂无记录")
        case .filtered: studioText("没有匹配的结果")
        case .loading: studioText("正在读取列表…")
        case .noContext: studioText("选择 Context")
        case .unavailable: studioText("无法读取列表")
        case .permissionDenied: studioText("读取权限不足")
        }
    }

    private var tint: Color {
        switch state {
        case .unavailable, .permissionDenied: palette.warning
        default: palette.reference
        }
    }

    private var issue: String? {
        switch state {
        case .unavailable(let detail), .permissionDenied(let detail): detail.isEmpty ? nil : detail
        default: nil
        }
    }

    private var nextStep: String {
        if let stateDetail { return stateDetail }
        switch state {
        case .ready: return guide.start
        case .empty: return studioText("可在列表刷新，或检查当前环境与范围。")
        case .filtered: return studioText("调整搜索关键词或清除筛选，再从列表选择。")
        case .loading: return studioText("列表加载完成后即可选择。")
        case .noContext: return studioText("请在顶部环境栏选择 Context。")
        case .unavailable: return studioText("查看错误详情，解决后重新读取。")
        case .permissionDenied: return studioText("请核对当前 Context 和命名空间，或联系管理员申请读取权限。")
        }
    }

    var body: some View {
        Group {
            if compact {
                DisclosureGroup(isExpanded: $expanded) {
                    explanation
                        .padding(.top, 8)
                } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Label(title, systemImage: icon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(tint)
                            .fixedSize(horizontal: false, vertical: true)
                        if !expanded {
                            Text(nextStep)
                                .font(.caption)
                                .foregroundStyle(palette.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                #if DESKTOP_GUI_REGRESSION
                .background { DesktopGUIRegression.probe(.inlineDisclosure, state: state) }
                #endif
                .padding(9)
            } else {
                VStack(alignment: .leading, spacing: 11) {
                    if state == .loading {
                        ProgressView(title).controlSize(.small)
                    } else {
                        Label(title, systemImage: icon)
                            .font(.headline)
                            .foregroundStyle(tint)
                            .accessibilityAddTraits(.isHeader)
                    }
                    explanation
                }
                .padding(13)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: .rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(palette.border).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(compact ? "desktopInspectorInlineGuide" : "desktopInspectorGuide")
        #if DESKTOP_GUI_REGRESSION
        .background { if !compact { DesktopGUIRegression.probe(.inspectorGuide, state: state) } }
        #endif
        .onChange(of: guide.title) {
            expanded = false
            showsDiagnostic = false
        }
        .onChange(of: state) { showsDiagnostic = false }
    }

    private var explanation: some View {
        VStack(alignment: .leading, spacing: 9) {
            if state.isReadProblem && !compact {
                guidanceLine(studioText("从哪里开始"), nextStep)
                if let issue {
                    DisclosureGroup(isExpanded: $showsDiagnostic) {
                        diagnostic(issue).padding(.top, 4)
                    } label: {
                        Text(studioText("错误详情"))
                            .font(.caption.weight(.medium))
                    }
                    .foregroundStyle(tint)
                    .accessibilityIdentifier("desktopInspectorGuideDiagnostic")
                    #if DESKTOP_GUI_REGRESSION
                    .background { DesktopGUIRegression.probe(.diagnosticDisclosure, state: state) }
                    #endif
                }
                Divider()
            } else if let issue {
                diagnostic(issue)
            }
            guidanceLine(studioText("这是什么"), guide.what)
            guidanceLine(studioText("能干什么"), guide.can)
            if compact || !state.isReadProblem {
                guidanceLine(studioText("从哪里开始"), nextStep)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diagnostic(_ issue: String) -> some View {
        let detail = Text(issue)
            .font(.caption)
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
        return ViewThatFits(in: .vertical) {
            detail
            ScrollView {
                detail
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxHeight: compact ? 96 : 112)
    }

    private func guidanceLine(_ heading: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(heading).font(.caption.weight(.semibold)).foregroundStyle(palette.ink)
            Text(detail).font(compact ? .caption : .callout).foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
