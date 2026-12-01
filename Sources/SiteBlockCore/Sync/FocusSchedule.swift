import Foundation

/// A focus window this Mac accepted from nell. It blocks its targets from `startsAt` for `length` seconds of
/// protected time, on top of the block list, and then ends by itself. Ending it early is a weaken action (the gate
/// in `AppModel`).
///
/// Once a window has started, the wall clock no longer matters: it stays on until its protected elapsed time,
/// measured with the sleep-inclusive monotonic clock (`MonotonicClock`) and checkpointed to disk, reaches
/// `length`. Setting the clock back or forward, sleeping, or rebooting can't end or pause it early. Time the Mac
/// is off isn't counted, so a reboot can make a window end a little later than planned.
public struct FocusWindow: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let templateID: String
    public let targets: [BlockTarget]
    public let startsAt: Date
    /// The planned end, for display. Not used to end the window once it has started.
    public let endsAt: Date
    /// Protected seconds the window blocks for once started: `endsAt` minus the later of `startsAt` and acceptance.
    public let length: TimeInterval
    /// Wall clock, boot and monotonic reading when this Mac accepted it. Within that boot it starts on the
    /// monotonic clock only, so setting the clock back can't hold off its start and setting it forward can't
    /// bring it on early.
    public let acceptedAt: Date
    public let acceptedBoot: String
    public let acceptedMark: TimeInterval
    /// Set when the window starts; persisted, so it is never re-checked against `startsAt`.
    public internal(set) var progress: FocusProgress?

    public var domains: [String] { targets.filter { $0.kind == .domain }.map(\.value) }
    public var bundleIDs: [String] { targets.filter { $0.kind == .app }.map(\.value) }

    init(spec: FocusWindowSpec, targets: [BlockTarget], now: Date, uptime: TimeInterval, bootSessionID: String) {
        id = spec.id
        templateID = spec.templateID
        self.targets = targets
        startsAt = spec.startsAt
        endsAt = spec.endsAt
        length = spec.endsAt.timeIntervalSince(max(spec.startsAt, now))
        acceptedAt = now
        acceptedBoot = bootSessionID
        acceptedMark = uptime
    }

    private enum CodingKeys: String, CodingKey {
        case id, templateID, targets, startsAt, endsAt, length, acceptedAt, acceptedBoot, acceptedMark, progress
    }

    /// Missing fields (an older `focus.json`) fall back to the planned times and an unknown boot, so the window
    /// is then started or dropped by the wall clock once, like after a reboot.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        templateID = try c.decode(String.self, forKey: .templateID)
        targets = try c.decode([BlockTarget].self, forKey: .targets)
        startsAt = try c.decode(Date.self, forKey: .startsAt)
        endsAt = try c.decode(Date.self, forKey: .endsAt)
        length = try c.decodeIfPresent(TimeInterval.self, forKey: .length) ?? endsAt.timeIntervalSince(startsAt)
        acceptedAt = try c.decodeIfPresent(Date.self, forKey: .acceptedAt) ?? startsAt
        acceptedBoot = try c.decodeIfPresent(String.self, forKey: .acceptedBoot) ?? ""
        acceptedMark = try c.decodeIfPresent(TimeInterval.self, forKey: .acceptedMark) ?? 0
        progress = try c.decodeIfPresent(FocusProgress.self, forKey: .progress)
    }
}

/// How far a started window has run, in protected seconds.
public struct FocusProgress: Codable, Equatable, Sendable {
    /// Wall clock when it started (display only).
    public let activatedAt: Date
    /// Protected seconds it must run for (its `length`, or less if it started late after a reboot).
    public let duration: TimeInterval
    /// The boot `mark` belongs to.
    public var bootSessionID: String
    /// Monotonic reading at which `carried` seconds had elapsed, in that boot.
    public var mark: TimeInterval
    /// Protected seconds from earlier boots.
    public var carried: TimeInterval
    /// Protected seconds as last saved. After a reboot the window resumes from here.
    public var checkpoint: TimeInterval
}

/// The persisted list of focus windows. Pure: every time-dependent call takes the wall clock, the sleep-inclusive
/// monotonic clock (`uptime`, seconds since boot) and the boot id.
public struct FocusSchedule: Codable, Equatable, Sendable {

    public static let maxWindows = 50
    /// How many ended-early ids are remembered (the newest).
    public static let maxEndedEarly = 500

    public private(set) var windows: [FocusWindow]
    /// Ids of windows Jesse ended early through the gate. nell may send a window again (an ack that failed, lost
    /// sync state), so these are never accepted again.
    public private(set) var endedEarly: [String]

    public init(windows: [FocusWindow] = [], endedEarly: [String] = []) {
        self.windows = windows
        self.endedEarly = endedEarly
    }

    private enum CodingKeys: String, CodingKey { case windows, endedEarly }

