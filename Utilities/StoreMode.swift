import SwiftUI
import SwiftData
import CoreData
import CloudKit

/// Which store the app actually opened at launch.
///
/// `BrickDotApp` falls back CloudKit → local-only → in-memory, and until now it
/// did so silently. An in-memory fallback gives you a fully working app with an
/// empty database and no indication anything is wrong — indistinguishable from
/// "I have no work", which is exactly how it read twice. The dangerous part
/// isn't the confusion: anything logged into that store evaporates on quit.
///
/// `current` is per process, not read back from UserDefaults. A Debug build and
/// the installed app share one UserDefaults domain on the Mac (same bundle id),
/// so a value stored there describes whichever of them launched last — not
/// necessarily the one reading it. `lastRecorded` keeps the old persisted copy
/// for diagnostics only.
enum StoreMode: String {
    case cloudKit
    case localOnly
    case inMemory
    /// A Debug build running on its own copy of the data, away from the real
    /// store and from iCloud. See `StoreLocation`.
    case debugIsolated

    private static let key = "store.mode"
    private static var processMode: StoreMode = .cloudKit

    static var current: StoreMode {
        get { processMode }
        set {
            processMode = newValue
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }

    static var lastRecorded: String? { UserDefaults.standard.string(forKey: key) }

    /// Why each store that was tried failed to open this launch, in order.
    /// Empty when the first one opened. Shown on the blocking screen and in
    /// `/health`, so "it fell back" comes with a reason instead of a guess.
    static var openErrors: [String] = []

    /// Whether the app is pointed at the real data — the iCloud store or its
    /// local-only fallback, which is the same file.
    var isRealStore: Bool { self == .cloudKit || self == .localOnly }

    var isHealthy: Bool { self == .cloudKit }

    var title: String {
        switch self {
        case .cloudKit:      return ""
        case .localOnly:     return "Not syncing to iCloud"
        case .inMemory:      return "Changes are not being saved"
        case .debugIsolated: return "Debug build — test copy of your data"
        }
    }

    var detail: String {
        switch self {
        case .cloudKit:
            return ""
        case .localOnly:
            return "Work is saved on this device only. Your data on other devices is untouched, and this usually resolves on the next launch."
        case .inMemory:
            return "BrickDot couldn't open its database and is running on a temporary one. Anything entered now is lost on quit. Your data is safe in iCloud — quit and reopen to try again."
        case .debugIsolated:
            return "This build runs on a separate copy of your data, taken the first time it ran, with iCloud off. Nothing here reaches your real data, your other devices or your backups."
        }
    }

    var isSevere: Bool { self == .inMemory }
}

// MARK: - Store location (Debug isolation)

/// Where the Debug build keeps its data.
///
/// A build run from Xcode used to open the very same store file as the installed
/// app, but synced it against CloudKit's *development* environment (the Debug
/// entitlements say `aps-environment = development`), while the installed app
/// syncs against *production*. Two different iCloud databases taking turns
/// mirroring one local file is a plausible way for everything to vanish at
/// once, and there is no reason a test build should be able to touch real work.
///
/// So a Debug build opens its own file with iCloud off. Set
/// `debug.useRealStore` to true in UserDefaults to opt back in deliberately.
enum StoreLocation {
    static let useRealStoreInDebugKey = "debug.useRealStore"

    static var isolatesDebugBuild: Bool {
        #if DEBUG
        return !UserDefaults.standard.bool(forKey: useRealStoreInDebugKey)
        #else
        return false
        #endif
    }

    /// Set once the Debug store has been copied from the real one. Delete it
    /// to take a fresh copy on the next Debug launch.
    static let debugCopiedKey = "debug.storeCopiedAt"

