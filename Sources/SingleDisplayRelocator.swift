import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation
import ObjectiveC.runtime

/// Narrow host interface required by `SingleDisplayRelocator` to interact with Space switching and AX metadata.
protocol SingleDisplayRelocationHost: AnyObject {
    func focusDisplay(_ display: LiveDisplayInfo)
    @discardableResult
    func ensureSpaceVisible(displayUUID: String, spaceId: Int) -> Bool
    @discardableResult
    func postSpaceSwitchWithoutMouse(displayUUID: String, targetSpaceId: Int) -> Bool
    func waitForCleanModifiersBeforeDrag()
    func raiseWindow(windowId: Int, pid: pid_t)
    func trafficLightFrames(windowId: Int, pid: pid_t) -> (minimize: CGRect?, fullScreen: CGRect?)
    func readAXWindowFrame(windowId: Int, pid: pid_t) -> WindowRect?
    func restoreWindowFrameAfterAbortedDrag(windowId: Int, pid: pid_t, frame: WindowRect)
}

/// Self-verifying cross-Space window relocation ladder for single-display macOS setups (SIP enabled, zero Dock injection).
///
/// Multi-display setups continue using the helper-display AX bounce in `WindowController.relocateWindow`.
/// On single-display setups (where no helper display exists), `SingleDisplayRelocator` tries four ordered
/// tiers, confirming every move via `SpaceInspector.spaceIds(forWindow:) == [targetSpaceId]`:
/// - Tier 2a (`processAssign`): `SLSProcessAssignToSpace` for unpinned, single-window apps (~100ms, silent).
/// - Tier 2b (`bridgedOperation`): `SLSBridgedMoveWindowsToManagedSpaceOperation` / legacy Sonoma SkyLight (~60ms, silent).
/// - Tier 3 (`dockDragSwitch`): `CoreDockSendDragWindowMessage(1, wid)` + keyboard Space switch + `(2, wid)` (~880ms, zero clicks).
/// - Tier 4 (`titlebarDrag`): AX-guarded micro-drag verified titlebar drag + keyboard Space switch (last-resort fallback).
final class SingleDisplayRelocator {
    enum Tier: String {
        case processAssign = "Tier2a-ProcessAssign"
        case bridgedOperation = "Tier2b-BridgedMove"
        case dockDragSwitch = "Tier3-DockDragSwitch"
        case titlebarDrag = "Tier4-TitlebarDrag"
    }

    struct MoveRequest {
        let windowId: Int
        let pid: pid_t
        let appId: String
        let appName: String
        let sourceSpaceId: Int
        let targetSpaceId: Int
        let displayUUID: String
    }

    struct Outcome {
        let moved: Bool
        let tier: Tier?
        let isSilent: Bool
    }

    // MARK: - Constants & Private Symbol Signatures

    private enum Constants {
        static let spacesDomain = "com.apple.spaces" as CFString
        static let appBindingsKey = "app-bindings" as CFString

        static let dockDragStartAction: Int32 = 1
        static let dockDragEndAction: Int32 = 2

        static let maxAncestorWalkDepth = 12
        static let menuBarSafeInsetPx: Double = 36.0
        static let windowEdgeMarginPx: Double = 14.0
        static let trafficLightClearancePx: Double = 16.0
        static let microDragEdgeClearancePx: Double = 12.0
        static let microDragStepCount = 2

        static let raiseSettleMicros: useconds_t = 90_000
        static let mouseMoveSettleMicros: useconds_t = 35_000
        static let mouseDownSettleMicros: useconds_t = 45_000
        static let microDragStepMicros: useconds_t = 22_000
        static let microDragVerifySettleMicros: useconds_t = 40_000

        static let forbiddenTitlebarRoles: Set<String> = [
            "AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXTextField",
            "AXSearchField", "AXComboBox", "AXRadioButton", "AXTab", "AXTabGroup",
            "AXLink", "AXSlider", "AXSegmentedControl", "AXSplitGroup", "AXScrollBar",
            "AXWebArea", "AXImage", "AXDisclosureTriangle", "AXIncrementor",
            "AXColorWell", "AXMenuBarItem", "AXMenuItem", "AXPopover", "AXSheet"
        ]
    }

