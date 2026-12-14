// Utilities/Backup.swift
import Foundation
import SwiftData

/// JSON payload for backup. We key relationships by client.name (unique in your app),
/// so we don't rely on SwiftData's PersistentIdentifier / a custom UUID.
// ---- DTOs (near top of Backup.swift)
struct BackupPayload: Codable {
    var exportedAt: Date
    var appVersion: String
    var clients: [ClientDTO]
    var entries: [EntryDTO]
}

struct ClientDTO: Codable {
    var name: String
    var rate: Double
    var colorIndex: Int?
    var shortcode: String?
}

struct SubtaskDTO: Codable {
    var title: String
    var hours: Double
    var isDone: Bool
}

struct EntryDTO: Codable {
    var serviceDate: Date
    var service: String
    var detail: String
    var hours: Double
    var rate: Double
    var clientName: String
    var isInProgress: Bool
    var timerStartedAt: Date?
    var status: EntryStatus?
    var starred: Bool?
    var notes: String?
    var subtasks: [SubtaskDTO]?
    var dueDate: Date?
    var billOnCompletion: Bool?
    /// Optional so older backup files still decode. A restore that dropped this
    /// would dump every imported QuickBooks line item back into the task lists.
    var isBillingRecord: Bool?
    /// The day the entry's due date last auto-starred it (`DailyPlan`).
    /// Optional so older backups decode; see `restoredAutoStarredOn`.
    var autoStarredOn: Date?
}

enum BackupError: Error, LocalizedError {
    case badData
    case decodeFailed
    case encodeFailed
    case fileMissing
    case writeFailed
    case missingClientForEntry(String)

    var errorDescription: String? {
        switch self {
        case .badData: return "Data was not valid."
        case .decodeFailed: return "Could not decode backup file."
        case .encodeFailed: return "Could not encode data to JSON."
        case .fileMissing: return "Backup file not found."
        case .writeFailed: return "Could not write backup file."
        case .missingClientForEntry(let n): return "Client “\(n)” not found for one or more entries."
        }
    }
}

struct ImportReport {
    let importedClients: Int
    let importedEntries: Int
    let hadLegacyStarred: Bool
}

enum Backup {

    // MARK: - Public API

    /// Build the full JSON *data* in-memory (used by AutoBackup & manual export).
    static func makeJSONData(ctx: ModelContext) throws -> Data {
        let clients: [Client] = (try? ctx.fetch(FetchDescriptor<Client>())) ?? []
        let entries: [Entry]  = (try? ctx.fetch(FetchDescriptor<Entry>())) ?? []

        // Clients keyed by name; if duplicates exist, keep the first (names should be unique in UI).
        // We still export all as a flat list.
        let clientDTOs: [ClientDTO] = clients.map {
            ClientDTO(name: $0.name, rate: $0.rate, colorIndex: $0.colorIndex, shortcode: $0.shortcode.isEmpty ? nil : $0.shortcode)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        // in makeJSONData(ctx:)
        let entryDTOs: [EntryDTO] = entries.map { entry in
            let subtaskDTOs: [SubtaskDTO]? = entry.subtasksList.isEmpty ? nil : entry.subtasksList.map {
                SubtaskDTO(title: $0.title, hours: $0.hours, isDone: $0.isDone)
            }
            return EntryDTO(
                serviceDate: entry.serviceDate,
                service: entry.service,
                detail: entry.detail,
                hours: entry.hours,
                rate: entry.rate,
                clientName: entry.clientName,
                isInProgress: (entry.status == .inProgress),
                timerStartedAt: entry.timerStartedAt,
                status: entry.status,
                starred: entry.isImportant,
                notes: entry.notes.isEmpty ? nil : entry.notes,
                subtasks: subtaskDTOs,
                dueDate: entry.dueDate,
                billOnCompletion: entry.billOnCompletion ? true : nil,
                isBillingRecord: entry.isBillingRecord ? true : nil,
                autoStarredOn: entry.autoStarredOn
            )
        }

        let payload = BackupPayload(
            exportedAt: Date(),
            appVersion: appVersionString(),
            clients: clientDTOs,
            entries: entryDTOs
        )

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(payload) else { throw BackupError.encodeFailed }
        return data
    }

    /// Manual export: writes a JSON into **Documents** and returns its URL.
    @discardableResult
    /// A restore must never star anything by itself. A backup made before
    /// `autoStarredOn` existed carries no record of which due dates were
    /// already handled, so treat any due date that has already arrived as
    /// handled today — otherwise the next roll-forward would star every one.
    /// Future due dates stay unhandled and star normally when they arrive.
    static func restoredAutoStarredOn(_ e: EntryDTO) -> Date? {
        if let saved = e.autoStarredOn { return saved }
        let todayStart = Calendar.current.startOfDay(for: Date())
        guard let due = e.dueDate, Calendar.current.startOfDay(for: due) <= todayStart else { return nil }
        return todayStart
    }

    static func exportJSON(ctx: ModelContext, fileName: String? = nil) throws -> URL {
        let data = try makeJSONData(ctx: ctx)
        let name = (fileName?.nonEmpty ?? defaultBackupName()) + ".json"
        let url = documentsDirectory().appendingPathComponent(name)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            throw BackupError.writeFailed
        }
    }

