import AppKit
import CoreImage
import CoreMedia
import Foundation
import ScreenCaptureKit

private func rectValues(_ rect: CGRect) -> [Double] {
    [rect.minX, rect.minY, rect.width, rect.height]
}

private func attachmentRect(_ value: Any?) -> [Double]? {
    guard let dictionary = value as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return nil }
    return rectValues(rect)
}

private enum ProbeError: Error {
    case usage
    case targetUnavailable
    case noCompleteFrame
    case couldNotSaveImage
}

private final class FrameSink: NSObject, SCStreamOutput, @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var captured: CMSampleBuffer?

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachment = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                  as? [[SCStreamFrameInfo: Any]])?.first,
              let status = attachment[.status] as? Int,
              SCFrameStatus(rawValue: status) == .complete,
              sample.imageBuffer != nil else { return }
        lock.withLock {
            guard captured == nil else { return }
            captured = sample
            ready.signal()
        }
    }

    func firstFrame() async -> CMSampleBuffer? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                if self.ready.wait(timeout: .now() + 10) == .success {
                    continuation.resume(returning: self.lock.withLock { self.captured })
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

private func rasterMarkers(_ buffer: CVPixelBuffer) -> [String: [Int]] {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)?.assumingMemoryBound(to: UInt8.self),
          let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)?.assumingMemoryBound(to: UInt8.self) else { return [:] }
    let width = CVPixelBufferGetWidth(buffer)
    let height = CVPixelBufferGetHeight(buffer)
    let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
    let uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
    let columns = Array(stride(from: (width * 3 / 10) & ~1, to: width * 7 / 10, by: 8))
    var cyan: [Int] = []
    var magenta: [Int] = []
    var cross: [Int] = []
    for row in 0..<height {
        var cyanCount = 0
        var magentaCount = 0
        var crossCount = 0
        for col in columns {
            let luma = Int(y[row * yStride + col])
            let offset = (row / 2) * uvStride + col
            let cb = Int(uv[offset])
            let cr = Int(uv[offset + 1])
            if luma > 125 && cb > 135 && cr < 85 { cyanCount += 1 }
            if luma < 150 && cb > 142 && cr > 177 { magentaCount += 1 }
            if luma > 140 && cb < 85 && cr > 122 { crossCount += 1 }
        }
        if cyanCount > columns.count / 2 { cyan.append(row) }
        if magentaCount > columns.count / 2 { magenta.append(row) }
        if crossCount >= 3 && (height / 4 ..< height * 3 / 4).contains(row) { cross.append(row) }
    }
    var result: [String: [Int]] = [:]
    for (label, rows) in [("cyan", cyan), ("magenta", magenta), ("target", cross)] {
        if let first = rows.first, let last = rows.last { result[label] = [first, last] }
    }
    return result
}

