import AppKit
import Combine

enum StudioReleaseCheck: Equatable {
    case update(version: String, page: URL, prerelease: Bool = false)
    case upToDate
    case noPublishedRelease

    static let releasesPage = URL(string: "https://github.com/leoostudio/LEODeck/releases")!

    // A preview can later be promoted to stable under the same version.
    var notificationID: String? {
        guard case let .update(version, _, prerelease) = self else { return nil }
        return prerelease ? "preview-" + version : version
    }

    private struct Release: Decodable {
        let tagName: String
        let draft: Bool
        let prerelease: Bool

        var version: String { StudioReleaseCheck.version(forTag: tagName) }
    }

    enum Failure: Error {
        case authenticationRejected
        case rateLimited
        case httpStatus(Int)
        case invalidResponse
        case invalidVersion
    }

    static func check(currentVersion: String, includesPrereleases: Bool = false, accessToken: String? = nil,
                      session: URLSession? = nil) async throws -> Self {
        let releasesAPI = "https://api.github.com/repos/leoostudio/LEODeck/releases"
        let endpoint = URL(string: releasesAPI + (includesPrereleases ? "?per_page=30" : "/latest"))!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let session = session ?? (accessToken == nil ? .shared : StudioGitHubOAuth.ephemeralSession)
        if let accessToken { request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization") }
        let (data, response) = try await session.data(for: request,
                                                      delegate: accessToken == nil ? nil : StudioGitHubOAuth.redirectPolicy)
        guard let response = response as? HTTPURLResponse else { throw Failure.invalidResponse }
        if response.statusCode == 401, accessToken != nil { throw Failure.authenticationRejected }
        if response.statusCode == 404, !includesPrereleases { return .noPublishedRelease }
        if isRateLimited(response, data: data) {
            if !includesPrereleases,
               let result = try? await checkStableReleasePage(currentVersion: currentVersion, session: session) {
                return result
            }
            throw Failure.rateLimited
        }
        guard response.statusCode == 200 else { throw Failure.httpStatus(response.statusCode) }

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
        let tagPage = releasesPage.appendingPathComponent("tag").appendingPathComponent(latest.release.tagName)
        return .update(version: latest.release.version, page: tagPage,
                       prerelease: latest.release.prerelease)
    }

    private static func isRateLimited(_ response: HTTPURLResponse, data: Data) -> Bool {
        if response.statusCode == 429 { return true }
        guard response.statusCode == 403 else { return false }
        if response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0"
            || response.value(forHTTPHeaderField: "Retry-After") != nil { return true }
        let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        return (body?["message"] as? String)?.localizedCaseInsensitiveContains("rate limit") == true
    }

    private static func checkStableReleasePage(currentVersion: String, session: URLSession) async throws -> Self {
        let latestPage = releasesPage.appendingPathComponent("latest")
        var request = URLRequest(url: latestPage, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        let (_, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse, response.statusCode == 200,
              let page = response.url, page.scheme == releasesPage.scheme, page.host == releasesPage.host else {
            throw Failure.invalidResponse
        }
        // GitHub redirects to the release list when there is no stable release.
        if page.path == releasesPage.path { return .noPublishedRelease }
        let tagsPath = releasesPage.appendingPathComponent("tag").pathComponents
        guard page.pathComponents.dropLast().elementsEqual(tagsPath) else { throw Failure.invalidResponse }
        let version = version(forTag: page.lastPathComponent)
        guard let installed = versionComponents(currentVersion), let latest = versionComponents(version) else {
            throw Failure.invalidVersion
        }
        return installed.lexicographicallyPrecedes(latest) ? .update(version: version, page: page) : .upToDate
    }

    private static func version(forTag tag: String) -> String {
        tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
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

    private let githubOAuth: StudioGitHubOAuth?
    private let githubKeychain: StudioGitHubKeychain?
    @Published private var githubCredential: StudioGitHubCredential?
    @Published private var githubAuthorizationTask: Task<Void, Never>?
    @Published private(set) var githubDeviceCode: String?
    @Published private(set) var githubConnectionMessage: StudioMessage?
    private var githubConnectionRevision = UUID()

    private var timer: Timer?
    private var isChecking = false
    private var manualCheckRequested = false
    private var isShowingResult = false
    private var pendingUpdate: StudioReleaseCheck?

    init() {
        automaticallyChecks = UserDefaults.standard.object(forKey: Self.automaticChecksKey) as? Bool ?? true
        includesPrereleases = UserDefaults.standard.bool(forKey: Self.prereleaseChecksKey)
        let clientID = Bundle.main.object(forInfoDictionaryKey: "LEODeckGitHubOAuthClientID") as? String
        let oauth = StudioGitHubOAuth(clientID: clientID)
        githubOAuth = oauth
        githubKeychain = oauth.map { StudioGitHubKeychain(clientID: $0.clientID) }
        do { githubCredential = try githubKeychain?.read() }
        catch { githubConnectionMessage = Self.githubFailureMessage(error) }
    }

    var canCheckManually: Bool { !manualCheckRequested && !isShowingResult }
    var canConnectGitHub: Bool { githubOAuth != nil }
    var githubLogin: String? { githubCredential?.login }
    var isAuthorizingGitHub: Bool { githubAuthorizationTask != nil }

    private var lastCheckKey: String {
        let channelKey = includesPrereleases ? "lastPrereleaseUpdateCheck" : "lastUpdateCheck"
        return githubCredential == nil ? channelKey : channelKey + "WithGitHubAccount"
    }

    func connectGitHub() {
        guard let githubOAuth, let githubKeychain, !isAuthorizingGitHub, githubCredential == nil else { return }
        githubConnectionMessage = nil
        githubAuthorizationTask = Task {
            do {
                let challenge = try await githubOAuth.begin()
                try Task.checkCancellation()
                githubDeviceCode = challenge.userCode
                let credential = try await githubOAuth.complete(challenge)
                try Task.checkCancellation()
                try githubKeychain.save(credential)
                githubCredential = credential
                githubConnectionRevision = UUID()
                UserDefaults.standard.removeObject(forKey: lastCheckKey)
                scheduleAutomaticCheck()
            } catch {
                guard !Task.isCancelled else { return }
                githubConnectionMessage = Self.githubFailureMessage(error)
            }
            githubDeviceCode = nil
            githubAuthorizationTask = nil
        }
    }

    func cancelGitHubAuthorization() {
        githubAuthorizationTask?.cancel()
        githubAuthorizationTask = nil
        githubDeviceCode = nil
    }

    func disconnectGitHub() {
        do {
            try githubKeychain?.remove()
            githubCredential = nil
            githubConnectionRevision = UUID()
            githubConnectionMessage = nil
            scheduleAutomaticCheck()
        } catch {
            githubConnectionMessage = Self.githubFailureMessage(error)
        }
    }

    private static func githubFailureMessage(_ error: Error) -> StudioMessage {
        switch error {
        case StudioGitHubOAuth.Failure.configuration: "此版本的 GitHub OAuth 配置无效。"
        case StudioGitHubOAuth.Failure.expired: "GitHub 授权码已过期，请重新连接。"
        case StudioGitHubOAuth.Failure.denied: "GitHub 授权已拒绝。"
        case StudioGitHubOAuth.Failure.keychain: "无法访问 macOS 钥匙串中的 GitHub 凭据。"
        default: "无法完成 GitHub 授权，请稍后重试。"
        }
    }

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
        let checkedCredential = githubCredential
        let checkedRevision = githubConnectionRevision

        Task {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            let result: Result<StudioReleaseCheck, Error>
            do {
                result = .success(try await checkRelease(version: version, prereleases: checkedPrereleases,
                                                         credential: checkedCredential, revision: checkedRevision))
            } catch { result = .failure(error) }

            isChecking = false
            if checkedRevision == githubConnectionRevision, checkedCredential != nil,
               case .failure(StudioReleaseCheck.Failure.authenticationRejected) = result {
                githubCredential = nil
                githubConnectionRevision = UUID()
                do {
                    try githubKeychain?.remove()
                    githubConnectionMessage = "GitHub 授权已失效，请重新连接。"
                } catch {
                    githubConnectionMessage = Self.githubFailureMessage(error)
                }
                if manualCheckRequested || automaticallyChecks { check() }
                return
            }
            if checkedPrereleases != includesPrereleases || checkedRevision != githubConnectionRevision {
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
            } else if automaticallyChecks, case let .success(result) = result {
                pendingUpdate = nil
                if let id = result.notificationID,
                   id != UserDefaults.standard.string(forKey: Self.lastNotifiedVersionKey) {
                    pendingUpdate = result
                    showPendingUpdate()
                }
            }
        }
    }

    private func checkRelease(version: String, prereleases: Bool, credential: StudioGitHubCredential?,
                              revision: UUID) async throws -> StudioReleaseCheck {
        func fetch(_ token: String?) async throws -> StudioReleaseCheck {
            try await StudioReleaseCheck.check(currentVersion: version, includesPrereleases: prereleases, accessToken: token)
        }

        if let credential, let expiresAt = credential.expiresAt, expiresAt <= Date() {
            let refreshed = try await refreshGitHubCredential(credential, revision: revision)
            return try await fetch(refreshed.token)
        }
        do { return try await fetch(credential?.token) }
        catch StudioReleaseCheck.Failure.authenticationRejected {
            guard let credential else { throw StudioReleaseCheck.Failure.authenticationRejected }
            let refreshed = try await refreshGitHubCredential(credential, revision: revision)
            return try await fetch(refreshed.token)
        }
    }

    private func refreshGitHubCredential(_ credential: StudioGitHubCredential, revision: UUID) async throws -> StudioGitHubCredential {
        guard revision == githubConnectionRevision else { throw CancellationError() }
        guard let githubOAuth, let githubKeychain else { throw StudioReleaseCheck.Failure.authenticationRejected }
        let updated: StudioGitHubCredential
        do { updated = try await githubOAuth.refresh(credential) }
        catch StudioGitHubOAuth.Failure.expired { throw StudioReleaseCheck.Failure.authenticationRejected }
        guard revision == githubConnectionRevision else { throw CancellationError() }
        try githubKeychain.save(updated)
        githubCredential = updated
        return updated
    }

    private func showPendingUpdate() {
        guard NSApp.isActive, !isShowingResult, let pendingUpdate else { return }
        self.pendingUpdate = nil
        showResult(.success(pendingUpdate))
    }

    private func showResult(_ result: Result<StudioReleaseCheck, Error>) {
        let alert = NSAlert()
        let releasePage: URL?
        if case let .success(release) = result, let id = release.notificationID {
            UserDefaults.standard.set(id, forKey: Self.lastNotifiedVersionKey)
        }
        switch result {
        case let .success(.update(version, page, prerelease)):
            releasePage = page
            alert.messageText = prerelease ? studioText("LEO Deck \(version) 测试版已发布") : studioText("LEO Deck \(version) 已发布")
            alert.informativeText = studioText("前往 GitHub Releases 查看并下载新版本。")
            alert.addButton(withTitle: studioText("前往下载"))
            alert.addButton(withTitle: studioText("稍后"))
        case .success(.upToDate):
            releasePage = nil
            alert.messageText = studioText("当前已是最新版本")
        case .success(.noPublishedRelease):
            releasePage = nil
            alert.messageText = includesPrereleases ? studioText("GitHub 上暂无可用版本") : studioText("GitHub 上暂无可用的正式版本")
        case let .failure(error):
            releasePage = StudioReleaseCheck.releasesPage
            alert.messageText = studioText("无法检查更新")
            alert.informativeText = failureMessage(error)
            alert.addButton(withTitle: studioText("查看 GitHub 发布页"))
            alert.addButton(withTitle: studioText("关闭"))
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

    private func failureMessage(_ error: Error) -> String {
        switch error {
        case StudioReleaseCheck.Failure.rateLimited:
            githubCredential == nil
                ? studioText("GitHub 暂时限制了当前网络的更新查询。请稍后重试，或直接查看发布页。")
                : studioText("GitHub 暂时限制了当前账号的更新查询。请稍后重试，或直接查看发布页。")
        case let StudioReleaseCheck.Failure.httpStatus(status):
            studioText("GitHub 更新接口返回 HTTP \(status)。请稍后重试，或直接查看发布页。")
        case let error as URLError where error.code == .timedOut:
            studioText("连接 GitHub 超时。请检查网络连接后重试。")
        case is URLError:
            studioText("无法连接到 GitHub 更新接口。请检查网络连接后重试。")
        case let failure as StudioGitHubOAuth.Failure:
            studioText(Self.githubFailureMessage(failure))
        default:
            studioText("无法读取更新版本信息。请直接查看 GitHub 发布页。")
        }
    }
}
