import XCTest
@testable import SiteBlockCore

private final class LiveHosts: HostsApplying, @unchecked Sendable {
    var live: [String] = []
    func apply(_ hosts: [String]) async throws { live = hosts }
    func removeBlock() async throws { live = [] }
    func currentManagedHosts() async throws -> [String] { live }
}

private final class LiveApps: AppBlockApplying, @unchecked Sendable {
    var live: [String] = []
    func applyBlockedApps(_ bundleIDs: [String]) async throws { live = bundleIDs }
    func currentBlockedApps() async throws -> [String] { live }
}

private final class CountingAuth: PasswordAuthenticating, @unchecked Sendable {
    var calls = 0
    func authenticate(reason: String) async -> Bool { calls += 1; return true }
}

/// Wall clock and uptime move together unless a test moves one alone.
private final class TwoClocks: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_796_126_400)
    var uptime: TimeInterval = 1_000
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds); uptime += seconds }
}

@MainActor
final class AppModelFocusTests: XCTestCase {

    let t0 = Date(timeIntervalSince1970: 1_796_126_400)

    private func make(dir: URL? = nil, boot: String = "boot-1", clock: TwoClocks? = nil)
        -> (AppModel, LiveHosts, LiveApps, CountingAuth, TwoClocks, URL) {
        let dir = dir ?? FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-focus-\(UUID().uuidString)")
        let clock = clock ?? TwoClocks()
        let hosts = LiveHosts(), apps = LiveApps(), auth = CountingAuth()
        let model = AppModel(store: BlockListStore(url: dir.appendingPathComponent("blocklist.json")), hosts: hosts, auth: auth, apps: apps,
                             clock: { clock.now },
                             focusStore: FocusScheduleStore(url: dir.appendingPathComponent("focus.json")),
                             uptime: { clock.uptime }, bootSessionID: boot)
        return (model, hosts, apps, auth, clock, dir)
    }

    private func spec(_ id: String = "f1", start: TimeInterval = 0, length: TimeInterval = 3600,
                      targets: [BlockTarget] = [BlockTarget(kind: .domain, value: "x.com"), BlockTarget(kind: .app, value: "com.hnc.Discord")]) -> FocusWindowSpec {
        FocusWindowSpec(id: id, templateID: "prop001", targets: targets, startsAt: t0.addingTimeInterval(start), endsAt: t0.addingTimeInterval(start + length))
    }

    func testAWindowBlocksWhileBlockingIsOffAndEndsByItself() async {
        let (model, hosts, apps, _, clock, _) = make()
        let added = await model.addFocusWindow(spec())
        XCTAssertTrue(added)
        XCTAssertTrue(model.isEnforcing)
        XCTAssertFalse(model.isBlocking)
        XCTAssertEqual(model.blockingStatus, .active)
        XCTAssertTrue(hosts.live.contains("x.com") && hosts.live.contains("www.x.com"))
        XCTAssertEqual(apps.live, ["com.hnc.Discord"])
        clock.advance(3601)
        await model.refreshFocus()
        XCTAssertFalse(model.isEnforcing)
        XCTAssertEqual(hosts.live, [])
        XCTAssertEqual(apps.live, [])
        XCTAssertTrue(model.focus.windows.isEmpty)
    }

    func testEndingAWindowNeverTouchesTheBlockList() async {
        let (model, hosts, _, _, clock, _) = make()
        await model.addDomain("reddit.com")
        await model.addDomain("x.com")
        await model.turnBlockingOn()
        _ = await model.addFocusWindow(spec(targets: [BlockTarget(kind: .domain, value: "x.com"), BlockTarget(kind: .domain, value: "youtube.com")]))
        XCTAssertTrue(hosts.live.contains("youtube.com"))
        clock.advance(3601)
        await model.refreshFocus()
        XCTAssertEqual(model.domains, ["reddit.com", "x.com"])
        XCTAssertTrue(hosts.live.contains("x.com") && hosts.live.contains("reddit.com"))
        XCTAssertFalse(hosts.live.contains("youtube.com"))
    }

    func testTurningBlockingOffKeepsTheWindow() async {
        let (model, hosts, _, auth, clock, _) = make()
        await model.addDomain("reddit.com")
        await model.turnBlockingOn()
        _ = await model.addFocusWindow(spec(length: 4 * 3600))
        model.requestTurnOff()
        clock.advance(5 * 60)
        model.tick()
        let ok = await model.confirmPending()
        XCTAssertTrue(ok)
        XCTAssertEqual(auth.calls, 1)
        XCTAssertFalse(model.isBlocking)
        XCTAssertFalse(hosts.live.contains("reddit.com"))
        XCTAssertTrue(hosts.live.contains("x.com"))
        XCTAssertEqual(model.blockingStatus, .active)
    }

