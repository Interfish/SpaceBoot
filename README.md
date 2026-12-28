<p align="center">
  <img src="docs/icon.png" width="112" height="112" alt="SpaceBoot Icon">
</p>

<h1 align="center">SpaceBoot</h1>

<p align="center">
  Lightweight native macOS Spaces workspace launcher and switcher.<br>
  Record your multi-display, multi-Space window layouts once and boot them on demand — without disabling SIP.
</p>

<p align="center">
  <a href="https://github.com/Interfish/SpaceBoot/actions/workflows/ci.yml"><img src="https://github.com/Interfish/SpaceBoot/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/Interfish/SpaceBoot/releases/latest"><img src="https://img.shields.io/github/v/release/Interfish/SpaceBoot?style=flat-square&color=0A84FF" alt="Latest Release"></a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-0A84FF?style=flat-square&logo=apple&logoColor=white" alt="macOS 14.0+">
  <img src="https://img.shields.io/badge/Swift-5.9%2B-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.9+">
  <img src="https://img.shields.io/badge/SIP-Enabled-34C759?style=flat-square" alt="SIP Enabled">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-lightgrey?style=flat-square" alt="MIT License"></a>
</p>

---

## Why SpaceBoot?

macOS native Spaces work well day to day, but rebooting, switching monitor setups (e.g., dual-monitor desk vs. standalone laptop), or restarting apps wipes out carefully arranged Spaces and window frames.

**SpaceBoot** is a pure-Swift menu bar app that works directly with **native macOS Spaces**:

- **Zero-Switch Layout Recording** — Snapshots all connected displays, their non-empty Desktop, native Fullscreen, and Split View Spaces (including vertical split divider ratios), and every open window's frame and z-order without switching away from your current Space.
- **Event-Driven Workspace Boot (Multi-Display & Single-Display)** — Automatically provisions missing Desktop Spaces via Mission Control Accessibility, cold-launches missing apps in parallel up front, relocates windows onto their target Spaces on both multi-display and single-display setups, restores native Fullscreen and Split View pairings with their split ratios, and returns control quickly while continuing to watch slow or login-gated apps in the background.
- **Post-Boot Settle Guard** — Detects apps (such as Electron/Chromium windows) that recenter or swap startup/splash windows after launch, keeping them anchored to their recorded frames and Spaces.
- **Generic, Zero-Hardcoding Launching** — Uses standard LaunchServices for cold launches, inspects `AXMenuBar` to trigger localized *New Window* menu items for warm multi-window launches, and supports custom login-shell commands in profile JSON.
- **Customizable Runtime Global Hotkeys** — Fast `⌥1`–`⌥9` Space switching across displays (with coalesced burst stepping) and `⌥⇧B` to boot the profile matching your currently connected displays. Per-profile hotkey ordering is editable via drag-and-drop and leaves zero permanent entries in System Settings.
- **No SIP Disabling, No Tiling Overhead** — Works on stock macOS with System Integrity Protection enabled and keeps macOS's native window management intact.

---

## Requirements

- **macOS 14.0 (Sonoma)** or later (Apple Silicon & Intel universal binary)
- **Xcode Command Line Tools** (only needed if building from source: `xcode-select --install`)

---

## Installation

### Download a Release

