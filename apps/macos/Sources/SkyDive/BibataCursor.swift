import AppKit
import CoreGraphics
import Darwin

/// Authentic Bibata Modern Classic cursor assets extracted from spheres0/macursor
/// (`themes/BibataModernClassic.cursor`, GPL-3.0 by Abdulkaiz Khatri).
/// Embedded as lossless 1x (32×32) and 2x (64×64) PNG data so both `swift run`
/// and bundled `SkyDive.app` load them identically with zero bundle-path fragility.
enum BibataCursorAsset {
    static let arrowSize = CGSize(width: 32, height: 32)
    static let arrowHotSpot = CGPoint(x: 6.9, y: 2.1)

    static let pointingHandSize = CGSize(width: 32, height: 32)
    static let pointingHandHotSpot = CGPoint(x: 14.2, y: 2.2)

    private static let arrow1xBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAADoUlEQVR42rWXvWtsRRjGn3dm9iAbiw0JcotgCPEqFimEQLyymw9IKWghiBC8ihAbCZcltfgPLCStaVIYG4vkgs2a5Ra30CLFsqRQ7JLdqxZC0JDk5JyZeSzumWUJm5hkzw4Myx7mPe/vvB8zzwB9Bknp88z0e5776HVyeXn5TpIk75Es3QSXp3NFUkg+IPmM2UjT9C9r7dckTbZODw0AAJxzT0ny7OwsbbfbLoA4556RfC2kZCjOSb7hnHNxHNtKpeKLxSJXV1f96elpQpLW2l9Jvpk7RAhrHMcfkmSz2bQAGObs7Cw7nU4aUkLyUWZXyAvAAMD5+fljktzf309FhFprFgoFAuDU1BRbrZbNIM5IfpBbJMJLLi4uPgsAAKiUIgBqrQmAo6OjbDQaLksHSX4ZIjhQh/wfQC9EFEXc2dnxJEOBftPbRUMDCP9FhABYq9U8yZCSb4PzUNBDAQDAUBsAuL6+TpJp1qZPSY7ca6+4C0CAMMYQAFdWVpimaZrVxS8kH9y5OO8KEGaAWF5e5snJSYD4neTbt4FQg3aPtRbGGDQaDSwuLprj42OrtX5orX1OsiIi9qa9QuWxhwSIVquFcrlsms2mM8aMO+d+IvmRiKTXRULltZNaa6G1RrvdxtLSkq7X615r/QrJH0h+lUVC514DV2dYb4zh9vZ2t01JPr6xO/ICCDbBbnNz05H01tq/SZay415yT0Hv8N4DAEQE1WpVHR0dea31WBzH72abmMoVQESgtYYxpjuVUoiiCN57HB4eEoAH8HowCbYDnWJaa5CE9x7Oub6FCQCTk5MAoJRS/15dYwZxHpyOjY1henraT0xMsFQqoVgsQimFQqGASqXiZ2ZmCt77OIqi55m5uzeAyMvoOeewsLCAtbU1Nz8/r8bHx69Lp84+/4mI/EFSi8j9AEQEJCEiqNVqrFarDA689y+stS8A/APg7GVjMRGR4yiK9kTkZ5Kq1/l1bfg5Sdbr9VREuu0kIhQRRlHEvb09H4RqHMffJUnyiOSrt9Gct5FkH5PkwcGBDSJEKdX93d3d9SR9mqYJyU+v3ikyUaJ7prnV0RwI4zh+aK11SZK4crnc/XoA3Nra8iRddvS+H0TpwHLsqjJO0/R7kmy325dzc3McGRnhxsaGC8KD5Ce5KuIrNyNFcpzkb5nU8p1Op3s5IflkKM77XFAmrLU/hsPEWvuntfaLodyKbqrYOI7fyqq8dG/BOUg6+tVInuM/qOPHpcTOZegAAAAASUVORK5CYII="

    private static let arrow2xBase64 =
        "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"

