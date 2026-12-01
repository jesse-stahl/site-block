import Foundation

public struct FirestoreWrite: Equatable, Sendable {
    /// Relative to `…/documents`, e.g. `devices/mac/usage/2026-12-01T13`.
    public let path: String
    public let fields: [String: FirestoreValue]
    /// A field set to the server's time (the rules require server time for lastSeenAt, submittedAt, appliedAt).
    public let serverTimeField: String?
    /// Create only: fails if the document exists (acks).
    public let mustNotExist: Bool

    public init(path: String, fields: [String: FirestoreValue], serverTimeField: String? = nil, mustNotExist: Bool = false) {
        self.path = path
        self.fields = fields
        self.serverTimeField = serverTimeField
        self.mustNotExist = mustNotExist
    }
}

public struct FirestoreDocument: Equatable, Sendable {
    public let id: String
    public let fields: [String: FirestoreValue]

    public init(id: String, fields: [String: FirestoreValue]) {
        self.id = id
        self.fields = fields
    }
}

/// Where a page of commands ended: the last document's `createdAt` and id. Commands are ordered by both, so
/// paging from here never skips or repeats one, even when many share a timestamp.
public struct CommandCursor: Equatable, Sendable {
    public let createdAt: Int64
    public let id: String

    public init(createdAt: Int64, id: String) {
        self.createdAt = createdAt
        self.id = id
    }
}

/// One page of commands and the server's time when it was read.
public struct CommandPage: Equatable, Sendable {
    public let documents: [FirestoreDocument]
    /// Firestore's `readTime`, or the reply's HTTP `Date` header; nil if neither came back. Trusted over the Mac's
    /// clock, which the user can set.
    public let serverTime: Date?

    public init(documents: [FirestoreDocument], serverTime: Date?) {
        self.documents = documents
        self.serverTime = serverTime
    }
}

/// The Firestore calls nell sync needs. A protocol so `SyncEngine` tests use a fake.
@MainActor
public protocol FirestoreAPI: AnyObject {
    func commit(_ writes: [FirestoreWrite]) async throws
    /// Commands with `createdAt >= since`, ordered by (`createdAt`, id), starting after `after` when given.
    func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> CommandPage
    /// Which of these command ids this Mac has already acked (`devices/mac/acks/{id}` exists).
    func ackedIDs(_ ids: [String]) async throws -> Set<String>
}

/// Firestore over REST with this Mac's ID token. Reads `block_commands`; writes only its own `devices/mac` subtree
/// (the rules refuse anything else).
@MainActor
public final class FirestoreClient: FirestoreAPI {

    private let projectID: String
    private let transport: HTTPTransport
    private let token: () async throws -> String
    private let onUnauthorized: () -> Void

    public init(projectID: String, transport: HTTPTransport, token: @escaping () async throws -> String,
                onUnauthorized: @escaping () -> Void = {}) {
        self.projectID = projectID
        self.transport = transport
        self.token = token
        self.onUnauthorized = onUnauthorized
    }

    private var root: String { "projects/\(projectID)/databases/(default)/documents" }

    public func commit(_ writes: [FirestoreWrite]) async throws {
        let body: [String: Any] = ["writes": writes.map { w -> [String: Any] in
            let update: [String: Any] = ["name": "\(root)/\(w.path)", "fields": FirestoreFields.json(w.fields)]
            var write: [String: Any] = ["update": update]
            if let field = w.serverTimeField {
                write["updateTransforms"] = [["fieldPath": field, "setToServerValue": "REQUEST_TIME"]]
            }
            if w.mustNotExist { write["currentDocument"] = ["exists": false] }
            return write
        }]
        _ = try await post(":commit", body)
    }

    public func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> CommandPage {
        let filter: [String: Any] = [
            "field": ["fieldPath": "createdAt"], "op": "GREATER_THAN_OR_EQUAL", "value": ["integerValue": String(createdAt)],
        ]
        let order: [[String: Any]] = [
            ["field": ["fieldPath": "createdAt"], "direction": "ASCENDING"],
            ["field": ["fieldPath": "__name__"], "direction": "ASCENDING"],
        ]
        var structured: [String: Any] = [
            "from": [["collectionId": "block_commands"]],
            "where": ["fieldFilter": filter],
            "orderBy": order,
            "limit": limit,
        ]
        if let after {
            // before: false = start just after this (createdAt, document) position.
            structured["startAt"] = ["values": [["integerValue": String(after.createdAt)],
                                                ["referenceValue": "\(root)/block_commands/\(after.id)"]], "before": false]
        }
        let query: [String: Any] = ["structuredQuery": structured]
        let response = try await post(":runQuery", query)
        guard let rows = (try? JSONSerialization.jsonObject(with: response.body)) as? [[String: Any]] else { throw SyncError.badResponse }
        let documents = rows.compactMap { row -> FirestoreDocument? in
            guard let doc = row["document"] as? [String: Any], let name = doc["name"] as? String,
                  let id = name.split(separator: "/").last else { return nil }
            return FirestoreDocument(id: String(id), fields: FirestoreFields.parse(doc["fields"]))
        }
        let readTime = rows.lazy.compactMap { ($0["readTime"] as? String).flatMap(Self.parseTimestamp) }.first
        return CommandPage(documents: documents, serverTime: readTime ?? response.header("Date").flatMap(Self.parseHTTPDate))
    }

    /// An RFC 3339 timestamp as Firestore writes it (`2026-12-01T12:00:05.123456789Z`, up to nanoseconds).
    static func parseTimestamp(_ text: String) -> Date? {
        var base = Substring(text)
        var fraction: TimeInterval = 0
        if let dot = text.firstIndex(of: ".") {
            let digits = text[text.index(after: dot)...].prefix { $0.isNumber }
            fraction = TimeInterval("0." + digits) ?? 0
            base = text[..<dot] + text[digits.endIndex...]
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: String(base)).map { $0.addingTimeInterval(fraction) }
    }

    /// An HTTP `Date` header (`Tue, 01 Dec 2026 12:00:05 GMT`).
    static func parseHTTPDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    public func ackedIDs(_ ids: [String]) async throws -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let names = ids.map { "\(root)/devices/\(SyncConfig.deviceID)/acks/\($0)" }
        let response = try await post(":batchGet", ["documents": names])
        guard let rows = (try? JSONSerialization.jsonObject(with: response.body)) as? [[String: Any]] else { throw SyncError.badResponse }
        let found = rows.compactMap { row -> String? in
            guard let doc = row["found"] as? [String: Any], let name = doc["name"] as? String,
                  let id = name.split(separator: "/").last else { return nil }
            return String(id)
        }
        return Set(found).intersection(ids)
    }

    private func post(_ suffix: String, _ body: [String: Any]) async throws -> HTTPResponse {
        guard let url = URL(string: "https://firestore.googleapis.com/v1/\(root)\(suffix)") else { throw SyncError.badResponse }
        let bearer = try await token()
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let response = try await transport.send(request)
        if response.status == 401 { onUnauthorized() }
        guard (200..<300).contains(response.status) else {
            throw SyncError.http(response.status, SyncError.message(from: response.body))
        }
        return response
    }
}
