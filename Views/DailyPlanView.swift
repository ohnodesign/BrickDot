// Views/DailyPlanView.swift
import SwiftUI
import SwiftData
import os

extension Notification.Name {
    /// Opens the morning plan sheet (sidebar row, Home toolbar).
    static let showDailyPlan = Notification.Name("showDailyPlan")
    /// Switches to the Coach on either layout.
    static let openCoach = Notification.Name("openCoach")
}

// MARK: - Daily plan state

/// The Franklin Planner habit, in two halves.
///
/// Every open item's due date rolls forward to today, every day, so nothing is
/// ever "overdue". On paper that meant rewriting each item; here it is silent.
/// The review that rewriting forced is the morning plan instead: pick what needs
/// doing today, and those items get a star. Yesterday's stars come back so they
/// can be kept or dropped.
///
/// Only `dueDate` moves. `serviceDate` decides the invoice month and is never
/// touched here.
enum DailyPlan {
    static let plannedKey  = "dailyPlan.lastPlannedDay"
    private static let promptedKey = "dailyPlan.lastPromptedDay"
    private static let seededKey   = "dailyPlan.autoStarSeeded"

    /// Today as stored under `plannedKey` — compare with an @AppStorage of
    /// that key to react to planning.
    static var todayKey: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    /// Done pressed on the plan sheet today. Per device, which is fine: it only
    /// decides whether to nag, and the stars themselves sync.
    static var plannedToday: Bool {
        UserDefaults.standard.string(forKey: plannedKey) == todayKey
    }

    static func markPlanned() {
        UserDefaults.standard.set(todayKey, forKey: plannedKey)
        markPrompted()
    }

    /// The sheet opens by itself once a day. "Later" dismisses it for the day;
    /// the sidebar / toolbar entry still opens it.
    static var shouldAutoPrompt: Bool {
        !plannedToday && UserDefaults.standard.string(forKey: promptedKey) != todayKey
    }

    static func markPrompted() {
        UserDefaults.standard.set(todayKey, forKey: promptedKey)
    }

    /// The daily pass over open items with a due date. Two jobs:
    ///
    /// 1. **Auto-star when a due date arrives** — once per due date. If the date
    ///    arrived on a day the app wasn't opened, the first launch after does it.
    ///    `autoStarredOn` records the day it happened, so unstarring sticks.
    /// 2. **Roll forward** — anything due before today moves onto today, and is
    ///    marked handled for that new date so tomorrow's pass doesn't star it
    ///    again. A star is a decision made once; carrying is silent.
    ///
    /// Idempotent, so every device can run it on every activation and CloudKit
    /// converges. Only `dueDate` moves; `serviceDate` is never touched.
    static func rollForward(ctx: ModelContext) {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let entries = Entry.workOnly((try? ctx.fetch(FetchDescriptor<Entry>())) ?? [])
            .filter { $0.status != .done && $0.dueDate != nil }

        // First run after auto-star shipped: everything already due counts as
        // handled, so the plan Michael already made today isn't overruled.
        let defaults = UserDefaults.standard
        let seeding = !defaults.bool(forKey: seededKey)

        var changed = false
        for e in entries {
            guard let due = e.dueDate else { continue }
            let dueDay = cal.startOfDay(for: due)
            guard dueDay <= todayStart else { continue }   // not arrived yet

            let handled = e.autoStarredOn.map { $0 >= dueDay } ?? false
            if !handled {
                if !seeding { e.isImportant = true }
                e.autoStarredOn = todayStart
                changed = true
            }
            if dueDay < todayStart {
                e.dueDate = todayStart
                e.autoStarredOn = todayStart
                changed = true
            }
        }
        if changed { try? ctx.save() }
        if seeding { defaults.set(true, forKey: seededKey) }
    }
}

// MARK: - Coach picks

/// One plain call, not the agentic Coach loop: the model sees a compact list of
/// open items and returns which ones to star today, with a short reason each.
/// Items are numbered rather than sent with their persistent ids, which are
/// ~250 characters each.
///
/// Failure of any kind — no key, offline, a bad response — returns nothing and
/// the sheet just shows the plain list. The plan must never wait on the network.
enum DailyPlanCoach {
    struct Item: Sendable {
        let number: Int
        let line: String
    }

    struct Pick: Sendable {
        let number: Int
        let reason: String
    }

    /// Picks, or a short reason there are none — shown in the sheet, because
    /// "couldn't make suggestions" with no why is the same guessing game the
    /// silent `try?` pattern elsewhere in this app causes.
    enum Outcome: Sendable {
        case picks([Pick])
        case failed(String)
    }

