import ApplicationServices
import Cocoa
import CoreGraphics
import Foundation

struct DisplaySpaceShortfall {
    let displayUUID: String
    let displayName: String
    let required: Int
    let available: Int
    let cappedAtOSLimit: Bool
}

struct SpaceProvisionResult {
    let addedCount: Int
    let shortfalls: [DisplaySpaceShortfall]
    let updatedLiveDisplays: [LiveDisplayInfo]

    var hasShortfalls: Bool { !shortfalls.isEmpty }
}

/// Automatically provisions missing native Desktop Spaces before a boot begins using Mission Control's
/// Accessibility tree (`mc.display` → `mc.spaces` → `mc.spaces.add`), with SIP enabled and zero Dock code injection.
///
/// Discovers Mission Control structurally without OS-version checks so it handles both:
/// - macOS 27+ (`com.apple.WindowManager`), where `mc.display` groups are direct children of `AXApplication`
///   (and `com.apple.dock` may expose no `mc` group or an empty stub), and
/// - macOS 14–26 (`com.apple.dock`), where `mc.display` groups live inside an `mc` container group.
///
/// All missing Spaces across all displays are added inside a single open/close Mission Control session
/// (~0.5–0.9s total), verified via SkyLight `SpaceInspector.listDisplays()`, and Mission Control is
/// unconditionally dismissed (including defensive visual-scaling dismissal if AX layout changes on a future
/// macOS) before returning so boot window placement always runs on a clean Desktop.
final class SpaceProvisioner {
    private enum Constants {
        static let hostBundleIds = ["com.apple.WindowManager", "com.apple.dock"]
        static let exposeAwakeNotification = "com.apple.expose.awake" as CFString

        static let rootIdentifier = "mc"
        static let displayIdentifier = "mc.display"
        static let spacesIdentifier = "mc.spaces"
        static let addButtonIdentifier = "mc.spaces.add"

        static let escapeKeyCode: CGKeyCode = 53
        static let keyPressMicros: useconds_t = 35_000
        static let maxSpacesBarSearchDepth = 2
        static let maxDisplaySearchDepth = 4
        static let maxPressAttemptsPerSpace = 2
        static let displayFrameMatchTolerancePx: Double = 40.0

        static let maxVisualScaleSamples = 6
        static let baselineMinLogicalWidth: Double = 300.0
        static let baselineMinLogicalHeight: Double = 200.0
        static let baselineUnscaledRatio: Double = 0.90
        static let missionControlScaledRatio: Double = 0.80
        static let visualSettleTimeoutSeconds: TimeInterval = 1.0
        static let visualSettlePostMicros: useconds_t = 150_000
    }

    private struct ProvisionRequest {
        let displayUUID: String
        let displayName: String
        let cgFrame: CGRect
        let targetCount: Int
        let toCreate: Int
    }

    private struct WindowSizeSample {
        let windowId: Int
        let logicalWidth: Double
        let logicalHeight: Double
    }

    private typealias CoreDockSendNotificationFn = @convention(c) (CFString, UnsafeMutableRawPointer?) -> Int32

    private let inspector: SpaceInspector
    private let sendDockNotification: CoreDockSendNotificationFn?

    init(inspector: SpaceInspector) {
        self.inspector = inspector
        self.sendDockNotification = PrivateFrameworks.dockSymbol(
            "CoreDockSendNotification", as: CoreDockSendNotificationFn.self
        )
    }

