import Cocoa
import Foundation

enum ProfileActionError: LocalizedError {
    case skyLightUnavailable
    case missingAccessibility
    case missingDisplays([String])
    case insufficientSpaces([(displayName: String, current: Int, required: Int)])
    case spaceShortcutsDisabled

    var errorDescription: String? {
        switch self {
        case .skyLightUnavailable:
            return "Unable to query macOS Spaces metadata (SkyLight API unavailable)."
        case .missingAccessibility:
            return "Grant Accessibility permission to SpaceBoot in System Settings → Privacy & Security → Accessibility (or Device Control & Data Access)."
        case .missingDisplays(let names):
            return "Required display(s) not connected: \(names.joined(separator: ", "))."
        case .insufficientSpaces(let items):
            let details = items.map { "\($0.displayName): has \($0.current) desktop(s), profile requires \($0.required)" }
            return "Unable to ensure a Desktop Space automatically:\n" + details.joined(separator: "\n") + "\n\nAdd at least one Desktop Space in Mission Control and try again."
        case .spaceShortcutsDisabled:
            return "Mission Control Space-switching shortcuts are disabled. Enable \"Move left a space\" / \"Move right a space\" (or \"Switch to Desktop N\") in System Settings → Keyboard Shortcuts → Mission Control."
        }
    }
}

/// Handles profile persistence, instant multi-Space recording, and boot validation.
/// The boot itself runs in a `BootSession`.
final class ProfileManager {
    private let inspector: SpaceInspector
    private let controller: WindowController
    private let spaceProvisioner: SpaceProvisioner
    private let launcher = AppLauncher()
    private let bootLock = NSLock()
    private var activeBoot: BootSession?

    init(inspector: SpaceInspector, controller: WindowController) {
        self.inspector = inspector
        self.controller = controller
        self.spaceProvisioner = SpaceProvisioner(inspector: inspector)
    }

    func cancelActiveBoot() {
        bootLock.lock()
        let boot = activeBoot
        activeBoot = nil
        bootLock.unlock()
        boot?.cancel()
    }

    // MARK: - Persistence

    func listProfiles() -> [SpaceBootProfile] {
        ensureProfilesDirectory()
        let files = (try? FileManager.default.contentsOfDirectory(atPath: SpaceBootConfig.profilesDirectory)) ?? []
        return files
            .filter { $0.hasSuffix(".json") }
            .sorted()
            .compactMap { loadProfile(named: $0.replacingOccurrences(of: ".json", with: "")) }
    }

    func profileURL(named name: String) -> URL {
        URL(fileURLWithPath: SpaceBootConfig.profilesDirectory)
            .appendingPathComponent("\(sanitizedFileName(name)).json")
    }

    func loadProfile(named name: String) -> SpaceBootProfile? {
        guard let data = try? Data(contentsOf: profileURL(named: name)) else { return nil }
        return try? JSONDecoder().decode(SpaceBootProfile.self, from: data)
    }

