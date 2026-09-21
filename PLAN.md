# Tether — Implementation Plan

A macOS menu-bar-only app that launches predefined shell commands as hidden background
processes, each behaving exactly as if it were typed into a fresh Terminal tab.

This document is the specification and work plan. Work through the phases in order.
Do not skip ahead: each phase has acceptance criteria that must pass before the next
phase begins.

---

## 1. Product definition

### What it is

A status-bar app (no Dock icon, no main window) holding a library of saved shell
commands. The user clicks one; it launches as a background process. Running processes
are visible in the menu with live status, and can be stopped or restarted from there.
An ad-hoc command field allows running something not in the library.

### Hard requirements

| # | Requirement | Why it matters |
|---|---|---|
| R1 | Commands run in the user's real shell with `~/.zprofile` **and** `~/.zshrc` sourced | Homebrew, pyenv, docker, aliases and shell functions must all resolve exactly as in Terminal |
| R2 | Zero terminal interaction by the end user | Launch the app, click a command. No setup commands, no daemons to install, no config files to hand-edit |
| R3 | No visible terminal window ever appears | Processes are children of the app, output captured internally |
| R4 | Stopping a command kills its entire process tree | A shell wrapping Python wrapping something else must all die |
| R5 | Quitting the app kills every managed process | Explicit user decision — no survival across app restarts |
| R6 | Log view shows the last N lines only | Bounded memory; full scrollback is out of scope |

### Explicitly out of scope for v1

- Auto-start on login
- Auto-restart on crash
- Persistent scrollback or on-disk log files
- Process survival across app quit
- Any sync, cloud, or multi-machine feature

---

## 2. Architecture

Three layers, bottom-up. The bottom layer contains essentially all of the difficulty.

```
┌─────────────────────────────────────────────┐
│ UI          MenuBarExtra / SwiftUI          │  App target
├─────────────────────────────────────────────┤
│ Manager     ProcessManager (actor)          │  ProcessKit package
│             CommandStore, OutputBuffer      │
├─────────────────────────────────────────────┤
│ Spawn       posix_spawn + pty + pgroup      │  ProcessKit package
│             ShellEnvironment                │
└─────────────────────────────────────────────┘
```

### Project layout

The app target is a thin shell. Everything testable lives in a local SwiftPM package,
so it can be built and tested with `swift build` / `swift test` without invoking
`xcodebuild`. Keep it this way — it makes the iteration loop seconds instead of minutes.

```
Tether/
├── Tether.xcodeproj
├── Tether/                     # App target — thin
│   ├── TetherApp.swift         # @main, MenuBarExtra, LSUIElement
│   ├── Views/
│   │   ├── MenuContentView.swift
│   │   ├── ProcessRowView.swift
│   │   ├── LogWindow.swift
│   │   └── CommandEditorView.swift
│   └── Assets.xcassets
│                               # No Info.plist and no .entitlements file:
│                               # GENERATE_INFOPLIST_FILE = YES, so plist keys are
│                               # INFOPLIST_KEY_* build settings, and sandbox is off
│                               # via ENABLE_APP_SANDBOX = NO (both in project.pbxproj)
├── ProcessKit/                     # Local SwiftPM package — all logic
│   ├── Package.swift
│   ├── Sources/ProcessKit/
│   │   ├── Spawn/
│   │   │   ├── PTY.swift
│   │   │   ├── SpawnedProcess.swift
│   │   │   ├── Spawner.swift
│   │   │   └── DeathPipe.swift
│   │   ├── Shell/
│   │   │   ├── ShellEnvironment.swift
│   │   │   └── ShellInvocation.swift
│   │   ├── Manager/
│   │   │   ├── ProcessManager.swift
│   │   │   ├── ManagedProcess.swift
│   │   │   └── ProcessState.swift
│   │   ├── Output/
│   │   │   ├── RingBuffer.swift
│   │   │   └── ANSIStripper.swift
│   │   └── Store/
│   │       ├── CommandDefinition.swift
│   │       └── CommandStore.swift
│   └── Tests/ProcessKitTests/
├── CLAUDE.md
└── PLAN.md
```

---

## 3. Phase plan

### Phase 0 — Scaffold and build loop

