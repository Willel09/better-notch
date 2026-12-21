# Better Notch — agent brief

macOS 14+ notch app (Swift 5 language mode, SwiftUI + AppKit, Swift Package, no Xcode project).
Original product: own name, look and code. Do NOT copy code, text or assets from MacNotch or Vorssaint.

## Build
- `swift build 2>&1 | grep -E "error|warning: var" ` — must end with zero errors.
- Do NOT launch the app, do NOT run `./build.sh --run`, do NOT move the mouse or take screenshots. Compile-only verification. The orchestrator does visual QA.

## Rules
- Only touch files inside your assigned `Sources/BetterNotch/Modules/<Folder>/` folders. Add as many files there as you want.
- Do not edit Core/, Settings/, ModuleList.swift, Package.swift. If you truly need a Core change, describe it in your final reply instead.
- No third-party packages. Apple frameworks only (Package.swift already links AppKit, SwiftUI, EventKit, IOKit, CoreAudio, IOBluetooth, ServiceManagement, Carbon; Foundation/Vision/AVFoundation/CoreLocation/ScreenCaptureKit etc. auto-link via import).
- Keep the class name and `id` of your stub. Every module class is `@MainActor final class X: NotchModule, ObservableObject`.
- Prefixed type names to avoid collisions (e.g. `MediaArtworkView`, not `ArtworkView`). Mark helpers `private`/`fileprivate` when possible.
- Never block the main thread: file IO, Process, network → background (`Task.detached`, `DispatchQueue.global`), publish on main.
- `start()` sets up timers/monitors; `stop()` must tear down everything (timers, observers, hotkeys, live activities).
- Persist settings with `@AppStorage(prefKey("<id>", "<key>"))`.
- Real working features, no TODO stubs, no fake data. If an API is impossible without private entitlements, pick the best public route and say so.

## Core API (read the files for details)
- `Core/Module.swift` — `NotchModule` protocol: id, title, symbol, category, summary, defaultEnabled, permissions, hasNotchTab, preferredHeight, start/stop, notchView, widgetView (Dashboard card ≈150x110), settingsView (Form, `.formStyle(.grouped)`), quickActions (menu bar / command bar). `NotchDropZoneProvider` for drop-on-notch. `prefKey(id,key)`. `ModuleRegistry.shared`.
- `Core/LiveActivity.swift` — `LiveActivityCenter.shared.set/remove/flash(LiveActivity(id:priority:leading:trailing:below:))`. Collapsed strip beside the notch: leading/trailing are ≈78pt wide, ≈32pt tall.
- `Core/NotchViewModel.swift` — `NotchOverlay.shared.present(id:size:view)` / `dismiss(id:)` to take over the notch temporarily.
- `Core/AppSettings.swift` — `Notch.open(tab:)`, `Notch.collapse()`.
- `Core/Theme.swift` — `Theme.accent/card/secondary/tertiary`, `NotchCard`, `NotchIconButton`, `NotchLabel`, `NotchBar`, `PermissionNeededView(kind:)`. Notch UI is always dark on pure black. Fonts small (10–13pt), compact, polished.
- `Core/HotKey.swift` — `HotKey(keyCode:modifiers:handler:)` global shortcut, `Shortcut`, `ShortcutRecorder(key:defaultShortcut:onChange:)`.
- `Core/Shell.swift` — `Shell.run/sh/async`, `AppleScript.run`.
- `Core/Permissions.swift` — `Permissions.isGranted/request`, `Permissions.eventStore` (shared EKEventStore).
- Example module: `Modules/Dashboard/DashboardModule.swift`.

Expanded notch content area is ≈ 630 x preferredHeight (default 170, keep ≤ 260). Design dense but calm: cards, SF Symbols, accent color for active state.

## Final reply
≤ 15 lines: what works, files, any Core change you need, known limits.
