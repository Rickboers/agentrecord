import Foundation
import AppKit
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// `agentrecord shot`: one still of the same targets `record` takes, named like the videos.
func shotCommand(_ args: [String]) async -> Never {
    let o: RecordOptions
    do { o = try RecordOptions.parse(args, shot: true) } catch { fail("\(error)") }
    guard CGPreflightScreenCaptureAccess() else { fail("no Screen Recording permission. Run `agentrecord doctor`.") }
    do {
        let early = try o.explicitOutputURL()
        let target = try await Targets.resolve(o)
        var opts = o
        opts.format = o.shotFormat
        let url = try early ?? opts.automaticOutputURL(hint: target.nameHint)
        let format = url.pathExtension.lowercased() == "png" ? "png" : "jpg"
        let size = Targets.outputSize(native: target.nativeSize, o)

        let c = SCStreamConfiguration()
        c.width = size.0
        c.height = size.1
        c.showsCursor = o.cursor == "normal"
        c.scalesToFit = true
        c.preservesAspectRatio = true
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.colorSpaceName = CGColorSpace.sRGB
        c.captureResolution = .best
        if let r = target.sourceRect { c.sourceRect = r }

        var image: CGImage
        do {
            image = try await SCScreenshotManager.captureImage(contentFilter: target.filter, configuration: c)
        } catch {
            let hint = target.onScreen ? "" : " (that window is on another Space or minimized; macOS only captures it while it is on screen)"
            throw CLIError("the screenshot failed: \(error.localizedDescription)\(hint)")
        }
        // The always-on menu bar icon stays out of display shots (macOS 26+ can't exclude it).
        if let link = MenuBarLink.read(), let area = target.screenArea,
           let m = Targets.mask(icon: link.frame, area: area, width: image.width, height: image.height) {
            image = paintOut(image, m) ?? image
        }

        if o.cursor == "big" {
            var area = target.cursorArea
            if area == nil, let id = target.windowID,
               let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
               let b = info[kCGWindowBounds as String] {
                area = CGRect(dictionaryRepresentation: b as! CFDictionary)
            }
            if let area { image = CursorPainter.paintNow(image, area: area) ?? image }
        }

        // Retina shots paste at their real size (144 dpi), like macOS screenshots.
        let dpi = 72 * target.pointScale * CGFloat(image.width) / max(1, target.nativeSize.width)
        guard let data = encode(image, format: format, dpi: dpi) else { throw CLIError("couldn't encode the image") }
        try data.write(to: url, options: .withoutOverwriting)
        var copied = false
        if o.copy {
            let png = format == "png" ? data : encode(image, format: "png", dpi: dpi)
            copied = copyToClipboard(file: url, png: png)
        }
        let kb = Int((Double(data.count) / 1024).rounded())
        let sizeText = "\(image.width)x\(image.height)"
        Shots.append(ShotRecord(output: url.path, size: sizeText, fileKB: kb, at: Sessions.now()))
        printJSON(["output": url.path, "size": sizeText, "fileKB": kb, "target": target.description, "copied": copied])
        exit(0)
    } catch {
        fail("\(error)")
    }
}

/// PNG, or JPEG at 90%.
func encode(_ image: CGImage, format: String, dpi: CGFloat = 72) -> Data? {
    let data = NSMutableData()
    let type = (format == "png" ? UTType.png : UTType.jpeg).identifier as CFString
    guard let dest = CGImageDestinationCreateWithData(data, type, 1, nil) else { return nil }
    var props: [CFString: Any] = [kCGImagePropertyDPIWidth: dpi, kCGImagePropertyDPIHeight: dpi]
    if format != "png" { props[kCGImageDestinationLossyCompressionQuality] = 0.9 }
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    return CGImageDestinationFinalize(dest) ? data as Data : nil
}

/// Fill the box with the menu bar pixel just right of it, row by row (same as the video paint-out).
func paintOut(_ image: CGImage, _ m: (x0: Int, x1: Int, y0: Int, y1: Int)) -> CGImage? {
    let w = image.width, h = image.height
    let src = m.x1 < w ? m.x1 : m.x0 - 1
    guard src >= 0 else { return nil }
    guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
          let base = ctx.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    let stride = ctx.bytesPerRow / 4
    for row in m.y0..<min(m.y1, h) {   // bitmap memory starts at the top row
        let line = base + row * stride
        let v = line[src]
        for col in m.x0..<min(m.x1, w) { line[col] = v }
    }
    return ctx.makeImage()
}

/// Put a file on the clipboard so it pastes as the file (Finder, Slack, Messages, WhatsApp);
/// with `png`, apps that take pictures get the image itself.
@discardableResult
func copyToClipboard(file: URL, png: Data? = nil) -> Bool {
    let pb = NSPasteboard.general
    pb.clearContents()
    let item = NSPasteboardItem()
    item.setString(file.absoluteString, forType: .fileURL)
    if let png { item.setData(png, forType: .png) }
    return pb.writeObjects([item])
}
