import Foundation

/// The only door synced commands have into the model: add, resume, turn on, schedule a focus window.
/// Removing, pausing, turning off and ending early are not here; they stay behind the friction gate.
extension AppModel: StrengthenOnlyTarget {

    public func remoteAddDomain(_ domain: String) async -> Bool {
        guard let host = Domain.normalize(domain), host == domain, RemoteDomainPolicy.isRemoteBlockable(host) else { return false }
        if blockList.domains.contains(host) {
            if blockList.isDomainPaused(host) { await resumeDomain(host) }
            return true
        }
        await addDomain(host)
        return blockList.domains.contains(host)
    }

    public func remoteAddApp(_ bundleID: String) async -> Bool {
        guard AppIdentifier.isValid(bundleID), isRemoteBlockable(bundleID) else { return false }
        if let app = blockList.app(for: bundleID) {
            if blockList.isAppPaused(app.bundleID) { await resumeApp(app.bundleID) }
            return true
        }
        // The display name is the id: a remote add may name an app that isn't installed yet.
        await addApp(bundleID: bundleID, name: bundleID)
        return blockList.app(for: bundleID) != nil
    }

    public func remoteTurnBlockingOn() async -> Bool {
        await turnBlockingOn()
        return blockList.isBlocking
    }

    public func remoteAddFocusWindow(_ spec: FocusWindowSpec, serverNow: Date? = nil) async -> Bool {
        // A window naming a system app or a sync host is refused whole, so nell sees it acknowledged as ignored.
        guard spec.targets.allSatisfy({ $0.kind == .app ? isRemoteBlockable($0.value) : RemoteDomainPolicy.isRemoteBlockable($0.value) })
        else { return false }
        return await addFocusWindow(spec, serverNow: serverNow)
    }

    /// Never a system app: no `com.apple.*` id, nothing installed under `/System`.
    func isRemoteBlockable(_ bundleID: String) -> Bool {
        AppBlockPolicy.isRemoteBlockable(bundleID, locations: locateApp(bundleID))
    }
}