    private static let log = Logger(subsystem: "com.ohnodesign.BrickDot", category: "DailyPlan")

    @MainActor
    static func describe(_ e: Entry, number: Int) -> Item {
        let cal = Calendar.current
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")

        var parts: [String] = []
        parts.append(e.detail.isEmpty ? e.service : e.detail)
        parts.append("client: \(e.displayClientName)")
        parts.append("service: \(e.service)")
        parts.append("status: \(e.status == .inProgress ? "in_progress" : "to_do")")
        if e.isImportant { parts.append("starred") }
        if let due = e.dueDate {
            parts.append(cal.isDateInToday(due) ? "due today" : "due \(day.string(from: due))")
        }
        parts.append("created \(day.string(from: e.createdAt))")
        if e.hours > 0 { parts.append("\(e.hours.hoursText)h logged") }
        if e.timerStartedAt != nil { parts.append("timer running") }
        if e.service == "COMM", e.commDirection == "needsReply" { parts.append("needs a reply") }
        if e.isQuickAdd { parts.append("unreviewed quick capture") }
        let note = e.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !note.isEmpty { parts.append("notes: \(String(note.prefix(140)))") }
        return Item(number: number, line: "\(number). " + parts.joined(separator: " | "))
    }

    /// The tool's `picks` as a list. Seen on the first real run: the model
    /// sent the array as a JSON *string* — sometimes the bare array, sometimes
    /// wrapped as `{"picks": [...]}` again — rather than as an array. Accept
    /// all three rather than throw away a good answer.
    static func pickList(_ value: Any?) -> [[String: Any]]? {
        if let list = value as? [[String: Any]] { return list }
        guard let text = value as? String, let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let list = parsed as? [[String: Any]] { return list }
        if let wrapped = parsed as? [String: Any] { return wrapped["picks"] as? [[String: Any]] }
        return nil
    }

    static func suggest(items: [Item], userName: String) async -> Outcome {
        let key = AIService.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return .failed("No API key.") }
        guard !items.isEmpty else { return .picks([]) }

        let who = userName.isEmpty ? "the user" : userName
        let today = Date().formatted(.dateTime.weekday(.wide).month(.wide).day().year())
        let system = """
        You are the coach inside \(who)'s work-log app, helping plan the day the \
        way a Franklin Planner does. Open items' due dates roll forward to today \
        every morning, so "due today" can mean an item carried from earlier and \
        nothing is ever overdue. A star means \(who) has picked the item for today.

        Suggest the few items (usually 3 to 5) that most need doing today and are \
        not already starred. Favour things that are time-sensitive, waiting on a \
        reply, already in progress, or have sat a long time. Keep each reason under \
        ten words and specific to the item. Today is \(today).
        """

        let tool: [String: Any] = [
            "name": "suggest_today",
            "description": "Return the items to star for today.",
            "input_schema": [
                "type": "object",
                "properties": [
                    "picks": [
                        "type": "array",
                        "items": [
                            "type": "object",
                            "properties": [
                                "number": ["type": "integer", "description": "The item's number from the list."],
                                "reason": ["type": "string", "description": "Why today, under ten words."]
                            ],
                            "required": ["number", "reason"]
                        ]
                    ]
                ],
                "required": ["picks"]
            ]
        ]

        let body: [String: Any] = [
            "model": AIService.model,
            "max_tokens": 1024,
            "system": system,
            "tools": [tool],
            "tool_choice": ["type": "tool", "name": "suggest_today"],
            "messages": [[
                "role": "user",
                "content": "Open items:\n" + items.map(\.line).joined(separator: "\n")
            ]]
        ]

        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        // Same allowance as the Coach chat. The first build used 45s and the
        // first real run on the Mac timed out at it.
        request.timeoutInterval = 90

        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let started = Date()
            let (data, response) = try await URLSession.shared.data(for: request)
            let elapsed = Date().timeIntervalSince(started)
            guard let http = response as? HTTPURLResponse else { return .failed("No response from the server.") }
            guard (200...299).contains(http.statusCode) else {
                let text = String(data: data, encoding: .utf8) ?? ""
                log.error("HTTP \(http.statusCode, privacy: .public): \(text.prefix(400), privacy: .public)")
                return .failed(http.statusCode == 401 ? "API key was rejected." : "Server error (HTTP \(http.statusCode)).")
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = json["content"] as? [[String: Any]],
                  let input = content.first(where: { $0["type"] as? String == "tool_use" })?["input"] as? [String: Any],
                  let picks = pickList(input["picks"]) else {
                log.error("Unreadable response: \(String(data: data, encoding: .utf8)?.prefix(400) ?? "", privacy: .public)")
                return .failed("Couldn't read Coach's answer.")
            }
            log.info("\(picks.count, privacy: .public) picks in \(elapsed, format: .fixed(precision: 1), privacy: .public)s")
            let valid = Set(items.map(\.number))
            return .picks(picks.compactMap { p in
                let n = (p["number"] as? Int)
                    ?? (p["number"] as? Double).map(Int.init)
                    ?? (p["number"] as? String).flatMap { Int($0.trimmingCharacters(in: CharacterSet(charactersIn: " #."))) }
                guard let n, valid.contains(n) else { return nil }
                return Pick(number: n, reason: (p["reason"] as? String) ?? "")
            })
        } catch let error as URLError where error.code == .timedOut {
            log.error("Timed out")
            return .failed("Coach didn't answer in time.")
        } catch {
            log.error("Call failed: \(error.localizedDescription, privacy: .public)")
            return .failed(error.localizedDescription)
        }
    }
}

