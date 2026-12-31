# SpaceBoot — Engineering & Architecture Guide (`AGENTS.md`)

This document captures SpaceBoot's architectural principles, macOS SIP-enabled Space invariants, and design contracts so future contributors and coding agents can modify the codebase safely without rediscovering macOS WindowServer traps.

---

## 1. Core Product Philosophy & Non-Negotiable Constraints

1. **Native macOS Spaces as the single source of truth.**
   - Do **not** replace native Spaces with off-screen corner parking or app hiding (`NSRunningApplication.hide()`). Native Spaces preserve 3-finger trackpad swipes, Mission Control, native Fullscreen & Split View, true OS occlusion (critical for Chromium/Electron battery life), multi-window isolation (e.g., two IDE or browser windows on different Spaces), and zero-daemon safety (quitting SpaceBoot leaves every window intact).
2. **SIP enabled (`csrutil status == enabled`), zero Dock code injection, zero scripting additions.**
   - SpaceBoot runs outside the Mac App Store (App Sandbox is incompatible with cross-app Accessibility and `CGEvent` posting) and requires only standard macOS Accessibility permission.
3. **Zero vendor/app hardcoding.**
   - Never special-case app names or bundle IDs for window relocation, titlebar detection, or launch behavior. Every mechanism must operate through generic macOS Accessibility, CoreGraphics, LaunchServices, and verified fallback tiers.
4. **Never trust a Space mutation call blindly — always verify via read-back.**
   - Private macOS APIs frequently fail silently (returning `0` or no-oping) after OS point updates. Every window move and Space creation must confirm state via `SpaceInspector` (`SLSCopySpacesForWindows` / `SLSCopyManagedDisplaySpaces`).

---

## 2. The macOS Spaces Invariant (macOS 14 → 27+ Context)

With SIP enabled, only `Dock` / `WindowManager` holds the privileged `universal-owner` WindowServer connection. Apple progressively restricts unentitled SkyLight write APIs across macOS releases:

| Era | What Changed | Architectural Implication |
|---|---|---|
| macOS 14.0–14.4 | `SLSMoveWindowsToManagedSpace` worked for foreign windows | Keep as legacy macOS 14 fast path only |
| macOS 14.5 | Blocked `SLSMoveWindowsToManagedSpace`; `SLSSpaceSetCompatID` + `SLSSetWindowListWorkspace` still worked | Never rely on one SkyLight write call |
| macOS 15.0 (Sequoia) | Stubbed `SLSSpaceSetCompatID` / `SLSSetWindowListWorkspace` (`kCGErrorNotImplemented`) | Must probe/verify at runtime |
| macOS 15–26 (Tahoe) / 27.0–27.2 | `SLSBridgedMoveWindowsToManagedSpaceOperation` works silently under SIP when permitted by WindowServer; by macOS 27.2, Mission Control AX already hosts under `com.apple.WindowManager` with `mc.display` as direct children (no `mc` wrapper) | Great silent fast path where available, **never** sole mechanism; discover `mc.display` structurally across both `WindowManager` and `Dock` |
| macOS 27.3+ | `WindowManager` further restricts bridged SkyLight move operations | Auto-disable bridged tier after distinct-window failures; keep `SLSProcessAssignToSpace`, `CoreDockSendDragWindowMessage`, and structural dual-host MC AX (`WindowManager` + `Dock`) working |

**Rejected dead-ends (do not reintroduce):**
- `SLSSpaceCreate` / `CGSSpaceCreate`: creates unmanaged `type=3` orphan Spaces invisible to Mission Control.
- Editing `~/Library/Preferences/com.apple.spaces.plist` + `killall Dock`: WindowServer owns the live Space graph in RAM and overwrites the plist; risks corrupt ghost Spaces.
- Temporary `CGVirtualDisplay` as a single-display helper: triggers display reconfiguration flicker, rearranges windows/Dock, and can leak ghost displays on abnormal termination.
- Coordinate-clicking Mission Control's `+` button or dragging Mission Control thumbnails: breaks on collapsed Spaces bars, portrait/multi-monitor layouts, and localized UIs.

---

