import Foundation

/// What the engine remembers between runs (`sync-state.json`). Losing it is harmless: commands re-apply
/// idempotently and acks that already exist are skipped.
public struct SyncState: Codable, Equatable, Sendable {
    /// Highest `createdAt` handled (never later than now plus `maxClockSkewMillis`); the next pass starts an hour
    /// before it and pages forward from there.
    public var cursor: Int64 = 0
    /// Ids already handled (the last 1000).
    public var seen: [String] = []
    public var lastSyncAt: Date?
    public var lastUsageUploadAt: Date?
    public var lastError: String?
    /// The `SyncConfig.accountID` this state was built under. Another account starts over.
    public var account: String?

    public init() {}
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

    /// - Parameter account: the `SyncConfig.accountID`. Saved state from another project or API key is reset
    ///   (cursor and seen ids), since its command ids and times mean nothing in this account.
    public init(api: FirestoreAPI, target: StrengthenOnlyTarget, meter: UsageMeter, store: JSONFileStore<SyncState>?,
                appVersion: String, account: String = "", clock: @escaping () -> Date = { Date() }) {
        self.api = api
        self.target = target
        self.meter = meter
        self.store = store
        self.appVersion = appVersion
        self.clock = clock
        let loaded = (try? store?.load()) ?? SyncState()
        if loaded.account == account {
            state = loaded
        } else {
            state = SyncState()
            state.account = account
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
        let due = forceUsage || state.lastUsageUploadAt.map { now.timeIntervalSince($0) >= Self.usageInterval } ?? true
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

    /// Reads every command from an hour before the cursor on, a page at a time with a stable (createdAt, id)
    /// cursor, until a page comes back short.
    private func pullCommands(into report: inout SyncReport, isCurrent: () -> Bool) async throws {
        let ceiling = Int64(clock().timeIntervalSince1970 * 1000) + Self.maxClockSkewMillis
        state.cursor = min(state.cursor, ceiling)
        let since = max(0, state.cursor - Self.overlapMillis)
        var after: CommandCursor?
        var seen = Set(state.seen)
        for _ in 0..<Self.maxPages {
            let docs = try await api.commands(since: since, after: after, limit: Self.pageSize)
            for doc in docs where !seen.contains(doc.id) && Self.isSafeID(doc.id) {
                guard isCurrent() else { throw SyncError.notSignedIn }
                let parsed = CommandParser.parse(id: doc.id, fields: doc.fields, now: clock())
                switch parsed.decision {
                case .notForThisDevice:
                    break
                case .ignore:
                    try await ack(doc.id, "ignored")
                    report.ignored.append(doc.id)
                case .apply(let command):
                    let ok = await RemoteApplier.apply(command, to: target)
                    guard isCurrent() else { throw SyncError.notSignedIn }
                    try await ack(doc.id, ok ? "applied" : "ignored")
                    if ok { report.applied.append(doc.id) } else { report.ignored.append(doc.id) }
                }
                state.cursor = max(state.cursor, min(parsed.createdAt, ceiling))
                seen.insert(doc.id)
                state.seen.append(doc.id)
                if state.seen.count > Self.maxSeen { state.seen.removeFirst(state.seen.count - Self.maxSeen) }
            }
            guard docs.count >= Self.pageSize, let last = docs.last else { return }
            let next = CommandCursor(createdAt: last.fields["createdAt"]?.int64Value ?? 0, id: last.id)
            guard next != after else { return }
            after = next
        }
    }

    private func ack(_ id: String, _ result: String) async throws {
        do {
            try await api.commit([FirestoreWrite(path: "devices/\(SyncConfig.deviceID)/acks/\(id)", fields: ["result": .string(result)],
                                                 serverTimeField: "appliedAt", mustNotExist: true)])
        } catch SyncError.http(let status, _) where status == 403 || status == 409 {
            // Already acknowledged, or the command was deleted: nothing to retry.
        }
    }

    static func isSafeID(_ id: String) -> Bool {
        id.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil
    }
}