    private typealias ProcessAssignToSpaceFn = @convention(c) (UInt32, pid_t, UInt64) -> Int32
    private typealias MoveWindowsToManagedSpaceFn = @convention(c) (UInt32, CFArray, UInt64) -> Void
    private typealias AddWindowsToSpacesFn = @convention(c) (UInt32, CFArray, CFArray) -> Void
    private typealias RemoveWindowsFromSpacesFn = @convention(c) (UInt32, CFArray, CFArray) -> Void
    private typealias DockSendDragWindowMessageFn = @convention(c) (Int32, UInt32) -> Int32

    private static let sendDockDragWindowMessage: DockSendDragWindowMessageFn? =
        PrivateFrameworks.dockSymbol("CoreDockSendDragWindowMessage", as: DockSendDragWindowMessageFn.self)

    private let inspector: SpaceInspector
    private let connectionId: UInt32

    private let processAssignToSpace: ProcessAssignToSpaceFn?
    private let bridgedOperation: BridgedMoveOperation?
    private let moveWindowsToManagedSpace: MoveWindowsToManagedSpaceFn?
    private let addWindowsToSpaces: AddWindowsToSpacesFn?
    private let removeWindowsFromSpaces: RemoveWindowsFromSpacesFn?

    private let bridgedBreaker = TierCircuitBreaker(
        name: "Tier2b-BridgedMove",
        limit: SpaceBootConfig.bridgedConsecutiveFailureLimit
    )
    private let dockDragBreaker = TierCircuitBreaker(
        name: "Tier3-DockDragSwitch",
        limit: SpaceBootConfig.dockDragConsecutiveFailureLimit
    )

    init(inspector: SpaceInspector) {
        self.inspector = inspector
        self.connectionId = PrivateFrameworks.mainConnectionId
        self.processAssignToSpace = PrivateFrameworks.skyLightSymbol(
            "SLSProcessAssignToSpace", as: ProcessAssignToSpaceFn.self
        )
        self.bridgedOperation = BridgedMoveOperation.resolve()
        self.moveWindowsToManagedSpace = PrivateFrameworks.skyLightSymbol(
            "SLSMoveWindowsToManagedSpace", as: MoveWindowsToManagedSpaceFn.self
        )
        self.addWindowsToSpaces = PrivateFrameworks.skyLightSymbol(
            "CGSAddWindowsToSpaces", as: AddWindowsToSpacesFn.self
        )
        self.removeWindowsFromSpaces = PrivateFrameworks.skyLightSymbol(
            "CGSRemoveWindowsFromSpaces", as: RemoveWindowsFromSpacesFn.self
        )
    }

    /// Sends a defensive drag-release notification (`action = 2`) for any leftover Dock drag session
    /// (called on app startup and shutdown/signal termination).
    static func clearStuckDockDragState() {
        guard let send = sendDockDragWindowMessage else { return }
        _ = send(Constants.dockDragEndAction, 0)
    }

    /// True if at least one general multi-window silent or Dock-drag relocation tier is available.
    /// Intentionally excludes Tier 2a (`processAssignToSpace`), which only handles single-window apps.
    var hasReliableRelocation: Bool {
        let bridgedAvailable = (bridgedOperation != nil || moveWindowsToManagedSpace != nil) && !bridgedBreaker.isDisabled
        let dockDragAvailable = Self.sendDockDragWindowMessage != nil && !dockDragBreaker.isDisabled
        return bridgedAvailable || dockDragAvailable
    }

    /// True if any relocation tier (including Accessibility titlebar drag fallback) is available.
    var canRelocate: Bool {
        hasReliableRelocation || AXIsProcessTrusted()
    }

