import Darwin

/// Marks a descriptor close-on-exec so it is not inherited by spawned children. Essential
/// for fds the *parent* keeps (PTY masters, death-pipe write ends): without this, a later
/// spawn would inherit every earlier process's fds, and a pipe would never see EOF.
func enableCloseOnExec(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFD)
    _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC)
}

/// A pseudo-terminal pair.
///
/// Tether always runs commands under a PTY, never a pipe: a pipe makes libc use full
/// block buffering, so a program's output would arrive in 4 KB chunks instead of
/// streaming line by line. A TTY makes programs line-buffer (or unbuffer) as they do in
/// a real terminal.
///
/// Not thread-safe. The owner is responsible for closing the file descriptors exactly
/// once, in the right place: the slave is closed in the parent right after spawn (or
/// EOF never arrives on the master when the child exits), and the master is closed when
/// reading is finished.
struct PTY {
    let master: Int32
    let slave: Int32

    init() throws {
        var master: Int32 = 0
        var slave: Int32 = 0
        // 80x24 is conventional; nothing renders this, but some programs read it.
        var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&master, &slave, nil, nil, &size) == 0 else {
            throw SpawnError.ptyFailed(errno: errno)
        }
        self.master = master
        self.slave = slave
        // Both ends are close-on-exec. The parent keeps the master, so no *future* child
        // may inherit it. And by relying on close-on-exec instead of explicit `addclose`
        // file actions, the spawn never risks closing a descriptor it just `dup2`'d onto
        // a target fd — `dup2` clears close-on-exec on its target, so 0/1/2 and the
        // death-pipe fd survive exec while the original master/slave numbers close
        // cleanly, even when one of them happened to share a target's number.
        enableCloseOnExec(master)
        enableCloseOnExec(slave)
    }

    /// Non-blocking master, so a `DispatchSource` read never stalls a queue.
    func makeMasterNonBlocking() {
        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
    }
}
