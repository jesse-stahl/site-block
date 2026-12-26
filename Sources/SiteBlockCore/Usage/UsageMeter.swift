import Foundation

/// One UTC hour of use: seconds per app (bundle id) and per website (bare host). Never URLs, titles or content.
public struct UsageBucket: Codable, Equatable, Sendable {
    public var apps: [String: Int] = [:]
    public var domains: [String: Int] = [:]
    /// Bumped on every change, so the uploader knows which hours changed since they were last sent.
    public var revision: Int = 0

    public init(apps: [String: Int] = [:], domains: [String: Int] = [:], revision: Int = 0) {
        self.apps = apps
        self.domains = domains
        self.revision = revision
    }
}

public struct UsageLedger: Codable, Equatable, Sendable {
    public var hours: [String: UsageBucket]
    /// Hour key → the revision last uploaded.
    public var uploadedRevision: [String: Int]
    /// When the current nell sync sign-in started; nil while signed out. Nothing is recorded or uploaded without it.
    public var sessionStart: Date?

    public init(hours: [String: UsageBucket] = [:], uploadedRevision: [String: Int] = [:], sessionStart: Date? = nil) {
        self.hours = hours
        self.uploadedRevision = uploadedRevision
        self.sessionStart = sessionStart
    }
}

public struct UsageUpload: Equatable, Sendable {
    public let hour: String
    public let apps: [String: Int]
    public let domains: [String: Int]
    public let revision: Int
}

/// UTC hour keys like `2026-12-01T13`, the id of a `devices/mac/usage` document.
public enum UsageHourKey {
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH"
        return f
    }()

    public static func key(for date: Date) -> String { formatter.string(from: date) }
}

/// Totals foreground time per hour. Only valid bundle ids and normalized domains are ever stored, so nothing
/// else can be uploaded. It records only during a nell sync session (`startSession` at sign-in, `endSession` at
/// sign-out), so nothing from before the current sign-in is ever uploaded. Not thread-safe: the app uses it on
/// the main actor.
public final class UsageMeter {

    public static let maxApps = 100
    public static let maxDomains = 200
    public static let maxSeconds = 3600
    public static let retention: TimeInterval = 7 * 86_400

    public private(set) var ledger: UsageLedger
    private let store: JSONFileStore<UsageLedger>?

    public init(store: JSONFileStore<UsageLedger>?) {
        self.store = store
        ledger = (try? store?.load()) ?? UsageLedger()
    }

    /// True while signed in to nell sync.
    public var isRecording: Bool { ledger.sessionStart != nil }

    /// Starts a sign-in session at `date`: anything stored before it is dropped, and only time from `date` on counts.
    public func startSession(at date: Date) {
        ledger = UsageLedger(sessionStart: date)
        try? save()
    }

    /// Ends the session (sign-out): deletes all stored usage, sent or not, and records nothing until the next one.
    public func endSession() {
        ledger = UsageLedger()
        try? save()
    }

    /// `~/Library/Application Support/SiteBlock/usage.json`.
    public static func defaultURL() -> URL {
        BlockListStore.defaultURL().deletingLastPathComponent().appendingPathComponent("usage.json")
    }

    /// Adds `seconds` of foreground time to `app` and, when a browser showed a site, to its host. The host
    /// (even a full URL) is reduced with `Domain.normalize`; anything that isn't a valid id or domain is dropped.
    public func record(app: String?, host: String?, seconds: Int, at date: Date) {
        guard seconds > 0, let start = ledger.sessionStart, date >= start else { return }
        let key = UsageHourKey.key(for: date)
        var bucket = ledger.hours[key] ?? UsageBucket()
        var changed = false
        if let app, AppIdentifier.isValid(app) {
            bucket.apps[app] = min(Self.maxSeconds, (bucket.apps[app] ?? 0) + seconds)
            changed = true
        }
        if let host, let domain = Domain.normalize(host) {
            bucket.domains[domain] = min(Self.maxSeconds, (bucket.domains[domain] ?? 0) + seconds)
            changed = true
        }
        guard changed else { return }
        bucket.revision += 1
        ledger.hours[key] = bucket
    }

    /// Hours within the last week that changed since their last upload, oldest first, capped to the top entries.
    public func pendingUploads(now: Date) -> [UsageUpload] {
        guard let start = ledger.sessionStart else { return [] }
        let cutoff = max(UsageHourKey.key(for: now.addingTimeInterval(-Self.retention)), UsageHourKey.key(for: start))
        return ledger.hours.keys.sorted().compactMap { key in
            guard key >= cutoff, let bucket = ledger.hours[key], bucket.revision > (ledger.uploadedRevision[key] ?? 0) else { return nil }
            return UsageUpload(hour: key, apps: Self.top(bucket.apps, Self.maxApps), domains: Self.top(bucket.domains, Self.maxDomains),
                               revision: bucket.revision)
        }
    }

    public func markUploaded(_ upload: UsageUpload) {
        ledger.uploadedRevision[upload.hour] = max(ledger.uploadedRevision[upload.hour] ?? 0, upload.revision)
    }

    /// Forgets hours older than a week.
    public func prune(now: Date) {
        let cutoff = UsageHourKey.key(for: now.addingTimeInterval(-Self.retention))
        ledger.hours = ledger.hours.filter { $0.key >= cutoff }
        ledger.uploadedRevision = ledger.uploadedRevision.filter { $0.key >= cutoff }
    }

    public func save() throws { try store?.save(ledger) }

    static func top(_ totals: [String: Int], _ n: Int) -> [String: Int] {
        let ranked = totals.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(n)
        return Dictionary(uniqueKeysWithValues: ranked.map { ($0.key, $0.value) })
    }
}
