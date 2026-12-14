// Views/SettingsView.swift
import SwiftUI
import UIKit
import SwiftData

// MARK: - Keys used across the app
enum AppPrefsKey {
    // Time

    // Appearance
    static let colorScheme          = "appearance.colorScheme"    // "system"|"light"|"dark"
    static let showDailyPhrase      = "appearance.showDailyPhrase"

    // Notifications
    static let notificationsEnabled = "notifications.enabled"
    static let notifyDueToday       = "notifications.dueToday"
    static let notifyOverdue        = "notifications.overdue"
    static let notifyNoTimeLogged   = "notifications.noTimeLogged"
    static let notifyCOMMReply      = "notifications.commReply"
}

// MARK: - Settings screen
struct SettingsView: View {
    @Environment(\.modelContext) private var modelContext

    @State private var showImportPicker = false
    @State private var showExportShare = false
    @State private var exportURL: URL?
    @State private var alertTitle = ""
    @State private var alertMessage = ""
    @State private var showAlert = false
    @State private var showResetConfirmation = false
    @State private var showStoreCopyConfirmation = false
    @State private var storeCopyAvailable = false

    @State private var apiKey = AIService.apiKey

    @State private var nextInvoiceNumber = InvoiceNumberManager.current() ?? ""

    // Time

    // Appearance
    @AppStorage(AppPrefsKey.colorScheme)        private var appearanceRaw = "system"
    @AppStorage(AppPrefsKey.showDailyPhrase)    private var showDailyPhrase = true
    @AppStorage("appearance.theme")             private var themeRaw = "professional"

    // Notifications
    @AppStorage(AppPrefsKey.notificationsEnabled) private var notificationsEnabled = false
    @AppStorage(AppPrefsKey.notifyDueToday)       private var notifyDueToday = true
    @AppStorage(AppPrefsKey.notifyOverdue)         private var notifyOverdue = true
    @AppStorage(AppPrefsKey.notifyNoTimeLogged)    private var notifyNoTimeLogged = true
    @AppStorage(AppPrefsKey.notifyCOMMReply)       private var notifyCOMMReply = true
    @AppStorage(AutoBackup.Schedule.enabledKey)    private var autoBackupEnabled = true

