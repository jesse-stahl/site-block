import Foundation

/// Shared identifiers and the XPC contract between the SiteBlock app and its privileged helper.
///
/// The helper is a `launchd` daemon registered once via `SMAppService`. Because it already runs
/// with privilege, the app can ask it to edit `/etc/hosts` without a per-action password — which
/// is what makes turning blocking ON and adding a domain instant. The friction on weaken actions
/// is enforced in the app (see `FrictionMachine`), not by the OS file permission prompt.
public enum HelperInfo {
    /// The Mach service name the helper registers and the app connects to. Must match the
    /// helper's launchd plist `MachServices` key.
    public static let machServiceName = "today.siteblock.helper"

    /// The menu bar app's bundle identifier — the only client the helper accepts.
    public static let appBundleIdentifier = "today.siteblock.SiteBlock"

    /// The code-signing requirement an XPC client must satisfy: the SiteBlock app, signed by the
    /// same team as the helper. Without it any local process could drive a root daemon that
    /// rewrites `/etc/hosts` and kills apps — or clear the block with no cooldown or password.
    /// (`SMAuthorizedClients` in the launchd plist is an SMJobBless-era key that `SMAppService`
    /// does not enforce, so the listener must check.) Nil for a malformed team id: fail closed.
    public static func clientRequirement(teamID: String) -> String? {
        guard teamID.count == 10,
              teamID.allSatisfy({ ("A"..."Z").contains($0) || ("0"..."9").contains($0) }) else { return nil }
        return "anchor apple generic and identifier \"\(appBundleIdentifier)\" "
            + "and certificate leaf[subject.OU] = \"\(teamID)\""
    }
}

/// The privileged operations the helper exposes over XPC. Kept intentionally tiny: all real
/// logic lives in `SiteBlockCore` (`HostsFile`), so the privileged surface is minimal.
@objc public protocol HostsControlProtocol {
    /// Apply the managed hosts region so exactly `hosts` are blocked. An empty array clears it.
    func apply(hosts: [String], withReply reply: @escaping (_ ok: Bool, _ error: String?) -> Void)

    /// Remove the managed hosts region entirely (used when blocking is turned off).
    func removeBlock(withReply reply: @escaping (_ ok: Bool, _ error: String?) -> Void)

    /// The hosts currently present in the managed region (for reconciliation on launch).
    func currentManagedHosts(withReply reply: @escaping (_ hosts: [String]) -> Void)

    /// `HostsFile.digest(of:)` of the managed region, for the periodic check — the full list can
    /// be tens of thousands of hosts. Nil if the file can't be read.
    func managedHostsDigest(withReply reply: @escaping (_ digest: String?) -> Void)

    /// The running block-attempt tallies as JSON-encoded `BlockStats` (a Data blob keeps the XPC
    /// surface to plist-safe types). Nil if encoding fails.
    func blockStats(withReply reply: @escaping (_ statsJSON: Data?) -> Void)

    /// Set the apps (bundle identifiers) the helper must keep from running while blocking is on.
    /// An empty array clears app blocking. Already-running matches are quit immediately.
    func applyBlockedApps(bundleIDs: [String], withReply reply: @escaping (_ ok: Bool, _ error: String?) -> Void)

    /// The bundle identifiers currently being enforced (for verification/reconciliation).
    func currentBlockedApps(withReply reply: @escaping (_ bundleIDs: [String]) -> Void)
}
