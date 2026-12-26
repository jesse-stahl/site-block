import XCTest
@testable import SiteBlockCore

/// Hosts fake whose live-region reads suspend until released, modelling an XPC round trip.
private final class RaceSlowHosts: HostsApplying, @unchecked Sendable {
    var live: [String] = []
    var holdNextRead = false
    var held: CheckedContinuation<Void, Never>?
    func apply(_ hosts: [String]) async throws { live = hosts }
    func removeBlock() async throws { live = [] }
    func currentManagedHosts() async throws -> [String] {
        if holdNextRead {
            holdNextRead = false
            await withCheckedContinuation { held = $0 }
        }
        return live
    }
}

private final class RaceApps: AppBlockApplying, @unchecked Sendable {
    var live: [String] = []
    func applyBlockedApps(_ bundleIDs: [String]) async throws { live = bundleIDs }
    func currentBlockedApps() async throws -> [String] { live }
}

private final class RaceAuth: PasswordAuthenticating, @unchecked Sendable {
    func authenticate(reason: String) async -> Bool { true }
}

@MainActor
final class VerifyEnforcementRaceTests: XCTestCase {
    func testWindowAppliedDuringOffBranchVerifyStaysLive() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("race-\(UUID().uuidString)")
        let t0 = Date(timeIntervalSince1970: 1_796_126_400)
        let uptime: TimeInterval = 1000
        let hosts = RaceSlowHosts(), apps = RaceApps()
        let model = AppModel(store: BlockListStore(url: dir.appendingPathComponent("blocklist.json")), hosts: hosts, auth: RaceAuth(), apps: apps,
                             clock: { t0 }, focusStore: FocusScheduleStore(url: dir.appendingPathComponent("focus.json")),
                             uptime: { uptime }, bootSessionID: "b")
        // Blocking off, nothing live. The loop's verifyEnforcement takes the off branch and waits on the helper.
        hosts.holdNextRead = true
        let verify = Task { await model.verifyEnforcement() }
        for _ in 0..<200 where hosts.held == nil { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertNotNil(hosts.held)
        // Meanwhile the sync task applies a focus window that starts now.
        let spec = FocusWindowSpec(id: "f1", templateID: "p", targets: [BlockTarget(kind: .domain, value: "x.com"),
                                   BlockTarget(kind: .app, value: "com.hnc.Discord")], startsAt: t0, endsAt: t0.addingTimeInterval(3600))
        let ok = await model.addFocusWindow(spec, serverNow: t0)
        XCTAssertTrue(ok)
        XCTAssertTrue(hosts.live.contains("x.com"))
        XCTAssertEqual(apps.live, ["com.hnc.Discord"])
        // The helper answers the earlier read (now non-empty), verify resumes with its stale "off" decision.
        hosts.held?.resume(); hosts.held = nil
        await verify.value
        XCTAssertTrue(model.isEnforcing)
        XCTAssertTrue(hosts.live.contains("x.com"), "focus hosts wiped by stale off-branch")
        XCTAssertEqual(apps.live, ["com.hnc.Discord"], "focus apps wiped by stale off-branch")
        // Next loop tick: refreshFocus sees no change in ids, so only the next verifyEnforcement heals.
        await model.refreshFocus()
        await model.verifyEnforcement()
    }
}
