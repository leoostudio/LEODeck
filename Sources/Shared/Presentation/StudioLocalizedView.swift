import SwiftUI

private struct StudioLocalizedView: ViewModifier {
    @AppStorage(StudioLanguage.defaultsKey) private var language = StudioLanguage.system

    func body(content: Content) -> some View {
        content
            .environment(\.locale, language.locale)
            .id(language.resolved())
    }
}

extension View {
    func studioLocalized() -> some View { modifier(StudioLocalizedView()) }
}
