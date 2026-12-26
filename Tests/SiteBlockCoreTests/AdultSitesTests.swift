import XCTest
@testable import SiteBlockCore

private final class FakeHosts: HostsApplying, @unchecked Sendable {
    var live: [String] = []
    var applied: [[String]] = []
    func apply(_ hosts: [String]) async throws { applied.append(hosts); live = hosts }
    func removeBlock() async throws { live = [] }
    func currentManagedHosts() async throws -> [String] { live }
}

private final class FakeAuth: PasswordAuthenticating, @unchecked Sendable {
    var calls = 0
    func authenticate(reason: String) async -> Bool { calls += 1; return true }
}

private struct FakeError: Error {}

private final class FakeFetcher: AdultListFetching, @unchecked Sendable {
    var result: Result<Data, Error>
    var calls = 0
    init(_ result: Result<Data, Error>) { self.result = result }
    func fetchAdultList() async throws -> Data { calls += 1; return try result.get() }
}

/// Wall clock and uptime move together unless a test moves one alone.
private final class TestClock: @unchecked Sendable {
    var now = Date(timeIntervalSinceReferenceDate: 5_000_000)
    var uptime: TimeInterval = 1_000
    func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s); uptime += s }
}

/// A hosts file listing site0.com, site1.com, …
private func listData(_ count: Int) -> Data {
    Data((0..<count).map { "0.0.0.0 site\($0).com" }.joined(separator: "\n").utf8)
}

private func temporaryDirectory() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("siteblock-adult-\(UUID().uuidString)")
}

// MARK: - Parsing, limits and the cache

final class AdultSitesListTests: XCTestCase {

    func testParseTakesOnlyValidDomains() throws {
        let header = """
        # Title: a comment
        127.0.0.1 localhost
        ::1 localhost
        255.255.255.255 broadcasthost
        0.0.0.0 0.0.0.0
        0.0.0.0 10.0.0.1
        0.0.0.0 localhost
        0.0.0.0 localhost.localdomain
        0.0.0.0 bad_name.com
        0.0.0.0 b\u{301}ad.com
        0.0.0.0 https://scheme.com/path
        0.0.0.0 two.com names.com
        0.0.0.0
        6.6.6.6 wrong-address.com
        0.0.0.0 Adult.com # trailing comment
        0.0.0.0 www.adult.com
        0.0.0.0 adult.com

        """
        let domains = try AdultSites.parse(Data(header.utf8) + listData(10_000), previousCount: 0)
        XCTAssertEqual(Array(domains.prefix(2)), ["adult.com", "www.adult.com"],
                       "a listed www. host is kept: without expansion nothing else would cover it")
        XCTAssertEqual(domains.count, 10_002, "everything else was dropped")
    }

    func testAnOverlongWWWEntryIsDropped() {
        // Valid without its www., but too long with it — the helper would refuse the whole set.
        let label = String(repeating: "a", count: 61)
        let bare = [label, label, label, label].joined(separator: ".") + ".com"
        XCTAssertEqual(AdultSites.entry(from: bare), bare)
        XCTAssertNil(AdultSites.entry(from: "www." + bare))
    }

    func testParseRejectsUnhealthyDownloads() {
        func rejection(_ data: Data, previousCount: Int = 0) -> AdultListRejection? {
            do { _ = try AdultSites.parse(data, previousCount: previousCount); return nil }
            catch { return error as? AdultListRejection }
        }
        XCTAssertEqual(rejection(Data(count: AdultSites.maxDownloadBytes + 1)), .tooLarge)
        XCTAssertEqual(rejection(listData(9_999)), .tooFew)
        XCTAssertEqual(rejection(Data("<html>Not found</html>".utf8)), .tooFew)
        XCTAssertEqual(rejection(listData(10_000), previousCount: 20_001), .shrank)
        XCTAssertNil(rejection(listData(10_000), previousCount: 20_000))
    }

    func testBuiltInListIsValid() {
        XCTAssertTrue(AdultSiteList.builtIn.isFallback)
        XCTAssertTrue(AdultSiteList.builtIn.domains.allSatisfy { AdultSites.entry(from: $0) == $0 })
    }

    func testRejectedRefreshKeepsTheCache() async throws {
        let fetcher = FakeFetcher(.success(listData(20_002)))
        let source = AdultSiteSource(cacheURL: temporaryDirectory().appendingPathComponent("adultsites.json"),
                                     fetcher: fetcher)
        let fresh = try await source.refresh(now: Date(timeIntervalSinceReferenceDate: 1))
        fetcher.result = .success(listData(10_000))
        do {
            _ = try await source.refresh(now: Date(timeIntervalSinceReferenceDate: 2))
            XCTFail("a list under half the cached size must be rejected")
        } catch {
            XCTAssertEqual(error as? AdultListRejection, .shrank)
        }
        let loaded = await source.load()
        XCTAssertEqual(loaded, fresh)
    }