## 3. Window Relocation Architecture (`WindowController` + `SingleDisplayRelocator`)

All Space switches and window moves serialize through `WindowController.spaceLock`. Relocation uses an ordered, self-verifying ladder:

| Tier | Condition | Mechanism | Visibility | Key Safety Invariants |
|---|---|---|---|---|
| **0. Already on Target Space** | `live.spaceIds.contains(targetSpaceId)` (checked before picking `sourceSpaceId`) | `ensureSpaceVisible` + `setWindowFrameVerified` | Ensures target Space visible | Handles pinned ("All Desktops") windows cleanly; disables `AXEnhancedUserInterface` around moves so Electron/Chromium don't drop frame updates |
| **1. Multi-Display Direct / Helper Bounce** | Different display, OR another display currently shows a Desktop Space (`SpaceInspector.helperDisplay`) | Public AX `AXPosition`/`AXSize` (direct across displays, or park on helper display → switch target → move back) | Visible switch | 100% public AX API; always preferred whenever a helper display exists |
| **2a. Single-Display `processAssign`** | Single display, non-empty `appId`, **strictly 1** Space-bound window for `pid` (`allSpaceBoundWindowIds(forPid:)`, covering panels/minimized windows), `!hasFullScreenWindow(forPid:)`, AND no `com.apple.spaces` `app-bindings` entry | `SLSProcessAssignToSpace(cid, pid, targetSid)` → poll exclusive arrival → clear to `0` → re-verify | **Silent (~100ms)** | `defer` clears binding to `0` only after a successful assign call; never runs on multi-window or user-pinned Dock apps |
| **2b. Single-Display `bridgedOperation`** | Single display, circuit breaker not tripped | `SLSBridgedMoveWindowsToManagedSpaceOperation` (`alloc` → `initWithWindows:spaceID:` → `performWithWMBridgeDelegate` via type-encoding-verified `method_getImplementation` IMPs), falling back to legacy Sonoma `SLSMoveWindowsToManagedSpace` / `CGSAdd/RemoveWindowsToSpaces` | **Silent (~60ms)** | Invoked inside `autoreleasepool` with `Unmanaged.takeRetainedValue()` ARC safety; `TierCircuitBreaker` disables tier for the session only after `bridgedConsecutiveFailureLimit` failures across distinct surviving windows |
| **3. Single-Display `dockDragSwitch`** | Single display, Tiers 2a/2b unavailable or failed | `ensureSpaceVisible(source)` + `focusDisplay` → `CoreDockSendDragWindowMessage(1, wid)` → `postSpaceSwitchWithoutMouse` (`dispatchDirectDesktopShortcut` temporarily enables `Workspaces1..16` only across keystroke dispatch, restoring before animation wait) → explicit `CoreDockSendDragWindowMessage(2, wid)` → poll arrival | Visible Space switch (~850ms) | **Zero mouse clicks / zero titlebar guessing** (works on Chromium, Electron, Gecko, and frameless windows). Releases Dock drag (`action = 2`) before arrival polling and in `defer`, plus `clearStuckDockDragState()` on launch, termination, and `SIGTERM`/`SIGINT` |
| **4. Single-Display `titlebarDrag`** | Single display, Tiers 2–3 all failed | AX traffic-light geometry + system-wide `AXUIElementCopyElementAtPosition` verifying `pid`, `owningWindowId`, and non-interactive ancestor roles → inward micro-drag (`6px`) → verify live `AXPosition` delta `>= 2px` → keyboard Space switch → guaranteed `leftMouseUp` | Visible Space switch | Never fires Space switch unless micro-drag proves WindowServer owns the drag; restores `beforeFrame` on failure and always re-applies recorded frame on success |

After a silent single-display move (Tiers 2a/2b), `WindowController.relocateOnSingleDisplay` skips switching to `targetSpaceId` when the live window frame already matches `frame` within `frameVerifyTolerancePx`. `BootSession.place` checks live Space visibility after relocation before restacking so silent moves never trigger macOS auto-swoosh.

---

## 4. Automatic Space Provisioning & Overflow Folding (`SpaceProvisioner` + `ProfileManager` + `BootSession`)