    /// Manual import from a URL (upsert by client name; entries appended).
    static func importJSON(ctx: ModelContext, url: URL) throws {
        guard let data = try? Data(contentsOf: url) else { throw BackupError.fileMissing }
        try importJSON(ctx: ctx, data: data)
    }

    /// Manual import from a URL (returns a report with legacy flags info).
    static func importJSONWithReport(ctx: ModelContext, url: URL) throws -> ImportReport {
        guard let data = try? Data(contentsOf: url) else { throw BackupError.fileMissing }
        return try importJSONWithReport(ctx: ctx, data: data)
    }

    /// Restore from most recent auto-backup (if present).
    static func restoreLatestAutoBackup(ctx: ModelContext) throws {
        guard let url = latestAutoBackupURL() else { throw BackupError.fileMissing }
        try importJSON(ctx: ctx, url: url)
    }

    /// Import and return a report (non-throwing for legacy flags detection).
    static func importJSONWithReport(ctx: ModelContext, data: Data) throws -> ImportReport {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let payload = try? dec.decode(BackupPayload.self, from: data) else {
            throw BackupError.decodeFailed
        }

        // Fetch existing
        var existingClients: [Client] = (try? ctx.fetch(FetchDescriptor<Client>())) ?? []
        var clientIndex = Dictionary(uniqueKeysWithValues: existingClients.map { ($0.name.lowercased(), $0) })

        // Upsert clients
        var importedClients = 0
        for c in payload.clients {
            let key = c.name.lowercased()
            if let match = clientIndex[key] {
                match.name = c.name
                match.rate = c.rate
                if let ci = c.colorIndex { match.colorIndex = ci }
                if let sc = c.shortcode, !sc.isEmpty { match.shortcode = sc }
            } else {
                let model = Client(name: c.name, rate: c.rate, colorIndex: c.colorIndex ?? 0)
                model.shortcode = c.shortcode ?? ""
                ctx.insert(model)
                clientIndex[key] = model
                existingClients.append(model)
                importedClients += 1
            }
        }

        let existingEntries: [Entry] = (try? ctx.fetch(FetchDescriptor<Entry>())) ?? []
        let existingEntryKeys = Set(existingEntries.map { entryDeduplicationKey($0.clientName, $0.serviceDate, $0.service, $0.detail, $0.hours) })

        var importedEntries = 0
        var hadLegacyStarred = false

        for e in payload.entries {
            let key = e.clientName.lowercased()
            // An entry with no client is exported under the placeholder name
            // "Unknown", which matches no client in the file. It used to throw
            // and abort the whole restore — 5 such entries blocked all 643 in
            // the 2026-12-14 backup. Restore it without a client instead.
            let client: Client? = clientIndex[key]

            let dedupKey = entryDeduplicationKey(e.clientName, e.serviceDate, e.service, e.detail, e.hours)
            if existingEntryKeys.contains(dedupKey) { continue }

            let inferredStatus: EntryStatus = e.status ?? (e.isInProgress ? .inProgress : .todo)
            if e.starred == nil { hadLegacyStarred = true }

            let model = Entry(
                serviceDate: e.serviceDate,
                service: e.service,
                detail: e.detail,
                hours: e.hours,
                rate: e.rate,
                client: client,
                status: inferredStatus,
                timerStartedAt: e.timerStartedAt,
                isImportant: e.starred ?? false,
                notes: e.notes ?? "",
                dueDate: e.dueDate,
                billOnCompletion: e.billOnCompletion ?? false
            )
            model.isBillingRecord = e.isBillingRecord ?? false
            model.autoStarredOn = restoredAutoStarredOn(e)
            ctx.insert(model)
            for st in e.subtasks ?? [] {
                let subtask = Subtask(title: st.title, parent: model, hours: st.hours, isDone: st.isDone)
                ctx.insert(subtask)
                model.subtasksList.append(subtask)
            }
            importedEntries += 1
        }

        try? ctx.save()
        return ImportReport(importedClients: importedClients, importedEntries: importedEntries, hadLegacyStarred: hadLegacyStarred)
    }

