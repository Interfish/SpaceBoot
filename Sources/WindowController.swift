import Cocoa
import ApplicationServices
import CoreGraphics
import Foundation

/// Controls native Spaces navigation (dynamically reading the user's macOS Mission Control shortcuts),
/// AX window metadata inspection, and verified cross-Space window placement/z-order.
final class WindowController: SingleDisplayRelocationHost {
    private let inspector: SpaceInspector
    private let singleDisplayRelocator: SingleDisplayRelocator
    private var loggedFilteredWindowIds: Set<Int> = []
    private let logFilterLock = NSLock()
    /// Serializes every Space switch and multi-step window move: while one window is being placed,
    /// nothing else (boot executor or ⌥ hotkeys) may switch Spaces.
    private let spaceLock = NSRecursiveLock()

    init(inspector: SpaceInspector) {
        self.inspector = inspector
        self.singleDisplayRelocator = SingleDisplayRelocator(inspector: inspector)
    }

    static func clearStuckDockDragState() {
        SingleDisplayRelocator.clearStuckDockDragState()
    }

    var supportsSingleDisplayRelocation: Bool {
        singleDisplayRelocator.hasReliableRelocation
    }

    var canRelocateOnSingleDisplay: Bool {
        singleDisplayRelocator.canRelocate
    }

    func withSpaceLock<T>(_ body: () throws -> T) rethrows -> T {
        spaceLock.lock()
        defer { spaceLock.unlock() }
        return try body()
    }

    // MARK: - AX Window Introspection

