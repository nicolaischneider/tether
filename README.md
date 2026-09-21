# Tether

A macOS menu-bar app to run shell commands as hidden background processes. Ideal for endless tasks such as `tail`, `docker run`, etc.

## Install

**Requires macOS 13+.**

**Option 1**: Open `Tether.xcodeproj` in Xcode and run.
**Option 2**: Get binary from release page.

> Move binary into `/Applications` folder.

## Usage

- Click the menu-bar icon → **Add Command** (give it a name + command), or type an ad-hoc command in the field and hit **Run**.
- Commands can be stopped any time.

Commands run in your real login shell, so Homebrew, pyenv, aliases, etc. all resolve just like a fresh Terminal tab. **Quitting the app stops everything it started.**
