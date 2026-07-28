import Darwin

/// A pipe whose read end is inherited by a spawned process and whose write end the app
/// holds for as long as it (or the process) lives.
///
/// This is the crash/force-quit safety net (R5). A watchdog prepended to the command
/// blocks reading the read end; the read returns EOF the instant the app's write end
/// closes — whether by a clean `close`, a crash, or a `kill -9` of the app, since the
/// kernel closes all fds of a dead process. On EOF the watchdog kills its own process
/// group, taking the whole subtree with it. No external binary, no daemon.
public struct DeathPipe {
    public let readFD: Int32
    public let writeFD: Int32

    /// The fd number the read end is installed as in the child. The watchdog reads it by
    /// this number, so the two must agree.
    ///
    /// Deliberately high: an interactive bash (`/bin/sh -i` on macOS) shuffles its own
    /// descriptors through the low range and leaves inherited low fds like 9 as "Bad file
    /// descriptor", which would make the watchdog fire immediately. High fds (100+) are
    /// left untouched by both bash and zsh.
    public static let childFD: Int32 = 100

    public init() throws {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { throw SpawnError.pipeFailed(errno: errno) }
        readFD = fds[0]
        writeFD = fds[1]
        // Only the write end is close-on-exec: the parent keeps it open for the process's
        // lifetime, so it must not leak into any *future* child, or that pipe would never
        // see EOF.
        //
        // The read end is deliberately NOT close-on-exec. The Spawner installs it in the
        // child by `dup2`-ing it onto `childFD` and closes the parent's copy inside the
        // spawn lock, so it is never visible to another spawn. Marking it close-on-exec
        // would be actively wrong: if `pipe()` handed back fd `childFD` itself, then
        // `dup2(childFD, childFD)` is a no-op that leaves close-on-exec set, and the read
        // end would vanish at exec — the watchdog would then fire immediately and kill the
        // process the instant it starts.
        enableCloseOnExec(writeFD)
    }

    /// Closes the app's write end. Triggers EOF in the child's watchdog.
    public func closeWrite() { close(writeFD) }
}
