import SwiftUI
import SwiftData
#if targetEnvironment(macCatalyst)
import UIKit
#endif

@main
struct BrickDotApp: App {
    @AppStorage(AppPrefsKey.colorScheme)  private var appearanceRaw: String = "system"
    @AppStorage("appearance.theme") private var themeRaw: String = "professional"
    @Environment(\.scenePhase) private var scenePhase

    private var currentTheme: AppTheme {
        (ThemeKey(rawValue: themeRaw) ?? .professional).theme
    }

    let container: ModelContainer = {
        let schema = Schema([
            Entry.self,
            Client.self,
            Invoice.self,
            Subtask.self,
            TimeLog.self,
            EntryTemplate.self,
            TemplateSubtask.self,
            UserProfile.self,
            SavedSearch.self
        ])

        StoreMode.openErrors = []

        // Debug builds get their own store with iCloud off — see StoreLocation.
        // They used to open the real file while syncing it against CloudKit's
        // development environment, which nothing about a test build should do.
        if StoreLocation.isolatesDebugBuild {
            let debugConfig = ModelConfiguration("BrickDotDebug",
                                                 schema: schema,
                                                 url: StoreLocation.debugStoreURL,
                                                 cloudKitDatabase: .none)
            do {
                let container = try ModelContainer(for: schema, configurations: [debugConfig])
                StoreMode.current = .debugIsolated
                BrickDotApp.seedDebugStoreIfEmpty(container)
                StoreEventLog.record("opened", "debug store at \(StoreLocation.debugStoreURL.path)")
                return container
            } catch {
                StoreMode.openErrors.append("Debug store: \(BrickDotApp.describe(error))")
                StoreEventLog.record("openFailed", "debug store: \(BrickDotApp.describe(error))")
                // Fall through to the in-memory store, never to the real one.
                let memoryConfig = ModelConfiguration(isStoredInMemoryOnly: true)
                StoreMode.current = .inMemory
                return try! ModelContainer(for: schema, configurations: [memoryConfig])
            }
        }

        let cloudConfig = ModelConfiguration(
            cloudKitDatabase: .automatic
        )

        // Try CloudKit-enabled store first
        do {
            let container = try ModelContainer(for: schema, configurations: [cloudConfig])
            UserDefaults.standard.set(false, forKey: "cloudkit.fallbackToLocal")
            StoreMode.current = .cloudKit
            StoreEventLog.record("opened", "cloudKit store at \(cloudConfig.url.path)")
            return container
        } catch {
            // Was `try?`, which threw the reason away — every past "it fell
            // back" was then a guessing game.
            StoreMode.openErrors.append("iCloud store: \(BrickDotApp.describe(error))")
            StoreEventLog.record("openFailed", "cloudKit: \(BrickDotApp.describe(error))")
        }

        // CloudKit init failed — fall back to local-only storage.
        // Do NOT delete the store; the data is still there and may sync
        // once the CloudKit issue resolves on next launch.
        //
        // A schema mistake (e.g. a relationship with no inverse) lands here
        // and silently disables sync app-wide, so the flag is only cleared
        // by an actual CloudKit success above — never blindly on launch.
        let localConfig = ModelConfiguration(cloudKitDatabase: .none)
        do {
            let container = try ModelContainer(for: schema, configurations: [localConfig])
            UserDefaults.standard.set(true, forKey: "cloudkit.fallbackToLocal")
            StoreMode.current = .localOnly
            StoreEventLog.record("opened", "local-only store at \(localConfig.url.path)")
            return container
        } catch {
            StoreMode.openErrors.append("Local store: \(BrickDotApp.describe(error))")
            StoreEventLog.record("openFailed", "local: \(BrickDotApp.describe(error))")
        }

        // Last resort: a fresh in-memory store so the app at least launches.
        // RootView shows StoreUnavailableView instead of the app in this mode,
        // so nothing can be entered into a database that is thrown away on quit.
        let memoryConfig = ModelConfiguration(isStoredInMemoryOnly: true)
        StoreMode.current = .inMemory
        StoreEventLog.record("opened", "IN-MEMORY fallback — real store unavailable")
        return try! ModelContainer(for: schema, configurations: [memoryConfig])
    }()

