import XCTest
@testable import SiteBlockCore

final class RemoteCommandTests: XCTestCase {

    /// 2026-12-01 12:00:00 UTC, a whole second so millisecond round trips are exact.
    let now = Date(timeIntervalSince1970: 1_796_126_400)

    private func command(_ type: String, devices: [String] = ["mac", "android"],
                         extra: [String: FirestoreValue] = [:]) -> [String: FirestoreValue] {
        var fields: [String: FirestoreValue] = [
            "type": .string(type), "devices": .array(devices.map { .string($0) }),
            "createdAt": .integer(1_000), "createdBy": .string("nell"),
        ]
        for (key, value) in extra { fields[key] = value }
        return fields
    }

    private func target(_ kind: String, _ value: String) -> FirestoreValue {
        .map(["kind": .string(kind), "value": .string(value)])
    }

    private func ms(_ date: Date) -> FirestoreValue { .integer(Int64(date.timeIntervalSince1970 * 1000)) }

    func testAddBlockForThisMac() {
        let parsed = CommandParser.parse(id: "c1", fields: command("add_block", extra: ["target": target("domain", "reddit.com")]), now: now)
        XCTAssertEqual(parsed, ParsedCommand(id: "c1", createdAt: 1_000,
                                             decision: .apply(.addBlock(BlockTarget(kind: .domain, value: "reddit.com")))))
    }

    func testCommandsForTheOtherDeviceAreSkipped() {
        XCTAssertEqual(CommandParser.parse(id: "c1", fields: command("blocking_on", devices: ["android"]), now: now).decision,
                       .notForThisDevice)
    }

    func testAnythingUnknownOrWeakeningIsIgnored() {
        for type in ["remove_block", "blocking_off", "end_focus", "pause", ""] {
            let decision = CommandParser.parse(id: "c1", fields: command(type, extra: ["target": target("domain", "reddit.com")]), now: now).decision
            guard case .ignore = decision else { return XCTFail("\(type) was not ignored") }
        }
        var foreign = command("blocking_on")
        foreign["createdBy"] = .string("someone")
        guard case .ignore = CommandParser.parse(id: "c1", fields: foreign, now: now).decision else { return XCTFail("author") }
    }

    func testTargetsMustBeCanonicalAndBlockable() {
        for bad in [target("domain", "https://reddit.com/r/x"), target("domain", "Reddit.com"), target("app", "com.apple.finder"),
                    target("app", "not an id"), target("file", "x")] {
            guard case .ignore = CommandParser.parse(id: "c1", fields: command("add_block", extra: ["target": bad]), now: now).decision else {
                return XCTFail("\(bad) was not ignored")
            }
        }
        XCTAssertEqual(CommandParser.parse(id: "c1", fields: command("add_block", extra: ["target": target("app", "com.hnc.Discord")]), now: now).decision,
                       .apply(.addBlock(BlockTarget(kind: .app, value: "com.hnc.Discord"))))
    }

    func testFocusWindowsMustEndByThemselvesWithin12Hours() {
        let start = now.addingTimeInterval(600)
        func focus(from: Date = start, to end: Date, targets: [FirestoreValue]? = nil) -> CommandDecision {
            CommandParser.parse(id: "f1", fields: command("focus_window", extra: [
                "startsAt": ms(from), "endsAt": ms(end), "approvedProposalId": .string("prop001"),
                "targets": .array(targets ?? [target("domain", "x.com"), target("domain", "bad/url")]),
            ]), now: now).decision
        }
        XCTAssertEqual(focus(to: start.addingTimeInterval(3600)),
                       .apply(.focusWindow(FocusWindowSpec(id: "f1", templateID: "prop001", targets: [BlockTarget(kind: .domain, value: "x.com")],
                                                           startsAt: start, endsAt: start.addingTimeInterval(3600),
                                                           createdAt: Date(timeIntervalSince1970: 1)))))
        for end in [start.addingTimeInterval(13 * 3600), start, start.addingTimeInterval(-60)] {
            guard case .ignore = focus(to: end) else { return XCTFail("\(end) was not ignored") }
        }
        guard case .ignore = focus(from: now.addingTimeInterval(-7200), to: now.addingTimeInterval(-60)) else { return XCTFail("over") }
        guard case .ignore = focus(to: start.addingTimeInterval(3600), targets: [target("domain", "nope")]) else { return XCTFail("targets") }
    }

