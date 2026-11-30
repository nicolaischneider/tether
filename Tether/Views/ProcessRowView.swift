import ProcessKit
import SwiftUI

/// A single command row: status dot, name, live status, and a start/stop control, plus a
/// context menu for restart / log / edit / delete.
struct ProcessRowView: View {
    let model: AppModel
    let definition: CommandDefinition
    let state: ProcessState?
    let onEdit: (CommandDefinition) -> Void

    @Environment(\.openWindow) private var openWindow

    private var isActive: Bool { state?.isActive ?? false }

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(state?.indicatorColor ?? .secondary)
                .frame(width: 9, height: 9)

            VStack(alignment: .leading, spacing: 1) {
                Text(definition.name)
                    .font(.body)
                    .lineLimit(1)
                statusLine
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer()

            if isActive {
                Button {
                    model.stop(definition.id)
                } label: {
                    Image(systemName: "stop.fill")
                }
                .buttonStyle(.borderless)
                .help("Stop")
            } else {
                Button {
                    model.start(definition)
                } label: {
                    Image(systemName: "play.fill")
                }
                .buttonStyle(.borderless)
                .help("Run")
            }

            Menu {
                rowActions
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Actions")
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onEdit(definition) }
        .contextMenu { rowActions }
    }

    @ViewBuilder
    private var rowActions: some View {
        if isActive {
            Button("Restart") { model.restart(definition) }
        }
        Button("Show Logs") { openWindow(id: "log", value: definition.id) }
        Button("Edit…") { onEdit(definition) }
        Divider()
        Button("Delete", role: .destructive) { model.delete(definition) }
    }

    @ViewBuilder
    private var statusLine: some View {
        if let since = state?.runningSince {
            // Auto-updating relative uptime.
            Text("Running · \(since, style: .relative)")
        } else if let state {
            Text(state.summary)
        } else {
            Text("Idle")
        }
    }
}
