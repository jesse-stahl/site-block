import AppKit
import SwiftUI
import SiteBlockCore

/// SiteBlock — a private menu bar website blocker with an asymmetric friction model.
///
/// Lives in the menu bar (no dock icon when `LSUIElement` is set in the app's Info.plist). On
/// launch it registers the privileged helper (one-time admin approval), enables launch-at-login,
/// and reconciles the live system block to the saved state so blocking survives restarts.
/// With nell sync signed in, it also uploads hourly app and website totals and applies nell's
/// strengthen-only commands every 5 minutes.
@main
struct SiteBlockApp: App {

    @StateObject private var model: AppModel
    @StateObject private var sync: SyncController
    private let helper: HelperClient

    init() {
        let helper = HelperClient()
        self.helper = helper
        let model = AppModel(
            store: BlockListStore(url: BlockListStore.defaultURL()),
            hosts: helper,
            auth: PasswordAuth(),
            apps: helper,
            statsProvider: helper,
            notifier: BlockNotificationBanner(),
            adultSites: AdultSiteSource(cacheURL: AdultSiteSource.defaultCacheURL(),
                                        fetcher: AdultListDownloader()),
            focusStore: FocusScheduleStore(url: FocusScheduleStore.defaultURL()),
            bootSessionID: BootSession.id(),
            locateApp: { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: $0) }
        )
        _model = StateObject(wrappedValue: model)
        let meter = UsageMeter(store: JSONFileStore(url: UsageMeter.defaultURL(), empty: { UsageLedger() }))
        let sync = SyncController(model: model, meter: meter)
        _sync = StateObject(wrappedValue: sync)
        let sampler = ActivitySampler(meter: meter, trackSites: { sync.trackSites })

        // Startup: register the helper, enable launch-at-login, and enforce the saved block.
        Task { @MainActor in
            try? helper.registerHelperIfNeeded()
            LaunchAtLogin.setEnabled(true)
            await model.reconcileOnLaunch()
            // Sync runs in its own task so a slow network never holds up enforcement; `busy` stops overlaps.
            Task { @MainActor in await sync.syncNow(forceUsage: true) }

            // Every 5 s: block tallies, enforcement re-verification (self-heal drift), focus windows
            // starting or ending on time, and a usage sample. Every minute the meter is saved; every
            // 5 minutes nell sync runs (usage itself goes up every 15 minutes).
            var ticks = 0
            while !Task.isCancelled {
                await model.refreshStats()
                await model.verifyEnforcement()
                // Its own task, so a slow download never holds up the checks above.
                Task { await model.refreshAdultSitesIfDue() }
                await model.refreshFocus()
                sampler.sample(seconds: 5)
                ticks += 1
                if ticks % 12 == 0 { try? meter.save() }
                if ticks % 60 == 0 { Task { @MainActor in await sync.syncNow() } }
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(model: model, sync: sync)
        } label: {
            // Reflect real enforcement: a warning badge when blocking is intended but not actually
            // active (helper unapproved), so the menu bar never shows a false "locked" state.
            Image(systemName: menuBarIcon)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuBarIcon: String {
        switch model.blockingStatus {
        case .active: return "lock.fill"
        case .notEnforced: return "lock.trianglebadge.exclamationmark"
        case .off: return "lock.open"
        }
    }
}
