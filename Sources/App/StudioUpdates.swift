import AppKit
import Combine

enum StudioReleaseCheck: Equatable {
    case update(version: String, page: URL, prerelease: Bool = false)
    case upToDate
    case noPublishedRelease

    private struct Release: Decodable {
        let tagName: String
        let draft: Bool
        let prerelease: Bool

        var version: String { tagName.hasPrefix("v") ? String(tagName.dropFirst()) : tagName }
    }

    private enum Failure: Error {
        case invalidResponse
        case invalidVersion
    }

    static func check(currentVersion: String, includesPrereleases: Bool = false, session: URLSession = .shared) async throws -> Self {
        let releasesAPI = "https://api.github.com/repos/leoostudio/LEODeck/releases"
        let endpoint = URL(string: releasesAPI + (includesPrereleases ? "?per_page=30" : "/latest"))!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        if response.statusCode == 404 { return .noPublishedRelease }
        guard response.statusCode == 200 else { throw Failure.invalidResponse }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let releases = includesPrereleases ? try decoder.decode([Release].self, from: data) : [try decoder.decode(Release.self, from: data)]
        guard let installed = versionComponents(currentVersion) else { throw Failure.invalidVersion }
        var latest: (release: Release, components: [Int])?
        for release in releases where !release.draft && (includesPrereleases || !release.prerelease) {
            guard let components = versionComponents(release.version) else {
                if !includesPrereleases { throw Failure.invalidVersion }
                continue
            }
            if let latest, !latest.components.lexicographicallyPrecedes(components),
               !(latest.components == components && latest.release.prerelease && !release.prerelease) {
                continue
            }
            latest = (release, components)
        }
        guard let latest else { return .noPublishedRelease }
        guard installed.lexicographicallyPrecedes(latest.components) else { return .upToDate }
        let releasePages = URL(string: "https://github.com/leoostudio/LEODeck/releases/tag")!
        return .update(version: latest.release.version, page: releasePages.appendingPathComponent(latest.release.tagName),
                       prerelease: latest.release.prerelease)
    }

    private static func versionComponents(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        var components = parts.compactMap { part in
            part.utf8.allSatisfy { (48...57).contains($0) } ? Int(part) : nil
        }
        guard !components.isEmpty, components.count == parts.count else { return nil }
        while components.last == 0 { components.removeLast() }
        return components
    }
}

@MainActor
final class StudioUpdateController: ObservableObject {
    @Published var automaticallyChecks: Bool {
        didSet {
            UserDefaults.standard.set(automaticallyChecks, forKey: Self.automaticChecksKey)
            if !automaticallyChecks { pendingUpdate = nil }
            scheduleAutomaticCheck()
        }
    }
    @Published var includesPrereleases: Bool {
        didSet {
            UserDefaults.standard.set(includesPrereleases, forKey: Self.prereleaseChecksKey)
            pendingUpdate = nil
            scheduleAutomaticCheck()
        }
    }

    private static let automaticChecksKey = "automaticallyCheckForUpdates"
    private static let prereleaseChecksKey = "includePrereleaseUpdates"
    private static let lastNotifiedVersionKey = "lastNotifiedUpdateVersion"
    private static let checkInterval: TimeInterval = 24 * 60 * 60

    private var timer: Timer?
    private var isChecking = false
    private var manualCheckRequested = false
    private var isShowingResult = false
    private var pendingUpdate: StudioReleaseCheck?

    init() {
        automaticallyChecks = UserDefaults.standard.object(forKey: Self.automaticChecksKey) as? Bool ?? true
        includesPrereleases = UserDefaults.standard.bool(forKey: Self.prereleaseChecksKey)
    }

    var canCheckManually: Bool { !manualCheckRequested && !isShowingResult }
    private var lastCheckKey: String { includesPrereleases ? "lastPrereleaseUpdateCheck" : "lastUpdateCheck" }

    func checkManually() {
        guard canCheckManually else { return }
        manualCheckRequested = true
        check()
    }

    func applicationDidBecomeActive() {
        showPendingUpdate()
        scheduleAutomaticCheck()
    }

    private func scheduleAutomaticCheck() {
        timer?.invalidate()
        timer = nil
        guard automaticallyChecks, !isChecking else { return }

        if let lastCheck = UserDefaults.standard.object(forKey: lastCheckKey) as? Date {
            let elapsed = Date().timeIntervalSince(lastCheck)
            if elapsed >= 0, elapsed < Self.checkInterval {
                timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval - elapsed, repeats: false) { [weak self] _ in
                    Task { @MainActor in self?.scheduleAutomaticCheck() }
                }
                return
            }
        }
        check()
    }

    private func check() {
        guard !isChecking else { return }
        isChecking = true
        UserDefaults.standard.set(Date(), forKey: lastCheckKey)
        let checkedPrereleases = includesPrereleases

        Task {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            let result: StudioReleaseCheck?
            do { result = try await StudioReleaseCheck.check(currentVersion: version, includesPrereleases: checkedPrereleases) }
            catch { result = nil }

            isChecking = false
            if checkedPrereleases != includesPrereleases {
                if manualCheckRequested { check() }
                else { scheduleAutomaticCheck() }
                return
            }
            let manual = manualCheckRequested
            manualCheckRequested = false
            scheduleAutomaticCheck()

            if manual {
                pendingUpdate = nil
                showResult(result)
            } else if automaticallyChecks, let result {
                pendingUpdate = nil
                if case let .update(version, _, _) = result,
                   version != UserDefaults.standard.string(forKey: Self.lastNotifiedVersionKey) {
                    pendingUpdate = result
                    showPendingUpdate()
                }
            }
        }
    }

    private func showPendingUpdate() {
        guard NSApp.isActive, !isShowingResult, let pendingUpdate else { return }
        self.pendingUpdate = nil
        showResult(pendingUpdate)
    }

    private func showResult(_ result: StudioReleaseCheck?) {
        let alert = NSAlert()
        let releasePage: URL?
        switch result {
        case let .update(version, page, prerelease):
            releasePage = page
            UserDefaults.standard.set(version, forKey: Self.lastNotifiedVersionKey)
            alert.messageText = prerelease ? studioText("LEO Deck \(version) 测试版已发布") : studioText("LEO Deck \(version) 已发布")
            alert.informativeText = studioText("前往 GitHub Releases 查看并下载新版本。")
            alert.addButton(withTitle: studioText("前往下载"))
            alert.addButton(withTitle: studioText("稍后"))
        case .upToDate:
            releasePage = nil
            alert.messageText = studioText("当前已是最新版本")
        case .noPublishedRelease:
            releasePage = nil
            alert.messageText = includesPrereleases ? studioText("GitHub 上暂无可用版本") : studioText("GitHub 上暂无可用的正式版本")
        case nil:
            releasePage = nil
            alert.messageText = studioText("无法检查更新")
            alert.informativeText = studioText("请确认可以访问 GitHub，然后重试。")
        }
        if releasePage == nil { alert.addButton(withTitle: studioText("关闭")) }

        isShowingResult = true
        let dismiss: (NSApplication.ModalResponse) -> Void = { response in
            if response == .alertFirstButtonReturn, let releasePage { NSWorkspace.shared.open(releasePage) }
            self.isShowingResult = false
            self.showPendingUpdate()
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow, !(window is NSPanel), window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: dismiss)
        } else {
            dismiss(alert.runModal())
        }
    }
}
