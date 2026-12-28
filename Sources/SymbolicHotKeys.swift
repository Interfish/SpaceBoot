import CoreGraphics
import Foundation

struct KeyShortcut {
    let keyCode: CGKeyCode
    let flags: CGEventFlags
}

/// Dynamically reads macOS Mission Control / Spaces shortcuts from SkyLight's live symbolic-hotkey table
/// (with `CFPreferences` fallback) so SpaceBoot adapts immediately to user changes without stale plist reads.
final class SymbolicHotKeys {
    private typealias IsSymbolicHotKeyEnabledFn = @convention(c) (Int32) -> UInt8
    private typealias SetSymbolicHotKeyEnabledFn = @convention(c) (Int32, Bool) -> CGError
    // Empirically verified on arm64/x86_64: the 4th parameter writes 4 bytes (`UInt32`), not 8 bytes.
    private typealias GetSymbolicHotKeyValueFn = @convention(c) (
        Int32, UnsafeMutablePointer<UInt16>, UnsafeMutablePointer<UInt16>, UnsafeMutablePointer<UInt32>
    ) -> CGError

    private static let symbolicHotKeysDomain = "com.apple.symbolichotkeys" as CFString
    private static let symbolicHotKeysKey = "AppleSymbolicHotKeys" as CFString

    private static let moveLeftKeyId: Int32 = 79
    private static let moveRightKeyId: Int32 = 81
    private static let desktop1KeyId: Int32 = 118
    private static let unsetSymbolicHotKeyCode: UInt16 = 0xFFFF
    private static let tempEnablePostSettleMicros: useconds_t = 60_000

    private static let defaultLeftArrowKeyCode: CGKeyCode = 123
    private static let defaultRightArrowKeyCode: CGKeyCode = 124

    private static let skyLightFunctions: (
        isEnabled: IsSymbolicHotKeyEnabledFn,
        setEnabled: SetSymbolicHotKeyEnabledFn,
        getValue: GetSymbolicHotKeyValueFn
    )? = {
        guard let isFn = PrivateFrameworks.skyLightSymbol("SLSIsSymbolicHotKeyEnabled", as: IsSymbolicHotKeyEnabledFn.self),
              let setFn = PrivateFrameworks.skyLightSymbol("SLSSetSymbolicHotKeyEnabled", as: SetSymbolicHotKeyEnabledFn.self),
              let getFn = PrivateFrameworks.skyLightSymbol("SLSGetSymbolicHotKeyValue", as: GetSymbolicHotKeyValueFn.self) else {
            return nil
        }
        return (isFn, setFn, getFn)
    }()

    private let plistEntries: [String: [String: Any]]

    init() {
        CFPreferencesAppSynchronize(Self.symbolicHotKeysDomain)
        if let raw = CFPreferencesCopyAppValue(Self.symbolicHotKeysKey, Self.symbolicHotKeysDomain) as? [String: [String: Any]] {
            self.plistEntries = raw
        } else {
            self.plistEntries = [:]
        }
    }

    /// Returns the direct "Switch to Desktop N" shortcut (0-based global desktop index) if currently enabled.
    func directDesktopShortcut(globalIndex: Int) -> KeyShortcut? {
        guard globalIndex >= 0, globalIndex < SpaceBootConfig.maxSpacesPerDisplay else { return nil }
        let keyId = Self.desktop1KeyId + Int32(globalIndex)
        return resolveEnabledShortcut(forKeyId: keyId, defaultKeyCode: nil, defaultFlags: nil)
    }

    /// Posts the direct "Switch to Desktop N" shortcut via `postAction`, temporarily enabling the symbolic hotkey
    /// only across the keystroke dispatch (~110ms) and unconditionally restoring its prior enabled state before
    /// returning so user hotkeys (e.g. `Ctrl+2`) are never hijacked during Space animations.
    @discardableResult
    func dispatchDirectDesktopShortcut(globalIndex: Int, postAction: (KeyShortcut) -> Void) -> Bool {
        guard globalIndex >= 0, globalIndex < SpaceBootConfig.maxSpacesPerDisplay else { return false }
        let keyId = Self.desktop1KeyId + Int32(globalIndex)

        if let alreadyEnabled = directDesktopShortcut(globalIndex: globalIndex) {
            postAction(alreadyEnabled)
            return true
        }
        guard let sls = Self.skyLightFunctions,
              let shortcut = liveSkyLightShortcut(forKeyId: keyId, sls: sls) else {
            return false
        }

        let wasEnabled = sls.isEnabled(keyId) != 0
        if !wasEnabled {
            guard sls.setEnabled(keyId, true) == .success else { return false }
        }
        defer {
            if !wasEnabled {
                _ = sls.setEnabled(keyId, false)
            }
        }

        postAction(shortcut)
        // Brief settle so WindowServer processes the HID key event before we disable the temporary hotkey.
        usleep(Self.tempEnablePostSettleMicros)
        return true
    }

