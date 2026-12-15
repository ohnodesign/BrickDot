# CLAUDE.md - BrickDot

## Project Overview

BrickDot is a native iOS/iPadOS/Mac Catalyst app (Ohno Design) for logging
billable client work, tracking time, and exporting QuickBooks-ready CSVs.
It also includes an AI "Coach" tab and voice/quick-capture entry flows.

**Target Platform:** iOS 17.0+ (SwiftData), also runs on iPad and Mac via
Mac Catalyst (`#if targetEnvironment(macCatalyst)`).
**Primary User:** Ohno Design (freelance/agency invoicing).

## Tech Stack

- **Language:** Swift, SwiftUI (declarative, no UIKit view code except a
  few wrappers: `DocumentPicker`, `ShareSheet`).
- **Persistence:** SwiftData (`@Model`), synced via CloudKit
  (`ModelConfiguration(cloudKitDatabase: .automatic)` in `BrickDotApp.swift`,
  with a local-only and then in-memory fallback if CloudKit init fails).
- **Settings:** `@AppStorage` / `UserDefaults`.
- **No third-party dependency manager config found in this checkout** —
  confirm in Xcode before assuming SPM packages are present.

## App Structure

- **iPhone** (`horizontalSizeClass == .compact`): `iPhoneRootView` in
  `RootView.swift` — a `TabView` (Profile, Coach, Clients, Stats, More)
  with a custom Home overlay (`HomeView`) shown above the tab bar.
- **iPad / Mac Catalyst** (`horizontalSizeClass == .regular`):
  `iPadRootView` in `RootView.swift` — `NavigationSplitView` sidebar
  (Quick Capture, a "Today" stats card, Saved Searches, then a nav grid)
  with a detail pane driven by `SidebarDestination`.
- `RootView` itself just branches on `horizontalSizeClass` to pick one of
  the two — there is no separate Mac-only view hierarchy to maintain.

## Project Structure

```
BrickDot/
├── BrickDotApp.swift          # @main, ModelContainer/schema, theme, CloudKit fallback chain
├── Constants.swift            # User-editable services list, default hourly rate ($125)
├── TimeLog.swift              # TimeLog model (incremental time entries)
│
├── Models/                    # SwiftData @Model classes
│   ├── Client.swift
│   ├── Entry.swift             # Core work item — see below
│   ├── EntryTemplate.swift / EntryTemplateEditorView.swift
│   ├── Invoice.swift
│   ├── SavedSearch.swift       # Named EntryListView filter combination
│   ├── Subtask.swift / SubtasksSectionView.swift
│   └── UserProfile.swift
│
├── Views/                     # SwiftUI views
│   ├── RootView.swift          # iPhone TabView + iPad/Mac NavigationSplitView
│   ├── HomeView.swift          # Home screen: greeting, dashboard, EntryListView
│   ├── EntryListView.swift     # Shared filter/sort/list UI (Home + ClientDetail)
│   ├── EntriesListView.swift   # Simple read-only list (sidebar shortcuts, ad-hoc lists)
│   ├── LogView.swift           # Standalone "Log" screen (More > Log)
│   ├── EditEntryView.swift / NewEntryView.swift / QuickAddView.swift
│   ├── ClientListView.swift / ClientDetailView.swift / NewClientView.swift
│   ├── ExportView.swift        # CSV export
│   ├── StatsPageView.swift / StatsSectionView.swift / StatsComponents.swift / StatPill.swift
│   ├── ReportsChartsView.swift
│   ├── CoachView.swift         # AI assistant tab (see Utilities/AIService.swift)
│   ├── SearchView.swift
│   ├── SettingsView.swift      # AppPrefsKey definitions live here
│   ├── CalendarMonthView.swift
│   ├── EntryStatus.swift       # EntryStatus enum + display/color mapping
│   ├── EntryRows.swift / GettingStartedCard.swift / StarterTodos.swift / RunningTimerBar.swift
│   ├── Colors.swift / Date+Bounds.swift / DateBoundsTests.swift
│   └── ...
│
├── Utilities/
│   ├── AIService.swift              # Claude API call, model choice, system prompt
│   ├── CoachSession.swift           # Coach transcript + agentic loop (owned by RootView)
│   ├── CoachToolSchema.swift        # Tool definitions sent to the API
│   ├── CoachToolWriter.swift        # Write tools + EntryResolver + CoachToolFormat
│   ├── CoachToolReader.swift        # Read tools (tasks / summaries / clients / invoices)
│   ├── CoachToolPolicy.swift        # Which calls auto-apply vs wait for a tap
│   ├── CoachToolModels.swift        # CoachToolCall, PendingChange, ToolResultBlock
│   ├── CoachBridge.swift            # Loopback HTTP bridge (Mac only, off by default)
│   ├── ClientNameCache.swift        # Safe client lookups — see SwiftData Usage
│   ├── StoreMode.swift              # Which store opened + the warning banner
│   ├── SpeechRecognizer.swift  # Voice quick-capture
│   ├── CSVExporter.swift / CSVImporter.swift
│   ├── Backup.swift / AutoBackup.swift
│   ├── InvoiceNumberManager.swift / InvoicePDFRenderer.swift
│   ├── NotificationManager.swift
│   ├── AppTheme.swift          # Theme system (`@Environment(\.appTheme)`), multiple presets
│   ├── TaskDataSerializer.swift
│   ├── DocumentPicker.swift / ShareSheet.swift
│   └── DateExtensions.swift
│
└── Helpers/
    └── DateFormatter+ISO.swift
```

