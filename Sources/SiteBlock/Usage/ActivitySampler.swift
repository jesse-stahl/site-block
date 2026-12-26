import AppKit
import CoreGraphics
import SiteBlockCore

/// Every 5 seconds, while signed in to nell sync: if the user is active and the screen is unlocked, add the time to
/// the front app and, for a browser, to the front tab's host. Only bundle ids and hosts reach `UsageMeter`; the
/// address is dropped at once.
///
/// The browser is asked off the main actor with a 2-second limit, so a hung browser never freezes the menu bar
/// or the enforcement loop. While one ask is still running, samples are skipped.
@MainActor
final class ActivitySampler {

    /// No input for this long counts as away.
    static let idleLimit: TimeInterval = 120

    private let meter: UsageMeter
    private let trackSites: () -> Bool
    private let probe = BrowserDomainProbe()
    private var probing = false

    init(meter: UsageMeter, trackSites: @escaping () -> Bool) {
        self.meter = meter
        self.trackSites = trackSites
    }

    func sample(seconds: Int) {
        // Signed out: nothing is recorded, and no browser is asked.
        guard meter.isRecording, !probing, !probe.isBusy else { return }
        guard SystemActivity.idleSeconds() < Self.idleLimit, !SystemActivity.screenLocked() else { return }
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return }
        let at = Date()
        guard trackSites(), BrowserDomainProbe.handles(id) else {
            meter.record(app: id, host: nil, seconds: seconds, at: at)
            return
        }
        probing = true
        Task { [weak self, probe] in
            let host = await probe.host(forBundleID: id)
            guard let self else { return }
            self.probing = false
            self.meter.record(app: id, host: host, seconds: seconds, at: at)
        }
    }
}

enum SystemActivity {
    /// Seconds since the last keyboard, mouse or trackpad event in this login session.
    static func idleSeconds() -> TimeInterval {
        // `kCGAnyInputEventType` (~0) isn't imported into Swift as a case; build it from its raw value.
        guard let anyInput = CGEventType(rawValue: UInt32.max) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    static func screenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}

/// Reads the front tab's address from Safari and Chromium browsers through AppleScript and returns only its host.
/// Firefox isn't scriptable, so it counts as app time only. macOS asks once per browser (Automation permission);
/// a refusal is remembered so it isn't retried every 5 seconds.
///
/// Scripts run one at a time on a private queue, never on the main thread. Each Apple event waits at most
/// `timeout` (AppleScript's `with timeout`), and `host(forBundleID:)` returns nil if no answer came a moment later.
final class BrowserDomainProbe: @unchecked Sendable {

    static let timeout = 2

    static let scripts: [String: String] = [
        "com.apple.Safari": limited("tell application id \"com.apple.Safari\" to return URL of front document"),
        "com.google.Chrome": chromium("com.google.Chrome"),
        "com.brave.Browser": chromium("com.brave.Browser"),
        "com.microsoft.edgemac": chromium("com.microsoft.edgemac"),
        "com.vivaldi.Vivaldi": chromium("com.vivaldi.Vivaldi"),
        "company.thebrowser.Browser": chromium("company.thebrowser.Browser"),
    ]

    static func handles(_ id: String) -> Bool { scripts[id] != nil }

    private static func chromium(_ id: String) -> String {
        limited("tell application id \"\(id)\" to return URL of active tab of front window")
    }

    private static func limited(_ body: String) -> String {
        "with timeout of \(timeout) seconds\n\(body)\nend timeout"
    }

    private let queue = DispatchQueue(label: "today.siteblock.browser-probe", qos: .utility)
    private let lock = NSLock()
    private var running = false
    // Touched only on `queue`.
    private var compiled: [String: NSAppleScript] = [:]
    private var denied: Set<String> = []

    /// True while a script is still running (even past the time limit).
    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func host(forBundleID id: String) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            let answer = Answer(continuation)
            lock.lock()
            running = true
            lock.unlock()
            queue.async { [self] in
                let host = run(id)
                lock.lock()
                running = false
                lock.unlock()
                answer.give(host)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(Self.timeout + 1)) { answer.give(nil) }
        }
    }

    /// On `queue` only.
    private func run(_ id: String) -> String? {
        guard let source = Self.scripts[id], !denied.contains(id) else { return nil }
        guard let script = compiled[id] ?? NSAppleScript(source: source) else { return nil }
        compiled[id] = script
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let code = error?[NSAppleScript.errorNumber] as? Int {
            if code == -1743 { denied.insert(id) } // Automation permission refused
            return nil // -1712: the browser didn't answer in time
        }
        // Only the host leaves this function; the full address is dropped here.
        guard let address = result.stringValue else { return nil }
        return URL(string: address)?.host
    }
}

/// Resumes a continuation once: with the script's answer, or with nil when the time limit passes first.
private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?

    init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }

    func give(_ host: String?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: host)
    }
}

/// This boot's id, so a focus window's monotonic mark is only trusted within the boot that set it.
enum BootSession {
    static func id() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer)
    }
}
