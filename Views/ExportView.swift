// Views/ExportView.swift
import SwiftUI
import SwiftData
import UIKit
import UniformTypeIdentifiers

// Local month helper to avoid target membership issues
extension Calendar {
    /// Returns an array of month anchor dates between the two dates (inclusive).
    /// Each returned date is normalized to the first day of its month using this calendar.
    func monthsBetween(start: Date, end: Date) -> [Date] {
        let cal = self
        let startMonth = cal.date(from: cal.dateComponents([.year, .month], from: min(start, end))) ?? min(start, end)
        let endMonth   = cal.date(from: cal.dateComponents([.year, .month], from: max(start, end))) ?? max(start, end)
        var months: [Date] = []
        var current = startMonth
        while current <= endMonth {
            months.append(current)
            guard let next = cal.date(byAdding: .month, value: 1, to: current) else { break }
            current = next
        }
        return months
    }
}

// MARK: - Enums local to Export UI (no conflicts with Settings)

/// The three unrelated jobs on the Export screen, one per segment.
private enum ExportTab: String, CaseIterable {
    case invoice = "Invoice"
    case agenda  = "Agenda"
    case data    = "Data"
}

enum ExportMode: String, CaseIterable {
    case singleMonth = "Month"
    case multiMonth  = "Months"
    case dateRange   = "Range"
}

// MARK: - Identifiable share payload

private struct SharePayload: Identifiable {
    let id = UUID()
    let items: [Any]
}

// MARK: - Export selection

/// Which export button was tapped, held while the not-done prompt is up.
private enum ExportAction {
    case csv(toFiles: Bool)
    case pdf(toFiles: Bool)
}

/// The lines in scope for an export, split by whether they will be billed.
/// A line is billable only when it is Done and not already on an invoice.
/// Every export path, the Stats and the Preview read from this one split, so
/// what the screen shows is what goes out.
private struct ExportSelection {
    var billable: [Entry] = []
    var skippedNotDone: [Entry] = []
    var skippedInvoiced: [Entry] = []

    var skippedCount: Int { skippedNotDone.count + skippedInvoiced.count }
}

/// Why a Preview line is under "Not included".
private enum SkipReason {
    case notDone
    case alreadyInvoiced
}

// MARK: - Small view used for service chips

private struct ServiceToggle: View {
    @Environment(\.appTheme) private var theme
    let title: String
    let isOn: Bool
    let tap: () -> Void

    var body: some View {
        Button(action: tap) {
            HStack {
                Text(title).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isOn ? theme.accent : theme.mutedText)
            }
            .foregroundStyle(isOn ? theme.primaryText : theme.secondaryText)
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isOn ? theme.accentLight : theme.divider.opacity(0.4))
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - View

struct ExportView: View {
    @Environment(\.modelContext) private var ctx
    @Environment(\.appTheme) private var theme

    @Query(sort: \Client.name) private var clients: [Client]
    @Query(sort: \Entry.serviceDate) private var allEntriesStored: [Entry]
    /// Filtered in Swift, not in the `@Query` predicate. A predicate here
    /// wedges the app — see the note on `Entry.workOnly(_:)`.
    private var allEntries: [Entry] { Entry.workOnly(allEntriesStored) }
    @Query(sort: \Invoice.createdAt) private var allInvoices: [Invoice]

    @Query private var profiles: [UserProfile]
    private var profile: UserProfile? { profiles.first }

    @State private var tab: ExportTab = .invoice
    @State private var selectedClient: Client?
    @State private var mode: ExportMode = .singleMonth

    @State private var monthStart: Date = Date()
    @State private var monthEnd: Date = Date()
    @State private var rangeStart: Date = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var rangeEnd: Date = Date()

    // Added states for backup feedback alert
    @State private var backupFeedbackMessage: String? = nil
    @State private var showBackupFeedback: Bool = false

    // ✅ Read/write user prefs (aligned with SettingsView keys/values)
    @AppStorage("export.useQuickBooksHeaders") private var useQuickBooksHeaders = false
    @AppStorage("export.includeNotes")         private var includeNotes = false
    @AppStorage("export.includeSubtasks")      private var includeSubtasks = false
    @AppStorage("agenda.defaultScope")         private var agendaScopeRaw: String  = "selectedClient" // "selectedClient" | "allClients"
    @AppStorage("agenda.defaultFormat")        private var agendaFormatRaw: String = "plain"          // "plain" | "markdown"
    @AppStorage("backup.folder.bookmark")      private var backupFolderBookmark: Data?
    @AppStorage("backup.lastRun")              private var lastBackupDate: Double = 0

    @State private var resolvedBackupFolderURL: URL? = nil

    @State private var sharePayload: SharePayload?

    /// Services unticked in the filter. An exclude list rather than an include
    /// list, so a service missing from `Constants.services` still exports
    /// instead of vanishing. Deliberately not persisted: a remembered exclusion
    /// could later hide a print job that does need billing.
    @State private var excludedServices = Set<String>()
    @State private var showServices = true
    @State private var showNotIncluded = false
    @State private var showFullAgenda = false

    /// An export waiting on the "these lines aren't Done" confirmation.
    @State private var pendingExport: ExportAction? = nil

    @State private var showImportPicker = false
    @State private var showCSVImportPicker = false
    @State private var importError: String?
    @State private var showImportError = false
    @State private var importInfo: String?
    @State private var showImportInfo = false

    @State private var showFolderPicker = false
    @State private var backupObserver: NSObjectProtocol? = nil

    // Save-to-Files document export
    @State private var exportFileURL: URL? = nil
    @State private var showDocumentExport = false
    /// Set just before a CSV export runs, so the finished file goes to the Files
    /// save dialog instead of the share sheet. The share sheet a CSV lands in
    /// offers AirDrop and Messages but no "Save to Files", which left the only
    /// route to disk as Copy-then-paste.
    @State private var csvToFiles = false


    private var headers: ExportHeaders { useQuickBooksHeaders ? .quickBooks : ExportHeaders() }

    private var invoicedEntryIDs: Set<PersistentIdentifier> {
        let all = allInvoices.flatMap { $0.entriesList }
        return Set(all.map { $0.persistentModelID })
    }