    func testRemoteTargetsRefuseSystemApps() {
        for id in ["com.apple.LocalAuthentication.UIAgent", "com.apple.SecurityAgent", "com.apple.authorizationhost",
                   "com.apple.Safari", "COM.APPLE.Notes"] {
            let decision = CommandParser.parse(id: "c1", fields: command("add_block", extra: ["target": target("app", id)]), now: now).decision
            guard case .ignore = decision else { return XCTFail("\(id) was not ignored") }
        }
        let start = now.addingTimeInterval(600)
        let focus = CommandParser.parse(id: "f1", fields: command("focus_window", extra: [
            "startsAt": ms(start), "endsAt": ms(start.addingTimeInterval(3600)), "approvedProposalId": .string("prop001"),
            "targets": .array([target("domain", "x.com"), target("app", "com.apple.LocalAuthentication.UIAgent")]),
        ]), now: now).decision
        guard case .ignore = focus else { return XCTFail("a focus window naming a system app was not ignored") }
    }

    func testTheSyncHostsCantBeBlockedRemotely() {
        for host in ["firestore.googleapis.com", "securetoken.googleapis.com", "identitytoolkit.googleapis.com", "googleapis.com",
                     "google.com", "accounts.google.com", "gstatic.com", "googleusercontent.com", "firebaseio.com",
                     "nell-abc.firebaseio.com", "firebaseapp.com", "captive.apple.com"] {
            let decision = CommandParser.parse(id: "c1", fields: command("add_block", extra: ["target": target("domain", host)]), now: now).decision
            guard case .ignore = decision else { return XCTFail("\(host) was not ignored") }
            XCTAssertNil(CommandParser.target(["kind": .string("domain"), "value": .string(host)]), host)
            XCTAssertFalse(RemoteDomainPolicy.isRemoteBlockable(host), host)
        }
        // Only whole labels match: a look-alike is an ordinary site.
        for host in ["notgoogleapis.com", "googleapis.com.evil.net", "apple.com"] {
            XCTAssertTrue(RemoteDomainPolicy.isRemoteBlockable(host), host)
        }
        let start = now.addingTimeInterval(600)
        let focus = CommandParser.parse(id: "f1", fields: command("focus_window", extra: [
            "startsAt": ms(start), "endsAt": ms(start.addingTimeInterval(3600)), "approvedProposalId": .string("prop001"),
            "targets": .array([target("domain", "x.com"), target("domain", "identitytoolkit.googleapis.com")]),
        ]), now: now).decision
        guard case .ignore = focus else { return XCTFail("a focus window naming a sync host was not ignored") }
    }

    func testSystemAppsAreRemoteBlockableOnlyOutsideSystem() {
        XCTAssertFalse(AppBlockPolicy.isRemoteBlockable("com.apple.Safari"))
        XCTAssertFalse(AppBlockPolicy.isRemoteBlockable("org.example.Tool",
                                                         locations: [URL(fileURLWithPath: "/System/Applications/Tool.app")]))
        XCTAssertTrue(AppBlockPolicy.isRemoteBlockable("com.hnc.Discord",
                                                        locations: [URL(fileURLWithPath: "/Applications/Discord.app")]))
        XCTAssertTrue(AppBlockPolicy.isRemoteBlockable("com.hnc.Discord",
                                                        locations: [URL(fileURLWithPath: "/System/Volumes/Data/Applications/Discord.app")]))
    }

    func testAppIdentifiers() {
        XCTAssertTrue(AppIdentifier.isValid("com.hnc.Discord"))
        XCTAssertFalse(AppIdentifier.isValid("Discord"))
        XCTAssertFalse(AppIdentifier.isValid("com.x/../y"))
        XCTAssertFalse(AppIdentifier.isValid("com.é.app"))
    }
}