    /// Ensures each display in `displayPairs` has at least `saved.effectiveRequiredDesktopSpaceCount` Desktop Spaces
    /// (up to macOS's 16-Desktop-per-display cap). No-ops in 0ms when live Spaces already suffice.
    func ensureDesktopSpaces(
        for displayPairs: [(saved: DisplayLayout, live: LiveDisplayInfo)],
        isCancelled: () -> Bool = { false }
    ) -> SpaceProvisionResult {
        let separateSpaces = NSScreen.screensHaveSeparateSpaces
        let requests = computeRequests(for: displayPairs, separateSpaces: separateSpaces)

        guard !requests.isEmpty else {
            let live = inspector.listDisplays()
            let shortfalls = computeShortfalls(for: displayPairs, liveDisplays: live, separateSpaces: separateSpaces)
            return SpaceProvisionResult(addedCount: 0, shortfalls: shortfalls, updatedLiveDisplays: live)
        }

        guard AXIsProcessTrusted() else {
            SpaceBootLogger.log("SpaceProvisioner: skipped auto-creation (Accessibility permission not granted)")
            let live = inspector.listDisplays()
            return SpaceProvisionResult(
                addedCount: 0,
                shortfalls: computeShortfalls(for: displayPairs, liveDisplays: live, separateSpaces: separateSpaces),
                updatedLiveDisplays: live
            )
        }

        let summary = requests.map { "\($0.displayName)(+\($0.toCreate))" }.joined(separator: ", ")
        SpaceBootLogger.log("SpaceProvisioner: provisioning missing Desktop Spaces [\(summary)]")

        var totalAdded = 0
        withMissionControlSession {
            for req in requests {
                guard !isCancelled() else {
                    SpaceBootLogger.log("SpaceProvisioner: cancelled mid-provisioning")
                    break
                }
                guard isMissionControlOpen() else {
                    SpaceBootLogger.log("SpaceProvisioner: Mission Control was dismissed externally; aborting remaining displays")
                    break
                }
                totalAdded += createSpaces(for: req, isCancelled: isCancelled)
            }
        }

        let updatedLive = inspector.listDisplays()
        let shortfalls = computeShortfalls(for: displayPairs, liveDisplays: updatedLive, separateSpaces: separateSpaces)
        SpaceBootLogger.log("SpaceProvisioner: done added=\(totalAdded) remainingShortfalls=\(shortfalls.count)")
        return SpaceProvisionResult(addedCount: totalAdded, shortfalls: shortfalls, updatedLiveDisplays: updatedLive)
    }

    // MARK: - Planning & Shortfall Math

    private func computeRequests(
        for displayPairs: [(saved: DisplayLayout, live: LiveDisplayInfo)],
        separateSpaces: Bool
    ) -> [ProvisionRequest] {
        if !separateSpaces {
            let maxRequired = displayPairs.map { $0.saved.effectiveRequiredDesktopSpaceCount }.max() ?? 0
            guard let targetLive = resolveSharedSpaceDisplay(in: displayPairs.map(\.live)),
                  let req = makeRequest(display: targetLive, effectiveRequired: maxRequired) else {
                return []
            }
            return [req]
        }

        var seenUUIDs: Set<String> = []
        var requests: [ProvisionRequest] = []
        for (saved, live) in displayPairs {
            guard seenUUIDs.insert(live.uuid).inserted else { continue }
            if let req = makeRequest(display: live, effectiveRequired: saved.effectiveRequiredDesktopSpaceCount) {
                requests.append(req)
            }
        }
        return requests
    }

    private func makeRequest(display: LiveDisplayInfo, effectiveRequired: Int) -> ProvisionRequest? {
        let currentDesktops = display.desktopSpaceIds.count
        let headroom = max(0, SpaceBootConfig.maxSpacesPerDisplay - currentDesktops)
        let needed = max(0, effectiveRequired - currentDesktops)
        let toCreate = min(needed, headroom)
        guard toCreate > 0 else { return nil }
        return ProvisionRequest(
            displayUUID: display.uuid,
            displayName: display.name,
            cgFrame: display.cgFrame,
            targetCount: currentDesktops + toCreate,
            toCreate: toCreate
        )
    }