Booting a profile with fewer live Desktop Spaces than recorded no longer aborts the boot:

1. **Pre-Validation (`ProfileManager.validateSpaceShortcuts`)**:
   - Runs **before** opening Mission Control so disabled Mission Control shortcuts fail fast without flashing Mission Control or creating unused Spaces.
2. **Batched Provisioning (`Sources/SpaceProvisioner.swift`)**:
   - Computes per-display deficits from `DisplayLayout.effectiveRequiredDesktopSpaceCount`, handling both separate Spaces and shared-Spaces (`!NSScreen.screensHaveSeparateSpaces` → `"Main"` / `CGMainDisplayID()`) consistently, bounded by macOS's 16-Desktop-per-display limit (`SpaceBootConfig.maxSpacesPerDisplay`).
   - If zero deficits exist, returns immediately (`0ms`, no Mission Control flash).
   - Opens Mission Control **once** via `CoreDockSendNotification("com.apple.expose.awake", nil)` (retrying via `Mission Control.app` only if neither AX nor visual thumbnail scaling indicates Mission Control opened) and registers cleanup in `defer` before opening so Mission Control is always dismissed (idempotently via Escape first, toggle fallback only if AX confirms still open, plus defensive Escape if AX discovery failed while Mission Control opened visually) and onscreen windows finish un-scaling before `BootSession` starts.
   - Discovers `mc.display` structurally across both `com.apple.WindowManager` (macOS 27+, where `mc.display` groups are **direct children** of `AXApplication` with no `mc` wrapper) and `com.apple.dock` (macOS 14–26, where `mc.display` groups live under an `mc` container; empty `mc` stubs are skipped), matching each target display by unlocalized `AXDisplayID` (secondary: `AXFrame` distance `<= 40px` to `CGDisplayBounds`).
   - Searches `mc.spaces.add` with bounded depth inside `mc.spaces` (covering both `mc.spaces → mc.spaces.add` and nested `mc.spaces.list → mc.spaces.add`), checks `kAXEnabledAttribute`, triggers `kAXPressAction`, and verifies every creation via `SLSCopyManagedDisplaySpaces` read-back (re-checking live counts before retrying so slow animations never over-create).
   - As defense-in-depth, `WindowController.isLikelyMainWindow` evaluates splash-size thresholds against AX logical size (`AXWindowMeta.logicalFrame`) rather than CoreGraphics compositor bounds so visually scaled thumbnails are never misclassified as splash popups.
3. **Non-Aborting Overflow Folding (`Sources/BootSession.swift`, `Sources/ProfileManager.swift`)**:
   - If a display still has fewer Desktop Spaces after provisioning (e.g., 16-Space OS limit or external Mission Control dismissal), `BootSession` folds overflow Spaces onto `desktopIds.last`, schedules native + folded home-Desktop slots in the same wave, and enforces a strict total z-order (`frontToBackRank`) so recorded home-space windows stay on top of folded overflow Spaces.
   - `ProfileActionError.insufficientSpaces` is only thrown in the degenerate case where a display requiring windows has literally `0` Desktop Spaces.

---

## 5. Codebase Map

