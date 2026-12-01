import XCTest
@testable import SiteBlockCore

@MainActor
private final class FakeAPI: FirestoreAPI {
    var writes: [[FirestoreWrite]] = []
    var docs: [FirestoreDocument] = []
    var queries: [Int64] = []
    var pages: [CommandCursor?] = []
    var ackStatus: Int?
    var offline = false

    func commit(_ batch: [FirestoreWrite]) async throws {
        if offline { throw URLError(.notConnectedToInternet) }
        if let status = ackStatus, batch.contains(where: \.mustNotExist) { throw SyncError.http(status, "denied") }
        writes.append(batch)
    }

    /// Like Firestore: `createdAt >= since`, ordered by (createdAt, id), after the cursor, at most `limit`.
    func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> [FirestoreDocument] {
        if offline { throw URLError(.notConnectedToInternet) }
        queries.append(createdAt)
        pages.append(after)
        func key(_ doc: FirestoreDocument) -> (Int64, String) { (doc.fields["createdAt"]?.int64Value ?? 0, doc.id) }
        let sorted = docs.filter { key($0).0 >= createdAt }.sorted { key($0) < key($1) }
        let rest = after.map { cursor in sorted.filter { key($0) > (cursor.createdAt, cursor.id) } } ?? sorted
        return Array(rest.prefix(limit))
    }

    var acks: [String: String] {
        var out: [String: String] = [:]
        for w in writes.joined() where w.mustNotExist {
            out[String(w.path.split(separator: "/").last ?? "")] = w.fields["result"]?.stringValue
        }
        return out
    }
}

@MainActor
private final class FakeTarget: StrengthenOnlyTarget {
    var calls: [String] = []
    var appResult = true
    var onApply: () -> Void = {}
    func remoteAddDomain(_ domain: String) async -> Bool { calls.append("domain \(domain)"); onApply(); return true }
    func remoteAddApp(_ bundleID: String) async -> Bool { calls.append("app \(bundleID)"); return appResult }
    func remoteTurnBlockingOn() async -> Bool { calls.append("on"); onApply(); return true }
    func remoteAddFocusWindow(_ spec: FocusWindowSpec) async -> Bool { calls.append("focus \(spec.id)"); return true }
}

@MainActor
final class SyncEngineTests: XCTestCase {

    private func command(_ id: String, _ type: String, devices: [String] = ["mac", "android"], createdAt: Int64 = 10_000_000,
                         extra: [String: FirestoreValue] = [:]) -> FirestoreDocument {
        var fields: [String: FirestoreValue] = [
            "type": .string(type), "devices": .array(devices.map { .string($0) }), "createdAt": .integer(createdAt), "createdBy": .string("nell"),
        ]
        for (key, value) in extra { fields[key] = value }
        return FirestoreDocument(id: id, fields: fields)
    }

    private func domain(_ value: String) -> [String: FirestoreValue] {
        ["target": .map(["kind": .string("domain"), "value": .string(value)])]
    }

    private func make(_ api: FakeAPI, _ target: FakeTarget, meter: UsageMeter = UsageMeter(store: nil), clock: ManualClock = ManualClock()) -> SyncEngine {
        SyncEngine(api: api, target: target, meter: meter, store: nil, appVersion: "1.1", clock: { clock.now })
    }

    func testHeartbeatAndUsageGoUpFirstThenEvery15Minutes() async {
        let api = FakeAPI(), clock = ManualClock(), meter = UsageMeter(store: nil)
        meter.startSession(at: clock.now)
        meter.record(app: "com.apple.Safari", host: "https://www.reddit.com/r/swift?q=1", seconds: 5, at: clock.now)
        let engine = make(api, FakeTarget(), meter: meter, clock: clock)
        let first = await engine.syncOnce()
        XCTAssertNil(first.error)
        XCTAssertEqual(first.uploadedHours, 1)
        XCTAssertEqual(api.writes.first, [FirestoreWrite(path: "devices/mac", fields: ["kind": .string("mac"), "appVersion": .string("1.1")],
                                                         serverTimeField: "lastSeenAt")])
        let usage = api.writes[1][0]
        XCTAssertEqual(usage.path, "devices/mac/usage/2026-12-01T12")
        XCTAssertEqual(Set(usage.fields.keys), ["hour", "apps", "domains"])
        XCTAssertEqual(usage.serverTimeField, "submittedAt")
        XCTAssertEqual(usage.fields["domains"], .map(["reddit.com": .integer(5)]))
        XCTAssertEqual(usage.fields["apps"], .map(["com.apple.Safari": .integer(5)]))
        clock.now = clock.now.addingTimeInterval(5 * 60)
        await engine.syncOnce()
        XCTAssertEqual(api.writes.count, 2)
        clock.now = clock.now.addingTimeInterval(10 * 60)
        await engine.syncOnce()
        XCTAssertEqual(api.writes.count, 3, "a heartbeat; no usage changed")
    }