    private func computeShortfalls(
        for displayPairs: [(saved: DisplayLayout, live: LiveDisplayInfo)],
        liveDisplays: [LiveDisplayInfo],
        separateSpaces: Bool
    ) -> [DisplaySpaceShortfall] {
        if !separateSpaces {
            let maxRequired = displayPairs.map { $0.saved.effectiveRequiredDesktopSpaceCount }.max() ?? 0
            guard let targetLive = resolveSharedSpaceDisplay(in: liveDisplays) else { return [] }
            let available = targetLive.desktopSpaceIds.count
            guard available < maxRequired else { return [] }
            return [DisplaySpaceShortfall(
                displayUUID: targetLive.uuid,
                displayName: targetLive.name,
                required: maxRequired,
                available: available,
                cappedAtOSLimit: maxRequired > SpaceBootConfig.maxSpacesPerDisplay
            )]
        }

        var seenUUIDs: Set<String> = []
        var shortfalls: [DisplaySpaceShortfall] = []
        for (saved, initialLive) in displayPairs {
            guard seenUUIDs.insert(initialLive.uuid).inserted else { continue }
            let required = saved.effectiveRequiredDesktopSpaceCount
            let live = liveDisplays.first(where: { $0.uuid == initialLive.uuid }) ?? initialLive
            let available = live.desktopSpaceIds.count
            if available < required {
                shortfalls.append(DisplaySpaceShortfall(
                    displayUUID: live.uuid,
                    displayName: live.name,
                    required: required,
                    available: available,
                    cappedAtOSLimit: required > SpaceBootConfig.maxSpacesPerDisplay
                ))
            }
        }
        return shortfalls
    }

    /// When "Displays have separate Spaces" is off, macOS hosts all Desktop Spaces under the `"Main"` entry
    /// (or the main display with non-empty Spaces).
    private func resolveSharedSpaceDisplay(in displays: [LiveDisplayInfo]) -> LiveDisplayInfo? {
        if let mainTagged = displays.first(where: { $0.uuid == "Main" }) {
            return mainTagged
        }
        let mainId = CGMainDisplayID()
        if let byMainId = displays.first(where: { inspector.displayID(forUUID: $0.uuid) == mainId }) {
            return byMainId
        }
        return displays.first(where: { !$0.desktopSpaceIds.isEmpty }) ?? displays.first
    }

    // MARK: - Mission Control Session Lifecycle

    /// Opens Mission Control (if not already open), invokes `body`, and unconditionally dismisses Mission Control
    /// and waits for the desktop zoom-out animation to finish before returning so boot never runs over an overlay.
    private func withMissionControlSession(_ body: () -> Void) {
        let baseline = captureUnscaledWindowBaseline()
        var didRequestOpen = false
        var everObservedAXOpen = isMissionControlOpen()

        // Register cleanup BEFORE opening Mission Control so every exit path leaves a clean Desktop.
        defer {
            if isMissionControlOpen() {
                dismissMissionControl(baseline: baseline)
            } else if didRequestOpen && !everObservedAXOpen {
                // If AX discovery failed (e.g. a future macOS renamed Mission Control identifiers) but Mission
                // Control opened visually, dismiss it defensively via Escape so boot never runs over thumbnails.
                if hasMissionControlThumbnailScaling(baseline: baseline) || baseline.isEmpty {
                    SpaceBootLogger.log("SpaceProvisioner: Mission Control AX tree was not detected; sending Escape defensively")
                    postKeyPress(Constants.escapeKeyCode)
                    waitForVisualSettle(baseline: baseline)
                }
            } else if didRequestOpen {
                waitForVisualSettle(baseline: baseline)
            }
        }

        if !everObservedAXOpen {
            didRequestOpen = true
            let usedDockNotification = openMissionControlPrimary()
            let primaryTimeout = usedDockNotification
                ? min(SpaceBootConfig.missionControlPrimaryOpenTimeoutSeconds, SpaceBootConfig.missionControlOpenTimeoutSeconds)
                : SpaceBootConfig.missionControlOpenTimeoutSeconds

            if waitForMissionControlOpen(timeout: primaryTimeout) {
                everObservedAXOpen = true
            } else if usedDockNotification && !hasMissionControlThumbnailScaling(baseline: baseline) {
                // `CoreDockSendNotification` can occasionally be dropped during transient focus states; fall back
                // to launching Mission Control.app only when visual scaling confirms it did not already open.
                let remaining = max(0.5, SpaceBootConfig.missionControlOpenTimeoutSeconds - primaryTimeout)
                SpaceBootLogger.log("SpaceProvisioner: retrying Mission Control open via Mission Control.app")
                launchMissionControlApp()
                everObservedAXOpen = waitForMissionControlOpen(timeout: remaining)
            }
        }

        guard everObservedAXOpen else {
            SpaceBootLogger.log("SpaceProvisioner: Mission Control AX display groups did not appear within timeout")
            logMissionControlDiagnosticSummary()
            return
        }
        usleep(SpaceBootConfig.missionControlOpenSettleMicros)
        body()
    }

