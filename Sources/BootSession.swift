import Cocoa
import Foundation

/// Represents a native Fullscreen (1 window) or Split View (2 windows) Space to assemble or adjust during a boot.
final class FullScreenGroup {
    let displayUUID: String
    let displayName: String
    let kind: SpaceKind
    let splitRatio: Double?
    let stagingSpaceId: Int
    let isHomeSpace: Bool
    var memberSlots: [BootSlot] = []
    var liveFullScreenSpaceId: Int?
    var completed = false
    var attempts = 0
    var notBefore: Date?

    init(
        displayUUID: String,
        displayName: String,
        kind: SpaceKind,
        splitRatio: Double?,
        stagingSpaceId: Int,
        isHomeSpace: Bool
    ) {
        self.displayUUID = displayUUID
        self.displayName = displayName
        self.kind = kind
        self.splitRatio = splitRatio
        self.stagingSpaceId = stagingSpaceId
        self.isHomeSpace = isHomeSpace
    }

    var label: String {
        let names = memberSlots.map(\.record.appName).joined(separator: " | ")
        return "\(kind.rawValue) [\(names)] → \(displayName)"
    }
}

/// A profile window resolved against the live displays when a boot starts.
/// Targets are bound to Space IDs (not positions), so macOS reordering Spaces mid-boot cannot redirect windows.
final class BootSlot {
    let record: WindowRecord
    let order: Int
    let displayUUID: String
    let displayName: String
    let spaceIndex: Int
    let targetSpaceId: Int
    /// True when `targetSpaceId` is the display's home Desktop Space (keeps native + folded slots in one wave).
    let isHomeSpace: Bool
    /// True only when this slot originally belonged to the display's recorded active Space (wins z-order ties on fold).
    let wasRecordedHomeSpace: Bool
    let isFullScreenMember: Bool
    weak var fullScreenGroup: FullScreenGroup?

    var windowId: Int?
    var pid: pid_t = 0
    var boundAt: Date?
    /// False while bound to a window whose Accessibility metadata could not be checked yet (it sat on a hidden Space).
    var verified = true
    var verifyAttempts = 0
    var placedAt: Date?
    /// Backoff after a failed placement attempt.
    var notBefore: Date?
    var placementFailures = 0
    var missingSince: Date?
    var expectedFrame: WindowRect
    var driftStreak = 0
    var relocations = 0
    var relocationExhausted = false
    var windowRequests = 0
    var requestSwitchFailures = 0
    /// While in the future, a launch / New Window request for this slot is still being answered.
    var requestInFlightUntil: Date?
    /// Cleared once a placed window closed: the slot then only waits for the app's own replacement window.
    var allowWindowRequests = true
    var waitDeadline: Date?
    var gaveUp = false

    init(
        record: WindowRecord,
        order: Int,
        displayUUID: String,
        displayName: String,
        spaceIndex: Int,
        targetSpaceId: Int,
        isHomeSpace: Bool,
        wasRecordedHomeSpace: Bool? = nil,
        isFullScreenMember: Bool = false,
        fullScreenGroup: FullScreenGroup? = nil
    ) {
        self.record = record
        self.order = order
        self.displayUUID = displayUUID
        self.displayName = displayName
        self.spaceIndex = spaceIndex
        self.targetSpaceId = targetSpaceId
        self.isHomeSpace = isHomeSpace
        self.wasRecordedHomeSpace = wasRecordedHomeSpace ?? isHomeSpace
        self.isFullScreenMember = isFullScreenMember
        self.fullScreenGroup = fullScreenGroup
        self.expectedFrame = record.frame
    }

    var appId: String { record.appId }
    /// Still waiting for a window.
    var isOpen: Bool { windowId == nil && !gaveUp }
    var awaitsPlacement: Bool { windowId != nil && placedAt == nil }
    var label: String { "\(record.appName) → \(displayName) space[\(spaceIndex)]" }
}

/// Event-driven boot pipeline:
/// 1. Every missing app is cold-launched up front (one per `coldLaunchStaggerSeconds`), without waiting on any Space.
/// 2. A single executor — the only code that switches Spaces or moves windows — places each window as soon as it is
///    ready. Windows that opened on the wrong Space are relocated (`WindowController.relocateWindow`), so a slow app
///    no longer lands on whatever Space happens to be visible when it finally opens.
/// 3. Once the fast apps are done, control returns to the user. Slow or login-gated apps (e.g. one waiting for the
///    user to confirm a login) keep being watched in the background and are placed whenever their window shows up.
///
/// Apps whose display has several Desktops but no helper display to bounce through (single display, or every
/// other display in fullscreen) are instead launched on their own Space, which is held until their window opens.
final class BootSession {
    struct Summary {
        let placed: Int
        let total: Int
        /// Apps whose windows are still expected (foreground) or never arrived (background).
        let waitingApps: [String]
        let createdSpaces: Int
        let foldedSpaces: Int
    }

    private enum HomeTarget {
        case desktop(displayUUID: String, spaceId: Int)
        case fullScreenGroup(displayUUID: String, group: FullScreenGroup)
    }

    private let inspector: SpaceInspector
    private let controller: WindowController
    private let launcher: AppLauncher
    private let profileName: String
    private let launchMissing: Bool
    private let createdSpaces: Int
    private let foldedSpaces: Int
    private let slots: [BootSlot]
    private let fullScreenGroups: [FullScreenGroup]
    private let homeTargets: [HomeTarget]
    private let managedSpaceIds: Set<Int>
    private let startedAt = Date()
    /// Cold apps that are not launched up front because a window of theirs could not be moved to its Space later.
    private var deferredApps: Set<String> = []
    private var spacesNeedingRestack: Set<Int> = []

    /// Windows open before the boot; they are moved into place but never settle-guarded afterwards.
    private var preexistingIds: Set<Int> = []
    /// Windows that do not count as new arrivals.
    private var baselineIds: Set<Int> = []
    private var claimedIds: Set<Int> = []
    private var rejectedIds: Set<Int> = []
    private var runningAtStart: Set<String> = []
    /// Subset of `runningAtStart` that already showed at least one main window when boot began.
    /// Running apps with zero main windows (e.g. closed with Cmd+W or still on a login/startup splash) are woken
    /// once and then follow the same first-window wait as cold launches instead of being treated as ready.
    private var readyAtStart: Set<String> = []
    private var lastArrivalAt: [String: Date] = [:]
    private var promptSince: [String: Date] = [:]
    private var promptNudges: [String: Int] = [:]
    private var foregroundEndedAt: Date?
    private var pendingAtForegroundEnd: [BootSlot] = []
    private var isBackground = false

    // Shared with the cold-launch thread and shell-command termination handlers.
    private let stateLock = NSLock()
    /// Timestamp when SpaceBoot cold-launched or woke up an app that had no main window yet.
    private var launchStartedAt: [String: Date] = [:]
    private var queuedColdLaunches: Set<String> = []
    private var failedLaunches: Set<String> = []
    /// Slots whose `"command"` exited non-zero, keyed by slot identity.
    private var failedCommandSlots: [ObjectIdentifier: (status: Int32, detail: String)] = [:]
    private var cancelled = false

    private struct BootPlan {
        let slots: [BootSlot]
        let groups: [FullScreenGroup]
        let homes: [HomeTarget]
        let foldedSpaces: Int
    }

    init(
        profile: SpaceBootProfile,
        displayPairs: [(saved: DisplayLayout, live: LiveDisplayInfo)],
        launchMissing: Bool,
        createdSpaces: Int = 0,
        inspector: SpaceInspector,
        controller: WindowController,
        launcher: AppLauncher
    ) {
        self.inspector = inspector
        self.controller = controller
        self.launcher = launcher
        self.profileName = profile.name
        self.launchMissing = launchMissing
        self.createdSpaces = createdSpaces

        let plan = Self.buildPlan(displayPairs: displayPairs)
        self.foldedSpaces = plan.foldedSpaces
        self.slots = plan.slots
        self.fullScreenGroups = plan.groups
        self.homeTargets = plan.homes
        self.managedSpaceIds = Set(plan.slots.map(\.targetSpaceId))
    }

