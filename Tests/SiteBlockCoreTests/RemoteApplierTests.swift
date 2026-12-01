import XCTest
@testable import SiteBlockCore

@MainActor
private final class RecordingTarget: StrengthenOnlyTarget {
    var calls: [String] = []
    var serverNow: Date?
    func remoteAddDomain(_ domain: String) async -> Bool { calls.append("domain \(domain)"); return true }
    func remoteAddApp(_ bundleID: String) async -> Bool { calls.append("app \(bundleID)"); return false }
    func remoteTurnBlockingOn() async -> Bool { calls.append("on"); return true }
    func remoteAddFocusWindow(_ spec: FocusWindowSpec, serverNow: Date?) async -> Bool {
        calls.append("focus \(spec.id)")
        self.serverNow = serverNow
        return true
    }
}

@MainActor
final class RemoteApplierTests: XCTestCase {

    func testEachCommandMapsToExactlyOneStrengthenAction() async {
        let target = RecordingTarget()
        let spec = FocusWindowSpec(id: "f1", templateID: "p1", targets: [BlockTarget(kind: .domain, value: "x.com")],
                                   startsAt: Date(timeIntervalSince1970: 0), endsAt: Date(timeIntervalSince1970: 60))
        let domain = await RemoteApplier.apply(.addBlock(BlockTarget(kind: .domain, value: "x.com")), to: target)
        let app = await RemoteApplier.apply(.addBlock(BlockTarget(kind: .app, value: "com.hnc.Discord")), to: target)
        let on = await RemoteApplier.apply(.blockingOn, to: target)
        let focus = await RemoteApplier.apply(.focusWindow(spec), to: target)
        XCTAssertEqual([domain, app, on, focus], [true, false, true, true])
        XCTAssertEqual(target.calls, ["domain x.com", "app com.hnc.Discord", "on", "focus f1"])
        XCTAssertNil(target.serverNow)
        let server = Date(timeIntervalSince1970: 30)
        _ = await RemoteApplier.apply(.focusWindow(spec), to: target, serverNow: server)
        XCTAssertEqual(target.serverNow, server, "the server's time reaches the target")
    }
}