    private static let pointingHand1xBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAACAAAAAgCAYAAABzenr0AAAEuklEQVR42rVXTWgVVxT+zr33JY8QkvA2mkCwRdoiuDFJmyy6sAWDFpFuKlaCXWigUCqUdJFS3BW6qS6qZOGymxLsxkWyaBcNxC60rUiVkvA2oZKmTU1IFH1vZu65XxeZeU5MXsyL8cBhhvk733znnO+eCzRgJM0m1yxewKSB4CIiJGmSJHlTVduKxeKfIjKf3cPLsuzPSb6hqr8yNVV9RPLLeuzsVnBJvZXkLEk+fPjQl8tlz6d2ZjfSUQ+AAwDv/TmSnJ+fjw4cOEDnHC9evOhJapIkZZIFkvIyAFgAiKLoGslw4cKFBAABsKOjgysrK4FkiKLo4E5SsZ2Hs+LaC0DK5bIYY2CtxerqKhYWFghAQgidaXDZbQDrOiaEgBBCxk7tZhRFqyISAFiSmT8XjNuNNKkqm5ub3ye5KCJzm6SQALhZq75w6xhjjLUWxWLxixDCXZKjlUrlaBzHb5N0IqIiElIN2cCK26Lw8g+GTZ6BtRbee0xOTkqpVNKBgYFWAF8Xi8WMmT9Ifh5F0V/Nzc3/ichyw1KbXY+i6BeSPHnypAdAYwxbWlrY19fHjOKxsbFA0t+5c0eXlpY0pxPee/+vqn5DsjnTlg2Ck53HcTwQRdFHURR9UK1WX0uL7Oc8AOdcLXB2vn//fp4+fZoA2N3dzXv37inJsLy8nMPCH1IAZjOpfVVVp7jeoiRJxuM4nkkBaD6oMaYGJHNrLQFwaGiIw8PDLJVKYWhoKFQqlYgkkyR5r5bqnNR2ZFJbqVT81NRUcvv27ZrchhBIkqdOneKzDOSr3BhTO2ZAMr969WpCUqvV6limsgaAFREmSXIOwOszMzNxb2+vPXz4sOvp6bH9/f2cmJjQtIprGlCnVhBCqB1VFcYYFAoFWGsxNzeXdV5rvg2VZEFEPgEQ7t+/b2ZnZyEiMMbg1q1bcvz4cTsyMiIigqampobaNAOkqujq6sqALuYBCABxzl0DYI4cOeKmp6fZ2roG0jkHay0uXbqE4eFhVKvVDSq4jfVkTcv37l2TVJG/N+0Akke99yskw/Xr10OWaxGp5TNVs4Y8e+fGjRueJKMo+jC/0mYgCgCQJMk7cRzHJP3o6Gh4XsVvN7gxhrOzs5oW+bubzg8km9K1/9O0XZJDhw6ta62dAmhvb+eDBw+YMlB/6c4NIJMkefPmTW+tpbV2R/RnrO3bty9470nyMcmurQCYVBdeSZLkEUl//vz5UK/3n+cZc729vSGdI+dJtjyrvvVY+IwkV1dXk+7u7prA7ATAsWPHNE3r3e0sx0rSWmu/9d7/3tbW5q5cuaIkYUxjK7jI2k/u2bOHqS4s5uk3dV5ielTn3Mfe+3DixAmePXuW3vuGxQgAOjs7mQb+Jz9hmS2QazpQ/GaM+QqAu3z5su/v70ccxzWB2sqNMTXPqeDCtjdFaTFakkZVfyLJpaWlaHBwsOFiHB8fT0jyyZMnI/k6k23uigigI4TwozGmDwCnp6d1cXERIlKbjgqFwjr5LRQKcM6BJHp6erRUKllVPeOc+z5l1ze6NWtX1e9UNXDnNphXwYY3p+l0dDCE8JaItPLprlUBxPlvqqo3xngAaGpqgrUWACZEZGlHG9oNo9Qu2P8Neoa6MqSZrgAAAABJRU5ErkJggg=="

    private static let pointingHand2xBase64 =
        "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"

    private static func decodeSRGBCGImage(base64: String) -> CGImage? {
        guard let data = Data(base64Encoded: base64),
              let rep = NSBitmapImageRep(data: data) else { return nil }
        let srgb = rep.retagging(with: .sRGB) ?? rep
        return srgb.cgImage
    }

