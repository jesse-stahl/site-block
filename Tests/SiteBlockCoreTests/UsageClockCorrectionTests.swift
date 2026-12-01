import XCTest
@testable import SiteBlockCore

@MainActor
private final class ClockAPI: FirestoreAPI {
    var commits = 0
    func commit(_ writes: [FirestoreWrite]) async throws { commits += 1 }
    func commands(since createdAt: Int64, after: CommandCursor?, limit: Int) async throws -> CommandPage { CommandPage(documents: [], serverTime: nil) }
    func ackedIDs(_ ids: [String]) async throws -> Set<String> { [] }
}

@MainActor
private final class ClockTarget: StrengthenOnlyTarget {
    func remoteAddDomain(_ domain: String) async -> Bool { true }
    func remoteAddApp(_ bundleID: String) async -> Bool { true }
    func remoteTurnBlockingOn() async -> Bool { true }
    func remoteAddFocusWindow(_ spec: FocusWindowSpec, serverNow: Date?) async -> Bool { true }
}

@MainActor
final class UsageClockCorrectionTests: XCTestCase {
    func testClockCorrectedBackwardsResumesHeartbeats() async {
        var now = Date(timeIntervalSince1970: 1_796_126_400).addingTimeInterval(365 * 86_400) // clock a year ahead
        let api = ClockAPI()
        let meter = UsageMeter(store: nil)
        meter.startSession(at: Date(timeIntervalSince1970: 0))
        let engine = SyncEngine(api: api, target: ClockTarget(), meter: meter, store: nil, appVersion: "t", clock: { now })
        await engine.syncOnce()
        XCTAssertEqual(api.commits, 1) // heartbeat sent, lastUsageUploadAt = a year ahead
        now = Date(timeIntervalSince1970: 1_796_126_400) // clock corrected
        for _ in 0..<12 { now = now.addingTimeInterval(300); await engine.syncOnce() } // an hour of 5-minute passes
        XCTAssertGreaterThan(api.commits, 1)
    }
}
