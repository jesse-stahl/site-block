import Foundation

/// An ack still to send for a command already handled here.
public struct PendingAck: Codable, Equatable, Sendable {
    public let id: String
    public let result: String

    public init(id: String, result: String) {
        self.id = id
        self.result = result
    }
}

/// What the engine remembers between runs (`sync-state.json`). If it is lost, commands this Mac already acked are
/// still skipped (the engine checks its acks on the server before applying anything).
public struct SyncState: Codable, Equatable, Sendable {
    /// Highest `createdAt` handled (never later than now plus `maxClockSkewMillis`); the next pass starts an hour
    /// before it and pages forward from there.
    public var cursor: Int64 = 0
    /// Ids already handled (the last 1000). A command is handled once it is applied, even if its ack failed.
    public var seen: [String] = []
    /// Acks that failed to send; retried at the start of every pass.
    public var pendingAcks: [PendingAck] = []
    public var lastSyncAt: Date?
    public var lastUsageUploadAt: Date?
    public var lastError: String?
    /// The `SyncConfig.accountID` this state was built under.
    public var account: String?
    /// The Firebase project id. Another project starts over; a new API key for the same project keeps the state.
    public var project: String?

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case cursor, seen, pendingAcks, lastSyncAt, lastUsageUploadAt, lastError, account, project
    }

    /// Fields an older `sync-state.json` lacks fall back to empty, so loading it never throws the handled ids away.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cursor = try c.decodeIfPresent(Int64.self, forKey: .cursor) ?? 0
        seen = try c.decodeIfPresent([String].self, forKey: .seen) ?? []
        pendingAcks = try c.decodeIfPresent([PendingAck].self, forKey: .pendingAcks) ?? []
        lastSyncAt = try c.decodeIfPresent(Date.self, forKey: .lastSyncAt)
        lastUsageUploadAt = try c.decodeIfPresent(Date.self, forKey: .lastUsageUploadAt)
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        account = try c.decodeIfPresent(String.self, forKey: .account)
        project = try c.decodeIfPresent(String.self, forKey: .project)
    }

    /// The project this state belongs to (older files only recorded `account`, "project/apiKey").
    var resolvedProject: String? {
        project ?? account.flatMap { $0.split(separator: "/", maxSplits: 1).first.map(String.init) }
    }
}

public struct SyncReport: Equatable, Sendable {
    public var applied: [String] = []
    public var ignored: [String] = []
    public var uploadedHours = 0
    public var error: String?

    public init() {}
}

/// One sync pass: heartbeat and usage when due, then nell's commands. Commands reach the Mac only through
/// `StrengthenOnlyTarget`, so nothing synced can weaken blocking.
@MainActor
public final class SyncEngine {

    public static let overlapMillis: Int64 = 3_600_000
    public static let maxSeen = 1000
    public static let usageInterval: TimeInterval = 15 * 60
    public static let pageSize = 200
    public static let usageBatch = 20
    /// How far in the future a command's `createdAt` may move the cursor. A later timestamp is clamped, so one
    /// bad clock can't push the cursor past every real command.
    public static let maxClockSkewMillis: Int64 = 5 * 60_000
    /// A safety stop for one pass; the next pass carries on.
    public static let maxPages = 50

    public private(set) var state: SyncState

    private let api: FirestoreAPI
    private let target: StrengthenOnlyTarget
    private let meter: UsageMeter
    private let store: JSONFileStore<SyncState>?
    private let appVersion: String
    private let clock: () -> Date
    private let uptime: () -> TimeInterval
    /// The server's time from the last page read this pass, with the monotonic reading when it arrived.
    private var serverMark: (time: Date, uptime: TimeInterval)?

