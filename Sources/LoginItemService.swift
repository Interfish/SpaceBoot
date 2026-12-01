import Foundation
import ServiceManagement

/// Starts SpaceBoot at login through `SMAppService.mainApp` (listed under System Settings → General → Login Items).
/// Launch at login is turned on once, the first time an installed copy runs; after that the user's choice — from
/// the menu or from System Settings — is always respected.
final class LoginItemService {
    private static let defaultAppliedKey = "SpaceBootLaunchAtLoginDefaultApplied"

    private var isAvailable: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// Registered, but macOS waits for the user to allow it in System Settings → General → Login Items
    /// (e.g. after they switched it off there).
    var needsApproval: Bool {
        SMAppService.mainApp.status == .requiresApproval
    }

    /// Default on. Only applied to a copy installed in an Applications folder, so a build launched straight from
    /// `./build` never becomes the login item.
    func applyDefaultOnFirstLaunch() {
        guard isAvailable,
              SpaceBootConfig.isStandaloneApplicationPath(Bundle.main.bundlePath),
              !UserDefaults.standard.bool(forKey: Self.defaultAppliedKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.defaultAppliedKey)
        setEnabled(true)
    }

    /// Returns false (and logs why) if macOS refused the change.
    @discardableResult
    func setEnabled(_ enabled: Bool) -> Bool {
        guard isAvailable else {
            SpaceBootLogger.log("Launch at login unavailable: process is not running inside an .app bundle")
            return false
        }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            SpaceBootLogger.log("Launch at login \(enabled ? "enabled" : "disabled") (status=\(statusName))")
            return true
        } catch {
            SpaceBootLogger.log("Launch at login \(enabled ? "enable" : "disable") failed: \(error.localizedDescription) (status=\(statusName))")
            return false
        }
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    private var statusName: String {
        switch SMAppService.mainApp.status {
        case .notRegistered: return "notRegistered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requiresApproval"
        case .notFound: return "notFound"
        @unknown default: return "unknown"
        }
    }
}