## Key Data Models

### Entry (`Models/Entry.swift`)
- `serviceDate`, `service`, `detail`, `notes`, `hours`, `rate`
- `client: Client?`, `invoice: Invoice?`
- `statusRaw` / computed `status: EntryStatus` (`.todo` / `.inProgress` / `.done`)
- `isImportant: Bool` (starred), `isQuickAdd: Bool` (Quick Capture flag,
  cleared by `markModified()` on any real edit)
- `timerStartedAt: Date?`, `dueDate: Date?`, `completedAt: Date?`, `createdAt: Date`
- `setupAction: String?` — non-nil on the first-run starter todo rows only
- Expense fields (`expenseAmount`, `expenseMarkup`, `expenseMarkupIsPercent`)
- Communication fields (`commChannel`, `commDirection`, `commContact`) used
  when `service == "COMM"`
- `timeLogs: [TimeLog]` / `subtasks: [Subtask]` (cascade delete)

### EntryStatus (`Views/EntryStatus.swift`)
```swift
public enum EntryStatus: String, Codable, CaseIterable {
    case todo = "To Do"        // displayLabel: "On Deck"
    case inProgress = "In Progress"
    case done = "Done"
}
```
`.todo`'s *stored* rawValue is still `"To Do"` — only the UI-facing
`displayLabel` says "On Deck". Don't rename the rawValue without a migration.

### SavedSearch (`Models/SavedSearch.swift`)
Persists an `EntryListView` filter combination (category, status filters,
date range, client, sort) under a name so it can be applied with one tap
from a chip row (Home/ClientDetail) or from the iPad/Mac sidebar.

### EntryListView filter/sort types (`Views/EntryListView.swift`)
`EntryCategory` (today / all / quickCaptures / done — single-select, segmented
control; Home defaults to today, ClientDetail to all), `FilterType` (starred / inProgress / overdue / todo — ANDed
together, from the Filter sheet), `DateQuickPick` (today / thisWeek /
thisMonth, or a custom range), `SortOption` (recent / dueDate / client).
All three enums are `String`-backed so `SavedSearch` can persist them.

## Conventions and Patterns

### SwiftData Usage
- All models use `@Model`; register new models in the `Schema([...])`
  array in `BrickDotApp.swift` or they silently won't persist/query.
- Use `persistentModelID` for `ForEach(..., id: \.persistentModelID)` and
  for `Equatable`/`Hashable` conformance (see `Client`).
- Avoid complex `#Predicate` macro expressions (iOS 17.x bugs are noted
  elsewhere in this codebase) — filter in Swift instead, as every existing
  view does.
- **Every `@Relationship` must declare an inverse.** CloudKit refuses to
  load the *entire store* if even one relationship lacks one — the app
  then silently falls back to local-only and nothing syncs, app-wide.
  The console error is
  `CloudKit integration requires that all relationships have an inverse`.
  When adding a model with a reference to another model, add the matching
  inverse property on the other side (see `Client.savedSearches` ↔
  `SavedSearch.client`).
- Related CloudKit requirements: every property needs a default value, and
  relationships must be optional.
- CloudKit sync is on by default with an automatic local-only fallback.
  `cloudkit.fallbackToLocal` in `UserDefaults` is true whenever the app is
  running in that degraded mode, and is only cleared by an actual CloudKit
  success — check it before debugging "X doesn't sync" reports.
- **Never render a child collection from a parent's relationship array.**
  `entry.timeLogsList` / `entry.subtasksList` are cached on the parent and
  can still contain a child whose row is gone, because a delete that
  arrived from another device via CloudKit *invalidates* the object rather
  than marking it deleted: `isDeleted` is false, `modelContext` is non-nil,
  and the next stored-property read traps with
  `EXC_BREAKPOINT in <Model>.<property>.getter`. `Utilities/ModelLiveness.swift`
  (`isAlive` / `.live`) cannot see this state — it is only good for
  references the user deletes in this app. Instead take a `@Query` of the
  child type and filter it in Swift on `parent?.persistentModelID`, as
  `EditEntryView` does; a query refetches on the merge that removed the row.
  Mutating the relationship array (`append`, `remove(at:)`) stays fine.