    /// - Parameters:
    ///   - account: the `SyncConfig.accountID`.
    ///   - project: the `SyncConfig.projectID`. Saved state from another project is reset (cursor, handled ids,
    ///     pending acks), since its command ids and times mean nothing there. A new API key for the same project
    ///     keeps it: those are the same commands, and re-applying one could undo what Jesse removed through the gate.
    public init(api: FirestoreAPI, target: StrengthenOnlyTarget, meter: UsageMeter, store: JSONFileStore<SyncState>?,
                appVersion: String, account: String = "", project: String = "", clock: @escaping () -> Date = { Date() },
                uptime: @escaping () -> TimeInterval = MonotonicClock.now) {
        self.api = api
        self.target = target
        self.meter = meter
        self.store = store
        self.appVersion = appVersion
        self.clock = clock
        self.uptime = uptime
        let loaded = (try? store?.load()) ?? SyncState()
        if loaded.account == account {
            state = loaded
        } else {
            if !project.isEmpty, loaded.resolvedProject == project {
                state = loaded
            } else {
                state = SyncState()
            }
            state.account = account
            state.project = project.isEmpty ? nil : project
            try? store?.save(state)
        }
    }

    /// `~/Library/Application Support/SiteBlock/sync-state.json`.
    public static func defaultStateURL() -> URL {
        BlockListStore.defaultURL().deletingLastPathComponent().appendingPathComponent("sync-state.json")
    }

    /// Heartbeat and usage (when due), then commands. The two steps fail separately: a usage upload the server
    /// refuses never stops nell's commands from being pulled. The first error is reported.
    ///
    /// `isCurrent` says whether the sign-in this pass started under still holds. Once it doesn't (signed out
    /// mid-pass), the pass stops: no more uploads, commands or acks.
    @discardableResult
    public func syncOnce(forceUsage: Bool = false, isCurrent: () -> Bool = { true }) async -> SyncReport {
        var report = SyncReport()
        let now = clock()
        var failure: String?
        let due = forceUsage || state.lastUsageUploadAt.map {
            // A negative gap means the clock was corrected backwards past the last upload: due now.
            let elapsed = now.timeIntervalSince($0)
            return elapsed < 0 || elapsed >= Self.usageInterval
        } ?? true
        if due && isCurrent() {
            do {
                try await api.commit([heartbeat()])
                report.uploadedHours = try await uploadUsage(now: now)
                state.lastUsageUploadAt = now
            } catch {
                failure = Self.describe(error)
            }
        }
        do {
            guard isCurrent() else { throw SyncError.notSignedIn }
            try await pullCommands(into: &report, isCurrent: isCurrent)
            guard isCurrent() else { throw SyncError.notSignedIn }
            state.lastSyncAt = now
        } catch {
            failure = failure ?? Self.describe(error)
        }
        state.lastError = failure
        report.error = failure
        try? store?.save(state)
        return report
    }

    private static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    private func heartbeat() -> FirestoreWrite {
        FirestoreWrite(path: "devices/\(SyncConfig.deviceID)",
                       fields: ["kind": .string(SyncConfig.deviceID), "appVersion": .string(String(appVersion.prefix(40)))],
                       serverTimeField: "lastSeenAt")
    }

    /// Exactly the four fields the rules allow: hour, apps, domains (+ server-time submittedAt).
    static func usageWrite(_ upload: UsageUpload) -> FirestoreWrite {
        FirestoreWrite(path: "devices/\(SyncConfig.deviceID)/usage/\(upload.hour)", fields: [
            "hour": .string(upload.hour),
            "apps": .map(upload.apps.mapValues { .integer(Int64($0)) }),
            "domains": .map(upload.domains.mapValues { .integer(Int64($0)) }),
        ], serverTimeField: "submittedAt")
    }

    private func uploadUsage(now: Date) async throws -> Int {
        meter.prune(now: now)
        let uploads = meter.pendingUploads(now: now)
        var start = 0
        while start < uploads.count {
            let chunk = Array(uploads[start..<min(start + Self.usageBatch, uploads.count)])
            try await api.commit(chunk.map(Self.usageWrite))
            chunk.forEach(meter.markUploaded)
            start += Self.usageBatch
        }
        try? meter.save()
        return uploads.count
    }

    /// Sends the acks that failed before, then pulls new commands. A failing ack never holds back new commands;
    /// its error is still reported.
    private func pullCommands(into report: inout SyncReport, isCurrent: () -> Bool) async throws {
        serverMark = nil
        let ackError = await retryPendingAcks(isCurrent: isCurrent)
        try await pullPages(into: &report, isCurrent: isCurrent)
        if let ackError { throw ackError }
    }