    /// Attempts to move `request.windowId` across Desktop Spaces on `request.displayUUID` without a helper display.
    func moveWindow(_ request: MoveRequest, host: SingleDisplayRelocationHost) -> Outcome {
        guard request.sourceSpaceId != request.targetSpaceId, request.targetSpaceId > 0 else {
            return Outcome(moved: true, tier: nil, isSilent: true)
        }

        let liveSpaces = inspector.spaceIds(forWindow: request.windowId)
        guard !liveSpaces.isEmpty else {
            SpaceBootLogger.log("SingleDisplay: wid=\(request.windowId) (\(request.appName)) disappeared before relocation")
            return Outcome(moved: false, tier: nil, isSilent: true)
        }
        if liveSpaces == [request.targetSpaceId] {
            return Outcome(moved: true, tier: nil, isSilent: true)
        }
        if liveSpaces.count > 1 {
            SpaceBootLogger.log("SingleDisplay: skip multi-Space/All-Desktops wid=\(request.windowId) (\(request.appName)) sp=\(liveSpaces)")
            return Outcome(moved: false, tier: nil, isSilent: true)
        }
        if inspector.fullScreenSpace(hostingWindow: request.windowId) != nil {
            SpaceBootLogger.log("SingleDisplay: skip Fullscreen/Split wid=\(request.windowId) (\(request.appName))")
            return Outcome(moved: false, tier: nil, isSilent: true)
        }

        // Tier 2a: silent process-to-Space assignment for unpinned single-window apps.
        if tryProcessAssignMove(request) {
            return Outcome(moved: true, tier: .processAssign, isSilent: true)
        }

        // Tier 2b: silent SkyLight bridged / legacy move (auto-disables after consecutive failures on macOS 15+).
        if tryBridgedMove(request) {
            return Outcome(moved: true, tier: .bridgedOperation, isSilent: true)
        }

        // Tier 3: Dock drag-window session + keyboard Space switch (zero clicks, works on macOS 14–27+).
        if tryDockDragSwitchMove(request, host: host) {
            return Outcome(moved: true, tier: .dockDragSwitch, isSilent: false)
        }

        // Tier 4: AX-verified micro-drag titlebar fallback.
        if tryTitlebarDragMove(request, host: host) {
            return Outcome(moved: true, tier: .titlebarDrag, isSilent: false)
        }

        return Outcome(moved: false, tier: nil, isSilent: false)
    }

    // MARK: - Tier 2a: SLSProcessAssignToSpace (Single-Window Unpinned Apps)

    private func tryProcessAssignMove(_ request: MoveRequest) -> Bool {
        guard connectionId != 0,
              let assignFn = processAssignToSpace,
              !request.appId.isEmpty else {
            return false
        }
        guard !hasPinnedSpaceBinding(bundleId: request.appId) else {
            SpaceBootLogger.log("SingleDisplay[Tier2a]: skip pinned app \(request.appName) (\(request.appId))")
            return false
        }
        guard !inspector.hasFullScreenWindow(forPid: request.pid) else {
            return false
        }

        // Only safe when `request.windowId` is the sole Space-bound window (including panels/minimized) of `pid`.
        let pidWindows = inspector.allSpaceBoundWindowIds(forPid: request.pid)
        guard pidWindows == [request.windowId] else {
            return false
        }

        let err = assignFn(connectionId, request.pid, UInt64(request.targetSpaceId))
        guard err == 0 else {
            SpaceBootLogger.log("SingleDisplay[Tier2a]: SLSProcessAssignToSpace err=\(err) wid=\(request.windowId) (\(request.appName))")
            return false
        }

        var bindingCleared = false
        defer {
            if !bindingCleared {
                _ = assignFn(connectionId, request.pid, 0)
            }
        }

        let arrived = waitForExclusiveArrival(windowId: request.windowId, targetSpaceId: request.targetSpaceId)
        _ = assignFn(connectionId, request.pid, 0)
        bindingCleared = true
        usleep(SpaceBootConfig.processAssignClearSettleMicros)

        if arrived && inspector.spaceIds(forWindow: request.windowId) == [request.targetSpaceId] {
            SpaceBootLogger.log("SingleDisplay[Tier2a]: wid=\(request.windowId) (\(request.appName)) sp=\(request.sourceSpaceId) -> sp=\(request.targetSpaceId) ok")
            return true
        }
        return false
    }

