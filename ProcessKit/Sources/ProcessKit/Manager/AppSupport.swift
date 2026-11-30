import Foundation

/// Resolves the app's Application Support locations, shared by the command store and the
/// running-process registry.
enum AppSupport {
    /// Fallback when there is no bundle identifier (e.g. running under `swift test`).
    static let bundleID = "com.nicolaischneider.Tether"

    static func directory() -> URL {
        let base = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let identifier = Bundle.main.bundleIdentifier ?? bundleID
        return base.appendingPathComponent(identifier, isDirectory: true)
    }

    static func fileURL(_ name: String) -> URL {
        directory().appendingPathComponent(name)
    }
}