**Goal:** a buildable, runnable, empty menu bar app plus an empty package.

Tasks:
1. Confirm the Xcode project builds: `xcodebuild -scheme Tether -configuration Debug build`
2. Create the `ProcessKit` package with a `Package.swift` targeting `.macOS(.v13)`.
3. Add `ProcessKit` to the app target as a local package dependency.
4. Verify `LSUIElement` is `true` — running the app shows a status item and no Dock icon.
5. Verify App Sandbox is **disabled** in the entitlements file.
6. Add a placeholder `MenuBarExtra` with a single "Quit" item.

**Acceptance:** app launches, appears only in the menu bar, quits cleanly.
`swift test` runs (zero tests) in the package directory.

---

### Phase 1 — Shell environment discovery

**Goal:** know the user's real environment before spawning anything.

`ShellEnvironment` runs the login+interactive shell exactly once at app start and
captures the resulting environment:

- Determine the user's shell from `getpwuid(getuid())->pw_shell`, falling back to
  `/bin/zsh`. Do not assume zsh — read it, but only zsh and bash need to work in v1.
- Spawn `<shell> -l -i -c '/usr/bin/env -0'` with a short timeout (5s).
- Parse the NUL-separated output into `[String: String]`.
- Discard anything before the last NUL-separated block if the rc files emitted noise
  on stdout (prompt frameworks sometimes do this). Prefer sentinel-delimited output:
  emit a unique marker before `env -0` and slice from it.
- Cache the result for the app's lifetime. Expose `refresh()` for later.

Also expose `which(_ binary: String) -> String?` using the captured `PATH`, so the UI
can validate a command before running it and show a useful error.

**Acceptance:**
- Unit test: parsing handles NUL-separated input, values containing `=`, and leading
  garbage before the sentinel.
- Manual: captured `PATH` contains Homebrew's prefix and matches the user's Terminal.

**Watch out:** the timeout is not optional. A misbehaving rc file that waits on input
will hang forever without a TTY, and this call is on the app launch path.

---

### Phase 2 — PTY and spawn core

**Goal:** launch a process under a pseudo-terminal, in its own session, with captured
output. This is the heart of the app.

`PTY.swift`:
- Wrap `openpty()` from `util.h` (`import Darwin`). Returns master and slave fds.
- Set the window size via `TIOCSWINSZ` (80x24 is fine; nothing renders it).
- Set the master to non-blocking; read it via `DispatchSource.makeReadSource`.
- Close the slave in the parent after spawn. Failing to do this means you never see
  EOF when the child exits.

`Spawner.swift`:
- Use `posix_spawn` directly, not `Foundation.Process`. `Process` cannot set a
  process group or session, and macOS ships no `setsid` binary to wrap with.
- Build `posix_spawn_file_actions_t`: `dup2` the slave fd onto 0, 1, 2; `addclose`
  the master in the child.
- Build `posix_spawnattr_t` with `POSIX_SPAWN_SETSID`. This puts the child in a new
  session and new process group, which is what makes R4 achievable.
- argv is `[shellPath, "-l", "-i", "-c", command]`. envp is the captured environment
  plus any per-command overrides plus `TERM=xterm-256color`.
- Set the working directory. `posix_spawn` has no cwd attribute on macOS — either
  prepend `cd <dir> && ` to the command string (safe, since we're already going
  through a shell) or use `posix_spawn_file_actions_addchdir_np`.

`SpawnedProcess.swift`:
- Holds pid, pgid (equal to pid after `SETSID`), master fd, start time.
- `terminate()`: `kill(-pgid, SIGTERM)`, wait up to 5s, then `kill(-pgid, SIGKILL)`.
  The negative pgid is what reaches the whole tree.
- Reap with `waitpid` on a background queue, or a `DispatchSource.makeProcessSource`
  with `.exit`. Capture the exit status and decode it (`WIFEXITED` / `WEXITSTATUS` /
  `WIFSIGNALED` / `WTERMSIG`).

**Acceptance:**
- Test: spawn `echo hello`, assert captured output contains `hello` and exit code 0.
- Test: spawn `sleep 30`, call `terminate()`, assert it dies within the grace period.
- Test: spawn a shell that itself backgrounds a `sleep 60`, terminate the parent,
  assert the grandchild is gone (`kill(grandchildPid, 0)` returns ESRCH).