    /// A SQLite store is the file plus its -wal and -shm journals and, when
    /// large values are stored externally, a hidden `.<name>_SUPPORT` folder.
    static func storeFiles(of url: URL) -> [URL] {
        let dir = url.deletingLastPathComponent()
        let name = url.deletingPathExtension().lastPathComponent
        return [
            url,
            URL(fileURLWithPath: url.path + "-wal"),
            URL(fileURLWithPath: url.path + "-shm"),
            dir.appendingPathComponent(".\(name)_SUPPORT", isDirectory: true)
        ]
    }

    static func removeDebugStoreFiles() {
        for file in storeFiles(of: debugStoreURL) {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The real store's own file on the Mac: `Application Support/BrickDot/BrickDot.store`.
    ///
    /// The Mac app isn't sandboxed, so SwiftData's default — `default.store`,
    /// directly in `~/Library/Application Support` — is a file any other
    /// unsandboxed SwiftData app on the Mac opens too. That file also carried
    /// months of sync bookkeeping from CloudKit's development environment. On
    /// 2026-12-14/15 its iCloud sync failed twice (export 134301, then "The file
    /// couldn't be opened" on import) and each failure reset the local copy,
    /// the second time leaving the Mac empty. Since 2026-12-15 the Mac uses this
    /// private file instead, which started empty and downloaded from iCloud.
    /// The old `default.store` is left untouched.
    ///
    /// nil on iPhone/iPad, where the default location is already inside the
    /// app's own sandbox, so nothing moves there.
    static var realStoreURL: URL? {
        #if targetEnvironment(macCatalyst)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("BrickDot", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("BrickDot.store")
        #else
        return nil
        #endif
    }

    /// Where StoreWatch keeps the last accepted entry count for the real store.
    static let realCountKey = "store.lastEntryCount.real"

    static var debugStoreURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("BrickDot-Debug.store")
    }
}

// MARK: - Event log

/// An append-only, on-disk record of what happened to the store: which store
/// opened and why the others didn't, every CloudKit setup/import/export that
/// finished, iCloud account changes, and any sudden drop in the entry count.
///
/// This exists because "everything vanished" has happened more than once with
/// nothing left behind to say why. One line per event, JSON, newest last, in
/// Application Support/StoreEvents.log, trimmed to the last `maxLines`.
enum StoreEventLog {
    private static let queue = DispatchQueue(label: "brickdot.store-event-log")
    private static let maxLines = 1000

    static var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("StoreEvents.log")
    }

    static func record(_ kind: String, _ detail: String = "") {
        let line: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "kind": kind,
            "detail": detail,
            "mode": StoreMode.current.rawValue,
            "pid": ProcessInfo.processInfo.processIdentifier
        ]
        #if DEBUG
        print("[StoreEvent] \(kind) \(detail)")
        #endif
        queue.async {
            guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else { return }
            let url = fileURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            var lines = (try? String(contentsOf: url, encoding: .utf8))?
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map(String.init) ?? []
            lines.append(text)
            if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
            try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// The newest `limit` events, oldest first, as parsed JSON objects.
    static func recent(limit: Int = 30) -> [[String: Any]] {
        queue.sync {
            guard let text = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
            return text.split(separator: "\n").suffix(limit).compactMap {
                guard let data = $0.data(using: .utf8) else { return nil }
                return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            }
        }
    }
}

// MARK: - Safe counting

/// Entry counts for the safety checks, with failures kept as failures.
///
/// `fetchCount` doesn't always throw when Core Data can't count: it can hand
/// back `NSNotFound` (Int.max, 9223372036854775807), most likely while CloudKit
/// is setting up or resetting. That number was stored as the "last known
/// count" on 2026-12-14, and the next real count of 638 then read as a
/// catastrophic drop. Anything outside a plausible range is treated as "could
/// not count", both when counting and when reading a stored value back.
enum StoreCount {
    static let plausible = 0..<10_000_000

    static func entries(_ ctx: ModelContext) -> Int? {
        guard let n = try? ctx.fetchCount(FetchDescriptor<Entry>()), plausible.contains(n) else { return nil }
        return n
    }

