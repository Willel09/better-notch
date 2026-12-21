# Better Notch

Your notch, plus a toolbox. A modular notch app for macOS 14+ that turns the camera housing into a live island
(media, timers, HUDs, AI agents) and puts a whole Mac utility belt one hover away. Works with or without a physical notch.

**Install only what you use.** Every feature is a module. Uninstalled modules never load, never ask for permissions.

## Build & run

```sh
./build.sh --run          # debug build → build/Better Notch.app, then launch
./build.sh --release      # optimized build
swift Tools/make_icon.swift   # regenerate the app icon
```

Requires Xcode command line tools (Swift 5.10+). No Xcode project, no dependencies.

Settings: menu bar icon → gear, or the gear in the open notch.

## Features

| Area | Modules |
| --- | --- |
| Notch | Dashboard (widgets), live activities beside the notch, pin open, multi-display, hide in fullscreen |
| Media & Sound | Now playing (Spotify, Music) with lyrics, Volume HUD, Sound (outputs, inputs, mic mute, playing apps) |
| Productivity | Calendar, Tasks (Reminders sync), Today timeline, Weather, Focus timer / Pomodoro, Scratchpad, Screen Time, Wellbeing |
| System | System monitor, Devices battery, Displays (brightness, dimming, HUD) |
| Windows & Input | Window Snap (drag to the notch or shortcuts), App Switcher, Quit Guard, Mouse tweaks |
| Clipboard & Files | Clipboard history, Shelf, Drop Actions (AirDrop, zip, convert, move…), Snippets |
| Code & AI | AI Agents (Claude Code, Codex, OpenCode usage), Pull Requests, Translate |
| Utilities | Command Bar (⌥Space), Quick Toggles, App Tools (quit, ports, uninstaller, cleaner), Capture (color, OCR, QR), Homebrew, Mirror |

## Privacy

Local-first. No account, no analytics. The network is used only by features you turn on:
weather (Open-Meteo), lyrics (lrclib, off by default), GitHub pull requests, translation (OpenAI or local Ollama), Homebrew.
API keys/tokens live in the Keychain.

## Architecture

- `Sources/BetterNotch/Core` — notch window, hover/drag tracking, island view, live activities, overlay API, settings, hotkeys, permissions.
- `Sources/BetterNotch/Modules/<Name>` — one folder per feature, each a `NotchModule` (see `Core/Module.swift`).
- `Sources/BetterNotch/Modules/ModuleList.swift` — registration.
- `Tools/notchctl` — debug hook: `Tools/notchctl open:weather`, `collapse`, `enable:<id>`, `settings:<id>`. `Tools/shot.sh <id>` screenshots a tab.

See `AGENTS.md` for the module contract.