    func testAppliesEachCommandOnceAndAcksIt() async {
        let api = FakeAPI(), target = FakeTarget()
        api.docs = [
            command("c1", "add_block", extra: domain("reddit.com")),
            command("c2", "blocking_on", devices: ["android"]),
            command("c3", "remove_block", extra: domain("reddit.com")),
            command("c4", "blocking_on", createdAt: 10_000_500),
        ]
        let engine = make(api, target)
        let report = await engine.syncOnce()
        XCTAssertEqual(target.calls, ["domain reddit.com", "on"])
        XCTAssertEqual(report.applied, ["c1", "c4"])
        XCTAssertEqual(report.ignored, ["c3"])
        XCTAssertEqual(api.acks, ["c1": "applied", "c3": "ignored", "c4": "applied"])
        XCTAssertEqual(engine.state.cursor, 10_000_500)
        await engine.syncOnce()
        XCTAssertEqual(target.calls, ["domain reddit.com", "on"])
        XCTAssertEqual(api.queries.last, 10_000_500 - 3_600_000)
    }

    func testARefusedTargetIsAckedIgnored() async {
        let api = FakeAPI(), target = FakeTarget()
        target.appResult = false
        api.docs = [command("c1", "add_block", extra: ["target": .map(["kind": .string("app"), "value": .string("com.hnc.Discord")])])]
        let report = await make(api, target).syncOnce()
        XCTAssertEqual(report.ignored, ["c1"])
        XCTAssertEqual(api.acks, ["c1": "ignored"])
    }

    func testDeletedCommandsChangeNothing() async {
        let api = FakeAPI(), target = FakeTarget()
        api.docs = [command("c1", "add_block", extra: domain("reddit.com"))]
        let engine = make(api, target)
        await engine.syncOnce()
        api.docs = []
        let report = await engine.syncOnce()
        XCTAssertNil(report.error)
        XCTAssertEqual(target.calls, ["domain reddit.com"])
        XCTAssertEqual(api.acks.count, 1)
    }

    func testAnAlreadyAckedCommandIsNotRetried() async {
        let api = FakeAPI(), target = FakeTarget()
        api.ackStatus = 403
        api.docs = [command("c1", "blocking_on")]
        let engine = make(api, target)
        let report = await engine.syncOnce()
        XCTAssertNil(report.error)
        XCTAssertEqual(report.applied, ["c1"])
        XCTAssertEqual(engine.state.seen, ["c1"])
        await engine.syncOnce()
        XCTAssertEqual(target.calls, ["on"])
    }

    func testOfflineKeepsStateForNextTime() async {
        let api = FakeAPI(), target = FakeTarget()
        api.offline = true
        api.docs = [command("c1", "blocking_on")]
        let engine = make(api, target)
        let failed = await engine.syncOnce()
        XCTAssertNotNil(failed.error)
        XCTAssertNotNil(engine.state.lastError)
        XCTAssertTrue(target.calls.isEmpty)
        api.offline = false
        let ok = await engine.syncOnce()
        XCTAssertNil(ok.error)
        XCTAssertNil(engine.state.lastError)
        XCTAssertEqual(target.calls, ["on"])
    }

    func testUnsafeCommandIdsAreSkipped() async {
        let api = FakeAPI(), target = FakeTarget()
        api.docs = [command("../../devices/android", "blocking_on")]
        await make(api, target).syncOnce()
        XCTAssertTrue(target.calls.isEmpty)
        XCTAssertTrue(api.acks.isEmpty)
    }

    func testPagesThroughMoreThanAPageInsideTheOverlap() async {
        let api = FakeAPI(), target = FakeTarget()
        // 250 commands within a few minutes, all for this Mac: more than one page, all inside the 1-hour overlap.
        api.docs = (0..<250).map { i in command("c\(i)", "add_block", createdAt: 10_000_000 + Int64(i) * 1000, extra: domain("d\(i).com")) }
        let engine = make(api, target)
        await engine.syncOnce(forceUsage: false)
        XCTAssertEqual(target.calls.count, 250, "commands after the first page were never applied")
        XCTAssertEqual(api.pages.count, 2)
        XCTAssertEqual(api.pages.last, CommandCursor(createdAt: 10_000_000 + 199_000, id: "c199"))
        await engine.syncOnce(forceUsage: false)
        XCTAssertEqual(target.calls.count, 250)
    }