- Test: spawn `exit 3`, assert reported exit code is 3.
- Test: spawn a script printing without a trailing newline, assert output is not lost.

**Watch out:** Swift's C interop for `posix_spawn` argv requires an array of
`UnsafeMutablePointer<CChar>?` terminated by nil, and the pointers must stay alive
across the call. `withArrayOfCStrings`-style helpers exist; write one and test it in
isolation rather than debugging it through the whole stack.

---

### Phase 3 — Output handling

**Goal:** last-N-lines capture that does not grow unbounded and does not display
escape sequences as literal garbage.

`RingBuffer.swift`:
- Fixed-capacity line buffer, default 500 lines. Configurable per process.
- Appending past capacity drops the oldest line.
- Handles partial lines: PTY reads arrive in arbitrary chunks, so hold an incomplete
  tail until a newline arrives.
- PTYs translate `\n` to `\r\n` on output. Normalise before storing.

`ANSIStripper.swift`:
- Remove CSI sequences (`ESC [ ... final-byte`), OSC sequences (`ESC ] ... BEL` or
  `ESC ] ... ESC \`), and stray single-character escapes.
- Handle carriage returns used for in-place progress updates: a `\r` not followed by
  `\n` should reset the current line rather than emitting a new one, otherwise
  progress bars produce thousands of lines.

**Acceptance:**
- Test: colourised input yields clean text.
- Test: 10,000 appended lines with capacity 500 leaves exactly 500, the last 500.
- Test: a `\r`-driven progress bar collapses to one line.
- Test: chunk boundaries splitting a multi-byte UTF-8 character do not corrupt output.

---

### Phase 4 — Command definitions and persistence

`CommandDefinition`: `id`, `name`, `command`, `workingDirectory`, `environment`
overrides, `useInteractiveShell` (default true), `logLineLimit`.

`CommandStore`: `Codable` array persisted as JSON in
`~/Library/Application Support/<bundle-id>/commands.json`. Create the directory on
first launch. Write atomically. Tolerate a corrupt file by backing it up and starting
empty rather than crashing.

**Acceptance:** round-trip test; corrupt-file test; missing-directory test.

---

### Phase 5 — ProcessManager

An `actor` owning the live state. Public surface:

```
func start(_ definition: CommandDefinition) async throws -> UUID
func stop(_ id: UUID) async
func restart(_ id: UUID) async throws
func output(for id: UUID) async -> [String]
var states: AsyncStream<[UUID: ProcessState]>
```

`ProcessState`: `.starting`, `.running(pid: pid_t, since: Date)`,
`.exited(code: Int32, at: Date)`, `.terminated(signal: Int32, at: Date)`,
`.failed(String)`.

Rules:
- Starting an already-running definition is a no-op (or a restart — decide and be
  consistent; prefer no-op with the UI offering restart explicitly).
- Never block the actor on process I/O. Reads land on a dedicated queue and are
  handed to the actor asynchronously.
- State changes publish through the stream so SwiftUI updates without polling.

**Acceptance:** integration test starting three processes, stopping one, asserting
the other two are unaffected and states are correct.

---

### Phase 6 — Lifecycle and cleanup

This is where the app either behaves well or leaks processes forever. Three layers of
defence, all required:

**Clean quit.** `applicationWillTerminate` (or `NSApplication` delegate via
`NSApplicationDelegateAdaptor`) calls `stopAll()` and waits, bounded, for termination.
Note that SwiftUI's `MenuBarExtra` quit path still routes through the app delegate.

**Death pipe.** For crashes and force-quits, where no code of ours runs. Create a pipe;
pass the read end to the child as an inherited fd. Prepend a watchdog to the command:

```
( while read -r -u 9 _ 2>/dev/null; do :; done; kill -TERM -$$ ) &
<user command>
```

The read blocks forever while the app lives and returns EOF the instant the app's
write end closes for any reason, at which point the watchdog kills its own process
group. No external binary needed. Note the app must close its copy of the read end
after spawning, or EOF never arrives.

**Orphan reaping.** On launch, read a state file of PGIDs written at spawn time. For
each, verify it is still alive *and* still ours before killing — a PID can be reused.
Store the process start time alongside the PGID and compare against `proc_pidinfo`.
Kill only on a match. Then rewrite the file.

**Acceptance:**
- Manual: start a long-running command, `kill -9` the app, confirm the child dies.
- Manual: start a command, quit normally, confirm no orphans in Activity Monitor.
- Test: the reaper does not kill an unrelated process that inherited a recycled PID.

---

### Phase 7 — UI

`MenuBarExtra` with `.menuBarExtraStyle(.window)`, containing:

- A list of saved commands, each with a status indicator (grey idle, green running,
  red failed), name, and uptime or exit code.
- Click to start; a stop button on running rows; a context menu with Restart,
  Show Log, Edit, Delete.
- An ad-hoc command text field at the bottom. Enter runs it as a transient definition
  that is not persisted.
- A footer with an add-command button, preferences, and Quit.
- The status item icon reflects aggregate state: idle, N running, or a warning badge
  if anything failed.

`LogWindow`: a separate `Window` scene showing one process's ring buffer, monospaced,
auto-scrolling to the bottom, with a copy-all button. Opened per process ID.

`CommandEditorView`: name, command, working directory picker, environment overrides,
interactive-shell toggle, log line limit.

Before starting, validate the first token of the command against
`ShellEnvironment.which(_:)` and surface a clear inline error rather than letting it
fail invisibly. Skip this check when the command contains shell syntax that makes the
first token meaningless (a leading variable assignment, a function name, an alias).

**Acceptance:** manual walkthrough of every path — add, run, view log, stop, restart,
edit, delete, ad-hoc run, quit.

---

### Phase 8 — Docker awareness

`docker run -d` returns immediately and the container lives under the daemon, so there
is no child process to track and the row would show "exited 0" while the container runs.

Handle it: detect a `docker run` invocation with `-d`/`--detach`, capture the container
ID from stdout, and switch that row to a polled state driven by
`docker inspect -f '{{.State.Running}}' <id>` every few seconds. Stop maps to
`docker stop <id>` rather than a signal.

If this proves fiddly, the acceptable v1 fallback is to detect the pattern and warn the
user that detached mode is not tracked, suggesting they drop `-d`. Do not silently
mislead them about state.

**Acceptance:** detached container shows as running until stopped from the app.

---

## 4. Cross-cutting constraints

- **No App Sandbox.** Spawning arbitrary binaries and reading `~/.zshrc` are both
  incompatible with it. Hardened Runtime is fine and needs no extra entitlement for
  child processes.
- **macOS 13+** for `MenuBarExtra`. Do not add back-deployment paths.
- **No third-party dependencies** unless a phase gets genuinely stuck. If the pty work
  stalls, `SwiftTerm`'s `LocalProcess` is the sanctioned fallback — but try first.
- **Concurrency:** strict concurrency checking on. The manager is an actor; the spawn
  layer is not, and must be documented as requiring external synchronisation.
- **Never** shell out to `osascript` to drive Terminal.app. That defeats the point.

---

## 5. Testing strategy

Unit tests cover parsing, buffering, ANSI stripping, and persistence — all fast and
deterministic. Process tests are integration tests: they really spawn `/bin/sh` and
really kill it. Keep them under a second each; use `sleep 0.1` not `sleep 5`.

The things that will actually break in production and must have tests:
1. Grandchild processes surviving a stop.
2. Output lost because the slave fd was not closed in the parent.
3. The app hanging at launch on environment capture.
4. Orphan reaping killing an innocent process after PID reuse.

Manual verification is required for anything involving app termination, since it cannot
be tested in-process.

---

## 6. Definition of done for v1

- Launch the app; it appears only in the menu bar.
- Add a command that runs a long-lived Python script; it starts, shows running, and the
  log view streams output line by line rather than in blocks.
- Add a command that runs a Docker container; state is tracked correctly.
- Stop either one; the entire process tree dies.
- Quit the app; nothing is left in Activity Monitor.
- Force-kill the app; nothing is left in Activity Monitor.
- Commands persist across relaunch; running state does not.
- At no point does the user open a terminal.
