# CLAUDE.md

## What this is

Tether — a macOS menu-bar-only app that runs predefined shell commands as hidden
background processes. Read `PLAN.md` before starting work; it is the specification and
the phase order is binding.

## Build and test

Prefer the package loop — it is seconds rather than minutes:

```bash
cd ProcessKit && swift build
cd ProcessKit && swift test
cd ProcessKit && swift test --filter SpawnerTests
```

Only build the app target when the change touches UI or the app shell:

```bash
xcodebuild -scheme Tether -configuration Debug build 2>&1 | tail -40
```

The app cannot be meaningfully launched from the command line for verification — it has
no Dock icon and no window. Ask the user to run it from Xcode and report back for
anything requiring visual confirmation.

## Where code goes

All logic lives in `ProcessKit/Sources/ProcessKit/`. The app target is a thin SwiftUI
shell and should contain views and nothing else. If you find yourself writing process
logic in the app target, move it.

New files in `ProcessKit` are picked up automatically by SwiftPM — no project file
editing. Avoid touching `project.pbxproj` at all; if the app target genuinely needs a
new file, add it and tell the user to verify it appears in Xcode.

## Non-negotiable constraints

- **App Sandbox stays off.** Do not add sandbox entitlements. It is incompatible with
  spawning arbitrary binaries and reading the user's shell config.
- **`LSUIElement` stays true.** No Dock icon, no main window ever.
- **Use `posix_spawn` directly, never `Foundation.Process`.** `Process` cannot set a
  process group or session, which the kill-the-whole-tree requirement depends on.
- **Always spawn through a login+interactive shell** (`zsh -l -i -c`). The whole point
  is that commands see the same environment as a fresh Terminal tab.
- **Always allocate a PTY.** Pipes cause block buffering, so output would arrive in
  4KB chunks instead of streaming.
- **Always spawn with `POSIX_SPAWN_SETSID` and signal the negative PGID.**
- **No third-party dependencies** without asking first.
- **Never** drive Terminal.app or iTerm via `osascript`.

## Conventions

- Swift 6 strict concurrency. `ProcessManager` is an actor; the spawn layer is not and
  is documented as requiring external synchronisation.
- Errors are typed enums, not `NSError` or stringly-typed failures.
- Every phase in `PLAN.md` has acceptance criteria. Do not move to the next phase until
  they pass. State clearly which criteria you verified and which need manual checking.
- Integration tests really spawn processes. Keep each under a second — use `sleep 0.1`,
  never `sleep 5`.

## Working style

- Work one phase at a time. Stop and report at each phase boundary.
- The C interop for `posix_spawn` argv/envp is the most error-prone part of this
  project. Write and test the string-array-to-`char **` helper in isolation before
  using it anywhere else.
- If a phase stalls for more than a couple of attempts, say so rather than
  accumulating workarounds. For the PTY layer specifically, `SwiftTerm`'s
  `LocalProcess` is a sanctioned fallback — but ask before adding it.