    func saveProfile(_ profile: SpaceBootProfile) throws {
        ensureProfilesDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profile)
        try data.write(to: profileURL(named: profile.name))
    }

    func deleteProfile(named name: String) throws {
        let url = profileURL(named: name)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - Record (Zero-Switch Snapshot of All Displays & Spaces)

    struct CapturedWindow {
        let window: LiveWindowInfo
        let defaultLaunch: LaunchConfig?
    }

    struct CapturedSpace {
        let displayUUID: String
        let displayName: String
        let compactedSpaceIndex: Int
        let liveSpaceIndex: Int
        let effectiveKind: SpaceKind
        let splitRatio: Double?
        let windows: [CapturedWindow]
    }

    private struct PriorWindowEntry {
        let id: Int
        let displayUUID: String
        let displayName: String
        let spaceIndex: Int
        let spaceKind: SpaceKind
        let record: WindowRecord
    }

    /// Records every display's non-empty Spaces (Desktop, Fullscreen, and Split View) in Mission Control order.
    /// Empty Desktop Spaces are skipped, so `liveSlots` maps each recorded Space to its live Space index.
    /// The profile's `hotkeyOrder` keeps its previous order on re-record, else starts from `liveHotkeyOrder`.
    func recordProfile(
        named name: String,
        liveHotkeyOrder: [SpaceSlotKey]
    ) throws -> (profile: SpaceBootProfile, liveSlots: [SpaceSlotKey: SpaceSlotKey]) {
        guard inspector.isAvailable else { throw ProfileActionError.skyLightUnavailable }

        SpaceBootLogger.log("=== RECORD START profile=\(name) axTrusted=\(AXIsProcessTrusted()) ===")
        let existingProfile = loadProfile(named: name)
        let liveDisplays = inspector.listDisplays()
        let allWindows = inspector.listAllUserWindows()
        let windowsById = Dictionary(allWindows.map { ($0.windowId, $0) }, uniquingKeysWith: { first, _ in first })

        var capturedSpaces: [CapturedSpace] = []
        var displaySpaceRanges: [(display: LiveDisplayInfo, start: Int, count: Int, activeSpaceIndex: Int)] = []
        var liveSlots: [SpaceSlotKey: SpaceSlotKey] = [:]

        for display in liveDisplays {
            let startIdx = capturedSpaces.count
            var remappedActiveSpaceIndex = 0
            let liveActiveIndex = display.currentSpaceIndex ?? 0

            for (sIdx, liveSpace) in display.spaces.enumerated() {
                let rawWins: [LiveWindowInfo]
                let effectiveKind: SpaceKind
                let recordedSplitRatio: Double?

                switch liveSpace.kind {
                case .desktop:
                    rawWins = allWindows.filter {
                        $0.spaceIds.contains(liveSpace.id) && controller.isRecordableWindow($0, isFullScreenSpace: false)
                    }
                    guard !rawWins.isEmpty else { continue }
                    effectiveKind = .desktop
                    recordedSplitRatio = nil

                case .fullscreen, .split:
                    let tileWins = liveSpace.tiles.compactMap { tile -> LiveWindowInfo? in
                        guard let win = windowsById[tile.windowId],
                              controller.isRecordableWindow(win, isFullScreenSpace: true) else {
                            return nil
                        }
                        return win
                    }
                    guard !tileWins.isEmpty else { continue }
                    rawWins = tileWins
                    effectiveKind = tileWins.count >= 2 ? .split : .fullscreen
                    recordedSplitRatio = effectiveKind == .split ? liveSpace.splitRatio : nil
                }

                let compactedIdx = capturedSpaces.count - startIdx
                if sIdx == liveActiveIndex {
                    remappedActiveSpaceIndex = compactedIdx
                }
                liveSlots[SpaceSlotKey(displayUUID: display.uuid, spaceIndex: compactedIdx)] =
                    SpaceSlotKey(displayUUID: display.uuid, spaceIndex: sIdx)

                let capturedWindows: [CapturedWindow] = rawWins.map { win in
                    let axTitle = controller.inspectAXWindow(windowId: win.windowId, pid: win.pid)?.title ?? ""
                    let effectiveTitle = axTitle.isEmpty ? win.title : axTitle
                    let enrichedWin = LiveWindowInfo(
                        windowId: win.windowId, pid: win.pid, appId: win.appId, appName: win.appName,
                        title: effectiveTitle, frame: win.frame, spaceIds: win.spaceIds, zIndex: win.zIndex,
                        isOnscreen: win.isOnscreen
                    )
                    return CapturedWindow(window: enrichedWin, defaultLaunch: defaultLaunchConfig(for: win))
                }

                capturedSpaces.append(CapturedSpace(
                    displayUUID: display.uuid,
                    displayName: display.name,
                    compactedSpaceIndex: compactedIdx,
                    liveSpaceIndex: sIdx,
                    effectiveKind: effectiveKind,
                    splitRatio: recordedSplitRatio,
                    windows: capturedWindows
                ))
            }

            displaySpaceRanges.append((
                display: display,
                start: startIdx,
                count: capturedSpaces.count - startIdx,
                activeSpaceIndex: remappedActiveSpaceIndex
            ))
        }

        let matchedPriors = Self.resolvePriorWindows(for: capturedSpaces, from: existingProfile)

        var displayLayouts: [DisplayLayout] = []
        for entry in displaySpaceRanges {
            var spaceLayouts: [SpaceLayout] = []
            for spaceOffset in 0..<entry.count {
                let si = entry.start + spaceOffset
                let captured = capturedSpaces[si]
                let records: [WindowRecord] = captured.windows.enumerated().map { zIdx, item in
                    let priorWin = matchedPriors[si][zIdx]
                    return WindowRecord(
                        appId: item.window.appId,
                        appName: item.window.appName,
                        titleHint: priorWin?.titleHint ?? inferTitleHint(title: item.window.title),
                        frame: item.window.frame,
                        zIndex: zIdx,
                        launch: priorWin?.launch ?? item.defaultLaunch
                    )
                }
                spaceLayouts.append(SpaceLayout(
                    spaceIndex: captured.compactedSpaceIndex,
                    kind: captured.effectiveKind,
                    splitRatio: captured.splitRatio,
                    windows: records
                ))
            }

            displayLayouts.append(DisplayLayout(
                displayUUID: entry.display.uuid,
                displayName: entry.display.name,
                spaceCount: spaceLayouts.count,
                activeSpaceIndex: entry.activeSpaceIndex,
                spaces: spaceLayouts
            ))
        }

        let formatter = ISO8601DateFormatter()
        var profile = SpaceBootProfile(
            name: name,
            updatedAt: formatter.string(from: Date()),
            displays: displayLayouts
        )
        let recordedSlotByLive = Dictionary(liveSlots.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        profile.hotkeyOrder = existingProfile?.hotkeyOrder ?? liveHotkeyOrder.compactMap { recordedSlotByLive[$0] }
        profile.hotkeyOrder = profile.resolvedHotkeyOrder
        try saveProfile(profile)
        SpaceBootLogger.log("=== RECORD DONE profile=\(name) totalWindows=\(profile.totalWindowCount) ===")
        return (profile, liveSlots)
    }

    /// Maps each recorded Space of a booted profile to its live Space index on the matching display.
    /// Empty if the profile has no saved ⌥ order, so booting it leaves the current order alone.
    func bootedLiveSlots(for profile: SpaceBootProfile) -> [SpaceSlotKey: SpaceSlotKey] {
        guard profile.hotkeyOrder != nil else { return [:] }
        let liveDisplays = inspector.listDisplays()
        let matched = inspector.matchLiveDisplays(for: profile.displays, in: liveDisplays).matched
        var liveSlots: [SpaceSlotKey: SpaceSlotKey] = [:]

        for (saved, live) in matched {
            let liveDesktopIndices = live.spaces.indices.filter { live.spaces[$0].kind == .desktop }
            var usedLiveIndices: Set<Int> = []
            var desktopRank = 0

            for space in saved.spaces.sorted(by: { $0.spaceIndex < $1.spaceIndex }) where !space.windows.isEmpty {
                let recordedKey = SpaceSlotKey(displayUUID: saved.displayUUID, spaceIndex: space.spaceIndex)
                switch space.effectiveKind {
                case .desktop:
                    // Omit folded overflow Desktops instead of mapping two recorded Spaces onto the same live slot.
                    if desktopRank < liveDesktopIndices.count {
                        let liveIdx = liveDesktopIndices[desktopRank]
                        liveSlots[recordedKey] = SpaceSlotKey(displayUUID: live.uuid, spaceIndex: liveIdx)
                        usedLiveIndices.insert(liveIdx)
                    }
                    desktopRank += 1

                case .fullscreen, .split:
                    let expectedApps = Set(space.windows.map(\.appId))
                    let matchedIdx = live.spaces.indices.first(where: { idx in
                        guard !usedLiveIndices.contains(idx), live.spaces[idx].kind == space.effectiveKind else { return false }
                        let tileApps = Set(live.spaces[idx].tiles.compactMap {
                            NSRunningApplication(processIdentifier: $0.pid)?.bundleIdentifier
                        })
                        return tileApps == expectedApps || !tileApps.isDisjoint(with: expectedApps)
                    }) ?? live.spaces.indices.first(where: {
                        !usedLiveIndices.contains($0) && live.spaces[$0].kind == space.effectiveKind
                    })
                    if let idx = matchedIdx {
                        liveSlots[recordedKey] = SpaceSlotKey(displayUUID: live.uuid, spaceIndex: idx)
                        usedLiveIndices.insert(idx)
                    } else if space.spaceIndex < live.spaces.count, !usedLiveIndices.contains(space.spaceIndex) {
                        liveSlots[recordedKey] = SpaceSlotKey(displayUUID: live.uuid, spaceIndex: space.spaceIndex)
                        usedLiveIndices.insert(space.spaceIndex)
                    }
                }
            }
        }
        return liveSlots
    }

    // MARK: - Diagnostics

    func dumpDiagnostics() {
        SpaceBootLogger.log("=== INSPECT axTrusted=\(AXIsProcessTrusted()) ===")
        let displays = inspector.listDisplays()
        for d in displays {
            let spaceDesc = d.spaces.map { sp -> String in
                let ratioText = sp.splitRatio.map { String(format: " ratio=%.3f", $0) } ?? ""
                let tileText = sp.tiles.isEmpty ? "" : " tiles=[" + sp.tiles.map { "wid=\($0.windowId) pid=\($0.pid) rect=\($0.tileRect)" }.joined(separator: ", ") + "]"
                return "{id=\(sp.id) \(sp.kind.rawValue)\(ratioText)\(tileText)}"
            }.joined(separator: ", ")
            SpaceBootLogger.log("Display \(d.name) uuid=\(d.uuid) cgFrame=\(d.cgFrame) current=\(d.currentSpaceId) spaces=[\(spaceDesc)]")
        }
        for w in inspector.listAllUserWindows() {
            let meta = controller.inspectAXWindow(windowId: w.windowId, pid: w.pid)
            let metaDesc = meta.map { "role=\($0.role) subrole=\($0.subrole) fs=\($0.isFullScreen) resizable=\($0.isSizeSettable) title='\($0.title.prefix(30))'" } ?? "ax=unavailable"
            SpaceBootLogger.log("  wid=\(w.windowId) \(w.appId) (\(w.appName)) sp=\(w.spaceIds) frame=\(w.frame) \(metaDesc)")
        }
    }

    // MARK: - Boot & Restore

    /// Validates the profile against the connected displays, then runs the boot's busy (foreground) phase.
    /// Late windows (slow or login-gated apps) keep being placed in the background afterwards;
    /// `onBackgroundFinished` reports how that ended if anything was still pending.
    func applyProfile(
        _ profile: SpaceBootProfile,
        launchMissing: Bool,
        onBackgroundFinished: ((BootSession.Summary) -> Void)? = nil
    ) throws -> BootSession.Summary {
        guard inspector.isAvailable else { throw ProfileActionError.skyLightUnavailable }
        guard AXIsProcessTrusted() else { throw ProfileActionError.missingAccessibility }

        let initialPairs = try resolveDisplayPairs(for: profile, in: inspector.listDisplays())

        // Validate Space-switching shortcuts BEFORE provisioning so we never flash Mission Control only to fail.
        try validateSpaceShortcuts(for: initialPairs)

        let provisioned = try provisionMissingSpaces(for: profile, initialPairs: initialPairs)

        let session = BootSession(
            profile: profile,
            displayPairs: provisioned.pairs,
            launchMissing: launchMissing,
            createdSpaces: provisioned.addedCount,
            inspector: inspector,
            controller: controller,
            launcher: launcher
        )
        // A newer boot supersedes any background watch still running from the previous one.
        bootLock.lock()
        activeBoot?.cancel()
        activeBoot = session
        bootLock.unlock()

        let summary = session.runForeground()
        if session.hasPendingWork {
            let report = summary.waitingApps.isEmpty ? nil : onBackgroundFinished
            DispatchQueue.global(qos: .utility).async {
                session.runBackground(completion: report)
            }
        }
        return summary
    }

    private func resolveDisplayPairs(
        for profile: SpaceBootProfile,
        in liveDisplays: [LiveDisplayInfo]
    ) throws -> [(saved: DisplayLayout, live: LiveDisplayInfo)] {
        let result = inspector.matchLiveDisplays(for: profile.displays, in: liveDisplays)
        guard result.missingNames.isEmpty else {
            throw ProfileActionError.missingDisplays(result.missingNames)
        }
        return result.matched
    }

    private func validateSpaceShortcuts(for displayPairs: [(saved: DisplayLayout, live: LiveDisplayInfo)]) throws {
        let hasFullScreen = displayPairs.contains { pair in
            pair.saved.spaces.contains { $0.effectiveKind != .desktop && !$0.windows.isEmpty }
        }
        let needsSpaceSwitch = hasFullScreen || displayPairs.contains { pair in
            pair.saved.effectiveRequiredDesktopSpaceCount > 1 ||
            pair.saved.spaces.contains { !$0.windows.isEmpty && $0.spaceIndex != (pair.live.currentDesktopIndex ?? -1) }
        }
        guard needsSpaceSwitch else { return }

        let hotKeys = SymbolicHotKeys()
        let hasStepShortcuts = hotKeys.moveLeftShortcut() != nil && hotKeys.moveRightShortcut() != nil
        if hasStepShortcuts { return }

        // Direct Desktop shortcuts cannot navigate to/from Fullscreen Spaces without step shortcuts.
        if hasFullScreen {
            throw ProfileActionError.spaceShortcutsDisabled
        }

        // Without step shortcuts, every Desktop Space the profile needs must have its direct shortcut enabled.
        var globalOffset = 0
        for pair in displayPairs {
            let targetDesktopCount = min(pair.saved.effectiveRequiredDesktopSpaceCount, SpaceBootConfig.maxSpacesPerDisplay)
            for localIdx in 0..<targetDesktopCount {
                if hotKeys.directDesktopShortcut(globalIndex: globalOffset + localIdx) == nil {
                    throw ProfileActionError.spaceShortcutsDisabled
                }
            }
            globalOffset += max(pair.live.desktopSpaceIds.count, targetDesktopCount)
        }
    }

    private func provisionMissingSpaces(
        for profile: SpaceBootProfile,
        initialPairs: [(saved: DisplayLayout, live: LiveDisplayInfo)]
    ) throws -> (pairs: [(saved: DisplayLayout, live: LiveDisplayInfo)], addedCount: Int) {
        let result = spaceProvisioner.ensureDesktopSpaces(for: initialPairs)
        let refreshedPairs = try resolveDisplayPairs(for: profile, in: result.updatedLiveDisplays)

        for shortfall in result.shortfalls {
            let reason = shortfall.cappedAtOSLimit
                ? "macOS \(SpaceBootConfig.maxSpacesPerDisplay)-Space limit"
                : "Mission Control could not add Space"
            SpaceBootLogger.log("SpaceProvisioner: \(shortfall.displayName) has \(shortfall.available)/\(shortfall.required) Desktop(s) (\(reason)); overflow Spaces will fold onto the last Desktop")
        }

        // Only abort if a display requiring windows literally has zero Desktop Spaces at all.
        let zeroDesktopDisplays: [(String, Int, Int)] = refreshedPairs.compactMap { pair in
            let needed = pair.saved.effectiveRequiredDesktopSpaceCount
            guard needed > 0, pair.live.desktopSpaceIds.isEmpty else { return nil }
            return (pair.saved.displayName, 0, needed)
        }
        if !zeroDesktopDisplays.isEmpty {
            throw ProfileActionError.insufficientSpaces(zeroDesktopDisplays)
        }
        return (refreshedPairs, result.addedCount)
    }

    // MARK: - Private Helpers

    /// Determines a generic launch config purely from standard macOS bundle location (zero vendor hardcoding).
    private func defaultLaunchConfig(for win: LiveWindowInfo) -> LaunchConfig? {
        if let app = NSRunningApplication(processIdentifier: win.pid),
           let bundleURL = app.bundleURL {
            guard SpaceBootConfig.isStandaloneApplicationPath(bundleURL.path) else {
                SpaceBootLogger.log("Record: skipping standalone launch for host-managed bundle \(bundleURL.path)")
                return nil
            }
            return LaunchConfig(kind: "app", target: bundleURL.path, url: nil)
        }

        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: win.appId) {
            guard SpaceBootConfig.isStandaloneApplicationPath(appURL.path) else {
                return nil
            }
            return LaunchConfig(kind: "app", target: appURL.path, url: nil)
        }
        return nil
    }

    private func ensureProfilesDirectory() {
        try? FileManager.default.createDirectory(
            atPath: SpaceBootConfig.profilesDirectory,
            withIntermediateDirectories: true
        )
    }

    private func sanitizedFileName(_ name: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\?%*|\"<>")
        let cleaned = name.components(separatedBy: forbidden).joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "default" : cleaned
    }

    /// Matches newly recorded windows against `existingProfile` in two passes:
    /// 1. Local match within the corresponding display & Space (preferring titleHint, then closest frame).
    /// 2. Cross-Space / cross-display fallback for still-unmatched windows so user-customized `launch` recipes
    ///    (e.g. `kind: "command"` or custom `url`) survive moving a window to another Space or display.
    static func resolvePriorWindows(
        for capturedSpaces: [CapturedSpace],
        from existingProfile: SpaceBootProfile?
    ) -> [[WindowRecord?]] {
        var matched: [[WindowRecord?]] = capturedSpaces.map { Array(repeating: nil, count: $0.windows.count) }
        guard let existingProfile else { return matched }

        var allPriors: [PriorWindowEntry] = []
        for display in existingProfile.displays {
            for space in display.spaces {
                for record in space.windows {
                    allPriors.append(PriorWindowEntry(
                        id: allPriors.count,
                        displayUUID: display.displayUUID,
                        displayName: display.displayName,
                        spaceIndex: space.spaceIndex,
                        spaceKind: space.effectiveKind,
                        record: record
                    ))
                }
            }
        }
        guard !allPriors.isEmpty else { return matched }

        var usedPriorIds: Set<Int> = []

        // Pass 1: Match windows locally within their corresponding display & Space.
        for (si, space) in capturedSpaces.enumerated() {
            guard let priorDisplay = existingProfile.displays.first(where: { $0.displayUUID == space.displayUUID })
                ?? existingProfile.displays.first(where: { $0.displayName == space.displayName }) else {
                continue
            }

            let recordedAppIds = Set(space.windows.map(\.window.appId))
            let priorSpace = priorDisplay.spaces.first(where: { $0.spaceIndex == space.compactedSpaceIndex && $0.effectiveKind == space.effectiveKind })
                ?? priorDisplay.spaces.first(where: { $0.spaceIndex == space.liveSpaceIndex && $0.effectiveKind == space.effectiveKind })
                ?? priorDisplay.spaces.first(where: {
                    $0.effectiveKind == space.effectiveKind && !Set($0.windows.map(\.appId)).isDisjoint(with: recordedAppIds)
                })
            guard let priorSpace else { continue }

            let localPriors = allPriors.filter {
                !usedPriorIds.contains($0.id) &&
                    $0.displayUUID == priorDisplay.displayUUID &&
                    $0.spaceIndex == priorSpace.spaceIndex &&
                    $0.spaceKind == priorSpace.effectiveKind
            }
            guard !localPriors.isEmpty else { continue }

            assignPriorMatches(
                candidates: space.windows.indices.map { (si, $0) },
                capturedSpaces: capturedSpaces,
                priors: localPriors,
                requireTitleMatch: true,
                requireCustomLaunch: false,
                matched: &matched,
                usedPriorIds: &usedPriorIds
            )
            assignPriorMatches(
                candidates: space.windows.indices.filter { matched[si][$0] == nil }.map { (si, $0) },
                capturedSpaces: capturedSpaces,
                priors: localPriors,
                requireTitleMatch: false,
                requireCustomLaunch: false,
                matched: &matched,
                usedPriorIds: &usedPriorIds
            )
        }

        // Pass 2: Rescue unmatched windows across Spaces/displays (title match first, then custom launch recipes).
        let unmatched = capturedSpaces.indices.flatMap { si in
            capturedSpaces[si].windows.indices.filter { matched[si][$0] == nil }.map { (si, $0) }
        }
        guard !unmatched.isEmpty else { return matched }

        assignPriorMatches(
            candidates: unmatched,
            capturedSpaces: capturedSpaces,
            priors: allPriors,
            requireTitleMatch: true,
            requireCustomLaunch: false,
            matched: &matched,
            usedPriorIds: &usedPriorIds
        )

        let stillUnmatched = unmatched.filter { matched[$0.0][$0.1] == nil }
        assignPriorMatches(
            candidates: stillUnmatched,
            capturedSpaces: capturedSpaces,
            priors: allPriors,
            requireTitleMatch: false,
            requireCustomLaunch: true,
            matched: &matched,
            usedPriorIds: &usedPriorIds
        )

        return matched
    }

    static func isCustomLaunch(_ priorLaunch: LaunchConfig?, defaultLaunch: LaunchConfig?) -> Bool {
        guard let prior = priorLaunch else { return false }
        if prior.kind != "app" { return true }
        if let url = prior.url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        guard let fallback = defaultLaunch else { return true }
        return prior != fallback
    }

    private static func assignPriorMatches(
        candidates: [(spaceIdx: Int, winIdx: Int)],
        capturedSpaces: [CapturedSpace],
        priors: [PriorWindowEntry],
        requireTitleMatch: Bool,
        requireCustomLaunch: Bool,
        matched: inout [[WindowRecord?]],
        usedPriorIds: inout Set<Int>
    ) {
        guard !candidates.isEmpty else { return }

        struct ScoredPair {
            let spaceIdx: Int
            let winIdx: Int
            let prior: PriorWindowEntry
            let prefersCustomLaunch: Bool
            let sameDisplay: Bool
            let distance: Int
        }

        var pairs: [ScoredPair] = []
        for (si, wi) in candidates {
            let space = capturedSpaces[si]
            let item = space.windows[wi]
            for prior in priors where !usedPriorIds.contains(prior.id) && prior.record.appId == item.window.appId {
                if requireTitleMatch && !titleMatchesHint(item.window.title, hint: prior.record.titleHint) {
                    continue
                }
                let custom = isCustomLaunch(prior.record.launch, defaultLaunch: item.defaultLaunch)
                if requireCustomLaunch && !custom {
                    continue
                }
                let sameDisplay = prior.displayUUID == space.displayUUID || prior.displayName == space.displayName
                pairs.append(ScoredPair(
                    spaceIdx: si,
                    winIdx: wi,
                    prior: prior,
                    prefersCustomLaunch: custom,
                    sameDisplay: sameDisplay,
                    distance: frameDistance(item.window.frame, prior.record.frame)
                ))
            }
        }

        pairs.sort { lhs, rhs in
            if lhs.distance != rhs.distance { return lhs.distance < rhs.distance }
            if lhs.prefersCustomLaunch != rhs.prefersCustomLaunch { return lhs.prefersCustomLaunch }
            if lhs.sameDisplay != rhs.sameDisplay { return lhs.sameDisplay }
            if lhs.spaceIdx != rhs.spaceIdx { return lhs.spaceIdx < rhs.spaceIdx }
            if lhs.winIdx != rhs.winIdx { return lhs.winIdx < rhs.winIdx }
            return lhs.prior.id < rhs.prior.id
        }

        for pair in pairs {
            guard matched[pair.spaceIdx][pair.winIdx] == nil,
                  !usedPriorIds.contains(pair.prior.id) else { continue }
            matched[pair.spaceIdx][pair.winIdx] = pair.prior.record
            usedPriorIds.insert(pair.prior.id)
        }
    }

    private static func titleMatchesHint(_ title: String, hint: String?) -> Bool {
        guard let hint, !hint.isEmpty, !title.isEmpty else { return false }
        return title.localizedCaseInsensitiveContains(hint)
    }

    private static func frameDistance(_ a: WindowRect, _ b: WindowRect) -> Int {
        let sizeDelta = abs(a.width - b.width) + abs(a.height - b.height)
        let positionDelta = abs(a.x - b.x) + abs(a.y - b.y)
        return sizeDelta * 2 + positionDelta / 2
    }

    private func inferTitleHint(title: String) -> String? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(40))
    }
}
