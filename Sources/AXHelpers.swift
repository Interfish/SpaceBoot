import ApplicationServices
import CoreGraphics
import Foundation

@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

/// Type-safe Accessibility (`AXUIElement`) attribute readers guarded by `CFGetTypeID` so malformed
/// third-party AX providers can never trigger unsafe `as!` crashes.
enum AXHelpers {
    static func copyRawAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else {
            return nil
        }
        return ref
    }

    static func stringAttribute(_ element: AXUIElement, _ attribute: String) -> String? {
        copyRawAttribute(element, attribute) as? String
    }

    static func boolAttribute(_ element: AXUIElement, _ attribute: String) -> Bool? {
        copyRawAttribute(element, attribute) as? Bool
    }

    static func isEnabled(_ element: AXUIElement, defaultValue: Bool = true) -> Bool {
        boolAttribute(element, kAXEnabledAttribute) ?? defaultValue
    }

    static func uint32Attribute(_ element: AXUIElement, _ attribute: String) -> UInt32? {
        (copyRawAttribute(element, attribute) as? NSNumber)?.uint32Value
    }

    static func elementAttribute(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let ref = copyRawAttribute(element, attribute),
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return unsafeBitCast(ref, to: AXUIElement.self)
    }

    static func elementArrayAttribute(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let ref = copyRawAttribute(element, attribute),
              let array = ref as? [AnyObject] else {
            return []
        }
        return array.compactMap { item in
            guard CFGetTypeID(item) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(item, to: AXUIElement.self)
        }
    }

    static func children(of element: AXUIElement) -> [AXUIElement] {
        elementArrayAttribute(element, kAXChildrenAttribute)
    }

    static func cgPointAttribute(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        guard let ref = copyRawAttribute(element, attribute),
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeBitCast(ref, to: AXValue.self)
        var point = CGPoint.zero
        return AXValueGetValue(axVal, .cgPoint, &point) ? point : nil
    }

    static func cgSizeAttribute(_ element: AXUIElement, _ attribute: String) -> CGSize? {
        guard let ref = copyRawAttribute(element, attribute),
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeBitCast(ref, to: AXValue.self)
        var size = CGSize.zero
        return AXValueGetValue(axVal, .cgSize, &size) ? size : nil
    }

    static func cgRectAttribute(_ element: AXUIElement, _ attribute: String) -> CGRect? {
        guard let ref = copyRawAttribute(element, attribute),
              CFGetTypeID(ref) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeBitCast(ref, to: AXValue.self)
        var rect = CGRect.zero
        return AXValueGetValue(axVal, .cgRect, &rect) ? rect : nil
    }

    /// Reads an element's Quartz screen frame from `AXFrame` or (`AXPosition` + `AXSize`).
    static func frame(of element: AXUIElement) -> CGRect? {
        if let rect = cgRectAttribute(element, "AXFrame"), rect.width > 0, rect.height > 0 {
            return rect
        }
        if let origin = cgPointAttribute(element, kAXPositionAttribute),
           let size = cgSizeAttribute(element, kAXSizeAttribute),
           size.width > 0, size.height > 0 {
            return CGRect(origin: origin, size: size)
        }
        return nil
    }

    /// Finds the `AXWindow` belonging to `pid` whose backing `CGWindowID` equals `windowId`.
    static func windowElement(windowId: Int, pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        for axWin in elementArrayAttribute(appElement, kAXWindowsAttribute) {
            if windowIdOf(axWin) == windowId {
                return axWin
            }
        }
        return nil
    }

    static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success else { return nil }
        return pid
    }

    static func windowIdOf(_ element: AXUIElement) -> Int? {
        var wid: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &wid) == .success, wid > 0 else { return nil }
        return Int(wid)
    }

    /// Resolves the enclosing `AXWindow`'s CGWindowID for any element inside a window hierarchy.
    static func owningWindowId(of element: AXUIElement) -> Int? {
        if let wid = windowIdOf(element) {
            return wid
        }
        if let win = elementAttribute(element, kAXWindowAttribute),
           let wid = windowIdOf(win) {
            return wid
        }
        return nil
    }
}