- **The same applies to `entry.client`.** Reading `client?.name` crashed the
  entry list in 2026-09: `EntryListRow` → `displayClientName` → `clientName` →
  the Client's row was gone and the getter trapped. `Entry.clientName`,
  `Entry.clientRate` and `Invoice.safeClientName` now resolve through
  `Utilities/ClientNameCache.swift` (`ClientInfoCache`), which reads names from
  a fetch — only rows that exist come back — and caches them by
  `persistentModelID`, dropping the cache on save or remote change. A fetch per
  row is far too slow for a scrolling list, hence the cache. **Do not reintroduce
  a direct `client?.name` read anywhere.** Identity reads
  (`persistentModelID`, `==`) stay safe on such a model, which is what makes the
  indirection work.

### View Patterns
- `@Environment(\.modelContext)` for the SwiftData context,
  `@Environment(\.appTheme)` for theme colors (don't hardcode `Color(...)`
  in new UI — use the theme).
- `@Environment(\.horizontalSizeClass)` is the iPhone/iPad+Mac branch
  point — check it before assuming a view only runs on one form factor.
- `EntryListView` is shared between `HomeView` (global list) and
  `ClientDetailView` (`isClientScoped: true`, which hides the Client
  filter and the saved-search row).

### Settings/Preferences
Preference keys live near their usage (e.g. `AppPrefsKey` in
`SettingsView.swift`, `OnboardingPrefs` in `HomeView.swift`) rather than
one central enum — grep before adding a new key in case one already
covers it.

UserDefaults never leaves the device. The **service list and the
bill-on-completion defaults** are the exception that syncs: `ServiceListSync`
(`Constants.swift`) mirrors both to iCloud key-value storage (entitlement
`ubiquity-kvstore-identifier`). Until a device has received another device's
list once it merges (union) rather than replacing, so the first sync can't drop
anyone's services; after that iCloud's copy wins, so deletions propagate. Added
2026-10-16 after the iPhone showed five services while the Mac had the full list.

## AI Coach and the Claude Bridge

The Coach runs an **agentic loop**, not a single call. `CoachSession.runLoop()`
sends, applies whatever tools come back, feeds the `tool_result` blocks in, and
goes again until the model stops calling tools or hits `AIService.maxLoopTurns`.
A confirmation *suspends* the loop; `applyChanges`/`dismissChanges` resume it.
(Before 2026-09 the results were recorded in the transcript and never sent, so
the model only learned what happened on the next user message.)

- **`CoachSession` is owned by `RootView`** and injected via the environment.
  It was `@State` on `CoachView`, which meant leaving the tab discarded the
  transcript and any pending confirmation mid-loop.
- **Confirmation is tiered** (`CoachToolPolicy`): single-task edits apply
  immediately; several tasks at once, `bulkUpdate`, anything already invoiced,
  and `createInvoice` wait for a tap. A batch is all-or-nothing, because the API
  needs a `tool_result` for every `tool_use` block in a turn.
- **Every tool name in `CoachToolSchema` needs a case** in `CoachToolExecutor`
  (writes) or `CoachToolReader` (reads), and a tier in `CoachToolPolicy`.
- **`createTask` files as a Quick Capture unless a status is passed** — an
  unreviewed note belongs in that section. `markModified()` clears the flag on
  the first real edit.
- **`listClients` is the join to the outside world.** Work folders on the
  FatBoy drive are named `YYYY-MM-DD-<shortcode>-<description>`, so a client's
  `shortcode` maps a folder to a BrickDot client without guessing at names
  ("Cobblestone" on disk vs "Cobblestone Homes" in the app). Shortcodes are not
  unique per folder — the parent client folder is authoritative, the prefix is a
  cross-check.
- **An entry with no invoice attached is not necessarily unbilled.** Invoicing
  happens in QuickBooks — monthly data is exported from BrickDot, adjusted
  there, and the invoice record in the app is created after the fact, if at all.
  Cobblestone shows every 2026 entry unlinked while being billed through
  QuickBooks to the start of 2026. Report this as "not linked to an invoice
  here", never as "unpaid"; `listInvoices` shows what is actually on record.
- **The payload in the system prompt is open work only.** Completed and invoiced
  work must be reached with `findTasks(status:)` or `getClientSummary`.
- **Prompt caching** is on via a top-level `cache_control` breakpoint. In DEBUG,
  every call logs `[Coach] tokens in=… cached_read=… — N¢`.