    /// A count previously saved under `key`, or nil if missing or implausible.
    static func stored(_ key: String) -> Int? {
        guard let n = UserDefaults.standard.object(forKey: key) as? Int, plausible.contains(n) else { return nil }
        return n
    }
}

// MARK: - Watch

/// Watches the open store while the app runs: logs CloudKit mirroring events
/// and iCloud account changes, and notices when the number of entries falls
/// off a cliff — the in-session version of "it's suddenly blank".
@MainActor
final class StoreWatch: ObservableObject {
    static let shared = StoreWatch()

    /// Set when the entry count dropped sharply; drives a banner offering the
    /// backups. Cleared when the count recovers.
    @Published private(set) var dropWarning: String?

    private var container: ModelContainer?
    private var pendingCheck: Task<Void, Never>?
    private var started = false

    private init() {}

    private var countKey: String {
        StoreMode.current.isRealStore ? StoreLocation.realCountKey : "store.lastEntryCount.\(StoreMode.current.rawValue)"
    }

    func start(container: ModelContainer) {
        self.container = container
        guard !started else { return }
        started = true

        let center = NotificationCenter.default

        // CloudKit mirroring events. SwiftData sits on NSPersistentCloudKitContainer,
        // which posts these for setup, import and export. A local purge after an
        // account or environment change shows up here as a setup event — exactly
        // the record that was missing every time the data vanished.
        center.addObserver(forName: NSPersistentCloudKitContainer.eventChangedNotification,
                           object: nil, queue: .main) { note in
            guard let event = note.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event,
                  event.endDate != nil else { return }
            let type: String
            switch event.type {
            case .setup:  type = "setup"
            case .import: type = "import"
            case .export: type = "export"
            @unknown default: type = "other"
            }
            var detail = "\(type) \(event.succeeded ? "ok" : "FAILED") store=\(event.storeIdentifier)"
            if let error = event.error { detail += " error=\(error.localizedDescription) \((error as NSError).userInfo)" }
            // Successful imports/exports are routine and frequent; keep setups
            // and every failure, which is what explains a wipe.
            if event.type == .setup || !event.succeeded {
                StoreEventLog.record("cloudkit", detail)
            }
            if event.type == .import || event.type == .setup {
                Task { @MainActor in StoreWatch.shared.scheduleCheck(reason: "cloudkit \(type)") }
            }
        }

        center.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { _ in
            StoreEventLog.record("icloudAccountChanged")
            Task { @MainActor in StoreWatch.shared.scheduleCheck(reason: "account changed") }
        }

        center.addObserver(forName: .NSPersistentStoreRemoteChange, object: nil, queue: .main) { _ in
            Task { @MainActor in StoreWatch.shared.scheduleCheck(reason: "remote change") }
        }

        checkCount(reason: "launch")
    }

    /// Remote changes arrive in bursts; count once they settle.
    func scheduleCheck(reason: String) {
        pendingCheck?.cancel()
        pendingCheck = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            checkCount(reason: reason)
        }
    }

    func checkCount(reason: String) {
        guard let container, StoreMode.current != .inMemory else { return }
        let ctx = container.mainContext
        guard let now = StoreCount.entries(ctx) else {
            StoreEventLog.record("countFailed", reason)
            return
        }
        let defaults = UserDefaults.standard
        let before = StoreCount.stored(countKey)

        if let before, before >= 5, now <= before / 2 {
            StoreEventLog.record("entryCountDrop", "\(before) → \(now) after \(reason)")
            dropWarning = "BrickDot went from \(before) entries to \(now). If you didn't delete them, don't add new work yet — restore from a backup in Settings."
            // Keep the high-water mark, so the warning stays up and a later
            // backup still sees this as a drop rather than the new normal.
            return
        }

        if dropWarning != nil, let before, now > before / 2 {
            StoreEventLog.record("entryCountRecovered", "\(now) after \(reason)")
            dropWarning = nil
        }
        defaults.set(now, forKey: countKey)
    }

