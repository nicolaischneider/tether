import Foundation
import Testing

@testable import ProcessKit

@Suite("CommandStore")
struct CommandStoreTests {

    /// A unique temp directory per test.
    private func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("TetherTests-\(UUID().uuidString)", isDirectory: true)
    }

    @Test("round-trips commands through disk")
    func roundTrip() async throws {
        let directory = tempDirectory()
        let store = CommandStore(directory: directory)

        let definition = CommandDefinition(
            name: "Web server",
            command: "python3 -m http.server",
            workingDirectory: "/tmp",
            environment: ["FOO": "bar"],
            useInteractiveShell: false,
            logLineLimit: 200
        )
        try await store.upsert(definition)

        // A fresh store over the same directory must see the persisted data.
        let reloaded = CommandStore(directory: directory)
        let all = await reloaded.all()
        #expect(all == [definition])
    }

    @Test("creates a missing directory on first write")
    func missingDirectory() async throws {
        let directory = tempDirectory().appendingPathComponent("nested/deeper", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: directory.path))

        let store = CommandStore(directory: directory)
        try await store.upsert(CommandDefinition(name: "x", command: "true"))

        let file = directory.appendingPathComponent("commands.json")
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("quarantines a corrupt file and starts empty")
    func corruptFile() async throws {
        let directory = tempDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("commands.json")
        try Data("this is not json {{{".utf8).write(to: file)

        let store = CommandStore(directory: directory)
        let all = await store.all()
        #expect(all.isEmpty)

        // The bad file was moved aside (a *.corrupt-*.json exists), not left in place
        // as valid data and not silently deleted.
        let contents = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(contents.contains { $0.contains("corrupt") })
    }

    @Test("upsert replaces by id; remove deletes")
    func upsertAndRemove() async throws {
        let store = CommandStore(directory: tempDirectory())
        var definition = CommandDefinition(name: "one", command: "true")
        try await store.upsert(definition)
        definition.name = "one-renamed"
        try await store.upsert(definition)

        var all = await store.all()
        #expect(all.count == 1)
        #expect(all.first?.name == "one-renamed")

        try await store.remove(id: definition.id)
        all = await store.all()
        #expect(all.isEmpty)
    }
}
