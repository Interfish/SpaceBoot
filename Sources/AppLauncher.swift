import Cocoa
import ApplicationServices
import Foundation

enum LaunchAttemptOutcome {
    /// A launch or explicit "New Window" action was dispatched; caller should wait for a new window to appear.
    case triggered
    /// The running app had no "New Window" menu item and no main window, so a LaunchServices reopen was sent.
    case reopened
    /// The app is already running with a main window and exposes no "New Window" action (single-window app).
    case singleWindowAlreadyOpen
    /// Target could not be resolved or executed.
    case failed(String)
}

/// Universal, zero-hardcoding macOS application & window launcher:
/// - Cold launch: uses LaunchServices (`NSWorkspace.openApplication`) identically to clicking in Finder/Spotlight.
/// - Warm new window: inspects the running app's `AXMenuBar` and presses its localized "New Window" item.
/// - Custom command: executes inside the user's real login shell (`$SHELL -l -c`) with full `$PATH` and profile.
final class AppLauncher {
    /// Localized titles of the standard "New Window" command across common macOS languages.
    private static let exactNewWindowTitles: Set<String> = [
        "new window",
        "新建窗口",
        "新增視窗",
        "新規ウインドウ",
        "neues fenster",
        "nouvelle fenêtre",
        "nueva ventana",
        "새 창"
    ]

    /// Substrings that indicate a private/incognito/tab/profile action rather than a standard window.
    private static let excludedMenuKeywords: [String] = [
        "incognito", "private", "inprivate", "guest", "tab", "profile", "split", "workspace",
        "无痕", "隐私", "访客", "标签", "無痕", "隱私", "シークレット", "プライベート", "タブ"
    ]

    /// Substrings that identify a window-creation menu item when falling back to Cmd+N shortcut detection.
    private static let windowHintKeywords: [String] = [
        "window", "窗口", "視窗", "ウインドウ", "fenster", "fenêtre", "ventana", "창"
    ]

    private static let maxCapturedCommandOutputBytes = 4096
    private static let maxLoggedCommandOutputChars = 280
    private static let maxLoggedCommandOutputLines = 3
    private static let commandOutputDrainTimeoutSeconds: TimeInterval = 0.15

    /// True if `spec` starts a regular app bundle (as opposed to a shell command).
    static func isAppBundleLaunch(_ spec: LaunchConfig) -> Bool {
        spec.kind == "app"
    }

    /// Cold-starts the app behind `spec` without activating it, unless it is already running.
    /// Background launches keep a starting app from grabbing focus while SpaceBoot is switching Spaces.
    /// Returns nil when there was nothing to launch (already running, or a shell-command spec).
    func coldLaunchIfNeeded(appId: String, spec: LaunchConfig) -> LaunchAttemptOutcome? {
        guard Self.isAppBundleLaunch(spec),
              NSRunningApplication.runningApplications(withBundleIdentifier: appId).isEmpty else { return nil }
        guard let appURL = resolveApplicationURL(appId: appId, preferredPath: spec.target) else {
            return .failed("Application not found for \(appId) (\(spec.target))")
        }
        return coldLaunchViaLaunchServices(appURL: appURL, optionalURL: spec.url, activates: false)
    }

    /// Launches a missing window for `appId` using `spec`.
    /// When `spec.kind == "command"` and the shell command later exits non-zero, `onCommandFailure` is invoked
    /// with the exit status (or terminating signal) and a brief output summary.
    func launchWindow(
        appId: String,
        spec: LaunchConfig,
        appAlreadyHasMainWindow: Bool,
        onCommandFailure: ((Int32, String) -> Void)? = nil
    ) -> LaunchAttemptOutcome {
        switch spec.kind {
        case "command":
            return launchInLoginShell(command: spec.target, onFailure: onCommandFailure)

        case "app":
            return launchAppWindow(appId: appId, appPath: spec.target, optionalURL: spec.url, appAlreadyHasMainWindow: appAlreadyHasMainWindow)

        default:
            return .failed("Unsupported launch kind '\(spec.kind)' (supported: app, command); re-record the profile")
        }
    }