    func testInvalidCacheIsIgnored() async throws {
        let url = temporaryDirectory().appendingPathComponent("adultsites.json")
        let domains = (0..<10_000).map { "site\($0).com" } + ["evil.com\n6.6.6.6 bank.com"]
        try JSONFileStore(url: url, empty: { AdultSiteList.builtIn })
            .save(AdultSiteList(domains: domains, updated: Date()))
        let loaded = await AdultSiteSource(cacheURL: url, fetcher: FakeFetcher(.failure(FakeError()))).load()
        XCTAssertEqual(loaded, .builtIn)
    }

    func testOldSettingsLoadWithTheCategoryOff() throws {
        let json = #"{"domains": ["facebook.com"], "isBlocking": true}"#.data(using: .utf8)!
        XCTAssertFalse(try JSONDecoder().decode(BlockList.self, from: json).blocksAdultSites)
    }
}

// MARK: - Hosts file at full size

final class AdultSitesHostsFileTests: XCTestCase {

    private func makeWriter(_ content: String) throws -> HostsFileWriter {
        let dir = temporaryDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("hosts")
        try Data(content.utf8).write(to: url)
        return HostsFileWriter(path: url)
    }

    func testApplyAndRemoveWith77000Entries() throws {
        let preamble = "127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost\n"
        let writer = try makeWriter(preamble)
        let hosts = (0..<77_000).map { "site\($0).com" }

        try writer.apply(hosts)
        XCTAssertEqual(try writer.currentManagedHosts(), hosts)

        let stamp = writer.stamp()
        try writer.apply(hosts)
        XCTAssertEqual(writer.stamp(), stamp, "same content → the file is not rewritten")

        try writer.removeRegion()
        XCTAssertEqual(try writer.read(), preamble)
    }

    func testWriterRefusesInvalidOrOversizedSets() throws {
        let writer = try makeWriter("127.0.0.1\tlocalhost\n")
        XCTAssertThrowsError(try writer.apply(["ok.com", "evil.com\n6.6.6.6 bank.com"])) {
            XCTAssertEqual($0 as? HostsFileError, .invalidHost)
        }
        XCTAssertThrowsError(try writer.apply(Array(repeating: "a.com", count: HostsFile.maxHosts + 1))) {
            XCTAssertEqual($0 as? HostsFileError, .tooManyHosts)
        }
        XCTAssertEqual(try writer.read(), "127.0.0.1\tlocalhost\n", "file untouched")
    }

    func testDigestIgnoresOrderAndDuplicates() {
        XCTAssertEqual(HostsFile.digest(of: ["a.com", "b.com"]), HostsFile.digest(of: ["b.com", "a.com", "b.com"]))
        XCTAssertNotEqual(HostsFile.digest(of: ["a.com"]), HostsFile.digest(of: ["a.com", "b.com"]))
    }
}

// MARK: - AppModel

@MainActor
final class AppModelAdultSitesTests: XCTestCase {

    private let day: TimeInterval = 24 * 60 * 60

    private struct Fixture {
        let model: AppModel
        let hosts = FakeHosts()
        let auth = FakeAuth()
        let fetcher: FakeFetcher
        let clock: TestClock
        let dir: URL

        @MainActor
        init(fetcher: FakeFetcher = FakeFetcher(.success(listData(10_000))),
             clock: TestClock = TestClock(), dir: URL = temporaryDirectory()) {
            self.fetcher = fetcher
            self.clock = clock
            self.dir = dir
            model = AppModel(store: BlockListStore(url: dir.appendingPathComponent("blocklist.json")),
                             hosts: hosts, auth: auth,
                             adultSites: AdultSiteSource(cacheURL: dir.appendingPathComponent("adultsites.json"),
                                                         fetcher: fetcher),
                             clock: { clock.now }, uptime: { clock.uptime })
        }
    }

    func testOffByDefaultAndNothingIsDownloaded() async {
        let f = Fixture()
        await f.model.turnBlockingOn()
        await f.model.refreshAdultSitesIfDue()
        XCTAssertFalse(f.model.blocksAdultSites)
        XCTAssertEqual(f.fetcher.calls, 0)
        XCTAssertEqual(f.hosts.live, [])
    }

