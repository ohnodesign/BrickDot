import Foundation

/// Tool definitions sent to the Anthropic API.
///
/// Split out of `AIService` so the schema and the executor can be read side by
/// side — every `name` here must have a matching `case` in `CoachToolExecutor`
/// or `CoachToolReader`, and a tier in `CoachToolPolicy`.
///
/// The small builders below exist for the type checker's benefit: a deeply
/// nested `[String: Any]` literal makes Swift's inference crawl (the reason the
/// old inline schema was littered with `as [String: Any]` casts).
enum CoachToolSchema {

    // MARK: - Builders

    private static func prop(_ type: String,
                             _ description: String,
                             values: [String]? = nil) -> [String: Any] {
        var d: [String: Any] = ["type": type, "description": description]
        if let values { d["enum"] = values }
        return d
    }

    private static func idArray(_ description: String) -> [String: Any] {
        let items: [String: Any] = ["type": "string"]
        return ["type": "array", "items": items, "description": description]
    }

    private static func tool(_ name: String,
                             _ description: String,
                             _ properties: [String: Any],
                             required: [String]) -> [String: Any] {
        let schema: [String: Any] = [
            "type": "object",
            "properties": properties,
            "required": required
        ]
        return ["name": name, "description": description, "input_schema": schema]
    }

    // MARK: - Read tools

    private static let findTasks = tool(
        "findTasks",
        """
        Search tasks and return matches with their ids. Use this FIRST whenever the \
        user refers to a task in words ("the Cobblestone SW16 photos") — never guess \
        an id. Searches description, service, notes and client name. Completed work \
        is excluded unless status is "done" or "any", so use those to answer questions \
        about finished or billed work.
        """,
        [
            "query": prop("string", "Free text to match against description, service, notes and client name."),
            "client": prop("string", "Optional client name to restrict the search to."),
            "status": prop("string", "Status filter. Defaults to open work only.",
                           values: ["to_do", "in_progress", "done", "open", "any"]),
            "since": prop("string", "Optional earliest service date, yyyy-MM-dd."),
            "until": prop("string", "Optional latest service date, yyyy-MM-dd."),
            "limit": prop("integer", "Maximum results to return. Defaults to 15.")
        ],
        required: []
    )

    private static let getTaskDetail = tool(
        "getTaskDetail",
        "Full detail for one task: every time log, every subtask, expenses, notes, and invoice state. Use before changing a task you are unsure about.",
        ["taskId": prop("string", "Task id from findTasks or the snapshot.")],
        required: ["taskId"]
    )

    private static let listClients = tool(
        "listClients",
        """
        Every client with its shortcode, rate and contact details. The shortcode         is the key that maps outside references to a client — work folders on         disk are named YYYY-MM-DD-<shortcode>-<description>, so this is how you         turn "2026-08-07-cs-photo-…" into Cobblestone Homes without guessing at         the name.
        """,
        [
            "query": prop("string", "Optional filter on name or shortcode. Omit for all clients.")
        ],
        required: []
    )

    private static let getClientSummary = tool(
        "getClientSummary",
        "Totals for a client over a date range: hours logged, task counts by status, how much logged work is not yet linked to an invoice (unlinked, which is not the same as unpaid), and invoiced_amount — work that is on an invoice, counted in the period the work was done rather than the period it was billed. Omit client to summarise every client.",
        [
            "client": prop("string", "Client name. Omit for all clients."),
            "since": prop("string", "Earliest service date, yyyy-MM-dd. Defaults to 30 days ago."),
            "until": prop("string", "Latest service date, yyyy-MM-dd. Defaults to today.")
        ],
        required: []
    )

    private static let listInvoices = tool(
        "listInvoices",
        """
        Invoices on record, newest first: number, title, date, client, and the         work attached to each. Use this to answer what has actually been billed,         and when. Note that an entry with no invoice attached is not necessarily         unbilled — invoicing may have happened outside the app — so report this         as "not linked to an invoice here", never as "unpaid".
        """,
        [
            "client": prop("string", "Optional client name filter."),
            "since": prop("string", "Earliest invoice date, yyyy-MM-dd."),
            "until": prop("string", "Latest invoice date, yyyy-MM-dd."),
            "limit": prop("integer", "Maximum invoices to return. Defaults to 20.")
        ],
        required: []
    )

    // MARK: - Write tools