    private static func buildPlan(
        displayPairs: [(saved: DisplayLayout, live: LiveDisplayInfo)]
    ) -> BootPlan {
        var slots: [BootSlot] = []
        var groups: [FullScreenGroup] = []
        var homes: [HomeTarget] = []
        var foldedSpaces = 0

        for pair in displayPairs {
            let desktopIds = pair.live.desktopSpaceIds
            let sortedSpaces = pair.saved.spaces
                .sorted(by: { $0.spaceIndex < $1.spaceIndex })
                .filter { !$0.windows.isEmpty }

            // Precompute which Desktop Space ID is this display's home target so native + folded slots
            // sharing `desktopIds.last` are scheduled in the same wave without redundant switches.
            let displayHomeDesktopId = resolveHomeDesktopSpaceId(
                for: pair.saved,
                sortedSpaces: sortedSpaces,
                desktopIds: desktopIds
            )
            var desktopRank = 0
            var displayHome: HomeTarget?

            for space in sortedSpaces {
                let recordedHome = space.spaceIndex == pair.saved.activeSpaceIndex
                switch space.effectiveKind {
                case .desktop:
                    let targetSpaceId: Int
                    if desktopRank < desktopIds.count {
                        targetSpaceId = desktopIds[desktopRank]
                    } else if let fallbackId = desktopIds.last {
                        targetSpaceId = fallbackId
                        foldedSpaces += 1
                        SpaceBootLogger.log("BootSession: folding overflow Desktop space[\(space.spaceIndex)] on \(pair.saved.displayName) onto last Desktop sp=\(fallbackId)")
                    } else {
                        continue
                    }
                    desktopRank += 1
                    let inHomeWave = (targetSpaceId == displayHomeDesktopId)
                    for record in space.windows {
                        slots.append(BootSlot(
                            record: record,
                            order: slots.count,
                            displayUUID: pair.live.uuid,
                            displayName: pair.saved.displayName,
                            spaceIndex: space.spaceIndex,
                            targetSpaceId: targetSpaceId,
                            isHomeSpace: inHomeWave,
                            wasRecordedHomeSpace: recordedHome
                        ))
                    }
                    if recordedHome {
                        displayHome = .desktop(displayUUID: pair.live.uuid, spaceId: targetSpaceId)
                    }

                case .fullscreen, .split:
                    guard let stagingId = desktopIds.last else { continue }
                    let groupKind: SpaceKind = (space.effectiveKind == .split && space.windows.count >= 2) ? .split : .fullscreen
                    let group = FullScreenGroup(
                        displayUUID: pair.live.uuid,
                        displayName: pair.saved.displayName,
                        kind: groupKind,
                        splitRatio: groupKind == .split ? space.splitRatio : nil,
                        stagingSpaceId: stagingId,
                        isHomeSpace: recordedHome
                    )
                    let targetRecords = groupKind == .split ? Array(space.windows.prefix(2)) : Array(space.windows.prefix(1))
                    for record in targetRecords {
                        let slot = BootSlot(
                            record: record,
                            order: slots.count,
                            displayUUID: pair.live.uuid,
                            displayName: pair.saved.displayName,
                            spaceIndex: space.spaceIndex,
                            targetSpaceId: stagingId,
                            isHomeSpace: recordedHome,
                            wasRecordedHomeSpace: recordedHome,
                            isFullScreenMember: true,
                            fullScreenGroup: group
                        )
                        group.memberSlots.append(slot)
                        slots.append(slot)
                    }
                    groups.append(group)
                    if recordedHome {
                        displayHome = .fullScreenGroup(displayUUID: pair.live.uuid, group: group)
                    }
                }
            }

            if let displayHome {
                homes.append(displayHome)
            } else if let firstDesktop = desktopIds.first {
                homes.append(.desktop(displayUUID: pair.live.uuid, spaceId: firstDesktop))
            }
        }

        return BootPlan(slots: slots, groups: groups, homes: homes, foldedSpaces: foldedSpaces)
    }

    private static func resolveHomeDesktopSpaceId(
        for saved: DisplayLayout,
        sortedSpaces: [SpaceLayout],
        desktopIds: [Int]
    ) -> Int? {
        guard !desktopIds.isEmpty else { return nil }
        var rank = 0
        for space in sortedSpaces where space.effectiveKind == .desktop {
            let targetId = rank < desktopIds.count ? desktopIds[rank] : desktopIds[desktopIds.count - 1]
            if space.spaceIndex == saved.activeSpaceIndex {
                return targetId
            }
            rank += 1
        }
        return desktopIds.first
    }

