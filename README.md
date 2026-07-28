# Nohup

A macOS menu-bar app that runs your shell commands as hidden background processes —
no Terminal window, no Dock icon.

## Install

**Requires macOS 13+.**

1. Open `Nohup.xcodeproj` in Xcode.
2. Select the **Nohup** scheme and press **⌘R**.
3. A terminal icon appears in the menu bar. That's it — there's no window or Dock icon.

To keep it around: build **Product ▸ Archive** (or drag the built `Nohup.app` from
`~/Library/Developer/Xcode/DerivedData/Nohup-*/Build/Products/Debug/`) into
`/Applications`, then launch it.

## Use

- Click the menu-bar icon → **Add Command** (give it a name + command), or type an
  ad-hoc command in the field and hit **Run**.
- Click a row's ▶ to run, ⏹ to stop. The **⋯** menu has **Show Logs**, **Edit**, **Delete**.

Commands run in your real login shell, so Homebrew, pyenv, aliases, etc. all resolve
just like a fresh Terminal tab. Quitting the app stops everything it started.