    /// Reads the window's logical position and size directly via Accessibility (unaffected by Mission Control thumbnail scaling).
    func readAXWindowFrame(windowId: Int, pid: pid_t) -> WindowRect? {
        guard AXIsProcessTrusted(),
              let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid),
              let rect = AXHelpers.frame(of: axWindow) else {
            return nil
        }
        return WindowRect(
            x: Int(rect.origin.x.rounded()),
            y: Int(rect.origin.y.rounded()),
            width: Int(rect.width.rounded()),
            height: Int(rect.height.rounded())
        )
    }

    /// Reads Accessibility metadata for a window. Returns nil if inaccessible (e.g., off-Space window
    /// that an app only exposes while on screen, or missing Accessibility permission).
    func inspectAXWindow(windowId: Int, pid: pid_t) -> AXWindowMeta? {
        guard AXIsProcessTrusted(),
              let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid) else {
            return nil
        }

        let role = AXHelpers.stringAttribute(axWindow, kAXRoleAttribute) ?? ""
        let subrole = AXHelpers.stringAttribute(axWindow, kAXSubroleAttribute) ?? ""
        let title = AXHelpers.stringAttribute(axWindow, kAXTitleAttribute) ?? ""

        var sizeSettable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(axWindow, kAXSizeAttribute as CFString, &sizeSettable)

        var posSettable: DarwinBoolean = false
        AXUIElementIsAttributeSettable(axWindow, kAXPositionAttribute as CFString, &posSettable)

        let isMinimized = AXHelpers.boolAttribute(axWindow, kAXMinimizedAttribute) ?? false
        let isFullScreen = AXHelpers.boolAttribute(axWindow, "AXFullScreen") ?? false
        let logicalFrame = AXHelpers.frame(of: axWindow).map { rect in
            WindowRect(
                x: Int(rect.origin.x.rounded()),
                y: Int(rect.origin.y.rounded()),
                width: Int(rect.width.rounded()),
                height: Int(rect.height.rounded())
            )
        }

        return AXWindowMeta(
            role: role,
            subrole: subrole,
            title: title,
            logicalFrame: logicalFrame,
            isSizeSettable: sizeSettable.boolValue,
            isPositionSettable: posSettable.boolValue,
            isMinimized: isMinimized,
            isFullScreen: isFullScreen
        )
    }

    /// Recording filter: accepts any normal standard window (including fixed-size utilities like Calculator),
    /// rejecting only non-standard dialogs/tooltips/minimized windows. Fullscreen Spaces allow `isPositionSettable == false`.
    func isRecordableWindow(_ win: LiveWindowInfo, isFullScreenSpace: Bool = false) -> Bool {
        if let meta = inspectAXWindow(windowId: win.windowId, pid: win.pid) {
            if isFullScreenSpace {
                if meta.isMinimized {
                    logFilterOnce(win.windowId, "Record skip minimized fullscreen wid=\(win.windowId) app=\(win.appName)")
                    return false
                }
                return true
            }
            if !meta.isStandardMainWindow || !meta.isPositionSettable {
                logFilterOnce(win.windowId, "Record skip non-standard wid=\(win.windowId) app=\(win.appName) role=\(meta.role) subrole=\(meta.subrole)")
                return false
            }
        }
        return true
    }

    /// Boot filter: verifies a candidate window matches the expected target window and is not a splash/login popup.
    func isLikelyMainWindow(
        _ win: LiveWindowInfo,
        expectedFrame: WindowRect,
        requireAXMetadata: Bool = false
    ) -> Bool {
        let expectsLargeWindow = expectedFrame.width >= SpaceBootConfig.largeTargetMinWidth
            && expectedFrame.height >= SpaceBootConfig.largeTargetMinHeight

        if let meta = inspectAXWindow(windowId: win.windowId, pid: win.pid) {
            if !meta.isStandardMainWindow {
                logFilterOnce(win.windowId, "Filter non-standard window wid=\(win.windowId) app=\(win.appName) role=\(meta.role) subrole=\(meta.subrole) min=\(meta.isMinimized)")
                return false
            }
            if !meta.isPositionSettable && !meta.isFullScreen {
                logFilterOnce(win.windowId, "Filter immovable window wid=\(win.windowId) app=\(win.appName)")
                return false
            }
            if expectsLargeWindow {
                let effectiveWidth = meta.logicalFrame?.width ?? win.frame.width
                let effectiveHeight = meta.logicalFrame?.height ?? win.frame.height
                if !meta.isSizeSettable && !meta.isFullScreen {
                    logFilterOnce(win.windowId, "Filter non-resizable splash wid=\(win.windowId) app=\(win.appName) size=\(effectiveWidth)x\(effectiveHeight)")
                    return false
                }
                if effectiveWidth < SpaceBootConfig.splashFilterMinWidth ||
                   effectiveHeight < SpaceBootConfig.splashFilterMinHeight {
                    logFilterOnce(win.windowId, "Filter small splash wid=\(win.windowId) app=\(win.appName) size=\(effectiveWidth)x\(effectiveHeight) expected=\(expectedFrame.width)x\(expectedFrame.height)")
                    return false
                }
            }
            return true
        }

        if requireAXMetadata && AXIsProcessTrusted() {
            return false
        }

        if expectsLargeWindow {
            return win.frame.width >= SpaceBootConfig.splashFilterMinWidth &&
                   win.frame.height >= SpaceBootConfig.splashFilterMinHeight
        }
        return true
    }

    // MARK: - Space Switching (Adaptive to User's macOS Shortcuts)

    /// Navigates `displayUUID` to `targetIndex` (0-based across all Spaces: Desktop, Fullscreen, Split View),
    /// using direct "Switch to Desktop N" shortcut if enabled for Desktop Spaces, otherwise stepping with Move Left/Right.
    /// Set `settleForLaunch: false` for fast interactive hotkey switching.
    @discardableResult
    func switchDisplay(_ displayUUID: String, toSpaceIndex targetIndex: Int, settleForLaunch: Bool = true) -> Bool {
        spaceLock.lock()
        defer { spaceLock.unlock() }

        let allDisplays = inspector.listDisplays()
        guard let initialDisplay = allDisplays.first(where: { $0.uuid == displayUUID }),
              targetIndex >= 0, targetIndex < initialDisplay.spaces.count else {
            SpaceBootLogger.log("switchDisplay invalid display=\(displayUUID) targetIndex=\(targetIndex)")
            return false
        }

        let targetSpace = initialDisplay.spaces[targetIndex]
        let targetSpaceId = targetSpace.id

        // ⌥N switches skip refocusing when cursor and keyboard focus already sit on this display (the usual case
        // when flipping through one monitor's Spaces), so the Space shortcut goes out the moment ⌥N is pressed.
        if settleForLaunch || !displayHasInputFocus(initialDisplay) {
            focusDisplay(initialDisplay)
        }

        if initialDisplay.currentSpaceId == targetSpaceId {
            SpaceBootLogger.log("switchDisplay \(initialDisplay.name) already on space[\(targetIndex)] (id=\(targetSpaceId))")
            return true
        }

        // Boots wait briefly for held modifier keys so synthetic Space shortcuts are not polluted by them.
        if settleForLaunch {
            let modifierWaitMs = waitForConflictingModifiersRelease()
            if modifierWaitMs > 0 {
                SpaceBootLogger.log("switchDisplay waited \(modifierWaitMs)ms for held modifiers to be released")
            }
        }

        let hotKeys = SymbolicHotKeys()
        let stepSettleMicros: useconds_t = settleForLaunch ? SpaceBootConfig.spaceAnimationSettleMicros : SpaceBootConfig.interactiveSettleMicros
        let pollMicros: useconds_t = settleForLaunch ? SpaceBootConfig.spaceSwitchPollMicros : SpaceBootConfig.interactivePollMicros

        if targetSpace.kind == .desktop,
           tryDirectDesktopJump(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            displays: allDisplays,
            hotKeys: hotKeys,
            allowTemporaryEnable: false,
            settleMicros: stepSettleMicros,
            pollMicros: pollMicros
           ) {
            SpaceBootLogger.log("switchDisplay direct jump arrived at \(initialDisplay.name) space[\(targetIndex)]")
            return true
        }

        guard let leftShortcut = hotKeys.moveLeftShortcut(),
              let rightShortcut = hotKeys.moveRightShortcut() else {
            SpaceBootLogger.log("switchDisplay FAILED: Move Left/Right Space shortcuts are disabled in macOS System Settings")
            return false
        }

        SpaceBootLogger.log("switchDisplay \(initialDisplay.name) from space[\(initialDisplay.currentSpaceIndex ?? -1)] (id=\(initialDisplay.currentSpaceId)) -> space[\(targetIndex)] (id=\(targetSpaceId))")

        if tryDirectionalBurst(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            leftShortcut: leftShortcut,
            rightShortcut: rightShortcut,
            avoidNonDesktopIntervening: false,
            settleMicros: stepSettleMicros,
            pollMicros: pollMicros
        ) {
            SpaceBootLogger.log("switchDisplay burst arrived at \(initialDisplay.name) space[\(targetIndex)]")
            return true
        }

        return stepToTargetSpace(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            leftShortcut: leftShortcut,
            rightShortcut: rightShortcut,
            allowMouseRecovery: true,
            settleForLaunch: settleForLaunch,
            settleMicros: stepSettleMicros,
            pollMicros: pollMicros
        )
    }

    /// Switches `displayUUID` to the Space with ID `spaceId`, wherever macOS currently orders it.
    @discardableResult
    func switchDisplay(_ displayUUID: String, toSpaceId spaceId: Int, settleForLaunch: Bool = true) -> Bool {
        guard let display = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
              let index = display.spaces.firstIndex(where: { $0.id == spaceId }) else {
            SpaceBootLogger.log("switchDisplay: Space id=\(spaceId) no longer exists on display \(displayUUID)")
            return false
        }
        return switchDisplay(displayUUID, toSpaceIndex: index, settleForLaunch: settleForLaunch)
    }

    /// Like `switchDisplay(_:toSpaceId:)`, but leaves focus and cursor alone when the Space is already visible.
    @discardableResult
    func ensureSpaceVisible(displayUUID: String, spaceId: Int) -> Bool {
        if inspector.listDisplays().first(where: { $0.uuid == displayUUID })?.currentSpaceId == spaceId {
            return true
        }
        return switchDisplay(displayUUID, toSpaceId: spaceId)
    }

    /// Shows the Space hosting `windowId` on its display (Accessibility only reaches windows on visible Spaces).
    @discardableResult
    func revealSpace(ofWindow windowId: Int) -> Bool {
        let spaceIds = inspector.spaceIds(forWindow: windowId)
        guard let display = inspector.listDisplays().first(where: { d in spaceIds.contains(where: d.allSpaceIds.contains) }),
              let spaceId = spaceIds.first(where: display.allSpaceIds.contains) else {
            return false
        }
        return ensureSpaceVisible(displayUUID: display.uuid, spaceId: spaceId)
    }

    /// Switches directly to a specific Space slot key (used by customizable ⌥1–⌥9 hotkeys).
    @discardableResult
    func switchToSlot(_ key: SpaceSlotKey) -> Bool {
        switchDisplay(key.displayUUID, toSpaceIndex: key.spaceIndex, settleForLaunch: false)
    }

    /// Posts ONLY keyboard Space-switch shortcuts (no cursor warps, no focus clicks) while a Dock drag or
    /// titlebar mouse-drag session is armed on `displayUUID`.
    @discardableResult
    func postSpaceSwitchWithoutMouse(displayUUID: String, targetSpaceId: Int) -> Bool {
        spaceLock.lock()
        defer { spaceLock.unlock() }

        let allDisplays = inspector.listDisplays()
        guard let initialDisplay = allDisplays.first(where: { $0.uuid == displayUUID }),
              let targetSpace = initialDisplay.spaces.first(where: { $0.id == targetSpaceId }) else {
            return false
        }
        if initialDisplay.currentSpaceId == targetSpaceId {
            return true
        }

        let hotKeys = SymbolicHotKeys()
        let settleMicros = SpaceBootConfig.spaceAnimationSettleMicros
        let pollMicros = SpaceBootConfig.spaceSwitchPollMicros

        if targetSpace.kind == .desktop,
           tryDirectDesktopJump(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            displays: allDisplays,
            hotKeys: hotKeys,
            allowTemporaryEnable: true,
            settleMicros: settleMicros,
            pollMicros: pollMicros
           ) {
            return true
        }

        guard let leftShortcut = hotKeys.moveLeftShortcut(),
              let rightShortcut = hotKeys.moveRightShortcut() else {
            return false
        }

        if tryDirectionalBurst(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            leftShortcut: leftShortcut,
            rightShortcut: rightShortcut,
            avoidNonDesktopIntervening: true,
            settleMicros: settleMicros,
            pollMicros: pollMicros
        ) {
            return true
        }

        return stepToTargetSpace(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            leftShortcut: leftShortcut,
            rightShortcut: rightShortcut,
            allowMouseRecovery: false,
            settleForLaunch: true,
            settleMicros: settleMicros,
            pollMicros: pollMicros
        )
    }

    // MARK: - Cross-Space Relocation

    /// Puts a window on Space `targetSpaceId` of `targetDisplayUUID` at `frame`, wherever it currently is.
    /// Returns true once the window is on the target Space (frame drift is left to the caller's settle guard).
    ///
    /// Relocation strategy:
    /// - target on another display: show the target Space there, then move the window across via AX;
    /// - target on the same display with a helper display available: bounce via the helper display's active Space;
    /// - target on the same display with no helper display (single-monitor): delegate to `SingleDisplayRelocator`.
    @discardableResult
    func relocateWindow(windowId: Int, pid: pid_t, frame: WindowRect, targetDisplayUUID: String, targetSpaceId: Int) -> Bool {
        spaceLock.lock()
        defer { spaceLock.unlock() }
        let restoreEnhancedUI = disableEnhancedUserInterface(pid: pid)
        defer { restoreEnhancedUI() }

        guard AXIsProcessTrusted(),
              let live = inspector.listAllUserWindows().first(where: { $0.windowId == windowId }) else {
            return false
        }

        // Check target membership BEFORE picking `sourceSpaceId` so pinned ("All Desktops") windows
        // that already belong to `targetSpaceId` don't get bounced unnecessarily.
        if live.spaceIds.contains(targetSpaceId) {
            guard ensureSpaceVisible(displayUUID: targetDisplayUUID, spaceId: targetSpaceId) else { return false }
            setWindowFrameVerified(windowId: windowId, pid: pid, frame: frame, targetSpaceId: targetSpaceId)
            return isWindow(windowId, onSpace: targetSpaceId)
        }

        let displays = inspector.listDisplays()
        guard let source = displays.first(where: { d in live.spaceIds.contains(where: d.desktopSpaceIds.contains) }),
              let sourceSpaceId = live.spaceIds.first(where: source.desktopSpaceIds.contains) else {
            SpaceBootLogger.log("Relocate: cannot find the Desktop Space of wid=\(windowId) (\(live.appName)) sp=\(live.spaceIds)")
            return false
        }

        let sameDisplay = source.uuid == targetDisplayUUID
        let helper = inspector.helperDisplay(for: source.uuid, in: displays)
        if sameDisplay && helper == nil {
            return relocateOnSingleDisplay(
                live: live,
                frame: frame,
                displayUUID: targetDisplayUUID,
                sourceSpaceId: sourceSpaceId,
                targetSpaceId: targetSpaceId
            )
        }

        guard ensureSpaceVisible(displayUUID: source.uuid, spaceId: sourceSpaceId) else { return false }

        guard sameDisplay, let helper else {
            guard ensureSpaceVisible(displayUUID: targetDisplayUUID, spaceId: targetSpaceId) else { return false }
            setWindowFrameVerified(windowId: windowId, pid: pid, frame: frame, targetSpaceId: targetSpaceId)
            let ok = isWindow(windowId, onSpace: targetSpaceId)
            SpaceBootLogger.log("Relocate wid=\(windowId) (\(live.appName)) sp=\(sourceSpaceId) -> sp=\(targetSpaceId) across displays: \(ok ? "ok" : "FAILED")")
            return ok
        }

        guard moveWindow(windowId, pid: pid, to: parkingFrame(for: live.frame, on: helper), joining: helper.currentSpaceId, sizeFirst: true) else {
            SpaceBootLogger.log("Relocate wid=\(windowId) (\(live.appName)): did not join helper display \(helper.name) (\(describeWindow(windowId))); putting it back")
            putBack(windowId: windowId, pid: pid, frame: live.frame, spaceId: sourceSpaceId)
            return false
        }
        guard ensureSpaceVisible(displayUUID: targetDisplayUUID, spaceId: targetSpaceId) else {
            putBack(windowId: windowId, pid: pid, frame: live.frame, spaceId: sourceSpaceId)
            return false
        }
        setWindowFrameVerified(windowId: windowId, pid: pid, frame: frame, targetSpaceId: targetSpaceId)
        if !isWindow(windowId, onSpace: targetSpaceId) {
            putBack(windowId: windowId, pid: pid, frame: live.frame, spaceId: targetSpaceId)
        }
        let ok = isWindow(windowId, onSpace: targetSpaceId)
        SpaceBootLogger.log("Relocate wid=\(windowId) (\(live.appName)) sp=\(sourceSpaceId) -> sp=\(targetSpaceId) via \(helper.name): \(ok ? "ok" : "FAILED")")
        return ok
    }

    /// Relocates a window across Spaces on a single display via `SingleDisplayRelocator` and applies `frame` when needed.
    private func relocateOnSingleDisplay(
        live: LiveWindowInfo,
        frame: WindowRect,
        displayUUID: String,
        sourceSpaceId: Int,
        targetSpaceId: Int
    ) -> Bool {
        let request = SingleDisplayRelocator.MoveRequest(
            windowId: live.windowId,
            pid: live.pid,
            appId: live.appId,
            appName: live.appName,
            sourceSpaceId: sourceSpaceId,
            targetSpaceId: targetSpaceId,
            displayUUID: displayUUID
        )
        let outcome = singleDisplayRelocator.moveWindow(request, host: self)
        guard outcome.moved else {
            SpaceBootLogger.log("Relocate wid=\(live.windowId) (\(live.appName)) single-display sp=\(sourceSpaceId) -> sp=\(targetSpaceId): FAILED")
            return false
        }

        // Always re-apply frame after titlebar micro-drag (to undo the +6px verification shift) or if the live
        // frame couldn't be queried or drifted outside tolerance.
        let updatedFrame = inspector.listAllUserWindows().first(where: { $0.windowId == live.windowId })?.frame
        let needsFrameApply = outcome.tier == .titlebarDrag
            || updatedFrame == nil
            || !(updatedFrame?.isApproximatelyEqual(to: frame, tolerance: SpaceBootConfig.frameVerifyTolerancePx) ?? false)

        if needsFrameApply, ensureSpaceVisible(displayUUID: displayUUID, spaceId: targetSpaceId) {
            setWindowFrameVerified(windowId: live.windowId, pid: live.pid, frame: frame, targetSpaceId: targetSpaceId)
        }

        let ok = isWindow(live.windowId, onSpace: targetSpaceId)
        let tierName = outcome.tier?.rawValue ?? "none"
        SpaceBootLogger.log("Relocate wid=\(live.windowId) (\(live.appName)) sp=\(sourceSpaceId) -> sp=\(targetSpaceId) via single-display[\(tierName)]: \(ok ? "ok" : "FAILED")")
        return ok
    }

    func waitForCleanModifiersBeforeDrag() {
        _ = waitForConflictingModifiersRelease()
    }

    /// Reads the Quartz screen bounds of a window's minimize and fullscreen buttons (for titlebar fallback heuristics).
    func trafficLightFrames(windowId: Int, pid: pid_t) -> (minimize: CGRect?, fullScreen: CGRect?) {
        guard AXIsProcessTrusted(),
              let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid) else {
            return (nil, nil)
        }
        return (
            minimize: AXHelpers.elementAttribute(axWindow, kAXMinimizeButtonAttribute).flatMap(AXHelpers.frame(of:)),
            fullScreen: AXHelpers.elementAttribute(axWindow, kAXFullScreenButtonAttribute).flatMap(AXHelpers.frame(of:))
        )
    }

    func restoreWindowFrameAfterAbortedDrag(windowId: Int, pid: pid_t, frame: WindowRect) {
        _ = applyAXFrameOnce(windowId: windowId, pid: pid, frame: frame)
    }

    /// True if both the cursor and the focused window are on `display`, so Space shortcuts already act on it.
    private func displayHasInputFocus(_ display: LiveDisplayInfo) -> Bool {
        guard let cursor = CGEvent(source: nil)?.location, display.cgFrame.contains(cursor) else { return false }

        guard let focusedApp = AXHelpers.elementAttribute(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute),
              let focusedWindow = AXHelpers.elementAttribute(focusedApp, kAXFocusedWindowAttribute),
              let rect = AXHelpers.frame(of: focusedWindow) else {
            return false
        }
        return display.cgFrame.contains(CGPoint(x: rect.midX, y: rect.midY))
    }

    /// Transfers active-display focus to `display` so Space navigation and new windows target it.
    /// Avoids warping the user's cursor if it is already inside `display`.
    func focusDisplay(_ display: LiveDisplayInfo) {
        let cursorAlreadyOnDisplay = CGEvent(source: nil).map { display.cgFrame.contains($0.location) } ?? false
        if !cursorAlreadyOnDisplay {
            moveMouse(to: display.cgCenter)
        }

        let allWindows = inspector.listAllUserWindows()
        let windowsOnCurrentSpace = allWindows.filter {
            $0.spaceIds.contains(display.currentSpaceId)
        }
        let otherDisplaySpaces = Set(display.allSpaceIds).subtracting([display.currentSpaceId])
        let multiSpaceAppIds = Set(allWindows.filter { !otherDisplaySpaces.isDisjoint(with: $0.spaceIds) }.map(\.appId))
        if let topWin = windowsOnCurrentSpace.first(where: { !multiSpaceAppIds.contains($0.appId) }) ?? windowsOnCurrentSpace.first {
            raiseWindow(windowId: topWin.windowId, pid: topWin.pid)
            usleep(80_000)
            return
        }

        clickSafePointOnDisplay(display)
        usleep(80_000)
    }

    // MARK: - Verified Cross-Display Window Frame & Z-Order

    /// Sets window frame using position -> size -> position -> size and verifies arrival
    /// (retrying if an app snaps its window back asynchronously during startup, and stopping early
    /// if macOS clamps the window to the exact same bounds on the target Space).
    @discardableResult
    func setWindowFrameVerified(windowId: Int, pid: pid_t, frame: WindowRect, targetSpaceId: Int? = nil) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let restoreEnhancedUI = disableEnhancedUserInterface(pid: pid)
        defer { restoreEnhancedUI() }

        var previousRect: WindowRect?

        for attempt in 1...SpaceBootConfig.frameApplyMaxAttempts {
            let applied = applyAXFrameOnce(windowId: windowId, pid: pid, frame: frame)
            usleep(SpaceBootConfig.frameVerifyDelayMicros)

            if let live = inspector.listAllUserWindows().first(where: { $0.windowId == windowId }) {
                let frameOk = live.frame.isApproximatelyEqual(to: frame, tolerance: SpaceBootConfig.frameVerifyTolerancePx)
                let spaceOk = targetSpaceId.map { live.spaceIds.contains($0) } ?? true
                if frameOk && spaceOk {
                    if attempt > 1 {
                        SpaceBootLogger.log("Frame converged on attempt \(attempt) for wid=\(windowId) (\(live.appName)) -> \(live.frame)")
                    }
                    return true
                }
                if spaceOk,
                   let prev = previousRect,
                   prev == live.frame,
                   abs(live.frame.x - frame.x) <= SpaceBootConfig.frameVerifyTolerancePx,
                   abs(live.frame.y - frame.y) <= SpaceBootConfig.frameVerifyTolerancePx {
                    SpaceBootLogger.log("Frame clamped by OS/app on target Space for wid=\(windowId) (\(live.appName)): \(live.frame) (requested \(frame))")
                    return true
                }
                previousRect = live.frame
                SpaceBootLogger.log("Frame attempt \(attempt) for wid=\(windowId) (\(live.appName)): got \(live.frame) sp=\(live.spaceIds), want \(frame) sp=\(targetSpaceId ?? -1) (applied=\(applied))")
            } else {
                SpaceBootLogger.log("Frame attempt \(attempt): wid=\(windowId) no longer in window list")
                return false
            }
        }
        return false
    }

    /// Moves the mouse cursor inside `displayUUID` when it currently sits on another display,
    /// without clicking or changing focus, so apps that inspect the cursor's screen on activation
    /// stay on the target display.
    func alignCursor(toDisplay displayUUID: String) {
        guard let display = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
              display.cgFrame.width > 0 else { return }
        let cursorOnDisplay = CGEvent(source: nil).map { display.cgFrame.contains($0.location) } ?? false
        if !cursorOnDisplay {
            moveMouse(to: display.cgCenter)
        }
    }

    func raiseWindow(windowId: Int, pid: pid_t) {
        guard AXIsProcessTrusted(),
              let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid) else {
            return
        }
        AXUIElementSetAttributeValue(axWindow, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        if let app = NSRunningApplication(processIdentifier: pid), !app.isActive {
            app.activate()
            AXUIElementPerformAction(axWindow, kAXRaiseAction as CFString)
        }
    }

    // MARK: - Fullscreen & Split View Control

    /// Transitions `windowId` into a solo native macOS Fullscreen Space on `displayUUID` and returns the new Space ID.
    func enterFullScreen(windowId: Int, pid: pid_t, onDisplay displayUUID: String) -> Int? {
        spaceLock.lock()
        defer { spaceLock.unlock() }
        guard AXIsProcessTrusted() else { return nil }

        if let existing = inspector.fullScreenSpace(hostingWindow: windowId) {
            if existing.display.uuid == displayUUID && existing.space.kind == .fullscreen {
                return existing.space.id
            }
            guard exitFullScreen(windowId: windowId, pid: pid) else { return nil }
        }

        if let display = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
           let win = inspector.listAllUserWindows().first(where: { $0.windowId == windowId }) {
            let onTargetDisplay = win.spaceIds.contains(where: display.desktopSpaceIds.contains)
            if !onTargetDisplay, let stagingId = display.desktopSpaceIds.last {
                let stageFrame = WindowRect(
                    x: Int(display.cgFrame.minX + 60),
                    y: Int(display.cgFrame.minY + 60),
                    width: min(win.frame.width, Int(max(500, display.cgFrame.width - 120))),
                    height: min(win.frame.height, Int(max(400, display.cgFrame.height - 120)))
                )
                guard relocateWindow(windowId: windowId, pid: pid, frame: stageFrame, targetDisplayUUID: displayUUID, targetSpaceId: stagingId) else {
                    return nil
                }
            }
        }

        _ = revealSpace(ofWindow: windowId)
        raiseWindow(windowId: windowId, pid: pid)
        usleep(140_000)

        guard let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid) else {
            SpaceBootLogger.log("FullScreen: AXWindow not found for wid=\(windowId)")
            return nil
        }

        // Tier 1: set AXFullScreen = true directly.
        if AXUIElementSetAttributeValue(axWindow, "AXFullScreen" as CFString, kCFBooleanTrue) == .success {
            if let sid = waitForFullScreenSpace(windowId: windowId, onDisplay: displayUUID, timeout: 2.5) {
                usleep(450_000)
                SpaceBootLogger.log("FullScreen: wid=\(windowId) entered sp=\(sid) via AXFullScreen")
                return sid
            }
        }

        // Tier 2: press the green fullscreen button.
        if let fsButton = AXHelpers.elementAttribute(axWindow, kAXFullScreenButtonAttribute),
           AXUIElementPerformAction(fsButton, kAXPressAction as CFString) == .success {
            if let sid = waitForFullScreenSpace(windowId: windowId, onDisplay: displayUUID, timeout: 2.5) {
                usleep(450_000)
                SpaceBootLogger.log("FullScreen: wid=\(windowId) entered sp=\(sid) via AXFullScreenButton")
                return sid
            }
        }

        // Tier 3: press localized "Enter Full Screen" menu item in AXMenuBar.
        if triggerEnterFullScreenMenuItem(pid: pid) {
            if let sid = waitForFullScreenSpace(windowId: windowId, onDisplay: displayUUID, timeout: 3.0) {
                usleep(450_000)
                SpaceBootLogger.log("FullScreen: wid=\(windowId) entered sp=\(sid) via AXMenuBar")
                return sid
            }
        }

        SpaceBootLogger.log("FullScreen: failed to enter fullscreen for wid=\(windowId)")
        return nil
    }

    /// Exits native Fullscreen / Split View for `windowId` back onto a Desktop Space.
    @discardableResult
    func exitFullScreen(windowId: Int, pid: pid_t) -> Bool {
        spaceLock.lock()
        defer { spaceLock.unlock() }
        guard AXIsProcessTrusted() else { return false }

        guard inspector.fullScreenSpace(hostingWindow: windowId) != nil else { return true }
        _ = revealSpace(ofWindow: windowId)
        raiseWindow(windowId: windowId, pid: pid)
        usleep(150_000)

        guard let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid) else { return false }

        if AXUIElementSetAttributeValue(axWindow, "AXFullScreen" as CFString, kCFBooleanFalse) == .success,
           waitForFullScreenExit(windowId: windowId, timeout: 3.5) {
            usleep(450_000)
            return true
        }
        if let fsButton = AXHelpers.elementAttribute(axWindow, kAXFullScreenButtonAttribute),
           AXUIElementPerformAction(fsButton, kAXPressAction as CFString) == .success,
           waitForFullScreenExit(windowId: windowId, timeout: 3.5) {
            usleep(450_000)
            return true
        }
        if triggerExitFullScreenMenuItem(pid: pid),
           waitForFullScreenExit(windowId: windowId, timeout: 3.5) {
            usleep(450_000)
            return true
        }
        return inspector.fullScreenSpace(hostingWindow: windowId) == nil
    }

    /// Pairs two windows into native macOS Fullscreen Split View on `displayUUID` and adjusts the vertical divider to `splitRatio`.
    func enterSplitView(
        leftWindowId: Int,
        leftPid: pid_t,
        rightWindowId: Int,
        rightPid: pid_t,
        onDisplay displayUUID: String,
        splitRatio: Double?
    ) -> Int? {
        spaceLock.lock()
        defer { spaceLock.unlock() }
        guard AXIsProcessTrusted() else { return nil }

        if let existing = inspector.fullScreenSpace(hostingWindow: leftWindowId),
           existing.display.uuid == displayUUID,
           existing.space.kind == .split,
           existing.space.tiles.contains(where: { $0.windowId == rightWindowId }) {
            if let ratio = splitRatio {
                _ = adjustSplitDivider(spaceId: existing.space.id, onDisplay: displayUUID, targetRatio: ratio)
            }
            return existing.space.id
        }

        if inspector.fullScreenSpace(hostingWindow: leftWindowId) != nil {
            guard exitFullScreen(windowId: leftWindowId, pid: leftPid) else { return nil }
        }
        if inspector.fullScreenSpace(hostingWindow: rightWindowId) != nil {
            guard exitFullScreen(windowId: rightWindowId, pid: rightPid) else { return nil }
        }

        guard let display = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
              let stagingDesktopId = (display.currentSpace?.kind == .desktop ? display.currentSpaceId : display.desktopSpaceIds.last) else {
            SpaceBootLogger.log("SplitView: no Desktop Space available on \(displayUUID) to stage split")
            return nil
        }

        let halfW = max(500, Int(display.cgFrame.width / 2) - 40)
        let stageH = max(400, Int(display.cgFrame.height) - 100)
        let leftStageFrame = WindowRect(x: Int(display.cgFrame.minX + 20), y: Int(display.cgFrame.minY + 40), width: halfW, height: stageH)
        let rightStageFrame = WindowRect(x: Int(display.cgFrame.minX) + halfW + 40, y: Int(display.cgFrame.minY + 40), width: halfW, height: stageH)

        if !inspector.spaceIds(forWindow: rightWindowId).contains(stagingDesktopId) {
            guard relocateWindow(windowId: rightWindowId, pid: rightPid, frame: rightStageFrame, targetDisplayUUID: displayUUID, targetSpaceId: stagingDesktopId) else {
                return nil
            }
        }
        if !inspector.spaceIds(forWindow: leftWindowId).contains(stagingDesktopId) {
            guard relocateWindow(windowId: leftWindowId, pid: leftPid, frame: leftStageFrame, targetDisplayUUID: displayUUID, targetSpaceId: stagingDesktopId) else {
                return nil
            }
        }

        guard ensureSpaceVisible(displayUUID: displayUUID, spaceId: stagingDesktopId) else { return nil }
        usleep(150_000)

        raiseWindow(windowId: rightWindowId, pid: rightPid)
        usleep(120_000)
        raiseWindow(windowId: leftWindowId, pid: leftPid)
        usleep(180_000)

        guard triggerTileLeftFullScreen(windowId: leftWindowId, pid: leftPid) else {
            SpaceBootLogger.log("SplitView: failed to trigger Full Screen Tile Left on wid=\(leftWindowId)")
            return nil
        }

        let pickerDeadline = Date().addingTimeInterval(SpaceBootConfig.splitPickerAppearTimeoutSeconds)
        var pickerSpace: (display: LiveDisplayInfo, space: LiveSpaceInfo)?
        while Date() < pickerDeadline {
            if let fs = inspector.fullScreenSpace(hostingWindow: leftWindowId), fs.display.uuid == displayUUID {
                if fs.space.kind == .split && fs.space.tiles.contains(where: { $0.windowId == rightWindowId }) {
                    if let ratio = splitRatio {
                        _ = adjustSplitDivider(spaceId: fs.space.id, onDisplay: displayUUID, targetRatio: ratio)
                    }
                    return fs.space.id
                }
                if let leftTile = fs.space.tiles.first(where: { $0.windowId == leftWindowId }),
                   Double(leftTile.tileRect.width) < fs.display.cgFrame.width * 0.85 {
                    pickerSpace = fs
                    break
                }
            }
            usleep(100_000)
        }

        guard let picker = pickerSpace,
              let leftTile = picker.space.tiles.first(where: { $0.windowId == leftWindowId }) else {
            SpaceBootLogger.log("SplitView: timed out waiting for Split View picker on wid=\(leftWindowId)")
            return nil
        }

        usleep(450_000)
        let leftRightEdgeX = picker.display.cgFrame.minX + Double(leftTile.tileRect.x + leftTile.tileRect.width)

        for clickAttempt in 1...2 {
            var candidateBounds = inspector.onscreenWindowBounds(windowId: rightWindowId)
            if candidateBounds == nil || !picker.display.cgFrame.contains(CGPoint(x: candidateBounds!.midX, y: candidateBounds!.midY)) || candidateBounds!.midX <= leftRightEdgeX {
                usleep(250_000)
                candidateBounds = inspector.onscreenWindowBounds(windowId: rightWindowId)
            }

            guard let bounds = candidateBounds,
                  picker.display.cgFrame.contains(CGPoint(x: bounds.midX, y: bounds.midY)),
                  bounds.midX > leftRightEdgeX else {
                let dump = inspector.listOnscreenUserWindows()
                    .filter { picker.display.cgFrame.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY)) }
                    .map { "wid=\($0.windowId)(\($0.appName)):\($0.rect)" }
                    .joined(separator: ", ")
                SpaceBootLogger.log("SplitPicker: wid=\(rightWindowId) not found in right half (leftEdge=\(Int(leftRightEdgeX)), bounds=\(String(describing: candidateBounds))). Onscreen: [\(dump)]")
                continue
            }

            let clickPt = CGPoint(x: bounds.midX, y: bounds.midY)
            SpaceBootLogger.log("SplitPicker: attempt \(clickAttempt) clicking wid=\(rightWindowId) at \(clickPt) (bounds=\(bounds))")
            clickPoint(clickPt)

            let pairDeadline = Date().addingTimeInterval(3.5)
            while Date() < pairDeadline {
                if let fs = inspector.fullScreenSpace(hostingWindow: leftWindowId),
                   fs.display.uuid == displayUUID,
                   fs.space.kind == .split,
                   fs.space.tiles.contains(where: { $0.windowId == rightWindowId }) {
                    usleep(500_000)
                    SpaceBootLogger.log("SplitView: paired wid=\(leftWindowId) + wid=\(rightWindowId) on sp=\(fs.space.id) (ratio=\(fs.space.splitRatio ?? -1))")
                    if let ratio = splitRatio {
                        _ = adjustSplitDivider(spaceId: fs.space.id, onDisplay: displayUUID, targetRatio: ratio)
                    }
                    return fs.space.id
                }
                usleep(120_000)
            }
        }

        if let fs = inspector.fullScreenSpace(hostingWindow: leftWindowId),
           fs.space.kind == .fullscreen,
           let leftTile = fs.space.tiles.first(where: { $0.windowId == leftWindowId }),
           Double(leftTile.tileRect.width) < fs.display.cgFrame.width * 0.85 {
            postShortcut(KeyShortcut(keyCode: 53, flags: []))
            usleep(300_000)
        }
        SpaceBootLogger.log("SplitView: failed to pair wid=\(leftWindowId) + wid=\(rightWindowId)")
        return nil
    }

    /// Drags the Split View vertical divider bar to `targetRatio` (left tile width fraction).
    @discardableResult
    func adjustSplitDivider(spaceId: Int, onDisplay displayUUID: String, targetRatio rawTargetRatio: Double) -> Bool {
        spaceLock.lock()
        defer { spaceLock.unlock() }
        guard AXIsProcessTrusted() else { return false }

        let targetRatio = min(max(rawTargetRatio, 0.15), 0.85)
        guard let initialDisplay = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
              let initialSpace = initialDisplay.spaces.first(where: { $0.id == spaceId }),
              initialSpace.kind == .split,
              initialSpace.tiles.count >= 2,
              let initialRatio = initialSpace.splitRatio else {
            return false
        }

        if abs(initialRatio - targetRatio) <= SpaceBootConfig.splitRatioTolerance {
            return true
        }

        guard ensureSpaceVisible(displayUUID: displayUUID, spaceId: spaceId) else { return false }
        usleep(150_000)

        var previousAfterRatio: Double?
        for attempt in 1...2 {
            guard let liveDisplay = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
                  let liveSpace = liveDisplay.spaces.first(where: { $0.id == spaceId }),
                  liveSpace.kind == .split,
                  liveSpace.tiles.count >= 2,
                  let currentRatio = liveSpace.splitRatio else {
                return false
            }
            if abs(currentRatio - targetRatio) <= SpaceBootConfig.splitRatioTolerance {
                return true
            }

            let layoutRect = liveSpace.layoutRect ?? WindowRect(
                x: 0,
                y: 0,
                width: Int(liveDisplay.cgFrame.width),
                height: Int(liveDisplay.cgFrame.height)
            )
            let spacing = Double(liveSpace.interTileSpacing > 0 ? liveSpace.interTileSpacing : 12)
            let usableWidth = Double(layoutRect.width) - spacing
            let leftTile = liveSpace.tiles[0]

            let startX = liveDisplay.cgFrame.minX + Double(leftTile.tileRect.x + leftTile.tileRect.width) + spacing / 2.0
            let rawTargetX = liveDisplay.cgFrame.minX + Double(layoutRect.x) + usableWidth * targetRatio + spacing / 2.0
            let targetX = min(max(rawTargetX, liveDisplay.cgFrame.minX + 120), liveDisplay.cgFrame.maxX - 120)
            let midY = liveDisplay.cgFrame.minY + liveDisplay.cgFrame.height * 0.5

            dragMouse(from: CGPoint(x: startX, y: midY), to: CGPoint(x: targetX, y: midY))
            usleep(450_000)

            let afterRatio = inspector.listDisplays()
                .first(where: { $0.uuid == displayUUID })?
                .spaces.first(where: { $0.id == spaceId })?
                .splitRatio
            SpaceBootLogger.log("SplitDivider attempt \(attempt) sp=\(spaceId): \(currentRatio) -> \(afterRatio ?? -1) (want \(targetRatio))")

            if let after = afterRatio {
                if abs(after - targetRatio) <= SpaceBootConfig.splitRatioTolerance {
                    return true
                }
                if let prev = previousAfterRatio, abs(prev - after) < 0.002 {
                    SpaceBootLogger.log("SplitDivider clamped by OS/app at \(after) (want \(targetRatio))")
                    return true
                }
                previousAfterRatio = after
            }
        }
        return false
    }

    // MARK: - Shared Space Navigation Primitives

    private func tryDirectDesktopJump(
        displayUUID: String,
        targetSpaceId: Int,
        displays: [LiveDisplayInfo],
        hotKeys: SymbolicHotKeys,
        allowTemporaryEnable: Bool,
        settleMicros: useconds_t,
        pollMicros: useconds_t
    ) -> Bool {
        guard let globalIdx = globalDesktopIndex(displayUUID: displayUUID, spaceId: targetSpaceId, in: displays) else {
            return false
        }

        let dispatched: Bool
        if allowTemporaryEnable {
            dispatched = hotKeys.dispatchDirectDesktopShortcut(globalIndex: globalIdx) { shortcut in
                postShortcut(shortcut)
            }
        } else if let directShortcut = hotKeys.directDesktopShortcut(globalIndex: globalIdx) {
            postShortcut(directShortcut)
            dispatched = true
        } else {
            dispatched = false
        }
        guard dispatched else { return false }

        if waitForSpaceArrival(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            settleMicros: settleMicros,
            pollMicros: pollMicros
        ) {
            return true
        }
        SpaceBootLogger.log("switchDisplay direct jump -> global Desktop \(globalIdx + 1) did not land on id=\(targetSpaceId); falling back")
        return false
    }

    private func tryDirectionalBurst(
        displayUUID: String,
        targetSpaceId: Int,
        leftShortcut: KeyShortcut,
        rightShortcut: KeyShortcut,
        avoidNonDesktopIntervening: Bool,
        settleMicros: useconds_t,
        pollMicros: useconds_t
    ) -> Bool {
        guard let live = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
              let startIdx = live.currentSpaceIndex,
              let targetIdx = live.spaces.firstIndex(where: { $0.id == targetSpaceId }) else {
            return false
        }
        if live.currentSpaceId == targetSpaceId { return true }

        let delta = targetIdx - startIdx
        let steps = abs(delta)
        guard steps > 1 else { return false }

        // While dragging a window across Spaces, bursting rapidly across Fullscreen/Split Spaces can abort the drag;
        // fall through to single-step navigation instead when any intermediate Space is non-Desktop.
        if avoidNonDesktopIntervening {
            let low = min(startIdx, targetIdx)
            let high = max(startIdx, targetIdx)
            let hasNonDesktopBetween = live.spaces[(low + 1)..<high].contains { $0.kind != .desktop }
            if hasNonDesktopBetween {
                return false
            }
        }

        let burstShortcut = delta > 0 ? rightShortcut : leftShortcut
        for i in 0..<steps {
            if i > 0 { usleep(SpaceBootConfig.spaceSwitchBurstStepMicros) }
            postShortcut(burstShortcut)
        }
        return waitForSpaceArrival(
            displayUUID: displayUUID,
            targetSpaceId: targetSpaceId,
            settleMicros: settleMicros,
            pollMicros: pollMicros
        )
    }

    private func stepToTargetSpace(
        displayUUID: String,
        targetSpaceId: Int,
        leftShortcut: KeyShortcut,
        rightShortcut: KeyShortcut,
        allowMouseRecovery: Bool,
        settleForLaunch: Bool,
        settleMicros: useconds_t,
        pollMicros: useconds_t
    ) -> Bool {
        let initialCount = inspector.listDisplays().first(where: { $0.uuid == displayUUID })?.spaces.count ?? 1
        let maxSteps = initialCount + SpaceBootConfig.spaceSwitchMaxStepMargin

        for step in 0..<maxSteps {
            guard let live = inspector.listDisplays().first(where: { $0.uuid == displayUUID }) else {
                return false
            }
            if live.currentSpaceId == targetSpaceId {
                if settleForLaunch {
                    usleep(SpaceBootConfig.spaceAnimationSettleMicros)
                }
                SpaceBootLogger.log("switchDisplay arrived at \(live.name) sp=\(targetSpaceId) after \(step) step(s)")
                return true
            }

            if allowMouseRecovery && (settleForLaunch || !displayHasInputFocus(live)) {
                focusDisplay(live)
            }

            // Recompute target index on every step in case a Fullscreen Space was created/closed concurrently.
            guard let liveTargetIdx = live.spaces.firstIndex(where: { $0.id == targetSpaceId }) else {
                return false
            }
            guard let currentIdx = live.currentSpaceIndex else {
                postShortcut(leftShortcut)
                _ = waitForSpaceChange(displayUUID: displayUUID, previousSpaceId: live.currentSpaceId, settleMicros: settleMicros, pollMicros: pollMicros)
                continue
            }

            let shortcut = liveTargetIdx > currentIdx ? rightShortcut : leftShortcut
            let prevId = live.currentSpaceId
            postShortcut(shortcut)

            if !waitForSpaceChange(displayUUID: displayUUID, previousSpaceId: prevId, settleMicros: settleMicros, pollMicros: pollMicros) {
                guard allowMouseRecovery else { return false }
                SpaceBootLogger.log("switchDisplay step \(step) did not move \(live.name); retrying with desktop focus click")
                clickSafePointOnDisplay(live)
                usleep(120_000)
                postShortcut(shortcut)
                if !waitForSpaceChange(displayUUID: displayUUID, previousSpaceId: prevId, settleMicros: settleMicros, pollMicros: pollMicros) {
                    SpaceBootLogger.log("switchDisplay FAILED on \(live.name) (still id=\(prevId))")
                    return false
                }
            }
        }

        return inspector.listDisplays()
            .first(where: { $0.uuid == displayUUID })?.currentSpaceId == targetSpaceId
    }

    // MARK: - Private Helpers

    private func globalDesktopIndex(displayUUID: String, spaceId: Int, in displays: [LiveDisplayInfo]) -> Int? {
        var offset = 0
        for d in displays {
            if d.uuid == displayUUID {
                guard let localIdx = d.desktopSpaceIds.firstIndex(of: spaceId) else { return nil }
                return offset + localIdx
            }
            offset += d.desktopSpaceIds.count
        }
        return nil
    }

    private func applyAXFrameOnce(windowId: Int, pid: pid_t, frame: WindowRect, sizeFirst: Bool = false) -> Bool {
        guard let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid) else { return false }

        var origin = CGPoint(x: frame.x, y: frame.y)
        var size = CGSize(width: frame.width, height: frame.height)

        guard let posVal1 = AXValueCreate(.cgPoint, &origin),
              let sizeVal1 = AXValueCreate(.cgSize, &size),
              let posVal2 = AXValueCreate(.cgPoint, &origin),
              let sizeVal2 = AXValueCreate(.cgSize, &size) else {
            return false
        }

        if sizeFirst {
            let s1 = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal1)
            let p1 = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal1)
            let s2 = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal2)
            let p2 = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal2)
            return (p1 == .success || p2 == .success) && (s1 == .success || s2 == .success)
        }
        let p1 = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal1)
        let s1 = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal1)
        let p2 = AXUIElementSetAttributeValue(axWindow, kAXPositionAttribute as CFString, posVal2)
        let s2 = AXUIElementSetAttributeValue(axWindow, kAXSizeAttribute as CFString, sizeVal2)
        return (p1 == .success || p2 == .success) && (s1 == .success || s2 == .success)
    }

    private func waitForFullScreenSpace(windowId: Int, onDisplay displayUUID: String, timeout: TimeInterval) -> Int? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let fs = inspector.fullScreenSpace(hostingWindow: windowId),
               fs.display.uuid == displayUUID {
                return fs.space.id
            }
            usleep(100_000)
        }
        return nil
    }

    private func waitForFullScreenExit(windowId: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if inspector.fullScreenSpace(hostingWindow: windowId) == nil &&
               !inspector.spaceIds(forWindow: windowId).isEmpty {
                return true
            }
            usleep(100_000)
        }
        return false
    }

    private func triggerEnterFullScreenMenuItem(pid: pid_t) -> Bool {
        let titles: Set<String> = [
            "enter full screen",
            "进入全屏幕",
            "進入全螢幕",
            "フルスクリーンにする",
            "vollbild ein",
            "activer le mode plein écran",
            "usar pantalla completa"
        ]
        return pressMatchingMenuItem(pid: pid) { title, _ in
            titles.contains(title)
        }
    }

    private func triggerExitFullScreenMenuItem(pid: pid_t) -> Bool {
        let titles: Set<String> = [
            "exit full screen",
            "退出全屏幕",
            "離開全螢幕",
            "フルスクリーンを解除",
            "vollbild aus",
            "quitter le mode plein écran",
            "salir de pantalla completa"
        ]
        return pressMatchingMenuItem(pid: pid) { title, _ in
            titles.contains(title)
        }
    }

    private func triggerTileLeftFullScreen(windowId: Int, pid: pid_t) -> Bool {
        let pressedMenuBar = pressMatchingMenuItem(pid: pid) { title, parentTitle in
            isFullScreenLeftTileMenuItem(title: title, parentTitle: parentTitle)
        }
        if pressedMenuBar {
            return true
        }

        guard let axWindow = AXHelpers.windowElement(windowId: windowId, pid: pid),
              let fsButton = AXHelpers.elementAttribute(axWindow, kAXFullScreenButtonAttribute),
              AXUIElementPerformAction(fsButton, kAXShowMenuAction as CFString) == .success else {
            return false
        }
        usleep(250_000)

        for menu in AXHelpers.children(of: fsButton) {
            if searchAndPressMenu(menu, parentTitle: "", predicate: isFullScreenLeftTileMenuItem) {
                return true
            }
        }

        postShortcut(KeyShortcut(keyCode: 53, flags: []))
        return false
    }

    private func isFullScreenLeftTileMenuItem(title: String, parentTitle: String) -> Bool {
        let legacyTitles: Set<String> = [
            "tile window to left of screen",
            "将窗口拼贴到屏幕左侧",
            "將視窗並排顯示於螢幕左側",
            "ウインドウを画面の左側にタイル表示",
            "fenster links auf dem bildschirm anordnen",
            "juxtaposer la fenêtre à gauche de l’écran",
            "colocar ventana a la izquierda de la pantalla"
        ]
        if legacyTitles.contains(title) {
            return true
        }
        if (title.contains("tile") || title.contains("拼贴") || title.contains("並排")) &&
           (title.contains("left") || title.contains("左")) {
            return true
        }

        let isLeftOfScreen = [
            "left of screen",
            "屏幕左侧",
            "螢幕左側",
            "画面の左側",
            "linke bildschirmhälfte",
            "à gauche de l’écran",
            "izquierda de la pantalla"
        ].contains { title.contains($0) }

        let underFullScreenParent = [
            "full screen",
            "fullscreen",
            "全屏",
            "全螢幕",
            "フルスクリーン",
            "vollbild",
            "plein écran",
            "pantalla completa"
        ].contains { parentTitle.contains($0) }

        return isLeftOfScreen && underFullScreenParent
    }

    private func pressMatchingMenuItem(pid: pid_t, predicate: (String, String) -> Bool) -> Bool {
        let appElement = AXUIElementCreateApplication(pid)
        guard let menuBar = AXHelpers.elementAttribute(appElement, kAXMenuBarAttribute) else {
            return false
        }
        let topItems = AXHelpers.children(of: menuBar)
        for topItem in topItems.dropFirst(2) {
            let topTitle = normalizeMenuTitle(AXHelpers.stringAttribute(topItem, kAXTitleAttribute) ?? "")
            guard let menu = AXHelpers.children(of: topItem).first else { continue }
            if searchAndPressMenu(menu, parentTitle: topTitle, predicate: predicate) {
                return true
            }
        }
        return false
    }

    private func searchAndPressMenu(_ menu: AXUIElement, parentTitle: String, predicate: (String, String) -> Bool) -> Bool {
        for item in AXHelpers.children(of: menu) {
            let rawTitle = AXHelpers.stringAttribute(item, kAXTitleAttribute) ?? ""
            let normalized = normalizeMenuTitle(rawTitle)
            if !normalized.isEmpty && AXHelpers.isEnabled(item) && predicate(normalized, parentTitle) {
                let err = AXUIElementPerformAction(item, kAXPressAction as CFString)
                SpaceBootLogger.log("Menu AXPress '\(rawTitle)' (parent='\(parentTitle)') -> err=\(err.rawValue)")
                if err == .success {
                    return true
                }
            }
            for subMenu in AXHelpers.children(of: item) {
                if searchAndPressMenu(subMenu, parentTitle: normalized.isEmpty ? parentTitle : normalized, predicate: predicate) {
                    return true
                }
            }
        }
        return false
    }

    private func normalizeMenuTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func clickPoint(_ point: CGPoint) {
        moveMouse(to: point)
        usleep(80_000)
        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left),
           let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
            usleep(40_000)
            up.post(tap: .cghidEventTap)
        }
    }

    private func dragMouse(from start: CGPoint, to end: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        moveMouse(to: start)
        usleep(80_000)

        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) else {
            return
        }
        down.post(tap: .cghidEventTap)
        usleep(120_000)

        let steps = 16
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            let pt = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            if let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                drag.post(tap: .cghidEventTap)
            }
            usleep(18_000)
        }

        usleep(100_000)
        if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
            up.post(tap: .cghidEventTap)
        }
    }

    private func logFilterOnce(_ windowId: Int, _ message: String) {
        logFilterLock.lock()
        let isFirst = loggedFilteredWindowIds.insert(windowId).inserted
        logFilterLock.unlock()
        if isFirst {
            SpaceBootLogger.log(message)
        }
    }

    private func parkingFrame(for frame: WindowRect, on display: LiveDisplayInfo) -> WindowRect {
        let inset = 60.0
        return WindowRect(
            x: Int(display.cgFrame.minX + inset),
            y: Int(display.cgFrame.minY + inset),
            width: min(frame.width, Int(max(400, display.cgFrame.width - inset * 2))),
            height: min(frame.height, Int(max(300, display.cgFrame.height - inset * 2)))
        )
    }

    private func isWindow(_ windowId: Int, onSpace spaceId: Int) -> Bool {
        inspector.spaceIds(forWindow: windowId).contains(spaceId)
    }

    private func putBack(windowId: Int, pid: pid_t, frame: WindowRect, spaceId: Int) {
        if !moveWindow(windowId, pid: pid, to: frame, joining: spaceId, sizeFirst: false) {
            SpaceBootLogger.log("Relocate: wid=\(windowId) could not be moved back onto sp=\(spaceId) (\(describeWindow(windowId)))")
        }
    }

    private func moveWindow(_ windowId: Int, pid: pid_t, to frame: WindowRect, joining spaceId: Int, sizeFirst: Bool) -> Bool {
        let deadline = Date().addingTimeInterval(SpaceBootConfig.relocationJoinTimeoutSeconds)
        var attempts = 0
        var lastSetOk = false
        repeat {
            attempts += 1
            lastSetOk = applyAXFrameOnce(windowId: windowId, pid: pid, frame: frame, sizeFirst: sizeFirst)
            if waitForWindow(windowId, toJoinSpace: spaceId, timeout: 0.4) {
                if attempts > 1 {
                    SpaceBootLogger.log("Relocate: wid=\(windowId) joined sp=\(spaceId) on attempt \(attempts)")
                }
                return true
            }
        } while Date() < deadline
        SpaceBootLogger.log("Relocate: wid=\(windowId) still not on sp=\(spaceId) after \(attempts) attempt(s) (last AX set \(lastSetOk ? "accepted" : "failed"))")
        return false
    }

    private func describeWindow(_ windowId: Int) -> String {
        let frame = inspector.listAllUserWindows().first(where: { $0.windowId == windowId }).map { "\($0.frame)" } ?? "not listed"
        return "now \(frame) sp=\(inspector.spaceIds(forWindow: windowId))"
    }

    private func disableEnhancedUserInterface(pid: pid_t) -> () -> Void {
        let app = AXUIElementCreateApplication(pid)
        let attribute = "AXEnhancedUserInterface"
        guard AXHelpers.boolAttribute(app, attribute) == true else {
            return {}
        }
        AXUIElementSetAttributeValue(app, attribute as CFString, kCFBooleanFalse)
        return { AXUIElementSetAttributeValue(app, attribute as CFString, kCFBooleanTrue) }
    }

    private func waitForWindow(_ windowId: Int, toJoinSpace spaceId: Int, timeout: TimeInterval = SpaceBootConfig.relocationJoinTimeoutSeconds) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if inspector.spaceIds(forWindow: windowId).contains(spaceId) {
                return true
            }
            usleep(50_000)
        }
        return false
    }

    private func moveMouse(to point: CGPoint) {
        CGWarpMouseCursorPosition(point)
        if let moveEvent = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            moveEvent.post(tap: .cghidEventTap)
        }
    }

    private func clickSafePointOnDisplay(_ display: LiveDisplayInfo) {
        let windowsOnSpace = inspector.listAllUserWindows().filter {
            $0.spaceIds.contains(display.currentSpaceId)
        }
        let rects = windowsOnSpace.map {
            CGRect(x: $0.frame.x, y: $0.frame.y, width: $0.frame.width, height: $0.frame.height)
        }

        // Keep every fallback candidate below the menu bar (minY + 48) so we never click a menu bar item or notch.
        let safeTopPoint = CGPoint(x: display.cgFrame.midX, y: display.cgFrame.minY + 48)
        let candidates: [CGPoint] = [
            display.cgCenter,
            CGPoint(x: display.cgFrame.minX + 40, y: display.cgFrame.maxY - 60),
            CGPoint(x: display.cgFrame.maxX - 40, y: display.cgFrame.maxY - 60),
            safeTopPoint
        ]

        let targetPoint = candidates.first { pt in
            !rects.contains(where: { $0.contains(pt) })
        } ?? safeTopPoint

        moveMouse(to: targetPoint)
        usleep(40_000)

        let source = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: targetPoint, mouseButton: .left),
           let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: targetPoint, mouseButton: .left) {
            down.post(tap: .cghidEventTap)
            usleep(30_000)
            up.post(tap: .cghidEventTap)
        }
    }

    private func postShortcut(_ shortcut: KeyShortcut) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: shortcut.keyCode, keyDown: false) else {
            return
        }
        keyDown.flags = shortcut.flags
        keyUp.flags = shortcut.flags

        keyDown.post(tap: .cghidEventTap)
        usleep(50_000)
        keyUp.post(tap: .cghidEventTap)
    }

    /// Returns how many milliseconds it waited (0 if no conflicting modifier was held).
    private func waitForConflictingModifiersRelease() -> Int {
        let conflicting: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]
        let start = Date()
        let deadline = start.addingTimeInterval(0.45)
        while Date() < deadline, !CGEventSource.flagsState(.hidSystemState).intersection(conflicting).isEmpty {
            usleep(15_000)
        }
        return Int(Date().timeIntervalSince(start) * 1000)
    }

    private func waitForSpaceArrival(
        displayUUID: String,
        targetSpaceId: Int,
        settleMicros: useconds_t,
        pollMicros: useconds_t = SpaceBootConfig.spaceSwitchPollMicros
    ) -> Bool {
        let deadline = Date().addingTimeInterval(SpaceBootConfig.spaceSwitchTimeoutSeconds)
        while Date() < deadline {
            usleep(pollMicros)
            if let live = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
               live.currentSpaceId == targetSpaceId {
                usleep(settleMicros)
                return true
            }
        }
        return false
    }

    private func waitForSpaceChange(
        displayUUID: String,
        previousSpaceId: Int,
        settleMicros: useconds_t,
        pollMicros: useconds_t = SpaceBootConfig.spaceSwitchPollMicros
    ) -> Bool {
        let deadline = Date().addingTimeInterval(SpaceBootConfig.spaceSwitchTimeoutSeconds)
        while Date() < deadline {
            usleep(pollMicros)
            if let live = inspector.listDisplays().first(where: { $0.uuid == displayUUID }),
               live.currentSpaceId != previousSpaceId {
                usleep(settleMicros)
                return true
            }
        }
        return false
    }
}
