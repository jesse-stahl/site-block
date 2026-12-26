import Foundation

/// Firebase Auth for this Mac's own limited login (`mac-device@nell.invalid`, claim `device: "mac"`).
/// The password is typed once; only the refresh token is kept.
@MainActor
public final class DeviceAuth {

    /// Refresh when less than this is left on the ID token.
    public static let refreshMargin: TimeInterval = 300

    private let config: SyncConfig
    private let transport: HTTPTransport
    private let tokens: TokenStoring
    private let clock: () -> Date
    private var cached: (token: String, expires: Date)?
    /// Bumped by every sign-in and sign-out. A reply that arrives for an older session is dropped: it saves no
    /// token, caches nothing and returns nothing, so a refresh racing a sign-out can't sign this Mac back in.
    public private(set) var session = 0

    public init(config: SyncConfig, transport: HTTPTransport, tokens: TokenStoring, clock: @escaping () -> Date = { Date() }) {
        self.config = config
        self.transport = transport
        self.tokens = tokens
        self.clock = clock
    }

    public var isSignedIn: Bool { tokens.load() != nil }

    public func signIn(password: String) async throws {
        guard config.isComplete else { throw SyncError.notConfigured }
        session += 1
        let current = session
        let payload: [String: Any] = ["email": SyncConfig.email, "password": password, "returnSecureToken": true]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let json = try await post("https://identitytoolkit.googleapis.com/v1/accounts:signInWithPassword?key=\(Self.encode(config.apiKey))",
                                  contentType: "application/json", body: body)
        guard current == session else { throw SyncError.notSignedIn }
        guard let id = json["idToken"] as? String, let refresh = json["refreshToken"] as? String else { throw SyncError.badResponse }
        try tokens.save(refresh)
        cached = (id, clock().addingTimeInterval(Self.lifetime(json["expiresIn"])))
    }

    /// A valid ID token, refreshed when it has less than 5 minutes left.
    public func idToken() async throws -> String {
        if let cached, cached.expires.timeIntervalSince(clock()) > Self.refreshMargin { return cached.token }
        guard config.isComplete else { throw SyncError.notConfigured }
        guard let refresh = tokens.load() else { throw SyncError.notSignedIn }
        let current = session
        let json: [String: Any]
        do {
            json = try await post("https://securetoken.googleapis.com/v1/token?key=\(Self.encode(config.apiKey))",
                                  contentType: "application/x-www-form-urlencoded",
                                  body: Data("grant_type=refresh_token&refresh_token=\(Self.encode(refresh))".utf8))
        } catch SyncError.auth(let message) {
            guard current == session else { throw SyncError.notSignedIn }
            // The refresh token was revoked (password reset, user disabled): sign in again.
            try? tokens.save(nil)
            throw SyncError.auth(message)
        }
        guard current == session else { throw SyncError.notSignedIn }
        guard let id = json["id_token"] as? String else { throw SyncError.badResponse }
        if let next = json["refresh_token"] as? String, next != refresh { try tokens.save(next) }
        cached = (id, clock().addingTimeInterval(Self.lifetime(json["expires_in"])))
        return id
    }

    /// Drops the cached ID token (after a 401), so the next call refreshes.
    public func invalidate() { cached = nil }

    public func signOut() throws {
        session += 1
        cached = nil
        try tokens.save(nil)
    }

    private func post(_ url: String, contentType: String, body: Data) async throws -> [String: Any] {
        guard let target = URL(string: url) else { throw SyncError.badResponse }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let response = try await transport.send(request)
        guard (200..<300).contains(response.status) else {
            if [400, 401, 403].contains(response.status) { throw SyncError.auth(SyncError.message(from: response.body)) }
            throw SyncError.http(response.status, SyncError.message(from: response.body))
        }
        guard let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any] else { throw SyncError.badResponse }
        return json
    }

    static func lifetime(_ value: Any?) -> TimeInterval {
        if let s = value as? String, let n = TimeInterval(s) { return n }
        if let n = value as? NSNumber { return n.doubleValue }
        return 3600
    }

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }
}
