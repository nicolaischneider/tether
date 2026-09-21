import ProcessKit
import SwiftUI

/// Add/edit form shown inline inside the menu-bar popover. Kept minimal: just a name and
/// the command. Other settings keep their defaults (interactive login shell, 500 log
/// lines, no working-directory/env overrides).
struct CommandEditorView: View {
    let model: AppModel
    let draftID: UUID
    let onClose: () -> Void

    @State private var draft: CommandDefinition
    @State private var validationMessage: String?

    private let isExisting: Bool

    init(model: AppModel, draftID: UUID, onClose: @escaping () -> Void) {
        self.model = model
        self.draftID = draftID
        self.onClose = onClose
        let initial = model.draft(draftID) ?? CommandDefinition(name: "", command: "")
        _draft = State(initialValue: initial)
        self.isExisting = model.commands.contains { $0.id == draftID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(isExisting ? "Edit Command" : "New Command")
                .font(.headline)

            VStack(alignment: .leading, spacing: 2) {
                Text("Name").font(.caption).foregroundStyle(.secondary)
                TextField("My server", text: $draft.name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Command").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(.caption, design: .monospaced).weight(.bold))
                        .foregroundStyle(.green)
                    TextField("python3 -m http.server 8765", text: $draft.command, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...4)
                        .font(.system(.callout, design: .monospaced))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 7)
                        .fill(Color(nsColor: .textBackgroundColor).opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(.quaternary)
                )
            }

            if let validationMessage {
                Label(validationMessage, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Cancel", role: .cancel) {
                    model.discardDraft(draftID)
                    onClose()
                }
                Spacer()
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!isValid)
            }
            .padding(.top, 2)
        }
        .padding(12)
        .task(id: draft.command) {
            validationMessage = await model.validate(draft.command)
        }
    }

    private var isValid: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty
            && !draft.command.trimmingCharacters(in: .whitespaces).isEmpty
    }

    private func save() {
        model.commitDraft(draft)
        onClose()
    }
}