    /// Manual import from Data (upsert by client name; entries appended).
    static func importJSON(ctx: ModelContext, data: Data) throws {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let payload = try? dec.decode(BackupPayload.self, from: data) else {
            throw BackupError.decodeFailed
        }

        // Fetch existing
        var existingClients: [Client] = (try? ctx.fetch(FetchDescriptor<Client>())) ?? []
        // Build index by name (case-insensitive)
        var clientIndex = Dictionary(uniqueKeysWithValues:
            existingClients.map { ($0.name.lowercased(), $0) }
        )

        // Upsert clients by name
        for c in payload.clients {
            let key = c.name.lowercased()
            if let match = clientIndex[key] {
                match.name = c.name       // keep canonical casing from backup
                match.rate = c.rate
                if let ci = c.colorIndex { match.colorIndex = ci }
                if let sc = c.shortcode, !sc.isEmpty { match.shortcode = sc }
            } else {
                let model = Client(name: c.name, rate: c.rate, colorIndex: c.colorIndex ?? 0)
                model.shortcode = c.shortcode ?? ""
                ctx.insert(model)
                clientIndex[key] = model
                existingClients.append(model)
            }
        }

        let existingEntries: [Entry] = (try? ctx.fetch(FetchDescriptor<Entry>())) ?? []
        let existingEntryKeys = Set(existingEntries.map { entryDeduplicationKey($0.clientName, $0.serviceDate, $0.service, $0.detail, $0.hours) })

        for e in payload.entries {
            let key = e.clientName.lowercased()
            // An entry with no client is exported under the placeholder name
            // "Unknown", which matches no client in the file. It used to throw
            // and abort the whole restore — 5 such entries blocked all 643 in
            // the 2026-12-14 backup. Restore it without a client instead.
            let client: Client? = clientIndex[key]

            let dedupKey = entryDeduplicationKey(e.clientName, e.serviceDate, e.service, e.detail, e.hours)
            if existingEntryKeys.contains(dedupKey) { continue }

            let inferredStatus: EntryStatus = e.status ?? (e.isInProgress ? .inProgress : .todo)

            let model = Entry(
                serviceDate: e.serviceDate,
                service: e.service,
                detail: e.detail,
                hours: e.hours,
                rate: e.rate,
                client: client,
                status: inferredStatus,
                timerStartedAt: e.timerStartedAt,
                isImportant: e.starred ?? false,
                notes: e.notes ?? "",
                dueDate: e.dueDate,
                billOnCompletion: e.billOnCompletion ?? false
            )
            model.isBillingRecord = e.isBillingRecord ?? false
            model.autoStarredOn = restoredAutoStarredOn(e)
            ctx.insert(model)
            for st in e.subtasks ?? [] {
                let subtask = Subtask(title: st.title, parent: model, hours: st.hours, isDone: st.isDone)
                ctx.insert(subtask)
                model.subtasksList.append(subtask)
            }
        }

        try? ctx.save()
    }

    // MARK: - Files (Documents directory + auto-backup helpers)

    static func documentsDirectory() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    static func defaultBackupName() -> String {
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd_HHmmss"
        return "Backup_\(df.string(from: Date()))"
    }

    static func latestAutoBackupURL() -> URL? {
        let fm = FileManager.default
        let dir = documentsDirectory()
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        let autos = files.filter { $0.lastPathComponent.hasPrefix("Backup_") && $0.pathExtension.lowercased() == "json" }
        let sorted = autos.sorted {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a > b
        }
        return sorted.first
    }

    // MARK: - App version

    private static func entryDeduplicationKey(_ clientName: String, _ serviceDate: Date, _ service: String, _ detail: String, _ hours: Double) -> String {
        let dateStr = ISO8601DateFormatter().string(from: serviceDate)
        return "\(clientName.lowercased())|\(dateStr)|\(service)|\(detail)|\(hours)"
    }