    private func hasPinnedSpaceBinding(bundleId: String) -> Bool {
        let normalizedTarget = bundleId.lowercased()
        CFPreferencesAppSynchronize(Constants.spacesDomain)
        guard let bindings = CFPreferencesCopyAppValue(Constants.appBindingsKey, Constants.spacesDomain) as? [String: Any] else {
            return false
        }
        return bindings.keys.contains { $0.lowercased() == normalizedTarget }
    }

    // MARK: - Tier 2b: SLSBridgedMoveWindowsToManagedSpaceOperation / Sonoma Legacy

    private func tryBridgedMove(_ request: MoveRequest) -> Bool {
        guard connectionId != 0, !bridgedBreaker.isDisabled else { return false }

        var attempted = false

        if let bridged = bridgedOperation {
            attempted = true
            let dispatched = bridged.performMove(
                windowId: request.windowId,
                targetSpaceId: request.targetSpaceId
            )
            if dispatched && waitForExclusiveArrival(windowId: request.windowId, targetSpaceId: request.targetSpaceId) {
                bridgedBreaker.recordSuccess()
                SpaceBootLogger.log("SingleDisplay[Tier2b]: bridged op wid=\(request.windowId) (\(request.appName)) -> sp=\(request.targetSpaceId) ok")
                return true
            }
        }

        // Legacy Sonoma (macOS 14.x) silent fallback.
        if let moveFn = moveWindowsToManagedSpace {
            attempted = true
            moveFn(connectionId, [request.windowId] as CFArray, UInt64(request.targetSpaceId))
            if waitForExclusiveArrival(windowId: request.windowId, targetSpaceId: request.targetSpaceId) {
                bridgedBreaker.recordSuccess()
                SpaceBootLogger.log("SingleDisplay[Tier2b]: SLSMoveWindowsToManagedSpace wid=\(request.windowId) (\(request.appName)) -> sp=\(request.targetSpaceId) ok")
                return true
            }
        }

        if let addFn = addWindowsToSpaces, let removeFn = removeWindowsFromSpaces {
            attempted = true
            let winArr = [request.windowId] as CFArray
            addFn(connectionId, winArr, [request.targetSpaceId] as CFArray)
            removeFn(connectionId, winArr, [request.sourceSpaceId] as CFArray)
            if waitForExclusiveArrival(windowId: request.windowId, targetSpaceId: request.targetSpaceId) {
                bridgedBreaker.recordSuccess()
                SpaceBootLogger.log("SingleDisplay[Tier2b]: CGSAdd/Remove wid=\(request.windowId) (\(request.appName)) -> sp=\(request.targetSpaceId) ok")
                return true
            }
        }

        if attempted && windowStillExists(request.windowId) {
            bridgedBreaker.recordFailure(windowId: request.windowId)
        }
        return false
    }

    // MARK: - Tier 3: CoreDockSendDragWindowMessage + Keyboard Space Switch