- **The bridge can edit, not just add.** `updateTask` (description, service,
  rate, hours, service date, client, `billOnCompletion`), `setCompletion`
  (done/undone with a settable completion date), `setExpense`, `setQuickCapture`
  and `updateClient` were added 2026-09-14 so that fixing a record does not mean
  reaching for the app. Two rules hold them in: **nothing deletes** — no tool
  removes an entry, a client or an invoice, by design — and anything already
  attached to an invoice is **refused unless `allowInvoiced: true`** is passed
  (`CoachToolExecutor.invoicedBlock`), because rewriting billed work leaves the
  invoice on file and the record disagreeing.

The bridge (`CoachBridge.swift`) is a loopback listener, Mac Catalyst only, off
by default, guarded by a bearer token, with a read-only mode. `GET /tools`
serves the real schema so the Node MCP server in `mcp/` mirrors whatever the
build supports. `createInvoice` is refused over the bridge — it consumes a
sequential invoice number and marks work billed, and the bridge has no
confirmation UI.

**`GET /health` is the debugging tool.** It reports `entryCount`, `clientCount`,
`storeInMemoryOnly`, `storePath`, `fallbackToLocal`, `pid`, `launchedAt` and
`built`. Every one of those was added after a long guessing session that the
fact would have ended in one line. Two worth knowing:

- An empty snapshot means either no work *or* a container that fell through to
  the in-memory fallback — `storeInMemoryOnly` distinguishes them.
- A rebuild replaces the binary on disk but a running process keeps its old
  code, and port reuse lets a stale instance keep answering. Check `built`
  before concluding a change didn't work.

## Store safety (added 2026-12-14)

Entries have vanished more than once with nothing left to say why. Four guards:

- **Why a store failed is recorded.** The open chain in `BrickDotApp.swift` uses
  `do/catch`, not `try?`. Each failure goes into `StoreMode.openErrors` and the
  event log.
- **The event log.** `StoreEventLog` (in `Utilities/StoreMode.swift`) appends
  JSON lines to `Application Support/StoreEvents.log`: which store opened,
  open failures, CloudKit setup events and failures, iCloud account changes,
  sudden entry-count drops, and skipped backups. `StoreWatch` feeds it and
  shows an "Entries disappeared" banner when the count falls to half or less
  (from 5+). `/health` now reports `storeMode`, `storeOpenErrors` and
  `recentStoreEvents`. **Read the log before theorising about a wipe.**
- **No editing on the in-memory fallback.** `RootView` shows
  `StoreUnavailableView` instead of the app, and the bridge answers only
  `/health` (everything else is a 503). Notifications and
  `BillingRecordMigration` skip non-real stores.
- **Backups never overwrite good ones with bad ones.**
  `AutoBackup.refusalReason` skips a backup on the in-memory or Debug store,
  with zero entries, while a drop warning is up, or when the count is half or
  less of the last backup's. Otherwise 14 empty daily backups would prune every
  good one. "I deleted them" on the banner (and Settings › Reset) accepts a
  smaller store deliberately.