    private static func appVersionString() -> String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let build   = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(version) (\(build))"
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

// MARK: - One-time import from the Debug store copy

/// Copies everything from the Mac's Debug store (`BrickDot-Debug.store`) into
/// the real store, once.
///
/// Why this exists: until 2026-12-14 every build that ever ran — the Mac app
/// and the iPhone app — was a Debug build run from Xcode, so all real work was
/// synced through CloudKit's *development* environment. The first release
/// build synced against *production*, which was empty, and came up blank. The
/// Debug store holds a full file copy of the real store taken that afternoon,
/// so this moves it across, and CloudKit then uploads it to production.
///
/// Unlike a JSON backup this carries everything: time logs, subtasks, invoices
/// and their line items, templates, saved searches and the profile. The source
/// is copied to a temporary folder first and opened from there, so the Debug
/// store itself is never touched.
enum StoreCopyImport {
    static let doneKey = "storeCopyImport.doneAt"

    static var sourceURL: URL { StoreLocation.debugStoreURL }

    struct Report {
        var clients = 0, entries = 0, timeLogs = 0, subtasks = 0
        var invoices = 0, templates = 0, savedSearches = 0
        var profile = false

        var summary: String {
            "\(entries) entries, \(timeLogs) time logs, \(subtasks) subtasks, \(clients) clients, \(invoices) invoices, \(templates) templates, \(savedSearches) saved searches\(profile ? " and your profile" : "")"
        }
    }

    enum ImportError: LocalizedError {
        case notRealStore, noSource, alreadyHasWork(Int)

        var errorDescription: String? {
            switch self {
            case .notRealStore:
                return "This only runs in the installed app, on your real data."
            case .noSource:
                return "There's no test copy on this Mac to bring in."
            case .alreadyHasWork(let n):
                return "BrickDot already has \(n) entries, so nothing was imported — importing on top would make duplicates."
            }
        }
    }

    /// Entries a person made, ignoring the first-run starter rows.
    static func workEntryCount(_ ctx: ModelContext) -> Int {
        ((try? ctx.fetch(FetchDescriptor<Entry>())) ?? []).filter { $0.setupAction == nil }.count
    }

    /// Whether to offer the import: the real store, empty, with a copy on disk,
    /// and not already done.
    static func isAvailable(ctx: ModelContext) -> Bool {
        guard StoreMode.current.isRealStore,
              UserDefaults.standard.object(forKey: doneKey) == nil,
              FileManager.default.fileExists(atPath: sourceURL.path) else { return false }
        return workEntryCount(ctx) == 0
    }