    private func createSpaces(
        for req: ProvisionRequest,
        isCancelled: () -> Bool
    ) -> Int {
        var added = 0
        var iterations = 0

        while iterations < req.toCreate && !isCancelled() {
            guard isMissionControlOpen() else {
                SpaceBootLogger.log("SpaceProvisioner: Mission Control closed while provisioning \(req.displayName)")
                break
            }

            let beforeCount = liveDesktopCount(for: req.displayUUID)
            if beforeCount >= req.targetCount {
                break
            }
            iterations += 1

            let created = pressAddSpaceWithRetry(
                displayUUID: req.displayUUID,
                displayName: req.displayName,
                displayFrame: req.cgFrame,
                beforeCount: beforeCount
            )
            if created {
                added += 1
            } else {
                SpaceBootLogger.log("SpaceProvisioner: stopped early on \(req.displayName) after adding \(added)/\(req.toCreate)")
                break
            }
        }
        return added
    }

    private func pressAddSpaceWithRetry(
        displayUUID: String,
        displayName: String,
        displayFrame: CGRect,
        beforeCount: Int
    ) -> Bool {
        for attempt in 1...Constants.maxPressAttemptsPerSpace {
            // Re-check live count before retrying in case attempt 1 landed right after its timeout.
            if liveDesktopCount(for: displayUUID) > beforeCount {
                return true
            }

            guard let addButton = findAddSpaceButton(
                displayUUID: displayUUID,
                displayFrame: displayFrame
            ) else {
                if attempt == 1 {
                    SpaceBootLogger.log("SpaceProvisioner: mc.spaces.add not found for \(displayName) (attempt 1); retrying")
                    usleep(SpaceBootConfig.missionControlRetrySettleMicros)
                    continue
                }
                SpaceBootLogger.log("SpaceProvisioner: mc.spaces.add unavailable for \(displayName)")
                return false
            }

            guard AXHelpers.isEnabled(addButton) else {
                SpaceBootLogger.log("SpaceProvisioner: mc.spaces.add disabled on \(displayName) (likely OS 16-Space limit)")
                return false
            }

            let err = AXUIElementPerformAction(addButton, kAXPressAction as CFString)
            if err != .success {
                SpaceBootLogger.log("SpaceProvisioner: AXPress mc.spaces.add err=\(err.rawValue) on \(displayName) (attempt \(attempt))")
                if attempt < Constants.maxPressAttemptsPerSpace {
                    usleep(SpaceBootConfig.missionControlRetrySettleMicros)
                }
                continue
            }

            if waitForDesktopCountIncrease(displayUUID: displayUUID, above: beforeCount) {
                SpaceBootLogger.log("SpaceProvisioner: created Desktop Space #\(beforeCount + 1) on \(displayName)")
                return true
            }
            if attempt < Constants.maxPressAttemptsPerSpace {
                usleep(SpaceBootConfig.missionControlRetrySettleMicros)
            }
        }
        return liveDesktopCount(for: displayUUID) > beforeCount
    }

