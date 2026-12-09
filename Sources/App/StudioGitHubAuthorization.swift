import Foundation
import Security

struct StudioGitHubCredential: Codable, Equatable {
    let login: String
    let token: String
    var refreshToken: String? = nil
    var expiresAt: Date? = nil

    static func isValidToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 4096 && token.utf8.allSatisfy { (33...126).contains($0) }
    }
}

struct StudioGitHubOAuth {
    static let verificationPage = URL(string: "https://github.com/login/device")!
    static let ephemeralSession = URLSession(configuration: .ephemeral)
    static let redirectPolicy = StudioGitHubRedirectPolicy()

    struct Challenge {
        let userCode: String
        fileprivate let deviceCode: String
        fileprivate let interval: Duration
        fileprivate let deadline: ContinuousClock.Instant
    }

    enum Failure: Error {
        case configuration
        case expired
        case denied
        case invalidResponse
        case keychain
    }

    private struct DeviceResponse: Decodable {
        let deviceCode: String?
        let userCode: String?
        let expiresIn: Int?
        let interval: Int?
        let error: String?
    }

    private struct TokenResponse: Decodable {
        let accessToken: String?
        let refreshToken: String?
        let expiresIn: Int?
        let tokenType: String?
        let scope: String?
        let error: String?
        let interval: Int?
    }

    private struct Account: Decodable {
        let login: String
    }

    let clientID: String
    private let session: URLSession

    init?(clientID: String?, session: URLSession = Self.ephemeralSession) {
        guard let id = clientID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
              id.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        self.clientID = id
        self.session = session
    }

    func begin() async throws -> Challenge {
        let response: DeviceResponse = try await post(to: "/login/device/code", parameters: ["scope": ""])
        if let error = response.error { throw Self.failure(for: error) }
        guard let code = response.deviceCode, !code.isEmpty,
              let userCode = response.userCode, !userCode.isEmpty,
              let expiresIn = response.expiresIn, expiresIn > 0,
              let interval = response.interval, interval > 0 else { throw Failure.invalidResponse }
        return Challenge(userCode: userCode, deviceCode: code, interval: .seconds(interval),
                         deadline: .now + .seconds(expiresIn))
    }

    func complete(_ challenge: Challenge) async throws -> StudioGitHubCredential {
        var interval = challenge.interval
        while true {
            try await Task.sleep(until: min(.now + interval, challenge.deadline), clock: .continuous)
            guard ContinuousClock.now < challenge.deadline else { throw Failure.expired }
            let response: TokenResponse
            do {
                response = try await post(to: "/login/oauth/access_token", parameters: [
                    "device_code": challenge.deviceCode,
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code"
                ])
            } catch let error as URLError where error.code == .timedOut {
                interval *= 2
                continue
            }
            switch response.error {
            case "authorization_pending":
                continue
            case "slow_down":
                interval = max(interval + .seconds(5), .seconds(response.interval ?? 0))
            case let error?:
                throw Self.failure(for: error)
            case nil:
                return try await credential(from: response)
            }
        }
    }

    func refresh(_ credential: StudioGitHubCredential) async throws -> StudioGitHubCredential {
        guard let refreshToken = credential.refreshToken else { throw Failure.expired }
        let response: TokenResponse = try await post(to: "/login/oauth/access_token", parameters: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken
        ])
        if let error = response.error { throw Self.failure(for: error) }
        guard response.refreshToken != nil else { throw Failure.invalidResponse }
        return try await self.credential(from: response, knownLogin: credential.login)
    }

    private func credential(from response: TokenResponse, knownLogin: String? = nil) async throws -> StudioGitHubCredential {
        guard let token = response.accessToken, StudioGitHubCredential.isValidToken(token),
              response.tokenType?.lowercased() == "bearer", (response.scope ?? "").isEmpty,
              response.refreshToken.map(StudioGitHubCredential.isValidToken) ?? true else {
            throw Failure.invalidResponse
        }
        let expiry = response.expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) }
        let login = if let knownLogin { knownLogin } else { try await accountLogin(using: token) }
        return StudioGitHubCredential(login: login, token: token, refreshToken: response.refreshToken, expiresAt: expiry)
    }

    private func accountLogin(using token: String) async throws -> String {
        var request = URLRequest(url: URL(string: "https://api.github.com/user")!, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request, delegate: Self.redirectPolicy)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure.invalidResponse }
        let account = try JSONDecoder().decode(Account.self, from: data)
        guard !account.login.isEmpty else { throw Failure.invalidResponse }
        return account.login
    }

    private func post<Response: Decodable>(to path: String, parameters: [String: String]) async throws -> Response {
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "client_id", value: clientID)] + parameters.map {
            URLQueryItem(name: $0.key, value: $0.value)
        }
        var request = URLRequest(url: URL(string: "https://github.com" + path)!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncodedQuery.map { Data($0.replacingOccurrences(of: "+", with: "%2B").utf8) }
        let (data, response) = try await session.data(for: request, delegate: Self.redirectPolicy)
        guard let status = (response as? HTTPURLResponse)?.statusCode, status == 200 || (400...499).contains(status) else {
            throw Failure.invalidResponse
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Response.self, from: data)
    }

    private static func failure(for code: String) -> Failure {
        switch code {
        case "expired_token", "token_expired", "bad_refresh_token", "invalid_grant": .expired
        case "access_denied": .denied
        case "incorrect_client_credentials", "device_flow_disabled": .configuration
        default: .invalidResponse
        }
    }
}

final class StudioGitHubRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let url = request.url, url.scheme == "https", url.host == task.originalRequest?.url?.host,
              (url.port ?? 443) == 443, url.user == nil, url.password == nil else { return nil }
        return request
    }
}

struct StudioGitHubKeychain {
    let clientID: String
    private static let service = (Bundle.main.bundleIdentifier ?? "LEODeck") + ".github-updates"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service,
         kSecAttrAccount as String: clientID]
    }

    func read() throws -> StudioGitHubCredential? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let credential = try? JSONDecoder().decode(StudioGitHubCredential.self, from: data),
              StudioGitHubCredential.isValidToken(credential.token), !credential.login.isEmpty,
              credential.refreshToken.map(StudioGitHubCredential.isValidToken) ?? true else {
            throw StudioGitHubOAuth.Failure.keychain
        }
        return credential
    }

    func save(_ credential: StudioGitHubCredential) throws {
        let data = try JSONEncoder().encode(credential)
        var item = query
        item[kSecValueData as String] = data
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else { throw StudioGitHubOAuth.Failure.keychain }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw StudioGitHubOAuth.Failure.keychain }
    }
}