    private static let addTime = tool(
        "addTime",
        """
        Log time against a task. Creates a dated time log and adds to the task's
        running total. Use date to record work that happened on an earlier day.

        This is how a job worked across several days accumulates: find the
        existing task and add each day's time to it, rather than creating a
        second task for the same job. Each day keeps its own time log, while the
        task stays one line on the invoice.

        The task's service date — the date it invoices under — moves to match
        the log only while the task is still a single session. Once time has
        accumulated across days the service date stays anchored, so later days
        do not drag earlier hours forward with them. Pass moveServiceDate to
        decide explicitly. If a log lands in a different month from the service
        date, the result says so: which month a multi-day job bills in is a
        judgement call, not something to settle silently.
        """,
        [
            "taskId": prop("string", "Task id from findTasks."),
            "minutes": prop("number", "Minutes to add. Use 120 for two hours. Rounded to the nearest 15 minutes, minimum 15."),
            "date": prop("string", "Day the work happened, yyyy-MM-dd. Defaults to today."),
            "moveServiceDate": prop("boolean", "Force the task's service date to match this log, or force it to stay put. Omit to let it move only while the task is still a single session."),
            "note": prop("string", "Optional short note stored on the time log, e.g. what was done that day.")
        ],
        required: ["taskId", "minutes"]
    )

    private static let addSubtask = tool(
        "addSubtask",
        "Add a subtask to a task. Set done to true when logging something already finished.",
        [
            "taskId": prop("string", "Task id from findTasks."),
            "title": prop("string", "Subtask title."),
            "done": prop("boolean", "Whether the subtask is already complete. Defaults to false."),
            "minutes": prop("number", "Optional minutes attributed to this subtask.")
        ],
        required: ["taskId", "title"]
    )

    private static let updateSubtask = tool(
        "updateSubtask",
        "Tick or untick an existing subtask, matched by title within its parent task.",
        [
            "taskId": prop("string", "Parent task id."),
            "title": prop("string", "Existing subtask title (matched case-insensitively, partial allowed)."),
            "done": prop("boolean", "New completion state.")
        ],
        required: ["taskId", "title", "done"]
    )

    private static let createTask = tool(
        "createTask",
        """
        Create a new task for a client. Only use when nothing existing fits —         search with findTasks first.

        Unless the user says what state the task is in, it is filed as a Quick         Capture: an unreviewed note that shows a Quick Capture badge and collects         in its own section, so it is easy to find and sort out later. Pass status         only when the user actually specifies one ("add a todo for…", "log that as         done"), which files it as an ordinary task instead. Any later edit clears         the Quick Capture flag automatically.
        """,
        [
            "client": prop("string", "Client name. Must match an existing client."),
            "description": prop("string", "What the task is."),
            "notes": prop("string", "Internal notes. Searchable in the app but never exported to an invoice or CSV, so batch markers and provenance belong here rather than in description."),
            "service": prop("string", "Service category, e.g. PHOTO, WEB, DESIGN. Defaults to the client's usual."),
            "minutes": prop("number", "Optional time to log immediately, in minutes. Rounded to the nearest 15 minutes, minimum 15."),
            "serviceDate": prop("string", "Day the work happened, yyyy-MM-dd. Defaults to today. Work bills on this date unless it bills on completion, so set it when back-filling past work."),
            "billOnCompletion": prop("boolean", "Bill on the completion date instead of the service date (e.g. a brochure billed once finished). Omit to use the service's default from Settings."),
            "rate": prop("number", "Hourly rate for this task. Defaults to the client's rate. For a fixed-price item, set rate to the price and minutes to 60."),
            "expenseAmount": prop("number", "Optional pass-through cost on this task, such as ad spend or printing, before markup."),
            "expenseMarkup": prop("number", "Markup on the expense. Defaults to 0."),
            "expenseMarkupIsPercent": prop("boolean", "True treats expenseMarkup as a percentage, false as a flat figure. Defaults to true."),
            "dueDate": prop("string", "Optional due date, yyyy-MM-dd."),
            "status": prop("string", "Initial status. Pass ONLY if the user specified one — omitting it files the task as a Quick Capture.",
                           values: ["to_do", "in_progress", "done"]),
            "quickCapture": prop("boolean", "Override the default. Omit unless the user explicitly asks for or against a Quick Capture.")
        ],
        required: ["client", "description"]
    )

    private static let updateTaskStatus = tool(
        "updateTaskStatus",
        "Change the status of one or more tasks.",
        [
            "taskIds": idArray("Task ids to update."),
            "status": prop("string", "New status.", values: ["to_do", "in_progress", "done"])
        ],
        required: ["taskIds", "status"]
    )

    private static let starTasks = tool(
        "starTasks",
        "Star tasks for today's plan. A star means the user has picked the task for today; starred tasks show a star in the entry list and can be isolated with the Starred filter.",
        ["taskIds": idArray("Task ids to star.")],
        required: ["taskIds"]
    )

