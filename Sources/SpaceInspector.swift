import Cocoa
import CoreGraphics
import Foundation

/// Read-only queries against macOS SkyLight + CoreGraphics to inspect all displays,
/// native Spaces, and genuinely open windows across every Space without switching.
final class SpaceInspector {
    private static let allSpacesMask: UInt32 = 0x7
    private static let mainDisplayIdentifier = "Main"
    private static let maxActiveDisplays: UInt32 = 32
    private static let screenNumberKey = NSDeviceDescriptionKey("NSScreenNumber")

    // SkyLight Copy* functions follow the CoreFoundation Create/Copy rule (+1 retained, nullable).
    // Declaring `Unmanaged<CFArray>?` prevents Swift from over-retaining and leaking every polled array.
    private typealias CopyManagedDisplaySpacesFn = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private typealias CopySpacesForWindowsFn = @convention(c) (UInt32, UInt32, CFArray) -> Unmanaged<CFArray>?
    private typealias CopyWindowsWithOptionsAndTagsFn = @convention(c) (
        UInt32, UInt32, CFArray, UInt32, UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>
    ) -> Unmanaged<CFArray>?

    private let connectionId: UInt32
    private let copyManagedDisplaySpaces: CopyManagedDisplaySpacesFn?
    private let copySpacesForWindows: CopySpacesForWindowsFn?
    private let copyWindowsWithOptionsAndTags: CopyWindowsWithOptionsAndTagsFn?

    private let nameCacheLock = NSLock()
    private var displayNamesByID: [CGDirectDisplayID: String] = [:]
    private var screenObserver: NSObjectProtocol?

