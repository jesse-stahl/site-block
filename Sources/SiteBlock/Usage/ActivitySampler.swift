import AppKit
import CoreGraphics
import SiteBlockCore

/// Every 5 seconds: if the user is active and the screen is unlocked, add the time to the front app and, for a
/// browser, to the front tab's host. Only bundle ids and hosts reach `UsageMeter`; the address is dropped at once.
@MainActor
final class ActivitySampler {

    /// No input for this long counts as away.
    static let idleLimit: TimeInterval = 120

    private let meter: UsageMeter
    private let trackSites: () -> Bool
    private let probe = BrowserDomainProbe()

    init(meter: UsageMeter, trackSites: @escaping () -> Bool) {
        self.meter = meter
        self.trackSites = trackSites
    }

    func sample(seconds: Int) {
        guard SystemActivity.idleSeconds() < Self.idleLimit, !SystemActivity.screenLocked() else { return }
        guard let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier else { return }
        let host = trackSites() ? probe.host(forBundleID: id) : nil
        meter.record(app: id, host: host, seconds: seconds, at: Date())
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
@MainActor
final class BrowserDomainProbe {

    static let scripts: [String: String] = [
        "com.apple.Safari": "tell application id \"com.apple.Safari\" to return URL of front document",
        "com.google.Chrome": chromium("com.google.Chrome"),
        "com.brave.Browser": chromium("com.brave.Browser"),
        "com.microsoft.edgemac": chromium("com.microsoft.edgemac"),
        "com.vivaldi.Vivaldi": chromium("com.vivaldi.Vivaldi"),
        "company.thebrowser.Browser": chromium("company.thebrowser.Browser"),
    ]

    private static func chromium(_ id: String) -> String {
        "tell application id \"\(id)\" to return URL of active tab of front window"
    }

    private var compiled: [String: NSAppleScript] = [:]
    private var denied: Set<String> = []

    func host(forBundleID id: String) -> String? {
        guard let source = Self.scripts[id], !denied.contains(id) else { return nil }
        guard let script = compiled[id] ?? NSAppleScript(source: source) else { return nil }
        compiled[id] = script
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        if let code = error?[NSAppleScript.errorNumber] as? Int {
            if code == -1743 { denied.insert(id) } // Automation permission refused
            return nil
        }
        // Only the host leaves this function; the full address is dropped here.
        guard let address = result.stringValue else { return nil }
        return URL(string: address)?.host
    }
}

/// This boot's id, so a focus window's uptime deadline is only trusted within the same boot.
enum BootSession {
    static func id() -> String {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return "" }
        return String(cString: buffer)
    }
}
