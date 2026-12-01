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
    /// Acks already on the server from an earlier run (lost local state).
    var existingAcks: Set<String> = []
    /// The server's time on each page (Firestore's readTime).
    var serverTime: Date?
    var ackLookups: [[String]] = []

    func commit(_ batch: [FirestoreWrite]) async throws {
        if offline { throw URLError(.notConnectedToInternet) }
        if let status = ackStatus, batch.contains(where: \.mustNotExist) { throw SyncError.http(status, "denied") }
        writes.append(batch)
    }

    /// Like Firestore: `createdAt >= since`, ordered by (createdAt, id), after the cursor, at most `limit`.
    func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> CommandPage {
        if offline { throw URLError(.notConnectedToInternet) }
        queries.append(createdAt)
        pages.append(after)
        func key(_ doc: FirestoreDocument) -> (Int64, String) { (doc.fields["createdAt"]?.int64Value ?? 0, doc.id) }
        let sorted = docs.filter { key($0).0 >= createdAt }.sorted { key($0) < key($1) }
        let rest = after.map { cursor in sorted.filter { key($0) > (cursor.createdAt, cursor.id) } } ?? sorted
        return CommandPage(documents: Array(rest.prefix(limit)), serverTime: serverTime)
    }

    func ackedIDs(_ ids: [String]) async throws -> Set<String> {
        if offline { throw URLError(.notConnectedToInternet) }
        ackLookups.append(ids)
        return Set(ids).intersection(existingAcks.union(acks.keys))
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
    var focusServerNow: Date?
    func remoteAddFocusWindow(_ spec: FocusWindowSpec, serverNow: Date?) async -> Bool {
        calls.append("focus \(spec.id)")
        focusServerNow = serverNow
        return true
    }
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

    func testChangingTheProjectResetsTheCursorAndSeenIdsButANewKeyKeepsThem() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-sync-\(UUID().uuidString)/sync-state.json")
        let store = JSONFileStore<SyncState>(url: url, empty: { SyncState() })
        let api = FakeAPI(), target = FakeTarget()
        api.docs = [command("c1", "blocking_on", createdAt: 10_000_500)]
        func engine(_ config: SyncConfig) -> SyncEngine {
            SyncEngine(api: api, target: target, meter: UsageMeter(store: nil), store: store, appVersion: "1",
                       account: config.accountID, project: config.projectID, clock: { ManualClock().now })
        }
        let first = SyncConfig(projectID: "nell-abc", apiKey: "AIzaTESTKEY123")
        await engine(first).syncOnce()
        XCTAssertEqual(engine(first).state.seen, ["c1"], "same account: state kept")
        let otherKey = engine(SyncConfig(projectID: "nell-abc", apiKey: "AIzaOTHERKEY99"))
        XCTAssertEqual(otherKey.state.seen, ["c1"], "same project, new key: the handled ids are kept")
        XCTAssertEqual(otherKey.state.cursor, 10_000_500)
        await otherKey.syncOnce()
        XCTAssertEqual(target.calls, ["on"], "a new key re-applied a handled command")
        let otherProject = engine(SyncConfig(projectID: "nell-xyz", apiKey: "AIzaOTHERKEY99"))
        XCTAssertEqual(otherProject.state.cursor, 0)
        XCTAssertTrue(otherProject.state.seen.isEmpty)
        XCTAssertTrue((try? store.load())?.seen.isEmpty ?? false, "the reset is saved")
        api.existingAcks = []
        api.writes = []
        await otherProject.syncOnce()
        XCTAssertEqual(target.calls, ["on", "on"], "the new project's c1 is a different command")
    }

    func testAnAppliedCommandIsHandledEvenIfItsAckFailsAndTheAckIsRetried() async {
        let api = FakeAPI(), target = FakeTarget()
        api.ackStatus = 500
        api.docs = [command("c1", "blocking_on")]
        let engine = make(api, target)
        let report = await engine.syncOnce()
        XCTAssertEqual(report.applied, ["c1"])
        XCTAssertNotNil(report.error, "the ack failure is reported")
        XCTAssertEqual(engine.state.seen, ["c1"], "applied but not marked handled")
        XCTAssertEqual(engine.state.pendingAcks, [PendingAck(id: "c1", result: "applied")])
        api.ackStatus = nil
        let retry = await engine.syncOnce()
        XCTAssertNil(retry.error)
        XCTAssertEqual(target.calls, ["on"], "re-applied after an ack failure")
        XCTAssertEqual(api.acks, ["c1": "applied"])
        XCTAssertTrue(engine.state.pendingAcks.isEmpty)
    }

    func testFocusWindowsAreJudgedAndAcceptedOnTheServersClock() async {
        let api = FakeAPI(), target = FakeTarget(), clock = ManualClock()
        let server = clock.now
        api.serverTime = server
        // The Mac's clock is 3 hours fast: by it, this 1-hour window is already over.
        clock.now = server.addingTimeInterval(3 * 3600)
        let start = Int64(server.timeIntervalSince1970 * 1000)
        api.docs = [command("w1", "focus_window", createdAt: start, extra: [
            "startsAt": .integer(start), "endsAt": .integer(start + 3_600_000), "approvedProposalId": .string("prop001"),
            "targets": .array([.map(["kind": .string("domain"), "value": .string("x.com")])])])]
        let report = await make(api, target, clock: clock).syncOnce()
        XCTAssertEqual(report.applied, ["w1"], "judged over by the Mac's clock")
        let received = try? XCTUnwrap(target.focusServerNow)
        XCTAssertEqual(received?.timeIntervalSince(server) ?? 99, 0, accuracy: 5, "the server's time didn't reach the model")
    }

    func testWithoutServerTimeTheTargetGetsNone() async {
        let api = FakeAPI(), target = FakeTarget(), clock = ManualClock()
        let start = Int64(clock.now.timeIntervalSince1970 * 1000)
        api.docs = [command("w1", "focus_window", createdAt: start, extra: [
            "startsAt": .integer(start), "endsAt": .integer(start + 3_600_000), "approvedProposalId": .string("prop001"),
            "targets": .array([.map(["kind": .string("domain"), "value": .string("x.com")])])])]
        await make(api, target, clock: clock).syncOnce()
        XCTAssertEqual(target.calls, ["focus w1"])
        XCTAssertNil(target.focusServerNow)
    }

    func testCommandsThisMacAlreadyAckedAreSkipped() async {
        let api = FakeAPI(), target = FakeTarget()
        api.existingAcks = ["c1"]
        api.docs = [command("c1", "add_block", extra: domain("reddit.com")), command("c2", "blocking_on", createdAt: 10_000_100)]
        let engine = make(api, target)
        let report = await engine.syncOnce()
        XCTAssertNil(report.error)
        XCTAssertEqual(target.calls, ["on"], "an already-acked command was applied again")
        XCTAssertEqual(report.applied, ["c2"])
        XCTAssertEqual(Set(engine.state.seen), ["c1", "c2"])
        XCTAssertEqual(api.ackLookups.first.map { Set($0) }, Set(["c1", "c2"]))
    }
}

