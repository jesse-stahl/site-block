import XCTest
@testable import SiteBlockCore

final class FocusScheduleTests: XCTestCase {

    let t0 = Date(timeIntervalSince1970: 1_796_126_400)

    private func spec(_ id: String = "f1", start: TimeInterval = 0, length: TimeInterval = 3600) -> FocusWindowSpec {
        FocusWindowSpec(id: id, templateID: "prop001",
                        targets: [BlockTarget(kind: .domain, value: "x.com"), BlockTarget(kind: .app, value: "com.hnc.Discord")],
                        startsAt: t0.addingTimeInterval(start), endsAt: t0.addingTimeInterval(start + length))
    }

    func testAWindowIsActiveFromItsStartUntilItEnds() {
        var s = FocusSchedule()
        XCTAssertTrue(s.add(spec(start: 600), now: t0, uptime: 100, bootSessionID: "b1"))
        XCTAssertTrue(s.active(now: t0, uptime: 100, bootSessionID: "b1").isEmpty)
        XCTAssertEqual(s.active(now: t0.addingTimeInterval(600), uptime: 700, bootSessionID: "b1").map(\.id), ["f1"])
        let window = s.windows[0]
        XCTAssertEqual(window.uptimeDeadline, 4300)
        XCTAssertFalse(FocusSchedule.isOver(window, now: t0.addingTimeInterval(4199), uptime: 4299, bootSessionID: "b1"))
        XCTAssertTrue(FocusSchedule.isOver(window, now: t0.addingTimeInterval(4200), uptime: 4300, bootSessionID: "b1"))
    }

    func testMovingTheClockForwardDoesNotEndAWindow() {
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 100, bootSessionID: "b1")
        XCTAssertEqual(s.active(now: t0.addingTimeInterval(7200), uptime: 160, bootSessionID: "b1").count, 1)
        XCTAssertFalse(s.pruneOver(now: t0.addingTimeInterval(7200), uptime: 160, bootSessionID: "b1"))
    }

    func testAfterARebootTheWallClockDecides() {
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 100, bootSessionID: "b1")
        XCTAssertEqual(s.active(now: t0.addingTimeInterval(1800), uptime: 5, bootSessionID: "b2").count, 1)
        XCTAssertTrue(s.pruneOver(now: t0.addingTimeInterval(3600), uptime: 5, bootSessionID: "b2"))
        XCTAssertTrue(s.windows.isEmpty)
    }

    func testAnUnknownBootIDNeverKeepsAWindowPastItsEnd() {
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 100, bootSessionID: "")
        XCTAssertTrue(s.pruneOver(now: t0.addingTimeInterval(3600), uptime: 200, bootSessionID: ""))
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

    func testStoreRoundTrips() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("siteblock-focus-\(UUID().uuidString)/focus.json")
        let store = FocusScheduleStore(url: url)
        XCTAssertEqual(try store.load(), FocusSchedule())
        var s = FocusSchedule()
        s.add(spec(), now: t0, uptime: 0, bootSessionID: "b1")
        try store.save(s)
        XCTAssertEqual(try store.load(), s)
    }
}