    var body: some View {
        Form {
            // Shown only in the installed app, on an empty real store, with
            // the Mac's test copy on disk — see StoreCopyImport.
            if storeCopyAvailable {
                Section {
                    Button("Bring In My Data") { showStoreCopyConfirmation = true }
                        .font(.headline)
                } header: {
                    Text("Move your data to iCloud")
                } footer: {
                    Text("Copies everything from this Mac's test copy of BrickDot (entries, time logs, invoices, clients, templates and your profile) into this app, which then uploads it to iCloud. Do this once, on this Mac only.")
                }
            }

            // Time is always rounded to the quarter hour (BillableHours), so
            // there is no rounding picker.
            Section("Appearance") {
                Picker("Theme", selection: $themeRaw) {
                    ForEach(ThemeKey.allCases, id: \.rawValue) { key in
                        Text(key.displayName).tag(key.rawValue)
                    }
                }
                Picker("Mode", selection: $appearanceRaw) {
                    Text("System").tag("system"); Text("Light").tag("light"); Text("Dark").tag("dark")
                }
                Toggle("Daily inspiration phrase", isOn: $showDailyPhrase)
            }

            Section("Notifications") {
                Toggle("Enable Notifications", isOn: $notificationsEnabled)
                    .onChange(of: notificationsEnabled) { _, enabled in
                        if enabled {
                            NotificationManager.shared.requestPermission()
                        }
                    }
                if notificationsEnabled {
                    Toggle("Due today (8:00 AM)", isOn: $notifyDueToday)
                    Toggle("Plan your day (9:00 AM)", isOn: $notifyOverdue)
                    Toggle("No time logged (6:00 PM)", isOn: $notifyNoTimeLogged)
                    Toggle("COMM needs reply", isOn: $notifyCOMMReply)
                }
            }

            Section("AI Coach") {
                SecureField("Anthropic API Key", text: $apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: apiKey) { _, newValue in
                        AIService.apiKey = newValue
                    }
                if apiKey.isEmpty {
                    Text("Get a key at console.anthropic.com")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            #if targetEnvironment(macCatalyst)
            CoachBridgeSection()
            #endif

            // Invoicing
            Section {
                HStack {
                    Text("Next invoice number")
                    Spacer()
                    TextField("2026-0001", text: $nextInvoiceNumber)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.characters)
                        .frame(maxWidth: 160)
                        .onSubmit(commitInvoiceNumber)
                }
                Button("Set") { commitInvoiceNumber() }
                    .disabled(nextInvoiceNumber.trimmingCharacters(in: .whitespaces).isEmpty
                              || nextInvoiceNumber == InvoiceNumberManager.current())
            } header: {
                Text("Invoicing")
            } footer: {
                Text("The number the next exported invoice will use. It advances on its own after each export, keeping the prefix and the digit width — set it here if it ever falls out of step with your books.")
            }

            // Data & Backup
            Section("Data & Backup") {
                Toggle("Automatic daily backup", isOn: $autoBackupEnabled)
                Button("Export backup (JSON)") { exportBackup() }
                Button("Import backup (JSON)") { showImportPicker = true }
                Button(role: .destructive) { showResetConfirmation = true } label: { Text("Reset all data") }
            }

            // Services (collapsed by default)
            ServicesSection()

            // About
            Section("About") {
                HStack { Text("Version"); Spacer(); Text(versionString()).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Settings")
        .sheet(isPresented: $showImportPicker) {
            DocumentPicker { url in
                performImport(url: url)
            }
        }
        .sheet(isPresented: $showExportShare) {
            if let exportURL {
                ShareSheet(activityItems: [exportURL])
            }
        }
        .alert(alertTitle, isPresented: $showAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(alertMessage)
        }
        .onAppear { storeCopyAvailable = StoreCopyImport.isAvailable(ctx: modelContext) }
        .confirmationDialog("Bring in everything from this Mac's test copy? Do this only once, and only on this Mac.", isPresented: $showStoreCopyConfirmation, titleVisibility: .visible) {
            Button("Bring In My Data") { performStoreCopyImport() }
            Button("Cancel", role: .cancel) { }
        }
        .confirmationDialog("Delete all clients, entries, and related data? This cannot be undone.", isPresented: $showResetConfirmation, titleVisibility: .visible) {
            Button("Delete Everything", role: .destructive) { performReset() }
            Button("Cancel", role: .cancel) { }
        }
    }

    // MARK: - Helpers

    private func exportBackup() {
        do {
            let url = try Backup.exportJSON(ctx: modelContext)
            exportURL = url
            showExportShare = true
        } catch {
            alertTitle = "Export Failed"
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    private func performImport(url: URL) {
        do {
            let report = try Backup.importJSONWithReport(ctx: modelContext, url: url)
            alertTitle = "Import Complete"
            var msg = "Imported \(report.importedClients) new client(s) and \(report.importedEntries) entry/entries."
            if report.hadLegacyStarred {
                msg += "\n\nSome entries came from an older backup without starred info — they default to unstarred."
            }
            alertMessage = msg
            showAlert = true
        } catch {
            alertTitle = "Import Failed"
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    private func performStoreCopyImport() {
        do {
            let report = try StoreCopyImport.run(into: modelContext)
            storeCopyAvailable = false
            StoreWatch.shared.acceptCurrentCount()
            alertTitle = "Your Data Is Back"
            alertMessage = "Brought in \(report.summary). Leave BrickDot open for a few minutes while it uploads to iCloud."
        } catch {
            alertTitle = "Nothing Was Imported"
            alertMessage = error.localizedDescription
        }
        showAlert = true
    }

    private func performReset() {
        do {
            let backupURL = try Backup.exportJSON(ctx: modelContext, fileName: "PreReset_\(Backup.defaultBackupName())")
            try modelContext.delete(model: Subtask.self)
            try modelContext.delete(model: TimeLog.self)
            try modelContext.delete(model: TemplateSubtask.self)
            try modelContext.delete(model: Entry.self)
            try modelContext.delete(model: Invoice.self)
            try modelContext.delete(model: EntryTemplate.self)
            try modelContext.delete(model: Client.self)
            try modelContext.save()
            // A deliberate wipe: don't flag it as lost data, and let backups
            // resume once new work goes in.
            StoreWatch.shared.acceptCurrentCount()
            alertTitle = "Reset Complete"
            alertMessage = "All data has been deleted.\n\nA safety backup was saved to:\n\(backupURL.lastPathComponent)"
            showAlert = true
        } catch {
            alertTitle = "Reset Failed"
            alertMessage = error.localizedDescription
            showAlert = true
        }
    }

    /// Points the sequence at a number the user supplies. The generator is seeded
    /// once with a placeholder and then only ever advances, so without this there
    /// is no way to correct it from inside the app when it drifts from the books.
    private func commitInvoiceNumber() {
        let trimmed = nextInvoiceNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            nextInvoiceNumber = InvoiceNumberManager.current() ?? ""
            return
        }
        InvoiceNumberManager.overwrite(trimmed)
        nextInvoiceNumber = trimmed
    }

    private func versionString() -> String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        return "v\(v) (\(b))"
    }
}

// MARK: - Services Editor

private struct ServicesSection: View {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var services: [String] = Constants.services
    @State private var completionServices: Set<String> = Constants.completionServices
    @State private var newService = ""
    @State private var editingIndex: Int? = nil
    @State private var editingText = ""
    @State private var expanded = false

    private var columns: [GridItem] {
        if sizeClass == .regular {
            return [GridItem(.flexible()), GridItem(.flexible())]
        } else {
            return [GridItem(.flexible())]
        }
    }

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $expanded) {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(Array(services.enumerated()), id: \.offset) { index, svc in
                        if editingIndex == index {
                            HStack {
                                TextField("Service name", text: $editingText)
                                    .textInputAutocapitalization(.characters)
                                    .autocorrectionDisabled()
                                    .onSubmit { commitEdit(at: index) }
                                Button("Done") { commitEdit(at: index) }
                                    .font(.caption.weight(.semibold))
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(.systemGray5)))
                        } else {
                            HStack {
                                Text(svc).font(.subheadline)
                                Spacer()
                                billOnButton(svc)
                                Button {
                                    editingIndex = index
                                    editingText = svc
                                } label: {
                                    Image(systemName: "pencil")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                Button {
                                    services.remove(at: index)
                                    save()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(.systemGray6)))
                        }
                    }
                }

                HStack {
                    TextField("New service", text: $newService)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .onSubmit { addService() }
                    Button {
                        addService()
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .foregroundStyle(.accent)
                    }
                    .disabled(newService.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 4)
            } label: {
                HStack {
                    Text("Services")
                    Spacer()
                    Text("\(services.count)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            if expanded {
                Text("Tap the pencil to rename. Tap ✕ to delete. Tap the date chip to choose whether new entries for that service bill on the service date (e.g. a shoot) or when finished (e.g. a brochure).")
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .revealServicesEditor)) { _ in
            withAnimation { expanded = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .servicesDidChange)) { _ in
            // Another device's list arrived through iCloud.
            services = Constants.services
            completionServices = Constants.completionServices
        }
    }

    private func addService() {
        let trimmed = newService.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !services.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            newService = ""
            return
        }
        services.append(trimmed)
        newService = ""
        save()
    }

    /// The service's billing-date default for new entries. Existing entries
    /// keep their own setting.
    private func billOnButton(_ svc: String) -> some View {
        let onDone = isCompletion(svc)
        return Button {
            if onDone {
                completionServices = completionServices.filter { $0.caseInsensitiveCompare(svc) != .orderedSame }
            } else {
                completionServices.insert(svc)
            }
            Constants.completionServices = completionServices
        } label: {
            Label(onDone ? "When done" : "Service date",
                  systemImage: onDone ? "checkmark.seal" : "calendar")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color(.systemGray5)))
                .foregroundStyle(onDone ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(svc) bills on \(onDone ? "completion" : "service date")")
    }

    private func isCompletion(_ svc: String) -> Bool {
        completionServices.contains { $0.caseInsensitiveCompare(svc) == .orderedSame }
    }

    private func commitEdit(at index: Int) {
        let trimmed = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty && !services.enumerated().contains(where: { $0.offset != index && $0.element.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            // A rename carries the billing-date default with it.
            if isCompletion(services[index]) {
                completionServices = completionServices.filter { $0.caseInsensitiveCompare(services[index]) != .orderedSame }
                completionServices.insert(trimmed)
                Constants.completionServices = completionServices
            }
            services[index] = trimmed
            save()
        }
        editingIndex = nil
        editingText = ""
    }

    private func save() {
        Constants.services = services
    }
}



// MARK: - Claude Bridge (Mac only)

#if targetEnvironment(macCatalyst)
/// Lets a Claude conversation on this Mac read and change BrickDot through a
/// loopback socket. Off by default: it speaks for the whole database.
private struct CoachBridgeSection: View {
    @Environment(\.modelContext) private var ctx
    @ObservedObject private var server = CoachBridgeServer.shared

    @State private var enabled = CoachBridge.isEnabled
    @State private var readOnly = CoachBridge.isReadOnly
    @State private var revealToken = false

    var body: some View {
        Section {
            Toggle("Allow Claude to connect", isOn: $enabled)
                .onChange(of: enabled) { _, on in
                    CoachBridge.isEnabled = on
                    if on {
                        server.start(container: ctx.container)
                    } else {
                        server.stop()
                    }
                }

            if enabled {
                Toggle("Read-only", isOn: $readOnly)
                    .onChange(of: readOnly) { _, on in CoachBridge.isReadOnly = on }

                LabeledContent("Status") {
                    Text(server.isRunning ? "Listening on \(CoachBridge.port)" : "Not running")
                        .foregroundStyle(server.isRunning ? .green : .secondary)
                }

                if let error = server.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                Button(revealToken ? "Hide token" : "Show connection token") {
                    revealToken.toggle()
                }

                if revealToken {
                    Text(CoachBridge.token)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Copy token") {
                        UIPasteboard.general.string = CoachBridge.token
                    }
                    Button("Regenerate token", role: .destructive) {
                        CoachBridge.regenerateToken()
                        revealToken = false
                    }
                }
            }
        } header: {
            Text("Claude Bridge")
        } footer: {
            Text(enabled
                 ? "Claude can reach BrickDot at 127.0.0.1:\(CoachBridge.port) while the app is running. Paste the token into your MCP config."
                 : "Off. Turn on to let a Claude conversation on this Mac look up tasks and log work.")
        }
    }
}
#endif
