import XCTest
@testable import SiteBlockCore

final class UsageMeterTests: XCTestCase {

    /// 2026-12-01 12:00:00 UTC.
    let t0 = Date(timeIntervalSince1970: 1_796_126_400)

    func testHourKeysAreUTC() {
        XCTAssertEqual(UsageHourKey.key(for: t0), "2026-12-01T12")
        XCTAssertEqual(UsageHourKey.key(for: t0.addingTimeInterval(3599)), "2026-12-01T12")
        XCTAssertEqual(UsageHourKey.key(for: t0.addingTimeInterval(3600)), "2026-12-01T13")
    }

    func testKeepsOnlyAppIdsAndBareDomains() {
        let meter = UsageMeter(store: nil)
        meter.record(app: "com.apple.Safari", host: "https://www.Reddit.com/r/swift?q=secret#frag", seconds: 5, at: t0)
        meter.record(app: "not an app", host: "localhost", seconds: 5, at: t0)
        meter.record(app: nil, host: "news.ycombinator.com", seconds: 5, at: t0)
        let bucket = meter.ledger.hours["2026-12-01T12"]
        XCTAssertEqual(bucket?.apps, ["com.apple.Safari": 5])
        XCTAssertEqual(bucket?.domains, ["reddit.com": 5, "news.ycombinator.com": 5])
        let saved = (try? JSONEncoder().encode(meter.ledger)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertFalse(saved.contains("secret"))
        XCTAssertFalse(saved.contains("/r/"))
    }

    func testCapsEachTotalAtAnHour() {
        let meter = UsageMeter(store: nil)
        for _ in 0..<800 { meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0) }
        XCTAssertEqual(meter.ledger.hours["2026-12-01T12"]?.apps["com.apple.Safari"], 3600)
        XCTAssertEqual(meter.ledger.hours["2026-12-01T12"]?.domains["x.com"], 3600)
    }

    func testUploadsOnlyChangedHoursAndTheTopEntries() {
        let meter = UsageMeter(store: nil)
        for i in 0..<120 { meter.record(app: "com.example.app\(i)", host: nil, seconds: i + 1, at: t0) }
        meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0.addingTimeInterval(-3600))
        var uploads = meter.pendingUploads(now: t0)
        XCTAssertEqual(uploads.map(\.hour), ["2026-12-01T11", "2026-12-01T12"])
        XCTAssertEqual(uploads.last?.apps.count, UsageMeter.maxApps)
        XCTAssertEqual(uploads.last?.apps["com.example.app119"], 120)
        XCTAssertNil(uploads.last?.apps["com.example.app0"])
        uploads.forEach(meter.markUploaded)
        XCTAssertTrue(meter.pendingUploads(now: t0).isEmpty)
        meter.record(app: "com.apple.Safari", host: nil, seconds: 5, at: t0)
        uploads = meter.pendingUploads(now: t0)
        XCTAssertEqual(uploads.map(\.hour), ["2026-12-01T12"])
    }

    func testDropsHoursOlderThanAWeek() {
        let meter = UsageMeter(store: nil)
        meter.record(app: "com.apple.Safari", host: nil, seconds: 5, at: t0.addingTimeInterval(-8 * 86_400))
        meter.record(app: "com.apple.Safari", host: nil, seconds: 5, at: t0)
        XCTAssertEqual(meter.pendingUploads(now: t0).map(\.hour), ["2026-12-01T12"])
        meter.prune(now: t0)
        XCTAssertEqual(Array(meter.ledger.hours.keys), ["2026-12-01T12"])
    }

    func testPersists() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-usage-\(UUID().uuidString)/usage.json")
        let store = JSONFileStore<UsageLedger>(url: url, empty: { UsageLedger() })
        let meter = UsageMeter(store: store)
        meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0)
        try meter.save()
        XCTAssertEqual(UsageMeter(store: store).ledger, meter.ledger)
    }
}