| File | Responsibility |
|---|---|
| `Sources/main.swift` | Application entry point (`NSApplication.shared` + `AppDelegate`) |
| `Sources/AppDelegate.swift` | Menu bar UI, `⌥1`–`⌥9` / `⌥⇧B` global hotkeys, DistributedNotification IPC, `SIGTERM`/`SIGINT` & lifecycle Dock-drag cleanup, notifications |
| `Sources/ProfileManager.swift` | JSON persistence, zero-switch recording with two-pass `resolvePriorWindows` custom-launch preservation, display matching, pre-boot validation/provisioning & session launch |
| `Sources/BootSession.swift` | Event-driven boot scheduler (staggered cold launch, binding, placement, overflow folding, deterministic restacking, background handover & settle guard) |
| `Sources/WindowController.swift` | `spaceLock`, shared Space navigation primitives, multi-display bounce, single-display delegation, verified AX frame/z-order & Fullscreen/Split View control |
| `Sources/SingleDisplayRelocator.swift` | Tiered, self-verifying single-display cross-Space window mover (Tiers 2a, 2b, 3, 4), `TierCircuitBreaker`, `BridgedMoveOperation`, and Dock drag cleanup |
| `Sources/SpaceProvisioner.swift` | Dual-host (`Dock` + `WindowManager`) Mission Control AX batch Space creator with SkyLight read-back |
| `Sources/SpaceInspector.swift` | Read-only SkyLight & CoreGraphics display/Space/window queries (`Unmanaged<CFArray>?`-safe), `"Main"` display mapping, two-pass display matching |
| `Sources/SymbolicHotKeys.swift` | Live SkyLight + `CFPreferences` Mission Control shortcut reader and tightly scoped temporary direct-Desktop jump dispatcher |
| `Sources/PrivateFrameworks.swift` | Centralized `dlopen`/`dlsym` loader and cached SkyLight main connection ID |
| `Sources/AXHelpers.swift` | `CFGetTypeID`-guarded type-safe Accessibility (`AXUIElement` / `AXValue`) attribute readers and `_AXUIElementGetWindow` bridge |
| `Sources/AppLauncher.swift` | LaunchServices cold launch, localized `AXMenuBar` *New Window*, bounded-output login-shell `"command"` runner |
| `Sources/HotKeyManager.swift` | Runtime-only Carbon global hotkey registration |
| `Sources/HotkeyOrderStore.swift` | Persistent Space-to-hotkey ordering & drag-and-drop editor |
| `Sources/StatusBarIcon.swift` | Vector CoreGraphics menu bar template icon & busy animation frames |
| `Sources/NotificationService.swift` | Native `UNUserNotificationCenter` notification delivery |
| `Sources/LoginItemService.swift` | Launch at Login via `SMAppService.mainApp` |
| `Sources/Models.swift` | Profile JSON schema, live snapshot structs, and centralized `SpaceBootConfig` constants |
| `Sources/Logger.swift` | Lightweight rotating file logger (`~/.config/spaceboot/spaceboot.log`) |

---

## 6. Build, Signing & Testing Notes

- **Code signing & TCC preservation**: macOS binds Accessibility permission to the app's code signature. Always sign local installs with the same persistent signing identity (e.g., an `Apple Development:` certificate or local self-signed identity) when iterating on an AX-trusted machine so Accessibility permission persists across rebuilds.
- **Building when CLT/SDK versions mismatch**: If `swift build` fails due to a Command Line Tools SDK mismatch, compile directly with `swiftc -O -whole-module-optimization -sdk /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk` for `arm64-apple-macos14.0` and `x86_64-apple-macos14.0`, combine with `lipo`, sign with `codesign --force --deep --sign "<identity>"`, and install with `ditto` into `/Applications/SpaceBoot.app`.
- **Logs & live inspection**:
  - Runtime log: `~/.config/spaceboot/spaceboot.log`
  - Profiles: `~/.config/spaceboot/profiles/*.json`
  - Live IPC commands (via `DistributedNotificationCenter` notification `"com.spaceboot.command"`): `"inspect"`, `"boot:<profile>"`, `"restore:<profile>"`, `"record:<profile>"`, `"switch:<1-based-slot>"`.
- **Testing checklist when touching relocation or provisioning**:
  1. Verify read-back on single-window unpinned apps (Tier 2a), pinned single-window apps (must skip Tier 2a), and multi-window apps (sibling windows must stay untouched on their original Space).
  2. Verify Chromium, Electron custom-titlebar, and Gecko/Firefox windows across silent (Tier 2b), Dock drag-switch (Tier 3), and AX titlebar-drag (Tier 4) paths.
  3. Verify `SLSIsSymbolicHotKeyEnabled` returns to its original state immediately after Tier 3 jumps, and macOS trackpad Space swipes still work immediately afterwards (`CoreDockSendDragWindowMessage(2, ...)` cleanup).
  4. Verify `SpaceProvisioner` creates missing Spaces in one Mission Control cycle, closes Mission Control cleanly on every exit path, is a 0ms no-op when Spaces already suffice, and respects the 16-Space cap with deterministic overflow folding.