    /// Triggers Mission Control via `CoreDockSendNotification` when available (returns `true`),
    /// otherwise launches `Mission Control.app` directly (returns `false`).
    private func openMissionControlPrimary() -> Bool {
        if let send = sendDockNotification {
            let status = send(Constants.exposeAwakeNotification, nil)
            if status == 0 {
                return true
            }
            SpaceBootLogger.log("SpaceProvisioner: CoreDockSendNotification returned status=\(status); falling back to Mission Control.app")
        }
        launchMissionControlApp()
        return false
    }

    private func launchMissionControlApp() {
        let mcURL = URL(fileURLWithPath: "/System/Applications/Mission Control.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: mcURL, configuration: config, completionHandler: nil)
    }

    /// Idempotently closes Mission Control using Escape first (never accidentally re-opens if already closing),
    /// falling back to the Dock expose toggle only if Escape did not dismiss it, then waits for visual un-scaling.
    private func dismissMissionControl(baseline: [WindowSizeSample]) {
        postKeyPress(Constants.escapeKeyCode)
        if !waitForMissionControlClosed(timeout: SpaceBootConfig.missionControlCloseTimeoutSeconds) {
            if isMissionControlOpen(), let send = sendDockNotification {
                _ = send(Constants.exposeAwakeNotification, nil)
                _ = waitForMissionControlClosed(timeout: SpaceBootConfig.missionControlCloseTimeoutSeconds)
            }
        }
        waitForVisualSettle(baseline: baseline)
    }

    private func postKeyPress(_ keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            return
        }
        down.post(tap: .cghidEventTap)
        usleep(Constants.keyPressMicros)
        up.post(tap: .cghidEventTap)
    }

    private func isMissionControlOpen() -> Bool {
        !findMissionControlDisplayGroups().isEmpty
    }