    private func tryDockDragSwitchMove(_ request: MoveRequest, host: SingleDisplayRelocationHost) -> Bool {
        guard let send = Self.sendDockDragWindowMessage,
              !dockDragBreaker.isDisabled,
              let wid32 = UInt32(exactly: request.windowId) else {
            return false
        }
        guard !isLeftMouseButtonDown() else {
            SpaceBootLogger.log("SingleDisplay[Tier3]: deferred wid=\(request.windowId) while left mouse button is held")
            return false
        }
        guard let liveDisplay = inspector.listDisplays().first(where: { $0.uuid == request.displayUUID }) else {
            return false
        }

        // Dock's drag session attaches cleanly when the window's current Space is visible and display-focused.
        guard host.ensureSpaceVisible(displayUUID: request.displayUUID, spaceId: request.sourceSpaceId) else {
            return false
        }
        host.focusDisplay(liveDisplay)
        host.waitForCleanModifiersBeforeDrag()

        let startErr = send(Constants.dockDragStartAction, wid32)
        guard startErr == 0 else {
            SpaceBootLogger.log("SingleDisplay[Tier3]: CoreDockSendDragWindowMessage(1, \(wid32)) err=\(startErr)")
            if windowStillExists(request.windowId) {
                dockDragBreaker.recordFailure(windowId: request.windowId)
            }
            return false
        }

        var dragArmed = true
        defer {
            if dragArmed {
                _ = send(Constants.dockDragEndAction, wid32)
            }
        }

        usleep(SpaceBootConfig.dockDragArmSettleMicros)
        let switched = host.postSpaceSwitchWithoutMouse(
            displayUUID: request.displayUUID,
            targetSpaceId: request.targetSpaceId
        )

        // Release Dock's drag session BEFORE polling arrival so Dock commits the window onto the new Space
        // cleanly and never stays armed during wait loops.
        if switched {
            usleep(SpaceBootConfig.dockDragPreReleaseSettleMicros)
        }
        dragArmed = false
        _ = send(Constants.dockDragEndAction, wid32)
        usleep(SpaceBootConfig.dockDragReleaseSettleMicros)

        guard switched else {
            SpaceBootLogger.log("SingleDisplay[Tier3]: keyboard Space switch failed while holding wid=\(request.windowId)")
            if windowStillExists(request.windowId) {
                dockDragBreaker.recordFailure(windowId: request.windowId)
            }
            return false
        }

        if waitForExclusiveArrival(windowId: request.windowId, targetSpaceId: request.targetSpaceId) {
            dockDragBreaker.recordSuccess()
            SpaceBootLogger.log("SingleDisplay[Tier3]: wid=\(request.windowId) (\(request.appName)) sp=\(request.sourceSpaceId) -> sp=\(request.targetSpaceId) ok")
            return true
        }

        SpaceBootLogger.log("SingleDisplay[Tier3]: wid=\(request.windowId) (\(request.appName)) did not land on sp=\(request.targetSpaceId) (now sp=\(inspector.spaceIds(forWindow: request.windowId)))")
        if windowStillExists(request.windowId) {
            dockDragBreaker.recordFailure(windowId: request.windowId)
        }
        return false
    }

    // MARK: - Tier 4: AX-Guarded Titlebar Micro-Drag + Keyboard Space Switch

    private func tryTitlebarDragMove(_ request: MoveRequest, host: SingleDisplayRelocationHost) -> Bool {
        guard AXIsProcessTrusted(), !isLeftMouseButtonDown() else { return false }
        guard let liveDisplay = inspector.listDisplays().first(where: { $0.uuid == request.displayUUID }) else {
            return false
        }
        guard host.ensureSpaceVisible(displayUUID: request.displayUUID, spaceId: request.sourceSpaceId) else {
            return false
        }
        host.focusDisplay(liveDisplay)
        host.raiseWindow(windowId: request.windowId, pid: request.pid)
        usleep(Constants.raiseSettleMicros)

        guard let beforeFrame = host.readAXWindowFrame(windowId: request.windowId, pid: request.pid)
            ?? inspector.listAllUserWindows().first(where: { $0.windowId == request.windowId })?.frame else {
            return false
        }

        guard let dragPoint = findSafeTitlebarDragPoint(
            request: request,
            windowFrame: beforeFrame,
            displayFrame: liveDisplay.cgFrame,
            host: host
        ) else {
            SpaceBootLogger.log("SingleDisplay[Tier4]: no AX-safe titlebar drag point for wid=\(request.windowId) (\(request.appName))")
            return false
        }

        host.waitForCleanModifiersBeforeDrag()

        guard let endPoint = performVerifiedMicroDrag(
            from: dragPoint,
            beforeFrame: beforeFrame,
            displayFrame: liveDisplay.cgFrame,
            request: request,
            host: host
        ) else {
            return false
        }

        let switched: Bool
        do {
            defer {
                postGuaranteedMouseUp(at: endPoint)
                usleep(SpaceBootConfig.titlebarReleaseSettleMicros)
            }
            switched = host.postSpaceSwitchWithoutMouse(
                displayUUID: request.displayUUID,
                targetSpaceId: request.targetSpaceId
            )
        }

        if switched && waitForExclusiveArrival(windowId: request.windowId, targetSpaceId: request.targetSpaceId) {
            SpaceBootLogger.log("SingleDisplay[Tier4]: titlebar drag wid=\(request.windowId) (\(request.appName)) sp=\(request.sourceSpaceId) -> sp=\(request.targetSpaceId) ok")
            return true
        }

        // Restore the original frame on the source Space if our micro-drag shifted the window but the switch failed.
        if inspector.spaceIds(forWindow: request.windowId).contains(request.sourceSpaceId) {
            host.restoreWindowFrameAfterAbortedDrag(windowId: request.windowId, pid: request.pid, frame: beforeFrame)
        }
        SpaceBootLogger.log("SingleDisplay[Tier4]: wid=\(request.windowId) (\(request.appName)) did not land on sp=\(request.targetSpaceId)")
        return false
    }