    static let arrowCGImages: [CGImage] = [arrow1xBase64, arrow2xBase64].compactMap(decodeSRGBCGImage)
    static let pointingHandCGImages: [CGImage] = [pointingHand1xBase64, pointingHand2xBase64].compactMap(decodeSRGBCGImage)

    static let arrowNSImage: NSImage = {
        let img = NSImage(size: arrowSize)
        for b64 in [arrow1xBase64, arrow2xBase64] {
            if let data = Data(base64Encoded: b64),
               let rep = NSBitmapImageRep(data: data) {
                let srgb = rep.retagging(with: .sRGB) ?? rep
                srgb.size = arrowSize
                img.addRepresentation(srgb)
            }
        }
        return img
    }()
}

/// Replaces macOS hardware cursors with Bibata Modern Classic while SkyDive is actively
/// executing, eliminating the double-arrow lag of a floating cursor window.
/// Captures the user's prior cursor registrations before applying and surgically restores
/// them on stop or app exit. Resolves all CoreGraphics/HIServices symbols dynamically so
/// future macOS changes fall back cleanly without breaking startup.
@MainActor
final class SystemCursorOverride {
    private struct SavedCursor {
        let identifier: String
        let existed: Bool
        let size: CGSize
        let hotSpot: CGPoint
        let frameCount: UInt
        let frameDuration: CGFloat
        let images: [CGImage]
    }

    private struct CGSAPI {
        typealias MainConnectionFn = @convention(c) () -> UInt32
        typealias RegisterCursorWithImagesFn = @convention(c) (
            UInt32, UnsafeMutablePointer<CChar>, Bool, Bool, CGSize, CGPoint, UInt, CGFloat, CFArray, UnsafeMutablePointer<Int32>
        ) -> CGError
        typealias SetRegisteredCursorFn = @convention(c) (
            UInt32, UnsafeMutablePointer<CChar>, UnsafeMutablePointer<Int32>
        ) -> CGError
        typealias CopyRegisteredCursorImagesFn = @convention(c) (
            UInt32, UnsafeMutablePointer<CChar>,
            UnsafeMutablePointer<CGSize>, UnsafeMutablePointer<CGPoint>,
            UnsafeMutablePointer<UInt>, UnsafeMutablePointer<CGFloat>,
            UnsafeMutablePointer<Unmanaged<CFArray>?>
        ) -> CGError
        typealias GetRegisteredCursorDataSizeFn = @convention(c) (
            UInt32, UnsafeMutablePointer<CChar>, UnsafeMutablePointer<Int>
        ) -> CGError
        typealias RemoveRegisteredCursorFn = @convention(c) (
            UInt32, UnsafeMutablePointer<CChar>, Bool
        ) -> CGError
        typealias SetSystemDefinedCursorFn = @convention(c) (UInt32, Int32) -> CGError
        typealias SetDockCursorOverrideFn = @convention(c) (UInt32, Bool) -> Void
        typealias GetCursorScaleFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> CGError
        typealias SetCursorScaleFn = @convention(c) (UInt32, Float) -> CGError
        typealias CoreCursorSetFn = @convention(c) (UInt32, Int32) -> CGError

        let mainConnectionID: MainConnectionFn
        let registerCursorWithImages: RegisterCursorWithImagesFn
        let setRegisteredCursor: SetRegisteredCursorFn
        let copyRegisteredCursorImages: CopyRegisteredCursorImagesFn
        let getRegisteredCursorDataSize: GetRegisteredCursorDataSizeFn
        let removeRegisteredCursor: RemoveRegisteredCursorFn?
        let setSystemDefinedCursor: SetSystemDefinedCursorFn?
        let setDockCursorOverride: SetDockCursorOverrideFn?
        let getCursorScale: GetCursorScaleFn?
        let setCursorScale: SetCursorScaleFn?
        let coreCursorSet: CoreCursorSetFn?

        static let shared: CGSAPI? = {
            guard let cg = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY) else {
                return nil
            }
            let asv = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)

            func sym<T>(_ handle: UnsafeMutableRawPointer?, _ name: String) -> T? {
                guard let handle, let ptr = dlsym(handle, name) else { return nil }
                return unsafeBitCast(ptr, to: T.self)
            }

