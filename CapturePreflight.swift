import AppKit
import CoreGraphics
import ScreenCaptureKit

@main
struct CapturePreflight {
    @MainActor
    static func main() async throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + 40) {
            FileHandle.standardError.write(Data("The capture environment timed out.\n".utf8))
            exit(124)
        }
        _ = NSApplication.shared
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.setDispatchQueue(.main)
        descriptor.name = "Cap Chrome Secondary"
        descriptor.maxPixelsWide = 1920
        descriptor.maxPixelsHigh = 1080
        descriptor.sizeInMillimeters = CGSize(width: 600, height: 340)
        descriptor.productID = 4312
        descriptor.vendorID = 0x3456
        descriptor.serialNum = 11986
        guard let secondary = CGVirtualDisplay(descriptor: descriptor) else {
            FileHandle.standardError.write(Data("Virtual display creation failed.\n".utf8))
            exit(2)
        }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: 1920, height: 1080, refreshRate: 60)]
        guard secondary.apply(settings) else { exit(3) }
        defer { withExtendedLifetime(secondary) {} }
        let id = secondary.displayID
        let main = CGMainDisplayID()
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success, let config {
            let mirror = CGConfigureDisplayMirrorOfDisplay(config, id, kCGNullDirectDisplay)
            let origin = CGConfigureDisplayOrigin(config, id, Int32(CGDisplayBounds(main).maxX), 0)
            let result = CGCompleteDisplayConfiguration(config, .forSession)
            print("Display arrangement mirror=\(mirror.rawValue) origin=\(origin.rawValue) commit=\(result.rawValue)")
        }
        print("Primary display \(main) \(CGDisplayBounds(main))")
        print("Secondary display \(id) \(CGDisplayBounds(id)) mirror=\(CGDisplayIsInMirrorSet(id))")
        print("Screen recording preflight \(CGPreflightScreenCaptureAccess())")
        fflush(stdout)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        print("ScreenCaptureKit displays \(content.displays.map { $0.displayID })")
        guard content.displays.contains(where: { $0.displayID == main }),
              content.displays.contains(where: { $0.displayID == id }), main != id,
              CGDisplayIsInMirrorSet(id) == 0 else { exit(4) }
    }
}