    /// Probes candidate titlebar coordinates and returns the first point verified by system-wide AX hit-testing
    /// to belong exclusively to `request.windowId` on a non-interactive titlebar region inside `displayFrame`.
    private func findSafeTitlebarDragPoint(
        request: MoveRequest,
        windowFrame: WindowRect,
        displayFrame: CGRect,
        host: SingleDisplayRelocationHost
    ) -> CGPoint? {
        let lights = host.trafficLightFrames(windowId: request.windowId, pid: request.pid)
        let trafficMaxX = [lights.minimize?.maxX, lights.fullScreen?.maxX].compactMap { $0 }.max()
        let trafficMidY = lights.fullScreen?.midY ?? lights.minimize?.midY

        let leftBound = max(
            Double(windowFrame.x) + Constants.windowEdgeMarginPx,
            (trafficMaxX ?? (Double(windowFrame.x) + 74.0)) + Constants.trafficLightClearancePx
        )
        let rightBound = Double(windowFrame.x + windowFrame.width) - Constants.windowEdgeMarginPx
        guard rightBound > leftBound + 20 else { return nil }

        let yCandidates: [Double] = [
            trafficMidY ?? (Double(windowFrame.y) + 14.0),
            Double(windowFrame.y) + 10.0,
            Double(windowFrame.y) + 18.0
        ]
        let xFractions: [Double] = [0.5, 0.25, 0.75, 0.12, 0.88]
        let minSafeY = displayFrame.minY + Constants.menuBarSafeInsetPx
        let systemWide = AXUIElementCreateSystemWide()

        for y in yCandidates {
            guard y >= minSafeY, y < displayFrame.maxY - 4 else { continue }
            for frac in xFractions {
                let x = leftBound + (rightBound - leftBound) * frac
                let point = CGPoint(x: x, y: y)
                guard displayFrame.contains(point),
                      isSafeTitlebarPoint(point, systemWide: systemWide, request: request) else {
                    continue
                }
                return point
            }
        }
        return nil
    }

    private func isSafeTitlebarPoint(_ point: CGPoint, systemWide: AXUIElement, request: MoveRequest) -> Bool {
        var hitRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef) == .success,
              let hit = hitRef else {
            return false
        }
        guard AXHelpers.pid(of: hit) == request.pid,
              AXHelpers.owningWindowId(of: hit) == request.windowId else {
            return false
        }

