import Foundation

/// nell sync settings, saved in `sync.json`. Neither value is a secret: the project id is a name and the
/// Firebase Web API key is a public identifier (security comes from the device login and Firestore rules).
public struct SyncConfig: Codable, Equatable, Sendable {
    public static let deviceID = "mac"
    public static let email = "mac-device@nell.invalid"

    public var projectID: String
    public var apiKey: String
    /// Total time per website too (asks each browser for its front tab's address; only the host is kept).
    public var trackSites: Bool

    public init(projectID: String = "", apiKey: String = "", trackSites: Bool = true) {
        self.projectID = projectID
        self.apiKey = apiKey
        self.trackSites = trackSites
    }

    private enum CodingKeys: String, CodingKey { case projectID, apiKey, trackSites }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(projectID: try c.decodeIfPresent(String.self, forKey: .projectID) ?? "",
                  apiKey: try c.decodeIfPresent(String.self, forKey: .apiKey) ?? "",
                  trackSites: try c.decodeIfPresent(Bool.self, forKey: .trackSites) ?? true)
    }

    public var isComplete: Bool {
        projectID.range(of: "^[a-z0-9-]{4,40}$", options: .regularExpression) != nil
            && apiKey.range(of: "^[A-Za-z0-9_-]{10,100}$", options: .regularExpression) != nil
    }

    /// Which Firebase account sync state belongs to. A new project id starts from a clean cursor; a new API key for
    /// the same project keeps the handled command ids (`SyncEngine`).
    public var accountID: String { "\(projectID)/\(apiKey)" }

    /// `~/Library/Application Support/SiteBlock/sync.json`.
    public static func defaultURL() -> URL {
        BlockListStore.defaultURL().deletingLastPathComponent().appendingPathComponent("sync.json")
    }
}

public enum SyncError: Error, Equatable, LocalizedError {
    case notConfigured
    case notSignedIn
    /// Firebase Auth refused (wrong password, revoked or expired sign-in). Carries Firebase's error code only.
    case auth(String)
    /// Firestore or the network said no.
    case http(Int, String)
    case badResponse

    public var errorDescription: String? {
        switch self {
        case .notConfigured: return "Enter the Firebase project id and Web API key first."
        case .notSignedIn: return "Not signed in to nell sync."
        case .auth(let message): return "Sign-in problem: \(message). Sign in again."
        case .http(let status, let message): return "Firestore said \(status): \(message)"
        case .badResponse: return "Unexpected reply from Firebase."
        }
    }

    /// Firebase's `error.message`, never the request.
    static func message(from body: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = json["error"] as? [String: Any], let message = error["message"] as? String else { return "no details" }
        return String(message.prefix(200))
    }
}

/// Where the refresh token lives: the Keychain in the app, memory in tests.
public protocol TokenStoring: AnyObject {
    func load() -> String?
    func save(_ token: String?) throws
}

public final class MemoryTokenStore: TokenStoring {
    public var token: String?
    public init(_ token: String? = nil) { self.token = token }
    public func load() -> String? { token }
    public func save(_ token: String?) throws { self.token = token }
}
