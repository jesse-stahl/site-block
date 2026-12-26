import Foundation
import ServiceManagement
import LocalAuthentication
import UserNotifications
import SiteBlockCore

/// Talks to the privileged helper over XPC to apply/remove the system block. Conforms to
/// `HostsApplying` so `AppModel` is agnostic about how blocking reaches `/etc/hosts`.
final class HelperClient: HostsApplying, AppBlockApplying, BlockStatsProviding, @unchecked Sendable {

    enum HelperClientError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .failed(let message): return message
            }
        }
    }

    private lazy var connection = Self.makeConnection()
    /// Only for `managedHostsDigest`: a helper without that method drops the connection, which
    /// must not take other calls in progress down with it.
    private lazy var digestConnection = Self.makeConnection()

    private static func makeConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: HelperInfo.machServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: HostsControlProtocol.self)
        connection.resume()
        return connection
    }

    /// Register the helper daemon via SMAppService (the one-time admin approval at first launch).
    /// The plist ships in the app bundle at `Contents/Library/LaunchDaemons/`.
    func registerHelperIfNeeded() throws {
        let service = SMAppService.daemon(plistName: "\(HelperInfo.machServiceName).plist")
        if service.status != .enabled {
            try service.register()
        }
    }

    func apply(_ hosts: [String]) async throws {
        try await call { proxy, reply in proxy.apply(hosts: hosts, withReply: reply) }
    }

    func removeBlock() async throws {
        try await call { proxy, reply in proxy.removeBlock(withReply: reply) }
    }

    /// Read the hosts currently in the live managed region (via the helper) so `AppModel` can
    /// verify an apply actually landed. Surfaces connection failures as thrown errors.
    func currentManagedHosts() async throws -> [String] {
        try await request { proxy, reply in proxy.currentManagedHosts(withReply: reply) }
    }

    /// Digest of the live managed region, so the periodic check stays cheap with a large list.
    /// After an app update the previous helper keeps running until a restart and doesn't have this
    /// method, so a failed call falls back to reading the hosts.
    func managedHostsDigest() async throws -> String {
        let digest: String?
        do {
            digest = try await request(on: digestConnection) { proxy, reply in proxy.managedHostsDigest(withReply: reply) }
        } catch {
            return HostsFile.digest(of: try await currentManagedHosts())
        }
        guard let digest else { throw HelperClientError.failed("Couldn't read the hosts file") }
        return digest
    }

    /// Apply the blocked-app set to the helper, which is the only component that can see and
    /// terminate processes owned by other users' sessions.
    func applyBlockedApps(_ bundleIDs: [String]) async throws {
        try await call { proxy, reply in proxy.applyBlockedApps(bundleIDs: bundleIDs, withReply: reply) }
    }

    /// Read the app set the helper is enforcing, so `AppModel` can verify an apply landed.
    func currentBlockedApps() async throws -> [String] {
        try await request { proxy, reply in proxy.currentBlockedApps(withReply: reply) }
    }

    /// Fetch the block-attempt tallies from the helper (JSON blob over XPC).
    func fetchBlockStats() async throws -> BlockStats {
        let data: Data? = try await request { proxy, reply in proxy.blockStats(withReply: reply) }
        guard let data, let stats = try? JSONDecoder().decode(BlockStats.self, from: data) else {
            throw HelperClientError.failed("Stats unavailable")
        }
        return stats
    }

    /// Bridge a helper *query* (single-value completion handler) into async/await, surfacing
    /// connection errors as thrown errors.
    private func request<T>(on requested: NSXPCConnection? = nil,
                            _ body: @escaping (HostsControlProtocol, @escaping (T) -> Void) -> Void) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let resumed = ResumeGuard()
            let proxy = (requested ?? connection).remoteObjectProxyWithErrorHandler { error in
                if resumed.claim() { continuation.resume(throwing: error) }
            }
            guard let control = proxy as? HostsControlProtocol else {
                if resumed.claim() { continuation.resume(throwing: HelperClientError.failed("Helper unavailable")) }
                return
            }
            body(control) { value in
                if resumed.claim() { continuation.resume(returning: value) }
            }
        }
    }

    /// Bridge a helper *mutation* (`(ok, message)` completion handler) into async/await, surfacing
    /// both connection errors and helper-reported failures.
    private func call(_ body: @escaping (HostsControlProtocol, @escaping (Bool, String?) -> Void) -> Void) async throws {
        let (ok, message): (Bool, String?) = try await request { control, reply in
            body(control) { ok, message in reply((ok, message)) }
        }
        if !ok { throw HelperClientError.failed(message ?? "Unknown helper error") }
    }
}

/// Ensures a continuation is resumed exactly once even if both the error handler and the reply
/// fire (which XPC can do on a broken connection).
private final class ResumeGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// Downloads the adult-sites list, giving up as soon as it exceeds the size limit.
struct AdultListDownloader: AdultListFetching {
    func fetchAdultList() async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 120
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let (bytes, response) = try await session.bytes(from: AdultSites.listURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            if data.count > AdultSites.maxDownloadBytes { throw AdultListRejection.tooLarge }
        }
        return data
    }
}

/// Presents the secure Mac-password prompt via LocalAuthentication.
///
/// Note: `LAPolicy.deviceOwnerAuthentication` is the only policy that includes the device
/// password. On a Touch ID Mac the system prompt may offer Touch ID before falling back to the
/// password; LocalAuthentication does not expose a strict password-only policy. The deliberate
/// authentication gate (the discussion's intent) is preserved either way.
final class PasswordAuth: PasswordAuthenticating {
    func authenticate(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedReason = reason
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            return false
        }
        return await withCheckedContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}

/// Posts a macOS notification banner when a blocked site is hit — the "popup from the menu bar"
/// feedback that blocking is doing its job.
final class BlockNotificationBanner: BlockNotifying, @unchecked Sendable {

    private var authorizationRequested = false

    func notifyBlocked(domain: String, count: Int) async {
        // UNUserNotificationCenter traps when there's no app bundle (e.g. running the bare SPM
        // executable); notifications are a nicety, never worth crashing over.
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()

        if !authorizationRequested {
            authorizationRequested = true
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }

        let content = UNMutableNotificationContent()
        content.title = "SiteBlock kept you focused"
        content.body = count == 1
            ? "Blocked \(domain) for the first time."
            : "Blocked \(domain) — \(count) times so far."
        content.sound = nil // visible but not noisy
        let request = UNNotificationRequest(identifier: "siteblock.hit.\(domain)",
                                            content: content, trigger: nil)
        try? await center.add(request)
    }
}

/// Manages launch-at-login for the app itself via SMAppService.
enum LaunchAtLogin {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            // Non-fatal: launch-at-login is a convenience, not required for blocking to work.
            NSLog("SiteBlock: launch-at-login toggle failed: \(error.localizedDescription)")
        }
    }
}
