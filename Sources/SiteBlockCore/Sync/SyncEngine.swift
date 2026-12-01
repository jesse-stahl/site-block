import Foundation

/// What the engine remembers between runs (`sync-state.json`). Losing it is harmless: commands re-apply
/// idempotently and acks that already exist are skipped.
public struct SyncState: Codable, Equatable, Sendable {
    /// Highest `createdAt` handled; the next query starts an hour before it.
    public var cursor: Int64 = 0
    /// Ids already handled (the last 1000).
    public var seen: [String] = []
    public var lastSyncAt: Date?
    public var lastUsageUploadAt: Date?
    public var lastError: String?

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

    public private(set) var state: SyncState

    private let api: FirestoreAPI
    private let target: StrengthenOnlyTarget
    private let meter: UsageMeter
    private let store: JSONFileStore<SyncState>?
    private let appVersion: String
    private let clock: () -> Date

    public init(api: FirestoreAPI, target: StrengthenOnlyTarget, meter: UsageMeter, store: JSONFileStore<SyncState>?,
                appVersion: String, clock: @escaping () -> Date = { Date() }) {
        self.api = api
        self.target = target
        self.meter = meter
        self.store = store
        self.appVersion = appVersion
        self.clock = clock
        state = (try? store?.load()) ?? SyncState()
    }

    /// `~/Library/Application Support/SiteBlock/sync-state.json`.
    public static func defaultStateURL() -> URL {
        BlockListStore.defaultURL().deletingLastPathComponent().appendingPathComponent("sync-state.json")
    }

    @discardableResult
    public func syncOnce(forceUsage: Bool = false) async -> SyncReport {
        var report = SyncReport()
        let now = clock()
        do {
            let due = forceUsage || state.lastUsageUploadAt.map { now.timeIntervalSince($0) >= Self.usageInterval } ?? true
            if due {
                try await api.commit([heartbeat()])
                report.uploadedHours = try await uploadUsage(now: now)
                state.lastUsageUploadAt = now
            }
            try await pullCommands(into: &report)
            state.lastSyncAt = now
            state.lastError = nil
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            state.lastError = message
            report.error = message
        }
        try? store?.save(state)
        return report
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

    private func pullCommands(into report: inout SyncReport) async throws {
        let docs = try await api.commands(since: max(0, state.cursor - Self.overlapMillis), limit: Self.pageSize)
        var seen = Set(state.seen)
        for doc in docs where !seen.contains(doc.id) && Self.isSafeID(doc.id) {
            let parsed = CommandParser.parse(id: doc.id, fields: doc.fields, now: clock())
            switch parsed.decision {
            case .notForThisDevice:
                break
            case .ignore:
                try await ack(doc.id, "ignored")
                report.ignored.append(doc.id)
            case .apply(let command):
                let ok = await RemoteApplier.apply(command, to: target)
                try await ack(doc.id, ok ? "applied" : "ignored")
                if ok { report.applied.append(doc.id) } else { report.ignored.append(doc.id) }
            }
            state.cursor = max(state.cursor, parsed.createdAt)
            seen.insert(doc.id)
            state.seen.append(doc.id)
            if state.seen.count > Self.maxSeen { state.seen.removeFirst(state.seen.count - Self.maxSeen) }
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
