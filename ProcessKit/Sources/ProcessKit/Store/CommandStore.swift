import Foundation

/// Persists the command library as JSON under Application Support.
///
/// An actor so the UI and manager can touch it from any context safely. Writes are
/// atomic. A corrupt file is backed up rather than deleted, and the store starts empty,
/// so a bad edit never crashes the app or silently loses data.
public actor CommandStore {

    /// Default bundle id used when none is available (e.g. running under `swift test`).
    static let defaultBundleID = "com.nicolaischneider.Tether"

    private let fileURL: URL
    private var commands: [CommandDefinition]

    /// - Parameter directory: where to store `commands.json`. Defaults to
    ///   `~/Library/Application Support/<bundle-id>/`.
    public init(directory: URL? = nil) {
        let resolvedDirectory = directory ?? Self.defaultDirectory()
        self.fileURL = resolvedDirectory.appendingPathComponent("commands.json")
        self.commands = Self.load(from: fileURL, directory: resolvedDirectory)
    }

    public func all() -> [CommandDefinition] { commands }

    /// Reads the saved library synchronously from the default location, for populating the
    /// UI at launch before any `await` — so the list isn't briefly empty on first paint.
    public nonisolated static func loadInitial() -> [CommandDefinition] {
        let directory = defaultDirectory()
        return load(from: directory.appendingPathComponent("commands.json"), directory: directory)
    }

    /// Inserts or replaces by id, then persists.
    public func upsert(_ definition: CommandDefinition) throws {
        if let index = commands.firstIndex(where: { $0.id == definition.id }) {
            commands[index] = definition
        } else {
            commands.append(definition)
        }
        try persist()
    }

    /// Removes a command by id, then persists.
    public func remove(id: UUID) throws {
        commands.removeAll { $0.id == id }
        try persist()
    }

    /// Replaces the whole library, then persists.
    public func replaceAll(_ definitions: [CommandDefinition]) throws {
        commands = definitions
        try persist()
    }

    // MARK: - Disk

    private func persist() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(commands)
        try data.write(to: fileURL, options: .atomic)
    }

    /// Loads the library, creating the directory if missing and quarantining a corrupt
    /// file. Never throws — a load failure yields an empty library.
    private static func load(from fileURL: URL, directory: URL) -> [CommandDefinition] {
        let fileManager = FileManager.default
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        guard let data = try? Data(contentsOf: fileURL) else {
            return []  // No file yet — first launch.
        }
        if let decoded = try? JSONDecoder().decode([CommandDefinition].self, from: data) {
            return decoded
        }
        // Corrupt: preserve the bad file for inspection, then start clean.
        let backupURL = fileURL.deletingPathExtension()
            .appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970)).json")
        try? fileManager.moveItem(at: fileURL, to: backupURL)
        return []
    }

    private static func defaultDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let bundleID = Bundle.main.bundleIdentifier ?? defaultBundleID
        return base.appendingPathComponent(bundleID, isDirectory: true)
    }
}
