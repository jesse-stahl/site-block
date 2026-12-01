import Foundation

/// What a synced block command can target. Mirrors nell's `BlockTarget` (src/shared/device-sync.ts).
public struct BlockTarget: Codable, Equatable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case domain, app }
    public let kind: Kind
    public let value: String

    public init(kind: Kind, value: String) {
        self.kind = kind
        self.value = value
    }
}

/// Bundle identifiers a synced command may name: 1-200 ASCII letters, digits, dots, underscores or hyphens,
/// with at least one dot (nell's `APP_ID` rule).
public enum AppIdentifier {
    public static func isValid(_ id: String) -> Bool {
        guard (1...200).contains(id.count), id.contains(".") else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "_" || scalar == "-")
        }
    }
}

/// A focus window as nell sent it, before this Mac schedules it (see `FocusSchedule`).
public struct FocusWindowSpec: Equatable, Sendable {
    public let id: String
    /// The focus template proposal Jesse confirmed once in Telegram.
    public let templateID: String
    public let targets: [BlockTarget]
    public let startsAt: Date
    public let endsAt: Date
    /// When nell created the command. Without the server's time, acceptance is never taken as earlier than this,
    /// so a Mac clock set back can't delay the window.
    public let createdAt: Date?

    public init(id: String, templateID: String, targets: [BlockTarget], startsAt: Date, endsAt: Date, createdAt: Date? = nil) {
        self.id = id
        self.templateID = templateID
        self.targets = targets
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.createdAt = createdAt
    }
}

/// The only three things nell can ask this Mac to do. There is deliberately no case that removes, pauses,
/// turns off or ends anything: weakening stays behind the on-device wait, confirm window and password.
public enum RemoteCommand: Equatable, Sendable {
    case addBlock(BlockTarget)
    case blockingOn
    case focusWindow(FocusWindowSpec)
}

public enum CommandDecision: Equatable, Sendable {
    case apply(RemoteCommand)
    /// Acknowledged as "ignored"; nothing changes on this Mac.
    case ignore(String)
    /// For the other device only: no ack, nothing changes.
    case notForThisDevice
}

public struct ParsedCommand: Equatable, Sendable {
    public let id: String
    public let createdAt: Int64
    public let decision: CommandDecision

    public init(id: String, createdAt: Int64, decision: CommandDecision) {
        self.id = id
        self.createdAt = createdAt
        self.decision = decision
    }
}

public enum CommandParser {
    public static let deviceID = "mac"
    public static let maxFocusLength: TimeInterval = 12 * 3600
    public static let maxFocusTargets = 200

