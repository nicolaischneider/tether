# Tether — Status Handoff (Phases 0–8 implemented)

Updated 2026-11-30. The full v1 feature set from `PLAN.md` is implemented in ProcessKit
with tests, plus the SwiftUI app-target UI. `swift test` is green (56 tests) and the app
target builds with no warnings.

`PLAN.md` is the spec; `CLAUDE.md` the working rules.

---

## 1. Where things stand per phase

| Phase | What | Status |
|---|---|---|
| 0 | Scaffold, menu-bar app, build loop | Done, visually confirmed by user |
| 1 | `ShellEnvironment` (login+interactive capture, `which`, timeout) | Done + tests |
| 2 | PTY + `posix_spawn` core, SETSID, tree-kill | Done + tests |
| 3 | `RingBuffer`, `ANSIStripper`, `OutputBuffer` (incremental UTF-8) | Done + tests |
| 4 | `CommandDefinition`, `CommandStore` (atomic JSON, corrupt-tolerant) | Done + tests |
| 5 | `ProcessManager` actor, `ProcessState`, state stream | Done + tests |
| 6 | Death pipe watchdog, orphan reaper, clean-quit | Done + tests (manual force-quit check pending) |
| 7 | SwiftUI UI (menu list, ad-hoc, log window, editor, restart) | Done, builds; **needs visual walkthrough** |
| 8 | Docker detached-run detection + warning (v1 fallback) | Done + tests |

`swift test` → **56 tests in 12 suites pass** (stable across repeated runs). App target builds: `xcodebuild -project Tether.xcodeproj -scheme Tether -configuration
Debug build` → BUILD SUCCEEDED.

---

## 2. Layout (all logic in ProcessKit)

```
ProcessKit/Sources/ProcessKit/
├── Spawn/  CStringArray, PTY, SpawnedProcess, Spawner, DeathPipe, SpawnLock
├── Shell/  ShellEnvironment
├── Output/ RingBuffer, ANSIStripper, OutputBuffer
├── Store/  CommandDefinition, CommandStore
└── Manager/ ProcessState, ManagedProcess, ProcessManager,
             AppSupport, OrphanReaper, DockerAwareness
Tether/  (thin app shell)
├── TetherApp.swift, AppDelegate.swift, AppModel.swift
└── Views/ MenuContentView, ProcessRowView, ProcessStatusDisplay,
          CommandEditorView, LogView
```

---

## 3. Hard-won spawn correctness fixes (do not regress)

These were each found by a failing test and are load-bearing:

1. **Reset signals in the child.** `posix_spawn` inherits the parent's signal dispositions;
   a host that ignores/blocks SIGTERM would make `terminate()` a no-op (only SIGKILL would
   work). The Spawner sets `POSIX_SPAWN_SETSIGDEF` (all) + `POSIX_SPAWN_SETSIGMASK` (empty).
2. **`set +m`** in every command. Interactive shells enable job control, which forks
   background jobs into their own process group; `kill(-pgid)` would then miss them. Job
   control off keeps the whole tree in one group.
3. **Global `SpawnLock`.** No atomic `pipe2(O_CLOEXEC)` on macOS, so fd-creation + spawn
   must be serialised or a concurrent spawn inherits half-initialised descriptors. Both
   `Spawner` and `ShellEnvironment` capture take it.
4. **Death-pipe read end must NOT be close-on-exec.** If `pipe()` hands back the target fd,
   `dup2(fd,fd)` is a no-op that leaves CLOEXEC set and the fd vanishes at exec. Read end is
   plain + explicit `addclose`; only the write end is CLOEXEC (parent keeps it).
5. **PTY master/slave are close-on-exec**, and there are NO `addclose(master/slave)` file
   actions — an `addclose` could close fd 100 if master/slave had been allocated there and
   `dup2`'d over.
6. **Death-pipe child fd is 100, not 9.** Interactive bash (`/bin/sh -i`) shuffles its own
   descriptors through the low range and reports inherited low fds like 9 as "Bad file
   descriptor", which fired the watchdog immediately. High fds are untouched.
