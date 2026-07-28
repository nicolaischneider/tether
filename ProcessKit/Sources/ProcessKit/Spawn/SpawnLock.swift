import Foundation

/// Serialises the "create file descriptors, then `posix_spawn`" critical section across
/// the whole process.
///
/// macOS has no atomic `pipe2(O_CLOEXEC)`, so a pipe's descriptors are briefly
/// inheritable between `pipe()` and setting `FD_CLOEXEC`. In a multithreaded program a
/// `posix_spawn` (`fork`+`exec`) on another thread during that window makes the unrelated
/// child inherit those descriptors — and if it inherits a death-pipe *write* end, the
/// pipe never reaches EOF and the watchdog never fires. This is the classic "fork lock":
/// every descriptor-creating-then-spawning path takes it, so no spawn observes another
/// path's half-initialised descriptors.
enum SpawnLock {
    private static let lock = NSLock()

    static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