    /// The last entry count the watch accepted as normal, for backup guards.
    var lastKnownEntryCount: Int? {
        StoreCount.stored(countKey)
    }

    /// Accept the current count as the new normal, for a deliberate delete
    /// such as Settings › Reset.
    func acceptCurrentCount() {
        guard let container else { return }
        StoreEventLog.record("dropAccepted", "user confirmed the smaller store is intended")
        dropWarning = nil
        AutoBackup.acceptSmallerStore()
        if let now = StoreCount.entries(container.mainContext) {
            UserDefaults.standard.set(now, forKey: countKey)
        } else {
            UserDefaults.standard.removeObject(forKey: countKey)
        }
    }
}

// MARK: - Banner

/// Shown above everything when the store isn't the real one, or when its
/// contents just fell away. Renders nothing in the normal case.
struct StoreStatusBanner: View {
    @Environment(\.appTheme) private var theme
    @ObservedObject private var watch = StoreWatch.shared
    @State private var expanded = false

    private let mode = StoreMode.current

    var body: some View {
        if let warning = watch.dropWarning {
            bannerBody(icon: "exclamationmark.triangle.fill",
                       title: "Entries disappeared",
                       detail: warning,
                       color: theme.overdue,
                       action: ("I deleted them", { watch.acceptCurrentCount() }))
        } else if !mode.isHealthy {
            bannerBody(icon: mode == .debugIsolated ? "hammer.fill"
                             : (mode.isSevere ? "exclamationmark.triangle.fill" : "icloud.slash.fill"),
                       title: mode.title,
                       detail: mode.detail,
                       color: mode == .debugIsolated ? Color.purple
                              : (mode.isSevere ? theme.overdue : Color.orange))
        } else {
            EmptyView()
        }
    }

    private func bannerBody(icon: String, title: String, detail: String, color: Color,
                            action: (String, () -> Void)? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: icon)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                }
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            if expanded {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.92))
                    .fixedSize(horizontal: false, vertical: true)
                if let action {
                    Button(action.0, action: action.1)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.white)
                        .buttonStyle(.bordered)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color)
    }
}

// MARK: - Blocking screen

/// Replaces the whole app when only the temporary in-memory store opened.
///
/// A banner wasn't enough: the app below it still looked empty and still took
/// new work, all of which vanished on quit. Nothing here can be edited, so
/// nothing can be lost, and the reason the real store failed is on screen.
struct StoreUnavailableView: View {
    @Environment(\.appTheme) private var theme
    @State private var showDetails = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Image(systemName: "externaldrive.badge.exclamationmark")
                    .font(.system(size: 44))
                    .foregroundStyle(theme.overdue)

                Text("BrickDot couldn't open your data")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(theme.primaryText)

                Text("Your work hasn't been deleted — the database just didn't open this time. Editing is switched off so nothing you enter gets lost. Quit BrickDot and open it again; that usually fixes it.")
                    .foregroundStyle(theme.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    StoreEventLog.record("quitFromUnavailableScreen")
                    // Give the log write a moment, then quit so the next launch
                    // retries the real store.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
                } label: {
                    Text("Quit BrickDot")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(theme.overdue)

                DisclosureGroup("Technical details", isExpanded: $showDetails) {
                    VStack(alignment: .leading, spacing: 8) {
                        if StoreMode.openErrors.isEmpty {
                            Text("No error was reported.")
                        } else {
                            ForEach(Array(StoreMode.openErrors.enumerated()), id: \.offset) { _, error in
                                Text(error)
                            }
                        }
                        Text("Event log: \(StoreEventLog.fileURL.path)")
                    }
                    .font(.footnote.monospaced())
                    .foregroundStyle(theme.secondaryText)
                    .textSelection(.enabled)
                    .padding(.top, 6)
                }
                .foregroundStyle(theme.primaryText)
            }
            .padding(28)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}
