import CoreGraphics
import Darwin
import Foundation

/// Centralizes dynamic resolution of macOS private framework symbols (`SkyLight`, `HIServices`,
/// `ApplicationServices`) so framework paths, cached handles, and connection IDs live in one place.
enum PrivateFrameworks {
    private static let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
    private static let hiServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/HIServices.framework/HIServices"
    private static let appServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices"

    private typealias MainConnectionIDFn = @convention(c) () -> UInt32

    private static let skyLightHandle: UnsafeMutableRawPointer? = dlopen(skyLightPath, RTLD_NOW)

    private static let dockServicesHandle: UnsafeMutableRawPointer? = {
        if let hi = dlopen(hiServicesPath, RTLD_NOW) {
            return hi
        }
        return dlopen(appServicesPath, RTLD_NOW)
    }()

    /// Cached SkyLight connection ID (`0` if SkyLight is unavailable on this host).
    static let mainConnectionId: UInt32 = {
        guard let fn: MainConnectionIDFn = skyLightSymbol("SLSMainConnectionID", as: MainConnectionIDFn.self) else {
            return 0
        }
        return fn()
    }()

    static func skyLightSymbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = skyLightHandle, let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: type)
    }

    static func dockSymbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let handle = dockServicesHandle, let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: type)
    }
}