- **Debug builds don't touch real data.** Debug entitlements sync against
  CloudKit's *development* environment while the installed app uses
  *production*, and both used to open the same local file. A Debug build now
  opens `Application Support/BrickDot-Debug.store` with iCloud off and writes no
  backups. On its first run it is a file copy of the real store (plus -wal,
  -shm and `.default_SUPPORT`), recorded in `debug.storeCopiedAt`; delete that
  key to take a fresh copy. If the copy fails or won't open, it starts empty and
  seeds from the latest auto-backup instead (which holds no time logs, invoices
  or profile). Seeding from the backup alone came up empty on its first run. To run a Debug build
  against the real store on purpose, set `debug.useRealStore` to true in
  UserDefaults (`defaults write ohnodesign.BrickDot debug.useRealStore -bool YES`
  for a non-sandboxed run; in the Catalyst sandbox use the app's container).

## Moving to the production iCloud environment (2026-12-14)

Until 2026-12-14 every build that ever ran (Mac and iPhone) was a Debug build
run from Xcode, so all real work synced through CloudKit's **development**
environment. The first release build synced against **production**, which was
empty, and came up blank; its first export failed with Cocoa error 134301
(persistent history token expired) and the local copy was reset.

The move: `StoreCopyImport` (in `Utilities/Backup.swift`) copies every model
from the Mac's `BrickDot-Debug.store` (a full file copy of the real store) into
the real store, once, from Settings › "Bring In My Data". It is offered only in
a release build, on an empty real store, with the copy on disk, and records
`storeCopyImport.doneAt`. The source is copied to a temp folder and opened from
there. The production CloudKit schema has to be deployed from the CloudKit
Console before production accepts the upload. After that, the iPhone moves by
deleting the Debug-installed app and installing a release build (TestFlight),
which downloads from production.

### The Mac's private store file (2026-12-15)

The Mac app is not sandboxed, so SwiftData's default store is
`~/Library/Application Support/default.store`, a name every unsandboxed
SwiftData app on the Mac shares, and that file also carried sync bookkeeping
from the development-environment era. Its iCloud sync failed twice after the
move (export 134301, then import "The file couldn't be opened"), and each
failure reset the local copy; on 2026-12-15 the Mac came up empty while the
iPhone was fine. On Mac Catalyst the real store is now
`Application Support/BrickDot/BrickDot.store` (`StoreLocation.realStoreURL`);
a new file starts empty, logs `storeCreated`, and downloads from iCloud.
iPhone/iPad keep the default location (already sandboxed). The old
`default.store` is left alone, never deleted by the app.

## Billing records vs work entries

QuickBooks invoice CSVs import as `Entry` rows so an invoice can be opened and
read line by line. They are **not** work. Michael's intent, in his words: the QB
entries are "a fail safe on my end so I can go back and make sure that I billed
something" and were never meant to appear in the main BrickDot lists.

Before this existed, an import dropped its line items straight into the task
lists next to the hand-logged work for the same days, which read as duplicated
work — Cobblestone showed 390 hours for 2025 against 266 hours actually logged.

The wall:

- `Entry.isBillingRecord` — true for imported line items.
- `Invoice.isImported` — true for invoices that came from a CSV.
- `Entry.workOnlyPredicate` / `Entry.workOnly(_:)` — the single filter. Every
  `@Query` and `FetchDescriptor<Entry>` that feeds a list, count, chart, or
  Coach tool uses it.

Three places deliberately do **not** filter, and each will break if you "fix" it:

- `InvoiceDetailView` — reads `invoice.entriesList`, so it shows the line items.
  That view *is* the failsafe.
- `CoachToolReader.listInvoices` — filtering here would report every imported
  invoice as having zero items.
- `CSVImporter` dedup and `Backup` — dedup has to see the records it compares
  against; a backup that dropped them would lose the billing history.

`BillingRecordMigration` walls off what was already in the store, once, guarded
by UserDefaults. Its rule is `Invoice.number != nil`, because only the importer
ever set a number — invoices built in the app leave it nil. That distinction is
load-bearing: at the time it was written the store held 14 numbered QuickBooks
invoices and one in-app invoice built from real tracked work, and a blanket
"has an invoice → hide it" rule would have hidden that real work. It also
refuses to reclassify any entry carrying time logs or subtasks.

### Money comes from invoices

Client Profitability on the Stats page and `getClientSummary.invoiced_amount`
both count **only line items that are on an invoice**. Summing `hours * rate`
across all completed work answers "what is this theoretically worth", which
drifts from the money as soon as anything is written off or bundled. The
entry-side number is labelled `unlinked_`, because an entry with no invoice
link is unlinked, not unpaid.

Both date that money by **billing date (service date, or completion date for
bill-on-completion work), not invoice date**. Michael bills in
batches, sometimes months late — December 2025 work went out on an invoice
dated August 2026 — so filtering by invoice date turns "Year to Date" into a
chart of back-billing rather than of the year's work. Line-item attribution
also lets an invoice straddling a month boundary land on both sides of it.

The consequence, and it is the thing to remember before "fixing" this: these
totals will **not** tie out to a QuickBooks report for the same date range,
because QuickBooks dates revenue by invoice. That is the intended trade.

## Billing date (service date vs completion)

Added 2026-10-15. A shoot bills on the shoot date even though galleries and
video take weeks; a brochure bills only once it's finished. `Entry.billingDate`
is `serviceDate`, or `completedAt` when `billOnCompletion` is set — and is the
date that decides **which month** a line bills in. Before this, the
`billOnCompletion` toggle only changed the date printed on the CSV/PDF line
while everything else picked the month by `serviceDate`, so a brochure started
in October and finished in November fell between both months' exports.

- **Uses `billingDate`:** `CSVExporter` (line date, per-month grouping, sort),
  `InvoicePDFRenderer`, `createInvoice` since/until, `getClientSummary`
  invoiced money, Client Profitability, and `ExportView`'s scope (the
  `entriesFor*` filters that feed `selection`, so Preview, Stats and the
  billable/skipped split agree) and multi-month grouping. An unfinished
  completion-billed line has no `completedAt`, so it sits under its service
  month and shows there as "not Done".
- **Per-service default:** Settings ▸ Services has a chip per service
  ("Service date" / "When done"), stored in `Constants.completionServices`.
  `Entry.init`'s `billOnCompletion` is `Bool?`; nil means the service's
  default, so Quick Capture, the Coach and the bridge all pick it up.
  `CSVImporter` passes false explicitly (billing records are already dated).