    func testEndingEarlyTakesTheWholeGate() async {
        let (model, hosts, _, auth, clock, _) = make()
        _ = await model.addFocusWindow(spec(length: 4 * 3600))
        model.requestEndFocus("f1")
        XCTAssertEqual(model.pending, .endFocus("f1"))
        let early = await model.confirmPending()
        XCTAssertFalse(early)
        XCTAssertEqual(auth.calls, 0)
        clock.advance(5 * 60)
        model.tick()
        let ok = await model.confirmPending()
        XCTAssertTrue(ok)
        XCTAssertEqual(auth.calls, 1)
        XCTAssertTrue(model.focus.windows.isEmpty)
        XCTAssertEqual(hosts.live, [])
    }

    func testMovingTheClockForwardDoesNotEndAWindowEarly() async {
        let (model, hosts, _, _, clock, _) = make()
        _ = await model.addFocusWindow(spec())
        clock.now = clock.now.addingTimeInterval(7200)
        await model.refreshFocus()
        XCTAssertTrue(model.isEnforcing)
        XCTAssertTrue(hosts.live.contains("x.com"))
    }

    func testAWindowStartsOnTime() async {
        let (model, hosts, _, _, clock, _) = make()
        _ = await model.addFocusWindow(spec(start: 1800))
        XCTAssertFalse(model.isEnforcing)
        XCTAssertEqual(hosts.live, [])
        clock.advance(1800)
        await model.refreshFocus()
        XCTAssertTrue(hosts.live.contains("x.com"))
        XCTAssertEqual(model.activeFocusIDs, ["f1"])
    }

    func testWindowsSurviveARestart() async {
        let (model, _, _, _, clock, dir) = make()
        _ = await model.addFocusWindow(spec())
        let (again, hosts, _, _, _, _) = make(dir: dir, clock: clock)
        await again.reconcileOnLaunch()
        XCTAssertEqual(again.focus.windows.map(\.id), ["f1"])
        XCTAssertTrue(hosts.live.contains("x.com"))
        _ = model
    }

    func testANewBootFallsBackToTheWallClock() async {
        let (model, _, _, _, clock, dir) = make()
        _ = await model.addFocusWindow(spec())
        clock.now = clock.now.addingTimeInterval(3601)
        clock.uptime = 5
        let (again, hosts, _, _, _, _) = make(dir: dir, boot: "boot-2", clock: clock)
        await again.reconcileOnLaunch()
        XCTAssertTrue(again.focus.windows.isEmpty)
        XCTAssertEqual(hosts.live, [])
        _ = model
    }

    func testTheGateCantBeShortenedWhileAWindowIsActive() async {
        let (model, _, _, _, clock, _) = make()
        model.setCooldownMinutes(60)
        _ = await model.addFocusWindow(spec(length: 4 * 3600))
        XCTAssertFalse(model.canChangeSettings)
        model.setCooldownMinutes(5)
        XCTAssertEqual(model.settings.cooldownMinutes, 60)
        clock.advance(4 * 3600 + 1)
        await model.refreshFocus()
        XCTAssertTrue(model.canChangeSettings)
    }

    func testRemoteCommandsOnlyStrengthen() async {
        let (model, hosts, _, _, _, _) = make()
        await model.addDomain("reddit.com")
        model.pauseDomain("reddit.com")
        let resumed = await model.remoteAddDomain("reddit.com")
        XCTAssertTrue(resumed)
        XCTAssertFalse(model.isDomainPaused("reddit.com"))
        let added = await model.remoteAddDomain("x.com")
        XCTAssertTrue(added)
        XCTAssertEqual(model.domains, ["reddit.com", "x.com"])
        let url = await model.remoteAddDomain("https://x.com/home")
        XCTAssertFalse(url)
        let finder = await model.remoteAddApp("com.apple.finder")
        XCTAssertFalse(finder)
        let discord = await model.remoteAddApp("com.hnc.Discord")
        XCTAssertTrue(discord)
        XCTAssertEqual(model.apps.map(\.bundleID), ["com.hnc.Discord"])
        let on = await model.remoteTurnBlockingOn()
        XCTAssertTrue(on)
        XCTAssertTrue(hosts.live.contains("reddit.com"))
        let focus = await model.remoteAddFocusWindow(spec())
        let again = await model.remoteAddFocusWindow(spec())
        XCTAssertTrue(focus)
        XCTAssertTrue(again)
        XCTAssertEqual(model.focus.windows.count, 1)
    }
}
