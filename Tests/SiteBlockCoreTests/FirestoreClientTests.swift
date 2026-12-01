import XCTest
@testable import SiteBlockCore

@MainActor
final class FirestoreClientTests: XCTestCase {

    func testCommitSendsUpdatesTransformsAndPreconditions() async throws {
        let http = FakeTransport()
        http.replies = [(200, "{}")]
        let client = FirestoreClient(projectID: "nell-abc", transport: http, token: { "id1" })
        try await client.commit([FirestoreWrite(path: "devices/mac/acks/c1", fields: ["result": .string("applied")],
                                                serverTimeField: "appliedAt", mustNotExist: true)])
        XCTAssertEqual(http.requests[0].url?.absoluteString,
                       "https://firestore.googleapis.com/v1/projects/nell-abc/databases/(default)/documents:commit")
        XCTAssertEqual(http.requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer id1")
        let write = (http.body(0)["writes"] as? [[String: Any]])?.first
        let update = write?["update"] as? [String: Any]
        XCTAssertEqual(update?["name"] as? String, "projects/nell-abc/databases/(default)/documents/devices/mac/acks/c1")
        XCTAssertEqual(FirestoreFields.parse(update?["fields"]), ["result": .string("applied")])
        XCTAssertEqual(write?["updateTransforms"] as? [[String: String]], [["fieldPath": "appliedAt", "setToServerValue": "REQUEST_TIME"]])
        XCTAssertEqual(write?["currentDocument"] as? [String: Bool], ["exists": false])
    }

    func testAPlainWriteHasNoPrecondition() async throws {
        let http = FakeTransport()
        http.replies = [(200, "{}")]
        let client = FirestoreClient(projectID: "nell-abc", transport: http, token: { "id1" })
        try await client.commit([FirestoreWrite(path: "devices/mac", fields: ["kind": .string("mac")], serverTimeField: "lastSeenAt")])
        let write = (http.body(0)["writes"] as? [[String: Any]])?.first
        XCTAssertNil(write?["currentDocument"])
    }

    func testCommandsQueryFromACursorAndKeepsOnlyDocuments() async throws {
        let http = FakeTransport()
        http.replies = [(200, #"[{"readTime":"2026-12-01T00:00:00Z"},{"document":{"name":"projects/nell-abc/databases/(default)/documents/block_commands/c9","fields":{"type":{"stringValue":"blocking_on"},"createdAt":{"integerValue":"5000"}}}}]"#)]
        let client = FirestoreClient(projectID: "nell-abc", transport: http, token: { "id1" })
        let docs = try await client.commands(since: 4000, after: nil, limit: 200)
        XCTAssertEqual(docs, [FirestoreDocument(id: "c9", fields: ["type": .string("blocking_on"), "createdAt": .integer(5000)])])
        XCTAssertEqual(http.requests[0].url?.absoluteString,
                       "https://firestore.googleapis.com/v1/projects/nell-abc/databases/(default)/documents:runQuery")
        let query = http.body(0)["structuredQuery"] as? [String: Any]
        let filter = (query?["where"] as? [String: Any])?["fieldFilter"] as? [String: Any]
        XCTAssertEqual((filter?["value"] as? [String: String])?["integerValue"], "4000")
        XCTAssertEqual(filter?["op"] as? String, "GREATER_THAN_OR_EQUAL")
        XCTAssertEqual(query?["limit"] as? Int, 200)
    }

    func testUnauthorizedDropsTheCachedToken() async {
        let http = FakeTransport()
        http.replies = [(401, #"{"error":{"message":"UNAUTHENTICATED"}}"#)]
        var cleared = false
        let client = FirestoreClient(projectID: "nell-abc", transport: http, token: { "id1" }, onUnauthorized: { cleared = true })
        do {
            try await client.commit([])
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? SyncError, .http(401, "UNAUTHENTICATED"))
        }
        XCTAssertTrue(cleared)
    }

    func testCommandsPageAfterAStableCursor() async throws {
        let http = FakeTransport()
        http.replies = [(200, "[]")]
        let client = FirestoreClient(projectID: "nell-abc", transport: http, token: { "id1" })
        _ = try await client.commands(since: 4000, after: CommandCursor(createdAt: 5000, id: "c9"), limit: 200)
        let query = http.body(0)["structuredQuery"] as? [String: Any]
        let order = (query?["orderBy"] as? [[String: Any]])?.compactMap { ($0["field"] as? [String: String])?["fieldPath"] }
        XCTAssertEqual(order, ["createdAt", "__name__"])
        let start = query?["startAt"] as? [String: Any]
        XCTAssertEqual(start?["before"] as? Bool, false)
        let values = start?["values"] as? [[String: String]]
        XCTAssertEqual(values?.first, ["integerValue": "5000"])
        XCTAssertEqual(values?.last, ["referenceValue": "projects/nell-abc/databases/(default)/documents/block_commands/c9"])
    }
}
