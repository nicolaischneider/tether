import Foundation

/// Detects the one command shape Tether cannot track honestly: a detached `docker run`.
///
/// `docker run -d` returns immediately and the container lives under the Docker daemon,
/// so there is no child process to follow — the row would read "exited 0" while the
/// container keeps running. Per the plan's sanctioned v1 fallback, we detect the pattern
/// and let the UI warn the user (suggesting they drop `-d`) rather than silently mislead
/// them about state. Tracking detached containers via `docker inspect` polling is a
/// future enhancement.
public enum DockerAwareness {

    /// True if `command` invokes `docker run` (or `docker container run`) in detached
    /// mode (`-d`, `--detach`, or a short-flag cluster containing `d`, e.g. `-dit`).
    public static func isDetachedDockerRun(_ command: String) -> Bool {
        var tokens = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        // Skip leading `VAR=value` environment assignments so `FOO=bar docker run -d`
        // still resolves `docker` as the command.
        while let first = tokens.first, isAssignment(first) { tokens.removeFirst() }

        // `docker` must be the command itself, not merely an argument (e.g. `echo docker
        // run -d`), and the subcommand must be `run` (not `build -d`, etc.).
        guard let command = tokens.first, command == "docker" || command.hasSuffix("/docker")
        else { return false }

        var rest = Array(tokens.dropFirst())
        // Allow the `docker container run` form.
        if rest.first == "container" { rest = Array(rest.dropFirst()) }
        guard rest.first == "run" else { return false }

        for token in rest.dropFirst() {
            if token == "--detach" { return true }
            // A short-flag cluster like -d, -dit, -itd — but not a long flag or a value.
            if token.hasPrefix("-"), !token.hasPrefix("--"), token.dropFirst().contains("d") {
                return true
            }
            // `--detach=true`
            if token == "--detach=true" { return true }
        }
        return false
    }

    /// A `VAR=value` shell environment assignment (a valid identifier before the `=`).
    private static func isAssignment(_ token: String) -> Bool {
        guard let equals = token.firstIndex(of: "="), equals != token.startIndex else { return false }
        let name = token[token.startIndex..<equals]
        let first = name.first!
        guard first == "_" || first.isLetter else { return false }
        return name.dropFirst().allSatisfy { $0 == "_" || $0.isLetter || $0.isNumber }
    }

    /// A user-facing warning for a detached `docker run`, or `nil` if the command is fine.
    public static func warning(for command: String) -> String? {
        guard isDetachedDockerRun(command) else { return nil }
        return """
        This is a detached `docker run` (-d). Tether cannot track a detached container's \
        state — the process exits immediately while the container keeps running. Drop \
        `-d` so the container runs in the foreground and Tether can follow it.
        """
    }
}