    /// An older `focus.json` has no `endedEarly`.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        windows = try c.decodeIfPresent([FocusWindow].self, forKey: .windows) ?? []
        endedEarly = try c.decodeIfPresent([String].self, forKey: .endedEarly) ?? []
    }

    /// Protected seconds a started window has run: the checkpoint plus monotonic time since the mark, within the
    /// mark's boot. In another boot, or if the monotonic clock went backwards (a reboot), only the checkpoint counts.
    public static func elapsed(_ progress: FocusProgress, uptime: TimeInterval, bootSessionID: String) -> TimeInterval {
        guard progress.bootSessionID == bootSessionID, uptime >= progress.mark else { return progress.checkpoint }
        return max(progress.checkpoint, progress.carried + (uptime - progress.mark))
    }

    /// Protected seconds left for a started window, or nil if it hasn't started.
    public static func remaining(_ window: FocusWindow, uptime: TimeInterval, bootSessionID: String) -> TimeInterval? {
        guard let progress = window.progress else { return nil }
        return max(0, progress.duration - elapsed(progress, uptime: uptime, bootSessionID: bootSessionID))
    }

    /// Windows blocking right now: started and not yet over. The wall clock plays no part.
    public func active(uptime: TimeInterval, bootSessionID: String) -> [FocusWindow] {
        windows.filter { (Self.remaining($0, uptime: uptime, bootSessionID: bootSessionID) ?? 0) > 0 }
    }

    /// Accepts a window nell sent. False for a duplicate id, a window ended early, no targets, a window that isn't
    /// 0-12 hours long, one already over, or a full schedule.
    @discardableResult
    public mutating func add(_ spec: FocusWindowSpec, now: Date, uptime: TimeInterval, bootSessionID: String) -> Bool {
        guard !windows.contains(where: { $0.id == spec.id }), !endedEarly.contains(spec.id), !spec.targets.isEmpty, spec.endsAt > spec.startsAt,
              spec.endsAt.timeIntervalSince(spec.startsAt) <= CommandParser.maxFocusLength, spec.endsAt > now,
              windows.count < Self.maxWindows else { return false }
        windows.append(FocusWindow(spec: spec, targets: Array(spec.targets.prefix(CommandParser.maxFocusTargets)),
                                   now: now, uptime: uptime, bootSessionID: bootSessionID))
        return true
    }

    /// Starts windows that are due, checkpoints the ones running, and drops the ones that are over. Call it on
    /// every enforcement tick and save the schedule when it returns true.
    ///
    /// A window that hasn't started starts, in the boot that accepted it, when the monotonic clock reaches
    /// `startsAt` (the wall clock is ignored, so setting it forward or back can't move the start). In a later boot
    /// it starts when the wall clock reaches `startsAt`; one whose planned end passed (the Mac was off) is
    /// dropped, and one that is due runs only to its planned end.
    @discardableResult
    public mutating func advance(now: Date, uptime: TimeInterval, bootSessionID: String) -> Bool {
        var changed = false
        var kept: [FocusWindow] = []
        for var window in windows {
            if window.progress == nil {
                let sameBoot = !bootSessionID.isEmpty && window.acceptedBoot == bootSessionID && uptime >= window.acceptedMark
                let duration: TimeInterval
                if sameBoot {
                    // Monotonic only: moving the wall clock forward can't start (and burn) the window early.
                    let due = uptime - window.acceptedMark >= window.startsAt.timeIntervalSince(window.acceptedAt)
                    guard due else { kept.append(window); continue }
                    duration = window.length
                } else {
                    if now >= window.endsAt { changed = true; continue }
                    guard now >= window.startsAt else { kept.append(window); continue }
                    duration = min(window.length, window.endsAt.timeIntervalSince(now))
                }
                window.progress = FocusProgress(activatedAt: now, duration: duration, bootSessionID: bootSessionID,
                                                mark: uptime, carried: 0, checkpoint: 0)
                changed = true
            }
            guard var progress = window.progress else { continue }
            if progress.bootSessionID != bootSessionID || uptime < progress.mark {
                // A reboot: resume from the last checkpoint; the time the Mac was off doesn't count.
                progress.carried = progress.checkpoint
                progress.mark = uptime
                progress.bootSessionID = bootSessionID
            }
            let elapsed = Self.elapsed(progress, uptime: uptime, bootSessionID: bootSessionID)
            if elapsed >= progress.duration { changed = true; continue }
            if progress.checkpoint != elapsed || progress != window.progress {
                progress.checkpoint = elapsed
                window.progress = progress
                changed = true
            }
            kept.append(window)
        }
        windows = kept
        return changed
    }

    /// Removes a window before its end and remembers its id, so it is never accepted again. Only `AppModel` calls
    /// this, after the full weaken gate.
    @discardableResult
    public mutating func endEarly(_ id: String) -> Bool {
        let before = windows.count
        windows.removeAll { $0.id == id }
        guard windows.count != before else { return false }
        if !endedEarly.contains(id) { endedEarly.append(id) }
        if endedEarly.count > Self.maxEndedEarly { endedEarly.removeFirst(endedEarly.count - Self.maxEndedEarly) }
        return true
    }

    public static func domains(in windows: [FocusWindow]) -> [String] { unique(windows.flatMap(\.domains)) }
    public static func bundleIDs(in windows: [FocusWindow]) -> [String] { unique(windows.flatMap(\.bundleIDs)) }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

/// Seconds since boot, including time asleep (`mach_continuous_time`). Unlike `systemUptime` it keeps counting
/// while the Mac sleeps, and unlike the wall clock it can't be set. It restarts at each boot.
public enum MonotonicClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    public static func now() -> TimeInterval {
        let ticks = Double(mach_continuous_time())
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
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