    func testPagingIsStableWhenManyCommandsShareATimestamp() async {
        let api = FakeAPI(), target = FakeTarget()
        api.docs = (0..<450).map { i in command(String(format: "c%03d", i), "add_block", createdAt: 10_000_000, extra: domain("d\(i).com")) }
        await make(api, target).syncOnce()
        XCTAssertEqual(target.calls.count, 450)
        XCTAssertEqual(Set(target.calls).count, 450)
    }

    func testAFarFutureCreatedAtCantStallTheCursor() async {
        let api = FakeAPI(), target = FakeTarget(), clock = ManualClock()
        let nowMs = Int64(clock.now.timeIntervalSince1970 * 1000)
        api.docs = [command("future", "blocking_on", createdAt: nowMs + 10 * 365 * 86_400_000)]
        let engine = make(api, target, clock: clock)
        await engine.syncOnce()
        XCTAssertLessThanOrEqual(engine.state.cursor, nowMs + SyncEngine.maxClockSkewMillis)
        api.docs.append(command("c2", "add_block", createdAt: nowMs - 60_000, extra: domain("reddit.com")))
        clock.now = clock.now.addingTimeInterval(300)
        await engine.syncOnce()
        XCTAssertEqual(target.calls, ["on", "domain reddit.com"])
    }

    func testAUsageFailureStillPullsCommands() async {
        let api = FailingUsageAPI(), target = FakeTarget(), meter = UsageMeter(store: nil), clock = ManualClock()
        meter.startSession(at: clock.now)
        meter.record(app: "com.apple.Safari", host: nil, seconds: 5, at: clock.now)
        api.docs = [command("c1", "blocking_on")]
        let engine = SyncEngine(api: api, target: target, meter: meter, store: nil, appVersion: "1", clock: { clock.now })
        let report = await engine.syncOnce()
        XCTAssertEqual(target.calls, ["on"], "blocking_on not applied because the usage upload failed")
        XCTAssertNotNil(report.error, "the usage failure is still reported")
        XCTAssertNil(engine.state.lastUsageUploadAt, "usage is retried next time")
        XCTAssertEqual(report.applied, ["c1"])
    }

    func testSigningOutMidPassStopsTheSync() async {
        let api = FakeAPI(), target = FakeTarget()
        api.docs = [command("c1", "blocking_on"), command("c2", "add_block", createdAt: 10_000_100, extra: domain("x.com")),
                    command("c3", "add_block", createdAt: 10_000_200, extra: domain("y.com"))]
        var signedOut = false
        target.onApply = { signedOut = true }
        let engine = make(api, target)
        let report = await engine.syncOnce(isCurrent: { !signedOut })
        XCTAssertEqual(target.calls, ["on"], "kept applying commands after sign-out")
        XCTAssertTrue(api.acks.isEmpty, "kept writing after sign-out")
        XCTAssertEqual(report.error, SyncError.notSignedIn.errorDescription)
    }

    func testChangingTheProjectOrKeyResetsTheCursorAndSeenIds() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-sync-\(UUID().uuidString)/sync-state.json")
        let store = JSONFileStore<SyncState>(url: url, empty: { SyncState() })
        let api = FakeAPI(), target = FakeTarget()
        api.docs = [command("c1", "blocking_on", createdAt: 10_000_500)]
        func engine(_ config: SyncConfig) -> SyncEngine {
            SyncEngine(api: api, target: target, meter: UsageMeter(store: nil), store: store, appVersion: "1",
                       account: config.accountID, clock: { ManualClock().now })
        }
        let first = SyncConfig(projectID: "nell-abc", apiKey: "AIzaTESTKEY123")
        await engine(first).syncOnce()
        XCTAssertEqual(engine(first).state.seen, ["c1"], "same account: state kept")
        let otherProject = engine(SyncConfig(projectID: "nell-xyz", apiKey: "AIzaTESTKEY123"))
        XCTAssertEqual(otherProject.state.cursor, 0)
        XCTAssertTrue(otherProject.state.seen.isEmpty)
        await otherProject.syncOnce()
        XCTAssertEqual(target.calls, ["on", "on"], "the new project's c1 is a different command")
        let otherKey = engine(SyncConfig(projectID: "nell-xyz", apiKey: "AIzaOTHERKEY99"))
        XCTAssertEqual(otherKey.state.cursor, 0)
        XCTAssertTrue(otherKey.state.seen.isEmpty)
        XCTAssertTrue((try? store.load())?.seen.isEmpty ?? false, "the reset is saved")
    }
}

@MainActor
private final class FailingUsageAPI: FirestoreAPI {
    var docs: [FirestoreDocument] = []
    func commit(_ batch: [FirestoreWrite]) async throws {
        if batch.contains(where: { $0.path.contains("/usage/") }) { throw SyncError.http(403, "PERMISSION_DENIED") }
    }
    func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> [FirestoreDocument] {
        after == nil ? docs : []
    }
}
