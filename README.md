# Tether

A macOS menu-bar app that runs shell commands in the background. Handy for things you'd
otherwise leave a Terminal tab open for, like dev servers, `tail -f` or `docker run`.

## Install

Requires macOS 26.5+.

Open `Tether.xcodeproj` in Xcode and run, or grab the app from Releases and move it to
`/Applications`.

## Usage

- Click the menu-bar icon → **Add Command**, give it a name and a command, hit ▶.
- Or type a one-off command in the field at the bottom and hit **Run**.
- Use the **⋯** menu on a row to restart, view logs, edit or delete.

Commands run in your normal shell setup, so Homebrew, pyenv, aliases etc. work just like
in Terminal.

**Quitting Tether stops everything it started**, even if it crashes.

`docker run -d` can't be tracked. Drop the `-d` and Tether will manage the container.