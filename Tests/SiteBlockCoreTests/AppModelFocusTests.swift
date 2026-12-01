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

    private func make(dir: URL? = nil, boot: String = "boot-1", clock: TwoClocks? = nil, locate: @escaping (String) -> [URL] = { _ in [] })
        -> (AppModel, LiveHosts, LiveApps, CountingAuth, TwoClocks, URL) {
        let dir = dir ?? FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-focus-\(UUID().uuidString)")
        let clock = clock ?? TwoClocks()
        let hosts = LiveHosts(), apps = LiveApps(), auth = CountingAuth()
        let model = AppModel(store: BlockListStore(url: dir.appendingPathComponent("blocklist.json")), hosts: hosts, auth: auth, apps: apps,
                             clock: { clock.now },
                             focusStore: FocusScheduleStore(url: dir.appendingPathComponent("focus.json")),
                             uptime: { clock.uptime }, bootSessionID: boot, locateApp: locate)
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

    func testAWindowEndedEarlyStaysEndedAcrossARestart() async {
        let (model, _, _, _, clock, dir) = make()
        _ = await model.addFocusWindow(spec(length: 4 * 3600))
        model.requestEndFocus("f1")
        clock.advance(5 * 60)
        model.tick()
        let ended = await model.confirmPending()
        XCTAssertTrue(ended)
        let again = await model.addFocusWindow(spec(length: 4 * 3600))
        XCTAssertFalse(again, "the ended window was accepted again")
        let (restarted, hosts, _, _, _, _) = make(dir: dir, clock: clock)
        let afterRestart = await restarted.remoteAddFocusWindow(spec(length: 4 * 3600))
        XCTAssertFalse(afterRestart, "the ended window was accepted again after a restart")
        XCTAssertTrue(restarted.focus.windows.isEmpty)
        XCTAssertFalse(hosts.live.contains("x.com"))
    }

    func testTheClockAtAcceptanceNeitherShortensNorDelaysAWindow() async {
        // Window t0 .. t0+8h. Real (server) time is t0+60.
        let window = spec(length: 8 * 3600)
        let server = t0.addingTimeInterval(60)
        // Clock set forward to 1 minute before the end.
        let (forward, fHosts, _, _, fClock, _) = make()
        fClock.now = t0.addingTimeInterval(8 * 3600 - 60)
        let fAdded = await forward.addFocusWindow(window, serverNow: server)
        XCTAssertTrue(fAdded)
        XCTAssertTrue(forward.isEnforcing)
        fClock.now = server          // clock restored
        fClock.uptime += 61          // 61 real seconds later
        await forward.refreshFocus()
        XCTAssertTrue(forward.isEnforcing, "a fast clock at acceptance shortened the window")
        XCTAssertTrue(fHosts.live.contains("x.com"))
        fClock.advance(8 * 3600 - 60 - 61 - 1)
        await forward.refreshFocus()
        XCTAssertTrue(forward.isEnforcing)
        fClock.advance(2)
        await forward.refreshFocus()
        XCTAssertFalse(forward.isEnforcing, "ran past its planned end")
        // Clock set back 2 hours: the window is already due and must start now, not 2 hours late.
        let (back, bHosts, _, _, bClock, _) = make()
        bClock.now = t0.addingTimeInterval(-2 * 3600)
        let bAdded = await back.addFocusWindow(window, serverNow: server)
        XCTAssertTrue(bAdded)
        XCTAssertTrue(back.isEnforcing, "a slow clock at acceptance delayed the window")
        XCTAssertTrue(bHosts.live.contains("x.com"))
        bClock.advance(8 * 3600 - 60 - 1)
        await back.refreshFocus()
        XCTAssertTrue(back.isEnforcing)
        bClock.advance(2)
        await back.refreshFocus()
        XCTAssertFalse(back.isEnforcing, "ran past its planned end")
    }

    func testWithoutServerTimeAcceptanceIsNeverBeforeTheCommandWasCreated() async {
        let (model, hosts, _, _, clock, _) = make()
        // Clock set back 2 hours; nell created the window at t0+60, after it started.
        clock.now = t0.addingTimeInterval(-2 * 3600)
        let window = FocusWindowSpec(id: "f1", templateID: "prop001", targets: [BlockTarget(kind: .domain, value: "x.com")],
                                     startsAt: t0, endsAt: t0.addingTimeInterval(3600), createdAt: t0.addingTimeInterval(60))
        let added = await model.addFocusWindow(window)
        XCTAssertTrue(added)
        XCTAssertTrue(model.isEnforcing, "a slow clock delayed the window")
        XCTAssertTrue(hosts.live.contains("x.com"))
        clock.advance(3600 - 60 + 1)
        await model.refreshFocus()
        XCTAssertFalse(model.isEnforcing)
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

    func testClockForwardAndARebootDontEndAWindowEarly() async {
        let (model, _, _, _, clock, dir) = make()
        _ = await model.addFocusWindow(spec(length: 2 * 3600))
        clock.advance(600)
        await model.refreshFocus()
        // Move the clock 10 hours forward and reboot: uptime starts again near zero in a new boot.
        clock.now = clock.now.addingTimeInterval(10 * 3600)
        clock.uptime = 30
        let (again, hosts, _, _, _, _) = make(dir: dir, boot: "boot-2", clock: clock)
        await again.reconcileOnLaunch()
        XCTAssertTrue(again.isEnforcing, "a reboot after moving the clock forward ended the window")
        XCTAssertTrue(hosts.live.contains("x.com"))
        // It resumes from the last checkpoint (600 s in) and doesn't count the downtime.
        clock.uptime += 6600 - 10
        await again.refreshFocus()
        XCTAssertTrue(again.isEnforcing)
        if let window = again.focus.windows.first, let left = again.focusRemaining(window) {
            XCTAssertEqual(left, 10, accuracy: 6)
        } else {
            XCTFail("no remaining time")
        }
        clock.uptime += 15
        await again.refreshFocus()
        XCTAssertFalse(again.isEnforcing)
        XCTAssertEqual(hosts.live, [])
        _ = model
    }

    func testAWindowThatNeverStartedIsDroppedIfItsEndPassedWhileTheMacWasOff() async {
        let (model, _, _, _, clock, dir) = make()
        _ = await model.addFocusWindow(spec(start: 1800))
        clock.now = clock.now.addingTimeInterval(3 * 3600)
        clock.uptime = 30
        let (again, hosts, _, _, _, _) = make(dir: dir, boot: "boot-2", clock: clock)
        await again.reconcileOnLaunch()
        XCTAssertTrue(again.focus.windows.isEmpty)
        XCTAssertEqual(hosts.live, [])
        _ = model
    }

    func testSettingTheClockBackKeepsAnActiveWindow() async {
        let (model, hosts, _, auth, clock, _) = make()
        _ = await model.addFocusWindow(spec(length: 12 * 3600))
        clock.advance(600)
        await model.refreshFocus()
        XCTAssertTrue(hosts.live.contains("x.com"))
        // Move the wall clock back 1 hour, to before the window's start; the monotonic clock keeps going.
        clock.now = clock.now.addingTimeInterval(-3600)
        clock.uptime += 5
        await model.verifyEnforcement()
        await model.refreshFocus()
        XCTAssertTrue(hosts.live.contains("x.com"), "moving the clock back lifted the focus block without the gate")
        XCTAssertTrue(model.isEnforcing)
        XCTAssertFalse(model.canChangeSettings)
        XCTAssertEqual(auth.calls, 0)
        XCTAssertEqual(model.activeFocusIDs, ["f1"])
    }

    func testAPendingWindowStillStartsWhenTheClockIsSetBack() async {
        let (model, hosts, _, _, clock, _) = make()
        _ = await model.addFocusWindow(spec(start: 1800))
        clock.now = clock.now.addingTimeInterval(-3600)
        clock.uptime += 1800
        await model.refreshFocus()
        XCTAssertTrue(hosts.live.contains("x.com"))
    }

    /// Regression: a brief wall-clock jump forward used to start the window early and burn it before its real time.
    func testABriefClockJumpForwardDoesNotShiftAWindowOutOfItsPlannedTime() async {
        let (model, hosts, _, _, clock, _) = make()
        let realStart = clock.now
        // Approved window: 9 to 11 hours from now (e.g. 9am-11am tomorrow).
        _ = await model.addFocusWindow(spec(start: 9 * 3600, length: 2 * 3600))
        // The wall clock is set forward 9 hours (uptime untouched), then back to the real time.
        clock.now = clock.now.addingTimeInterval(9 * 3600)
        await model.refreshFocus()
        XCTAssertTrue(model.activeFocusWindows.isEmpty, "a wall-clock jump started the window early")
        XCTAssertEqual(hosts.live, [])
        clock.now = realStart
        await model.refreshFocus()
        // Two real hours pass overnight: the window is still waiting.
        clock.advance(2 * 3600)
        await model.refreshFocus()
        XCTAssertEqual(model.focus.windows.count, 1)
        XCTAssertTrue(model.activeFocusWindows.isEmpty)
        XCTAssertEqual(hosts.live, [])
        // The real planned start arrives: it blocks.
        clock.advance(7 * 3600 + 60)
        await model.refreshFocus()
        XCTAssertEqual(model.activeFocusWindows.map(\.id), ["f1"])
        XCTAssertTrue(model.isEnforcing)
        XCTAssertTrue(hosts.live.contains("x.com"))
    }

    /// A pending "End early" is dropped when its window ends by itself, so it can't block other weaken actions.
    func testAPendingEndFocusClearsWhenItsWindowEndsByItself() async {
        let (model, _, _, _, clock, _) = make()
        await model.addDomain("reddit.com")
        await model.turnBlockingOn()
        _ = await model.addFocusWindow(spec(length: 120))
        XCTAssertEqual(model.activeFocusWindows.count, 1)
        model.requestEndFocus("f1")
        XCTAssertEqual(model.pending, .endFocus("f1"))
        clock.advance(121)
        await model.refreshFocus()
        model.tick()
        XCTAssertTrue(model.focus.windows.isEmpty, "window ended by itself")
        XCTAssertNil(model.pending, "a pending end-early outlived its window")
        XCTAssertNil(model.cooldownRemaining)
        model.requestTurnOff()
        XCTAssertEqual(model.pending, .turnOff)
    }

    func testSleepDoesNotExtendAWindow() async {
        let (model, hosts, _, _, clock, _) = make()
        _ = await model.addFocusWindow(spec(length: 2 * 3600))
        // The Mac sleeps 10 hours. The monotonic clock the model uses includes sleep, like the wall clock.
        clock.advance(10 * 3600)
        await model.refreshFocus()
        XCTAssertFalse(model.isEnforcing, "a 2 h window still blocks 10 h later")
        XCTAssertEqual(hosts.live, [])
    }

    func testTheMonotonicClockIncludesSleep() {
        // mach_continuous_time keeps counting while asleep, so it never trails systemUptime (which stops).
        XCTAssertGreaterThanOrEqual(MonotonicClock.now() + 1, ProcessInfo.processInfo.systemUptime)
        let a = MonotonicClock.now(), b = MonotonicClock.now()
        XCTAssertGreaterThanOrEqual(b, a)
    }

    func testMovingTheWallClockForwardDoesNotSatisfyTheWait() async {
        let (model, _, _, auth, clock, _) = make()
        await model.addDomain("reddit.com")
        await model.turnBlockingOn()
        model.requestTurnOff()
        clock.now = clock.now.addingTimeInterval(301)
        model.tick()
        XCTAssertNotNil(model.cooldownRemaining)
        let early = await model.confirmPending()
        XCTAssertFalse(early, "moving the clock forward skipped the 5-minute wait")
        XCTAssertEqual(auth.calls, 0)
        XCTAssertTrue(model.isBlocking)
        clock.uptime += 300
        model.tick()
        let ok = await model.confirmPending()
        XCTAssertTrue(ok)
    }

    func testMovingTheWallClockBackDoesNotExtendTheConfirmWindow() async {
        let (model, _, _, _, clock, _) = make()
        await model.addDomain("reddit.com")
        await model.turnBlockingOn()
        model.requestTurnOff()
        clock.uptime += 300 + 121
        clock.now = clock.now.addingTimeInterval(-3600)
        model.tick()
        XCTAssertEqual(model.pending, nil)
        let late = await model.confirmPending()
        XCTAssertFalse(late)
        XCTAssertTrue(model.isBlocking)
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

    func testRemoteCantBlockTheAuthPromptAgent() async {
        let (model, _, apps, _, _, _) = make()
        let doc: [String: FirestoreValue] = ["devices": .array([.string("mac")]), "createdBy": .string("nell"), "type": .string("add_block"),
            "target": .map(["kind": .string("app"), "value": .string("com.apple.LocalAuthentication.UIAgent")])]
        if case .apply(let cmd) = CommandParser.parse(id: "x", fields: doc, now: t0).decision {
            _ = await RemoteApplier.apply(cmd, to: model)
        }
        let direct = await model.remoteAddApp("com.apple.LocalAuthentication.UIAgent")
        XCTAssertFalse(direct)
        let safari = await model.remoteAddApp("com.apple.Safari")
        XCTAssertFalse(safari, "no com.apple.* app may be blocked remotely")
        let focus = await model.remoteAddFocusWindow(spec(targets: [BlockTarget(kind: .app, value: "com.apple.SecurityAgent")]))
        XCTAssertFalse(focus)
        await model.turnBlockingOn()
        XCTAssertFalse(apps.live.contains { $0.lowercased().hasPrefix("com.apple.") })
        XCTAssertTrue(model.apps.isEmpty)
    }

    func testRemoteCantBlockTheSyncHosts() async {
        let (model, hosts, _, _, _, _) = make()
        await model.turnBlockingOn()
        for host in ["firestore.googleapis.com", "securetoken.googleapis.com", "identitytoolkit.googleapis.com"] {
            let fields: [String: FirestoreValue] = ["type": .string("add_block"), "devices": .array([.string("mac")]),
                "createdAt": .integer(1), "createdBy": .string("nell"),
                "target": .map(["kind": .string("domain"), "value": .string(host)])]
            let parsed = CommandParser.parse(id: "c1", fields: fields, now: t0)
            guard case .ignore = parsed.decision else { return XCTFail("\(host) not ignored: \(parsed.decision)") }
            let direct = await model.remoteAddDomain(host)
            XCTAssertFalse(direct, host)
        }
        let focus = await model.remoteAddFocusWindow(spec(targets: [BlockTarget(kind: .domain, value: "x.com"),
                                                                    BlockTarget(kind: .domain, value: "firestore.googleapis.com")]))
        XCTAssertFalse(focus)
        XCTAssertTrue(model.focus.windows.isEmpty)
        XCTAssertTrue(model.domains.isEmpty)
        XCTAssertFalse(hosts.live.contains { $0.hasSuffix("googleapis.com") }, "\(hosts.live)")
    }

    func testRemoteCantBlockAnAppInstalledUnderSystem() async {
        let (model, _, _, _, _, _) = make(locate: { $0 == "org.example.Tool" ? [URL(fileURLWithPath: "/System/Applications/Tool.app")] : [] })
        let tool = await model.remoteAddApp("org.example.Tool")
        XCTAssertFalse(tool)
        let focus = await model.remoteAddFocusWindow(spec(targets: [BlockTarget(kind: .app, value: "org.example.Tool")]))
        XCTAssertFalse(focus)
        let discord = await model.remoteAddApp("com.hnc.Discord")
        XCTAssertTrue(discord)
        XCTAssertEqual(model.apps.map(\.bundleID), ["com.hnc.Discord"])
    }
}