    init() {
        self.connectionId = PrivateFrameworks.mainConnectionId
        self.copyManagedDisplaySpaces = PrivateFrameworks.skyLightSymbol(
            "SLSCopyManagedDisplaySpaces", as: CopyManagedDisplaySpacesFn.self
        )
        self.copySpacesForWindows = PrivateFrameworks.skyLightSymbol(
            "SLSCopySpacesForWindows", as: CopySpacesForWindowsFn.self
        )
        self.copyWindowsWithOptionsAndTags = PrivateFrameworks.skyLightSymbol(
            "SLSCopyWindowsWithOptionsAndTags", as: CopyWindowsWithOptionsAndTagsFn.self
        )
        refreshDisplayNameCache()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshDisplayNameCache()
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    var isAvailable: Bool {
        connectionId != 0 && copyManagedDisplaySpaces != nil && copySpacesForWindows != nil
    }

    /// Returns all currently connected displays with their exact native Spaces (Desktop, Fullscreen, Split View)
    /// in Mission Control left-to-right order.
    func listDisplays() -> [LiveDisplayInfo] {
        guard isAvailable,
              let copyManaged = copyManagedDisplaySpaces,
              let rawArray = copyManaged(connectionId)?.takeRetainedValue() else {
            return []
        }
        let rawDisplays = rawArray as? [[String: Any]] ?? []
        let screenMap = buildScreenMap()

        var results: [LiveDisplayInfo] = []
        for entry in rawDisplays {
            guard let uuid = entry["Display Identifier"] as? String else { continue }
            let rawSpaces = entry["Spaces"] as? [[String: Any]] ?? []
            let currentSpaceId = (entry["Current Space"] as? [String: Any])?["id64"] as? Int ?? 0
            let screenInfo = screenMap[uuid]
            let displayFrame = screenInfo?.cgFrame ?? .zero

            let spaces = rawSpaces.compactMap { space -> LiveSpaceInfo? in
                guard let id64 = space["id64"] as? Int else { return nil }
                let type = space["type"] as? Int ?? -1
                if type == SpaceBootConfig.desktopSpaceType {
                    return LiveSpaceInfo(id: id64, kind: .desktop, tiles: [], layoutRect: nil, interTileSpacing: 0)
                }
                guard type == SpaceBootConfig.fullscreenSpaceType else { return nil }
                return parseFullScreenSpace(space, spaceId: id64, displayFrame: displayFrame)
            }

            results.append(LiveDisplayInfo(
                uuid: uuid,
                name: screenInfo?.name ?? uuid,
                cgFrame: displayFrame,
                spaces: spaces,
                currentSpaceId: currentSpaceId
            ))
        }
        return results
    }

    /// Returns all genuinely open (non-closed, non-minimized, non-hidden) user app windows
    /// across all Desktop Spaces, ordered front-to-back.
    func listAllUserWindows() -> [LiveWindowInfo] {
        guard isAvailable else { return [] }
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let displays = listDisplays()
        let activeSpaceIds = Set(displays.map(\.currentSpaceId))
        let openSpaceLookup = buildOpenWindowSpaceMap(displays: displays)
        let tileSpaceMap = buildTileWindowSpaceMap(displays: displays)
        let pidInfo = buildPidAppInfoMap()

        var windows: [LiveWindowInfo] = []
        var zOrder = 0

        for entry in rawList {
            guard isUserWindowEntry(entry, pidInfo: pidInfo) else { continue }
            guard let wid = entry[kCGWindowNumber as String] as? Int,
                  let pidInt = entry[kCGWindowOwnerPID as String] as? Int else { continue }

            let pid = pid_t(pidInt)
            let appInfo = pidInfo[pid]
            let appId = appInfo?.bundleId ?? ""
            let appName = entry[kCGWindowOwnerName as String] as? String ?? ""
            let title = entry[kCGWindowName as String] as? String ?? ""
            let isOnscreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let bounds = entry[kCGWindowBounds as String] as? [String: Any] ?? [:]

            let frame = WindowRect(
                x: Int((bounds["X"] as? Double ?? 0).rounded()),
                y: Int((bounds["Y"] as? Double ?? 0).rounded()),
                width: Int((bounds["Width"] as? Double ?? 0).rounded()),
                height: Int((bounds["Height"] as? Double ?? 0).rounded())
            )

            // Prefer SLSCopyWindowsWithOptionsAndTags(options: 0x0) for Desktop Spaces and direct TileSpaces mapping
            // for Fullscreen/Split Spaces (excluding closed, minimized, hidden, and fullscreen backdrop windows).
            let spaceIds: [Int]
            if let lookup = openSpaceLookup {
                guard let matchedSpaces = lookup[wid], !matchedSpaces.isEmpty else { continue }
                spaceIds = matchedSpaces
            } else if let tileSpaces = tileSpaceMap[wid], !tileSpaces.isEmpty {
                spaceIds = tileSpaces
            } else {
                let fallbackSpaces = self.spaceIds(forWindow: wid)
                guard !fallbackSpaces.isEmpty else { continue }
                spaceIds = fallbackSpaces
            }

            // Extra guard: on a currently visible Space, require CoreGraphics to report the window onscreen.
            let onActiveSpace = spaceIds.contains(where: { activeSpaceIds.contains($0) })
            if onActiveSpace && !isOnscreen {
                continue
            }

            windows.append(LiveWindowInfo(
                windowId: wid,
                pid: pid,
                appId: appId,
                appName: appName,
                title: title,
                frame: frame,
                spaceIds: spaceIds,
                zIndex: zOrder,
                isOnscreen: isOnscreen
            ))
            zOrder += 1
        }
        return windows
    }

    /// Space IDs hosting `windowId`; empty once the window is closed (minimized windows keep their Space).
    func spaceIds(forWindow windowId: Int) -> [Int] {
        guard isAvailable,
              let copyWinSpaces = copySpacesForWindows,
              let rawArray = copyWinSpaces(connectionId, Self.allSpacesMask, [windowId] as CFArray)?.takeRetainedValue() else {
            return []
        }
        return rawArray as? [Int] ?? []
    }

    /// Returns ALL Space-bound user/panel windows owned by `pid` (including minimized, hidden, compact, and
    /// floating-panel windows below status-bar overlay layers). Used before process-wide Space assignment so
    /// sibling panels or minimized windows are never moved unexpectedly.
    func allSpaceBoundWindowIds(forPid pid: pid_t) -> [Int] {
        guard isAvailable else { return [] }
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let maxUserWindowLayer = Int(CGWindowLevelForKey(.statusWindow))
        var result: [Int] = []
        for entry in rawList {
            guard (entry[kCGWindowOwnerPID as String] as? Int) == Int(pid),
                  let layer = entry[kCGWindowLayer as String] as? Int,
                  layer >= SpaceBootConfig.normalWindowLayer,
                  layer < maxUserWindowLayer,
                  let wid = entry[kCGWindowNumber as String] as? Int else { continue }
            let bounds = entry[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let width = bounds["Width"] as? Double ?? 0
            let height = bounds["Height"] as? Double ?? 0
            guard width > 0 && height > 0 else { continue }
            if !spaceIds(forWindow: wid).isEmpty {
                result.append(wid)
            }
        }
        return result
    }

    /// Resolves a display's persistent UUID (or `"Main"` when separate Spaces are off) to its live `CGDirectDisplayID`.
    func displayID(forUUID uuid: String) -> CGDirectDisplayID? {
        if uuid == Self.mainDisplayIdentifier {
            return CGMainDisplayID()
        }
        for id in activeCGDisplayIDs() {
            if uuidString(for: id) == uuid {
                return id
            }
        }
        return nil
    }

    /// Finds the active display matching a single saved display layout (UUID first, then name fallback).
    func matchLiveDisplay(for saved: DisplayLayout, in liveDisplays: [LiveDisplayInfo]) -> LiveDisplayInfo? {
        if let exact = liveDisplays.first(where: { $0.uuid == saved.displayUUID }) {
            return exact
        }
        if liveDisplays.count == 1 && liveDisplays[0].uuid == Self.mainDisplayIdentifier {
            return liveDisplays[0]
        }
        return liveDisplays.first(where: { $0.name == saved.displayName })
    }

    /// Matches an entire profile's saved displays against `liveDisplays` in two passes (exact UUID first,
    /// then name fallback excluding already-claimed live UUIDs) so two identical-model monitors never collide.
    func matchLiveDisplays(
        for savedDisplays: [DisplayLayout],
        in liveDisplays: [LiveDisplayInfo]
    ) -> (matched: [(saved: DisplayLayout, live: LiveDisplayInfo)], missingNames: [String]) {
        var assigned: [Int: LiveDisplayInfo] = [:]
        var usedLiveUUIDs: Set<String> = []

        // Pass 1: exact UUID match.
        for (idx, saved) in savedDisplays.enumerated() {
            if let exact = liveDisplays.first(where: { $0.uuid == saved.displayUUID && !usedLiveUUIDs.contains($0.uuid) }) {
                assigned[idx] = exact
                usedLiveUUIDs.insert(exact.uuid)
            }
        }

        // Pass 2: display name fallback (or single `"Main"` entry when Displays have separate Spaces is off).
        for (idx, saved) in savedDisplays.enumerated() where assigned[idx] == nil {
            if let byName = liveDisplays.first(where: { $0.name == saved.displayName && !usedLiveUUIDs.contains($0.uuid) }) {
                assigned[idx] = byName
                usedLiveUUIDs.insert(byName.uuid)
            } else if liveDisplays.count == 1 && liveDisplays[0].uuid == Self.mainDisplayIdentifier {
                assigned[idx] = liveDisplays[0]
            }
        }

        var pairs: [(saved: DisplayLayout, live: LiveDisplayInfo)] = []
        var missing: [String] = []
        for (idx, saved) in savedDisplays.enumerated() {
            if let live = assigned[idx] {
                pairs.append((saved, live))
            } else {
                missing.append(saved.displayName)
            }
        }
        return (pairs, missing)
    }

    /// Returns another connected display showing a Desktop Space that can serve as a cross-display bounce helper.
    func helperDisplay(for displayUUID: String, in displays: [LiveDisplayInfo]) -> LiveDisplayInfo? {
        displays.first { $0.uuid != displayUUID && $0.canActAsHelperDisplay }
    }

    /// Returns the live Fullscreen or Split View Space currently hosting `windowId`, if any.
    func fullScreenSpace(hostingWindow windowId: Int, in displays: [LiveDisplayInfo]? = nil) -> (display: LiveDisplayInfo, space: LiveSpaceInfo)? {
        let list = displays ?? listDisplays()
        for display in list {
            for space in display.spaces where space.kind != .desktop {
                if space.tiles.contains(where: { $0.windowId == windowId }) {
                    return (display, space)
                }
            }
        }
        return nil
    }

    /// Returns whether `pid` owns any window currently hosted in a native Fullscreen or Split View Space.
    func hasFullScreenWindow(forPid pid: pid_t, in displays: [LiveDisplayInfo]? = nil) -> Bool {
        let list = displays ?? listDisplays()
        return list.contains { display in
            display.spaces.contains { space in
                space.kind != .desktop && space.tiles.contains(where: { $0.pid == pid })
            }
        }
    }

    /// Returns the live on-screen bounds for `windowId` (e.g., its picker thumbnail during Split View selection).
    func onscreenWindowBounds(windowId: Int) -> CGRect? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for entry in rawList {
            guard (entry[kCGWindowNumber as String] as? Int) == windowId,
                  let bounds = entry[kCGWindowBounds as String] as? [String: Any] else { continue }
            let x = bounds["X"] as? Double ?? 0
            let y = bounds["Y"] as? Double ?? 0
            let w = bounds["Width"] as? Double ?? 0
            let h = bounds["Height"] as? Double ?? 0
            if w > 0 && h > 0 {
                return CGRect(x: x, y: y, width: w, height: h)
            }
        }
        return nil
    }

    /// Diagnostic helper returning currently onscreen layer-0 user windows and their live CG frames.
    func listOnscreenUserWindows() -> [(windowId: Int, pid: pid_t, appName: String, rect: CGRect)] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        let pidInfo = buildPidAppInfoMap()
        var results: [(Int, pid_t, String, CGRect)] = []
        for entry in rawList {
            guard isUserWindowEntry(entry, pidInfo: pidInfo),
                  let wid = entry[kCGWindowNumber as String] as? Int,
                  let pidInt = entry[kCGWindowOwnerPID as String] as? Int else { continue }
            let bounds = entry[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let rect = CGRect(
                x: bounds["X"] as? Double ?? 0,
                y: bounds["Y"] as? Double ?? 0,
                width: bounds["Width"] as? Double ?? 0,
                height: bounds["Height"] as? Double ?? 0
            )
            let owner = entry[kCGWindowOwnerName as String] as? String ?? ""
            results.append((wid, pid_t(pidInt), owner, rect))
        }
        return results
    }

    // MARK: - Private Helpers

    private func parseFullScreenSpace(_ space: [String: Any], spaceId: Int, displayFrame: CGRect) -> LiveSpaceInfo? {
        let manager = space["TileLayoutManager"] as? [String: Any]
        let layoutRect = (manager?["Layout Rect"] as? [String: Any]).flatMap(parseWindowRect)
        let spacingWidth = ((manager?["Inter-Tile Spacing"] as? [String: Any])?["Width"] as? NSNumber)?.doubleValue ?? 12.0
        let interTileSpacing = Int(spacingWidth.rounded())

        var tiles: [LiveTileInfo] = []
        if let rawTiles = manager?["TileSpaces"] as? [[String: Any]] {
            for tile in rawTiles {
                let wid = (tile["TileWindowID"] as? Int) ?? (tile["fs_wid"] as? Int) ?? 0
                let pidInt = tile["pid"] as? Int ?? 0
                guard wid > 0 else { continue }
                let tileSpaceId = tile["id64"] as? Int ?? spaceId
                let tileType = tile["TileType"] as? String ?? "Primary"
                let rect = (tile["TileRect"] as? [String: Any]).flatMap(parseWindowRect)
                    ?? layoutRect
                    ?? WindowRect(x: 0, y: 0, width: Int(displayFrame.width), height: Int(displayFrame.height))
                tiles.append(LiveTileInfo(
                    windowId: wid,
                    pid: pid_t(pidInt),
                    tileSpaceId: tileSpaceId,
                    tileType: tileType,
                    tileRect: rect
                ))
            }
        }

        if tiles.isEmpty, let wid = space["fs_wid"] as? Int, wid > 0 {
            let pidInt = space["pid"] as? Int ?? 0
            let fallbackRect = WindowRect(x: 0, y: 0, width: Int(displayFrame.width), height: Int(displayFrame.height))
            tiles.append(LiveTileInfo(
                windowId: wid,
                pid: pid_t(pidInt),
                tileSpaceId: spaceId,
                tileType: "Primary",
                tileRect: fallbackRect
            ))
        }

        guard !tiles.isEmpty else { return nil }
        tiles.sort {
            if $0.tileRect.x != $1.tileRect.x { return $0.tileRect.x < $1.tileRect.x }
            return $0.tileType == "Primary" && $1.tileType != "Primary"
        }

        let kind: SpaceKind = tiles.count >= 2 ? .split : .fullscreen
        return LiveSpaceInfo(
            id: spaceId,
            kind: kind,
            tiles: tiles,
            layoutRect: layoutRect,
            interTileSpacing: interTileSpacing
        )
    }

    private func parseWindowRect(_ dict: [String: Any]) -> WindowRect? {
        guard let x = (dict["X"] as? NSNumber)?.doubleValue,
              let y = (dict["Y"] as? NSNumber)?.doubleValue,
              let w = (dict["Width"] as? NSNumber)?.doubleValue,
              let h = (dict["Height"] as? NSNumber)?.doubleValue else {
            return nil
        }
        return WindowRect(
            x: Int(x.rounded()),
            y: Int(y.rounded()),
            width: Int(w.rounded()),
            height: Int(h.rounded())
        )
    }

    private func buildTileWindowSpaceMap(displays: [LiveDisplayInfo]) -> [Int: [Int]] {
        var map: [Int: [Int]] = [:]
        for display in displays {
            for space in display.spaces where space.kind != .desktop {
                for tile in space.tiles {
                    map[tile.windowId, default: []].append(space.id)
                }
            }
        }
        return map
    }

    /// Maps each genuinely open (unminimized, non-hidden, non-closed) windowId -> [spaceId] across Desktop and Fullscreen/Split Spaces.
    private func buildOpenWindowSpaceMap(displays: [LiveDisplayInfo]) -> [Int: [Int]]? {
        guard let copyWithOpts = copyWindowsWithOptionsAndTags else { return nil }
        var map = buildTileWindowSpaceMap(displays: displays)

        for display in displays {
            for space in display.spaces where space.kind == .desktop {
                var setTags: UInt64 = 0
                var clearTags: UInt64 = 0
                // options = 0x0 excludes minimized, hidden, and closed background windows on that Desktop Space.
                let rawIds = (copyWithOpts(connectionId, 0, [space.id] as CFArray, 0x0, &setTags, &clearTags)?.takeRetainedValue() as? [Int]) ?? []
                for wid in rawIds {
                    map[wid, default: []].append(space.id)
                }
            }
        }
        return map
    }

    /// Thread-safe display geometry map backed by CoreGraphics (`CGGetActiveDisplayList` + `CGDisplayBounds`),
    /// combined with main-thread-cached localized names and `"Main"` resolution when separate Spaces are off.
    private func buildScreenMap() -> [String: (name: String, cgFrame: CGRect)] {
        nameCacheLock.lock()
        let cachedNames = displayNamesByID
        nameCacheLock.unlock()

        var map: [String: (String, CGRect)] = [:]
        let mainId = CGMainDisplayID()

        for displayId in activeCGDisplayIDs() {
            let bounds = CGDisplayBounds(displayId)
            let uuid = uuidString(for: displayId)
            let name = cachedNames[displayId] ?? uuid ?? "Display \(displayId)"
            if let uuid {
                map[uuid] = (name, bounds)
            }
            if displayId == mainId {
                map[Self.mainDisplayIdentifier] = (name, bounds)
            }
        }
        return map
    }

    private func activeCGDisplayIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(Self.maxActiveDisplays))
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(Self.maxActiveDisplays, &ids, &count) == .success else {
            return []
        }
        return Array(ids.prefix(Int(count)))
    }

    private func uuidString(for displayId: CGDirectDisplayID) -> String? {
        guard let cfUUID = CGDisplayCreateUUIDFromDisplayID(displayId)?.takeRetainedValue() else {
            return nil
        }
        return CFUUIDCreateString(nil, cfUUID) as String
    }

    private func refreshDisplayNameCache() {
        let populate: () -> Void = { [weak self] in
            guard let self else { return }
            var names: [CGDirectDisplayID: String] = [:]
            for screen in NSScreen.screens {
                if let displayId = screen.deviceDescription[Self.screenNumberKey] as? CGDirectDisplayID {
                    names[displayId] = screen.localizedName
                }
            }
            self.nameCacheLock.lock()
            self.displayNamesByID = names
            self.nameCacheLock.unlock()
        }
        if Thread.isMainThread {
            populate()
        } else {
            DispatchQueue.main.async(execute: populate)
        }
    }

    private func buildPidAppInfoMap() -> [pid_t: (bundleId: String, isHidden: Bool)] {
        var map: [pid_t: (String, Bool)] = [:]
        for app in NSWorkspace.shared.runningApplications {
            if let bid = app.bundleIdentifier {
                map[app.processIdentifier] = (bid, app.isHidden)
            }
        }
        return map
    }

    private func isUserWindowEntry(_ entry: [String: Any], pidInfo: [pid_t: (bundleId: String, isHidden: Bool)]) -> Bool {
        guard (entry[kCGWindowLayer as String] as? Int) == SpaceBootConfig.normalWindowLayer else {
            return false
        }
        let alpha = entry[kCGWindowAlpha as String] as? Double ?? 0
        guard alpha > 0 else { return false }

        let pid = pid_t(entry[kCGWindowOwnerPID as String] as? Int ?? 0)
        guard let info = pidInfo[pid], !info.isHidden else { return false }
        guard !SpaceBootConfig.ignoredBundleIds.contains(info.bundleId) else { return false }

        let bounds = entry[kCGWindowBounds as String] as? [String: Any] ?? [:]
        let width = bounds["Width"] as? Double ?? 0
        let height = bounds["Height"] as? Double ?? 0
        return width >= SpaceBootConfig.minimumWindowWidth && height >= SpaceBootConfig.minimumWindowHeight
    }
}