    private var lastBackupDisplay: String {
        let any = UserDefaults.standard.object(forKey: "backup.lastRun")
        let date: Date
        if let d = any as? Date { date = d }
        else if let t = any as? Double { date = Date(timeIntervalSince1970: t) }
        else { return "—" }
        let df = DateFormatter()
        df.dateStyle = .medium
        df.timeStyle = .short
        return df.string(from: date)
    }

    var body: some View {
        // Computed once per render: Summary, Preview and the export bar all read it.
        let sel = selection
        NavigationStack {
            Form {
                Section {
                    Picker("Export", selection: $tab) {
                        ForEach(ExportTab.allCases, id: \.self) { Text($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())

                switch tab {
                case .invoice: invoiceSections(sel)
                case .agenda:  agendaSections
                case .data:    dataSections
                }
            }
            .safeAreaInset(edge: .bottom) {
                if tab == .invoice { exportBar(sel) }
            }
            .navigationTitle("Export")
            .onAppear {
                InvoiceNumberManager.setInitialIfNeeded("2025-1001")
                if selectedClient.live == nil { selectedClient = clients.first }
                if monthEnd < monthStart { monthEnd = monthStart }
                showServices = !excludedServices.isEmpty

                // Resolve backup folder asynchronously to avoid blocking the main thread
                Task.detached(priority: .utility) {
                    await resolveBackupFolderIfNeededAsync()
                }

                backupObserver = NotificationCenter.default.addObserver(forName: .autoBackupDidFinish, object: nil, queue: .main) { note in
                    if let info = note.userInfo,
                       let msg = info["message"] as? String {
                        self.backupFeedbackMessage = msg
                        self.showBackupFeedback = true
                    }
                }
            }
            .onDisappear {
                if let observer = backupObserver {
                    NotificationCenter.default.removeObserver(observer)
                    backupObserver = nil
                }
            }
            .sheet(item: $sharePayload) { payload in
                ShareSheet(activityItems: payload.items).ignoresSafeArea()
            }
            .sheet(isPresented: $showDocumentExport) {
                if let url = exportFileURL {
                    DocumentExportPicker(url: url)
                }
            }
            .sheet(isPresented: $showImportPicker) {
                DocumentPicker { url in
                    do {
                        let report = try Backup.importJSONWithReport(ctx: ctx, url: url)
                        if report.hadLegacyStarred {
                            importInfo = "Imported \(report.importedEntries) entries. Note: This backup was created before starred support; starred items default to not starred."
                            showImportInfo = true
                        }
                    } catch {
                        importError = error.localizedDescription
                        showImportError = true
                    }
                }
            }
            .fileImporter(
                isPresented: $showCSVImportPicker,
                allowedContentTypes: [.commaSeparatedText, .text, .plainText, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    runCSVImport(url: url)
                case .failure(let error):
                    importError = "Could not open file: \(error.localizedDescription)"
                    showImportError = true
                }
            }
            .sheet(isPresented: $showFolderPicker) {
                FolderPickerView { url in
                    do {
                        // ✅ iOS: create a standard bookmark (no .withSecurityScope on iOS)
                        let bookmark = try url.bookmarkData(
                            options: .minimalBookmark,
                            includingResourceValuesForKeys: nil,
                            relativeTo: nil
                        )
                        self.backupFolderBookmark = bookmark

                        // Resolve immediately to verify and show name (no .withSecurityScope on iOS)
                        var isStale = false
                        if let resolved = try? URL(
                            resolvingBookmarkData: bookmark,
                            options: [],
                            relativeTo: nil,
                            bookmarkDataIsStale: &isStale
                        ) {
                            if isStale,
                               let refreshed = try? resolved.bookmarkData(options: .minimalBookmark,
                                                                           includingResourceValuesForKeys: nil,
                                                                           relativeTo: nil) {
                                self.backupFolderBookmark = refreshed
                            }

                            // Access scope briefly to verify (the URL is security-scoped by virtue of picker grant)
                            let ok = resolved.startAccessingSecurityScopedResource()
                            defer { if ok { resolved.stopAccessingSecurityScopedResource() } }

                            self.resolvedBackupFolderURL = resolved
                            self.importInfo = "Picked folder: \(resolved.lastPathComponent.isEmpty ? resolved.path : resolved.lastPathComponent)"
                            self.showImportInfo = true
                        } else {
                            self.resolvedBackupFolderURL = nil
                            self.importError = "Could not resolve the selected folder. Please try selecting it again."
                            self.showImportError = true
                        }
                    } catch {
                        self.importError = error.localizedDescription
                        self.showImportError = true
                    }
                    // Dismiss the sheet
                    self.showFolderPicker = false
                }
            }
            .alert(
                notDonePromptTitle,
                isPresented: Binding(
                    get: { pendingExport != nil },
                    set: { if !$0 { pendingExport = nil } }
                ),
                presenting: pendingExport
            ) { action in
                Button("Export without them") {
                    pendingExport = nil
                    runExport(action)
                }
                Button("Cancel", role: .cancel) { pendingExport = nil }
            } message: { _ in
                Text(notDonePromptMessage)
            }
            .alert("Import Failed", isPresented: $showImportError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importError ?? "Unknown error")
            }
            .alert("Import Complete", isPresented: $showImportInfo) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(importInfo ?? "Import completed.")
            }
            .alert("Backup", isPresented: $showBackupFeedback) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(backupFeedbackMessage ?? "Backup completed.")
            }
        }
    }

    // MARK: - Invoice tab
    // In the order the job is done: who, when, which services, what that comes
    // to, then the lines themselves. The actions live in the bar under the form.

