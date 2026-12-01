import Foundation

/// A focus window this Mac accepted from nell. It blocks its targets from `startsAt` until it is over, on top of
/// the block list, and then ends by itself. Ending it early is a weaken action (the gate in `AppModel`).
public struct FocusWindow: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let templateID: String
    public let targets: [BlockTarget]
    public let startsAt: Date
    public let endsAt: Date
    /// System uptime at which the window is over, valid only while `bootSessionID` matches: moving the clock
    /// forward can't end a window early within the same boot.
    public let uptimeDeadline: TimeInterval
    public let bootSessionID: String

    public var domains: [String] { targets.filter { $0.kind == .domain }.map(\.value) }
    public var bundleIDs: [String] { targets.filter { $0.kind == .app }.map(\.value) }
}

/// The persisted list of focus windows. Pure: every time-dependent call takes the wall clock, uptime and boot id.
public struct FocusSchedule: Codable, Equatable, Sendable {

    public static let maxWindows = 50

    public private(set) var windows: [FocusWindow]

    public init(windows: [FocusWindow] = []) {
        self.windows = windows
    }

    /// Over once the wall clock has passed `endsAt` and, within the same known boot, the uptime deadline too.
    public static func isOver(_ window: FocusWindow, now: Date, uptime: TimeInterval, bootSessionID: String) -> Bool {
        guard now >= window.endsAt else { return false }
        if window.bootSessionID.isEmpty || window.bootSessionID != bootSessionID { return true }
        return uptime >= window.uptimeDeadline
    }

    /// Windows blocking right now.
    public func active(now: Date, uptime: TimeInterval, bootSessionID: String) -> [FocusWindow] {
        windows.filter { now >= $0.startsAt && !Self.isOver($0, now: now, uptime: uptime, bootSessionID: bootSessionID) }
    }

    /// Accepts a window nell sent. False for a duplicate id, no targets, a window that isn't 0-12 hours long,
    /// one already over, or a full schedule.
    @discardableResult
    public mutating func add(_ spec: FocusWindowSpec, now: Date, uptime: TimeInterval, bootSessionID: String) -> Bool {
        guard !windows.contains(where: { $0.id == spec.id }), !spec.targets.isEmpty, spec.endsAt > spec.startsAt,
              spec.endsAt.timeIntervalSince(spec.startsAt) <= CommandParser.maxFocusLength, spec.endsAt > now,
              windows.count < Self.maxWindows else { return false }
        windows.append(FocusWindow(
            id: spec.id, templateID: spec.templateID, targets: Array(spec.targets.prefix(CommandParser.maxFocusTargets)),
            startsAt: spec.startsAt, endsAt: spec.endsAt,
            uptimeDeadline: uptime + spec.endsAt.timeIntervalSince(now), bootSessionID: bootSessionID))
        return true
    }

    /// Drops windows that are over. Returns true if any were dropped.
    @discardableResult
    public mutating func pruneOver(now: Date, uptime: TimeInterval, bootSessionID: String) -> Bool {
        let before = windows.count
        windows.removeAll { Self.isOver($0, now: now, uptime: uptime, bootSessionID: bootSessionID) }
        return windows.count != before
    }

    /// Removes a window before its end. Only `AppModel` calls this, after the full weaken gate.
    @discardableResult
    public mutating func endEarly(_ id: String) -> Bool {
        let before = windows.count
        windows.removeAll { $0.id == id }
        return windows.count != before
    }

    public static func domains(in windows: [FocusWindow]) -> [String] { unique(windows.flatMap(\.domains)) }
    public static func bundleIDs(in windows: [FocusWindow]) -> [String] { unique(windows.flatMap(\.bundleIDs)) }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

/// Loads and saves the focus schedule as JSON (`focus.json` next to `blocklist.json`).
public struct FocusScheduleStore {

    private let store: JSONFileStore<FocusSchedule>

    public init(url: URL) {
        store = JSONFileStore(url: url, empty: { FocusSchedule() })
    }

    public static func defaultURL(fileManager: FileManager = .default) -> URL {
        BlockListStore.defaultURL(fileManager: fileManager).deletingLastPathComponent().appendingPathComponent("focus.json")
    }

    public func load() throws -> FocusSchedule { try store.load() }
    public func save(_ schedule: FocusSchedule) throws { try store.save(schedule) }
}