    func testSwitchingOnIsInstantThenUsesTheFullListWithoutExpansion() async throws {
        let f = Fixture()
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()
        XCTAssertNil(f.model.pending)
        XCTAssertEqual(f.auth.calls, 0)
        XCTAssertEqual(f.hosts.applied.dropFirst().first, AdultSiteList.builtIn.domains,
                       "something is enforced before the download finishes")
        XCTAssertEqual(f.hosts.live.count, 10_000, "one entry per listed domain — no www./m./… variants")
        XCTAssertEqual(f.model.adultList?.updated, f.clock.now)
        XCTAssertEqual(f.model.blockingStatus, .active)

        let saved = try String(contentsOf: f.dir.appendingPathComponent("blocklist.json"), encoding: .utf8)
        XCTAssertFalse(saved.contains("site0.com"), "the list is stored apart from the settings")
    }

    func testDeduplicatesAgainstOwnDomains() async {
        let f = Fixture()
        await f.model.addDomain("site1.com")
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()
        XCTAssertEqual(f.hosts.live.filter { $0 == "site1.com" }.count, 1)
        XCTAssertTrue(f.hosts.live.contains("www.site1.com"), "his own domains are still expanded")
        XCTAssertEqual(f.hosts.live.count, Domain.expand("site1.com").count + 9_999)
    }

    func testFailedFirstDownloadUsesTheBuiltInListAndRetries() async {
        let f = Fixture(fetcher: FakeFetcher(.failure(FakeError())))
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()
        XCTAssertEqual(f.hosts.live, AdultSiteList.builtIn.domains)
        XCTAssertEqual(f.model.adultList?.isFallback, true)
        XCTAssertTrue(f.model.adultRefreshFailed)

        f.fetcher.result = .success(listData(10_000))
        await f.model.refreshAdultSitesIfDue()
        XCTAssertEqual(f.fetcher.calls, 1, "no hammering after a failure")
        f.clock.advance(60 * 60)
        await f.model.refreshAdultSitesIfDue()
        XCTAssertEqual(f.hosts.live.count, 10_000)
        XCTAssertFalse(f.model.adultRefreshFailed)
    }

    func testRefreshesWeeklyAndAFailureKeepsTheCachedList() async {
        let f = Fixture()
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()
        let list = f.model.adultList

        f.clock.advance(6 * day)
        await f.model.refreshAdultSitesIfDue()
        XCTAssertEqual(f.fetcher.calls, 1, "not due yet")

        f.fetcher.result = .failure(FakeError())
        f.clock.advance(day)
        await f.model.refreshAdultSitesIfDue()
        XCTAssertEqual(f.fetcher.calls, 2)
        XCTAssertTrue(f.model.adultRefreshFailed)
        XCTAssertEqual(f.model.adultList, list)
        XCTAssertEqual(f.hosts.live.count, 10_000)
    }

    func testRelaunchEnforcesTheCachedList() async {
        let first = Fixture()
        await first.model.turnBlockingOn()
        await first.model.turnAdultSitesOn()

        let second = Fixture(fetcher: FakeFetcher(.failure(FakeError())), clock: first.clock, dir: first.dir)
        await second.model.reconcileOnLaunch()
        XCTAssertEqual(second.hosts.applied.map(\.count), [10_000], "never applied without the category")
        XCTAssertEqual(second.model.blockingStatus, .active)
    }

    func testLosingTheCacheKeepsTheLiveListUntilADownloadSucceeds() async throws {
        let first = Fixture()
        await first.model.addDomain("facebook.com")
        await first.model.turnBlockingOn()
        await first.model.turnAdultSitesOn()
        let before = Set(first.hosts.live)
        try FileManager.default.removeItem(at: first.dir.appendingPathComponent("adultsites.json"))

        let second = Fixture(fetcher: FakeFetcher(.failure(FakeError())), clock: first.clock, dir: first.dir)
        second.hosts.live = first.hosts.live
        await second.model.reconcileOnLaunch()
        await second.model.refreshAdultSitesIfDue()
        XCTAssertEqual(Set(second.hosts.live), before.union(AdultSiteList.builtIn.domains))
        XCTAssertFalse(second.model.adultList?.domains.contains("facebook.com") ?? true, "own domains stay out of the category")

        second.fetcher.result = .success(listData(10_000))
        second.clock.advance(60 * 60)
        await second.model.refreshAdultSitesIfDue()
        XCTAssertEqual(Set(second.hosts.live), before)
    }