    var isCancelled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }

    func cancel() {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
    }

    /// True while late windows are still expected or fresh placements are still being guarded.
    var hasPendingWork: Bool { !isCancelled && hasBackgroundWork() }

    // MARK: - Phases

    /// Busy phase: launches everything and places every window that shows up within a reasonable time.
    func runForeground() -> Summary {
        SpaceBootLogger.log("=== APPLY START profile=\(profileName) launchMissing=\(launchMissing) windows=\(slots.count) ===")
        bindExistingWindows()
        if launchMissing {
            startColdLaunches()
        }

        let deadline = startedAt.addingTimeInterval(SpaceBootConfig.foregroundPhaseMaxSeconds)
        while !isCancelled && Date() < deadline {
            if step() { continue }
            if !hasForegroundWork() { break }
            usleep(SpaceBootConfig.executorPollMicros)
        }
        guard !isCancelled else {
            SpaceBootLogger.log("=== APPLY CANCELLED profile=\(profileName) (superseded by a newer boot) ===")
            return makeSummary()
        }

        skipUnreachableSlots()
        for home in homeTargets {
            switch home {
            case .desktop(let displayUUID, let spaceId):
                controller.ensureSpaceVisible(displayUUID: displayUUID, spaceId: spaceId)
            case .fullScreenGroup(let displayUUID, let group):
                if let fsId = group.liveFullScreenSpaceId {
                    controller.ensureSpaceVisible(displayUUID: displayUUID, spaceId: fsId)
                } else {
                    controller.ensureSpaceVisible(displayUUID: displayUUID, spaceId: group.stagingSpaceId)
                }
            }
        }
        restackPendingVisibleSpaces()
        nudgeBlockedApps(
            windows: inspector.listAllUserWindows(),
            visibleIds: Set(inspector.listDisplays().map(\.currentSpaceId)),
            force: true
        )
        foregroundEndedAt = Date()
        pendingAtForegroundEnd = slots.filter(\.isOpen)

        let summary = makeSummary()
        SpaceBootLogger.log("=== APPLY FOREGROUND DONE profile=\(profileName) placed=\(summary.placed)/\(summary.total) waiting=\(summary.waitingApps) elapsed=\(elapsedText) ===")
        return summary
    }

    /// Background phase: places late windows (switching Spaces only while the user is idle, then switching back)
    /// and keeps guarding fresh placements, without blocking the user.
    func runBackground(completion: ((Summary) -> Void)?) {
        isBackground = true
        let deadline = startedAt.addingTimeInterval(SpaceBootConfig.pendingWindowWatchSeconds)

        while !isCancelled && hasBackgroundWork() {
            if Date() >= deadline {
                giveUpOpenSlots()
                break
            }
            if !step() {
                usleep(SpaceBootConfig.executorPollMicros * 2)
            }
        }

        let liveById = Dictionary(
            inspector.listAllUserWindows().map { ($0.windowId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let placed = countPlacedOnTarget(liveById: liveById)
        let missed = orderedUnique(
            pendingAtForegroundEnd
                .filter { !isSlotPlacedOnTarget($0, liveById: liveById) }
                .map(\.record.appName)
        )
        SpaceBootLogger.log("=== APPLY BACKGROUND DONE profile=\(profileName) placed=\(placed)/\(slots.count) missed=\(missed) cancelled=\(isCancelled) elapsed=\(elapsedText) ===")
        guard !isCancelled else { return }
        completion?(Summary(
            placed: placed,
            total: slots.count,
            waitingApps: missed,
            createdSpaces: createdSpaces,
            foldedSpaces: foldedSpaces
        ))
    }

    // MARK: - Scheduling

    /// One scheduling round. Returns true if it acted, so the caller schedules again right away.
    private func step() -> Bool {
        autoreleasepool {
            stepOnce()
        }
    }

    private func stepOnce() -> Bool {
        let now = Date()
        let displays = inspector.listDisplays()
        let windows = inspector.listAllUserWindows()
        let byId = Dictionary(windows.map { ($0.windowId, $0) }, uniquingKeysWith: { first, _ in first })
        var visible: [String: Int] = [:]
        for display in displays {
            visible[display.uuid] = display.currentSpaceId
        }
        let visibleIds = Set(visible.values)
        let idle = !isBackground || userIsIdle()
        // In the background, never switch while the user is active, or while a display shows a fullscreen Space
        // (switching back to it afterwards is not possible with Desktop shortcuts).
        let mayIntrude = idle && (!isBackground || displays.allSatisfy { $0.desktopSpaceIds.contains($0.currentSpaceId) })

        expireSlots(now: now, windows: windows)
        reapMissingWindows(byId: byId, now: now)
        if guardPlacedSlots(byId: byId, visible: visible, idle: idle, mayIntrude: mayIntrude, now: now) { return true }
        bindNewWindows(windows, displays: displays, visibleIds: visibleIds)
        markAlreadyInPlace(byId: byId)
        if idle && nudgeBlockedApps(windows: windows, visibleIds: visibleIds, force: false) { return true }

        // Moving a window that is already reachable never switches a Space, so it runs even while the user is busy.
        if let slot = nextPlacement(byId: byId, visible: visible, allowSwitch: false, held: [], now: now) {
            runSequence { place(slot, allowSwitch: false) }
            return true
        }
        guard mayIntrude else { return false }

        let held = heldDisplays(displays: displays, now: now)
        if let slot = nextWindowRequest(visible: visible, allowSwitch: false, held: held, now: now) {
            runSequence { requestWindow(slot) }
            return true
        }
        if let slot = nextPlacement(byId: byId, visible: visible, allowSwitch: true, held: held, now: now) {
            runSequence { place(slot, allowSwitch: true) }
            return true
        }
        if let slot = nextWindowRequest(visible: visible, allowSwitch: true, held: held, now: now) {
            runSequence { requestWindow(slot) }
            return true
        }
        if applyReadyFullScreenGroups(byId: byId, now: now) {
            return true
        }
        return false
    }

    /// Non-home Spaces first (so each display ends on its home Space without extra switches), then profile order.
    private func scheduledBefore(_ a: BootSlot, _ b: BootSlot) -> Bool {
        if a.isHomeSpace != b.isHomeSpace { return !a.isHomeSpace }
        return a.order < b.order
    }

    private func nextPlacement(byId: [Int: LiveWindowInfo], visible: [String: Int], allowSwitch: Bool, held: Set<String>, now: Date) -> BootSlot? {
        let ready = slots.filter { slot in
            guard slot.awaitsPlacement, let wid = slot.windowId, byId[wid] != nil else { return false }
            return slot.notBefore.map { now >= $0 } ?? true
        }.sorted(by: scheduledBefore)

        if let direct = ready.first(where: { !placementNeedsSwitch($0, byId[$0.windowId!]!, visible: visible) }) {
            return direct
        }
        return allowSwitch ? ready.first(where: { !held.contains($0.displayUUID) }) : nil
    }

    /// Accessibility only reaches windows on visible Spaces, and changing Space on one display needs a switch,
    /// so a placement is switch-free only if the window is visible and its target Space is showing.
    private func placementNeedsSwitch(_ slot: BootSlot, _ win: LiveWindowInfo, visible: [String: Int]) -> Bool {
        guard slot.verified, visible[slot.displayUUID] == slot.targetSpaceId else { return true }
        let visibleIds = Set(visible.values)
        return !win.spaceIds.contains(where: visibleIds.contains)
    }

    private func nextWindowRequest(visible: [String: Int], allowSwitch: Bool, held: Set<String>, now: Date) -> BootSlot? {
        let candidates = slots.filter { canRequestWindow($0, now: now) }.sorted(by: scheduledBefore)
        if let onVisible = candidates.first(where: { visible[$0.displayUUID] == $0.targetSpaceId }) {
            return onVisible
        }
        return allowSwitch ? candidates.first(where: { !held.contains($0.displayUUID) }) : nil
    }

    /// Without a helper display or single-display relocation, a window can only reach its Space by opening there:
    /// while a launch on a display's visible Space is still opening its window, that display must not be switched away.
    private func heldDisplays(displays: [LiveDisplayInfo], now: Date) -> Set<String> {
        var held: Set<String> = []
        let singleDisplayCapable = controller.supportsSingleDisplayRelocation
        for display in displays where !hasHelper(for: display.uuid, displays: displays) && !singleDisplayCapable {
            if slots.contains(where: { slot in
                slot.isOpen && slot.displayUUID == display.uuid && slot.targetSpaceId == display.currentSpaceId &&
                    (slot.requestInFlightUntil.map { now < $0 } ?? false)
            }) {
                held.insert(display.uuid)
            }
        }
        return held
    }

    /// A helper display (any other display showing a Desktop Space) is what lets a window change Space later.
    private func hasHelper(for displayUUID: String, displays: [LiveDisplayInfo]) -> Bool {
        inspector.helperDisplay(for: displayUUID, in: displays) != nil
    }

    /// Whether `win` can be brought onto `slot`'s Space: it is already there, it sits on another display
    /// (a straight cross-display move), its display has a helper display to bounce through, or
    /// `SingleDisplayRelocator` can relocate it across Spaces on the same display.
    private func canReach(_ slot: BootSlot, from win: LiveWindowInfo, displays: [LiveDisplayInfo]) -> Bool {
        if win.spaceIds.contains(slot.targetSpaceId) { return true }
        if let source = displays.first(where: { d in win.spaceIds.contains(where: d.desktopSpaceIds.contains) }) {
            return source.uuid != slot.displayUUID
                || hasHelper(for: source.uuid, displays: displays)
                || controller.canRelocateOnSingleDisplay
        }
        if slot.isFullScreenMember, inspector.fullScreenSpace(hostingWindow: win.windowId, in: displays) != nil {
            return true
        }
        return false
    }

    private func canRequestWindow(_ slot: BootSlot, now: Date) -> Bool {
        guard launchMissing, slot.isOpen, slot.allowWindowRequests, slot.waitDeadline == nil,
              let spec = slot.record.launch else {
            return false
        }
        if let until = slot.requestInFlightUntil, now < until { return false }
        // One request in flight per app, so every new window maps unambiguously onto its slot.
        let appHasRequestInFlight = slots.contains { other in
            other !== slot && other.appId == slot.appId && other.isOpen && (other.requestInFlightUntil.map { now < $0 } ?? false)
        }
        guard !appHasRequestInFlight else { return false }

        // A shell command runs once; its window is then awaited like a cold launch.
        guard AppLauncher.isAppBundleLaunch(spec) else { return slot.windowRequests == 0 }

        guard !NSRunningApplication.runningApplications(withBundleIdentifier: slot.appId).isEmpty else {
            // Not launched up front: launch it right on its own Space (busy phase only, since the Space is then
            // held until the window opens).
            return deferredApps.contains(slot.appId) && !isBackground && slot.windowRequests == 0
        }
        guard slot.windowRequests < SpaceBootConfig.maxWindowRequestsPerSlot else { return false }
        // App already had a main window when boot began: ready for New Window requests immediately.
        if readyAtStart.contains(slot.appId) { return true }
        // Once an app's first main window has arrived during boot, wait briefly for self-restored windows,
        // then ask for any remaining slots.
        if let arrived = lastArrivalAt[slot.appId] {
            return now.timeIntervalSince(arrived) >= SpaceBootConfig.postReadyGraceSeconds
        }
        // Running at start with no main window yet (closed with Cmd+W, or showing a login/startup prompt):
        // wake it once on its first open slot, then wait for its main window like a cold launch.
        stateLock.lock()
        let alreadyWoken = launchStartedAt[slot.appId] != nil
        stateLock.unlock()
        return runningAtStart.contains(slot.appId) && !alreadyWoken
    }

    /// The busy phase lasts while SpaceBoot has work it can finish soon. Apps slower than
    /// `foregroundWaitPerAppSeconds` are handed to the background phase so the user gets control back.
    private func hasForegroundWork() -> Bool {
        let now = Date()
        stateLock.lock()
        let launchesQueued = !queuedColdLaunches.isEmpty
        let launched = launchStartedAt
        stateLock.unlock()
        if launchesQueued { return true }

        for slot in slots {
            if slot.awaitsPlacement { return true }
            guard slot.isOpen, launchMissing, slot.waitDeadline == nil, slot.record.launch != nil else { continue }
            if let until = slot.requestInFlightUntil, now < until { return true }
            if canRequestWindow(slot, now: now) { return true }
            if let at = launched[slot.appId], now.timeIntervalSince(at) < SpaceBootConfig.foregroundWaitPerAppSeconds { return true }
            if let arrived = lastArrivalAt[slot.appId], now.timeIntervalSince(arrived) < SpaceBootConfig.postReadyGraceSeconds + 1 { return true }
        }
        if fullScreenGroups.contains(where: { !$0.completed && $0.attempts < 2 && $0.memberSlots.allSatisfy { $0.windowId != nil } }) {
            return true
        }
        return false
    }

    private func hasBackgroundWork() -> Bool {
        let now = Date()
        return slots.contains { $0.isOpen || $0.awaitsPlacement || watchesHandover($0, now: now) } ||
            fullScreenGroups.contains { !$0.completed && $0.attempts < 2 && $0.memberSlots.allSatisfy { $0.windowId != nil } }
    }

    /// A launched app may swap its first window for the real one (loader → main, login → main) well after it was
    /// placed — e.g. a long SSO login — so its windows are watched for a handover for a while after launch.
    private func watchesHandover(_ slot: BootSlot, now: Date) -> Bool {
        if slot.fullScreenGroup?.completed == true { return false }
        guard let wid = slot.windowId, slot.placedAt != nil, !preexistingIds.contains(wid) else { return false }
        if isGuarded(slot, now: now) { return true }
        stateLock.lock()
        let launchedAt = launchStartedAt[slot.appId]
        stateLock.unlock()
        guard let launchedAt else { return false }
        return now < launchedAt.addingTimeInterval(SpaceBootConfig.handoverWatchSeconds)
    }

    /// Windows SpaceBoot launched are guarded for a while after placement (and after the busy phase ends), to
    /// catch apps that move themselves or swap their startup window for the real one. Windows that were already
    /// open before the boot are left to the user once placed.
    private func isGuarded(_ slot: BootSlot, now: Date) -> Bool {
        guard !slot.isFullScreenMember else { return false }
        guard let wid = slot.windowId, let placedAt = slot.placedAt, !preexistingIds.contains(wid) else { return false }
        guard let ended = foregroundEndedAt else { return true }
        let until = max(
            placedAt.addingTimeInterval(SpaceBootConfig.postBootSettleGuardSeconds),
            ended.addingTimeInterval(SpaceBootConfig.settleAfterForegroundSeconds)
        )
        return now < until
    }

    /// Runs one placement or window request atomically with respect to other Space switches (⌥ hotkeys wait).
    /// In the background phase it also puts every display, the cursor and the frontmost app back afterwards.
    private func runSequence(_ body: () -> Void) {
        controller.withSpaceLock {
            guard isBackground else {
                body()
                return
            }
            let spacesBefore = inspector.listDisplays().map { (uuid: $0.uuid, spaceId: $0.currentSpaceId) }
            let cursor = CGEvent(source: nil)?.location
            let frontmost = NSWorkspace.shared.frontmostApplication

            body()

            let spacesAfter = Dictionary(uniqueKeysWithValues: inspector.listDisplays().map { ($0.uuid, $0.currentSpaceId) })
            for before in spacesBefore where spacesAfter[before.uuid] != before.spaceId {
                controller.switchDisplay(before.uuid, toSpaceId: before.spaceId)
            }
            if let cursor, let now = CGEvent(source: nil)?.location, hypot(now.x - cursor.x, now.y - cursor.y) > 2 {
                CGWarpMouseCursorPosition(cursor)
            }
            if let frontmost, NSWorkspace.shared.frontmostApplication?.processIdentifier != frontmost.processIdentifier {
                frontmost.activate()
            }
        }
    }

    private func userIsIdle() -> Bool {
        if CGEventSource.buttonState(.hidSystemState, button: .left) {
            return false
        }
        guard let anyInput = CGEventType(rawValue: UInt32.max) else { return true }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        return idle >= SpaceBootConfig.userIdleBeforeSwitchSeconds
    }

    // MARK: - Launching & Window Requests

    private func startColdLaunches() {
        let displays = inspector.listDisplays()
        var seen: Set<String> = []
        let coldApps = slots.filter { slot in
            guard slot.isOpen, let spec = slot.record.launch, AppLauncher.isAppBundleLaunch(spec),
                  !runningAtStart.contains(slot.appId) else { return false }
            return seen.insert(slot.appId).inserted
        }
        // Launch up front any app whose target Spaces stay reachable wherever its window opens: single Desktop,
        // a helper display to bounce through, or an active single-display relocation tier.
        let singleDisplayCapable = controller.supportsSingleDisplayRelocation
        let plan = coldApps.filter { app in
            let reachable = slots.filter { $0.isOpen && $0.appId == app.appId }.allSatisfy { slot in
                guard let display = displays.first(where: { $0.uuid == slot.displayUUID }) else { return false }
                return display.desktopSpaceIds.count == 1
                    || hasHelper(for: slot.displayUUID, displays: displays)
                    || singleDisplayCapable
            }
            if !reachable { deferredApps.insert(app.appId) }
            return reachable
        }
        if !deferredApps.isEmpty {
            SpaceBootLogger.log("No helper display to move windows between Spaces; launching on their own Space instead: \(coldApps.filter { deferredApps.contains($0.appId) }.map(\.record.appName).joined(separator: ", "))")
        }
        guard !plan.isEmpty else { return }

        stateLock.lock()
        queuedColdLaunches = Set(plan.map(\.appId))
        stateLock.unlock()
        SpaceBootLogger.log("Cold-launching \(plan.count) app(s) \(SpaceBootConfig.coldLaunchStaggerSeconds)s apart: \(plan.map(\.record.appName).joined(separator: ", "))")

        DispatchQueue.global(qos: .userInitiated).async { [self] in
            for (i, slot) in plan.enumerated() {
                if isCancelled { break }
                if i > 0 { Thread.sleep(forTimeInterval: SpaceBootConfig.coldLaunchStaggerSeconds) }
                if isCancelled { break }
                let outcome = launcher.coldLaunchIfNeeded(appId: slot.appId, spec: slot.record.launch!)

                stateLock.lock()
                launchStartedAt[slot.appId] = Date()
                queuedColdLaunches.remove(slot.appId)
                if case .failed? = outcome {
                    failedLaunches.insert(slot.appId)
                }
                stateLock.unlock()

                switch outcome {
                case .failed(let reason)?:
                    SpaceBootLogger.log("Cold launch [\(i + 1)/\(plan.count)] \(slot.record.appName) failed: \(reason)")
                case nil:
                    SpaceBootLogger.log("Cold launch [\(i + 1)/\(plan.count)] \(slot.record.appName): already running")
                default:
                    SpaceBootLogger.log("Cold launch [\(i + 1)/\(plan.count)] \(slot.record.appName)")
                }
            }
            stateLock.lock()
            queuedColdLaunches.removeAll()
            stateLock.unlock()
        }
    }

    private func requestWindow(_ slot: BootSlot) {
        guard let spec = slot.record.launch else {
            slot.gaveUp = true
            return
        }
        let wasRunning = AppLauncher.isAppBundleLaunch(spec)
            && !NSRunningApplication.runningApplications(withBundleIdentifier: slot.appId).isEmpty
        let isWakeUp = wasRunning && !readyAtStart.contains(slot.appId) && lastArrivalAt[slot.appId] == nil

        // Show the target Space and focus its display, so the new window opens right there.
        guard controller.switchDisplay(slot.displayUUID, toSpaceId: slot.targetSpaceId) else {
            // Not a real attempt yet (launches and shell commands only get one): retry shortly, a few times.
            slot.requestSwitchFailures += 1
            slot.requestInFlightUntil = Date().addingTimeInterval(2.0)
            if slot.requestSwitchFailures >= SpaceBootConfig.maxRequestSwitchFailures {
                slot.windowRequests += 1
                slot.requestSwitchFailures = 0
            }
            SpaceBootLogger.log("Window request for \(slot.label) postponed: could not switch to its Space")
            return
        }
        if !isWakeUp {
            slot.windowRequests += 1
        }
        // A New Window answers within seconds; a launch or shell command may take much longer to open its window.
        slot.requestInFlightUntil = Date().addingTimeInterval(
            wasRunning ? SpaceBootConfig.windowRequestRetrySeconds : SpaceBootConfig.foregroundWaitPerAppSeconds
        )
        let appWindows = inspector.listAllUserWindows().filter { $0.appId == slot.appId }
        let before = Set(appWindows.map(\.windowId))
        let appHasMain = hasMainWindow(for: slot.appId, expectedFrame: slot.record.frame, in: appWindows)
        if !wasRunning || isWakeUp {
            stateLock.lock()
            launchStartedAt[slot.appId] = Date()
            stateLock.unlock()
        }

        let slotKey = ObjectIdentifier(slot)
        let onCommandFailure: ((Int32, String) -> Void)? = AppLauncher.isAppBundleLaunch(spec) ? nil : { [weak self] status, detail in
            guard let self else { return }
            self.stateLock.lock()
            self.failedCommandSlots[slotKey] = (status, detail)
            self.stateLock.unlock()
        }

        switch launcher.launchWindow(
            appId: slot.appId,
            spec: spec,
            appAlreadyHasMainWindow: appHasMain,
            onCommandFailure: onCommandFailure
        ) {
        case .triggered:
            let tag = !wasRunning ? " (launch)" : (isWakeUp ? " (wake)" : "")
            SpaceBootLogger.log("Requested window #\(max(slot.windowRequests, 1)) for \(slot.label)\(tag)")
            // A running app answers quickly: wait while the Space is still showing so its window lands in place directly.
            guard wasRunning, let win = waitForNewWindow(of: slot, excluding: before) else { return }
            bind(slot, to: win, verified: true)
            if lastArrivalAt[win.appId] == nil {
                lastArrivalAt[win.appId] = Date()
            }
            SpaceBootLogger.log("Ready: wid=\(win.windowId) (\(win.appName)) answered the request on sp=\(win.spaceIds) -> \(slot.label)")
            place(slot, allowSwitch: false)
        case .reopened:
            readyAtStart.remove(slot.appId)
            lastArrivalAt[slot.appId] = nil
            stateLock.lock()
            if launchStartedAt[slot.appId] == nil {
                launchStartedAt[slot.appId] = Date()
            }
            stateLock.unlock()
            SpaceBootLogger.log("Reopened \(slot.record.appName) via LaunchServices for \(slot.label); waiting for its main window")
            // On multi-display, release immediately so other apps aren't stalled behind a login/splash prompt;
            // on single-display (no helper), keep requestInFlightUntil so heldDisplays holds this Space briefly.
            if hasHelper(for: slot.displayUUID, displays: inspector.listDisplays()) || controller.supportsSingleDisplayRelocation {
                slot.requestInFlightUntil = nil
            }
        case .singleWindowAlreadyOpen:
            adoptOnlyWindow(for: slot)
        case .failed(let reason):
            SpaceBootLogger.log("Window request for \(slot.label) failed: \(reason)")
            slot.gaveUp = true
        }
    }

    private func waitForNewWindow(of slot: BootSlot, excluding before: Set<Int>) -> LiveWindowInfo? {
        let deadline = Date().addingTimeInterval(SpaceBootConfig.windowRequestResponseSeconds)
        while Date() < deadline && !isCancelled {
            usleep(150_000)
            if let win = inspector.listAllUserWindows().first(where: { win in
                win.appId == slot.appId && !before.contains(win.windowId) &&
                    !claimedIds.contains(win.windowId) && !rejectedIds.contains(win.windowId) &&
                    controller.isLikelyMainWindow(win, expectedFrame: slot.record.frame, requireAXMetadata: true)
            }) {
                return win
            }
        }
        return nil
    }

    /// Single-window apps (no "New Window" item) cannot open a second window: reuse their one window wherever it is.
    private func adoptOnlyWindow(for slot: BootSlot) {
        let displays = inspector.listDisplays()
        let visibleIds = Set(displays.map(\.currentSpaceId))
        let appWindows = inspector.listAllUserWindows().filter { $0.appId == slot.appId }
        if let win = appWindows.first(where: { win in
            !claimedIds.contains(win.windowId) && !rejectedIds.contains(win.windowId) &&
                canReach(slot, from: win, displays: displays) &&
                controller.isLikelyMainWindow(win, expectedFrame: slot.record.frame)
        }) {
            SpaceBootLogger.log("\(slot.record.appName) is a single-window app; moving its open window wid=\(win.windowId) to \(slot.label)")
            let isVisible = win.spaceIds.contains(where: visibleIds.contains)
            bind(slot, to: win, verified: isVisible)
            if isVisible && !readyAtStart.contains(slot.appId) && lastArrivalAt[slot.appId] == nil {
                lastArrivalAt[slot.appId] = Date()
            }
            return
        }
        if !hasMainWindow(for: slot.appId, expectedFrame: slot.record.frame, in: appWindows) {
            SpaceBootLogger.log("\(slot.record.appName) has no main window yet; waiting for it to open for \(slot.label)")
            readyAtStart.remove(slot.appId)
            stateLock.lock()
            if launchStartedAt[slot.appId] == nil {
                launchStartedAt[slot.appId] = Date()
            }
            stateLock.unlock()
            slot.requestInFlightUntil = nil
            return
        }
        if let unreachable = appWindows.first(where: { win in
            !claimedIds.contains(win.windowId) && !rejectedIds.contains(win.windowId) &&
                controller.isLikelyMainWindow(win, expectedFrame: slot.record.frame)
        }) {
            SpaceBootLogger.log("\(slot.record.appName) is a single-window app whose open window wid=\(unreachable.windowId) on sp=\(unreachable.spaceIds) cannot be moved to \(slot.label); skipping")
        } else {
            SpaceBootLogger.log("\(slot.record.appName) is a single-window app whose window is already used by another slot; skipping \(slot.label)")
        }
        slot.gaveUp = true
    }

    /// True when `appId` already has a claimed slot window or an unrejected live main window in `windows`.
    /// Splash, login, and loading windows do not count, so an app still starting up or waiting for login is
    /// never mistaken for a single-window app whose main window is already open.
    private func hasMainWindow(for appId: String, expectedFrame: WindowRect, in windows: [LiveWindowInfo]) -> Bool {
        if slots.contains(where: { $0.appId == appId && $0.windowId != nil }) {
            return true
        }
        return windows.contains { win in
            win.appId == appId && !rejectedIds.contains(win.windowId) &&
                controller.isLikelyMainWindow(win, expectedFrame: expectedFrame)
        }
    }

    // MARK: - Binding Windows to Slots

    /// Claims windows that are already open:
    /// 1. Live Fullscreen/Split Spaces that already match recorded FullscreenGroups;
    /// 2. Desktop windows already on their target Space;
    /// 3. Surplus open windows sitting on other reachable Spaces.
    private func bindExistingWindows() {
        let displays = inspector.listDisplays()
        let windows = inspector.listAllUserWindows()
        let windowsById = Dictionary(windows.map { ($0.windowId, $0) }, uniquingKeysWith: { first, _ in first })
        let visibleIds = Set(displays.map(\.currentSpaceId))
        preexistingIds = Set(windows.map(\.windowId))
        baselineIds = preexistingIds
        runningAtStart = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))

        var fullScreenWindowIds: Set<Int> = []
        for display in displays {
            for space in display.spaces where space.kind != .desktop {
                for tile in space.tiles {
                    fullScreenWindowIds.insert(tile.windowId)
                }
            }
        }

        // Pass 0: Match already-live Fullscreen / Split View Spaces to FullScreenGroups.
        var matchedLiveFsSpaceIds: Set<Int> = []
        for requireTitleHint in [true, false] {
            for group in fullScreenGroups where group.liveFullScreenSpaceId == nil {
                guard let liveDisplay = displays.first(where: { $0.uuid == group.displayUUID }) else { continue }
                for space in liveDisplay.spaces where !matchedLiveFsSpaceIds.contains(space.id) && space.kind == group.kind {
                    guard let pairedWins = matchFullScreenSpace(space, to: group, windowsById: windowsById, requireTitleHint: requireTitleHint) else {
                        continue
                    }
                    matchedLiveFsSpaceIds.insert(space.id)
                    for (slot, win) in zip(group.memberSlots, pairedWins) {
                        bind(slot, to: win, verified: true)
                        slot.placedAt = Date()
                    }
                    group.liveFullScreenSpaceId = space.id
                    if group.kind == .fullscreen {
                        group.completed = true
                    } else if let targetRatio = group.splitRatio, let liveRatio = space.splitRatio {
                        group.completed = abs(liveRatio - targetRatio) <= SpaceBootConfig.splitRatioTolerance
                    } else {
                        group.completed = true
                    }
                    SpaceBootLogger.log("Matched live \(group.kind.rawValue) sp=\(space.id) for \(group.label) (completed=\(group.completed))")
                    break
                }
            }
        }

        // Pass 1: Desktop slots on their target Desktop Space (do not steal windows already in Fullscreen/Split).
        let desktopSlots = slots.filter { !$0.isFullScreenMember && $0.isOpen }
        for (spaceId, group) in Dictionary(grouping: desktopSlots, by: \.targetSpaceId) {
            let onSpace = windows.filter {
                $0.spaceIds.contains(spaceId) && !claimedIds.contains($0.windowId) && !fullScreenWindowIds.contains($0.windowId)
            }
            for (slot, win) in matchSlots(group.sorted { $0.order < $1.order }, to: onSpace) {
                bind(slot, to: win, verified: win.spaceIds.contains(where: visibleIds.contains))
            }
        }

        // Pass 2: Reuse unclaimed open windows across managed Spaces (or from unmanaged Spaces when we won't
        // launch a replacement or when a single-slot app has exactly one unclaimed window), each for the
        // recorded window it resembles most.
        let openSlots = slots.filter(\.isOpen)
        let openCountByApp = Dictionary(grouping: openSlots, by: \.appId).mapValues(\.count)
        let strays = windows.filter { !claimedIds.contains($0.windowId) }
        let strayCountByApp = Dictionary(grouping: strays, by: \.appId).mapValues(\.count)

        let reuse = assignByResemblance(openSlots, to: strays) { slot, win in
            let allowedOnManagedDesktop = win.spaceIds.contains(where: managedSpaceIds.contains)
            let allowedInFs = slot.isFullScreenMember && fullScreenWindowIds.contains(win.windowId)
            let allowedUnmanagedReuse = (!launchMissing || slot.record.launch == nil)
                || (openCountByApp[slot.appId] == 1 && strayCountByApp[slot.appId] == 1 && !fullScreenWindowIds.contains(win.windowId))
            guard allowedOnManagedDesktop || allowedInFs || allowedUnmanagedReuse else { return false }
            return canReach(slot, from: win, displays: displays) &&
                controller.isLikelyMainWindow(win, expectedFrame: slot.record.frame)
        }
        for (slot, stray) in reuse {
            SpaceBootLogger.log("Reusing open wid=\(stray.windowId) (\(stray.appName)) from sp=\(stray.spaceIds) for \(slot.label)")
            bind(slot, to: stray, verified: stray.spaceIds.contains(where: visibleIds.contains))
        }

        readyAtStart = Set(slots.map(\.appId)).filter { appId in
            guard runningAtStart.contains(appId) else { return false }
            let appSlots = slots.filter { $0.appId == appId }
            if appSlots.contains(where: { $0.windowId != nil }) { return true }
            return appSlots.contains { hasMainWindow(for: appId, expectedFrame: $0.record.frame, in: windows) }
        }

        SpaceBootLogger.log("Matched \(slots.filter { $0.windowId != nil }.count)/\(slots.count) already-open window(s)")
    }

    private func matchFullScreenSpace(
        _ space: LiveSpaceInfo,
        to group: FullScreenGroup,
        windowsById: [Int: LiveWindowInfo],
        requireTitleHint: Bool
    ) -> [LiveWindowInfo]? {
        guard space.tiles.count >= group.memberSlots.count else { return nil }
        let tileWins = space.tiles.prefix(group.memberSlots.count).compactMap { windowsById[$0.windowId] }
        guard tileWins.count == group.memberSlots.count else { return nil }

        let hasAnyHint = group.memberSlots.contains { !($0.record.titleHint ?? "").isEmpty }
        if requireTitleHint && !hasAnyHint { return nil }

        for (slot, win) in zip(group.memberSlots, tileWins) {
            guard win.appId == slot.appId else { return nil }
            if requireTitleHint, let hint = slot.record.titleHint, !hint.isEmpty {
                let title = controller.inspectAXWindow(windowId: win.windowId, pid: win.pid)?.title ?? win.title
                if !title.localizedCaseInsensitiveContains(hint) {
                    return nil
                }
            }
        }
        return tileWins
    }

    private func matchSlots(_ group: [BootSlot], to live: [LiveWindowInfo]) -> [(BootSlot, LiveWindowInfo)] {
        assignByResemblance(group, to: live) { slot, win in
            controller.isLikelyMainWindow(win, expectedFrame: slot.record.frame)
        }
    }

    /// Pairs open slots with live windows of the same app, most alike first (see `mismatchScore`), so an app with
    /// several recorded windows gets each live window put in the place it resembles — not simply the first one.
    private func assignByResemblance(
        _ candidates: [BootSlot],
        to windows: [LiveWindowInfo],
        isEligible: (BootSlot, LiveWindowInfo) -> Bool
    ) -> [(BootSlot, LiveWindowInfo)] {
        var titles: [Int: String] = [:]
        var pairs: [(slot: BootSlot, win: LiveWindowInfo, score: Int)] = []
        for slot in candidates {
            for win in windows where win.appId == slot.appId && isEligible(slot, win) {
                let title = titles[win.windowId] ?? windowTitle(win)
                titles[win.windowId] = title
                pairs.append((slot, win, mismatchScore(slot, win, title: title)))
            }
        }
        pairs.sort { $0.score != $1.score ? $0.score < $1.score : $0.slot.order < $1.slot.order }

        var usedSlots: Set<ObjectIdentifier> = []
        var usedWindows: Set<Int> = []
        var assigned: [(BootSlot, LiveWindowInfo)] = []
        for pair in pairs where !usedSlots.contains(ObjectIdentifier(pair.slot)) && !usedWindows.contains(pair.win.windowId) {
            usedSlots.insert(ObjectIdentifier(pair.slot))
            usedWindows.insert(pair.win.windowId)
            assigned.append((pair.slot, pair.win))
        }
        return assigned
    }

    /// How unlike a slot's recorded window a live window looks (lower = more alike). Size weighs most: people
    /// rarely resize a window, while windows do wander between displays and Spaces. A matching title hint
    /// outweighs a different position but not a clearly different size, because mail clients, browsers and
    /// editors retitle their windows with whatever they currently show.
    private func mismatchScore(_ slot: BootSlot, _ win: LiveWindowInfo, title: String) -> Int {
        let recorded = slot.record.frame
        let sizeDelta = abs(recorded.width - win.frame.width) + abs(recorded.height - win.frame.height)
        let positionDelta = abs(recorded.x - win.frame.x) + abs(recorded.y - win.frame.y)
        var score = sizeDelta * 2 + positionDelta / 2
        if let hint = slot.record.titleHint, !hint.isEmpty, title.localizedCaseInsensitiveContains(hint) {
            score -= SpaceBootConfig.titleHintMatchBonus
        }
        return score
    }

    private func windowTitle(_ win: LiveWindowInfo) -> String {
        controller.inspectAXWindow(windowId: win.windowId, pid: win.pid)?.title ?? win.title
    }

    /// Binds main windows that appeared since the boot started — no matter how late, or on which Space — to open
    /// slots they can actually be moved to.
    private func bindNewWindows(_ windows: [LiveWindowInfo], displays: [LiveDisplayInfo], visibleIds: Set<Int>) {
        for win in windows where !baselineIds.contains(win.windowId) && !claimedIds.contains(win.windowId) && !rejectedIds.contains(win.windowId) {
            // A slot waiting for a replacement or late-starting main window only takes a window that shows up while
            // the app has no other main window — a handover — never a window the user opened next to existing ones.
            let open = slots.filter { slot in
                slot.isOpen && slot.appId == win.appId &&
                    (slot.allowWindowRequests || !appHasOtherMainWindow(win.appId, excluding: win.windowId, expectedFrame: slot.record.frame, in: windows)) &&
                    canReach(slot, from: win, displays: displays)
            }.sorted(by: scheduledBefore)
            guard let probe = open.first else { continue }
            let isVisible = win.spaceIds.contains(where: visibleIds.contains)
            // Splash, login and loading windows are skipped; the app keeps being watched until its main window shows.
            guard controller.isLikelyMainWindow(win, expectedFrame: probe.record.frame, requireAXMetadata: isVisible) else { continue }

            let slot = bestSlot(for: win, among: open)
            bind(slot, to: win, verified: isVisible)
            if isVisible {
                lastArrivalAt[win.appId] = Date()
            }
            promptSince[win.appId] = nil
            SpaceBootLogger.log("Ready: wid=\(win.windowId) (\(win.appName)) appeared on sp=\(win.spaceIds) -> \(slot.label)")
        }
    }

    /// True when `appId` already has another main window open besides `windowId` (already claimed by a slot, or a
    /// preexisting main window — never a preexisting splash/login/rejected window).
    private func appHasOtherMainWindow(
        _ appId: String,
        excluding windowId: Int,
        expectedFrame: WindowRect,
        in windows: [LiveWindowInfo]
    ) -> Bool {
        windows.contains { other in
            guard other.appId == appId, other.windowId != windowId else { return false }
            if claimedIds.contains(other.windowId) { return true }
            guard preexistingIds.contains(other.windowId), !rejectedIds.contains(other.windowId) else {
                return false
            }
            return controller.isLikelyMainWindow(other, expectedFrame: expectedFrame)
        }
    }

    private func bestSlot(for win: LiveWindowInfo, among open: [BootSlot]) -> BootSlot {
        let now = Date()
        // A window that shows up while a request is in flight answers that request.
        if let requested = open.first(where: { $0.requestInFlightUntil.map { now < $0 } ?? false }) {
            return requested
        }
        // Otherwise prefer slots whose Space already hosts the window (no relocation), and among those the one
        // the window resembles most (apps usually reopen windows at their last frame).
        let sameSpace = open.filter { win.spaceIds.contains($0.targetSpaceId) }
        let pool = sameSpace.isEmpty ? open : sameSpace
        let title = windowTitle(win)
        return pool.min { lhs, rhs in
            let l = mismatchScore(lhs, win, title: title)
            let r = mismatchScore(rhs, win, title: title)
            return l != r ? l < r : lhs.order < rhs.order
        } ?? open[0]
    }

    private func bind(_ slot: BootSlot, to win: LiveWindowInfo, verified: Bool) {
        slot.windowId = win.windowId
        slot.pid = win.pid
        slot.boundAt = Date()
        slot.verified = verified
        slot.verifyAttempts = 0
        slot.placedAt = nil
        slot.notBefore = nil
        slot.placementFailures = 0
        slot.missingSince = nil
        slot.driftStreak = 0
        slot.waitDeadline = nil
        slot.requestInFlightUntil = nil
        claimedIds.insert(win.windowId)
    }

    private func unbind(_ slot: BootSlot) {
        slot.windowId = nil
        slot.placedAt = nil
        slot.notBefore = nil
        slot.missingSince = nil
    }

    // MARK: - Placement

    private func place(_ slot: BootSlot, allowSwitch: Bool) {
        guard let wid = slot.windowId,
              let win = inspector.listAllUserWindows().first(where: { $0.windowId == wid }) else {
            return
        }
        // Re-check under the Space lock: a ⌥-hotkey switch may have changed what is visible since scheduling.
        var visible: [String: Int] = [:]
        for display in inspector.listDisplays() {
            visible[display.uuid] = display.currentSpaceId
        }
        if !allowSwitch && placementNeedsSwitch(slot, win, visible: visible) { return }

        if !preexistingIds.contains(wid), let boundAt = slot.boundAt {
            // Let a just-opened window finish its own open animation / initial positioning first.
            let remaining = SpaceBootConfig.freshWindowSettleSeconds - Date().timeIntervalSince(boundAt)
            if remaining > 0 { usleep(useconds_t(remaining * 1_000_000)) }
        }
        if !slot.verified && !verifyMainWindow(slot, win) { return }

        let targetWasVisible = visible[slot.displayUUID] == slot.targetSpaceId
        let moved = !win.spaceIds.contains(slot.targetSpaceId)

        if slot.isFullScreenMember {
            if let group = slot.fullScreenGroup {
                if group.liveFullScreenSpaceId != nil {
                    slot.placedAt = Date()
                    return
                }
                if group.kind == .fullscreen,
                   let existingFs = inspector.fullScreenSpace(hostingWindow: wid),
                   existingFs.display.uuid == slot.displayUUID,
                   existingFs.space.kind == .fullscreen,
                   !fullScreenGroups.contains(where: { $0 !== group && $0.liveFullScreenSpaceId == existingFs.space.id }) {
                    group.liveFullScreenSpaceId = existingFs.space.id
                    group.completed = true
                    slot.placedAt = Date()
                    SpaceBootLogger.log("Adopted self-restored fullscreen wid=\(wid) on sp=\(existingFs.space.id) for \(slot.label)")
                    return
                }
            }
            if inspector.fullScreenSpace(hostingWindow: wid) != nil {
                _ = controller.exitFullScreen(windowId: wid, pid: win.pid)
            }
            let stagingFrame = stagingDesktopFrame(for: slot)
            let onTarget = inspector.spaceIds(forWindow: wid).contains(slot.targetSpaceId) || controller.relocateWindow(
                windowId: wid,
                pid: win.pid,
                frame: stagingFrame,
                targetDisplayUUID: slot.displayUUID,
                targetSpaceId: slot.targetSpaceId
            )
            if !onTarget {
                slot.placementFailures += 1
                if slot.placementFailures < SpaceBootConfig.maxPlacementAttempts {
                    slot.notBefore = Date().addingTimeInterval(2.0 * Double(slot.placementFailures))
                    return
                }
            }
            slot.placedAt = Date()
            SpaceBootLogger.log("Staged fullscreen member wid=\(wid) \(slot.label) on sp=\(slot.targetSpaceId) onTarget=\(onTarget)")
            return
        }

        if inspector.fullScreenSpace(hostingWindow: wid) != nil {
            if !controller.exitFullScreen(windowId: wid, pid: win.pid) {
                slot.placementFailures += 1
                if slot.placementFailures < SpaceBootConfig.maxPlacementAttempts {
                    slot.notBefore = Date().addingTimeInterval(2.0 * Double(slot.placementFailures))
                    SpaceBootLogger.log("Could not exit fullscreen for wid=\(wid) (\(slot.label)); retrying shortly")
                    return
                }
                slot.relocationExhausted = true
            }
        }

        let onTarget = controller.relocateWindow(
            windowId: wid,
            pid: win.pid,
            frame: slot.record.frame,
            targetDisplayUUID: slot.displayUUID,
            targetSpaceId: slot.targetSpaceId
        )
        if !onTarget {
            slot.placementFailures += 1
            if slot.placementFailures < SpaceBootConfig.maxPlacementAttempts {
                slot.notBefore = Date().addingTimeInterval(2.0 * Double(slot.placementFailures))
                SpaceBootLogger.log("Could not move wid=\(wid) to \(slot.label) (attempt \(slot.placementFailures)); retrying shortly")
                return
            }
            slot.relocationExhausted = true
            SpaceBootLogger.log("Could not move wid=\(wid) to \(slot.label) after \(slot.placementFailures) attempts; leaving it on sp=\(inspector.spaceIds(forWindow: wid))")
        }

        slot.placedAt = Date()
        slot.expectedFrame = slot.record.frame
        acceptClampedFrame(slot)
        SpaceBootLogger.log("Placed wid=\(wid) \(slot.label)\(moved ? " (moved from sp=\(win.spaceIds))" : "") onTarget=\(onTarget)")

        // Only restack right away if the target Space is actually visible now (silent moves like Tier 2a/2b
        // leave another Space showing, so raising windows immediately would trigger macOS auto-swoosh).
        if onTarget {
            spacesNeedingRestack.insert(slot.targetSpaceId)
            let targetNowVisible = inspector.listDisplays()
                .first(where: { $0.uuid == slot.displayUUID })?.currentSpaceId == slot.targetSpaceId
            if targetNowVisible && (!isBackground || !targetWasVisible) {
                restackSpaceIfReady(slot.targetSpaceId, displayUUID: slot.displayUUID)
            }
        }
    }

    /// Windows bound while on a hidden Space could not be inspected. Surface their Space and check them; a
    /// transient Accessibility failure (app still starting, switch timed out) is retried rather than taken as
    /// "not a main window".
    private func verifyMainWindow(_ slot: BootSlot, _ win: LiveWindowInfo) -> Bool {
        controller.revealSpace(ofWindow: win.windowId)
        if controller.inspectAXWindow(windowId: win.windowId, pid: win.pid) != nil {
            guard controller.isLikelyMainWindow(win, expectedFrame: slot.record.frame, requireAXMetadata: true) else {
                SpaceBootLogger.log("Place: wid=\(win.windowId) (\(win.appName)) is not a main window after inspection; skipping it")
                rejectedIds.insert(win.windowId)
                unbind(slot)
                if readyAtStart.contains(slot.appId) &&
                   !hasMainWindow(for: slot.appId, expectedFrame: slot.record.frame, in: inspector.listAllUserWindows()) {
                    readyAtStart.remove(slot.appId)
                }
                return false
            }
        } else {
            slot.verifyAttempts += 1
            guard slot.verifyAttempts >= SpaceBootConfig.maxPlacementAttempts else {
                slot.notBefore = Date().addingTimeInterval(2.0)
                SpaceBootLogger.log("Place: Accessibility cannot read wid=\(win.windowId) (\(win.appName)) yet; retrying")
                return false
            }
            SpaceBootLogger.log("Place: Accessibility still cannot read wid=\(win.windowId) (\(win.appName)); trusting its size")
        }
        slot.verified = true
        if !readyAtStart.contains(slot.appId), lastArrivalAt[slot.appId] == nil {
            lastArrivalAt[slot.appId] = Date()
        }
        return true
    }

    /// Transitions staged Fullscreen/Split member windows into native macOS Fullscreen / Split View
    /// and adjusts vertical split divider ratios once all Desktop placements on that display have settled.
    private func applyReadyFullScreenGroups(byId: [Int: LiveWindowInfo], now: Date) -> Bool {
        for group in fullScreenGroups where !group.completed && group.attempts < 2 {
            if let notBefore = group.notBefore, now < notBefore { continue }

            // Case 1: Split View already paired on boot; only the vertical divider ratio needs adjustment.
            if let liveFsId = group.liveFullScreenSpaceId, group.kind == .split, let targetRatio = group.splitRatio {
                group.attempts += 1
                runSequence {
                    let ok = controller.adjustSplitDivider(spaceId: liveFsId, onDisplay: group.displayUUID, targetRatio: targetRatio)
                    if ok || group.attempts >= 2 {
                        group.completed = true
                    } else {
                        group.notBefore = Date().addingTimeInterval(2.0)
                    }
                }
                return true
            }

            // Wait for regular Desktop placements on this display before switching into Fullscreen.
            let desktopPlacementsPending = slots.contains {
                !$0.isFullScreenMember && $0.displayUUID == group.displayUUID && $0.awaitsPlacement
            }
            if desktopPlacementsPending { continue }

            // Case 2: All member windows are bound, verified, and staged on `group.stagingSpaceId`.
            let allStaged = !group.memberSlots.isEmpty && group.memberSlots.allSatisfy { slot in
                guard slot.placedAt != nil, let wid = slot.windowId, let win = byId[wid] else { return false }
                return win.spaceIds.contains(group.stagingSpaceId)
            }
            guard allStaged else { continue }

            group.attempts += 1
            if group.kind == .fullscreen, let member = group.memberSlots.first, let wid = member.windowId {
                runSequence {
                    if let newSpaceId = controller.enterFullScreen(windowId: wid, pid: member.pid, onDisplay: group.displayUUID) {
                        group.liveFullScreenSpaceId = newSpaceId
                        group.completed = true
                    } else if group.attempts < 2 {
                        group.notBefore = Date().addingTimeInterval(2.0)
                    } else {
                        group.completed = true
                    }
                }
                return true
            }

            if group.kind == .split, group.memberSlots.count >= 2,
               let leftWid = group.memberSlots[0].windowId,
               let rightWid = group.memberSlots[1].windowId {
                let leftPid = group.memberSlots[0].pid
                let rightPid = group.memberSlots[1].pid
                runSequence {
                    if let newSpaceId = controller.enterSplitView(
                        leftWindowId: leftWid,
                        leftPid: leftPid,
                        rightWindowId: rightWid,
                        rightPid: rightPid,
                        onDisplay: group.displayUUID,
                        splitRatio: group.splitRatio
                    ) {
                        group.liveFullScreenSpaceId = newSpaceId
                        group.completed = true
                    } else if group.attempts < 2 {
                        group.notBefore = Date().addingTimeInterval(2.0)
                    } else {
                        group.completed = true
                    }
                }
                return true
            }
        }
        return false
    }

    private func stagingDesktopFrame(for slot: BootSlot) -> WindowRect {
        guard let display = inspector.listDisplays().first(where: { $0.uuid == slot.displayUUID }) else {
            return slot.record.frame
        }
        return WindowRect(
            x: Int(display.cgFrame.minX + 60),
            y: Int(display.cgFrame.minY + 60),
            width: min(max(600, slot.record.frame.width), Int(max(600, display.cgFrame.width - 120))),
            height: min(max(450, slot.record.frame.height), Int(max(450, display.cgFrame.height - 120)))
        )
    }

    /// A window already on its target Space at the recorded frame needs nothing (common when an app restores
    /// its own saved frame on launch) — and in particular no Space switch.
    private func markAlreadyInPlace(byId: [Int: LiveWindowInfo]) {
        for slot in slots where slot.awaitsPlacement {
            guard let win = byId[slot.windowId!], win.spaceIds.contains(slot.targetSpaceId) else { continue }
            if slot.isFullScreenMember {
                guard slot.verified else { continue }
                slot.placedAt = Date()
                SpaceBootLogger.log("Staged in place: wid=\(win.windowId) \(slot.label)")
                continue
            }
            guard win.frame.isApproximatelyEqual(to: slot.record.frame, tolerance: SpaceBootConfig.frameVerifyTolerancePx) else {
                continue
            }
            slot.placedAt = Date()
            spacesNeedingRestack.insert(slot.targetSpaceId)
            SpaceBootLogger.log("In place: wid=\(win.windowId) \(slot.label)")
        }
    }

    /// Restacks a Space once no other Desktop slot on it is waiting to be placed.
    private func restackSpaceIfReady(_ spaceId: Int, displayUUID: String) {
        let pendingOnSpace = slots.contains {
            !$0.isFullScreenMember && $0.targetSpaceId == spaceId && $0.awaitsPlacement
        }
        guard !pendingOnSpace else { return }
        restackSpace(spaceId, displayUUID: displayUUID)
    }

    /// Strict front-to-back stacking rank (smaller = further in front).
    /// Keeps recorded home-space windows above folded overflow Spaces, preserves Space order across folded
    /// Spaces, and resolves every tie deterministically by `record.zIndex` then profile `order`.
    static func frontToBackRank(for slot: BootSlot) -> (Int, Int, Int, Int) {
        (slot.wasRecordedHomeSpace ? 0 : 1, slot.spaceIndex, slot.record.zIndex, slot.order)
    }

    /// Restores recorded stacking on `spaceId` only when overlapping windows are out of order,
    /// aligning the cursor to the target display first so activation stays on that display.
    private func restackSpace(_ spaceId: Int, displayUUID: String) {
        spacesNeedingRestack.remove(spaceId)
        let liveWindows = inspector.listAllUserWindows()
        let liveById = Dictionary(liveWindows.map { ($0.windowId, $0) }, uniquingKeysWith: { first, _ in first })
        let liveOrder = Dictionary(liveWindows.enumerated().map { ($0.element.windowId, $0.offset) }, uniquingKeysWith: { first, _ in first })

        // Sort back-to-front so raising each peer leaves the smallest frontToBackRank on top.
        let peers = slots.filter { slot in
            guard slot.targetSpaceId == spaceId,
                  !slot.isFullScreenMember,
                  slot.placedAt != nil,
                  let wid = slot.windowId,
                  let live = liveById[wid] else {
                return false
            }
            return live.spaceIds.contains(spaceId)
        }.sorted { Self.frontToBackRank(for: $0) > Self.frontToBackRank(for: $1) }
        guard peers.count >= 2 else { return }

        var overlappingPairs: [(front: BootSlot, back: BootSlot)] = []
        for i in 0..<peers.count {
            for j in (i + 1)..<peers.count {
                let a = peers[i]
                let b = peers[j]
                if a.record.frame.overlaps(b.record.frame) {
                    let aInFront = Self.frontToBackRank(for: a) < Self.frontToBackRank(for: b)
                    overlappingPairs.append((front: aInFront ? a : b, back: aInFront ? b : a))
                }
            }
        }
        guard !overlappingPairs.isEmpty else { return }

        let alreadyOrdered = overlappingPairs.allSatisfy { pair in
            guard let frontIdx = liveOrder[pair.front.windowId!],
                  let backIdx = liveOrder[pair.back.windowId!] else {
                return true
            }
            return frontIdx < backIdx
        }
        guard !alreadyOrdered else { return }

        controller.alignCursor(toDisplay: displayUUID)
        for peer in peers {
            controller.raiseWindow(windowId: peer.windowId!, pid: peer.pid)
            usleep(SpaceBootConfig.raiseWindowDelayMicros)
        }
    }

    private func restackPendingVisibleSpaces() {
        let displays = inspector.listDisplays()
        for display in displays where spacesNeedingRestack.contains(display.currentSpaceId) {
            runSequence {
                restackSpace(display.currentSpaceId, displayUUID: display.uuid)
            }
        }
    }

    /// Accepts a size the OS or app clamped (min/max size, Dock) so the settle guard does not fight it.
    private func acceptClampedFrame(_ slot: BootSlot) {
        guard let wid = slot.windowId,
              let live = inspector.listAllUserWindows().first(where: { $0.windowId == wid }),
              live.spaceIds.contains(slot.targetSpaceId),
              abs(live.frame.x - slot.expectedFrame.x) <= SpaceBootConfig.frameVerifyTolerancePx,
              abs(live.frame.y - slot.expectedFrame.y) <= SpaceBootConfig.frameVerifyTolerancePx else {
            return
        }
        slot.expectedFrame = live.frame
    }

    // MARK: - Settle Guard & Expiry

    /// Bound windows that dropped out of the window list:
    /// - closed: a launched window closing soon after launch is a startup window handing over to the real one
    ///   (preloader or login windows), so its slot waits for the replacement; one that closes before
    ///   placement just frees its slot;
    /// - still existing (minimized or hidden by the user): after a short grace it is left where it is.
    private func reapMissingWindows(byId: [Int: LiveWindowInfo], now: Date) {
        for slot in slots {
            guard let wid = slot.windowId else { continue }
            if byId[wid] != nil {
                slot.missingSince = nil
                continue
            }

            if inspector.spaceIds(forWindow: wid).isEmpty {
                if slot.placedAt != nil {
                    guard watchesHandover(slot, now: now) else { continue }
                    SpaceBootLogger.log("wid=\(wid) of \(slot.label) closed; waiting for its replacement window")
                    slot.allowWindowRequests = false
                    slot.waitDeadline = now.addingTimeInterval(SpaceBootConfig.replacementWaitSeconds)
                } else {
                    SpaceBootLogger.log("wid=\(wid) of \(slot.label) closed before placement; waiting for another window")
                }
                unbind(slot)
                // Some apps briefly order their window out and back in under the same ID (e.g. during a login),
                // so a returning window must be bindable again like a fresh arrival.
                claimedIds.remove(wid)
                baselineIds.remove(wid)
                continue
            }

            let since = slot.missingSince ?? now
            slot.missingSince = since
            if slot.awaitsPlacement, now.timeIntervalSince(since) >= SpaceBootConfig.missingWindowGraceSeconds {
                SpaceBootLogger.log("wid=\(wid) of \(slot.label) is minimized or hidden; leaving it where it is")
                slot.placedAt = now
            }
        }
    }

    /// Re-snaps launched apps that move themselves after startup (e.g. re-centering their window) and re-places
    /// windows that wandered off their Space.
    private func guardPlacedSlots(byId: [Int: LiveWindowInfo], visible: [String: Int], idle: Bool, mayIntrude: Bool, now: Date) -> Bool {
        for slot in slots where isGuarded(slot, now: now) {
            guard let wid = slot.windowId, let win = byId[wid],
                  visible[slot.displayUUID] == slot.targetSpaceId else { continue }

            let onTarget = win.spaceIds.contains(slot.targetSpaceId)
            let frame = controller.readAXWindowFrame(windowId: wid, pid: win.pid) ?? win.frame
            if onTarget && frame.isApproximatelyEqual(to: slot.expectedFrame, tolerance: SpaceBootConfig.frameVerifyTolerancePx) {
                slot.driftStreak = 0
                continue
            }
            // Require the drift on two consecutive polls so we never fight a window mid-animation, and never
            // touch it while the user is active in the background phase (they may be dragging it).
            slot.driftStreak += 1
            guard slot.driftStreak >= 2, idle else { continue }
            slot.driftStreak = 0

            if !onTarget {
                if slot.relocations >= SpaceBootConfig.maxRelocationAttempts {
                    if !slot.relocationExhausted {
                        slot.relocationExhausted = true
                        SpaceBootLogger.log("Settle: wid=\(wid) of \(slot.label) left its Space again (now sp=\(win.spaceIds)); reached max \(SpaceBootConfig.maxRelocationAttempts) relocation attempts, leaving as-is")
                    }
                    continue
                }
                let visibleIds = Set(visible.values)
                let needsSwitch = !win.spaceIds.contains(where: visibleIds.contains)
                if needsSwitch && !mayIntrude { continue }
                slot.relocations += 1
                SpaceBootLogger.log("Settle: wid=\(wid) of \(slot.label) left its Space (now sp=\(win.spaceIds)); relocating directly (attempt \(slot.relocations)/\(SpaceBootConfig.maxRelocationAttempts))")
                runSequence {
                    let ok = controller.relocateWindow(
                        windowId: wid,
                        pid: win.pid,
                        frame: slot.expectedFrame,
                        targetDisplayUUID: slot.displayUUID,
                        targetSpaceId: slot.targetSpaceId
                    )
                    if ok {
                        acceptClampedFrame(slot)
                    }
                    SpaceBootLogger.log("Settle: relocated wid=\(wid) \(slot.label) ok=\(ok)")
                }
                return true
            }
            SpaceBootLogger.log("Settle: drift on wid=\(wid) \(slot.label): got \(frame), restoring \(slot.expectedFrame)")
            runSequence {
                controller.setWindowFrameVerified(windowId: wid, pid: win.pid, frame: slot.expectedFrame, targetSpaceId: slot.targetSpaceId)
            }
            acceptClampedFrame(slot)
            return true
        }
        return false
    }

    private func expireSlots(now: Date, windows: [LiveWindowInfo]) {
        stateLock.lock()
        let failed = failedLaunches
        let failedCommands = failedCommandSlots
        stateLock.unlock()

        for slot in slots where slot.isOpen {
            if let deadline = slot.waitDeadline, now >= deadline {
                SpaceBootLogger.log("No replacement window for \(slot.label); giving up on it")
                slot.gaveUp = true
            } else if failed.contains(slot.appId) {
                slot.gaveUp = true
            } else if let failure = failedCommands[ObjectIdentifier(slot)] {
                let hasUnclaimedArrival = windows.contains { win in
                    win.appId == slot.appId && !baselineIds.contains(win.windowId) &&
                        !claimedIds.contains(win.windowId) && !rejectedIds.contains(win.windowId)
                }
                if !hasUnclaimedArrival {
                    let detail = failure.detail.isEmpty ? "" : " (\(failure.detail))"
                    SpaceBootLogger.log("Command for \(slot.label) exited with status \(failure.status)\(detail); giving up on it")
                    slot.gaveUp = true
                    slot.requestInFlightUntil = nil
                }
            } else if slot.allowWindowRequests,
                      slot.windowRequests >= SpaceBootConfig.maxWindowRequestsPerSlot,
                      let until = slot.requestInFlightUntil, now >= until {
                let appWindows = windows.filter { $0.appId == slot.appId }
                let appShowsMainWindow = hasMainWindow(for: slot.appId, expectedFrame: slot.record.frame, in: appWindows)
                if appShowsMainWindow {
                    // The app opens windows fine but not for us (e.g. it opened a tab instead): give up, so a window
                    // the user opens later is never taken over.
                    SpaceBootLogger.log("No window appeared for \(slot.label) after \(slot.windowRequests) request(s); giving up on it")
                    slot.gaveUp = true
                } else {
                    // No main window at all yet: the app may be behind a prompt (e.g. waiting for a login). Stop
                    // asking, but keep waiting for its window.
                    SpaceBootLogger.log("No window yet for \(slot.label) after \(slot.windowRequests) request(s); waiting for the app to open one")
                    slot.allowWindowRequests = false
                    slot.requestInFlightUntil = nil
                }
            }
        }
    }

    /// Slots nothing will ever fill are skipped instead of awaited: restore-only mode, no launch recipe, or an app
    /// that had to be launched on its own Space but the busy phase ended before it got there.
    private func skipUnreachableSlots() {
        for slot in slots where slot.isOpen {
            let neverLaunched = deferredApps.contains(slot.appId) && slot.windowRequests == 0 &&
                NSRunningApplication.runningApplications(withBundleIdentifier: slot.appId).isEmpty
            guard !launchMissing || slot.record.launch == nil || neverLaunched else { continue }
            if neverLaunched {
                SpaceBootLogger.log("Busy phase ended before \(slot.record.appName) could be launched on its Space; skipping \(slot.label)")
            }
            slot.gaveUp = true
        }
    }

    private func giveUpOpenSlots() {
        for slot in slots where slot.isOpen {
            SpaceBootLogger.log("Gave up waiting for \(slot.label) after \(Int(SpaceBootConfig.pendingWindowWatchSeconds))s")
            slot.gaveUp = true
        }
    }

    // MARK: - Login / Splash Prompts

    /// Apps launched in the background — or already sitting on a login/startup prompt at boot — can have their
    /// prompt covered by other windows placed during boot. Once a waiting app shows only non-main windows for a
    /// moment, raise its prompt so the user can act on it.
    @discardableResult
    private func nudgeBlockedApps(windows: [LiveWindowInfo], visibleIds: Set<Int>, force: Bool) -> Bool {
        let now = Date()
        stateLock.lock()
        let launched = Set(launchStartedAt.keys)
        stateLock.unlock()

        for appId in orderedUnique(slots.filter(\.isOpen).map(\.appId)) where launched.contains(appId) {
            guard (promptNudges[appId] ?? 0) < (force ? 2 : 1) else { continue }
            guard let openSlot = slots.first(where: { $0.isOpen && $0.appId == appId }) else { continue }
            let appWindows = windows.filter { $0.appId == appId }
            guard !hasMainWindow(for: appId, expectedFrame: openSlot.record.frame, in: appWindows) else {
                promptSince[appId] = nil
                continue
            }
            guard let prompt = appWindows.first(where: {
                !claimedIds.contains($0.windowId) &&
                    $0.spaceIds.contains(where: visibleIds.contains)
            }) else {
                promptSince[appId] = nil
                continue
            }
            let since = promptSince[appId] ?? now
            promptSince[appId] = since
            guard force || now.timeIntervalSince(since) >= SpaceBootConfig.promptNudgeDelaySeconds else { continue }

            promptNudges[appId, default: 0] += 1
            SpaceBootLogger.log("\(prompt.appName) is waiting on a prompt/splash window wid=\(prompt.windowId); bringing it to the front")
            controller.raiseWindow(windowId: prompt.windowId, pid: prompt.pid)
            return true
        }
        return false
    }

    // MARK: - Helpers

    private func isSlotPlacedOnTarget(_ slot: BootSlot, liveById: [Int: LiveWindowInfo]) -> Bool {
        guard let wid = slot.windowId, slot.placedAt != nil else { return false }
        if slot.isFullScreenMember {
            if let fsId = slot.fullScreenGroup?.liveFullScreenSpaceId, let win = liveById[wid] {
                return win.spaceIds.contains(fsId)
            }
            return slot.fullScreenGroup?.completed == true
        }
        guard let win = liveById[wid] else { return false }
        return win.spaceIds.contains(slot.targetSpaceId)
    }

    private func countPlacedOnTarget(liveById: [Int: LiveWindowInfo]? = nil) -> Int {
        let lookup = liveById ?? Dictionary(
            inspector.listAllUserWindows().map { ($0.windowId, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return slots.filter { isSlotPlacedOnTarget($0, liveById: lookup) }.count
    }

    private func makeSummary() -> Summary {
        Summary(
            placed: countPlacedOnTarget(),
            total: slots.count,
            waitingApps: orderedUnique(slots.filter(\.isOpen).map(\.record.appName)),
            createdSpaces: createdSpaces,
            foldedSpaces: foldedSpaces
        )
    }

    private var elapsedText: String {
        String(format: "%.1fs", Date().timeIntervalSince(startedAt))
    }

    private func orderedUnique(_ values: [String]) -> [String] {
        var seen: Set<String> = []
        return values.filter { seen.insert($0).inserted }
    }
}
