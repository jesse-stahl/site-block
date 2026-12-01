import Foundation

/// Everything a synced command may do to this Mac. There is no remove, pause, turn-off or end-early method on
/// purpose: weakening stays behind the on-device wait, confirm window and password (`AppModel`'s friction gate).
@MainActor
public protocol StrengthenOnlyTarget: AnyObject {
    /// Add (or resume, if paused) a canonical domain. True if it is on the list afterwards.
    func remoteAddDomain(_ domain: String) async -> Bool
    /// Add (or resume, if paused) an app by bundle id. True if it is on the list afterwards.
    func remoteAddApp(_ bundleID: String) async -> Bool
    /// Turn blocking on. True if blocking is on afterwards.
    func remoteTurnBlockingOn() async -> Bool
    /// Accept a focus window that ends by itself. True if it is scheduled afterwards. `serverNow` is the server's
    /// time (nil if unknown): acceptance is measured from it, not from the Mac's clock.
    func remoteAddFocusWindow(_ spec: FocusWindowSpec, serverNow: Date?) async -> Bool
}

@MainActor
public enum RemoteApplier {
    /// Applies one parsed command through the strengthen-only target. Returns whether it is now in force.
    public static func apply(_ command: RemoteCommand, to target: StrengthenOnlyTarget, serverNow: Date? = nil) async -> Bool {
        switch command {
        case .addBlock(let blockTarget):
            if blockTarget.kind == .domain { return await target.remoteAddDomain(blockTarget.value) }
            return await target.remoteAddApp(blockTarget.value)
        case .blockingOn:
            return await target.remoteTurnBlockingOn()
        case .focusWindow(let spec):
            return await target.remoteAddFocusWindow(spec, serverNow: serverNow)
        }
    }
}
