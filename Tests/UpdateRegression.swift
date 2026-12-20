import Foundation
import Synchronization

extension MaintenanceSmoke {
    static func verifyUpdateChecks() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReleaseFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        func query(tag: String, draft: Bool = false, prerelease: Bool = false, status: Int = 200) async throws -> StudioReleaseCheck {
            ReleaseFixture.response.withLock {
                $0 = (status, Data("""
                    {"tag_name":"\(tag)","draft":\(draft),"prerelease":\(prerelease),"html_url":"https://example.invalid"}
                    """.utf8))
            }
            return try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
        }

        let newer = try await query(tag: "v0.10.0")
        let releasePage = URL(string: "https://github.com/leoostudio/LEODeck/releases/tag/v0.10.0")!
        check(newer == .update(version: "0.10.0", page: releasePage), "checks numeric versions and opens the official release page")
        let same = try await query(tag: "v0.2")
        let older = try await query(tag: "0.1.9")
        check(same == .upToDate && older == .upToDate, "equal and older releases do not offer updates")
        let draft = try await query(tag: "v9.0.0", draft: true)
        let preview = try await query(tag: "v9.0.0-rc.1", prerelease: true)
        let missing = try await query(tag: "", status: 404)
        check(draft == .noPublishedRelease && preview == .noPublishedRelease && missing == .noPublishedRelease,
              "drafts, prereleases, and missing releases do not offer updates")
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
            fatalError("A missing release list must report its HTTP status")
        } catch StudioReleaseCheck.Failure.httpStatus(404) {}
        ReleaseFixture.response.withLock { $0 = (200, Data("[]".utf8)) }
        let empty = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
        check(empty == .noPublishedRelease, "an empty release list means no published releases")
        ReleaseFixture.response.withLock {
            $0 = (200, Data("""
                [{"tag_name":"v0.3.0","draft":false,"prerelease":false},
                 {"tag_name":"v0.10.0","draft":false,"prerelease":true},
                 {"tag_name":"v9.0.0","draft":true,"prerelease":true}]
                """.utf8))
        }
        let optedIn = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
        check(optedIn == .update(version: "0.10.0", page: releasePage, prerelease: true),
              "the prerelease channel selects the newest eligible release")
        check(optedIn.notificationID != nil && newer.notificationID == "0.10.0"
              && optedIn.notificationID != newer.notificationID && same.notificationID == nil,
              "seeing a preview does not suppress the same version's stable release notification")
        let alreadyInstalled = try await StudioReleaseCheck.check(currentVersion: "0.10.0", includesPrereleases: true, session: session)
        check(alreadyInstalled == .upToDate, "an installed prerelease does not report itself as an update")
        let fixtureToken = "test-oauth-token"
        ReleaseFixture.authorization.withLock { $0 = "Bearer \(fixtureToken)" }
        let authenticatedPreview = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true,
                                                                      accessToken: fixtureToken, session: session)
        check(authenticatedPreview == optedIn, "prerelease checks use GitHub authorization when connected")
        ReleaseFixture.response.withLock { $0 = (200, Data(#"{"tag_name":"v0.10.0","draft":false,"prerelease":false}"#.utf8)) }
        let authenticatedStable = try await StudioReleaseCheck.check(currentVersion: "0.2.0", accessToken: fixtureToken, session: session)
        check(authenticatedStable == newer, "stable checks use GitHub authorization when connected")
        ReleaseFixture.response.withLock { $0 = (401, Data()) }
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", accessToken: fixtureToken, session: session)
            fatalError("A rejected GitHub token must be distinguished from other update failures")
        } catch StudioReleaseCheck.Failure.authenticationRejected {}
        ReleaseFixture.authorization.withLock { $0 = nil }
        for (tag, status) in [("v0..3", 200), ("v9.0.0", 429)] {
            do {
                _ = try await query(tag: tag, status: status)
                fatalError("Invalid release data and rate limits should report errors")
            } catch { continue }
        }
        let releasesPage = StudioReleaseCheck.releasesPage
        ReleaseFixture.response.withLock { $0 = (403, Data(#"{"message":"API rate limit exceeded"}"#.utf8)) }
        ReleaseFixture.stableReleasePage.withLock { $0 = releasePage }
        let fallback = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
        check(fallback == newer, "an API rate limit falls back to the latest stable release page")
        ReleaseFixture.authorization.withLock { $0 = "Bearer \(fixtureToken)" }
        let authenticatedFallback = try await StudioReleaseCheck.check(currentVersion: "0.2.0", accessToken: fixtureToken, session: session)
        check(authenticatedFallback == newer, "the public release page fallback does not receive the bearer token")
        ReleaseFixture.authorization.withLock { $0 = nil }
        let fallbackCurrent = try await StudioReleaseCheck.check(currentVersion: "0.10.0", session: session)
        check(fallbackCurrent == .upToDate, "the stable release fallback does not offer the installed version")
        ReleaseFixture.stableReleasePage.withLock { $0 = releasesPage }
        let fallbackMissing = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
        check(fallbackMissing == .noPublishedRelease, "redirecting to the release list means there is no stable release")
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", includesPrereleases: true, session: session)
            fatalError("A stable release page cannot resolve a prerelease check")
        } catch StudioReleaseCheck.Failure.rateLimited {}
        ReleaseFixture.stableReleasePage.withLock { $0 = URL(string: "https://github.com/login") }
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
            fatalError("An unexpected redirect cannot resolve a stable release check")
        } catch StudioReleaseCheck.Failure.rateLimited {}
        ReleaseFixture.response.withLock { $0 = (403, Data(#"{"message":"Forbidden"}"#.utf8)) }
        do {
            _ = try await StudioReleaseCheck.check(currentVersion: "0.2.0", session: session)
            fatalError("An unrelated HTTP 403 must report its status")
        } catch StudioReleaseCheck.Failure.httpStatus(403) {}
        print("PASS GitHub release checks and version ordering")
    }

    static func verifyGitHubAuthorization() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubOAuthFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        check(StudioGitHubOAuth(clientID: nil, session: session) == nil, "OAuth is optional")
        check(StudioGitHubOAuth(clientID: "$(LEODECK_GITHUB_OAUTH_CLIENT_ID)", session: session) == nil,
              "an unexpanded build setting cannot enable OAuth")
        guard let oauth = StudioGitHubOAuth(clientID: "Iv1.fixture", session: session) else {
            fatalError("A configured OAuth client ID must be accepted")
        }

        GitHubOAuthFixture.tokenReplies.withLock {
            $0 = [(200, #"{"error":"authorization_pending"}"#),
                  (200, #"{"access_token":"test-oauth-token","token_type":"bearer","scope":""}"#)]
        }
        GitHubOAuthFixture.timeoutNextTokenRequest.withLock { $0 = true }
        let challenge = try await oauth.begin()
        check(challenge.userCode == "TEST-CODE", "displays the verification code returned by GitHub")
        let credential = try await oauth.complete(challenge)
        check(credential == StudioGitHubCredential(login: "fixture-login", token: "test-oauth-token"),
              "polls again after a timeout and identifies the authorized GitHub account")

        GitHubOAuthFixture.tokenReplies.withLock {
            $0 = [(200, #"{"access_token":"new-token","token_type":"bearer","scope":"","refresh_token":"new-refresh","expires_in":3600}"#)]
        }
        let expiring = StudioGitHubCredential(login: credential.login, token: credential.token, refreshToken: "test-refresh")
        let renewed = try await oauth.refresh(expiring)
        check(renewed.login == credential.login && renewed.token == "new-token" && renewed.refreshToken == "new-refresh"
              && (renewed.expiresAt ?? .distantPast) > Date(),
              "renewing an expiring token preserves the account and rotates both tokens")
        GitHubOAuthFixture.tokenReplies.withLock { $0 = [(400, #"{"error":"bad_refresh_token"}"#)] }
        do {
            _ = try await oauth.refresh(expiring)
            fatalError("A rejected refresh token requires reconnecting")
        } catch StudioGitHubOAuth.Failure.expired {}

        GitHubOAuthFixture.tokenReplies.withLock { $0 = [(400, #"{"error":"access_denied"}"#)] }
        do {
            _ = try await oauth.complete(oauth.begin())
            fatalError("A denied authorization cannot connect GitHub")
        } catch StudioGitHubOAuth.Failure.denied {}

        GitHubOAuthFixture.tokenReplies.withLock {
            $0 = [(200, #"{"access_token":"test-oauth-token","token_type":"bearer","scope":"repo"}"#)]
        }
        do {
            _ = try await oauth.complete(oauth.begin())
            fatalError("An OAuth token with extra permissions cannot be used for public releases")
        } catch StudioGitHubOAuth.Failure.invalidResponse {}
        print("PASS GitHub OAuth device flow, token renewal, account identity, and minimal scopes")
    }
}

private final class ReleaseFixture: URLProtocol, @unchecked Sendable {
    static let response = Mutex((status: 404, body: Data()))
    static let stableReleasePage = Mutex<URL?>(nil)
    static let authorization = Mutex<String?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let releasesURL = "https://api.github.com/repos/leoostudio/LEODeck/releases"
        if request.url == StudioReleaseCheck.releasesPage.appendingPathComponent("latest"),
           request.httpMethod == "HEAD", request.value(forHTTPHeaderField: "Authorization") == nil,
           let page = Self.stableReleasePage.withLock({ $0 }) {
            sendResponse(url: page, status: 200, body: Data())
            return
        }
        guard let url = request.url, [releasesURL + "/latest", releasesURL + "?per_page=30"].contains(url.absoluteString),
              request.value(forHTTPHeaderField: "Accept") == "application/vnd.github+json",
              request.value(forHTTPHeaderField: "Authorization") == Self.authorization.withLock({ $0 }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, body) = Self.response.withLock { $0 }
        sendResponse(url: url, status: status, body: body)
    }

    private func sendResponse(url: URL, status: Int, body: Data) {
        let reply = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class GitHubOAuthFixture: URLProtocol, @unchecked Sendable {
    static let tokenReplies = Mutex<[(Int, String)]>([])
    static let timeoutNextTokenRequest = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return fail() }
        if url.absoluteString == "https://api.github.com/user" {
            guard request.httpMethod == "GET",
                  request.value(forHTTPHeaderField: "Authorization") == "Bearer test-oauth-token" else { return fail() }
            return sendResponse(url: url, status: 200, body: #"{"login":"fixture-login"}"#)
        }
        guard request.httpMethod == "POST", request.value(forHTTPHeaderField: "Accept") == "application/json",
              request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
              let body = requestBody(), let form = URLComponents(string: "?" + String(decoding: body, as: UTF8.self)),
              let items = form.queryItems, items.contains(URLQueryItem(name: "client_id", value: "Iv1.fixture")) else {
            return fail()
        }
        switch url.absoluteString {
        case "https://github.com/login/device/code":
            guard items.count == 2, items.contains(URLQueryItem(name: "scope", value: "")) else { return fail() }
            sendResponse(url: url, status: 200, body: """
                {"device_code":"test-device-code","user_code":"TEST-CODE","expires_in":30,"interval":1}
                """)
        case "https://github.com/login/oauth/access_token":
            let authorizing = items.contains(URLQueryItem(name: "device_code", value: "test-device-code"))
                && items.contains(URLQueryItem(name: "grant_type", value: "urn:ietf:params:oauth:grant-type:device_code"))
            let refreshing = items.contains(URLQueryItem(name: "refresh_token", value: "test-refresh"))
                && items.contains(URLQueryItem(name: "grant_type", value: "refresh_token"))
            guard items.count == 3, authorizing || refreshing else { return fail() }
            let timesOut = Self.timeoutNextTokenRequest.withLock { isPending in
                let shouldTimeout = isPending
                isPending = false
                return shouldTimeout
            }
            if timesOut {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
            guard let (status, body) = Self.tokenReplies.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) else {
                return fail()
            }
            sendResponse(url: url, status: status, body: body)
        default:
            fail()
        }
    }

    private func requestBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func sendResponse(url: URL, status: Int, body: String) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func fail() {
        client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
    }

    override func stopLoading() {}
}