    private static let unstarTasks = tool(
        "unstarTasks",
        "Remove the star from tasks, taking them off today's plan. Does not change status.",
        ["taskIds": idArray("Task ids to unstar.")],
        required: ["taskIds"]
    )

    private static let updateDueDate = tool(
        "updateDueDate",
        "Set or shift the due date on tasks. Use dueDate for an absolute date, or shift for a relative change.",
        [
            "taskIds": idArray("Task ids to update."),
            "dueDate": prop("string", "Absolute due date, yyyy-MM-dd."),
            "shift": prop("string", "Relative shift.", values: ["tomorrow", "nextWeek", "clear"])
        ],
        required: ["taskIds"]
    )

    private static let setTaskNotes = tool(
        "setTaskNotes",
        """
        Set or add to the internal notes on tasks. Notes are searchable in the         app but are never exported to an invoice or CSV, so this is where         internal annotation belongs — the description becomes the client-facing         invoice line and must stay clean.
        """,
        [
            "taskIds": idArray("Task ids to update."),
            "notes": prop("string", "Note text."),
            "replace": prop("boolean", "Replace existing notes instead of appending on a new line. Defaults to false.")
        ],
        required: ["taskIds", "notes"]
    )

    private static let startTimer = tool(
        "startTimer",
        "Start the running timer on a task and set it in progress.",
        ["taskId": prop("string", "Task id from findTasks.")],
        required: ["taskId"]
    )

    private static let stopTimer = tool(
        "stopTimer",
        "Stop the running timer on a task and log the elapsed time.",
        ["taskId": prop("string", "Task id from findTasks.")],
        required: ["taskId"]
    )

    private static let bulkUpdate = tool(
        "bulkUpdate",
        "Apply different changes to different tasks in one call. Use when tasks need different updates simultaneously.",
        [
            "updates": [
                "type": "array",
                "description": "One entry per task.",
                "items": [
                    "type": "object",
                    "properties": [
                        "taskId": prop("string", "Task id."),
                        "star": prop("boolean", "Star this task."),
                        "unstar": prop("boolean", "Unstar this task."),
                        "dueDate": prop("string", "Absolute due date, yyyy-MM-dd."),
                        "shift": prop("string", "Relative due date shift.",
                                      values: ["tomorrow", "nextWeek", "clear"]),
                        "status": prop("string", "New status.",
                                       values: ["to_do", "in_progress", "done"])
                    ] as [String: Any],
                    "required": ["taskId"]
                ] as [String: Any]
            ] as [String: Any]
        ],
        required: ["updates"]
    )

    private static let createClient = tool(
        "createClient",
        "Add a new client. Check the existing client list first — never create a near-duplicate of one that already exists under a slightly different name.",
        [
            "name": prop("string", "Client name as it should appear on invoices."),
            "rate": prop("number", "Default hourly rate. Defaults to the app's standard rate."),
            "contactName": prop("string", "Main contact person."),
            "email": prop("string", "Contact email."),
            "phone": prop("string", "Contact phone."),
            "address": prop("string", "Billing address."),
            "shortcode": prop("string", "Short label used in lists, e.g. CS for Cobblestone.")
        ],
        required: ["name"]
    )

    private static let createInvoice = tool(
        "createInvoice",
        """
        Draw uninvoiced work for a client into a new invoice record and assign it         the next sequential invoice number. Marks those entries as billed. Give         either a date range or explicit taskIds. This does NOT render a PDF or         send anything — it creates the record the app's Export screen then works         from. The invoice number is consumed permanently, so confirm the client         and the range before calling.
        """,
        [
            "client": prop("string", "Client name. Must match an existing client."),
            "since": prop("string", "Earliest service date to include, yyyy-MM-dd."),
            "until": prop("string", "Latest service date to include, yyyy-MM-dd."),
            "taskIds": idArray("Specific task ids to invoice instead of a date range."),
            "title": prop("string", "Invoice title. Defaults to a label built from the date range.")
        ],
        required: ["client"]
    )


    private static let updateTask = tool(
        "updateTask",
        """
        Edit the fields of an existing task: its description (the client-facing
        invoice line), service category, rate, hours, service date, or which
        client it belongs to. Only the fields you pass are changed — everything
        else is left alone. Use this to rename a task, correct a wrong date, or
        price a fixed-fee item (rate 400 with hours 1 bills $400 flat).

        Time logs are not touched. Setting hours overwrites the task's total
        directly; use addTime when you want a dated time log as well.

        A task already attached to an invoice is refused unless allowInvoiced is
        true. That work has been billed, and rewriting it silently makes the
        invoice on file and the record disagree.
        """,
        [
            "taskIds": idArray("Task ids to update."),
            "description": prop("string", "New description. This is what prints on the invoice, so keep it clean — internal markers belong in notes."),
            "service": prop("string", "New service category, e.g. PHOTO, WEB, DESIGN."),
            "rate": prop("number", "New hourly rate. For a fixed-price item, set rate to the price and hours to 1."),
            "hours": prop("number", "New total hours, replacing the current total. Rounded to the nearest 0.25."),
            "serviceDate": prop("string", "Day the work happened, yyyy-MM-dd. Work bills on this date unless billOnCompletion is set."),
            "client": prop("string", "Move the task to a different client. Must match an existing client."),
            "billOnCompletion": prop("boolean", "Bill this line on its completion date instead of its service date."),
            "allowInvoiced": prop("boolean", "Permit editing a task already attached to an invoice. Defaults to false.")
        ],
        required: ["taskIds"]
    )

