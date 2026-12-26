import SwiftUI
import SiteBlockCore

/// "nell sync": project, Web API key, the device password (typed once, never stored), and status.
struct SyncSettingsView: View {

    @ObservedObject var sync: SyncController
    @State private var projectID = ""
    @State private var apiKey = ""
    @State private var password = ""
    @State private var trackSites = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            TextField("Firebase project id", text: $projectID).textFieldStyle(.roundedBorder)
            TextField("Web API key", text: $apiKey).textFieldStyle(.roundedBorder)
            Toggle("Count time per website (asks each browser once)", isOn: $trackSites)
            HStack {
                Button("Save") { sync.update(projectID: projectID, apiKey: apiKey, trackSites: trackSites) }
                if sync.signedIn {
                    Button("Sync now") { Task { await sync.syncNow(forceUsage: true) } }
                        .disabled(sync.busy)
                    Button("Sign out") { sync.signOut() }
                }
            }
            if !sync.signedIn {
                HStack {
                    SecureField("Device password", text: $password).textFieldStyle(.roundedBorder)
                    Button("Sign in") {
                        sync.update(projectID: projectID, apiKey: apiKey, trackSites: trackSites)
                        // Clear the field at once; the password lives only for this one sign-in call.
                        let typed = password
                        password = ""
                        Task { await sync.signIn(password: typed) }
                    }
                    .disabled(password.isEmpty || sync.busy)
                }
            }
            Text(statusLine)
                .font(.caption2)
                .foregroundStyle(sync.lastError == nil ? Color.secondary : Color.orange)
            Text("Sends only app and website totals per hour. nell can add blocks, turn blocking on and run focus windows you approved; it can never remove anything.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .onAppear {
            projectID = sync.config.projectID
            apiKey = sync.config.apiKey
            trackSites = sync.config.trackSites
        }
    }

    private var statusLine: String {
        if let error = sync.lastError { return error }
        guard sync.signedIn else { return "Not signed in. Login: \(SyncConfig.email)" }
        guard let last = sync.lastSync else { return "Signed in. Waiting for the first sync." }
        return "Last synced \(last.formatted(date: .omitted, time: .shortened))."
    }
}
