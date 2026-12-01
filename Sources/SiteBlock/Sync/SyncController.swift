import Foundation
import SiteBlockCore

/// nell sync for the menu bar app: settings, sign-in, and the sync passes the app's loop triggers.
/// Commands reach `AppModel` only through `SyncEngine` and `StrengthenOnlyTarget`, so sync can't weaken blocking.
/// Usage is recorded only while signed in: sign-in starts a fresh `UsageMeter` session and sign-out (or losing the
/// sign-in) deletes whatever wasn't sent.
@MainActor
final class SyncController: ObservableObject {

    @Published private(set) var config: SyncConfig
    @Published private(set) var signedIn = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var lastError: String?
    @Published private(set) var busy = false

    private let model: AppModel
    private let meter: UsageMeter
    private let tokens = KeychainTokenStore()
    private let configStore: JSONFileStore<SyncConfig>
    private let stateStore = JSONFileStore<SyncState>(url: SyncEngine.defaultStateURL(), empty: { SyncState() })
    private var auth: DeviceAuth?
    private var engine: SyncEngine?

    init(model: AppModel, meter: UsageMeter) {
        self.model = model
        self.meter = meter
        let configStore = JSONFileStore<SyncConfig>(url: SyncConfig.defaultURL(), empty: { SyncConfig() })
        self.configStore = configStore
        config = (try? configStore.load()) ?? SyncConfig()
        rebuild()
    }

    /// Whether usage should be sampled right now.
    var isRecordingUsage: Bool { meter.isRecording }

    var trackSites: Bool { config.trackSites }

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    func update(projectID: String, apiKey: String, trackSites: Bool) {
        let next = SyncConfig(projectID: projectID.trimmingCharacters(in: .whitespacesAndNewlines),
                              apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines), trackSites: trackSites)
        guard next != config else { return }
        let accountChanged = next.projectID != config.projectID || next.apiKey != config.apiKey
        config = next
        do {
            try configStore.save(next)
        } catch {
            lastError = "Couldn't save sync settings: \(error.localizedDescription)"
        }
        // A different project or key needs a fresh sign-in. Signing out through the old `DeviceAuth` also drops any
        // refresh still in flight for the old account. The new engine starts from a clean cursor for a new project, and
        // keeps the handled command ids when only the key changed (`account`, `project`).
        if accountChanged {
            try? auth?.signOut()
            try? tokens.save(nil)
        }
        rebuild()
    }

    /// The password is only passed through to Firebase Auth; only the refresh token it returns is kept.
    func signIn(password: String) async {
        guard let auth else {
            lastError = SyncError.notConfigured.errorDescription
            return
        }
        busy = true
        do {
            try await auth.signIn(password: password)
            signedIn = true
            lastError = nil
            busy = false
            // Usage counts from this sign-in on; nothing recorded before it is ever sent.
            meter.startSession(at: Date())
        } catch {
            busy = false
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return
        }
        await syncNow(forceUsage: true)
    }

    func signOut() {
        try? auth?.signOut()
        signedIn = false
        lastError = nil
        matchUsageToSignIn()
    }

    /// One pass when signed in. Called every 5 minutes by the app's loop, after sign-in and from "Sync now".
    func syncNow(forceUsage: Bool = false) async {
        guard let engine, let auth, !busy else { return }
        guard auth.isSignedIn else {
            signedIn = false
            matchUsageToSignIn()
            return
        }
        busy = true
        // A sign-out while this pass runs bumps the session and stops the pass.
        let session = auth.session
        let report = await engine.syncOnce(forceUsage: forceUsage, isCurrent: { auth.session == session })
        busy = false
        lastSync = engine.state.lastSyncAt
        signedIn = auth.isSignedIn && auth.session == session
        lastError = signedIn ? report.error : nil
        matchUsageToSignIn()
    }

    /// Records usage only while signed in: starts a session if one is missing, and deletes stored usage when
    /// signed out (including a sign-in Firebase revoked).
    private func matchUsageToSignIn() {
        if signedIn {
            if !meter.isRecording { meter.startSession(at: Date()) }
        } else if meter.isRecording || !meter.ledger.hours.isEmpty {
            meter.endSession()
        }
    }

    private func rebuild() {
        guard config.isComplete else {
            auth = nil
            engine = nil
            signedIn = false
            matchUsageToSignIn()
            return
        }
        let auth = DeviceAuth(config: config, transport: URLSessionTransport(), tokens: tokens)
        let client = FirestoreClient(projectID: config.projectID, transport: URLSessionTransport(),
                                     token: { try await auth.idToken() }, onUnauthorized: { auth.invalidate() })
        let engine = SyncEngine(api: client, target: model, meter: meter, store: stateStore, appVersion: Self.appVersion,
                                account: config.accountID, project: config.projectID)
        self.auth = auth
        self.engine = engine
        signedIn = auth.isSignedIn
        lastSync = engine.state.lastSyncAt
        lastError = engine.state.lastError
        matchUsageToSignIn()
    }
}
