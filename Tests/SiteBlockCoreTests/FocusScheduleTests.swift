import XCTest
@testable import SiteBlockCore

final class FocusScheduleTests: XCTestCase {

    let t0 = Date(timeIntervalSince1970: 1_796_126_400)

    private func spec(_ id: String = "f1", start: TimeInterval = 0, length: TimeInterval = 3600) -> FocusWindowSpec {
        FocusWindowSpec(id: id, templateID: "prop001",
                        targets: [BlockTarget(kind: .domain, value: "x.com"), BlockTarget(kind: .app, value: "com.hnc.Discord")],
                        startsAt: t0.addingTimeInterval(start), endsAt: t0.addingTimeInterval(start + length))
    }

    func testAWindowStartsAtItsStartAndRunsForItsLength() {
        var s = FocusSchedule()
        XCTAssertTrue(s.add(spec(start: 600), now: t0, uptime: 100, bootSessionID: "b1"))
        s.advance(now: t0, uptime: 100, bootSessionID: "b1")
        XCTAssertTrue(s.active(uptime: 100, bootSessionID: "b1").isEmpty)
        s.advance(now: t0.addingTimeInterval(600), uptime: 700, bootSessionID: "b1")
        XCTAssertEqual(s.active(uptime: 700, bootSessionID: "b1").map(\.id), ["f1"])
        s.advance(now: t0.addingTimeInterval(4199), uptime: 4299, bootSessionID: "b1")
        XCTAssertEqual(s.windows.count, 1)
        XCTAssertTrue(s.advance(now: t0.addingTimeInterval(4200), uptime: 4300, bootSessionID: "b1"))
        XCTAssertTrue(s.windows.isEmpty)
    }