    func testFailedSavesAreStillShownAfterTheDownload() async throws {
        // A directory in a file's place makes saving it fail.
        let f = Fixture()
        await f.model.turnBlockingOn()
        let list = f.dir.appendingPathComponent("blocklist.json")
        try FileManager.default.removeItem(at: list)
        try FileManager.default.createDirectory(at: list.appendingPathComponent("x"), withIntermediateDirectories: true)
        await f.model.turnAdultSitesOn()
        XCTAssertEqual(f.hosts.live.count, 10_000)
        XCTAssertEqual(f.model.status?.hasPrefix("Couldn't save your list"), true)

        let g = Fixture()
        try FileManager.default.createDirectory(at: g.dir.appendingPathComponent("adultsites.json/x"), withIntermediateDirectories: true)
        await g.model.turnBlockingOn()
        await g.model.turnAdultSitesOn()
        XCTAssertEqual(g.hosts.live.count, 10_000)
        XCTAssertEqual(g.model.status?.hasPrefix("Couldn't save the adult sites list"), true)
    }

    func testVerifyIsQuietWhenTheFullListIsLiveAndHealsDrift() async {
        let f = Fixture()
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()
        let writes = f.hosts.applied.count
        await f.model.verifyEnforcement()
        XCTAssertEqual(f.hosts.applied.count, writes)

        f.hosts.live.removeLast()
        await f.model.verifyEnforcement()
        XCTAssertEqual(f.hosts.live.count, 10_000)
    }

    /// Switching off is also how the category is paused, so this covers both.
    func testSwitchingOffOrPausingIsGatedWhileBlocking() async {
        let f = Fixture()
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()

        f.model.turnAdultSitesOff()
        XCTAssertEqual(f.model.pending, .turnOffAdultSites)
        let early = await f.model.confirmPending()
        XCTAssertFalse(early)
        XCTAssertTrue(f.model.blocksAdultSites)
        XCTAssertEqual(f.hosts.live.count, 10_000)

        f.clock.advance(330)
        f.model.tick()
        let confirmed = await f.model.confirmPending()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(f.auth.calls, 1)
        XCTAssertFalse(f.model.blocksAdultSites)
        XCTAssertEqual(f.hosts.live, [])
        XCTAssertTrue(f.model.isBlocking, "only the category was switched off")
        XCTAssertEqual(f.model.blockingStatus, .active)
    }

    func testMovingTheClockForwardDoesNotShortenTheSwitchOffWait() async {
        let f = Fixture()
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()
        f.model.turnAdultSitesOff()
        f.clock.now = f.clock.now.addingTimeInterval(330)
        f.model.tick()
        XCTAssertFalse(f.model.canConfirm)
        XCTAssertEqual(f.model.pending, .turnOffAdultSites)
    }

    /// The category belongs to the block list: a focus window neither enforces it nor drops it.
    func testFocusWindowsCombineWithTheCategory() async {
        let f = Fixture()
        await f.model.turnAdultSitesOn()
        let window = FocusWindowSpec(id: "f1", templateID: "prop001", targets: [BlockTarget(kind: .domain, value: "x.com")],
                                     startsAt: f.clock.now, endsAt: f.clock.now.addingTimeInterval(3600))
        let added = await f.model.addFocusWindow(window)
        XCTAssertTrue(added)
        XCTAssertEqual(Set(f.hosts.live), Set(Domain.expand("x.com")), "blocking is off, so only the window is enforced")
        XCTAssertEqual(f.model.blockingStatus, .active)

        await f.model.turnBlockingOn()
        XCTAssertEqual(f.hosts.live.count, Domain.expand("x.com").count + 10_000)
        XCTAssertEqual(f.model.blockingStatus, .active)

        f.clock.advance(3601)
        await f.model.refreshFocus()
        XCTAssertEqual(f.hosts.live.count, 10_000, "the window ended; the category stays")
        XCTAssertEqual(f.model.blockingStatus, .active)
    }

    func testSwitchingOffCannotReuseAnotherActionsTimer() async {
        let f = Fixture()
        await f.model.turnBlockingOn()
        await f.model.turnAdultSitesOn()
        f.model.requestTurnOff()
        f.model.turnAdultSitesOff()
        XCTAssertEqual(f.model.pending, .turnOff)
        XCTAssertTrue(f.model.blocksAdultSites)
    }

    func testSwitchingOffIsFreeWhileBlockingIsOff() async {
        let f = Fixture()
        await f.model.turnAdultSitesOn()
        XCTAssertTrue(f.hosts.applied.isEmpty, "blocking is off, so the system is not touched")
        f.model.turnAdultSitesOff()
        XCTAssertFalse(f.model.blocksAdultSites)
        XCTAssertNil(f.model.pending)
    }
}