private final class RHosts: HostsApplying, @unchecked Sendable {
    var live: [String] = []
    func apply(_ hosts: [String]) async throws { live = hosts }
    func removeBlock() async throws { live = [] }
    func currentManagedHosts() async throws -> [String] { live }
}

private final class RAuth: PasswordAuthenticating, @unchecked Sendable {
    func authenticate(reason: String) async -> Bool { true }
}

private final class RClocks: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_796_126_400)
    var uptime: TimeInterval = 1_000
    func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s); uptime += s }
}

/// The sync engine driving a real `AppModel`: what nell sends never undoes what Jesse weakened through the gate.
@MainActor
final class SyncEngineModelTests: XCTestCase {

    private func model(_ c: RClocks, _ hosts: RHosts, dir: URL) -> AppModel {
        AppModel(store: BlockListStore(url: dir.appendingPathComponent("b.json")), hosts: hosts, auth: RAuth(),
                 clock: { c.now }, focusStore: FocusScheduleStore(url: dir.appendingPathComponent("f.json")),
                 uptime: { c.uptime }, bootSessionID: "boot-1")
    }

    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-syncmodel-\(UUID().uuidString)")
    }

    func testAWindowEndedEarlyDoesNotComeBackAfterAnAckFailure() async {
        let c = RClocks(), hosts = RHosts(); let m = model(c, hosts, dir: tempDir())
        let api = FakeAPI()
        let created = Int64(c.now.timeIntervalSince1970 * 1000)
        api.docs = [FirestoreDocument(id: "w1", fields: [
            "type": .string("focus_window"), "devices": .array([.string("mac")]), "createdAt": .integer(created),
            "createdBy": .string("nell"), "approvedProposalId": .string("prop001"),
            "startsAt": .integer(created), "endsAt": .integer(created + 4 * 3_600_000),
            "targets": .array([.map(["kind": .string("domain"), "value": .string("x.com")])])])]
        let engine = SyncEngine(api: api, target: m, meter: UsageMeter(store: nil), store: nil, appVersion: "1", clock: { c.now })
        api.ackStatus = 500
        _ = await engine.syncOnce()
        XCTAssertEqual(m.focus.windows.count, 1)
        // End early through the full gate.
        m.requestEndFocus("w1")
        c.advance(Double(m.settings.cooldownMinutes) * 60 + 1)
        m.tick()
        let ended = await m.confirmPending()
        XCTAssertTrue(ended)
        XCTAssertTrue(m.focus.windows.isEmpty)
        api.ackStatus = nil
        c.advance(300)
        _ = await engine.syncOnce()
        XCTAssertTrue(m.focus.windows.isEmpty, "ended window came back: \(m.focus.windows.map(\.id))")
        XCTAssertFalse(hosts.live.contains("x.com"))
    }

    func testABlockRemovedThroughTheGateIsNotReAddedAfterAStateReset() async {
        let c = RClocks(), hosts = RHosts(), dir = tempDir(); let m = model(c, hosts, dir: dir)
        await m.turnBlockingOn()
        let api = FakeAPI()
        api.docs = [FirestoreDocument(id: "b1", fields: [
            "type": .string("add_block"), "devices": .array([.string("mac")]),
            "createdAt": .integer(Int64(c.now.timeIntervalSince1970 * 1000)), "createdBy": .string("nell"),
            "target": .map(["kind": .string("domain"), "value": .string("x.com")])])]
        let stateURL = dir.appendingPathComponent("sync-state.json")
        func engine(key: String) -> SyncEngine {
            SyncEngine(api: api, target: m, meter: UsageMeter(store: nil), store: JSONFileStore<SyncState>(url: stateURL, empty: { SyncState() }),
                       appVersion: "1", account: "nell-abc/\(key)", project: "nell-abc", clock: { c.now })
        }
        _ = await engine(key: "AIzaKEYONE11").syncOnce()
        XCTAssertEqual(m.domains, ["x.com"])
        m.requestRemove("x.com")
        c.advance(Double(m.settings.cooldownMinutes) * 60 + 1)
        m.tick()
        let removed = await m.confirmPending()
        XCTAssertTrue(removed)
        XCTAssertTrue(m.domains.isEmpty)
        // A new API key for the same project.
        c.advance(300)
        _ = await engine(key: "AIzaKEYTWO22").syncOnce()
        XCTAssertTrue(m.domains.isEmpty, "a new key re-added a removed block")
        // sync-state.json lost: the server's ack still says it was handled.
        try? FileManager.default.removeItem(at: stateURL)
        c.advance(300)
        _ = await engine(key: "AIzaKEYTWO22").syncOnce()
        XCTAssertTrue(m.domains.isEmpty, "a lost sync state re-added a removed block")
        XCTAssertFalse(hosts.live.contains("x.com"))
    }
}

@MainActor
private final class FailingUsageAPI: FirestoreAPI {
    var docs: [FirestoreDocument] = []
    func commit(_ batch: [FirestoreWrite]) async throws {
        if batch.contains(where: { $0.path.contains("/usage/") }) { throw SyncError.http(403, "PERMISSION_DENIED") }
    }
    func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> CommandPage {
        CommandPage(documents: after == nil ? docs : [], serverTime: nil)
    }
    func ackedIDs(_ ids: [String]) async throws -> Set<String> { [] }
}
