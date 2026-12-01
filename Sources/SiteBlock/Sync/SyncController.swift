import Foundation
import SiteBlockCore

/// nell sync for the menu bar app: settings, sign-in, and the sync passes the app's loop triggers.
/// Commands reach `AppModel` only through `SyncEngine` and `StrengthenOnlyTarget`, so sync can't weaken blocking.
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
        // A different project needs a fresh sign-in.
        if accountChanged { try? tokens.save(nil) }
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
    }

    /// One pass when signed in. Called every 5 minutes by the app's loop, after sign-in and from "Sync now".
    func syncNow(forceUsage: Bool = false) async {
        guard let engine, let auth, !busy else { return }
        guard auth.isSignedIn else {
            signedIn = false
            return
        }
        busy = true
        let report = await engine.syncOnce(forceUsage: forceUsage)
        busy = false
        lastSync = engine.state.lastSyncAt
        lastError = report.error
        signedIn = auth.isSignedIn
    }

    private func rebuild() {
        guard config.isComplete else {
            auth = nil
            engine = nil
            signedIn = false
            return
        }
        let auth = DeviceAuth(config: config, transport: URLSessionTransport(), tokens: tokens)
        let client = FirestoreClient(projectID: config.projectID, transport: URLSessionTransport(),
                                     token: { try await auth.idToken() }, onUnauthorized: { auth.invalidate() })
        let engine = SyncEngine(api: client, target: model, meter: meter, store: stateStore, appVersion: Self.appVersion)
        self.auth = auth
        self.engine = engine
        signedIn = auth.isSignedIn
        lastSync = engine.state.lastSyncAt
        lastError = engine.state.lastError
    }
}
