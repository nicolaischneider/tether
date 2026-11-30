import Foundation

/// A saved command in the user's library.
///
/// `Codable` for JSON persistence; `Identifiable`/`Equatable` for SwiftUI lists.
public struct CommandDefinition: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    /// Display name shown in the menu.
    public var name: String
    /// The command line handed to the shell.
    public var command: String
    /// Directory to run in (`~` is expanded), or `nil` for the home directory.
    public var workingDirectory: String?
    /// Per-command environment overrides layered on top of the captured shell env.
    public var environment: [String: String]
    /// Run under a login+interactive shell (`-l -i`). Defaults to true so aliases and
    /// functions resolve like Terminal.
    public var useInteractiveShell: Bool
    /// How many output lines to retain for this command.
    public var logLineLimit: Int

    public init(
        id: UUID = UUID(),
        name: String,
        command: String,
        workingDirectory: String? = nil,
        environment: [String: String] = [:],
        useInteractiveShell: Bool = true,
        logLineLimit: Int = 500
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.useInteractiveShell = useInteractiveShell
        self.logLineLimit = logLineLimit
    }

    // Explicit keys so future additions can stay optional-decodable.
    private enum CodingKeys: String, CodingKey {
        case id, name, command, workingDirectory, environment, useInteractiveShell, logLineLimit
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        command = try container.decode(String.self, forKey: .command)
        workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        useInteractiveShell = try container.decodeIfPresent(Bool.self, forKey: .useInteractiveShell) ?? true
        logLineLimit = try container.decodeIfPresent(Int.self, forKey: .logLineLimit) ?? 500
    }
}