- The editor shows `BillOnPicker` (Bill on: Service date | Completion, with the
  month it lands in); rows show "Bills Oct 3" / "Bills when done".
- `serviceDate` keeps its meaning (the day the work happened / the shoot), so
  `addTime`'s anchoring of multi-day jobs is unchanged.

## Daily plan (Franklin Planner roll-forward)

Added 2026-10-15 (`Views/DailyPlanView.swift`). Michael's paper habit was moving
every open todo to the next day, so nothing went overdue and every item got
looked at daily. The app splits that into two halves:

- **Silent roll-forward.** `DailyPlan.rollForward` runs on every activation
  (`BrickDotApp`, and again when the sheet opens) and sets `dueDate = today` on
  any open item due earlier. **Only `dueDate` moves — never `serviceDate`**,
  which decides the invoice month. It is idempotent, so every device runs it and
  CloudKit converges. Undated items are left alone. There is no carry count, by
  choice: Michael found the idea of tracking slips depressing.
- **Morning plan = stars.** A star (`isImportant`) now means "doing this today".
  The plan opens by itself on the first activation of the day — a sheet on
  iPhone, the detail pane on iPad/Mac (`SidebarDestination.plan`) so it resizes
  with the window; a Catalyst sheet can't be resized. Later dismisses it for the
  day; the Home toolbar ☑ and the sidebar "Plan Today" row reopen it. Each row
  has a ⋯ menu (also right-click): Edit…, Mark Done, Due Tomorrow / Next Week,
  Clear Due Date. It shows yesterday's stars to keep or drop, the Coach's picks with
  a reason each (one forced-tool call, `DailyPlanCoach`, numbered items rather
  than persistent ids), then everything else. No key or a failed call just
  shows the plain list — the sheet never waits on the network. "Talk it through
  with Coach" saves and opens the Coach chat with a plan request.
- **A due date arriving stars the item — once.** `rollForward` also stars any
  open item whose due date has arrived and records it in
  `Entry.autoStarredOn`; a carried item is marked handled for its new date, so
  unstarring sticks and a second device doesn't re-star. The first run seeded
  everything already due as handled (`dailyPlan.autoStarSeeded`) so the day's
  existing plan wasn't overruled. Setting a due date is therefore how you put
  something on a future day's page. `autoStarredOn` is in the Backup DTO; a
  backup from before it existed restores arrived due dates as already handled
  (`Backup.restoredAutoStarredOn`), so a restore never stars anything.
- **Home's Today tab** (`EntryCategory.today`, the default on Home) is that
  page: starred open work plus starred items finished today, ticked and struck
  through, with "2 of 5 done" and a Plan / Re-plan card. Mirrored in
  `SavedSearch.matchingEntries`. Dashboard pills / the sidebar TODAY card:
  Today (done/total), Running, Logged today, This Week. `BuiltInView` is just
  `today` and `running` now.
- **Due Today is retired too** — same treatment as Overdue below, except
  `SavedSearch.filters` maps it to starred rather than dropping it.
- **Overdue is retired.** The badge counts open starred items, the 9am
  notification is "Plan your day" (tomorrow's once today is planned; the pref
  key is still `notifications.overdue`), and the Overdue built-in view became
  Starred. `FilterType.overdue` stays as a case so saved searches that stored
  it still decode — `SavedSearch.filters` drops it and the filter sheet uses
  `FilterType.selectable`. Don't delete the case.

## Hours: quarter-hour rounding

Added 2026-10-16. Every way time enters the app rounds to the nearest 0.25 h
through `BillableHours.rounded` (`Views/TimeFormatting.swift`): timer stops
(row swipe, RunningTimerBar, editor Pause & Add, Coach/bridge `stopTimer`),
time-log add/edit fields and steppers, template default hours, Quick Capture
parsing, and the Coach/bridge `addTime`, `createTask` minutes and `updateTask`
hours. Rounding is per session, so **an entry's total is the sum of its rounded
logs**; any session above zero bills **at least 0.25 h** (a 3-minute call is
15 minutes, and so is a timer started and stopped by accident). The old
5/10/15-minute Settings picker is gone. Data logged before this keeps its exact
values: there was no migration.

Display uses `Double.hoursText`: 2.75, 2.5, 2 (exact, no padded zeros). Don't
write `%.1f` for hours again, because it showed 2.75 as 2.8. Exports
(`CSVExporter`, `InvoicePDFRenderer`, `AgendaExporter`) keep their own
formatting, and `ExportView` still uses `%.2f`.

## Open Items / Known Tradeoffs

- `TaskDataSerializer` emits `elapsed_minutes` for a running timer, which
  changes every second and so busts the prompt cache while a timer runs. Drop it
  and let the model call `getTaskDetail` if it needs the figure.
