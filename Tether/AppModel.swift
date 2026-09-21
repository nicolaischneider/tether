import Foundation
import Observation
import ProcessKit
import SwiftUI

/// The app-shell bridge between SwiftUI and ProcessKit.
///
/// Holds no process logic itself: it owns the `ProcessManager` actor, `CommandStore`, and
/// `ShellEnvironment`, mirrors their state onto the main actor for the views, and
/// forwards user actions. All the real work lives in ProcessKit.
@MainActor
@Observable
final class AppModel {
    private let shell = ShellEnvironment()
    private let store = CommandStore()
    let manager: ProcessManager

    /// The saved command library.
    var commands: [CommandDefinition] = []
    /// Transient ad-hoc commands that are currently active but not saved. Kept so running
    /// ad-hoc processes are visible and stoppable; pruned once they exit.
    var transients: [CommandDefinition] = []
    /// Live process states, keyed by definition id.
    var states: [UUID: ProcessState] = [:]
    /// The ad-hoc command field's text.
    var adHocCommand: String = ""
    /// Draft definitions being edited in an editor window, keyed by id.
    var drafts: [UUID: CommandDefinition] = [:]

    /// Everything to show in the list: the saved library plus any live ad-hoc commands.
    var displayedCommands: [CommandDefinition] {
        commands + transients.filter { transient in
            !commands.contains { $0.id == transient.id }
        }
    }

    init() {
        // Populate the library synchronously so it's visible the instant the popover
        // first opens — an async load can land after the first paint, and MenuBarExtra
        // doesn't reliably re-render on that later change.
        commands = CommandStore.loadInitial()
        manager = ProcessManager(shellEnvironment: shell)
        // Third line of defence: clean up anything a previous crash left running.
        ProcessManager.reapOrphansFromPreviousRun()

        // Clean-quit path: stop everything, bounded, before the app exits.
        TerminationBridge.shared.handler = { [manager] in
            await manager.stopAll()
            try? await Task.sleep(nanoseconds: 800_000_000)
        }

        Task { await bootstrap() }
    }

    private func bootstrap() async {
        commands = await store.all()
        for await snapshot in await manager.states() {
            states = snapshot
            // Drop finished ad-hoc commands from the visible list.
            transients.removeAll { transient in
                if let state = snapshot[transient.id] { return !state.isActive }
                return false
            }
        }
    }

    // MARK: - Process actions

    func start(_ definition: CommandDefinition) {
        Task { try? await manager.start(definition) }
    }

    func stop(_ id: UUID) {
        Task { await manager.stop(id) }
    }

    func restart(_ id: UUID) {
        Task { try? await manager.restart(id) }
    }

    func output(for id: UUID) async -> [String] {
        await manager.output(for: id)
    }

    /// Runs the ad-hoc field as a transient, unsaved command.
    func runAdHoc() {
        let command = adHocCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else { return }
        let transient = CommandDefinition(name: command, command: command)
        transients.append(transient)
        adHocCommand = ""
        start(transient)
    }

    // MARK: - Editing drafts (shown in a real editor window, not a popover sheet)

    /// Creates a blank draft and returns its id, to open an editor window for.
    func newDraft() -> UUID {
        let definition = CommandDefinition(name: "", command: "")
        drafts[definition.id] = definition
        return definition.id
    }

    /// Seeds a draft from an existing definition for editing and returns its id.
    func beginEditing(_ definition: CommandDefinition) -> UUID {
        drafts[definition.id] = definition
        return definition.id
    }

    func draft(_ id: UUID) -> CommandDefinition? { drafts[id] }

    /// Saves the draft to the library and clears it.
    func commitDraft(_ definition: CommandDefinition) {
        drafts[definition.id] = nil
        save(definition)
    }

    func discardDraft(_ id: UUID) { drafts[id] = nil }

    // MARK: - Library actions

    func save(_ definition: CommandDefinition) {
        Task {
            try? await store.upsert(definition)
            commands = await store.all()
        }
    }

    func delete(_ definition: CommandDefinition) {
        Task {
            await manager.stop(definition.id)
            try? await store.remove(id: definition.id)
            commands = await store.all()
        }
    }

    // MARK: - Validation

    /// Validates a command before running: warns about detached Docker, and checks the
    /// first token resolves on `PATH`. Returns a user-facing message, or `nil` if fine.
    /// Skipped when the first token is not a plain program name (assignment, pipeline,
    /// variable expansion, etc.), where a `which` check would be meaningless.
    func validate(_ command: String) async -> String? {
        if let docker = DockerAwareness.warning(for: command) { return docker }

        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.split(separator: " ").first.map(String.init) else { return nil }
        // Skip anything that isn't a bare command name.
        let meaningless = first.contains("=") || first.contains("$") || first.contains("/")
            || first.hasPrefix("\"") || first.hasPrefix("'")
        if meaningless { return nil }
        if await shell.which(first) == nil {
            return "“\(first)” was not found on your PATH. It may still work if it is a shell alias or function."
        }
        return nil
    }

}

/// Carries the clean-quit handler from `AppModel` to the `NSApplicationDelegate`, which is
/// created separately by `@NSApplicationDelegateAdaptor`.
@MainActor
final class TerminationBridge {
    static let shared = TerminationBridge()
    var handler: (@Sendable () async -> Void)?
    private init() {}
}