    @ViewBuilder
    private func invoiceSections(_ sel: ExportSelection) -> some View {
        Section("Client") {
            clientPicker
        }

        Section("Period") {
            Picker("Period", selection: $mode) {
                ForEach(ExportMode.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            switch mode {
            case .singleMonth:
                DatePicker("Month", selection: $monthStart, displayedComponents: .date)
            case .multiMonth:
                DatePicker("From", selection: $monthStart, displayedComponents: .date)
                DatePicker("To", selection: $monthEnd, displayedComponents: .date)
            case .dateRange:
                DatePicker("Start", selection: $rangeStart, displayedComponents: .date)
                DatePicker("End", selection: $rangeEnd, displayedComponents: .date)
            }
        }

        serviceFilterSection

        Section {
            Toggle("QuickBooks CSV format", isOn: $useQuickBooksHeaders)
        } header: {
            Text("Format")
        } footer: {
            Text("PDF invoices are the same either way.")
        }

        Section("Summary") {
            summaryRow(sel.billable)
        }

        // Preview: exactly what will export, then what's left out and why
        previewSection(sel)
    }

    private var clientPicker: some View {
        Picker("Client", selection: $selectedClient) {
            ForEach(clients, id: \.persistentModelID) { c in
                Text(c.name).tag(Optional(c))
            }
        }
    }

    private var serviceFilterSection: some View {
        Section {
            DisclosureGroup(isExpanded: $showServices) {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(Constants.services, id: \.self) { svc in
                        ServiceToggle(title: svc, isOn: !excludedServices.contains(svc)) {
                            if excludedServices.contains(svc) { excludedServices.remove(svc) }
                            else { excludedServices.insert(svc) }
                        }
                    }
                }
                if !excludedServices.isEmpty {
                    Button("Check all") { excludedServices.removeAll() }
                        .foregroundStyle(theme.secondaryText).padding(.top, 6)
                }
            } label: {
                HStack {
                    Text(excludedServices.isEmpty ? "All services" : "Some services")
                    Spacer()
                    if !excludedServices.isEmpty {
                        Text("\(excludedServices.count) excluded")
                            .font(.caption).foregroundStyle(theme.secondaryText)
                    }
                }
            }
        } header: {
            Text("Services")
        } footer: {
            Text("Untick a service to leave it out. Services not on your list still export.")
        }
    }

    private func summaryRow(_ entries: [Entry]) -> some View {
        let totalHours = entries.reduce(0.0) { $0 + $1.hours }
        let totalAmount = entries.reduce(0.0) { $0 + $1.billableAmount }
        return HStack(alignment: .firstTextBaseline) {
            summaryFigure("Lines") { Text("\(entries.count)") }
            summaryFigure("Hours") { Text(totalHours, format: .number.precision(.fractionLength(2))) }
            summaryFigure("Amount") { Text(totalAmount, format: .currency(code: currencyCode)) }
        }
        .foregroundStyle(entries.isEmpty ? theme.mutedText : theme.primaryText)
    }

    private func summaryFigure<V: View>(_ title: String, @ViewBuilder value: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundStyle(theme.secondaryText)
            value()
                .font(.title3.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var currencyCode: String { Locale.current.currency?.identifier ?? "USD" }

    /// Pinned under the invoice form so the total and the action stay in view
    /// however long the Preview gets.
    private func exportBar(_ sel: ExportSelection) -> some View {
        let nothingToBill = sel.billable.isEmpty || selectedClient.live == nil
        let total = sel.billable.reduce(0.0) { $0 + $1.billableAmount }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if nothingToBill {
                    Text("Nothing to invoice")
                        .font(.subheadline)
                        .foregroundStyle(theme.secondaryText)
                } else {
                    Text(total, format: .currency(code: currencyCode))
                        .font(.headline)
                        .monospacedDigit()
                        .foregroundStyle(theme.primaryText)
                    Text(sel.billable.count == 1 ? "1 line" : "\(sel.billable.count) lines")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                }
            }
            Spacer()
            Menu {
                Section(useQuickBooksHeaders ? "QuickBooks CSV" : "CSV") {
                    Button {
                        requestExport(.csv(toFiles: false))
                    } label: {
                        Label(useQuickBooksHeaders ? "Export QuickBooks CSV" : "Export CSV",
                              systemImage: "tablecells")
                    }
                    Button {
                        requestExport(.csv(toFiles: true))
                    } label: {
                        Label(useQuickBooksHeaders ? "Save QuickBooks CSV to Files" : "Save CSV to Files",
                              systemImage: "folder")
                    }
                }
                Section("PDF") {
                    Button {
                        requestExport(.pdf(toFiles: false))
                    } label: {
                        Label("Share PDF Invoice", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        requestExport(.pdf(toFiles: true))
                    } label: {
                        Label("Save PDF to Files", systemImage: "folder")
                    }
                }
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
                    .font(.headline)
                    .foregroundStyle(theme.buttonText)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(
                        Capsule().fill(nothingToBill ? theme.mutedText : theme.accent)
                    )
            }
            .disabled(nothingToBill)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(theme.cardBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(theme.divider).frame(height: 1)
        }
    }

    // MARK: - Agenda tab

    @ViewBuilder
    private var agendaSections: some View {
        let needsClient = agendaScopeRaw == "selectedClient"
        Section {
            Picker("Scope", selection: $agendaScopeRaw) {
                Text("Selected Client").tag("selectedClient")
                Text("All Clients").tag("allClients")
            }
            if needsClient { clientPicker }
            Picker("Format", selection: $agendaFormatRaw) {
                Text("Plain Text").tag("plain")
                Text("Markdown").tag("markdown")
            }
            Toggle("Include completed subtasks", isOn: $includeSubtasks)
        } header: {
            Text("Agenda")
        } footer: {
            Text("Includes To Do, In Progress, and the last 20 Done items.")
        }

        if !excludedServices.isEmpty {
            Section {
                Label(
                    "\(excludedServices.count) service\(excludedServices.count == 1 ? "" : "s") excluded from Done items (set on the Invoice tab)",
                    systemImage: "line.3.horizontal.decrease.circle"
                )
                .font(.subheadline)
                .foregroundStyle(theme.secondaryText)
            }
        }

        Section {
            Button {
                exportAgenda()
            } label: {
                Label("Export Agenda", systemImage: "list.bullet.rectangle.portrait")
            }
            .disabled(needsClient && selectedClient.live == nil)

            Button {
                copyAgendaToClipboard()
            } label: {
                Label("Copy Agenda", systemImage: "doc.on.clipboard")
            }
            .disabled(needsClient && selectedClient.live == nil)
        }

        agendaPreviewSection
    }

    /// Lines shown before "Show all" — an all-clients agenda runs long.
    private let agendaPreviewLineLimit = 30

    @ViewBuilder
    private var agendaPreviewSection: some View {
        Section {
            if let text = currentAgendaText(), !text.isEmpty {
                let lineCount = text.split(separator: "\n", omittingEmptySubsequences: false).count
                let truncated = !showFullAgenda && lineCount > agendaPreviewLineLimit
                Text(truncated
                     ? text.split(separator: "\n", omittingEmptySubsequences: false)
                        .prefix(agendaPreviewLineLimit).joined(separator: "\n")
                     : text)
                    .font(.callout.monospaced())
                    .foregroundStyle(theme.primaryText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                if lineCount > agendaPreviewLineLimit {
                    Button(showFullAgenda ? "Show less" : "Show all \(lineCount) lines") {
                        showFullAgenda.toggle()
                    }
                    .foregroundStyle(theme.accent)
                }
            } else {
                Text(agendaScopeRaw == "selectedClient" && selectedClient.live == nil
                     ? "Pick a client to see the agenda."
                     : "No open or recent work to list.")
                    .foregroundStyle(theme.secondaryText)
            }
        } header: {
            Text("Preview")
        } footer: {
            Text("Exactly what Export and Copy will produce.")
        }
    }

    // MARK: - Data tab

    @ViewBuilder
    private var dataSections: some View {
        // Import Historical CSV
        Section {
            Button {
                showCSVImportPicker = true
            } label: {
                Label("Import QuickBooks CSV", systemImage: "arrow.down.doc")
            }
        } header: {
            Text("Import")
        } footer: {
            Text("Import historical entries from a QuickBooks-format CSV. Entries are created as Done and linked to invoice records. Duplicates are skipped.")
        }

        // Backup / Restore
        Section("Backup / Restore") {
            Button {
                if let url = try? Backup.exportJSON(ctx: ctx) {
                    sharePayload = SharePayload(items: [url])
                }
            } label: {
                Label("Export Backup (JSON)", systemImage: "arrow.up.doc")
            }

            Button {
                DispatchQueue.main.async { showImportPicker = true }
            } label: {
                Label("Import Backup (JSON)", systemImage: "arrow.down.doc")
            }
        }

        Section("Auto-Backup") {
            HStack {
                Text("Last Auto-Backup")
                Spacer()
                Text(lastBackupDisplay).foregroundStyle(theme.secondaryText)
            }
            Button {
                AutoBackup.perform(ctx: ctx)
            } label: {
                Label("Back Up Now", systemImage: "arrow.triangle.2.circlepath")
            }

            HStack {
                Text("Chosen Folder")
                Spacer()
                Text(resolvedBackupFolderURL?.lastPathComponent ?? "None").foregroundStyle(theme.secondaryText)
            }

            Button {
                pickBackupFolder()
            } label: {
                Label("Choose Backup Folder…", systemImage: "folder.badge.plus")
            }

            if let folder = resolvedBackupFolderURL {
                HStack {
                    Image(systemName: "folder")
                    Text(folder.lastPathComponent.isEmpty ? folder.path : folder.lastPathComponent)
                    Spacer()
                    Button("Clear") {
                        backupFolderBookmark = nil
                        resolvedBackupFolderURL = nil
                    }
                    .buttonStyle(.borderless)
                }
                Button {
                    writeTestBackupToChosenFolder()
                } label: {
                    Label("Save Test Backup to Chosen Folder", systemImage: "tray.and.arrow.down")
                }
            }
        }
    }

    // MARK: - CSV Import

    private func runCSVImport(url: URL) {
        do {
            let result = try CSVImporter.importQuickBooksCSV(url: url, ctx: ctx)
            var msg = "Imported \(result.entriesCreated) entries"
            if result.invoicesCreated > 0 { msg += ", \(result.invoicesCreated) invoices" }
            if result.clientsCreated > 0 { msg += ", \(result.clientsCreated) new clients" }
            if result.skipped > 0 { msg += " (\(result.skipped) skipped)" }
            msg += "."
            if result.unreadableDates > 0 {
                msg += " \(result.unreadableDates) row\(result.unreadableDates == 1 ? " had a date" : "s had dates") that couldn't be read."
            }
            importInfo = msg
            showImportInfo = true
        } catch {
            importError = "Import failed: \(error.localizedDescription)"
            showImportError = true
        }
    }

    // MARK: - Current selection helpers

    /// Client + billing date + service filter. Not everything here bills; see `selection`.
    private var inScopeEntries: [Entry] {
        switch mode {
        case .singleMonth: return entriesForSingleMonth
        case .multiMonth:  return entriesForMultiMonth
        case .dateRange:   return entriesForRange
        }
    }

    /// The one billable list. A line already on an invoice is reported as
    /// already invoiced whatever its status, since it needs no warning.
    private var selection: ExportSelection {
        let invoiced = invoicedEntryIDs
        var sel = ExportSelection()
        for e in inScopeEntries {
            if invoiced.contains(e.persistentModelID) {
                sel.skippedInvoiced.append(e)
            } else if e.status != .done {
                sel.skippedNotDone.append(e)
            } else {
                sel.billable.append(e)
            }
        }
        return sel
    }

    /// Leaves out only what was explicitly unticked, so a service that isn't
    /// in `Constants.services` (older codes, a customized list) still exports.
    private func applyingServiceFilter(_ entries: [Entry]) -> [Entry] {
        guard !excludedServices.isEmpty else { return entries }
        return entries.filter { !excludedServices.contains($0.service) }
    }

    /// "May 2026", "May 2026 – July 2026", or "2026-05-01 to 2026-05-31".
    private var scopeLabel: String {
        switch mode {
        case .singleMonth:
            return monthStart.yearMonthLabel
        case .multiMonth:
            let a = min(monthStart, monthEnd).yearMonthLabel
            let b = max(monthStart, monthEnd).yearMonthLabel
            return a == b ? a : "\(a) – \(b)"
        case .dateRange:
            return "\(min(rangeStart, rangeEnd).yearMonthDay) to \(max(rangeStart, rangeEnd).yearMonthDay)"
        }
    }

    // MARK: - Export dispatch

    /// Asks first when not-done lines would be left out; otherwise runs straight away.
    private func requestExport(_ action: ExportAction) {
        if selection.skippedNotDone.isEmpty {
            runExport(action)
        } else {
            pendingExport = action
        }
    }

    private func runExport(_ action: ExportAction) {
        switch action {
        case .csv(let toFiles):
            csvToFiles = toFiles
            switch mode {
            case .singleMonth: exportSingleMonth()
            case .multiMonth:  exportMultiMonth()
            case .dateRange:   exportRange()
            }
        case .pdf(let toFiles):
            exportPDFInvoice(saveToFiles: toFiles)
        }
    }

    private var notDonePromptTitle: String {
        let n = selection.skippedNotDone.count
        let lines = n == 1 ? "1 line" : "\(n) lines"
        let verb = n == 1 ? "isn't" : "aren't"
        return "\(lines) dated \(scopeLabel) \(verb) marked Done and won't be invoiced"
    }

    private var notDonePromptMessage: String {
        selection.skippedNotDone.map { e in
            let desc = e.detail.isEmpty ? "No description" : e.detail.replacingOccurrences(of: "\n", with: " ")
            let date = e.serviceDate.formatted(.dateTime.month(.defaultDigits).day())
            return "• \(desc) — \(date), \(e.status.displayLabel)"
        }
        .joined(separator: "\n")
    }

    private var entriesForSingleMonth: [Entry] {
        guard let c = selectedClient.live else { return [] }
        let range = monthStart.bdStartOfMonth ... monthStart.bdEndOfMonth
        let base = allEntries.filter { $0.client?.persistentModelID == c.persistentModelID && range.contains($0.billingDate) }
        return applyingServiceFilter(base)
    }

    private var entriesForMultiMonth: [Entry] {
        guard let c = selectedClient.live else { return [] }
        let start = min(monthStart.bdStartOfMonth, monthEnd.bdStartOfMonth)
        let end   = max(monthStart.bdEndOfMonth, monthEnd.bdEndOfMonth)
        let base = allEntries.filter { $0.client?.persistentModelID == c.persistentModelID && $0.billingDate >= start && $0.billingDate <= end }
        return applyingServiceFilter(base)
    }

    private var entriesForRange: [Entry] {
        guard let c = selectedClient.live else { return [] }
        let start = min(rangeStart, rangeEnd)
        let end   = max(rangeStart, rangeEnd)
        let base = allEntries.filter { $0.client?.persistentModelID == c.persistentModelID && $0.billingDate >= start && $0.billingDate <= end }
        return applyingServiceFilter(base)
    }

    /// Hands finished CSVs to the Files picker when "Save to Files" was tapped,
    /// and to the share sheet otherwise. The Files picker exports one document,
    /// so a multi-month run (one CSV per month) always uses the share sheet.
    private func deliverCSV(_ urls: [URL]) {
        if csvToFiles, urls.count == 1 {
            exportFileURL = urls[0]
            showDocumentExport = true
        } else {
            sharePayload = SharePayload(items: urls)
        }
        csvToFiles = false
    }

    // MARK: - CSV Exports (also create Invoice records) + include notes

    private func exportSingleMonth() {
        guard let c = selectedClient.live else { return }
        // Only Done lines not already on an invoice; the record attaches only these.
        let entries = selection.billable

        withNotesTemporarilyAppended(to: includeNotes ? entries : []) {
            if useQuickBooksHeaders {
                // Take the number here rather than letting the exporter take it
                // silently: it is spent either way, and the record has to keep it
                // or the app's invoice list disagrees with the CSV that went out.
                let invNo = InvoiceNumberManager.nextAndAdvance()
                let url = CSVExporter.exportQuickBooksSingleInvoice(entries: entries, client: c, terms: "Due on receipt", invoiceDate: Date(), forceInvoiceNo: invNo)
                deliverCSV([url])

                let title = uniqueInvoiceTitle(base: "\(monthStart.yearMonthLabel) Invoice", for: c)
                let inv = Invoice(title: title, number: invNo, client: c)
                // ctx.insert first: wiring a relationship on a model that is not in the
                // context yet trips a SwiftData assertion (see ExportView crash 9/25).
                ctx.insert(inv)
                inv.entriesList.append(contentsOf: entries)
                try? ctx.save()
            } else {
                let name = "\(c.name)_\(monthStart.yearMonthLabel)"
                let url = CSVExporter.export(entries: entries, fileName: name, headers: headers)
                deliverCSV([url])

                let title = uniqueInvoiceTitle(base: "\(monthStart.yearMonthLabel) Invoice", for: c)
                let inv = Invoice(title: title, number: nil, client: c)
                // ctx.insert first: wiring a relationship on a model that is not in the
                // context yet trips a SwiftData assertion (see ExportView crash 9/25).
                ctx.insert(inv)
                inv.entriesList.append(contentsOf: entries)
                try? ctx.save()
            }
        }
    }

    private func exportMultiMonth() {
        guard let c = selectedClient.live else { return }
        // Only Done lines not already on an invoice; the record attaches only these.
        let entries = selection.billable

        withNotesTemporarilyAppended(to: includeNotes ? entries : []) {
            if useQuickBooksHeaders {
                let cal = Calendar(identifier: .gregorian)
                let groups = Dictionary(grouping: entries) { (e: Entry) -> Date in
                    let comps = cal.dateComponents([.year, .month], from: e.billingDate)
                    return cal.date(from: comps) ?? e.billingDate
                }
                let months = groups.keys.sorted()
                var urls: [URL] = []
                for m in months {
                    let monthEntries = (groups[m] ?? []).sorted { $0.billingDate < $1.billingDate }
                    let invNo = InvoiceNumberManager.nextAndAdvance()
                    let url = CSVExporter.exportQuickBooksSingleInvoice(entries: monthEntries, client: c, terms: "Due on receipt", invoiceDate: Date(), forceInvoiceNo: invNo)
                    urls.append(url)

                    let title = uniqueInvoiceTitle(base: "\(m.yearMonthLabel) Invoice", for: c)
                    let inv = Invoice(title: title, number: invNo, client: c)
                    // ctx.insert first: wiring a relationship on a model that is not in the
                    // context yet trips a SwiftData assertion (see ExportView crash 9/25).
                    ctx.insert(inv)
                    inv.entriesList.append(contentsOf: monthEntries)
                }
                try? ctx.save()
                deliverCSV(urls)
            } else {
                let months = Calendar.current.monthsBetween(start: monthStart, end: monthEnd)
                var urls: [URL] = []
                for m in months {
                    let start = m.bdStartOfMonth, end = m.bdEndOfMonth
                    let monthEntries = entries.filter { $0.billingDate >= start && $0.billingDate <= end }
                    // A month with nothing billable gets no CSV and no empty invoice record.
                    guard !monthEntries.isEmpty else { continue }
                    let name = "\(c.name)_\(m.yearMonthLabel)"
                    let url = CSVExporter.export(entries: monthEntries, fileName: name, headers: headers)
                    urls.append(url)

                    let title = uniqueInvoiceTitle(base: "\(m.yearMonthLabel) Invoice", for: c)
                    let inv = Invoice(title: title, number: nil, client: c)
                    // ctx.insert first: wiring a relationship on a model that is not in the
                    // context yet trips a SwiftData assertion (see ExportView crash 9/25).
                    ctx.insert(inv)
                    inv.entriesList.append(contentsOf: monthEntries)
                }
                try? ctx.save()
                deliverCSV(urls)
            }
        }
    }

    private func exportRange() {
        guard let c = selectedClient.live else { return }
        // Only Done lines not already on an invoice; the record attaches only these.
        let entries = selection.billable

        withNotesTemporarilyAppended(to: includeNotes ? entries : []) {
            if useQuickBooksHeaders {
                let invNo = InvoiceNumberManager.nextAndAdvance()
                let url = CSVExporter.exportQuickBooksSingleInvoice(entries: entries, client: c, terms: "Due on receipt", invoiceDate: Date(), forceInvoiceNo: invNo)
                deliverCSV([url])

                let base = "\(min(rangeStart, rangeEnd).yearMonthDay) to \(max(rangeStart, rangeEnd).yearMonthDay) Invoice"
                let title = uniqueInvoiceTitle(base: base, for: c)
                let inv = Invoice(title: title, number: invNo, client: c)
                // ctx.insert first: wiring a relationship on a model that is not in the
                // context yet trips a SwiftData assertion (see ExportView crash 9/25).
                ctx.insert(inv)
                inv.entriesList.append(contentsOf: entries)
                try? ctx.save()
            } else {
                let start = min(rangeStart, rangeEnd).yearMonthDay
                let end   = max(rangeStart, rangeEnd).yearMonthDay
                let name = "\(c.name)_\(start)_to_\(end)"
                let url = CSVExporter.export(entries: entries, fileName: name, headers: headers)
                deliverCSV([url])

                let title = uniqueInvoiceTitle(base: "\(start) to \(end) Invoice", for: c)
                let inv = Invoice(title: title, number: nil, client: c)
                // ctx.insert first: wiring a relationship on a model that is not in the
                // context yet trips a SwiftData assertion (see ExportView crash 9/25).
                ctx.insert(inv)
                inv.entriesList.append(contentsOf: entries)
                try? ctx.save()
            }
        }
    }

    // MARK: - PDF Invoice Export

    private func exportPDFInvoice(saveToFiles: Bool) {
        guard let c = selectedClient.live else { return }
        let entries = selection.billable
        guard !entries.isEmpty else { return }

        // Create an Invoice record
        let baseName: String
        switch mode {
        case .singleMonth: baseName = "\(monthStart.yearMonthLabel) Invoice"
        case .multiMonth:  baseName = "\(monthStart.yearMonthLabel)-\(monthEnd.yearMonthLabel) Invoice"
        case .dateRange:
            let start = min(rangeStart, rangeEnd).yearMonthDay
            let end   = max(rangeStart, rangeEnd).yearMonthDay
            baseName = "\(start) to \(end) Invoice"
        }

        let title = uniqueInvoiceTitle(base: baseName, for: c)
        let invNo = InvoiceNumberManager.nextAndAdvance()

        let inv = Invoice(title: title, number: invNo, client: c)
        // ctx.insert first: wiring a relationship on a model that is not in the
        // context yet trips a SwiftData assertion (see ExportView crash 9/25).
        ctx.insert(inv)
        inv.entriesList.append(contentsOf: entries)
        try? ctx.save()

        // Generate PDF
        let pdfURL = InvoicePDFRenderer.render(
            invoice: inv,
            profile: profile,
            terms: "Due on receipt"
        )

        if saveToFiles {
            exportFileURL = pdfURL
            showDocumentExport = true
        } else {
            sharePayload = SharePayload(items: [pdfURL])
        }
    }

    /// Temporarily appends notes to `detail` for export, then restores originals (no save).
    private func withNotesTemporarilyAppended(to entries: [Entry], run: () -> Void) {
        guard !entries.isEmpty else { run(); return }
        let originals = entries.map { ($0, $0.detail) }
        for e in entries {
            guard includeNotes, !e.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let note = e.notes.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            e.detail = e.detail.isEmpty ? "Notes: \(note)" : "\(e.detail) — Notes: \(note)"
        }
        run()
        // restore
        for (e, d) in originals { e.detail = d }
    }

    // MARK: - Preview (exactly what exports)

    @ViewBuilder
    private func previewSection(_ sel: ExportSelection) -> some View {
        Section {
            if sel.billable.isEmpty {
                Text(selectedClient.live == nil ? "Pick a client to see what will be invoiced." : "Nothing will be invoiced.")
                    .foregroundStyle(theme.secondaryText)
            } else {
                ForEach(sel.billable, id: \.persistentModelID) { e in
                    previewRow(e, skipped: nil)
                }
            }

            if sel.skippedCount > 0 {
                DisclosureGroup(isExpanded: $showNotIncluded) {
                    ForEach(sel.skippedNotDone, id: \.persistentModelID) { e in
                        previewRow(e, skipped: .notDone)
                    }
                    ForEach(sel.skippedInvoiced, id: \.persistentModelID) { e in
                        previewRow(e, skipped: .alreadyInvoiced)
                    }
                } label: {
                    HStack {
                        Text("Not included")
                        Spacer()
                        Text(notIncludedSummary(sel))
                            .font(.caption).foregroundStyle(theme.secondaryText)
                    }
                }
            }
        } header: {
            Text("Preview")
        } footer: {
            Text("Only lines marked Done and not already on an invoice are exported.")
        }
    }

    private func notIncludedSummary(_ sel: ExportSelection) -> String {
        var parts: [String] = []
        if !sel.skippedNotDone.isEmpty { parts.append("\(sel.skippedNotDone.count) not done") }
        if !sel.skippedInvoiced.isEmpty { parts.append("\(sel.skippedInvoiced.count) already invoiced") }
        return parts.joined(separator: ", ")
    }

    /// `skipped` is nil for a billable line, or why the line was left out.
    /// Leads with the description, which is the invoice line the client sees.
    /// The client is the one picked above, so it isn't repeated per row.
    private func previewRow(_ e: Entry, skipped: SkipReason?) -> some View {
        NavigationLink { EditEntryView(entry: e) } label: {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        if skipped == .alreadyInvoiced {
                            Image(systemName: "circle.fill")
                                .font(.system(size: 6))
                                .foregroundStyle(theme.success)
                                .accessibilityLabel("Invoiced")
                        }
                        Text(e.detail.isEmpty ? "No description" : e.detail)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(e.detail.isEmpty ? theme.mutedText : theme.primaryText)
                            .lineLimit(2)
                    }
                    Text("\(e.service) · \(e.billingDate.formatted(.dateTime.month(.abbreviated).day()))")
                        .font(.caption)
                        .foregroundStyle(theme.secondaryText)
                    switch skipped {
                    case .notDone:
                        Text("Not done · \(e.status.displayLabel)")
                            .font(.caption)
                            .foregroundStyle(statusColor(e.status))
                    case .alreadyInvoiced:
                        Text("Already invoiced")
                            .font(.caption)
                            .foregroundStyle(theme.secondaryText)
                    case nil:
                        EmptyView()
                    }
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(e.billableAmount, format: .currency(code: currencyCode))
                        .monospacedDigit()
                        .foregroundStyle(skipped == nil ? theme.primaryText : theme.mutedText)
                    Text("\(e.hours, specifier: "%.2f")h")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(theme.secondaryText)
                }
            }
        }
    }

    // MARK: - Agenda export (includes notes when toggle is on)

    /// The agenda exactly as Export and Copy produce it. Nil when the scope is
    /// one client and none is picked.
    private func currentAgendaText() -> String? {
        let format = agendaFormatRaw // "plain" | "markdown"
        if agendaScopeRaw == "selectedClient" {
            guard let c = selectedClient.live else { return nil }
            return agendaText(for: c, format: format)
        }
        // allClients
        let sorted = clients.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        var blocks: [String] = []
        for c in sorted {
            let (todos, inProg, done) = agendaLists(for: c)
            if todos.isEmpty && inProg.isEmpty && done.isEmpty { continue }
            blocks.append(agendaText(for: c, format: format))
        }
        return blocks.joined(separator: "\n\n")
    }

    private func exportAgenda() {
        guard let text = currentAgendaText() else { return }
        let ext = (agendaFormatRaw == "markdown") ? "md" : "txt"
        let name: String
        if agendaScopeRaw == "selectedClient", let c = selectedClient.live {
            name = "\(safeFilename(c.name))_Agenda.\(ext)"
        } else {
            name = "Agenda.\(ext)"
        }
        let url = writeText(text, suggestedName: name)
        sharePayload = SharePayload(items: [url])
    }

    private func copyAgendaToClipboard() {
        guard let text = currentAgendaText(), !text.isEmpty else { return }
        UIPasteboard.general.string = text
    }

    private func agendaText(for client: Client, format: String) -> String {
        let (todos, inProg, done) = agendaLists(for: client)
        let todoTitle = "TO DO"
        let progTitle = "IN PROGRESS"
        let doneTitle = "DONE (Last 20)"
        let today = DateFormatter.localizedString(from: Date(), dateStyle: .medium, timeStyle: .none)

        switch format {
        case "markdown":
            var lines: [String] = []
            lines.append("# \(client.name) — Agenda")
            lines.append("_\(today)_")
            lines.append("")
            lines.append("## \(todoTitle)")
            lines.append(contentsOf: markdownList(from: todos))
            lines.append("")
            lines.append("## \(progTitle)")
            lines.append(contentsOf: markdownList(from: inProg))
            lines.append("")
            lines.append("## \(doneTitle)")
            lines.append(contentsOf: markdownList(from: done))
            return lines.joined(separator: "\n")

        default: // "plain"
            var lines: [String] = []
            lines.append("\(client.name) — Agenda")
            lines.append("_\(today)_")
            lines.append("")
            lines.append("\(todoTitle):")
            lines.append(contentsOf: plainList(from: todos))
            lines.append("")
            lines.append("\(progTitle):")
            lines.append(contentsOf: plainList(from: inProg))
            lines.append("")
            lines.append("\(doneTitle):")
            lines.append(contentsOf: plainList(from: done))
            return lines.joined(separator: "\n")
        }
    }

    private func plainList(from entries: [Entry]) -> [String] {
        if entries.isEmpty { return ["• (none)"] }
        return entries.map { bulletLine(for: $0) }
    }

    private func markdownList(from entries: [Entry]) -> [String] {
        if entries.isEmpty { return ["- _(none)_"] }
        return entries.map { "- \(markdownLine(for: $0))" }
    }

    private func bulletLine(for e: Entry) -> String {
        let svc  = e.service.isEmpty ? "—" : e.service
        let desc = e.detail.isEmpty ? "No description" : e.detail.replacingOccurrences(of: "\n", with: " ")
        var line = "• \(svc) — \(desc)"
        if includeNotes, !e.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let note = e.notes.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            line += " — \(note)"
        }
        if includeSubtasks {
            let completed = e.subtasksList.filter { $0.isDone }
            if !completed.isEmpty {
                let bullets = completed.map { "  ✓ \($0.title)" }.joined(separator: "\n")
                line += "\n" + bullets
            }
        }
        return line
    }