// MARK: - Plan view

/// The morning plan. On iPhone it is a sheet; on iPad and Mac it fills the
/// detail pane, so it resizes with the window — a Catalyst sheet is a fixed
/// size the user can't drag. It brings no NavigationStack of its own: the
/// caller wraps it, which is what lets Edit push the entry editor.
struct DailyPlanView: View {
    /// Called for Later and Done. The sheet dismisses; the pane goes Home.
    var onClose: () -> Void

    @Environment(\.modelContext) private var ctx
    @Environment(\.appTheme) private var theme
    @Environment(CoachSession.self) private var coachSession
    @Query(sort: \Entry.serviceDate, order: .reverse) private var allEntriesStored: [Entry]
    @Query private var profiles: [UserProfile]
    private var profile: UserProfile? { profiles.first }

    /// The open work list, in the same Swift-side filter every list uses.
    private var openEntries: [Entry] {
        Entry.workOnly(allEntriesStored).filter { $0.status != .done && $0.setupAction == nil }
    }

    /// What the stars will be when Done is pressed. Seeded from the store once.
    @State private var stars: Set<PersistentIdentifier> = []
    /// Starred when the plan opened — the "still starred" section.
    @State private var carried: Set<PersistentIdentifier> = []
    @State private var reasons: [PersistentIdentifier: String] = [:]
    @State private var suggestedOrder: [PersistentIdentifier] = []
    @State private var coachState: CoachState = .thinking
    @State private var seeded = false
    @State private var editing: Entry?
    /// The client tab picked in "Everything else"; nil is All.
    @State private var clientTab: PersistentIdentifier?

    private enum CoachState: Equatable { case thinking, done, unavailable(String) }