    private func waitForMissionControlOpen(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if isMissionControlOpen() {
                return true
            }
            usleep(SpaceBootConfig.missionControlPollMicros)
        }
        return isMissionControlOpen()
    }

    private func waitForMissionControlClosed(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isMissionControlOpen() {
                return true
            }
            usleep(SpaceBootConfig.missionControlPollMicros)
        }
        return !isMissionControlOpen()
    }

    // MARK: - Visual Thumbnail Scaling Guards

    /// Captures currently onscreen normal windows whose CoreGraphics bounds match their logical AX size
    /// (excluding pre-scaled thumbnails such as Stage Manager side strips).
    private func captureUnscaledWindowBaseline() -> [WindowSizeSample] {
        var samples: [WindowSizeSample] = []
        for win in inspector.listOnscreenUserWindows() {
            guard win.rect.width >= SpaceBootConfig.minimumWindowWidth,
                  win.rect.height >= SpaceBootConfig.minimumWindowHeight else { continue }
            guard let axWin = AXHelpers.windowElement(windowId: win.windowId, pid: win.pid),
                  let axFrame = AXHelpers.frame(of: axWin),
                  axFrame.width >= Constants.baselineMinLogicalWidth,
                  axFrame.height >= Constants.baselineMinLogicalHeight else { continue }
            if win.rect.width >= axFrame.width * Constants.baselineUnscaledRatio &&
               win.rect.height >= axFrame.height * Constants.baselineUnscaledRatio {
                samples.append(WindowSizeSample(
                    windowId: win.windowId,
                    logicalWidth: axFrame.width,
                    logicalHeight: axFrame.height
                ))
                if samples.count >= Constants.maxVisualScaleSamples {
                    break
                }
            }
        }
        return samples
    }

    /// True if any window that was unscaled before we opened Mission Control is currently shrunk below 80%
    /// of its logical AX dimensions (the geometric signature of Mission Control overview thumbnails).
    private func hasMissionControlThumbnailScaling(baseline: [WindowSizeSample]) -> Bool {
        hasScaledWindow(in: baseline, threshold: Constants.missionControlScaledRatio)
    }

    private func hasScaledWindow(in baseline: [WindowSizeSample], threshold: Double) -> Bool {
        guard !baseline.isEmpty else { return false }
        let onscreenById = Dictionary(
            inspector.listOnscreenUserWindows().map { ($0.windowId, $0.rect) },
            uniquingKeysWith: { first, _ in first }
        )
        for sample in baseline {
            guard let rect = onscreenById[sample.windowId] else { continue }
            if rect.width < sample.logicalWidth * threshold &&
               rect.height < sample.logicalHeight * threshold {
                return true
            }
        }
        return false
    }

    /// Waits for Mission Control's zoom-out animation to restore onscreen window frames before boot starts.
    private func waitForVisualSettle(baseline: [WindowSizeSample]) {
        guard !baseline.isEmpty else {
            usleep(SpaceBootConfig.missionControlCloseSettleMicros)
            return
        }
        let deadline = Date().addingTimeInterval(Constants.visualSettleTimeoutSeconds)
        while Date() < deadline {
            if !hasScaledWindow(in: baseline, threshold: Constants.baselineUnscaledRatio) {
                usleep(Constants.visualSettlePostMicros)
                return
            }
            usleep(SpaceBootConfig.missionControlPollMicros)
        }
        usleep(Constants.visualSettlePostMicros)
    }

    // MARK: - AX Tree Navigation (WindowManager & Dock -> mc.display -> mc.spaces -> mc.spaces.add)

    /// Structurally locates live `mc.display` groups across Mission Control host processes without OS checks.
    private func findMissionControlDisplayGroups() -> [AXUIElement] {
        for bundleId in Constants.hostBundleIds {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                let groups = extractDisplayGroups(from: axApp)
                if !groups.isEmpty {
                    return groups
                }
            }
        }
        return []
    }

    /// Extracts `mc.display` groups from either:
    /// - direct children of `AXApplication` (macOS 27+ `com.apple.WindowManager`), or
    /// - children of an `mc` container group (macOS 14–26 `com.apple.dock`), skipping any empty `mc` stub.
    private func extractDisplayGroups(from axApp: AXUIElement) -> [AXUIElement] {
        let topLevel = AXHelpers.children(of: axApp)
        let direct = topLevel.filter {
            AXHelpers.stringAttribute($0, kAXIdentifierAttribute) == Constants.displayIdentifier
        }
        if !direct.isEmpty {
            return direct
        }
        for child in topLevel where AXHelpers.stringAttribute(child, kAXIdentifierAttribute) == Constants.rootIdentifier {
            let nested = AXHelpers.children(of: child).filter {
                AXHelpers.stringAttribute($0, kAXIdentifierAttribute) == Constants.displayIdentifier
            }
            if !nested.isEmpty {
                return nested
            }
        }
        return []
    }

    private func findAddSpaceButton(
        displayUUID: String,
        displayFrame: CGRect
    ) -> AXUIElement? {
        let displayGroups = findMissionControlDisplayGroups()
        guard let matchedDisplay = resolveDisplayGroup(
            displayGroups,
            displayUUID: displayUUID,
            displayFrame: displayFrame
        ) else {
            return nil
        }

        // Fast path: locate `mc.spaces` and search only inside the Spaces bar (depth 2 covers both
        // `mc.spaces -> mc.spaces.add` and `mc.spaces -> mc.spaces.list -> mc.spaces.add`), skipping window thumbnails.
        if let spacesBar = AXHelpers.children(of: matchedDisplay).first(where: {
            AXHelpers.stringAttribute($0, kAXIdentifierAttribute) == Constants.spacesIdentifier
        }) {
            return findElementByIdentifier(
                Constants.addButtonIdentifier,
                under: spacesBar,
                maxDepth: Constants.maxSpacesBarSearchDepth
            )
        }

        // Fallback bounded BFS in case a future macOS wraps `mc.spaces` inside an intermediate container.
        return findElementByIdentifier(
            Constants.addButtonIdentifier,
            under: matchedDisplay,
            maxDepth: Constants.maxDisplaySearchDepth
        )
    }

    private func resolveDisplayGroup(
        _ groups: [AXUIElement],
        displayUUID: String,
        displayFrame: CGRect
    ) -> AXUIElement? {
        guard !groups.isEmpty else { return nil }

        // 1. Primary: exact CGDirectDisplayID via `AXDisplayID`.
        if let targetId = inspector.displayID(forUUID: displayUUID) {
            if let exact = groups.first(where: { AXHelpers.uint32Attribute($0, "AXDisplayID") == targetId }) {
                return exact
            }
        }

        // 2. Secondary: Quartz screen frame distance within strict tolerance (never comparing against `.zero`).
        if displayFrame.width > 0, displayFrame.height > 0 {
            let candidates: [(element: AXUIElement, distance: Double)] = groups.compactMap { group in
                guard let rect = AXHelpers.frame(of: group) else { return nil }
                return (group, frameDistance(rect, displayFrame))
            }
            if let best = candidates.min(by: { $0.distance < $1.distance }),
               best.distance <= Constants.displayFrameMatchTolerancePx {
                return best.element
            }
        }

        // 3. Single-monitor fallback ONLY when there is genuinely one display group and one active display.
        if groups.count == 1 && inspector.listDisplays().count == 1 {
            return groups[0]
        }
        return nil
    }

    private func findElementByIdentifier(_ identifier: String, under root: AXUIElement, maxDepth: Int) -> AXUIElement? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var head = 0
        while head < queue.count {
            let (node, depth) = queue[head]
            head += 1
            if AXHelpers.stringAttribute(node, kAXIdentifierAttribute) == identifier {
                return node
            }
            guard depth < maxDepth else { continue }
            for child in AXHelpers.children(of: node) {
                queue.append((child, depth + 1))
            }
        }
        return nil
    }

    private func logMissionControlDiagnosticSummary() {
        var hostSummaries: [String] = []
        for bundleId in Constants.hostBundleIds {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) {
                let axApp = AXUIElementCreateApplication(app.processIdentifier)
                let children = AXHelpers.children(of: axApp).prefix(6).map { child -> String in
                    let role = AXHelpers.stringAttribute(child, kAXRoleAttribute) ?? "?"
                    let ident = AXHelpers.stringAttribute(child, kAXIdentifierAttribute) ?? ""
                    return ident.isEmpty ? role : "\(role)(\(ident))"
                }
                hostSummaries.append("\(bundleId):[\(children.joined(separator: ","))]")
            }
        }
        if !hostSummaries.isEmpty {
            SpaceBootLogger.log("SpaceProvisioner: AX host snapshot \(hostSummaries.joined(separator: " "))")
        }
    }

    private func frameDistance(_ a: CGRect, _ b: CGRect) -> Double {
        abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height)
    }

    // MARK: - SkyLight Read-Back Verification

    private func liveDesktopCount(for displayUUID: String) -> Int {
        inspector.listDisplays().first(where: { $0.uuid == displayUUID })?.desktopSpaceIds.count ?? 0
    }

    private func waitForDesktopCountIncrease(displayUUID: String, above previousCount: Int) -> Bool {
        let deadline = Date().addingTimeInterval(SpaceBootConfig.missionControlAddSpaceTimeoutSeconds)
        while Date() < deadline {
            if liveDesktopCount(for: displayUUID) > previousCount {
                return true
            }
            usleep(SpaceBootConfig.missionControlPollMicros)
        }
        return liveDesktopCount(for: displayUUID) > previousCount
    }
}