            guard let mainConn: MainConnectionFn = sym(cg, "CGSMainConnectionID"),
                  let register: RegisterCursorWithImagesFn = sym(cg, "CGSRegisterCursorWithImages"),
                  let setReg: SetRegisteredCursorFn = sym(cg, "CGSSetRegisteredCursor"),
                  let copyReg: CopyRegisteredCursorImagesFn = sym(cg, "CGSCopyRegisteredCursorImages"),
                  let getSize: GetRegisteredCursorDataSizeFn = sym(cg, "CGSGetRegisteredCursorDataSize") else {
                return nil
            }

            return CGSAPI(
                mainConnectionID: mainConn,
                registerCursorWithImages: register,
                setRegisteredCursor: setReg,
                copyRegisteredCursorImages: copyReg,
                getRegisteredCursorDataSize: getSize,
                removeRegisteredCursor: sym(cg, "CGSRemoveRegisteredCursor"),
                setSystemDefinedCursor: sym(cg, "CGSSetSystemDefinedCursor"),
                setDockCursorOverride: sym(cg, "CGSSetDockCursorOverride"),
                getCursorScale: sym(cg, "CGSGetCursorScale"),
                setCursorScale: sym(cg, "CGSSetCursorScale"),
                coreCursorSet: sym(asv, "CoreCursorSet")
            )
        }()
    }

    private(set) var isApplied = false
    private var savedCursors: [SavedCursor] = []
    private var terminationObserver: NSObjectProtocol?

    private static var arrowIdentifiers: [String] {
        var ids = ["com.apple.coregraphics.Arrow", "com.apple.cursor.0"]
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26 {
            ids.append("com.apple.coregraphics.ArrowS")
        }
        return ids
    }

    private static let pointingHandIdentifiers = [
        "com.apple.cursor.13",
        "com.apple.coregraphics.PointingHand"
    ]

    deinit {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    @discardableResult
    func applyBibata() -> Bool {
        if isApplied { return true }
        guard let api = CGSAPI.shared else { return false }
        let arrowImages = BibataCursorAsset.arrowCGImages
        guard !arrowImages.isEmpty else { return false }

        let cid = api.mainConnectionID()
        guard cid != 0 else { return false }

        let arrowIDs = Self.arrowIdentifiers
        let handIDs = BibataCursorAsset.pointingHandCGImages.isEmpty ? [] : Self.pointingHandIdentifiers
        let allIDs = arrowIDs + handIDs

        // Capture prior registrations before modifying anything.
        savedCursors = allIDs.map { capture(identifier: $0, cid: cid, api: api) }

        var primaryOK = false
        for id in arrowIDs {
            let ok = register(
                identifier: id,
                images: arrowImages,
                size: BibataCursorAsset.arrowSize,
                hotSpot: BibataCursorAsset.arrowHotSpot,
                frameCount: 1,
                frameDuration: 1.0,
                cid: cid,
                api: api
            )
            if id == "com.apple.coregraphics.Arrow" {
                primaryOK = ok
            }
        }

        if primaryOK {
            let handImages = BibataCursorAsset.pointingHandCGImages
            for id in handIDs {
                _ = register(
                    identifier: id,
                    images: handImages,
                    size: BibataCursorAsset.pointingHandSize,
                    hotSpot: BibataCursorAsset.pointingHandHotSpot,
                    frameCount: 1,
                    frameDuration: 1.0,
                    cid: cid,
                    api: api
                )
            }
            finalizeRefresh(cid: cid, api: api, dockOverride: true)
            isApplied = true
            ensureTerminationCleanup()
            return true
        } else {
            savedCursors.removeAll()
            return false
        }
    }

    func restore() {
        guard isApplied else { return }
        isApplied = false
        guard let api = CGSAPI.shared else {
            savedCursors.removeAll()
            return
        }
        let cid = api.mainConnectionID()
        guard cid != 0 else {
            savedCursors.removeAll()
            return
        }

        for saved in savedCursors {
            if saved.existed, !saved.images.isEmpty {
                _ = register(
                    identifier: saved.identifier,
                    images: saved.images,
                    size: saved.size,
                    hotSpot: saved.hotSpot,
                    frameCount: max(1, saved.frameCount),
                    frameDuration: saved.frameDuration,
                    cid: cid,
                    api: api
                )
            } else {
                saved.identifier.withCString { cstr in
                    _ = api.removeRegisteredCursor?(cid, UnsafeMutablePointer(mutating: cstr), false)
                }
            }
        }

        // Re-bind built-in CoreCursors that were not custom-registered prior to SkyDive.
        if savedCursors.first(where: { $0.identifier == "com.apple.cursor.0" })?.existed == false {
            _ = api.coreCursorSet?(cid, 0)
        }
        if savedCursors.first(where: { $0.identifier == "com.apple.cursor.13" })?.existed == false {
            _ = api.coreCursorSet?(cid, 13)
        }

        finalizeRefresh(cid: cid, api: api, dockOverride: false)
        savedCursors.removeAll()
    }

    private func ensureTerminationCleanup() {
        guard terminationObserver == nil else { return }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.restore()
            }
        }
    }

    private func capture(identifier: String, cid: UInt32, api: CGSAPI) -> SavedCursor {
        var dataSize: Int = 0
        let sizeErr = identifier.withCString { cstr in
            api.getRegisteredCursorDataSize(cid, UnsafeMutablePointer(mutating: cstr), &dataSize)
        }
        guard sizeErr == .success, dataSize > 0 else {
            return SavedCursor(identifier: identifier, existed: false, size: .zero, hotSpot: .zero, frameCount: 1, frameDuration: 0, images: [])
        }

        var size = CGSize.zero
        var hot = CGPoint.zero
        var frames: UInt = 1
        var duration: CGFloat = 0
        var rawArray: Unmanaged<CFArray>?
        let copyErr = identifier.withCString { cstr in
            api.copyRegisteredCursorImages(cid, UnsafeMutablePointer(mutating: cstr), &size, &hot, &frames, &duration, &rawArray)
        }
        guard copyErr == .success, let cfArray = rawArray?.takeRetainedValue() else {
            return SavedCursor(identifier: identifier, existed: false, size: .zero, hotSpot: .zero, frameCount: 1, frameDuration: 0, images: [])
        }

        let count = CFArrayGetCount(cfArray)
        var images: [CGImage] = []
        images.reserveCapacity(count)
        for i in 0..<count {
            if let ptr = CFArrayGetValueAtIndex(cfArray, i) {
                let img = Unmanaged<CGImage>.fromOpaque(ptr).takeUnretainedValue()
                images.append(img)
            }
        }
        return SavedCursor(
            identifier: identifier,
            existed: !images.isEmpty,
            size: size,
            hotSpot: hot,
            frameCount: max(1, frames),
            frameDuration: duration,
            images: images
        )
    }

    private func register(
        identifier: String,
        images: [CGImage],
        size: CGSize,
        hotSpot: CGPoint,
        frameCount: UInt,
        frameDuration: CGFloat,
        cid: UInt32,
        api: CGSAPI
    ) -> Bool {
        let cfArray = images as CFArray
        var seed: Int32 = 0
        let err = identifier.withCString { cstr in
            let mutable = UnsafeMutablePointer(mutating: cstr)
            let regErr = api.registerCursorWithImages(
                cid, mutable, true, true, size, hotSpot, frameCount, frameDuration, cfArray, &seed
            )
            if regErr == .success {
                var activateSeed: Int32 = 0
                _ = api.setRegisteredCursor(cid, mutable, &activateSeed)
            }
            return regErr
        }
        return err == .success
    }

    private func finalizeRefresh(cid: UInt32, api: CGSAPI, dockOverride: Bool) {
        api.setDockCursorOverride?(cid, dockOverride)
        if let getScale = api.getCursorScale, let setScale = api.setCursorScale {
            var current: Float = 1.0
            if getScale(cid, &current) == .success, current >= 0.5, current <= 16.0 {
                _ = setScale(cid, current + 0.05)
                _ = setScale(cid, current)
            }
        }
        _ = api.setSystemDefinedCursor?(cid, 0)
    }
}
