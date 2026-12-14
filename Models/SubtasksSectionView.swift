import SwiftUI
import SwiftData

/// A template subtask while the template editor is open. Nothing is written to
/// the store until Save, so Cancel really does discard.
struct TemplateSubtaskDraft: Identifiable, Hashable {
    let id = UUID()
    var title: String
    /// The stored row this draft edits; nil for a subtask added in this session.
    var existingID: PersistentIdentifier?
}

/// The subtask list in `EntryTemplateEditorView`, editing drafts only.
struct SubtasksSectionView: View {
    @Environment(\.appTheme) private var theme
    @Binding var drafts: [TemplateSubtaskDraft]

    @State private var newTitle: String = ""

    var body: some View {
        Section {
            if drafts.isEmpty {
                Text("No subtasks yet").foregroundStyle(theme.secondaryText)
            }
            ForEach($drafts) { $draft in
                TextField("Subtask", text: $draft.title)
                    .contextMenu {
                        Button { move(draft.id, by: -1) } label: { Label("Move Up", systemImage: "arrow.up") }
                        Button { move(draft.id, by: 1) } label: { Label("Move Down", systemImage: "arrow.down") }
                        Divider()
                        Button(role: .destructive) { drafts.removeAll { $0.id == draft.id } } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
            }
            .onMove { drafts.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { drafts.remove(atOffsets: $0) }

            HStack {
                TextField("New subtask", text: $newTitle)
                    .onSubmit(add)
                Button(action: add) {
                    Label("Add", systemImage: "plus")
                }
                .disabled(newTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } header: {
            HStack {
                Text("Subtasks")
                Spacer()
                if !drafts.isEmpty {
                    Text("\(drafts.count)")
                        .foregroundStyle(theme.secondaryText)
                    EditButton()
                        .font(.body)
                        .textCase(nil)
                }
            }
        } footer: {
            Text("Each new entry from this template starts with these subtasks, in this order.")
        }
    }

    private func add() {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        withAnimation { drafts.append(TemplateSubtaskDraft(title: title)) }
        newTitle = ""
    }

    private func move(_ id: UUID, by offset: Int) {
        guard let idx = drafts.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + offset
        guard drafts.indices.contains(target) else { return }
        withAnimation { drafts.swapAt(idx, target) }
    }
}