        var current: AXUIElement? = hit
        for _ in 0..<Constants.maxAncestorWalkDepth {
            guard let element = current else { break }
            if let role = AXHelpers.stringAttribute(element, kAXRoleAttribute) {
                if Constants.forbiddenTitlebarRoles.contains(role) {
                    return false
                }
                if role == kAXWindowRole {
                    return true
                }
            }
            current = AXHelpers.elementAttribute(element, kAXParentAttribute)
        }
        return true
    }

    /// Presses left mouse button at `start`, drags inward by 6px, and confirms the window actually moved via AX.
    /// If verification fails, releases the mouse button immediately, restores `beforeFrame`, and returns `nil`.
    /// When it returns a non-nil `CGPoint`, the left mouse button is STILL HELD and the caller must release it.
    private func performVerifiedMicroDrag(
        from start: CGPoint,
        beforeFrame: WindowRect,
        displayFrame: CGRect,
        request: MoveRequest,
        host: SingleDisplayRelocationHost
    ) -> CGPoint? {
        let source = CGEventSource(stateID: .hidSystemState)
        CGWarpMouseCursorPosition(start)
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: start, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
        }
        usleep(Constants.mouseMoveSettleMicros)

        guard let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) else {
            return nil
        }
        down.setIntegerValueField(.mouseEventClickState, value: 1)
        down.post(tap: .cghidEventTap)
        usleep(Constants.mouseDownSettleMicros)

        // Choose horizontal drag direction inward from the display edge so right-edge windows aren't clamped.
        let totalDragPx = SpaceBootConfig.titlebarMicroDragStepPx * Double(Constants.microDragStepCount)
        let direction: Double = (start.x + totalDragPx + Constants.microDragEdgeClearancePx < displayFrame.maxX) ? 1.0 : -1.0

        var endPoint = start
        for step in 1...Constants.microDragStepCount {
            endPoint = CGPoint(x: start.x + direction * SpaceBootConfig.titlebarMicroDragStepPx * Double(step), y: start.y)
            if let drag = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: endPoint, mouseButton: .left) {
                drag.setIntegerValueField(.mouseEventClickState, value: 1)
                drag.post(tap: .cghidEventTap)
            }
            usleep(Constants.microDragStepMicros)
        }
        usleep(Constants.microDragVerifySettleMicros)

        let afterFrame = host.readAXWindowFrame(windowId: request.windowId, pid: request.pid)
        let movedPx = afterFrame.map { max(abs($0.x - beforeFrame.x), abs($0.y - beforeFrame.y)) } ?? 0
        guard movedPx >= SpaceBootConfig.titlebarDragVerifyMinDeltaPx else {
            postGuaranteedMouseUp(at: endPoint)
            SpaceBootLogger.log("SingleDisplay[Tier4]: micro-drag did not move wid=\(request.windowId) (\(request.appName)) (delta=\(movedPx)px); aborting")
            return nil
        }
        return endPoint
    }

    private func postGuaranteedMouseUp(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        if let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            up.post(tap: .cghidEventTap)
            return
        }
        if let fallback = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            fallback.post(tap: .cghidEventTap)
        }
    }

    // MARK: - Verification Helpers

    private func waitForExclusiveArrival(windowId: Int, targetSpaceId: Int) -> Bool {
        let deadline = Date().addingTimeInterval(SpaceBootConfig.singleDisplayArrivalTimeoutSeconds)
        while Date() < deadline {
            if inspector.spaceIds(forWindow: windowId) == [targetSpaceId] {
                return true
            }
            usleep(SpaceBootConfig.singleDisplayArrivalPollMicros)
        }
        return inspector.spaceIds(forWindow: windowId) == [targetSpaceId]
    }

    private func windowStillExists(_ windowId: Int) -> Bool {
        !inspector.spaceIds(forWindow: windowId).isEmpty
    }

    private func isLeftMouseButtonDown() -> Bool {
        CGEventSource.buttonState(.hidSystemState, button: .left)
    }
}

// MARK: - Supporting Types

/// Disables a relocation tier for the current app session once failures occur across `limit` distinct windows
/// (resetting on any success so transient single-window glitches never permanently disable a working tier).
private final class TierCircuitBreaker {
    private let name: String
    private let limit: Int
    private let lock = NSLock()
    private var failedWindowIds: Set<Int> = []
    private var disabled = false

    init(name: String, limit: Int) {
        self.name = name
        self.limit = max(1, limit)
    }

    var isDisabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return disabled
    }

    func recordSuccess() {
        lock.lock()
        failedWindowIds.removeAll()
        lock.unlock()
    }

    func recordFailure(windowId: Int) {
        lock.lock()
        failedWindowIds.insert(windowId)
        let trippedNow = !disabled && failedWindowIds.count >= limit
        if trippedNow {
            disabled = true
        }
        let count = failedWindowIds.count
        lock.unlock()

        if trippedNow {
            SpaceBootLogger.log("SingleDisplay[\(name)]: disabling for session after \(count) distinct window failures")
        }
    }
}

