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

/// The two Firestore calls nell sync needs. A protocol so `SyncEngine` tests use a fake.
@MainActor
public protocol FirestoreAPI: AnyObject {
    func commit(_ writes: [FirestoreWrite]) async throws
    /// Commands with `createdAt >= since`, ordered by (`createdAt`, id), starting after `after` when given.
    func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> [FirestoreDocument]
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

    public func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> [FirestoreDocument] {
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
        let data = try await post(":runQuery", query)
        guard let rows = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { throw SyncError.badResponse }
        return rows.compactMap { row in
            guard let doc = row["document"] as? [String: Any], let name = doc["name"] as? String,
                  let id = name.split(separator: "/").last else { return nil }
            return FirestoreDocument(id: String(id), fields: FirestoreFields.parse(doc["fields"]))
        }
    }

    private func post(_ suffix: String, _ body: [String: Any]) async throws -> Data {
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
        return response.body
    }
}