    /// The full error, including the underlying Core Data reason, which is
    /// where the useful part usually is.
    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var parts = ["\(ns.domain) \(ns.code): \(ns.localizedDescription)"]
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            parts.append("underlying \(underlying.domain) \(underlying.code): \(underlying.localizedDescription)")
        }
        if let reason = ns.userInfo[NSLocalizedFailureReasonErrorKey] as? String {
            parts.append(reason)
        }
        return parts.joined(separator: " | ")
    }

    /// A new Debug store starts as a copy of the latest automatic backup, so a
    /// test build has realistic data without ever touching the real store.
    private static func seedDebugStoreIfEmpty(_ container: ModelContainer) {
        let ctx = ModelContext(container)
        guard (try? ctx.fetchCount(FetchDescriptor<Entry>())) == 0 else { return }
        do {
            try Backup.restoreLatestAutoBackup(ctx: ctx)
            StoreEventLog.record("debugSeeded", "from \(Backup.latestAutoBackupURL()?.lastPathComponent ?? "?")")
        } catch {
            StoreEventLog.record("debugSeedFailed", error.localizedDescription)
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(\.appTheme, currentTheme)
                .preferredColorScheme(colorScheme(from: appearanceRaw))
                .tint(currentTheme.accent)
                .onAppear {
                    // Walls off QuickBooks line items imported before the flag
                    // existed. Guarded by UserDefaults; a no-op after the first
                    // launch that runs it.
                    // Real store only: on the in-memory fallback it would find
                    // nothing, save, and mark itself done for good.
                    if StoreMode.current.isRealStore {
                        BillingRecordMigration.runIfNeeded(ctx: container.mainContext)
                    }
                    if StoreMode.current != .inMemory {
                        StoreWatch.shared.start(container: container)
                    }
                    ServiceListSync.start()
                    #if targetEnvironment(macCatalyst)
                    if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
                        scene.sizeRestrictions?.minimumSize = CGSize(width: 900, height: 600)
                    }
                    #endif
                }
        }
        .modelContainer(container)
        .onChange(of: scenePhase) { _, phase in
            // Backgrounding is the natural moment: the data is settled and
            // serialising it can't jank the UI. Nothing called this before, so
            // backups only happened if you visited the Export screen and tapped
            // the button — which is not what "Last Auto-Backup" implied.
            if phase == .background {
                AutoBackup.performIfDue(ctx: container.mainContext)
            }

            if phase == .active {
                // Safety net: if backgrounding never got a clean run — force quit,
                // a crash — catch up once it is well overdue. Never on a normal
                // launch, so this can't slow the app opening.
                let neglected = AutoBackup.Schedule.lastRun
                    .map { Date().timeIntervalSince($0) >= AutoBackup.Schedule.interval * 2 }
                    ?? true
                if neglected { AutoBackup.performIfDue(ctx: container.mainContext) }

                // Franklin Planner roll-forward: open items due before today move
                // onto today. dueDate only — serviceDate decides the invoice month.
                DailyPlan.rollForward(ctx: container.mainContext)
                refreshNotifications()
                StoreWatch.shared.scheduleCheck(reason: "became active")
                #if targetEnvironment(macCatalyst)
                // Deliberately not stopped when the window loses focus — the
                // whole point is that it answers while BrickDot sits in the
                // background and the conversation happens elsewhere. It dies
                // with the process.
                CoachBridgeServer.shared.start(container: container)
                #endif
            }
        }
    }

    private func refreshNotifications() {
        guard UserDefaults.standard.bool(forKey: AppPrefsKey.notificationsEnabled) else { return }
        // An empty temporary store would cancel every reminder, and a Debug
        // build's test copy would schedule duplicates of the real ones.
        guard StoreMode.current.isRealStore else { return }
        let ctx = container.mainContext
        let entries = Entry.workOnly((try? ctx.fetch(FetchDescriptor<Entry>())) ?? [])
        NotificationManager.shared.reschedule(entries: entries)
    }

    // MARK: - Appearance mapping
    private func colorScheme(from raw: String) -> ColorScheme? {
        switch raw {
        case "light": return .light
        case "dark":  return .dark
        default:      return nil
        }
    }
}