- Task ids in the payload are ~250-character base64 `PersistentIdentifier`
  blobs — roughly 2,600 tokens per call with 40 open tasks, over a quarter of
  the input. Short handles with a lookup table would claw that back.
- `createTask` falls back to `Constants.services.first` when no service is
  given, which lands arbitrary entries under whatever that happens to be.
- The MCP server has no `tools/list_changed` notification, so schema changes
  need a Claude Desktop restart to reach the model.
- `ClientInfoCache` invalidation hangs off save and remote-change
  notifications; freshness on client *renames* has not been exercised much.
- Bridge writes have no audit trail and no undo. Given they touch billing data,
  an append-only journal (tool, arguments, result, timestamp) is the next
  safety net worth building.
- The Anthropic API key is in `UserDefaults`, not the Keychain.
- `try?` swallowing fetch errors into empty results is widespread — an empty
  array reads as "no data" when it may mean "the fetch failed". This is what
  turned a store problem into an afternoon of wrong theories.

## Development Workflow

### Build Requirements
- Xcode 15.x+, iOS deployment target 17.0+.
- No Swift/Xcode toolchain is available in this remote sandbox — changes
  made here cannot be compiled or run. Verify in Xcode before trusting a
  change is correct.

### Adding a New Entry Field
1. Add the property to `Models/Entry.swift` (with a default value —
   CloudKit/SwiftData migrations are easiest when every property has one).
2. Update the initializer.
3. Update `NewEntryView.swift` / `EditEntryView.swift` / `EntryFormSection.swift`.
4. Update `Utilities/CSVExporter.swift` (header + row).
5. Update `Utilities/Backup.swift` DTOs if the field should be backed up.

### Adding a New Filter/Sort Option to EntryListView
1. Add the case to the relevant enum (`EntryCategory` / `FilterType` /
   `DateQuickPick` / `SortOption`) in `Views/EntryListView.swift` — keep
   the `String` raw value stable once shipped, since `SavedSearch` persists it.
2. Wire the predicate into `EntryListView`'s `matches`/`matchesDate`/etc.
3. Mirror the same predicate in `SavedSearch.matchingEntries(in:)`
   (`Models/SavedSearch.swift`) — it's a separate implementation used by
   the iPad/Mac sidebar, not a shared function, so it needs updating too.

## Git / Branching

This repo has **no `main`/`master` branch** in its history prior to
2026-07 — every prior line of work lived on an ad-hoc Claude Code session
branch, and several diverged from an early, mostly-empty snapshot without
ever merging back. `main` was established on 2026-07-24 from the most
current branch at the time (`claude/plan-next-steps-D573Y`) — treat `main`
as the source of truth going forward, and if you're picking up a session
on a differently-named branch, diff it against `main` first rather than
assuming it's current.

## Common Pitfalls

- **"Invalid redeclaration"**: check for duplicate type definitions across
  files with similar names.
- **Predicate macro errors**: avoid complex `#Predicate` expressions;
  filter in Swift instead (see SwiftData Usage above).
- `EntryStatus.todo.displayLabel` is `"On Deck"` in the UI but the stored
  rawValue is still `"To Do"` — don't assume the two match when reading
  copy or writing tests.
- **Two different dates decide where an entry appears.** Anything
  billing-related keys off `billingDate` (see "Billing date" above):
  `ExportView`, `CSVExporter.export*` month grouping, and `createInvoice`'s
  `since`/`until` in `CoachToolWriter`. But `SavedSearch.relevantDate` uses
  `completedAt ?? serviceDate` **for the `.done` category only**. So a done
  entry with a backdated `serviceDate` invoices in the right month yet
  disappears from a date search for that month, surfacing under its
  completion date instead. Bit us on 2026-09-06 backfilling Q1 work.
- **Marking done stamps `completedAt = Date()`** — today, not the day the work
  happened (`CoachToolExecutor.apply(_:to:)`, and the same in `EditEntryView`/
  `EntryListView`). Reverting to any other status clears it back to `nil`.
  Combined with the pitfall above, marking backfilled work done through
  `updateTaskStatus` files it under today and hides it from a search for the
  month it belongs to. **Use `setCompletion` instead** — it defaults
  `completedAt` to the task's own `serviceDate`, and takes `completedOn` for an
  explicit date. `updateTaskStatus` is still fine for work finished today.
  Note that `ExportView` bills **only Done lines not already on an invoice**
  (changed 2026-10-15, see below), so backfilled work left at `to_do` is
  skipped by an export, with a prompt listing what was left out.

- **`ExportView` has one billable list.** `selection` splits the in-scope
  lines (client, service date, service filter) into `billable` (Done, not on
  an invoice), `skippedNotDone` and `skippedInvoiced`. Every CSV mode, the PDF,
  Stats, the buttons' disabled state and the Preview read from it, and a new
  `Invoice` attaches only `billable`. Before this, exports re-billed invoiced
  lines and billed unfinished ones, and Preview showed the opposite of what
  exported. The service filter is an **exclude** list (`excludedServices`), not
  persisted, so a service missing from `Constants.services` still exports.
