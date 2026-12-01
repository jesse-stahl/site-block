import XCTest
@testable import SiteBlockCore

@MainActor
private final class FakeAPI: FirestoreAPI {
    var writes: [[FirestoreWrite]] = []
    var docs: [FirestoreDocument] = []
    var queries: [Int64] = []
    var ackStatus: Int?
    var offline = false

    func commit(_ batch: [FirestoreWrite]) async throws {
        if offline { throw URLError(.notConnectedToInternet) }
        if let status = ackStatus, batch.contains(where: \.mustNotExist) { throw SyncError.http(status, "denied") }
        writes.append(batch)
    }

    func commands(since createdAt: Int64, limit: Int) async throws -> [FirestoreDocument] {
        if offline { throw URLError(.notConnectedToInternet) }
        queries.append(createdAt)
        return docs.filter { ($0.fields["createdAt"]?.int64Value ?? 0) >= createdAt }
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
    func remoteAddDomain(_ domain: String) async -> Bool { calls.append("domain \(domain)"); return true }
    func remoteAddApp(_ bundleID: String) async -> Bool { calls.append("app \(bundleID)"); return appResult }
    func remoteTurnBlockingOn() async -> Bool { calls.append("on"); return true }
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
}