    /// Reads one `block_commands` document. Anything unknown, malformed, foreign or over-long is ignored, never applied.
    /// `now` should be the server's time when there is one (`SyncEngine`), so a wrong Mac clock can't make a window
    /// look over.
    public static func parse(id: String, fields: [String: FirestoreValue], now: Date) -> ParsedCommand {
        let createdAt = fields["createdAt"]?.int64Value ?? 0
        func decided(_ decision: CommandDecision) -> ParsedCommand { ParsedCommand(id: id, createdAt: createdAt, decision: decision) }
        func ignore(_ why: String) -> ParsedCommand { decided(.ignore(why)) }

        let devices = (fields["devices"]?.arrayValue ?? []).compactMap(\.stringValue)
        guard devices.contains(deviceID) else { return decided(.notForThisDevice) }
        guard fields["createdBy"]?.stringValue == "nell" else { return ignore("not created by nell") }

        switch fields["type"]?.stringValue {
        case "add_block":
            if let map = fields["target"]?.mapValue, namesSystemApp(map) { return ignore("system apps can't be blocked remotely") }
            if let map = fields["target"]?.mapValue, namesSyncHost(map) { return ignore("sync hosts can't be blocked remotely") }
            guard let map = fields["target"]?.mapValue, let target = target(map) else { return ignore("bad target") }
            return decided(.apply(.addBlock(target)))
        case "blocking_on":
            return decided(.apply(.blockingOn))
        case "focus_window":
            guard let start = fields["startsAt"]?.int64Value, let end = fields["endsAt"]?.int64Value else { return ignore("bad times") }
            let startsAt = Date(timeIntervalSince1970: TimeInterval(start) / 1000)
            let endsAt = Date(timeIntervalSince1970: TimeInterval(end) / 1000)
            guard endsAt > startsAt, endsAt.timeIntervalSince(startsAt) <= maxFocusLength else {
                return ignore("a focus window must end after it starts and last at most 12 hours")
            }
            guard endsAt > now else { return ignore("already over") }
            let raw = fields["targets"]?.arrayValue ?? []
            guard raw.count <= maxFocusTargets else { return ignore("too many targets") }
            if raw.contains(where: { $0.mapValue.map(namesSystemApp) ?? false }) { return ignore("a focus window can't name a system app") }
            if raw.contains(where: { $0.mapValue.map(namesSyncHost) ?? false }) { return ignore("a focus window can't name a sync host") }
            let targets = raw.compactMap { $0.mapValue.flatMap(target) }
            guard !targets.isEmpty else { return ignore("no valid targets") }
            guard let template = fields["approvedProposalId"]?.stringValue, !template.isEmpty else { return ignore("no approved template") }
            let created = Date(timeIntervalSince1970: TimeInterval(createdAt) / 1000)
            return decided(.apply(.focusWindow(FocusWindowSpec(id: id, templateID: template, targets: targets, startsAt: startsAt,
                                                               endsAt: endsAt, createdAt: created))))
        default:
            return ignore("unknown command type")
        }
    }

    /// A target this Mac can enforce: a canonical domain that isn't a sync host, or a valid bundle id that isn't a
    /// system app.
    public static func target(_ map: [String: FirestoreValue]) -> BlockTarget? {
        guard let value = map["value"]?.stringValue else { return nil }
        switch map["kind"]?.stringValue {
        case "domain":
            return Domain.normalize(value) == value && RemoteDomainPolicy.isRemoteBlockable(value) ? BlockTarget(kind: .domain, value: value) : nil
        case "app":
            return AppIdentifier.isValid(value) && AppBlockPolicy.isRemoteBlockable(value) ? BlockTarget(kind: .app, value: value) : nil
        default:
            return nil
        }
    }

    /// An app target naming a system app (`com.apple.*` or never-blockable): the whole command is ignored.
    static func namesSystemApp(_ map: [String: FirestoreValue]) -> Bool {
        guard map["kind"]?.stringValue == "app", let value = map["value"]?.stringValue else { return false }
        return !AppBlockPolicy.isRemoteBlockable(value)
    }

    /// A domain target naming a host sync needs (`RemoteDomainPolicy`): the whole command is ignored.
    static func namesSyncHost(_ map: [String: FirestoreValue]) -> Bool {
        guard map["kind"]?.stringValue == "domain", let value = map["value"]?.stringValue else { return false }
        return !RemoteDomainPolicy.isRemoteBlockable(Domain.normalize(value) ?? value)
    }
}

/// Hosts nell can never block remotely: the ones sync itself needs (Firestore, Firebase Auth's token and sign-in
/// endpoints, Google's static and user content) and Apple's connectivity check. Blocking one would cut sync off,
/// so no later command (or ack) could ever reach this Mac. A host matches an entry exactly or as a subdomain.
public enum RemoteDomainPolicy {
    public static let neverBlock = ["googleapis.com", "google.com", "gstatic.com", "googleusercontent.com",
                                    "firebaseio.com", "firebaseapp.com", "captive.apple.com"]

    public static func isRemoteBlockable(_ host: String) -> Bool {
        let host = host.lowercased()
        return !neverBlock.contains { host == $0 || host.hasSuffix("." + $0) }
    }
}
