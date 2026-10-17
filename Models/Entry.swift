import Foundation
import SwiftData

@Model
final class Entry {
    var serviceDate: Date = Date()
    var service: String = ""
    var detail: String = ""
    var notes: String = ""
    var hours: Double = 0
    var rate: Double = 0
    var client: Client?
    var invoice: Invoice?
    var statusRaw: String = "To Do"
    var timerStartedAt: Date?
    var isImportant: Bool = false
    var isQuickAdd: Bool = false
    // First-run starter todo: SetupAction rawValue ("profile", "services", …)
    // that deep-links the row to an app section. Nil for normal entries.
    var setupAction: String? = nil
    var dueDate: Date? = nil
    /// The day this entry's due date last earned it an automatic star. An item
    /// is starred once when its due date arrives; this stops the daily
    /// roll-forward (and a second device) from re-starring something Michael
    /// unstarred. See `DailyPlan.rollForward`.
    var autoStarredOn: Date? = nil
    /// Which date this line bills on — see `billingDate`. New entries take
    /// their service's default (`Constants.billsOnCompletion`).
    var billOnCompletion: Bool = false

    /// True for line items imported from a QuickBooks invoice CSV. These are a
    /// billing record, not work to do: they exist so an invoice can be opened
    /// and checked against what was actually billed. Every regular list, count,
    /// chart and Coach query filters them out — see `Entry.workOnly(_:)` and the
    /// `#Predicate` in the fetch sites. Only InvoiceDetailView, Backup and
    /// Export see them.
    var isBillingRecord: Bool = false

    var expenseAmount: Double = 0
    var expenseMarkup: Double = 0
    var expenseMarkupIsPercent: Bool = true

    // Communication fields (only used when service == "COMM")
    var commChannel: String? = nil      // "email", "phone", "text", "chat"
    var commDirection: String? = nil    // "needsReply", "awaitingResponse"
    var commContact: String? = nil      // contact name or number

    /// What this entry is worth: time plus any pass-through expense.
    ///
    /// There is one of these because there used not to be. `hours * rate` was
    /// written out by hand in two dozen places, and when expenses arrived only
    /// some of them were updated — so an expense-only line showed its real value
    /// on the QuickBooks CSV and $0.00 on the invoice screen that was supposed to
    /// check it. Anything that renders or sums money for an entry uses this.
    var billableAmount: Double { hours * rate + expenseTotal }

    /// The date this line bills on, and so the month it belongs to: the
    /// service date, or — for work billed when finished, like a brochure —
    /// the completion date. An unfinished bill-on-completion entry has no
    /// billing date yet; it falls back to the service date only so callers
    /// always get one, and isn't billable anyway until it's Done.
    ///
    /// Everything that decides *which month* a line bills in uses this. Before
    /// it existed the toggle only changed the date printed on the line, while
    /// exports and invoices still chose the month by service date — so a
    /// brochure started in October and finished in November fell between the
    /// two months' exports.
    var billingDate: Date { billOnCompletion ? (completedAt ?? serviceDate) : serviceDate }

    var expenseTotal: Double {
        if expenseMarkupIsPercent {
            return expenseAmount * (1 + expenseMarkup / 100)
        } else {
            return expenseAmount + expenseMarkup
        }
    }

    var createdAt: Date = Date()
    var completedAt: Date? = nil

    @Relationship(deleteRule: .cascade, inverse: \TimeLog.entry)
    var timeLogs: [TimeLog]? = []

    @Relationship(deleteRule: .cascade, inverse: \Subtask.parent)
    var subtasks: [Subtask]? = []