    private static let setCompletion = tool(
        "setCompletion",
        """
        Mark tasks done or not done, with control over the completion date.

        updateTaskStatus stamps the completion date as today, and BrickDot's Done
        view sorts by completion date rather than service date — so work finished
        in February but marked done in September files under September and
        vanishes from a February search. This tool defaults the completion date
        to the task's own service date, which is what back-filled work needs.
        Pass completedOn to set it explicitly.
        """,
        [
            "taskIds": idArray("Task ids to update."),
            "done": prop("boolean", "True to mark done, false to reopen as to do."),
            "completedOn": prop("string", "Completion date, yyyy-MM-dd. Defaults to the task's service date. Ignored when done is false."),
            "alsoSetServiceDate": prop("boolean", "Also move the service date to completedOn. Defaults to false.")
        ],
        required: ["taskIds", "done"]
    )

    private static let setExpense = tool(
        "setExpense",
        """
        Set the expense on tasks — a pass-through cost such as ad spend, printing
        or a stock licence, with an optional markup. The expense is charged on
        top of any hours on the same task, so a task can carry both. For a cost
        billed straight through at what it cost, set amount and leave markup at 0.
        """,
        [
            "taskIds": idArray("Task ids to update."),
            "amount": prop("number", "Cost before markup. Pass 0 to clear the expense."),
            "markup": prop("number", "Markup added on top. Defaults to 0."),
            "markupIsPercent": prop("boolean", "True treats markup as a percentage of amount, false as a flat figure. Defaults to true."),
            "allowInvoiced": prop("boolean", "Permit editing a task already attached to an invoice. Defaults to false.")
        ],
        required: ["taskIds", "amount"]
    )

    private static let setQuickCapture = tool(
        "setQuickCapture",
        """
        Pin tasks into the Quick Captures section, or clear them out of it.
        Clearing the flag is how a reviewed capture leaves the review queue. Any
        other edit clears it automatically, so this is mainly for putting a task
        back into the queue or tidying one out of it without changing anything else.
        """,
        [
            "taskIds": idArray("Task ids to update."),
            "quickCapture": prop("boolean", "True to file as a Quick Capture, false to clear the badge.")
        ],
        required: ["taskIds", "quickCapture"]
    )

    private static let updateClient = tool(
        "updateClient",
        """
        Edit an existing client's name, rate, shortcode or contact details. Only
        the fields you pass are changed. Changing the rate sets the default for
        new work — it does not reprice work already logged.
        """,
        [
            "client": prop("string", "Existing client name to edit."),
            "name": prop("string", "New name, as it should appear on invoices."),
            "rate": prop("number", "New default hourly rate."),
            "contactName": prop("string", "Main contact person."),
            "email": prop("string", "Contact email."),
            "phone": prop("string", "Contact phone."),
            "businessPhone": prop("string", "Business phone."),
            "address": prop("string", "Billing address."),
            "shortcode": prop("string", "Short label used in lists and in work folder names on disk.")
        ],
        required: ["client"]
    )

    // MARK: - Exposed set

    /// Read tools run without confirmation and never mutate the store.
    static let readToolNames: Set<String> = ["findTasks", "getTaskDetail", "getClientSummary", "listClients", "listInvoices"]

    /// Refused over the Claude bridge. In the app these stop for a tap; the
    /// bridge has no confirmation UI, and burning an invoice number — or marking
    /// work billed — with nobody looking is not a mistake you can quietly undo.
    static let appOnlyToolNames: Set<String> = ["createInvoice"]

    static let all: [[String: Any]] = [
        findTasks, getTaskDetail, getClientSummary, listClients, listInvoices,
        addTime, addSubtask, updateSubtask, createTask, createClient, createInvoice,
        updateTaskStatus, starTasks, unstarTasks, updateDueDate, setTaskNotes,
        startTimer, stopTimer, bulkUpdate,
        updateTask, setCompletion, setExpense, setQuickCapture, updateClient
    ]
}
