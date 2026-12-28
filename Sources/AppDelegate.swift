import Cocoa
import ApplicationServices
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let hotKeysPrefKey = "SpaceBootGlobalHotKeysEnabled"
    private static let busyIconFrameInterval: TimeInterval = 0.35

    private let inspector = SpaceInspector()
    private lazy var controller = WindowController(inspector: inspector)
    private lazy var profileManager = ProfileManager(inspector: inspector, controller: controller)
    private let orderStore = HotkeyOrderStore()
    private lazy var orderWindowController = HotkeyOrderWindowController()
    private let hotKeyManager = HotKeyManager()
    private let notifications = NotificationService()
    private let loginItems = LoginItemService()
    private let interactiveSwitchQueue = DispatchQueue(label: "com.spaceboot.interactive-switch", qos: .userInteractive)

    private var statusItem: NSStatusItem!
    private var busyIconTimer: Timer?
    private var busyIconPhase = 0
    private var isBusy = false
    private var isSwitchingSpace = false
    /// Latest interactive switch asked for while another one was still running (main thread only).
    private var pendingSwitch: SwitchRequest?
    private var signalSources: [DispatchSourceSignal] = []

    private enum SwitchRequest {
        case hotkey(slotIndex: Int)
        case slot(SpaceSlotKey)
    }

    private var hotKeysEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.hotKeysPrefKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.hotKeysPrefKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.hotKeysPrefKey)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        WindowController.clearStuckDockDragState()
        installTerminationSignalHandlers()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusIcon(busy: false)

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        SpaceBootLogger.log("SpaceBoot launched. AXIsProcessTrusted=\(AXIsProcessTrusted())")
        notifications.configure()
        loginItems.applyDefaultOnFirstLaunch()
        registerDistributedCommands()
        syncHotKeysState()
    }

    func applicationWillTerminate(_ notification: Notification) {
        profileManager.cancelActiveBoot()
        controller.withSpaceLock {
            WindowController.clearStuckDockDragState()
        }
        stopBusyIconAnimation()
        hotKeyManager.unregister()
    }

    /// Catches SIGTERM/SIGINT (e.g. `killall SpaceBoot` during updates) so an active boot cancels and
    /// any in-flight Dock drag session is released cleanly before exit.
    private func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.profileManager.cancelActiveBoot()
                self?.controller.withSpaceLock {
                    WindowController.clearStuckDockDragState()
                }
                NSApplication.shared.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: - Runtime Global Hotkeys (Option+1..9 & Option+Shift+B)

    private func syncHotKeysState() {
        if hotKeysEnabled {
            hotKeyManager.register { [weak self] action in
                self?.handleHotKeyAction(action)
            }
        } else {
            hotKeyManager.unregister()
        }
    }

    private func handleHotKeyAction(_ action: HotKeyAction) {
        guard !isBusy else { return }

        switch action {
        case .switchDesktop(let slotIndex):
            requestInteractiveSwitch(.hotkey(slotIndex: slotIndex))

        case .bootMatchingProfile:
            let liveDisplays = inspector.listDisplays()
            let profiles = profileManager.listProfiles()
            if let matching = profiles.first(where: { profile in
                profile.displays.count == liveDisplays.count &&
                profile.displays.allSatisfy { inspector.matchLiveDisplay(for: $0, in: liveDisplays) != nil }
            }) ?? profiles.first(where: { profile in
                profile.displays.allSatisfy { inspector.matchLiveDisplay(for: $0, in: liveDisplays) != nil }
            }) {
                SpaceBootLogger.log("Hotkey ⌥⇧B booting matched profile '\(matching.name)'")
                performApply(named: matching.name, launchMissing: true, silentErrors: false)
            } else {
                sendNotification(title: "SpaceBoot", body: "No saved profile matches the currently connected displays.")
            }
        }
    }

    /// A ⌥N press (or Spaces menu click) during a running switch is not dropped: the latest one is remembered
    /// and runs as soon as the current switch finishes, so rapid presses always end on the last one asked for.
    private func requestInteractiveSwitch(_ request: SwitchRequest) {
        pendingSwitch = request
        if !isSwitchingSpace {
            runPendingSwitch()
        }
    }

    private func runPendingSwitch() {
        guard let request = pendingSwitch else { return }
        pendingSwitch = nil
        guard !isBusy else { return }

        let label: String
        let key: SpaceSlotKey
        switch request {
        case .hotkey(let slotIndex):
            label = "⌥\(slotIndex + 1)"
            guard AXIsProcessTrusted() else {
                SpaceBootLogger.log("Hotkey \(label) ignored: AXIsProcessTrusted is false")
                return
            }
            let ordered = orderStore.orderedSlots(from: inspector.listDisplays())
            guard slotIndex >= 0, slotIndex < ordered.count else { return }
            key = ordered[slotIndex].key
        case .slot(let slotKey):
            label = "menu"
            key = slotKey
        }

        isSwitchingSpace = true
        interactiveSwitchQueue.async { [weak self] in
            guard let self else { return }
            let started = Date()
            let ok = self.controller.switchToSlot(key)
            SpaceBootLogger.log("Switch \(label) finished in \(Int(Date().timeIntervalSince(started) * 1000))ms ok=\(ok)")
            DispatchQueue.main.async {
                self.isSwitchingSpace = false
                self.runPendingSwitch()
            }
        }
    }

    // MARK: - Distributed Notification IPC (for CLI / automation triggers)

    private func registerDistributedCommands() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleDistributedCommand(_:)),
            name: Notification.Name("com.spaceboot.command"),
            object: nil
        )
    }

    @objc private func handleDistributedCommand(_ notification: Notification) {
        guard let payload = notification.object as? String else { return }
        let parts = payload.split(separator: ":", maxSplits: 1).map(String.init)
        let action = parts[0]
        let arg = parts.count > 1 ? parts[1] : ""

        SpaceBootLogger.log("IPC command received: action=\(action) arg=\(arg)")

        switch action {
        case "inspect":
            DispatchQueue.global(qos: .userInitiated).async {
                self.profileManager.dumpDiagnostics()
            }
        case "switch":
            if let oneBased = Int(arg), oneBased >= 1 {
                handleHotKeyAction(.switchDesktop(globalIndex: oneBased - 1))
            }
        case "record":
            guard !arg.isEmpty else { return }
            performRecord(named: arg)
        case "boot":
            guard !arg.isEmpty else { return }
            performApply(named: arg, launchMissing: true, silentErrors: true)
        case "restore":
            guard !arg.isEmpty else { return }
            performApply(named: arg, launchMissing: false, silentErrors: true)
        default:
            break
        }
    }

    // MARK: - NSMenuDelegate

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let liveDisplays = inspector.listDisplays()

        if liveDisplays.isEmpty {
            let empty = NSMenuItem(title: "No Displays Detected", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            let header = NSMenuItem(title: "Spaces (Hotkey Order)", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)

            let ordered = orderStore.orderedSlots(from: liveDisplays)
            for (idx, slot) in ordered.enumerated() {
                let marker = slot.isCurrent ? "●" : "○"
                let keyHint = (hotKeysEnabled && idx < 9) ? "\(idx + 1)" : ""
                let item = NSMenuItem(
                    title: "  \(marker) \(slot.displayName) · \(slot.label)",
                    action: #selector(handleSwitchDesktopMenu(_:)),
                    keyEquivalent: keyHint
                )
                if !keyHint.isEmpty {
                    item.keyEquivalentModifierMask = .option
                }
                item.representedObject = slot.key
                item.target = self
                item.isEnabled = !isBusy
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let profiles = profileManager.listProfiles()
        if profiles.isEmpty {
            let none = NSMenuItem(title: "No Profiles Yet — Click \"New Profile & Record\"", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            let section = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
            section.isEnabled = false
            menu.addItem(section)

            for profile in profiles {
                let allDisplaysMatch = profile.displays.allSatisfy { saved in
                    inspector.matchLiveDisplay(for: saved, in: liveDisplays) != nil
                }
                let statusMark = allDisplaysMatch ? "●" : "○"
                let summary = "\(statusMark) \(profile.name) (\(profile.displays.count)D · \(profile.totalSpaceCount)S · \(profile.totalWindowCount)W)"

                let item = NSMenuItem(title: summary, action: nil, keyEquivalent: "")
                let sub = NSMenu()

                let launchItem = NSMenuItem(title: "Boot Profile (Launch & Arrange)", action: #selector(handleLaunchProfile(_:)), keyEquivalent: "")
                launchItem.representedObject = profile.name
                launchItem.target = self
                launchItem.isEnabled = !isBusy
                sub.addItem(launchItem)

                let repositionItem = NSMenuItem(title: "Restore Open Windows Only", action: #selector(handleRepositionProfile(_:)), keyEquivalent: "")
                repositionItem.representedObject = profile.name
                repositionItem.target = self
                repositionItem.isEnabled = !isBusy
                sub.addItem(repositionItem)

                sub.addItem(.separator())

                let recordItem = NSMenuItem(title: "Record Current Layout (Overwrite)", action: #selector(handleOverwriteRecord(_:)), keyEquivalent: "")
                recordItem.representedObject = profile.name
                recordItem.target = self
                recordItem.isEnabled = !isBusy
                sub.addItem(recordItem)

                let hotkeyOrderItem = NSMenuItem(title: "Edit Hotkey Order…", action: #selector(handleEditHotkeyOrder(_:)), keyEquivalent: "")
                hotkeyOrderItem.representedObject = profile.name
                hotkeyOrderItem.target = self
                sub.addItem(hotkeyOrderItem)

                let revealItem = NSMenuItem(title: "Edit Profile JSON…", action: #selector(handleRevealProfile(_:)), keyEquivalent: "")
                revealItem.representedObject = profile.name
                revealItem.target = self
                sub.addItem(revealItem)

                sub.addItem(.separator())

                let deleteItem = NSMenuItem(title: "Delete Profile…", action: #selector(handleDeleteProfile(_:)), keyEquivalent: "")
                deleteItem.representedObject = profile.name
                deleteItem.target = self
                sub.addItem(deleteItem)

                item.submenu = sub
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let newItem = NSMenuItem(title: "New Profile & Record…", action: #selector(handleNewProfile), keyEquivalent: "n")
        newItem.target = self
        newItem.isEnabled = !isBusy
        menu.addItem(newItem)

        let hotKeyToggle = NSMenuItem(
            title: "Global Hotkeys (⌥1–⌥9 Switch · ⌥⇧B Boot)",
            action: #selector(handleToggleHotKeys),
            keyEquivalent: ""
        )
        hotKeyToggle.target = self
        hotKeyToggle.state = hotKeysEnabled ? .on : .off
        menu.addItem(hotKeyToggle)

        let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(handleToggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = loginItems.isEnabled ? .on : (loginItems.needsApproval ? .mixed : .off)
        menu.addItem(loginItem)

        menu.addItem(.separator())

        if !AXIsProcessTrusted() {
            let axItem = NSMenuItem(title: "Grant Accessibility Permission…", action: #selector(handleRequestAccessibility), keyEquivalent: "")
            axItem.target = self
            menu.addItem(axItem)
        }

        let settingsItem = NSMenuItem(title: "Optimize macOS Spaces Settings…", action: #selector(handleOptimizeSpaceSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let openDirItem = NSMenuItem(title: "Open Profiles Folder", action: #selector(handleOpenProfilesFolder), keyEquivalent: "")
        openDirItem.target = self
        menu.addItem(openDirItem)

        let openLogItem = NSMenuItem(title: "Open Log File", action: #selector(handleOpenLogFile), keyEquivalent: "")
        openLogItem.target = self
        menu.addItem(openLogItem)

        menu.addItem(.separator())

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let versionItem = NSMenuItem(title: "SpaceBoot v\(version)", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        let quitItem = NSMenuItem(title: "Quit SpaceBoot", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func handleSwitchDesktopMenu(_ sender: NSMenuItem) {
        guard !isBusy, let key = sender.representedObject as? SpaceSlotKey else { return }
        requestInteractiveSwitch(.slot(key))
    }

    /// Opens the ⌥1–⌥9 order of one profile; Done writes it back into that profile.
    @objc private func handleEditHotkeyOrder(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let profile = profileManager.loadProfile(named: name) else { return }
        orderWindowController.showForProfile(
            named: profile.name,
            rows: profile.hotkeySlotRows(in: profile.resolvedHotkeyOrder),
            defaultRows: profile.hotkeySlotRows(in: profile.spaceSlotKeys)
        ) { [weak self] order in
            self?.saveHotkeyOrder(order, toProfile: profile.name)
        }
    }

    @objc private func handleToggleHotKeys() {
        hotKeysEnabled.toggle()
        syncHotKeysState()
    }

    @objc private func handleToggleLaunchAtLogin() {
        // A login item switched off in System Settings can only be re-allowed there.
        if loginItems.needsApproval {
            loginItems.openSystemSettings()
            return
        }
        if !loginItems.setEnabled(!loginItems.isEnabled) {
            showErrorAlert(
                title: "Launch at Login",
                message: "macOS did not accept the change. You can manage SpaceBoot under System Settings → General → Login Items."
            )
        }
    }

    @objc private func handleNewProfile() {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "New Profile & Record Layout"
        alert.informativeText = "Enter a profile name (e.g. dual-monitor or laptop). SpaceBoot will snapshot every connected display, its Desktop Spaces count, and all window frames and stacking order."
        alert.addButton(withTitle: "Record & Save")
        alert.addButton(withTitle: "Cancel")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        input.placeholderString = "e.g. dual-monitor"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        performRecord(named: name)
    }

    @objc private func handleOverwriteRecord(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        performRecord(named: name)
    }

    @objc private func handleLaunchProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        performApply(named: name, launchMissing: true, silentErrors: false)
    }

    @objc private func handleRepositionProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        performApply(named: name, launchMissing: false, silentErrors: false)
    }

    @objc private func handleRevealProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        let url = profileManager.profileURL(named: name)
        NSWorkspace.shared.open(url)
    }

    @objc private func handleDeleteProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Delete profile \"\(name)\"?"
        alert.informativeText = "This action cannot be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        try? profileManager.deleteProfile(named: name)
    }

    @objc private func handleRequestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
        AXIsProcessTrustedWithOptions(options)
    }

    @objc private func handleOptimizeSpaceSettings() {
        NSApp.activate()
        let mruSpacesEnabled = readDockBool("mru-spaces", default: true)
        let autoSwooshEnabled = readDockBool("workspaces-auto-swoosh", default: true)
        SpaceBootLogger.log("Spaces settings dialog opened: mru-spaces=\(mruSpacesEnabled) workspaces-auto-swoosh=\(autoSwooshEnabled)")

        let alert = NSAlert()
        alert.messageText = "Recommended macOS Spaces Settings"
        alert.informativeText = """
        SpaceBoot recommends keeping Space order fixed so Desktop 1/2/3 stay predictable. Disabling auto-switching when activating apps is optional — it only helps on single-display multi-Space setups, and leaving it unchecked preserves clicking app icons to jump to their Space.

        Optional tip:
        • Enable "Reduce motion" in System Settings → Accessibility → Display for faster Space transitions.
        """
        alert.addButton(withTitle: "Apply & Restart Dock")
        alert.addButton(withTitle: "Open Display Accessibility")
        alert.addButton(withTitle: "Cancel")

        let mruCheck = NSButton(checkboxWithTitle: "Keep Space order fixed (disable automatic Space rearranging)", target: nil, action: nil)
        mruCheck.state = .on
        let swooshCheck = NSButton(checkboxWithTitle: "Disable auto-switching Spaces when activating apps", target: nil, action: nil)
        swooshCheck.state = autoSwooshEnabled ? .off : .on

        let stack = NSStackView(views: [mruCheck, swooshCheck])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = true
        let width: CGFloat = 420
        stack.frame = NSRect(x: 0, y: 0, width: width, height: 50)
        stack.layoutSubtreeIfNeeded()
        let fit = stack.fittingSize
        stack.frame = NSRect(x: 0, y: 0, width: max(width, fit.width), height: fit.height)
        alert.accessoryView = stack

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let mruValue = mruCheck.state == .on ? "false" : "true"
            let swooshValue = swooshCheck.state == .on ? "false" : "true"
            runShell("/usr/bin/defaults", ["write", "com.apple.dock", "mru-spaces", "-bool", mruValue], wait: true)
            runShell("/usr/bin/defaults", ["write", "com.apple.dock", "workspaces-auto-swoosh", "-bool", swooshValue], wait: true)
            runShell("/usr/bin/killall", ["Dock"])
            SpaceBootLogger.log("Updated Dock Spaces settings: mru-spaces=\(mruValue) workspaces-auto-swoosh=\(swooshValue)")
            sendNotification(title: "SpaceBoot", body: "Updated macOS Spaces settings and restarted Dock.")
        } else if response == .alertSecondButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?Seeing_Display") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    @objc private func handleOpenProfilesFolder() {
        let url = URL(fileURLWithPath: SpaceBootConfig.profilesDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc private func handleOpenLogFile() {
        let url = URL(fileURLWithPath: SpaceBootLogger.logFilePath)
        if !FileManager.default.fileExists(atPath: url.path) {
            SpaceBootLogger.log("Log opened.")
        }
        NSWorkspace.shared.open(url)
    }

    @objc private func handleQuit() {
        hotKeyManager.unregister()
        NSApplication.shared.terminate(nil)
    }

    // MARK: - Execution Runners

    /// Records a profile. Its ⌥1–⌥9 order keeps the previous one (or starts from the current order) and can be
    /// changed later from the profile's "Edit Hotkey Order…".
    private func performRecord(named name: String) {
        guard !isBusy else {
            SpaceBootLogger.log("Record of '\(name)' ignored: a boot is currently in progress")
            return
        }
        do {
            let liveOrder = orderStore.orderedSlots(from: inspector.listDisplays()).map(\.key)
            let recorded = try profileManager.recordProfile(named: name, liveHotkeyOrder: liveOrder)
            let profile = recorded.profile
            let detail = profile.displays
                .map { "\($0.displayName) (\($0.requiredSpaceCount)S)" }
                .joined(separator: " + ")
            sendNotification(
                title: "SpaceBoot Recorded",
                body: "\"\(profile.name)\" saved \(profile.totalWindowCount) windows — \(detail)\n\(profile.appSummary)"
            )
            SpaceBootLogger.log("Recorded apps for '\(profile.name)': \(profile.appSummary)")
            applyHotkeyOrder(profile.resolvedHotkeyOrder, of: profile, liveSlots: recorded.liveSlots)
        } catch {
            SpaceBootLogger.log("Record error: \(error.localizedDescription)")
            showErrorAlert(title: "Record Failed", message: error.localizedDescription)
        }
    }

    /// Saves a profile's ⌥1–⌥9 order. It takes effect right away only if the profile is the current setup
    /// (exactly its displays are connected); otherwise the next boot of that profile applies it.
    private func saveHotkeyOrder(_ order: [SpaceSlotKey], toProfile name: String) {
        guard var profile = profileManager.loadProfile(named: name) else { return }
        profile.hotkeyOrder = order
        do {
            try profileManager.saveProfile(profile)
        } catch {
            SpaceBootLogger.log("Saving hotkey order of '\(name)' failed: \(error.localizedDescription)")
            showErrorAlert(title: "Saving Hotkey Order Failed", message: error.localizedDescription)
            return
        }

        let liveDisplays = inspector.listDisplays()
        let isCurrentSetup = profile.displays.count == liveDisplays.count &&
            profile.displays.allSatisfy { inspector.matchLiveDisplay(for: $0, in: liveDisplays) != nil }
        guard isCurrentSetup else {
            SpaceBootLogger.log("Hotkey order of '\(name)' saved; it applies the next time that profile boots")
            return
        }
        applyHotkeyOrder(profile.resolvedHotkeyOrder, of: profile, liveSlots: profileManager.bootedLiveSlots(for: profile))
    }

    /// Points ⌥1–⌥9 at a profile's Spaces in its order (`liveSlots`: where each recorded Space is right now).
    private func applyHotkeyOrder(_ order: [SpaceSlotKey], of profile: SpaceBootProfile, liveSlots: [SpaceSlotKey: SpaceSlotKey]) {
        var seenLive: Set<SpaceSlotKey> = []
        let liveOrder = order.compactMap { liveSlots[$0] }.filter { seenLive.insert($0).inserted }
        guard !liveOrder.isEmpty else { return }
        orderStore.updateOrder(liveOrder)
        let names = Dictionary(profile.displays.map { ($0.displayUUID, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        SpaceBootLogger.log("HotkeyOrder from profile '\(profile.name)': " + order.enumerated().map {
            "⌥\($0.offset + 1)=\(names[$0.element.displayUUID] ?? "?")#\($0.element.spaceIndex + 1)"
        }.joined(separator: ", "))
    }

    private func performApply(named name: String, launchMissing: Bool, silentErrors: Bool) {
        // Menu items and ⌥⇧B are disabled while busy; this also stops overlapping IPC `boot:` commands.
        guard !isBusy else {
            SpaceBootLogger.log("Apply of '\(name)' ignored: a boot is already in progress")
            return
        }
        guard let profile = profileManager.loadProfile(named: name) else { return }
        if !AXIsProcessTrusted() {
            SpaceBootLogger.log("Apply aborted: AXIsProcessTrusted is false")
            if !silentErrors {
                handleRequestAccessibility()
                showAccessibilityAlert()
            }
            return
        }

        setBusy(true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            do {
                let summary = try self.profileManager.applyProfile(profile, launchMissing: launchMissing) { [weak self] final in
                    let body = final.waitingApps.isEmpty
                        ? "\"\(profile.name)\": late windows placed too (\(final.placed)/\(final.total) windows)."
                        : "\"\(profile.name)\": gave up waiting for \(final.waitingApps.joined(separator: ", "))."
                    DispatchQueue.main.async {
                        self?.sendNotification(title: "SpaceBoot", body: body)
                    }
                }
                DispatchQueue.main.async {
                    self.setBusy(false)
                    self.applyHotkeyOrder(
                        profile.resolvedHotkeyOrder,
                        of: profile,
                        liveSlots: self.profileManager.bootedLiveSlots(for: profile)
                    )
                    let body = self.formatBootCompletionMessage(profileName: profile.name, summary: summary)
                    self.sendNotification(title: "SpaceBoot Complete", body: body)
                }
            } catch let actionError as ProfileActionError {
                SpaceBootLogger.log("Apply error: \(actionError.localizedDescription)")
                DispatchQueue.main.async {
                    self.setBusy(false)
                    if !silentErrors {
                        if case .insufficientSpaces = actionError {
                            self.showInsufficientSpacesAlert(message: actionError.localizedDescription)
                        } else {
                            self.showErrorAlert(title: "Unable to Boot \"\(profile.name)\"", message: actionError.localizedDescription)
                        }
                    }
                }
            } catch {
                SpaceBootLogger.log("Apply error: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.setBusy(false)
                    if !silentErrors {
                        self.showErrorAlert(title: "Unable to Boot \"\(profile.name)\"", message: error.localizedDescription)
                    }
                }
            }
        }
    }

    private func formatBootCompletionMessage(profileName: String, summary: BootSession.Summary) -> String {
        var spaceNotes: [String] = []
        if summary.createdSpaces > 0 {
            let noun = summary.createdSpaces == 1 ? "Desktop Space" : "Desktop Spaces"
            spaceNotes.append("added \(summary.createdSpaces) \(noun)")
        }
        if summary.foldedSpaces > 0 {
            let noun = summary.foldedSpaces == 1 ? "overflow Space" : "overflow Spaces"
            spaceNotes.append("folded \(summary.foldedSpaces) \(noun) onto the last Desktop")
        }

        let suffix = spaceNotes.isEmpty ? "" : " (\(spaceNotes.joined(separator: "; ")))"
        var body = "\"\(profileName)\" restored \(summary.placed)/\(summary.total) windows\(suffix)."
        if !summary.waitingApps.isEmpty {
            body += " Waiting for \(summary.waitingApps.joined(separator: ", ")) — they will be placed as soon as they open."
        }
        return body
    }

    private func setBusy(_ busy: Bool) {
        isBusy = busy
        updateStatusIcon(busy: busy)
    }

    private func updateStatusIcon(busy: Bool) {
        guard let button = statusItem.button else { return }
        button.title = ""
        if busy {
            startBusyIconAnimation()
        } else {
            stopBusyIconAnimation()
            button.image = StatusBarIcon.idleImage()
        }
    }

    private func startBusyIconAnimation() {
        stopBusyIconAnimation()
        busyIconPhase = 0
        statusItem.button?.image = StatusBarIcon.busyImage(phase: busyIconPhase)

        let timer = Timer(timeInterval: Self.busyIconFrameInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.busyIconPhase = (self.busyIconPhase + 1) % StatusBarIcon.busyPhaseCount
            self.statusItem.button?.image = StatusBarIcon.busyImage(phase: self.busyIconPhase)
        }
        RunLoop.main.add(timer, forMode: .common)
        busyIconTimer = timer
    }

    private func stopBusyIconAnimation() {
        busyIconTimer?.invalidate()
        busyIconTimer = nil
    }

    private func showAccessibilityAlert() {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Accessibility Required"
        alert.informativeText = ProfileActionError.missingAccessibility.localizedDescription
        alert.addButton(withTitle: "Open Accessibility Settings")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showInsufficientSpacesAlert(message: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Not Enough Desktop Spaces"
        alert.informativeText = message
        alert.addButton(withTitle: "Open Mission Control")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            runShell("/usr/bin/open", ["-a", "Mission Control"])
        }
    }

    private func showErrorAlert(title: String, message: String) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func sendNotification(title: String, body: String) {
        notifications.post(title: title, body: body)
    }

    private func readDockBool(_ key: String, default defaultValue: Bool) -> Bool {
        let domain = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(domain)
        if let val = CFPreferencesCopyAppValue(key as CFString, domain) as? Bool {
            return val
        }
        return defaultValue
    }

    private func runShell(_ path: String, _ args: [String], wait: Bool = false) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        if wait {
            process.waitUntilExit()
        }
    }
}