    private func markdownLine(for e: Entry) -> String {
        let svc  = e.service.isEmpty ? "—" : e.service
        let desc = e.detail.isEmpty ? "No description" : e.detail.replacingOccurrences(of: "\n", with: " ")
        var line = "**\(svc)** — \(desc)"
        if includeNotes, !e.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let note = e.notes.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            line += " — \(note)"
        }
        if includeSubtasks {
            let completed = e.subtasksList.filter { $0.isDone }
            if !completed.isEmpty {
                let bullets = completed.map { "  - ~~\($0.title)~~" }.joined(separator: "\n")
                line += "\n" + bullets
            }
        }
        return line
    }

    /// (To Do, In Progress, Done-last-20). Done respects service filter and ignores date scope.
    private func agendaLists(for client: Client) -> (todos: [Entry], inProg: [Entry], done: [Entry]) {
        let clientEntries = allEntries.filter { $0.client?.persistentModelID == client.persistentModelID }
        let filtered = applyingServiceFilter(clientEntries)

        let sortedActive = filtered.sorted {
            if $0.service.caseInsensitiveCompare($1.service) == .orderedSame {
                if $0.detail.caseInsensitiveCompare($1.detail) == .orderedSame {
                    return $0.serviceDate < $1.serviceDate
                }
                return $0.detail.localizedCaseInsensitiveCompare($1.detail) == .orderedAscending
            }
            return $0.service.localizedCaseInsensitiveCompare($1.service) == .orderedAscending
        }

        var todos: [Entry] = []
        var inProg: [Entry] = []
        for e in sortedActive {
            switch e.status {
            case .done: break
            case .inProgress: inProg.append(e)
            case .todo: todos.append(e)
            }
        }

        let doneAll = filtered.filter { $0.status == .done }
        let doneSorted = doneAll.sorted {
            let d0 = $0.completedAt ?? $0.serviceDate
            let d1 = $1.completedAt ?? $1.serviceDate
            return d0 > d1
        }
        let doneTop20 = Array(doneSorted.prefix(20))

        return (todos, inProg, doneTop20)
    }