    func testOnceStartedTheWallClockNoLongerMatters() {
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 100, bootSessionID: "b1")
        s.advance(now: t0, uptime: 100, bootSessionID: "b1")
        XCTAssertNotNil(s.windows[0].progress, "activation is persisted")
        // Clock set back to before the start, then far forward: the window stays on.
        s.advance(now: t0.addingTimeInterval(-3600), uptime: 160, bootSessionID: "b1")
        XCTAssertEqual(s.active(uptime: 160, bootSessionID: "b1").count, 1)
        s.advance(now: t0.addingTimeInterval(7200), uptime: 170, bootSessionID: "b1")
        XCTAssertEqual(s.active(uptime: 170, bootSessionID: "b1").count, 1)
        // Only protected time ends it.
        s.advance(now: t0.addingTimeInterval(-99_999), uptime: 3699, bootSessionID: "b1")
        XCTAssertEqual(s.windows.count, 1)
        s.advance(now: t0.addingTimeInterval(-99_999), uptime: 3700, bootSessionID: "b1")
        XCTAssertTrue(s.windows.isEmpty)
    }

    func testAPendingWindowStartsOnTheMonotonicClockToo() {
        var s = FocusSchedule()
        s.add(spec(start: 600), now: t0, uptime: 100, bootSessionID: "b1")
        s.advance(now: t0.addingTimeInterval(-3600), uptime: 700, bootSessionID: "b1")
        XCTAssertEqual(s.active(uptime: 700, bootSessionID: "b1").count, 1)
    }

    func testMovingTheClockForwardBeforeTheStartDoesNotStartItEarly() {
        var s = FocusSchedule()
        s.add(spec(start: 600), now: t0, uptime: 100, bootSessionID: "b1")
        // The wall clock jumps far past the start; the monotonic clock hasn't reached it.
        s.advance(now: t0.addingTimeInterval(99_999), uptime: 110, bootSessionID: "b1")
        XCTAssertTrue(s.active(uptime: 110, bootSessionID: "b1").isEmpty, "a wall-clock jump started the window early")
        XCTAssertNil(s.windows[0].progress)
        s.advance(now: t0.addingTimeInterval(99_999), uptime: 699, bootSessionID: "b1")
        XCTAssertNil(s.windows[0].progress)
        // At the real planned start (600 s after acceptance, on the monotonic clock) it starts for its full length.
        s.advance(now: t0.addingTimeInterval(99_999), uptime: 700, bootSessionID: "b1")
        XCTAssertEqual(s.active(uptime: 700, bootSessionID: "b1").map(\.id), ["f1"])
        s.advance(now: t0.addingTimeInterval(99_999), uptime: 4299, bootSessionID: "b1")
        XCTAssertEqual(s.windows.count, 1)
        s.advance(now: t0.addingTimeInterval(99_999), uptime: 4300, bootSessionID: "b1")
        XCTAssertTrue(s.windows.isEmpty)
    }

    func testARebootResumesFromTheLastCheckpointWithoutCountingDowntime() {
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 100, bootSessionID: "b1")
        s.advance(now: t0, uptime: 100, bootSessionID: "b1")
        s.advance(now: t0.addingTimeInterval(1000), uptime: 1100, bootSessionID: "b1")
        XCTAssertEqual(s.windows[0].progress?.checkpoint, 1000)
        // Clock forward a day, reboot.
        s.advance(now: t0.addingTimeInterval(86_400), uptime: 5, bootSessionID: "b2")
        XCTAssertEqual(s.active(uptime: 5, bootSessionID: "b2").count, 1)
        XCTAssertEqual(FocusSchedule.remaining(s.windows[0], uptime: 5, bootSessionID: "b2"), 2600)
        s.advance(now: t0.addingTimeInterval(86_400), uptime: 2604, bootSessionID: "b2")
        XCTAssertEqual(s.windows.count, 1)
        s.advance(now: t0.addingTimeInterval(86_400), uptime: 2605, bootSessionID: "b2")
        XCTAssertTrue(s.windows.isEmpty)
    }

    func testUptimeGoingBackwardsCountsAsARebootEvenWithoutABootID() {
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 100, bootSessionID: "")
        s.advance(now: t0, uptime: 100, bootSessionID: "")
        s.advance(now: t0.addingTimeInterval(1000), uptime: 1100, bootSessionID: "")
        s.advance(now: t0.addingTimeInterval(99_999), uptime: 5, bootSessionID: "")
        XCTAssertEqual(s.active(uptime: 5, bootSessionID: "").count, 1)
        XCTAssertEqual(FocusSchedule.remaining(s.windows[0], uptime: 5, bootSessionID: ""), 2600)
    }

    func testAfterARebootAWindowThatNeverStartedRunsOnlyToItsPlannedEnd() {
        var over = FocusSchedule()
        over.add(spec(start: 600), now: t0, uptime: 100, bootSessionID: "b1")
        XCTAssertTrue(over.advance(now: t0.addingTimeInterval(5000), uptime: 5, bootSessionID: "b2"))
        XCTAssertTrue(over.windows.isEmpty, "the Mac was off for the whole window")

        var late = FocusSchedule()
        late.add(spec(start: 600), now: t0, uptime: 100, bootSessionID: "b1")
        late.advance(now: t0.addingTimeInterval(2400), uptime: 5, bootSessionID: "b2")
        XCTAssertEqual(late.active(uptime: 5, bootSessionID: "b2").count, 1)
        late.advance(now: t0.addingTimeInterval(2400), uptime: 1804, bootSessionID: "b2")
        XCTAssertEqual(late.windows.count, 1)
        late.advance(now: t0.addingTimeInterval(2400), uptime: 1805, bootSessionID: "b2")
        XCTAssertTrue(late.windows.isEmpty)
    }

    func testRefusesDuplicatesFinishedAndOverlongWindowsAndCapsTheList() {
        var s = FocusSchedule()
        XCTAssertTrue(s.add(spec(), now: t0, uptime: 0, bootSessionID: "b1"))
        XCTAssertFalse(s.add(spec(), now: t0, uptime: 0, bootSessionID: "b1"))
        XCTAssertFalse(s.add(spec("old", start: -7200), now: t0, uptime: 0, bootSessionID: "b1"))
        XCTAssertFalse(s.add(spec("long", length: 13 * 3600), now: t0, uptime: 0, bootSessionID: "b1"))
        for i in 1..<FocusSchedule.maxWindows {
            XCTAssertTrue(s.add(spec("w\(i)"), now: t0, uptime: 0, bootSessionID: "b1"))
        }
        XCTAssertFalse(s.add(spec("one-too-many"), now: t0, uptime: 0, bootSessionID: "b1"))
    }

    func testEndEarlyAndTargetLists() {
        var s = FocusSchedule()
        s.add(spec("a"), now: t0, uptime: 0, bootSessionID: "b1")
        s.add(spec("b"), now: t0, uptime: 0, bootSessionID: "b1")
        XCTAssertEqual(FocusSchedule.domains(in: s.windows), ["x.com"])
        XCTAssertEqual(FocusSchedule.bundleIDs(in: s.windows), ["com.hnc.Discord"])
        XCTAssertTrue(s.endEarly("a"))
        XCTAssertFalse(s.endEarly("a"))
        XCTAssertEqual(s.windows.map(\.id), ["b"])
    }

    func testAWindowEndedEarlyIsNeverAddedAgain() throws {
        var s = FocusSchedule()
        XCTAssertTrue(s.add(spec(), now: t0, uptime: 0, bootSessionID: "b1"))
        XCTAssertTrue(s.endEarly("f1"))
        XCTAssertFalse(s.add(spec(), now: t0, uptime: 0, bootSessionID: "b1"), "an ended window came back")
        XCTAssertTrue(s.windows.isEmpty)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-focus-\(UUID().uuidString)/focus.json")
        let store = FocusScheduleStore(url: url)
        try store.save(s)
        var loaded = try store.load()
        XCTAssertEqual(loaded.endedEarly, ["f1"])
        XCTAssertFalse(loaded.add(spec(), now: t0, uptime: 0, bootSessionID: "b1"), "the ended id wasn't saved")
        // An older focus.json without the list still loads.
        let old = try JSONDecoder().decode(FocusSchedule.self, from: Data(#"{"windows":[]}"#.utf8))
        XCTAssertEqual(old, FocusSchedule())
    }

    func testStoreRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("siteblock-focus-\(UUID().uuidString)/focus.json")
        let store = FocusScheduleStore(url: url)
        XCTAssertEqual(try store.load(), FocusSchedule())
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 0, bootSessionID: "b1")
        s.advance(now: t0.addingTimeInterval(60), uptime: 60, bootSessionID: "b1")
        try store.save(s)
        XCTAssertEqual(try store.load(), s)
    }
}