@main
struct ChromeCaptureProbe {
    @MainActor
    static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 5, let chrome = Int32(args[1]), let secondary = UInt32(args[2]) else {
            throw ProbeError.usage
        }
        let label = args[3]
        let output = URL(fileURLWithPath: args[4], isDirectory: true)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == secondary }) else {
            throw ProbeError.targetUnavailable
        }
        let owned = content.windows.filter { $0.owningApplication?.processID == chrome }
        let titled = owned.filter { $0.title?.contains("Cap #4312") == true && $0.windowLayer == 0 }
        let overlapping = titled.filter { $0.frame.intersects(CGDisplayBounds(secondary)) }
        guard overlapping.count == 1, let window = overlapping.first,
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, window.windowID) as? [[String: Any]],
              let dict = rows.first?[kCGWindowBounds as String] as? NSDictionary,
              let windowBounds = CGRect(dictionaryRepresentation: dict as CFDictionary) else {
            let descriptions = owned.map { [$0.windowID, $0.windowLayer, $0.title ?? "", $0.frame] as [Any] }
            print("Chrome windows \(descriptions)")
            throw ProbeError.targetUnavailable
        }
        let origin = CGDisplayBounds(secondary).origin
        let picker = windowBounds.offsetBy(dx: -origin.x, dy: -origin.y)
        let displayScale = CGFloat(CGDisplayPixelsWide(secondary)) / CGDisplayBounds(secondary).width
        let width = Int((picker.width * displayScale).rounded(.down)) & ~1
        let height = Int((picker.height * displayScale).rounded(.down)) & ~1
        let focusRect = CGRect(x: 0, y: 0, width: CGFloat(width) / displayScale, height: CGFloat(height) / displayScale)
        let regionRect = focusRect.offsetBy(dx: picker.minX, dy: picker.minY)
        let focus = SCContentFilter(desktopIndependentWindow: window)
        let region = SCContentFilter(display: display, excludingWindows: [])
        let included = SCContentFilter(display: display, including: [window])
        print("GEOMETRY " + (try json([
            "case": label, "display": secondary, "id": window.windowID,
            "window": rectValues(windowBounds), "sckWindow": rectValues(window.frame),
            "picker": rectValues(picker), "displayScale": displayScale,
            "cursorOriginFromCapMath": [picker.minX, picker.minY],
            "chromeWindows": owned.map { ["id": $0.windowID, "layer": $0.windowLayer,
                "title": $0.title ?? "", "frame": rectValues($0.frame)] }
        ])))
        let variants: [(String, SCContentFilter, CGRect)] = [
            ("region", region, regionRect), ("focus", focus, focusRect),
            ("focus-no-children", focus, focusRect), ("focus-no-shadow", focus, focusRect),
            ("focus-no-global-clip", focus, focusRect), ("focus-no-fit", focus, focusRect),
            ("focus-shifted", focus, focusRect.offsetBy(dx: 0, dy: max(picker.minY, 0))),
            ("display-included", included, regionRect),
            ("display-included-no-children", included, regionRect),
        ]
        for (mode, filter, rect) in variants {
            let cfg = SCStreamConfiguration()
            cfg.width = width
            cfg.height = height
            cfg.sourceRect = rect
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            cfg.colorSpaceName = CGColorSpace.sRGB
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.queueDepth = 5
            cfg.showsCursor = false
            cfg.capturesAudio = false
            if mode.hasPrefix("focus") {
                cfg.scalesToFit = mode != "focus-no-fit"
                cfg.preservesAspectRatio = true
                cfg.captureResolution = .best
            }
            if mode.hasSuffix("no-children") { cfg.includeChildWindows = false }
            if mode == "focus-no-shadow" { cfg.ignoreShadowsSingleWindow = true }
            if mode == "focus-no-global-clip" { cfg.ignoreGlobalClipSingleWindow = true }
            let sink = FrameSink()
            let stream = SCStream(filter: filter, configuration: cfg, delegate: nil)
            try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: DispatchQueue(label: "cap.focus.probe"))
            try await stream.startCapture()
            let frame = await sink.firstFrame()
            try await stream.stopCapture()
            guard let frame, let image = frame.imageBuffer,
                  let attachments = (CMSampleBufferGetSampleAttachmentsArray(frame, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]])?.first else { throw ProbeError.noCompleteFrame }
            let filtered = CIImage(cvPixelBuffer: image)
            let context = CIContext()
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw ProbeError.couldNotSaveImage }
            try context.writePNGRepresentation(of: filtered, to: output.appendingPathComponent("\(label)-\(mode).png"), format: .RGBA8, colorSpace: space)
            var record: [String: Any] = [
                "case": label, "mode": mode, "sourceRect": rectValues(rect),
                "filterContentRect": rectValues(filter.contentRect), "filterPointPixelScale": filter.pointPixelScale,
                "sizePx": [CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)],
                "includeChildWindows": cfg.includeChildWindows,
                "markerRowsPx": rasterMarkers(image)
            ]
            record["contentRect"] = attachmentRect(attachments[.contentRect])
            record["screenRect"] = attachmentRect(attachments[.screenRect])
            record["contentScale"] = attachments[.contentScale] as? NSNumber
            record["scaleFactor"] = attachments[.scaleFactor] as? NSNumber
            print("FRAME " + (try json(record)))
        }
    }

    static func json(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }
}