1. Download `SpaceBoot-<version>-universal.dmg` (recommended) or `SpaceBoot-<version>-universal.zip` from [GitHub Releases](https://github.com/Interfish/SpaceBoot/releases).
2. Open the `.dmg` and drag `SpaceBoot.app` into **Applications** (or unzip the `.zip` and move `SpaceBoot.app` into `/Applications`).
3. Because release builds are ad-hoc signed rather than Apple-notarized, macOS may block the first launch. Either **right-click → Open** in Finder, or run:

```bash
xattr -dr com.apple.quarantine /Applications/SpaceBoot.app
open /Applications/SpaceBoot.app
```

### Build from Source

```bash
git clone https://github.com/Interfish/SpaceBoot.git
cd SpaceBoot
make install
open /Applications/SpaceBoot.app
```

To build, install, and immediately launch (or restart) SpaceBoot in one step:

```bash
make run
```

---

## First-Time Setup

1. **Grant Accessibility Permission**
   Click the SpaceBoot icon in the menu bar and select **Grant Accessibility Permission…** (or open **System Settings → Privacy & Security → Accessibility** and enable **SpaceBoot**). This is required to switch Spaces and position windows.
2. **Allow Notifications**
   The first time SpaceBoot posts a notification (such as when recording or booting a profile), macOS asks whether SpaceBoot may send notifications. Allow notifications to see status banners when an action finishes.
3. **Recommended macOS Spaces Settings**
   Open **Optimize macOS Spaces Settings…** from the SpaceBoot menu to configure two Dock defaults:
   - *Automatically rearrange Spaces based on most recent use* (`com.apple.dock mru-spaces = false`) — **recommended** so Desktop 1/2/3 stay in a fixed order.
   - *When switching to an application, switch to a Space with open windows* (`com.apple.dock workspaces-auto-swoosh = false`) — **optional** (primarily useful for single-display multi-Space setups). It is left unchecked by default so clicking app icons continues to jump to their Space.
4. **Mission Control Shortcuts**
   SpaceBoot dynamically reads your configured Mission Control shortcuts from `com.apple.symbolichotkeys.plist`. Ensure either **Move left / right a space** (enabled by default in macOS) or **Switch to Desktop 1…N** shortcuts are enabled in **System Settings → Keyboard → Keyboard Shortcuts → Mission Control**.

---

## Usage

### Menu Bar Actions

| Action | Description |
| --- | --- |
| **Spaces (Hotkey Order)** | Lists live Spaces (Desktop, Fullscreen, and Split View) in your active `⌥1`–`⌥9` order; click any Space to jump directly. |
| **New Profile & Record…** | Captures all connected displays, non-empty Spaces (Desktop, Fullscreen, Split View), and open windows into a named JSON profile. |
| **Boot Profile (Launch & Arrange)** | Launches missing apps/windows and places every window on its recorded Space and frame. |
| **Restore Open Windows Only** | Repositions currently open windows without launching closed apps. |
| **Record Current Layout (Overwrite)** | Updates an existing profile while preserving custom `launch` overrides and hotkey order. |
| **Edit Hotkey Order…** | Opens a drag-and-drop floating window to customize the profile's `⌥1`–`⌥9` Space order. |
| **Edit Profile JSON…** | Opens the profile JSON in your default editor for fine-tuning or custom launch commands. |
| **Launch at Login** | Starts SpaceBoot when you log in. On by default once installed in `/Applications`; switch it off here or under **System Settings → General → Login Items**. |

### Global Keyboard Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥1` – `⌥9` | Switch directly to Space 1–9 in your configured hotkey order |
| `⌥⇧B` | Automatically find and boot the profile matching currently connected displays |

Global hotkeys are registered at runtime only (via Carbon `RegisterEventHotKey`) and can be toggled on or off from the menu bar at any time.

### Profile Storage & JSON Schema

Profiles and settings are stored under `~/.config/spaceboot/`:

```text
~/.config/spaceboot/
├── profiles/
│   └── dual-monitor.json
├── hotkey-order.json
└── spaceboot.log
```

Each window entry in a profile supports an optional `launch` recipe:

```json
{
  "appId": "com.google.Chrome",
  "appName": "Google Chrome",
  "titleHint": "GitHub",
  "frame": { "x": 0, "y": 25, "width": 1440, "height": 900 },
  "zIndex": 0,
  "launch": {
    "kind": "app",
    "target": "/Applications/Google Chrome.app",
    "url": "https://github.com"
  }
}
```

Supported `launch.kind` values:

- `"app"` — Cold-launches `target` via LaunchServices (with optional `url`) or triggers the running app's *New Window* menu item via Accessibility.
- `"command"` — Runs `target` in your login shell (`$SHELL -l -c "<command>"`), ideal for opening specific IDE workspaces, terminal layouts, or scripts.

### Automation / CLI Triggers

SpaceBoot listens for `DistributedNotificationCenter` notifications named `com.spaceboot.command` so you can trigger actions from scripts, Raycast, Alfred, or Hammerspoon:

```bash
# Supported payloads: "boot:<profile>", "restore:<profile>", "record:<profile>", "switch:<1-based-slot>", "inspect"
swift -e '
import Foundation
DistributedNotificationCenter.default().post(
    name: Notification.Name("com.spaceboot.command"),
    object: "boot:dual-monitor"
)
'
```

---

## Development & Building

SpaceBoot uses **Swift Package Manager** (`Package.swift`) with a thin wrapper script (`scripts/build.sh`) and `Makefile` for `.app` bundling, code signing, installation, and release packaging.

```bash
make build       # Build release SpaceBoot.app into ./build/
make debug       # Build debug SpaceBoot.app into ./build/
make universal   # Build universal (arm64 + x86_64) SpaceBoot.app into ./build/
make install     # Build and install into /Applications (override with INSTALL_DIR=...)
make run         # Build, install, and (re)launch SpaceBoot.app
make package     # Build universal .dmg and .zip archives + .sha256 checksums in ./build/
make icon        # Regenerate Resources/AppIcon.icns and docs/icon.png
make clean       # Remove build/ and .build/
```

For full control (custom version, output path, or signing identity), invoke `scripts/build.sh` directly:

```bash
./scripts/build.sh --help
```

### Code Signing & Accessibility Persistence

macOS ties Accessibility (TCC) permissions to an app's code signature. By default, `scripts/build.sh` looks for an `Apple Development:` identity in your Keychain so you do not have to re-grant Accessibility after every local rebuild, and falls back to ad-hoc signing (`-`) when no certificate is present.

You can override signing explicitly:

```bash
make build CODESIGN_IDENTITY="-"                                  # Force ad-hoc signing
make package CODESIGN_IDENTITY="Developer ID Application: ..."    # Sign for distribution (enables Hardened Runtime)
```

### Releasing

Pushing a SemVer tag (`v*`, e.g. `v0.1.0`) triggers [the Release workflow](.github/workflows/release.yml) on GitHub Actions to build, verify, and publish Universal `.dmg`, `.zip`, and `.sha256` assets to GitHub Releases:

```bash
git tag -a v0.1.0 -m "Release v0.1.0"
git push origin v0.1.0
```

---

## Architecture

| File | Responsibility |
| --- | --- |
| `Sources/main.swift` | Application entry point (`NSApplication.shared` + `AppDelegate`) |
| `Sources/AppDelegate.swift` | Menu bar UI, global hotkey dispatch, IPC handler, termination cleanup, profile action orchestration |
| `Sources/BootSession.swift` | Event-driven boot pipeline: staggered cold launch, cross-Space placement, overflow folding, background watcher, settle guard |
| `Sources/ProfileManager.swift` | Profile persistence, zero-switch multi-Space recording, display matching, pre-boot validation & provisioning |
| `Sources/SpaceInspector.swift` | Read-only SkyLight & CoreGraphics queries for displays, Spaces, and genuinely open windows |
| `Sources/SingleDisplayRelocator.swift` | Tiered, self-verifying single-display cross-Space window mover (silent SkyLight fast paths + Dock drag-switch + AX titlebar fallback) |
| `Sources/SpaceProvisioner.swift` | Batched Mission Control Accessibility Space auto-provisioning (`Dock` & `WindowManager` dual-host) with SkyLight read-back |
| `Sources/WindowController.swift` | Native Space navigation, cross-display bounce & single-display relocation, verified AX frame & z-order placement |
| `Sources/PrivateFrameworks.swift` | Centralized runtime `dlopen`/`dlsym` symbol loader and SkyLight connection cache |
| `Sources/AXHelpers.swift` | Type-safe `CFGetTypeID`-guarded Accessibility (`AXUIElement` / `AXValue`) attribute readers |
| `Sources/AppLauncher.swift` | Universal LaunchServices cold launch, localized `AXMenuBar` *New Window* trigger, login-shell runner |
| `Sources/HotKeyManager.swift` | Runtime-only Carbon global hotkeys (`⌥1`–`⌥9`, `⌥⇧B`) |
| `Sources/HotkeyOrderStore.swift` | Per-profile and live hotkey ordering persistence + drag-and-drop editor window |
| `Sources/SymbolicHotKeys.swift` | Reads user Mission Control shortcuts from SkyLight's live hotkey table (with `CFPreferences` fallback) |
| `Sources/StatusBarIcon.swift` | Vector CoreGraphics menu bar template icon + busy animation frames |
| `Sources/NotificationService.swift` | Native `UNUserNotificationCenter` delivery using SpaceBoot's own App Icon |
| `Sources/LoginItemService.swift` | Launch at Login via `SMAppService.mainApp` (default on, user-toggleable) |
| `Sources/Models.swift` | Profile JSON schema, runtime snapshot types, and configuration constants |
| `Sources/Logger.swift` | Lightweight rotating log writer (`~/.config/spaceboot/spaceboot.log`) |

---

## Notes & Limitations

- **Multi-display & single-display Space relocation (SIP enabled)**: When two or more displays are connected, SpaceBoot moves windows across Spaces via public Accessibility APIs by briefly bouncing them through a helper display. On a single display, SpaceBoot uses a self-verifying tiered relocation ladder (`SingleDisplayRelocator`): silent process-assign for single-window apps and bridged SkyLight operations when available on the host macOS, falling back cleanly to Dock-delegated drag-switch (`CoreDockSendDragWindowMessage`, zero mouse clicks / zero titlebar guessing) and finally AX-guarded titlebar dragging, verifying every move via read-back.
- **Automatic Space provisioning & overflow fallback**: When a display has fewer Desktop Spaces than a profile requires, `SpaceProvisioner` opens Mission Control once and triggers the unlocalized `mc.spaces.add` Accessibility action per display (supporting both `Dock` on macOS 14–26 and `WindowManager` on macOS 27+). If macOS's 16-Space limit is reached or Mission Control cannot add a Space, overflow Spaces fold onto the last available Desktop Space instead of aborting the boot.
- **Private framework symbols & graceful degradation**: SpaceBoot dynamically resolves `SkyLight` and `HIServices` symbols at runtime (`dlopen`/`dlsym`) and verifies every action via read-back so OS updates degrade cleanly down the fallback ladder instead of breaking. See `AGENTS.md` for full architectural invariants.

---

## License

SpaceBoot is released under the [MIT License](LICENSE).
