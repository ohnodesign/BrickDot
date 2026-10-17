import SwiftUI
import SwiftData

/// Creates (`template == nil`) or edits a client's entry template.
///
/// Edits a draft and writes only on Save. The previous editor bound straight to
/// the model and saved each subtask change as it happened, so Cancel could not
/// undo a subtask add, delete or reorder, and Save only lit up when the subtask
/// count changed. Callers supply the NavigationStack.
struct EntryTemplateEditorView: View {
    @Environment(\.modelContext) private var ctx
    @Environment(\.appTheme) private var theme

    let client: Client
    let template: EntryTemplate?
    var onDone: () -> Void

    @State private var draft = Snapshot()
    @State private var original: Snapshot? = nil
    @State private var confirmDiscard = false

    /// Everything the editor can change, so "has changes" is one comparison.
    private struct Snapshot: Equatable {
        var name = ""
        var service = ""
        var detail = ""
        var notes = ""
        var defaultHours: Double = 0
        var subtasks: [TemplateSubtaskDraft] = []

        static func == (a: Snapshot, b: Snapshot) -> Bool {
            a.name == b.name && a.service == b.service && a.detail == b.detail &&
            a.notes == b.notes && a.defaultHours == b.defaultHours &&
            a.subtasks.map(\.title) == b.subtasks.map(\.title) &&
            a.subtasks.map(\.existingID) == b.subtasks.map(\.existingID)
        }
    }

    private var hasChanges: Bool { original.map { $0 != draft } ?? false }
    private var nameIsEmpty: Bool { draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// The service list, plus the template's own service if it has since been
    /// removed from Settings, so the picker never shows blank.
    private var serviceOptions: [String] {
        var list = Constants.services
        if !draft.service.isEmpty, !list.contains(draft.service) { list.append(draft.service) }
        return list
    }

    var body: some View {
        Form {
            Section {
                TextField("Template Name", text: $draft.name)
                Picker("Service", selection: $draft.service) {
                    ForEach(serviceOptions, id: \.self) { Text($0).tag($0) }
                }
                HStack {
                    Text("Default Hours")
                    Spacer()
                    TextField("0", value: $draft.defaultHours, format: .number.precision(.fractionLength(0...2)))
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 100)
                }
            } header: {
                Text("Template")
            }

            Section {
                TextField("Description", text: $draft.detail, axis: .vertical)
                    .lineLimit(1...4)
                TextField("Notes", text: $draft.notes, axis: .vertical)
                    .lineLimit(2...6)
            } header: {
                Text("New Entries Start With")
            } footer: {
                Text("The description becomes the invoice line. Notes stay internal.")
            }

            SubtasksSectionView(drafts: $draft.subtasks)
        }
        .navigationTitle(template == nil ? "New Template" : "Edit Template")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    if hasChanges { confirmDiscard = true } else { onDone() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .fontWeight(.semibold)
                    .disabled(nameIsEmpty || (template != nil && !hasChanges))
            }
        }
        .interactiveDismissDisabled(hasChanges)
        .confirmationDialog("Discard changes to this template?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { onDone() }
            Button("Keep Editing", role: .cancel) { }
        }
        .onAppear(perform: load)
    }

    private func load() {
        guard original == nil else { return }
        var s = Snapshot()
        if let t = template {
            s.name = t.name
            s.service = t.service
            s.detail = t.detail
            s.notes = t.notes
            s.defaultHours = t.defaultHours
            s.subtasks = t.fetchOrderedSubtasks(in: ctx).map {
                TemplateSubtaskDraft(title: $0.title, existingID: $0.persistentModelID)
            }
        } else {
            s.service = Constants.services.first ?? ""
        }
        draft = s
        original = s
    }

    private func save() {
        let t: EntryTemplate
        if let template {
            t = template
        } else {
            t = EntryTemplate()
            // Insert before wiring relationships: doing it the other way round
            // trips a SwiftData assertion.
            ctx.insert(t)
            t.client = client
        }
        t.name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        t.service = draft.service
        t.detail = draft.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        t.notes = draft.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        t.defaultHours = BillableHours.rounded(max(0, draft.defaultHours))

        // Reconcile subtasks: blank drafts count as deleted.
        let kept = draft.subtasks.filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let keptIDs = Set(kept.compactMap(\.existingID))
        let stored = template == nil ? [] : t.fetchOrderedSubtasks(in: ctx)
        for row in stored where !keptIDs.contains(row.persistentModelID) {
            ctx.delete(row)
        }
        for (idx, d) in kept.enumerated() {
            let title = d.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if let id = d.existingID, let row = stored.first(where: { $0.persistentModelID == id }) {
                if row.title != title { row.title = title }
                if row.order != idx { row.order = idx }
            } else {
                let row = TemplateSubtask(title: title, order: idx)
                ctx.insert(row)
                t.subtasksList.append(row)
            }
        }

        try? ctx.save()
        onDone()
    }
}

#Preview {
    let container = try! ModelContainer(
        for: Client.self, EntryTemplate.self, TemplateSubtask.self,
        configurations: ModelConfiguration(isStoredInMemoryOnly: true)
    )
    let client = Client(name: "Acme Corp", rate: 0)
    container.mainContext.insert(client)
    return NavigationStack {
        EntryTemplateEditorView(client: client, template: nil, onDone: {})
    }
    .modelContainer(container)
}