7. **`RingBuffer` iterates Unicode scalars**, not `Character`s — `\r\n` is one grapheme
   cluster, so a Character loop never sees the `\r`/`\n` separately.

Found and fixed in the 2026-11-30 review, each with a test that fails without the fix:

8. **`ProcessManager.start` marks the id `.starting` before its first `await`**, and puts
   the spawned process in the table with no suspension point after the spawn. Before, a
   double-click during env capture spawned twice and orphaned the first copy from the
   table, where `stop` and `stopAll` could not reach it.
9. **`.starting`/`.failed` live in `pendingStates`**, merged into every snapshot. Before,
   a launch failure was published only once and vanished at the next state change, and
   `.starting` was written onto the previous, exited instance, which made a dead pgid
   look active to `stop`. `stop` during `.starting` now cancels the launch.
10. **`RunningRegistry` starts empty each run.** It used to load the previous run's file
    and write those entries back on the first spawn, so stale entries piled up forever.
    Reaping must therefore run before the first spawn (`AppModel.init` does this).
11. **Quit waits for exits.** `stopAll(grace:)` sends SIGTERM, SIGKILLs after 2s, and returns
    as soon as everything has exited (at most ~2.5s). It replaces a fixed 0.8s sleep that
    quit before the 5s SIGKILL escalation, so SIGTERM-ignoring trees outlived a clean quit.
12. **Default working directory is `$HOME`**, as in a fresh Terminal tab. A GUI app's cwd is
    `/`. A leading `~` in `workingDirectory` is expanded.
13. **Env capture finishes when the shell exits**, not only at pipe EOF. A background job
    started by an rc file inherits stdout and kept the pipe open, which made capture time
    out and every launch fail. Capture stdin is now `/dev/null`.

The spawn-heavy integration suites are marked `.serialized` so many `zsh -l -i` login
shells don't fork-storm the machine and cause flaky, load-induced timeouts.

---

## 4. Still needs the user's eyes / manual confirmation

The package logic is tested; these require running the app from Xcode:

1. **Phase 7 UI walkthrough** — add a command, run it, watch the log window stream, stop,
   restart, edit, delete, ad-hoc run. All wired; not visually verified here (agent cannot
   drive the popover UI or screenshot; TCC blocks screen capture).
2. **Phase 6 manual checks** — start a long command, `kill -9` the app, confirm the child
   dies (death pipe). Quit normally, confirm no orphans in Activity Monitor. (The death
   pipe and reaper are unit/integration-tested; the end-to-end app-level check is manual.)
3. Launch + no-Dock-icon + clean-quit were verified programmatically (clean quit works when
   not competing with the test fork-storm).

---

## 5. Known limitations / follow-ups

- **Docker (Phase 8)** ships the sanctioned v1 fallback: a detached `docker run -d` is
  detected and the user is warned it can't be tracked. The richer `docker inspect` polling
  path is not implemented.
- **Log streaming** in `LogView` polls the ring buffer every 0.4s rather than subscribing
  to a push stream. Fine for v1; a per-process output `AsyncStream` would be tighter.
- **Ad-hoc rows disappear as soon as they exit**, so a short ad-hoc command's output and
  any error (e.g. "command not found") can't be seen. By design so far; worth revisiting.
- **Finished processes are never dropped from `ProcessManager`'s table**, so each keeps
  its output buffer (≤500 lines) until quit. This is negligible unless you run thousands
  of ad-hoc commands.
- The editor only exposes name + command. Working directory, env overrides, the
  interactive toggle and the log limit are in the model and `commands.json` but not the UI
  (PLAN Phase 7 lists them).
- Open project-config decisions still stand: `MACOSX_DEPLOYMENT_TARGET = 26.5` vs PLAN's
  macOS 13 (the app code builds for 14.0 because `@Observable` needs it, which was verified
  by building with that override); app-target `SWIFT_VERSION = 5.0` (ProcessKit is Swift 6).
- Don't launch the app concurrently with a heavy `swift test` run — the fork-storm can
  starve it into unresponsiveness. Normal use is unaffected.