/// Encapsulates dynamic lookup, Objective-C type-encoding validation, and exact ARC-safe IMP invocation
/// of SkyLight's `SLSBridgedMoveWindowsToManagedSpaceOperation`.
private struct BridgedMoveOperation {
    // Objective-C `alloc` and `initWithWindows:spaceID:` return +1 retained references (`Unmanaged<AnyObject>?`).
    // Passing `allocated.toOpaque()` transfers the +1 ownership into `init`, and `takeRetainedValue()` hands the
    // initialized instance's +1 ownership to Swift ARC with zero leaks or over-releases.
    private typealias AllocIMP = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
    private typealias InitMoveIMP = @convention(c) (UnsafeMutableRawPointer, Selector, NSArray, UInt64) -> Unmanaged<AnyObject>?
    private typealias PerformIMP = @convention(c) (AnyObject, Selector) -> Void

    private static let className = "SLSBridgedMoveWindowsToManagedSpaceOperation"
    private static let allocSelector = NSSelectorFromString("alloc")
    private static let initSelector = NSSelectorFromString("initWithWindows:spaceID:")
    private static let performSelector = NSSelectorFromString("performWithWMBridgeDelegate")

    private let opClass: AnyClass
    private let allocIMP: AllocIMP
    private let initIMP: InitMoveIMP
    private let performIMP: PerformIMP

    static func resolve() -> BridgedMoveOperation? {
        guard let cls: AnyClass = NSClassFromString(className),
              let allocMethod = class_getClassMethod(cls, allocSelector),
              let initMethod = class_getInstanceMethod(cls, initSelector),
              let performMethod = class_getInstanceMethod(cls, performSelector) else {
            return nil
        }

        // Validate exact Objective-C argument counts and encodings before casting IMPs:
        // initWithWindows:spaceID: -> return '@', arg2 '@', arg3 'Q' (UInt64)
        // performWithWMBridgeDelegate -> return 'v' (Void), 2 args (self, _cmd)
        guard method_getNumberOfArguments(initMethod) == 4,
              method_getNumberOfArguments(performMethod) == 2,
              encodingStartsWith(method: initMethod, argIndex: nil, prefix: "@"),
              encodingStartsWith(method: initMethod, argIndex: 2, prefix: "@"),
              encodingStartsWith(method: initMethod, argIndex: 3, prefix: "Q"),
              encodingStartsWith(method: performMethod, argIndex: nil, prefix: "v") else {
            return nil
        }

        return BridgedMoveOperation(
            opClass: cls,
            allocIMP: unsafeBitCast(method_getImplementation(allocMethod), to: AllocIMP.self),
            initIMP: unsafeBitCast(method_getImplementation(initMethod), to: InitMoveIMP.self),
            performIMP: unsafeBitCast(method_getImplementation(performMethod), to: PerformIMP.self)
        )
    }

    func performMove(windowId: Int, targetSpaceId: Int) -> Bool {
        guard let wid32 = UInt32(exactly: windowId), targetSpaceId > 0 else { return false }
        return autoreleasepool {
            guard let allocated = allocIMP(opClass, Self.allocSelector),
                  let initialized = initIMP(
                    allocated.toOpaque(),
                    Self.initSelector,
                    [NSNumber(value: wid32)] as NSArray,
                    UInt64(targetSpaceId)
                  ) else {
                return false
            }
            let op = initialized.takeRetainedValue()
            performIMP(op, Self.performSelector)
            return true
        }
    }

    private static func encodingStartsWith(method: Method, argIndex: UInt32?, prefix: String) -> Bool {
        let raw: UnsafeMutablePointer<CChar>?
        if let idx = argIndex {
            raw = method_copyArgumentType(method, idx)
        } else {
            raw = method_copyReturnType(method)
        }
        guard let cStr = raw else { return false }
        defer { free(cStr) }
        return String(cString: cStr).hasPrefix(prefix)
    }
}