    @MainActor
    static func run(into ctx: ModelContext) throws -> Report {
        guard StoreMode.current.isRealStore else { throw ImportError.notRealStore }
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else { throw ImportError.noSource }
        let existing = workEntryCount(ctx)
        guard existing == 0 else { throw ImportError.alreadyHasWork(existing) }

        // Open a throwaway copy of the source, never the Debug store itself.
        let tmp = fm.temporaryDirectory.appendingPathComponent("BrickDotImport-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        let tmpStore = tmp.appendingPathComponent("Source.store")
        for (src, dst) in zip(StoreLocation.storeFiles(of: sourceURL), StoreLocation.storeFiles(of: tmpStore))
            where fm.fileExists(atPath: src.path) {
            try fm.copyItem(at: src, to: dst)
        }
        let schema = ctx.container.schema
        let sourceConfig = ModelConfiguration("ImportSource", schema: schema, url: tmpStore, cloudKitDatabase: .none)
        let sourceContainer = try ModelContainer(for: schema, configurations: [sourceConfig])
        let src = ModelContext(sourceContainer)

        StoreEventLog.record("storeCopyImportStarted", "from \(sourceURL.path)")
        var report = Report()

        // The first-run starter rows the empty store gave itself.
        for starter in try ctx.fetch(FetchDescriptor<Entry>()) where starter.setupAction != nil {
            ctx.delete(starter)
        }

        // Every object is inserted before its relationships are set, and
        // relationships are matched by the source's persistentModelID.
        var clients: [PersistentIdentifier: Client] = [:]
        for c in try src.fetch(FetchDescriptor<Client>()) {
            let n = Client(name: c.name, rate: c.rate, colorIndex: c.colorIndex)
            ctx.insert(n)
            n.shortcode = c.shortcode
            n.contactName = c.contactName
            n.address = c.address
            n.phone = c.phone
            n.businessPhone = c.businessPhone
            n.email = c.email
            clients[c.persistentModelID] = n
            report.clients += 1
        }
        func client(_ c: Client?) -> Client? { c.flatMap { clients[$0.persistentModelID] } }

        var invoices: [PersistentIdentifier: Invoice] = [:]
        for i in try src.fetch(FetchDescriptor<Invoice>()) {
            let n = Invoice(title: i.title, number: i.number, createdAt: i.createdAt, isImported: i.isImported)
            ctx.insert(n)
            n.sortIndex = i.sortIndex
            n.client = client(i.client)
            invoices[i.persistentModelID] = n
            report.invoices += 1
        }

        var entries: [PersistentIdentifier: Entry] = [:]
        for e in try src.fetch(FetchDescriptor<Entry>()) where e.setupAction == nil {
            let n = Entry(serviceDate: e.serviceDate,
                          service: e.service,
                          detail: e.detail,
                          hours: e.hours,
                          rate: e.rate,
                          timerStartedAt: e.timerStartedAt,
                          createdAt: e.createdAt,
                          completedAt: e.completedAt,
                          isImportant: e.isImportant,
                          notes: e.notes,
                          dueDate: e.dueDate,
                          billOnCompletion: e.billOnCompletion)
            ctx.insert(n)
            n.statusRaw = e.statusRaw
            n.isQuickAdd = e.isQuickAdd
            n.autoStarredOn = e.autoStarredOn
            n.isBillingRecord = e.isBillingRecord
            n.expenseAmount = e.expenseAmount
            n.expenseMarkup = e.expenseMarkup
            n.expenseMarkupIsPercent = e.expenseMarkupIsPercent
            n.commChannel = e.commChannel
            n.commDirection = e.commDirection
            n.commContact = e.commContact
            n.client = client(e.client)
            n.invoice = e.invoice.flatMap { invoices[$0.persistentModelID] }
            entries[e.persistentModelID] = n
            report.entries += 1
        }

        for t in try src.fetch(FetchDescriptor<TimeLog>()) {
            guard let parent = t.entry.flatMap({ entries[$0.persistentModelID] }) else { continue }
            let n = TimeLog(addedAt: t.addedAt, hours: t.hours, note: t.note)
            ctx.insert(n)
            n.entry = parent
            report.timeLogs += 1
        }

        for s in try src.fetch(FetchDescriptor<Subtask>()) {
            guard let parent = s.parent.flatMap({ entries[$0.persistentModelID] }) else { continue }
            let n = Subtask(title: s.title, hours: s.hours, isDone: s.isDone,
                            completedAt: s.completedAt, createdAt: s.createdAt)
            ctx.insert(n)
            n.parent = parent
            report.subtasks += 1
        }

        var templates: [PersistentIdentifier: EntryTemplate] = [:]
        for t in try src.fetch(FetchDescriptor<EntryTemplate>()) {
            let n = EntryTemplate(name: t.name, service: t.service, detail: t.detail,
                                  notes: t.notes, defaultHours: t.defaultHours, createdAt: t.createdAt)
            ctx.insert(n)
            n.client = client(t.client)
            templates[t.persistentModelID] = n
            report.templates += 1
        }
        for s in try src.fetch(FetchDescriptor<TemplateSubtask>()) {
            guard let parent = s.template.flatMap({ templates[$0.persistentModelID] }) else { continue }
            let n = TemplateSubtask(title: s.title, isCompleted: s.isCompleted, order: s.order)
            ctx.insert(n)
            n.template = parent
        }

        for s in try src.fetch(FetchDescriptor<SavedSearch>()) {
            let n = SavedSearch(name: s.name, category: .all, filters: [], dateQuickPick: nil,
                                customDateRange: nil, client: nil, sort: .recent)
            ctx.insert(n)
            n.categoryRaw = s.categoryRaw
            n.filterRaws = s.filterRaws
            n.dateQuickPickRaw = s.dateQuickPickRaw
            n.customDateStart = s.customDateStart
            n.customDateEnd = s.customDateEnd
            n.sortRaw = s.sortRaw
            n.createdAt = s.createdAt
            n.client = client(s.client)
            report.savedSearches += 1
        }

        if let p = try src.fetch(FetchDescriptor<UserProfile>()).first {
            let n: UserProfile
            if let existingProfile = try ctx.fetch(FetchDescriptor<UserProfile>()).first {
                n = existingProfile
            } else {
                n = UserProfile()
                ctx.insert(n)
            }
            n.displayName = p.displayName
            n.companyName = p.companyName
            n.email = p.email
            n.phone = p.phone
            n.addressLine1 = p.addressLine1
            n.addressLine2 = p.addressLine2
            n.city = p.city
            n.state = p.state
            n.zip = p.zip
            n.logoData = p.logoData
            report.profile = true
        }

        try ctx.save()
        UserDefaults.standard.set(Date(), forKey: doneKey)
        StoreEventLog.record("storeCopyImported", report.summary)
        return report
    }
}