    // MARK: - Universal App Launch (Cold vs Warm)

    private func launchAppWindow(
        appId: String,
        appPath: String,
        optionalURL: String?,
        appAlreadyHasMainWindow: Bool
    ) -> LaunchAttemptOutcome {
        guard let appURL = resolveApplicationURL(appId: appId, preferredPath: appPath) else {
            return .failed("Application not found for \(appId) (\(appPath))")
        }

        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: appId)

        // Case 1: App is NOT running -> Cold launch via LaunchServices (exact user double-click environment).
        if runningApps.isEmpty {
            return coldLaunchViaLaunchServices(appURL: appURL, optionalURL: optionalURL)
        }

        // Case 2: App IS running and an explicit URL/file was requested -> ask LaunchServices to open URL with app.
        if let urlStr = optionalURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !urlStr.isEmpty,
           let targetURL = URL(string: urlStr) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([targetURL], withApplicationAt: appURL, configuration: config, completionHandler: nil)
            SpaceBootLogger.log("AppLauncher: opened URL with running app \(appURL.lastPathComponent)")
            return .triggered
        }

        // Case 3: App IS running -> trigger its native File -> New Window menu item via AXMenuBar.
        if let runningApp = runningApps.first {
            if triggerNewWindowMenuItem(pid: runningApp.processIdentifier, appName: appURL.lastPathComponent) {
                return .triggered
            }

            // Some apps populate their File submenu lazily only when activated; retry once after activation.
            runningApp.activate()
            usleep(150_000)
            if triggerNewWindowMenuItem(pid: runningApp.processIdentifier, appName: appURL.lastPathComponent) {
                return .triggered
            }

            // If the app is running with no main window open (e.g., all windows closed with Cmd+W, or only a
            // startup/login prompt showing), opening via LaunchServices reopens its default main window, just
            // like clicking its Dock icon.
            if !appAlreadyHasMainWindow {
                SpaceBootLogger.log("AppLauncher: no New Window menu item found for \(appURL.lastPathComponent) (no main window open); reopening via LaunchServices")
                if case .failed(let reason) = coldLaunchViaLaunchServices(appURL: appURL, optionalURL: nil) {
                    return .failed(reason)
                }
                return .reopened
            }

            SpaceBootLogger.log("AppLauncher: \(appURL.lastPathComponent) already has a main window and exposes no New Window menu item; treating as single-window app")
            return .singleWindowAlreadyOpen
        }

        return coldLaunchViaLaunchServices(appURL: appURL, optionalURL: optionalURL)
    }

    private func coldLaunchViaLaunchServices(appURL: URL, optionalURL: String?, activates: Bool = true) -> LaunchAttemptOutcome {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates

        if let urlStr = optionalURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !urlStr.isEmpty,
           let targetURL = URL(string: urlStr) {
            NSWorkspace.shared.open([targetURL], withApplicationAt: appURL, configuration: config, completionHandler: nil)
            SpaceBootLogger.log("AppLauncher: cold-launched \(appURL.lastPathComponent) with URL via LaunchServices")
            return .triggered
        }

        NSWorkspace.shared.openApplication(at: appURL, configuration: config, completionHandler: nil)
        SpaceBootLogger.log("AppLauncher: cold-launched \(appURL.lastPathComponent) via LaunchServices")
        return .triggered
    }

    private func resolveApplicationURL(appId: String, preferredPath: String) -> URL? {
        if !preferredPath.isEmpty && FileManager.default.fileExists(atPath: preferredPath) {
            return URL(fileURLWithPath: preferredPath)
        }
        if !appId.isEmpty, let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appId) {
            return resolved
        }
        return nil
    }

    // MARK: - Generic AXMenuBar "New Window" Trigger

    /// Inspects `pid`'s macOS menu bar and invokes its standard "New Window" menu item via AXPress.
    /// Works universally across Chromium, Electron, WebKit, AppKit, and terminal apps without app-specific flags.
    private func triggerNewWindowMenuItem(pid: pid_t, appName: String) -> Bool {
        guard AXIsProcessTrusted() else { return false }

        let appElement = AXUIElementCreateApplication(pid)
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
              let menuBar = menuBarRef else {
            SpaceBootLogger.log("AppLauncher: AXMenuBar unavailable for \(appName) (pid=\(pid))")
            return false
        }

        let menuBarElement = menuBar as! AXUIElement
        var barItemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBarElement, kAXChildrenAttribute as CFString, &barItemsRef) == .success,
              let topBarItems = barItemsRef as? [AXUIElement] else {
            return false
        }

        // Collect all enabled top-level menu items (skipping Apple menu at index 0 and App menu at index 1).
        var menuItems: [(element: AXUIElement, title: String, cmdChar: String)] = []
        for topItem in topBarItems.dropFirst(2) {
            for item in directMenuItems(of: topItem) {
                guard isAXElementEnabled(item) else { continue }
                let title = copyAXString(item, kAXTitleAttribute) ?? ""
                guard !title.isEmpty else { continue }
                let cmdChar = copyAXString(item, kAXMenuItemCmdCharAttribute) ?? ""
                menuItems.append((item, title, cmdChar))
            }
        }

        // Pass 1: The localized "New Window" command itself, then an English "New <Something> Window" variant
        // (whatever an app calls its kind of window), whichever shortcut it uses.
        let isExactNewWindow: (String) -> Bool = { Self.exactNewWindowTitles.contains($0) }
        if let exact = menuItems.first(where: { entry in
            let normalized = normalizeMenuTitle(entry.title)
            return isExactNewWindow(normalized) && !containsExcludedKeyword(normalized)
        }) ?? menuItems.first(where: { entry in
            let normalized = normalizeMenuTitle(entry.title)
            return isNewKindOfWindow(normalized) && !containsExcludedKeyword(normalized)
        }) {
            let targetElement = resolveLeafMenuItem(exact.element)
            let targetTitle = copyAXString(targetElement, kAXTitleAttribute) ?? exact.title
            let err = AXUIElementPerformAction(targetElement, kAXPressAction as CFString)
            SpaceBootLogger.log("AppLauncher: AXPress menu '\(targetTitle)' on \(appName) -> err=\(err.rawValue)")
            return err == .success
        }

        // Pass 2: Any menu item with shortcut N whose title mentions "window" (and isn't private/incognito/tab).
        if let fallback = menuItems.first(where: { entry in
            let normalized = normalizeMenuTitle(entry.title)
            let isN = entry.cmdChar.caseInsensitiveCompare("N") == .orderedSame
            let mentionsWindow = Self.windowHintKeywords.contains(where: { normalized.contains($0) })
            return isN && mentionsWindow && !containsExcludedKeyword(normalized)
        }) {
            let err = AXUIElementPerformAction(fallback.element, kAXPressAction as CFString)
            SpaceBootLogger.log("AppLauncher: AXPress fallback menu '\(fallback.title)' (cmd=\(fallback.cmdChar)) on \(appName) -> err=\(err.rawValue)")
            return err == .success
        }

        return false
    }

    private func directMenuItems(of menuBarItem: AXUIElement) -> [AXUIElement] {
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(menuBarItem, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let children = childrenRef as? [AXUIElement],
              let submenu = children.first else {
            return []
        }

        var itemsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(submenu, kAXChildrenAttribute as CFString, &itemsRef) == .success,
              let items = itemsRef as? [AXUIElement] else {
            return []
        }
        return items
    }

    /// If a "New Window" menu item opens a submenu (for example, a list of profiles to open the window with),
    /// resolves the submenu's Cmd+N item or first enabled leaf item so AXPress actually opens a window.
    private func resolveLeafMenuItem(_ item: AXUIElement) -> AXUIElement {
        let subItems = directMenuItems(of: item).filter {
            isAXElementEnabled($0) && !(copyAXString($0, kAXTitleAttribute) ?? "").isEmpty
        }
        guard !subItems.isEmpty else { return item }
        let cmdN = subItems.first {
            (copyAXString($0, kAXMenuItemCmdCharAttribute) ?? "").caseInsensitiveCompare("N") == .orderedSame
        }
        return resolveLeafMenuItem(cmdN ?? subItems[0])
    }

    /// "new <word> window", e.g. a browser's, editor's or file manager's own name for a new window.
    private func isNewKindOfWindow(_ normalizedTitle: String) -> Bool {
        let words = normalizedTitle.split(separator: " ")
        return words.count == 3 && words[0] == "new" && words[2] == "window"
    }

    private func normalizeMenuTitle(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "…", with: "")
            .replacingOccurrences(of: "...", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func containsExcludedKeyword(_ normalizedTitle: String) -> Bool {
        Self.excludedMenuKeywords.contains { normalizedTitle.contains($0) }
    }

    private func copyAXString(_ element: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func isAXElementEnabled(_ element: AXUIElement) -> Bool {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &ref) == .success else {
            return true
        }
        return (ref as? Bool) ?? true
    }

    // MARK: - User Login Shell Command Launcher

    private func launchInLoginShell(
        command: String,
        onFailure: ((Int32, String) -> Void)?
    ) -> LaunchAttemptOutcome {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .failed("Empty command") }

        let loginShell = ProcessInfo.processInfo.environment["SHELL"]
            .flatMap { FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil }
            ?? "/bin/zsh"

        let outputPipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: loginShell)
        // Run as login shell so ~/.zprofile / PATH & user wrappers are loaded.
        process.arguments = ["-l", "-c", trimmed]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputPipe
        process.standardError = outputPipe

        let outputLock = NSCondition()
        var outputBuffer = Data()
        var reachedEOF = false

        // Drain continuously until real EOF (never close early) so long-running or detached child processes
        // neither deadlock on a full pipe buffer nor receive SIGPIPE after the launcher shell exits.
        let readHandle = outputPipe.fileHandleForReading
        readHandle.readabilityHandler = { handle in
            let chunk = handle.availableData
            outputLock.lock()
            if chunk.isEmpty {
                reachedEOF = true
                outputLock.broadcast()
                outputLock.unlock()
                handle.readabilityHandler = nil
                try? handle.close()
                return
            }
            outputBuffer.append(chunk)
            if outputBuffer.count > Self.maxCapturedCommandOutputBytes {
                outputBuffer.removeFirst(outputBuffer.count - Self.maxCapturedCommandOutputBytes)
            }
            outputLock.unlock()
        }

        process.terminationHandler = { proc in
            let status = proc.terminationStatus
            let reason = proc.terminationReason
            guard reason != .exit || status != 0 else { return }

            // Wait briefly for remaining output up to EOF without blocking if a detached child kept the FD open.
            let drainDeadline = Date().addingTimeInterval(Self.commandOutputDrainTimeoutSeconds)
            outputLock.lock()
            while !reachedEOF && outputLock.wait(until: drainDeadline) {}
            let captured = outputBuffer
            outputLock.unlock()

            let snippet = Self.summarizeCommandOutput(captured)
            let exitDesc = reason == .uncaughtSignal ? "signal \(status)" : "status \(status)"
            let detail = snippet.isEmpty ? "" : " — \(snippet)"
            SpaceBootLogger.log("AppLauncher: shell command failed (\(exitDesc))\(detail)")
            onFailure?(status, snippet)
        }

        do {
            try process.run()
            // Release the parent's copy of the write end so EOF arrives promptly once child processes exit.
            try? outputPipe.fileHandleForWriting.close()
            SpaceBootLogger.log("AppLauncher: executed login shell command via \(loginShell)")
            return .triggered
        } catch {
            readHandle.readabilityHandler = nil
            try? readHandle.close()
            try? outputPipe.fileHandleForWriting.close()
            return .failed("Failed to run shell command: \(error.localizedDescription)")
        }
    }

    static func summarizeCommandOutput(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        let raw = String(decoding: data, as: UTF8.self)
        let lines = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return "" }

        let joined = lines.suffix(maxLoggedCommandOutputLines).joined(separator: " | ")
        guard joined.count > maxLoggedCommandOutputChars else { return joined }
        return "…" + String(joined.suffix(maxLoggedCommandOutputChars - 1))
    }
}
