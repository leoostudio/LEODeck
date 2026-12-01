import AppKit
import SwiftUI

@MainActor
final class StudioAboutWindowController: NSWindowController {
    private let host = NSHostingController(rootView: StudioAboutView())

    init() {
        host.sizingOptions = [.preferredContentSize]
        let window = NSWindow(contentViewController: host)
        super.init(window: window)
        window.styleMask = [.titled, .closable]
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        updateLocalizedLabels()
        window.center()
    }

    required init?(coder: NSCoder) { nil }

    func updateLocalizedLabels() {
        host.rootView = StudioAboutView()
        window?.title = studioText("关于 \(DeckBrand.name)")
        window?.setContentSize(host.view.fittingSize)
    }
}

private struct StudioAboutView: View {
    private let repository = "leoostudio/LEODeck"
    private let contactEmail = "leoroam@icloud.com"
    private let motto = "Not everything needs to be perfect. Sometimes, it just needs to exist first."

    private var version: String? {
        guard let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return nil
        }
        if let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String {
            return "\(version) (\(build))"
        }
        return version
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            header
            quote
            contacts
        }
        .padding(.horizontal, 26)
        .padding(.top, 16)
        .padding(.bottom, 26)
        .frame(width: 438)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 76, height: 76)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: DeckBrand.name)
                    .font(.system(size: 28, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                if let version {
                    Text(studioText("版本 \(version)"))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: DeckBrand.credit)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 3)
            }
        }
    }

    private var quote: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "quote.opening")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 2)
                .accessibilityHidden(true)
            Text(verbatim: motto)
                .font(.system(size: 14))
                .lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: .rect(cornerRadius: 12))
    }

    private var contacts: some View {
        VStack(spacing: 0) {
            AboutLink(
                title: studioText("GitHub 仓库"), detail: repository,
                symbol: "chevron.left.forwardslash.chevron.right",
                destination: URL(string: "https://github.com/\(repository)")!
            )
            Divider().padding(.leading, 54)
            AboutLink(
                title: studioText("联系邮箱"), detail: contactEmail, symbol: "envelope",
                destination: URL(string: "mailto:\(contactEmail)")!
            )
        }
        .background(.primary.opacity(0.035), in: .rect(cornerRadius: 12))
        .clipShape(.rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.10))
                .allowsHitTesting(false)
        }
    }
}

private struct AboutLink: View {
    let title: String
    let detail: String
    let symbol: String
    let destination: URL

    @State private var isHovered = false

    var body: some View {
        Link(destination: destination) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.10), in: .rect(cornerRadius: 7))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(verbatim: detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(Color.primary.opacity(isHovered ? 0.06 : 0))
        .onHover { isHovered = $0 }
        .accessibilityLabel(Text(verbatim: "\(title), \(detail)"))
    }
}
