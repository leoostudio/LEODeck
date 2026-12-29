import SwiftUI

/// Match the top and bottom rails even when the panels are resized independently.
enum ProjectMetrics {
    static let inset: CGFloat = 8
    static let rail: CGFloat = 36
    static let control: CGFloat = 28
}

struct ProjectGlass: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var interactive = false
    var focused = false

    func body(content: Content) -> some View {
        let dark = scheme == .dark
        let edge = dark ? Color.white.opacity(0.20) : Color.black.opacity(0.15)
        let shape = Capsule(style: .circular)
        content
            .glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
            .background(dark ? Color.white.opacity(0.12) : Color.black.opacity(0.05), in: shape)
            .overlay {
                shape.stroke(focused ? Color.accentColor : edge, lineWidth: focused ? 3 : 1)
                    .clipShape(shape)
                    .allowsHitTesting(false)
            }
    }
}

/// A pair of mutually exclusive commands. Preserve the selected state for
/// VoiceOver and provide a full-height click target for each half.
struct ProjectModeSwitch: View {
    enum Kind { case editor, preview }
    let kind: Kind
    let first: String
    let second: String
    @Binding var selection: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var track

    var body: some View {
        HStack(spacing: 0) {
            option(first, value: false)
            option(second, value: true)
        }
        .padding(2)
        .modifier(ProjectGlass())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(kind == .editor ? studioText("编辑模式") : studioText("预览模式"))
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.14), value: selection)
    }

    private func option(_ title: String, value: Bool) -> some View {
        let selected = selection == value
        let ink: Color = scheme == .dark ? .white : .black
        return Button {
            guard selection != value else { return }
            // Commit the active form control before removing its field editor.
            if kind == .editor && selection && NSApp.keyWindow?.makeFirstResponder(nil) == false { return }
            selection = value
        } label: {
            Text(verbatim: title)
                .font(.system(size: 12, weight: selected ? .semibold : .regular))
                .foregroundStyle(ink.opacity(selected ? 0.97 : 0.78))
                .lineLimit(1).minimumScaleFactor(0.85)
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, minHeight: ProjectMetrics.control - 4)
                .background {
                    if selected {
                        Capsule().fill(ink.opacity(scheme == .dark ? 0.18 : 0.11))
                            .matchedGeometryEffect(id: "selection", in: track)
                    }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
        #if DESKTOP_GUI_REGRESSION
        .background {
            DesktopGUIRegression.probe(kind == .editor
                ? (value ? .projectFormMode : .projectSourceMode)
                : (value ? .projectYAMLMode : .projectResourcesMode))
        }
        #endif
    }
}

/// Shared search field for project content, Quick Open and the context sheet.
struct ProjectSearchField: View {
    let prompt: String
    @Binding var text: String
    let focus: FocusState<Bool>.Binding
    let identifier: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink: Color = scheme == .dark ? .white : .black
        HStack(spacing: 0) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(ink.opacity(0.65)).frame(width: 27)
                .onTapGesture { focus.wrappedValue = true }
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain).focused(focus)
                .accessibilityIdentifier(identifier)
            if !text.isEmpty {
                Button {
                    text = ""
                    focus.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(ink.opacity(0.65))
                        .frame(width: 25, height: ProjectMetrics.control)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(studioText("清除筛选")).accessibilityLabel(studioText("清除筛选"))
            }
        }
        .font(.body).padding(.leading, 2).padding(.trailing, text.isEmpty ? 10 : 2)
        .frame(height: ProjectMetrics.control)
        .modifier(ProjectGlass(focused: focus.wrappedValue))
    }
}
