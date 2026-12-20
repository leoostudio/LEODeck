import SwiftUI

struct StudioAIProviderPicker: View {
    let selection: AIAPIPreset?
    let profiles: [AIModelConfiguration]
    let choose: (AIAPIPreset?) -> Void
    let load: (AIModelConfiguration) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text(studioText("服务商")).font(.headline)
                Spacer()
                if !profiles.isEmpty {
                    Menu(studioText("已保存的 API")) {
                        // The cluster and global models can share one Keychain credential.
                        ForEach(profiles.indices, id: \.self) { index in
                            let profile = profiles[index]
                            Button { load(profile) } label: {
                                AIProviderLabel(title: profileTitle(profile),
                                                brand: AIProviderConfiguration.api(profile).brand,
                                                fallback: "slider.horizontal.3")
                            }
                        }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                    .accessibilityIdentifier("aiSavedAPIs")
                }
            }
            ViewThatFits(in: .horizontal) {
                grid(columns: 4).frame(minWidth: 392)
                grid(columns: 2)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(studioText("服务预设"))
            .accessibilityIdentifier("aiAPIPreset")
        }
    }

    private func profileTitle(_ profile: AIModelConfiguration) -> String {
        let title = profile.endpoint.absoluteString + " · " + profile.model
        guard let id = profile.credentialID, profiles.contains(where: {
            $0.endpoint == profile.endpoint && $0.model == profile.model && $0.credentialID != id
        }) else { return title }
        return title + " · " + id.uuidString.prefix(6)
    }

    private func grid(columns: Int) -> some View {
        let column = GridItem(.flexible(minimum: 0), spacing: 8)
        return LazyVGrid(columns: Array(repeating: column, count: columns), spacing: 8) {
            ForEach(AIAPIPreset.allCases) { preset in
                tile(preset)
            }
            tile(nil)
        }
    }

    private func tile(_ preset: AIAPIPreset?) -> some View {
        let selected = selection == preset
        let title = preset?.title ?? studioText("自定义")
        let caption = switch preset {
        case .gemini: "Gemini"
        case .siliconFlow: "SiliconFlow"
        default: title
        }
        return Button { choose(preset) } label: {
            VStack(spacing: 6) {
                AIProviderMark(brand: preset?.brand, fallback: "slider.horizontal.3", size: 24)
                    .font(.system(size: 20))
                Text(verbatim: caption)
                    .font(.callout.weight(.medium))
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
            .padding(.horizontal, 4).padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .aiProviderTile(selected: selected)
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14)).foregroundStyle(Color.accentColor)
                        .padding(7).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(preset?.endpoint ?? title)
        .accessibilityLabel(title)
        #if DESKTOP_GUI_REGRESSION
        .background {
            DesktopGUIRegression.probe(.aiPreset(preset), message: selected ? "selected" : nil,
                                       action: { choose(preset) })
        }
        #endif
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("aiAPIPreset." + (preset?.rawValue ?? "custom"))
    }
}

extension View {
    func aiProviderTile(selected: Bool) -> some View {
        modifier(AIProviderTileStyle(selected: selected))
    }
}

private struct AIProviderTileStyle: ViewModifier {
    let selected: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let highlight = Color.accentColor.opacity(scheme == .dark ? 0.19 : 0.08)
        let border = Color.primary.opacity(contrast == .increased ? 0.48 : 0.15)
        content
            .background {
                shape.fill(Color(nsColor: .controlBackgroundColor))
                if selected { shape.fill(highlight) }
            }
            .overlay {
                shape.strokeBorder(selected || hovering ? Color.accentColor : border,
                                   lineWidth: selected ? 1.5 : 1)
            }
            .onHover { hovering = $0 }
    }
}