    private func retryPendingAcks(isCurrent: () -> Bool) async -> Error? {
        for ack in state.pendingAcks {
            guard isCurrent() else { return SyncError.notSignedIn }
            do {
                try await send(ack)
            } catch {
                return error
            }
        }
        return nil
    }

    /// Reads every command from an hour before the cursor on, a page at a time with a stable (createdAt, id)
    /// cursor, until a page comes back short.
    ///
    /// A command is marked handled (and saved) as soon as it is applied, before its ack goes out, so a failed ack
    /// never makes it apply again: the ack is queued and retried. Commands this Mac already acked on an earlier
    /// run (state lost) are skipped without applying them.
    private func pullPages(into report: inout SyncReport, isCurrent: () -> Bool) async throws {
        let ceiling = Int64(clock().timeIntervalSince1970 * 1000) + Self.maxClockSkewMillis
        state.cursor = min(state.cursor, ceiling)
        let since = max(0, state.cursor - Self.overlapMillis)
        var after: CommandCursor?
        var seen = Set(state.seen)
        for _ in 0..<Self.maxPages {
            let page = try await api.commands(since: since, after: after, limit: Self.pageSize)
            let docs = page.documents
            if let time = page.serverTime { serverMark = (time, uptime()) }
            let fresh = docs.filter { !seen.contains($0.id) && Self.isSafeID($0.id) }
            let acked = fresh.isEmpty ? [] : try await api.ackedIDs(fresh.map(\.id))
            for doc in fresh {
                guard isCurrent() else { throw SyncError.notSignedIn }
                let parsed = CommandParser.parse(id: doc.id, fields: doc.fields, now: serverNow() ?? clock())
                var result: String?
                if !acked.contains(doc.id) {
                    switch parsed.decision {
                    case .notForThisDevice:
                        break
                    case .ignore:
                        result = "ignored"
                        report.ignored.append(doc.id)
                    case .apply(let command):
                        let ok = await RemoteApplier.apply(command, to: target, serverNow: serverNow())
                        result = ok ? "applied" : "ignored"
                        if ok { report.applied.append(doc.id) } else { report.ignored.append(doc.id) }
                    }
                }
                state.cursor = max(state.cursor, min(parsed.createdAt, ceiling))
                seen.insert(doc.id)
                state.seen.append(doc.id)
                if state.seen.count > Self.maxSeen { state.seen.removeFirst(state.seen.count - Self.maxSeen) }
                let ack = result.map { PendingAck(id: doc.id, result: $0) }
                if let ack {
                    state.pendingAcks.append(ack)
                    if state.pendingAcks.count > Self.maxSeen { state.pendingAcks.removeFirst(state.pendingAcks.count - Self.maxSeen) }
                }
                try? store?.save(state)
                guard isCurrent() else { throw SyncError.notSignedIn }
                if let ack { try await send(ack) }
            }
            guard docs.count >= Self.pageSize, let last = docs.last else { return }
            let next = CommandCursor(createdAt: last.fields["createdAt"]?.int64Value ?? 0, id: last.id)
            guard next != after else { return }
            after = next
        }
    }

    /// The server's time now: its last reading plus the monotonic time since. Nil until a page brought one.
    private func serverNow() -> Date? {
        serverMark.map { $0.time.addingTimeInterval(max(0, uptime() - $0.uptime)) }
    }

    /// Creates the ack and drops it from the queue. A 403 or 409 means it already exists or the command was
    /// deleted: nothing to retry. Any other failure leaves it queued.
    private func send(_ ack: PendingAck) async throws {
        do {
            try await api.commit([FirestoreWrite(path: "devices/\(SyncConfig.deviceID)/acks/\(ack.id)", fields: ["result": .string(ack.result)],
                                                 serverTimeField: "appliedAt", mustNotExist: true)])
        } catch SyncError.http(let status, _) where status == 403 || status == 409 {
            // Already acknowledged, or the command was deleted.
        }
        state.pendingAcks.removeAll { $0.id == ack.id }
    }

    static func isSafeID(_ id: String) -> Bool {
        id.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil
    }
}