- **The invoice sequence was seeded with a placeholder and had no way back.**
  `InvoiceNumberManager` keeps one string in UserDefaults, seeded once by
  `ExportView.onAppear` with a hardcoded `"2025-1001"` and thereafter only ever
  incremented. `overwrite(_:)` existed but nothing called it, so when the
  generated series (`2025-1006`) diverged from the real books (`2026-0030`) there
  was no way to correct it inside the app. Worse, the QuickBooks CSV paths let
  `CSVExporter` consume a number internally and then saved the Invoice record
  with `number: nil` — the number was spent, written into the CSV that went to
  the client, and forgotten by the app. Fixed 2026-09-16: Settings has a "Next
  invoice number" field wired to `overwrite(_:)`, and the three QuickBooks export
  paths take the number themselves and store it on the record. The legacy
  (non-QuickBooks) CSV paths still pass `number: nil` on purpose — they never
  consume a number, and assigning one would burn the sequence on an export that
  does not carry it.

- **Re-exporting the same range does not make a second invoice, it moves the
  first one's entries.** `Entry.invoice` is to-one, so
  `inv.entriesList.append(contentsOf:)` re-points every entry off whatever
  invoice held it. Exporting a range three times leaves two empty invoice
  records and all the line items on the newest. The empties are safe to delete.

- **A CSV has no "Save to Files" in the iOS share sheet.** Handing a .csv to
  `UIActivityViewController` offers AirDrop, Messages, Notes and Copy but no
  file destination, so the only route to disk was Copy-then-paste into a folder.
  The PDF path already avoided this by using `DocumentExportPicker`
  (`UIDocumentPickerViewController(forExporting:)`). Added 2026-09-16: a "Save
  CSV to Files" button sets `csvToFiles`, and `deliverCSV(_:)` routes a single
  finished file to that picker instead of the share sheet. A multi-month run
  produces one CSV per month and still uses the share sheet, because the
  document picker exports one document.

- **`addTime` with a date does not always move the entry.** A job worked over
  several days is one entry with several time logs and one line on the invoice,
  so dragging `serviceDate` to each new log would carry every earlier hour
  forward with it — and a job straddling a month end would invoice in the wrong
  month. `addTime` therefore moves `serviceDate` only while the entry is still a
  single session (no existing time logs); once time has accumulated the entry
  stays anchored to where it started. `moveServiceDate` forces it either way,
  and a log landing outside the entry's own month is called out in the tool
  result rather than silently resolved — which month such a job bills in is a
  judgement call. Changed 2026-09-14; before that any dated `addTime` moved the
  entry unconditionally.

- **An entry's expense is a second charge on the same row.**
  `expenseAmount` + `expenseMarkup` (percent or flat) make `expenseTotal`, and
  `Invoice.total`, `getClientSummary` and the reports charts have always added
  it to `hours * rate`. The QuickBooks CSV and the PDF renderer did not, so a
  pass-through cost — ad spend, printing, a licence — showed in the app and
  vanished on the invoice. Fixed 2026-09-14: the CSV gives an expense its own
  line (quantity 1 at the expense total, matching how ad spend already reads on
  invoices QuickBooks has accepted), and the PDF names it in the description and
  counts it in the total.

  That fix was incomplete, and the gap showed up on the first real invoice: the
  CSV was right while `InvoiceDetailView`, `ClientDetailView`, the entry rows,
  the home and reports totals and three Coach reader fields still showed
  `hours * rate` — so a print invoice worth $2,680 displayed as $0.00 in the app
  meant to check it. The cause was `hours * rate` hand-written in two dozen
  places. **Use `Entry.billableAmount`** (added 2026-09-16, `hours * rate +
  expenseTotal`) anywhere money for an entry is rendered or summed; do not write
  the multiplication out again. Two deliberate exceptions: `CSVExporter` splits a
  mixed line into a time row and an expense row and needs the halves separately,
  and `StatsPageView.loggedTodayAmount` values time logs, where an entry-level
  expense does not belong.

- **`entry.detail` is the client-facing invoice line.** It becomes the
  `Description` / `ItemDescription` column via
  `CSVExporter.descriptionWithSubtasks`, so internal markers or batch
  prefixes in the description end up on the customer's invoice. `entry.notes`
  is searchable in `SearchView` but is not exported — that is where internal
  annotation belongs.

## External Links
- Support: https://ohnodesign.com/support
- Privacy: https://ohnodesign.com/privacy
- Website: https://ohnodesign.com