    var body: some View {
        List {
            Section {
                Text("What needs to be done today? Starred items are your plan for the day.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            }

            if !carriedEntries.isEmpty {
                Section {
                    ForEach(carriedEntries, id: \.persistentModelID) { row($0) }
                } header: {
                    sectionHeader("Still starred", detail: "Tap a star to drop it from today")
                }
            }

            Section {
                switch coachState {
                case .thinking:
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Coach is looking over your list…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                case .unavailable(let why):
                    HStack {
                        Text(why)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if AIService.hasAPIKey {
                            Button("Retry") { askForPicks() }
                                .buttonStyle(.borderless)
                        }
                    }
                case .done:
                    if suggestedEntries.isEmpty {
                        Text("Coach has nothing to add.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(suggestedEntries, id: \.persistentModelID) { row($0) }
                }
                Button {
                    askCoach()
                } label: {
                    Label("Talk it through with Coach", systemImage: "brain.head.profile")
                }
                .buttonStyle(.borderless)
            } header: {
                sectionHeader("Coach suggests", detail: nil)
            }

            if !otherEntries.isEmpty {
                Section {
                    if clientTabs.count > 1 {
                        clientTabBar
                    }
                    ForEach(filteredOtherEntries, id: \.persistentModelID) { row($0) }
                } header: {
                    sectionHeader("Everything else", detail: nil)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Plan Today")
        .navigationBarTitleDisplayMode(.inline)
        // Bottom bar rather than toolbar items: on the Mac the toolbar draws
        // each item as a fixed-size glass circle, which cut "Later" to "La…".
        .safeAreaInset(edge: .bottom) {
            HStack(spacing: 12) {
                Button {
                    DailyPlan.markPrompted()
                    onClose()
                } label: {
                    Text("Later").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    save()
                    onClose()
                } label: {
                    Text(stars.isEmpty ? "Done" : "Done · \(stars.count) starred")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
            .frame(maxWidth: 520)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .navigationDestination(item: $editing) { entry in
            EditEntryView(entry: entry)
        }
        .onAppear(perform: seed)
    }

    // MARK: Sections

    private var carriedEntries: [Entry] {
        openEntries.filter { carried.contains($0.persistentModelID) }
    }

    private var suggestedEntries: [Entry] {
        let byID = Dictionary(openEntries.map { ($0.persistentModelID, $0) }, uniquingKeysWith: { a, _ in a })
        return suggestedOrder.compactMap { byID[$0] }
    }

    private var otherEntries: [Entry] {
        let shown = carried.union(suggestedOrder)
        return openEntries
            .filter { !shown.contains($0.persistentModelID) }
            .sorted { a, b in
                // Due today first (that's everything carried forward), then by client.
                let ad = a.dueDate != nil, bd = b.dueDate != nil
                if ad != bd { return ad }
                let an = a.displayClientName.localizedLowercase, bn = b.displayClientName.localizedLowercase
                if an != bn { return an < bn }
                return a.createdAt > b.createdAt
            }
    }

    private struct ClientTab: Identifiable {
        let id: PersistentIdentifier
        let label: String
        let count: Int
    }

    /// One tab per client with something in "Everything else" — a client with
    /// no open work there has no tab.
    private var clientTabs: [ClientTab] {
        var counts: [PersistentIdentifier: Int] = [:]
        var labels: [PersistentIdentifier: String] = [:]
        for e in otherEntries {
            guard let id = e.client?.persistentModelID else { continue }
            counts[id, default: 0] += 1
            if labels[id] == nil { labels[id] = e.clientShortLabel }
        }
        return counts
            .map { ClientTab(id: $0.key, label: labels[$0.key] ?? "?", count: $0.value) }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    /// Falls back to All when the picked client has nothing left here.
    private var activeClientTab: PersistentIdentifier? {
        guard let clientTab, clientTabs.contains(where: { $0.id == clientTab }) else { return nil }
        return clientTab
    }

    private var filteredOtherEntries: [Entry] {
        guard let tab = activeClientTab else { return otherEntries }
        return otherEntries.filter { $0.client?.persistentModelID == tab }
    }

    private var clientTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                tabChip("All", count: otherEntries.count, isOn: activeClientTab == nil) {
                    clientTab = nil
                }
                ForEach(clientTabs) { tab in
                    tabChip(tab.label, count: tab.count, isOn: activeClientTab == tab.id) {
                        clientTab = tab.id
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .listRowInsets(EdgeInsets())
    }

    private func tabChip(_ label: String, count: Int, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(label).fontWeight(.semibold)
                Text("\(count)").foregroundStyle(isOn ? theme.accent.opacity(0.8) : Color.secondary)
            }
            .font(.subheadline)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(isOn ? theme.accent : theme.primaryText)
            .background(Capsule().fill(isOn ? theme.accent.opacity(0.15) : Color.secondary.opacity(0.1)))
            .overlay(Capsule().strokeBorder(isOn ? theme.accent : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private func sectionHeader(_ title: String, detail: String?) -> some View {
        HStack {
            Text(title.uppercased())
                .font(.caption.weight(.bold))
                .foregroundStyle(theme.secondaryText)
            Spacer()
            if let detail {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textCase(nil)
            }
        }
    }

    private func added(_ entry: Entry) -> String {
        let cal = Calendar.current
        let sameYear = cal.component(.year, from: entry.createdAt) == cal.component(.year, from: Date())
        let date = sameYear
            ? entry.createdAt.formatted(.dateTime.month(.abbreviated).day())
            : entry.createdAt.formatted(.dateTime.month(.abbreviated).day().year())
        return "Added \(date)"
    }

    private func row(_ entry: Entry) -> some View {
        let id = entry.persistentModelID
        let isOn = stars.contains(id)
        return HStack(alignment: .top, spacing: 12) {
            Button {
                if isOn { stars.remove(id) } else { stars.insert(id) }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: isOn ? "star.fill" : "star")
                        .font(.title3)
                        .foregroundStyle(isOn ? theme.overdue : Color.secondary)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.detail.isEmpty ? entry.service : entry.detail)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(theme.primaryText)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(entry.service.uppercased())
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(theme.accent)
                            Text("·").foregroundStyle(.secondary)
                            Text(entry.displayClientName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if entry.status == .inProgress {
                                Text("· In Progress")
                                    .font(.caption)
                                    .foregroundStyle(theme.running)
                                    .lineLimit(1)
                            }
                        }
                        Text(added(entry))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let reason = reasons[id], !reason.isEmpty {
                            Text(reason)
                                .font(.caption)
                                .italic()
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(isOn ? "Unstar" : "Star") \(entry.detail.isEmpty ? entry.service : entry.detail)")

            quickEditMenu(entry)
        }
        .contextMenu { quickEditItems(entry) }
    }

    // MARK: Quick edit

    private func quickEditMenu(_ entry: Entry) -> some View {
        Menu {
            quickEditItems(entry)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("More actions")
    }

    @ViewBuilder
    private func quickEditItems(_ entry: Entry) -> some View {
        Button { editing = entry } label: {
            Label("Edit…", systemImage: "pencil")
        }
        Button { markDone(entry) } label: {
            Label("Mark Done", systemImage: "checkmark.circle")
        }
        Button { setDue(entry, daysFromToday: 1) } label: {
            Label("Due Tomorrow", systemImage: "arrow.right.circle")
        }
        Button { setDue(entry, daysFromToday: 7) } label: {
            Label("Due Next Week", systemImage: "calendar")
        }
        if entry.dueDate != nil {
            Button { clearDue(entry) } label: {
                Label("Clear Due Date", systemImage: "calendar.badge.minus")
            }
        }
    }

    /// Finished today, so today's completion date is right — unlike backfilled
    /// work, which wants `setCompletion` (see CLAUDE.md). serviceDate untouched.
    private func markDone(_ e: Entry) {
        e.timerStartedAt = nil
        e.status = .done
        e.completedAt = Date()
        e.markModified()
        stars.remove(e.persistentModelID)
        try? ctx.save()
    }

    /// Moving something to a later day takes it off today's plan too.
    private func setDue(_ e: Entry, daysFromToday days: Int) {
        let cal = Calendar.current
        e.dueDate = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: Date()))
        e.markModified()
        stars.remove(e.persistentModelID)
        try? ctx.save()
    }

    private func clearDue(_ e: Entry) {
        e.dueDate = nil
        e.markModified()
        try? ctx.save()
    }

    // MARK: Actions

    private func seed() {
        guard !seeded else { return }
        seeded = true
        DailyPlan.markPrompted()
        DailyPlan.rollForward(ctx: ctx)

        let starred = Set(openEntries.filter(\.isImportant).map(\.persistentModelID))
        stars = starred
        carried = starred
        askForPicks()
    }

    private func askForPicks() {
        let open = openEntries
        // Numbered for the model; mapped back to ids here on the main actor.
        let candidates = Array(open.enumerated())
        let items = candidates.map { DailyPlanCoach.describe($0.element, number: $0.offset + 1) }
        let idFor = Dictionary(uniqueKeysWithValues: candidates.map { ($0.offset + 1, $0.element.persistentModelID) })
        let name = profile?.displayName ?? ""
        let skip = carried

        guard AIService.hasAPIKey else {
            coachState = .unavailable("Add an Anthropic API key in Settings for Coach suggestions.")
            return
        }
        coachState = .thinking
        Task { @MainActor in
            switch await DailyPlanCoach.suggest(items: items, userName: name) {
            case .failed(let why):
                withAnimation { coachState = .unavailable(why) }
            case .picks(let picks):
                var order: [PersistentIdentifier] = []
                for p in picks {
                    guard let id = idFor[p.number], !skip.contains(id), !order.contains(id) else { continue }
                    order.append(id)
                    reasons[id] = p.reason
                }
                withAnimation {
                    suggestedOrder = order
                    coachState = .done
                }
            }
        }
    }

    private func save() {
        for e in openEntries {
            let want = stars.contains(e.persistentModelID)
            if e.isImportant != want { e.isImportant = want }
        }
        try? ctx.save()
        DailyPlan.markPlanned()
        NotificationManager.shared.reschedule(entries: Entry.workOnly(allEntriesStored))
    }

    /// Saves whatever has been picked so far, then hands the conversation to
    /// the Coach, which can star and unstar through its own tools.
    private func askCoach() {
        save()
        let starredNow = openEntries.filter { stars.contains($0.persistentModelID) }
        let list = starredNow.isEmpty
            ? "Nothing is starred yet."
            : "Starred so far: " + starredNow.map { $0.detail.isEmpty ? $0.service : $0.detail }.joined(separator: "; ") + "."
        coachSession.send("Help me plan today. \(list) What should I star or drop?",
                          context: ctx,
                          userName: profile?.displayName ?? "",
                          companyName: profile?.companyName ?? "")
        onClose()
        NotificationCenter.default.post(name: .openCoach, object: nil)
    }
}