    @discardableResult
    private func writeText(_ text: String, suggestedName: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(suggestedName)
        try? text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func safeFilename(_ s: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        return s.components(separatedBy: bad).joined(separator: "_")
    }
    
    private func pickBackupFolder() {
        // Ensure JSON import sheet is not presented
        showImportPicker = false
        DispatchQueue.main.async {
            showFolderPicker = true
        }
    }

    // ✅ Resolve stored bookmark asynchronously (no .withSecurityScope on iOS)
    @MainActor
    private func resolveBackupFolderIfNeededAsync() async {
        guard let data = backupFolderBookmark else {
            resolvedBackupFolderURL = nil
            return
        }

        // Perform potentially blocking iCloud operations off the main thread
        let result: (url: URL?, refreshedBookmark: Data?) = await Task.detached(priority: .utility) {
            var isStale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) else {
                return (nil, nil)
            }
            var refreshedBookmark: Data? = nil
            if isStale {
                refreshedBookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            }
            return (url, refreshedBookmark)
        }.value

        // Update UI state on main thread
        if let refreshed = result.refreshedBookmark {
            backupFolderBookmark = refreshed
        }
        resolvedBackupFolderURL = result.url
    }

    // Synchronous version kept for internal use where already on background thread
    private func resolveBackupFolderIfNeeded() {
        guard let data = backupFolderBookmark else { resolvedBackupFolderURL = nil; return }
        var isStale = false
        if let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &isStale) {
            if isStale,
               let refreshed = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
                backupFolderBookmark = refreshed
            }
            resolvedBackupFolderURL = url
        } else {
            resolvedBackupFolderURL = nil
        }
    }

    // ✅ Hydrate iCloud folders and coordinate writes (async to avoid blocking main thread)
    private func writeTestBackupToChosenFolder() {
        guard let folderURL = resolvedBackupFolderURL else { return }
        guard let data = try? Backup.makeJSONData(ctx: ctx) else { return }

        // Dispatch potentially blocking iCloud/file coordinator operations to background
        DispatchQueue.global(qos: .userInitiated).async {
            // Begin security scope (the URL retains the file provider security scope from the picker)
            let started = folderURL.startAccessingSecurityScopedResource()
            defer { if started { folderURL.stopAccessingSecurityScopedResource() } }

            do {
                // If the picked folder is in iCloud Drive, nudge hydration
                try ensureUbiquitousFolderReady(folderURL)

                let name = Backup.defaultBackupName() + ".json"
                let dest = folderURL.appendingPathComponent(name)

                // Coordinate write (safer with iCloud & file providers)
                let coordinator = NSFileCoordinator()
                var tempError: NSError?
                var writeError: Error?

                coordinator.coordinate(writingItemAt: dest, options: [], error: &tempError) { url in
                    do {
                        try data.write(to: url, options: .atomic)
                    } catch {
                        // Capture write error locally to avoid overlapping access on tempError
                        writeError = error
                    }
                }

                // Check for coordination or write errors
                if let err = tempError { throw err }
                if let err = writeError { throw err }

                let savedName = dest.lastPathComponent
                DispatchQueue.main.async {
                    self.importInfo = "Saved backup to: \(savedName)"
                    self.showImportInfo = true
                }
            } catch {
                let errorMessage = error.localizedDescription
                DispatchQueue.main.async {
                    self.importError = errorMessage
                    self.showImportError = true
                }
            }
        }
    }

    private func ensureUbiquitousFolderReady(_ url: URL) throws {
        if (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true {
            // Kick off a download if needed; the coordinated write will wait if necessary
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
    }

    private func uniqueInvoiceTitle(base: String, for client: Client) -> String {
        let baseTrim = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let fetched: [Invoice] = (try? ctx.fetch(FetchDescriptor<Invoice>())) ?? []
        let clientInvoices = fetched.filter { $0.client?.persistentModelID == client.persistentModelID }
        let count = clientInvoices.filter { $0.title.hasPrefix(baseTrim) }.count
        return count == 0 ? baseTrim : "\(baseTrim) \(count + 1)"
    }
} // 👈 END of ExportView

// MARK: - Folder Picker (file-scope)
private struct FolderPickerView: UIViewControllerRepresentable {
    typealias UIViewControllerType = UIDocumentPickerViewController
    let onPick: (URL) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
        picker.allowsMultipleSelection = false
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) { }

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) { self.onPick = onPick }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            // No-op; dismissal handled by the presenting sheet
        }
    }
}

// MARK: - Document Export Picker (Save to Files / Desktop)

/// Presents a system "Move to" / "Save to" picker that lets the user choose
/// where to save a file. On Mac Catalyst this opens a native Save Panel.
struct DocumentExportPicker: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.shouldShowFileExtensions = true
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}

