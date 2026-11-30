import AppKit
import ProcessKit
import SwiftUI

/// A live view of one process's bounded output ring buffer: monospaced, auto-scrolling,
/// with copy-all. Opened per process id from a row's context menu.
struct LogView: View {
    let model: AppModel
    let processID: UUID?

    @State private var lines: [String] = []

    private var title: String {
        guard let processID,
              let definition = model.displayedCommands.first(where: { $0.id == processID })
        else { return "Log" }
        return definition.name
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                            Text(line.isEmpty ? " " : line)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(index)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: lines.count) {
                    if let last = lines.indices.last {
                        withAnimation(.linear(duration: 0.1)) { proxy.scrollTo(last, anchor: .bottom) }
                    }
                }
            }
        }
        .frame(minWidth: 480, minHeight: 300)
        .navigationTitle(title)
        .toolbar {
            ToolbarItem {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
                } label: {
                    Label("Copy All", systemImage: "doc.on.doc")
                }
                .disabled(lines.isEmpty)
            }
        }
        .task(id: processID) {
            guard let processID else { return }
            // Poll the ring buffer while the window is open.
            while !Task.isCancelled {
                lines = await model.output(for: processID)
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
    }
}
