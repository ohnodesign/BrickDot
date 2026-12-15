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
            // First run (or after a reset): the test copy is a straight file copy
            // of the real store — entries, time logs, invoices, profile, all of
            // it. Copying the file reads the real store without opening it, so
            // nothing here can change real data.
            BrickDotApp.copyRealStoreIntoDebugIfNeeded()

            func openDebug() throws -> ModelContainer {
                let debugConfig = ModelConfiguration("BrickDotDebug",
                                                     schema: schema,
                                                     url: StoreLocation.debugStoreURL,
                                                     cloudKitDatabase: .none)
                return try ModelContainer(for: schema, configurations: [debugConfig])
            }

            var debugContainer: ModelContainer?
            do {
                debugContainer = try openDebug()
            } catch {
                // The copied file wouldn't open. Throw the copy away and start
                // the test store empty; the backup seeding below fills it.
                StoreEventLog.record("openFailed", "debug copy: \(BrickDotApp.describe(error)) — starting it fresh")
                StoreLocation.removeDebugStoreFiles()
                debugContainer = try? openDebug()
            }

            if let container = debugContainer {
                StoreMode.current = .debugIsolated
                BrickDotApp.seedDebugStoreIfEmpty(container)
                StoreEventLog.record("opened", "debug store at \(StoreLocation.debugStoreURL.path)")
                return container
            }

            StoreMode.openErrors.append("Debug store: could not be opened or recreated.")
            StoreEventLog.record("openFailed", "debug store could not be opened or recreated")
            // Fall through to the in-memory store, never to the real one.
            let memoryConfig = ModelConfiguration(isStoredInMemoryOnly: true)
            StoreMode.current = .inMemory
            return try! ModelContainer(for: schema, configurations: [memoryConfig])
        }

        // On the Mac the real store is a private file (StoreLocation.realStoreURL),
        // not the shared default.store; elsewhere it's the default location.
        let realURL = StoreLocation.realStoreURL
        let startsFresh = realURL.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false
        if startsFresh {
            // A brand-new file starts empty and fills from iCloud. Forget the
            // old count so that isn't reported as entries disappearing.
            UserDefaults.standard.removeObject(forKey: StoreLocation.realCountKey)
            StoreEventLog.record("storeCreated", "new store at \(realURL?.path ?? "?"); downloading from iCloud")
        }

        let cloudConfig = realURL.map {
            ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .automatic)
        } ?? ModelConfiguration(cloudKitDatabase: .automatic)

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
        let localConfig = realURL.map {
            ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .none)
        } ?? ModelConfiguration(cloudKitDatabase: .none)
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

    /// Replaces the Debug store with a copy of the real store's files, once.
    ///
    /// The first version seeded from the latest JSON backup instead, and came up
    /// with nothing — and a backup never holds time logs, invoices or the
    /// profile anyway. `StoreLocation.debugCopiedKey` records that the copy was
    /// made; delete it (or the Debug store) to take a fresh copy.
    private static func copyRealStoreIntoDebugIfNeeded() {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: StoreLocation.debugCopiedKey) == nil else { return }

        let fm = FileManager.default
        let real = StoreLocation.realStoreURL ?? ModelConfiguration(cloudKitDatabase: .none).url
        guard fm.fileExists(atPath: real.path) else {
            StoreEventLog.record("debugCopySkipped", "no real store at \(real.path)")
            return
        }

        StoreLocation.removeDebugStoreFiles()
        let dest = StoreLocation.debugStoreURL
        do {
            for (src, dst) in zip(StoreLocation.storeFiles(of: real), StoreLocation.storeFiles(of: dest))
                where fm.fileExists(atPath: src.path) {
                try fm.copyItem(at: src, to: dst)
            }
            defaults.set(Date(), forKey: StoreLocation.debugCopiedKey)
            StoreEventLog.record("debugCopied", "from \(real.path)")
        } catch {
            StoreLocation.removeDebugStoreFiles()
            StoreEventLog.record("debugCopyFailed", BrickDotApp.describe(error))
        }
    }

    /// Fallback when the file copy wasn't possible: seed an empty Debug store
    /// from the latest automatic backup.
    private static func seedDebugStoreIfEmpty(_ container: ModelContainer) {
        let ctx = ModelContext(container)
        guard (try? ctx.fetchCount(FetchDescriptor<Entry>())) == 0 else { return }
        do {
            try Backup.restoreLatestAutoBackup(ctx: ctx)
            // importJSON swallows its own save error; save again so a failure
            // shows up in the log instead of as an empty test store.
            try ctx.save()
            let count = (try? ctx.fetchCount(FetchDescriptor<Entry>())) ?? -1
            StoreEventLog.record("debugSeeded", "\(count) entries from \(Backup.latestAutoBackupURL()?.lastPathComponent ?? "?")")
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
