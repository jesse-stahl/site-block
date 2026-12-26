import XCTest
@testable import SiteBlockCore

final class UsageMeterTests: XCTestCase {

    /// 2026-12-01 12:00:00 UTC.
    let t0 = Date(timeIntervalSince1970: 1_796_126_400)

    /// A meter in a sync session that started well before every sample in these tests.
    private func signedIn() -> UsageMeter {
        let meter = UsageMeter(store: nil)
        meter.startSession(at: t0.addingTimeInterval(-30 * 86_400))
        return meter
    }

    private func tempStore() -> JSONFileStore<UsageLedger> {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-usage-\(UUID().uuidString)/usage.json")
        return JSONFileStore<UsageLedger>(url: url, empty: { UsageLedger() })
    }

    func testRecordsNothingWhileSignedOut() {
        let meter = UsageMeter(store: nil)
        XCTAssertFalse(meter.isRecording)
        meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0)
        XCTAssertTrue(meter.ledger.hours.isEmpty)
        XCTAssertTrue(meter.pendingUploads(now: t0).isEmpty)
    }

    func testUsageFromBeforeTheSessionIsNeverUploaded() throws {
        // Usage left on disk from before this sign-in (an older file, or a session that ended without a sign-out).
        let store = tempStore()
        try store.save(UsageLedger(hours: ["2026-12-01T11": UsageBucket(apps: ["com.apple.Safari": 60], revision: 1)]))
        let meter = UsageMeter(store: store)
        XCTAssertTrue(meter.pendingUploads(now: t0).isEmpty, "no session: nothing to upload")
        meter.startSession(at: t0.addingTimeInterval(1800))
        XCTAssertTrue(meter.isRecording)
        XCTAssertTrue(meter.pendingUploads(now: t0.addingTimeInterval(1800)).isEmpty)
        meter.record(app: "com.apple.Safari", host: nil, seconds: 5, at: t0.addingTimeInterval(1000))
        XCTAssertTrue(meter.pendingUploads(now: t0.addingTimeInterval(1900)).isEmpty, "recorded before the session started")
        meter.record(app: "com.apple.Safari", host: nil, seconds: 5, at: t0.addingTimeInterval(1900))
        let uploads = meter.pendingUploads(now: t0.addingTimeInterval(1900))
        XCTAssertEqual(uploads.map(\.hour), ["2026-12-01T12"])
        XCTAssertEqual(uploads.first?.apps, ["com.apple.Safari": 5])
        let reloaded = UsageMeter(store: store).ledger
        XCTAssertEqual(reloaded.sessionStart, t0.addingTimeInterval(1800), "the session start is saved")
        XCTAssertNil(reloaded.hours["2026-12-01T11"], "the old usage is gone from disk")
    }

    func testSigningOutDeletesUnsentUsage() throws {
        let store = tempStore()
        let meter = UsageMeter(store: store)
        meter.startSession(at: t0)
        meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0)
        try meter.save()
        meter.endSession()
        XCTAssertFalse(meter.isRecording)
        XCTAssertTrue(meter.ledger.hours.isEmpty)
        XCTAssertTrue(UsageMeter(store: store).ledger.hours.isEmpty, "deleted on disk too")
        meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0.addingTimeInterval(60))
        XCTAssertTrue(meter.ledger.hours.isEmpty)
    }

    func testHourKeysAreUTC() {
        XCTAssertEqual(UsageHourKey.key(for: t0), "2026-12-01T12")
        XCTAssertEqual(UsageHourKey.key(for: t0.addingTimeInterval(3599)), "2026-12-01T12")
        XCTAssertEqual(UsageHourKey.key(for: t0.addingTimeInterval(3600)), "2026-12-01T13")
    }

    func testKeepsOnlyAppIdsAndBareDomains() {
        let meter = signedIn()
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
        let meter = signedIn()
        for _ in 0..<800 { meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0) }
        XCTAssertEqual(meter.ledger.hours["2026-12-01T12"]?.apps["com.apple.Safari"], 3600)
        XCTAssertEqual(meter.ledger.hours["2026-12-01T12"]?.domains["x.com"], 3600)
    }

    func testUploadsOnlyChangedHoursAndTheTopEntries() {
        let meter = signedIn()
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
        let meter = signedIn()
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
        meter.startSession(at: t0)
        meter.record(app: "com.apple.Safari", host: "x.com", seconds: 5, at: t0)
        try meter.save()
        XCTAssertEqual(UsageMeter(store: store).ledger, meter.ledger)
    }
}