    /// The one filter every regular list uses. Imported invoice line items are
    /// billing records, not work, so they stay out of lists, counts and charts.
    ///
    /// Deliberately a Swift filter over a fetched array rather than a
    /// `#Predicate` on the `@Query`. Filtering in the query looks tidier and
    /// hangs the app: with a predicate on these queries, pushing
    /// InvoiceDetailView locked the main thread hard enough that the app stopped
    /// answering the accessibility API, on an invoice with no line items at all.
    /// Same views, same data, predicate removed — fine. Whatever SwiftData is
    /// doing there, an O(n) pass over a few hundred entries is not worth it.
    ///
    /// There is no `Predicate` version of this, on purpose. The first attempt at
    /// this filter was a `#Predicate` on the `@Query` declarations, which hung
    /// the app. The second kept a shared `static let` predicate for the one-shot
    /// `FetchDescriptor` fetches on the theory that only the reactive path was
    /// affected — and those fetches then silently returned zero rows, which
    /// blinded every Coach tool without erroring. Twice is enough: this model
    /// and `#Predicate` do not get along, so the filter lives in Swift and only
    /// in Swift.
    static func workOnly(_ entries: [Entry]) -> [Entry] {
        entries.filter { !$0.isBillingRecord }
    }

    var status: EntryStatus {
        get { EntryStatus(rawValue: statusRaw) ?? .todo }
        set { statusRaw = newValue.rawValue }
    }

    /// Never reads `client?.name` directly — that traps when the Client's row is
    /// gone (a delete merged from another device, or a half-imported store), and
    /// it took down the entry list. Resolved through the store instead, which
    /// only knows about rows that exist. See ClientInfoCache.
    var clientName: String {
        guard let client, let context = modelContext else { return "Unknown" }
        return ClientInfoCache.info(for: client.persistentModelID, in: context)?.name ?? "Unknown"
    }

    /// Round-trippable, session-stable id for AI Coach tool calls, derived from
    /// the SwiftData persistent id. Computed — there is NO stored field, so it
    /// requires no migration and (unlike a stored UUID) never rewrites every
    /// record into CloudKit. Matched by re-deriving it on lookup.
    var coachID: String? {
        (try? JSONEncoder().encode(persistentModelID))?.base64EncodedString()
    }

    /// Row-display name: starter setup todos have no client, so label them
    /// instead of showing "Unknown".
    var displayClientName: String {
        setupAction != nil ? "Getting Started" : clientName
    }
    /// Same hazard as `clientName` — resolved through the store, not the
    /// relationship.
    var clientRate: Double {
        guard let client, let context = modelContext else { return 0 }
        return ClientInfoCache.info(for: client.persistentModelID, in: context)?.rate ?? 0
    }
    /// The client's short tag ("CS", "SVEC"), or its name when it has none.
    /// Same hazard as `clientName`.
    var clientShortLabel: String {
        guard let client, let context = modelContext,
              let info = ClientInfoCache.info(for: client.persistentModelID, in: context) else { return "Unknown" }
        let code = info.shortcode.trimmingCharacters(in: .whitespaces)
        return code.isEmpty ? info.name : code.uppercased()
    }

    // Non-optional accessors for CloudKit-optional arrays
    var timeLogsList: [TimeLog] {
        get { timeLogs ?? [] }
        set { timeLogs = newValue }
    }
    var subtasksList: [Subtask] {
        get { subtasks ?? [] }
        set { subtasks = newValue }
    }

    init(serviceDate: Date = Date(),
         service: String = "",
         detail: String = "",
         hours: Double = 0,
         rate: Double = 0,
         client: Client? = nil,
         status: EntryStatus = .todo,
         timerStartedAt: Date? = nil,
         createdAt: Date = Date(),
         completedAt: Date? = nil,
         invoice: Invoice? = nil,
         isImportant: Bool = false,
         notes: String = "",
         dueDate: Date? = nil,
         billOnCompletion: Bool? = nil
    ) {
        self.serviceDate = serviceDate
        self.service = service
        self.detail = detail
        self.notes = notes
        self.hours = hours
        self.rate = rate
        self.client = client
        self.statusRaw = status.rawValue
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.timerStartedAt = timerStartedAt
        self.invoice = invoice
        self.isImportant = isImportant
        self.dueDate = dueDate
        // nil = the service's default, so every way of creating an entry
        // (Quick Capture, Coach, the bridge) picks it up without asking.
        self.billOnCompletion = billOnCompletion ?? Constants.billsOnCompletion(service)
    }

    /// Any manual change to a Quick Capture entry means it's no longer a raw,
    /// unreviewed capture — unpins it from the Home "Quick Captures" section.
    func markModified() {
        if isQuickAdd {
            isQuickAdd = false
        }
    }
}
