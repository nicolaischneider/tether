import AppKit
import ProcessKit
import SwiftUI

/// The popover-style content of the menu bar item: the command library, an ad-hoc run
/// field, and a footer.
///
/// The list is driven by the view's own `@State`, refreshed on appear and polled while
/// the popover is open, rather than by observing `AppModel` directly: `MenuBarExtra`'s
/// content does not reliably re-render on external `@Observable` changes, so the library
/// would otherwise appear empty until some local state change forced a redraw.
struct MenuContentView: View {
    let model: AppModel

    @State private var editingID: UUID?
    @State private var visibleCommands: [CommandDefinition] = []
    @State private var visibleStates: [UUID: ProcessState] = [:]
    @State private var adHocText: String = ""
    /// Measured height of the command list's content. `ScrollView` has no intrinsic
    /// height, and `MenuBarExtra`'s window sizes itself before the scroll content
    /// reports one — which collapsed the list to a single row on first open. Measuring
    /// the content and pinning an explicit height makes the first paint correct.
    @State private var listContentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let editingID {
                CommandEditorView(model: model, draftID: editingID) {
                    self.editingID = nil
                    refresh()
                }
            } else {
                commandList
                Divider()
                adHocField
                Divider()
                footer
            }
        }
        .frame(width: 340)
        .onAppear(perform: refresh)
        .task { await pollWhileOpen() }
    }

    private var header: some View {
        HStack {
            Text("Tether")
                .font(.headline)
            Spacer()
            Text(runningSummary)
                .font(.caption)
                .foregroundStyle(visibleStates.values.contains { $0.isActive } ? .green : .secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var commandList: some View {
        if visibleCommands.isEmpty {
            Text("No commands yet. Add one below, or type an ad-hoc command.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        } else {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(visibleCommands) { definition in
                        ProcessRowView(
                            model: model,
                            definition: definition,
                            state: visibleStates[definition.id],
                            onEdit: { edit($0) }
                        )
                        .padding(.horizontal, 12)
                    }
                }
                .padding(.vertical, 4)
                // The scroll content is proposed an unconstrained height, so this
                // reports the full natural height even while the frame below is still
                // collapsed — which is what lets the first measurement correct it.
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    listContentHeight = height
                }
            }
            .frame(height: listContentHeight > 0 ? min(listContentHeight, 320) : nil)
        }
    }

    private var adHocField: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(.caption, design: .monospaced).weight(.bold))
                    .foregroundStyle(.green)
                TextField("run a command…", text: $adHocText)
                    .textFieldStyle(.plain)
                    .font(.system(.callout, design: .monospaced))
                    .onSubmit(runAdHoc)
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

            Button("Run", action: runAdHoc)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(adHocText.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var footer: some View {
        HStack {
            Button {
                editingID = model.newDraft()
            } label: {
                Label("Add Command", systemImage: "plus")
            }
            .buttonStyle(.borderless)

            Spacer()

            Button("Quit Tether") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var runningSummary: String {
        let running = visibleStates.values.filter { $0.isActive }.count
        return running == 0 ? "Idle" : "\(running) running"
    }

    private func edit(_ definition: CommandDefinition) {
        editingID = model.beginEditing(definition)
    }

    private func runAdHoc() {
        model.adHocCommand = adHocText
        model.runAdHoc()
        adHocText = ""
        refresh()
    }

    /// Snapshots the model into local state so the list reflects it immediately.
    private func refresh() {
        visibleCommands = model.displayedCommands
        visibleStates = model.states
    }

    /// Keeps the list and status dots current while the popover is open.
    private func pollWhileOpen() async {
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
    }
}