    /// Returns the user's configured "Move left a space" shortcut, defaulting to Control+Left if unset.
    func moveLeftShortcut() -> KeyShortcut? {
        resolveEnabledShortcut(
            forKeyId: Self.moveLeftKeyId,
            defaultKeyCode: Self.defaultLeftArrowKeyCode,
            defaultFlags: [.maskControl, .maskNumericPad, .maskSecondaryFn]
        )
    }

    /// Returns the user's configured "Move right a space" shortcut, defaulting to Control+Right if unset.
    func moveRightShortcut() -> KeyShortcut? {
        resolveEnabledShortcut(
            forKeyId: Self.moveRightKeyId,
            defaultKeyCode: Self.defaultRightArrowKeyCode,
            defaultFlags: [.maskControl, .maskNumericPad, .maskSecondaryFn]
        )
    }

    // MARK: - Private Resolution

    private func resolveEnabledShortcut(
        forKeyId keyId: Int32,
        defaultKeyCode: CGKeyCode?,
        defaultFlags: CGEventFlags?
    ) -> KeyShortcut? {
        // Primary: SkyLight's live symbolic-hotkey table (stays accurate even for default-enabled Desktop 1–16
        // entries whose plist dictionary omits `"value"`, and reflects immediate System Settings toggles).
        if let sls = Self.skyLightFunctions {
            guard sls.isEnabled(keyId) != 0 else { return nil }
            if let live = liveSkyLightShortcut(forKeyId: keyId, sls: sls) {
                return live
            }
        }

        return parsePlistShortcut(forKeyId: String(keyId), defaultKeyCode: defaultKeyCode, defaultFlags: defaultFlags)
    }

    private func liveSkyLightShortcut(
        forKeyId keyId: Int32,
        sls: (isEnabled: IsSymbolicHotKeyEnabledFn, setEnabled: SetSymbolicHotKeyEnabledFn, getValue: GetSymbolicHotKeyValueFn)
    ) -> KeyShortcut? {
        var keyChar: UInt16 = 0
        var keyCode: UInt16 = Self.unsetSymbolicHotKeyCode
        var modifiers: UInt32 = 0
        guard sls.getValue(keyId, &keyChar, &keyCode, &modifiers) == .success,
              keyCode != Self.unsetSymbolicHotKeyCode else {
            return nil
        }
        // Note: keyCode == 0 is valid (`kVK_ANSI_A`), so guard on unset sentinel + non-zero modifiers.
        guard modifiers != 0 else { return nil }
        let cgKey = CGKeyCode(keyCode)
        return KeyShortcut(keyCode: cgKey, flags: cgEventFlags(fromSymbolicModifiers: UInt64(modifiers), keyCode: cgKey))
    }

    private func parsePlistShortcut(
        forKeyId keyId: String,
        defaultKeyCode: CGKeyCode?,
        defaultFlags: CGEventFlags?
    ) -> KeyShortcut? {
        guard let entry = plistEntries[keyId] else {
            if let keyCode = defaultKeyCode, let flags = defaultFlags {
                return KeyShortcut(keyCode: keyCode, flags: flags)
            }
            return nil
        }

        let enabled = (entry["enabled"] as? Bool) ?? false
        guard enabled else { return nil }

        if let value = entry["value"] as? [String: Any],
           let params = value["parameters"] as? [Int],
           params.count >= 3,
           params[1] >= 0, params[1] < Int(Self.unsetSymbolicHotKeyCode),
           params[2] >= 0 {
            let keyCode = CGKeyCode(params[1])
            let flags = cgEventFlags(fromSymbolicModifiers: UInt64(params[2]), keyCode: keyCode)
            return KeyShortcut(keyCode: keyCode, flags: flags)
        }

        if let keyCode = defaultKeyCode, let flags = defaultFlags {
            return KeyShortcut(keyCode: keyCode, flags: flags)
        }
        return nil
    }

    private func cgEventFlags(fromSymbolicModifiers bits: UInt64, keyCode: CGKeyCode) -> CGEventFlags {
        var flags: CGEventFlags = []
        if (bits & 0x020000) != 0 { flags.insert(.maskShift) }
        if (bits & 0x040000) != 0 { flags.insert(.maskControl) }
        if (bits & 0x080000) != 0 { flags.insert(.maskAlternate) }
        if (bits & 0x100000) != 0 { flags.insert(.maskCommand) }
        if (bits & 0x200000) != 0 { flags.insert(.maskNumericPad) }
        if (bits & 0x800000) != 0 { flags.insert(.maskSecondaryFn) }

        // Arrow keys on macOS keyboards carry numeric-pad + secondary-fn flags for WindowServer recognition.
        if keyCode == 123 || keyCode == 124 || keyCode == 125 || keyCode == 126 {
            flags.insert(.maskNumericPad)
            flags.insert(.maskSecondaryFn)
        }
        return flags
    }
}
