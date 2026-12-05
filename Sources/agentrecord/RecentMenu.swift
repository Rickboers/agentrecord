import AppKit
import AVFoundation
import ImageIO
import Quartz

// The Recent section of the menu bar item: rows with a thumbnail that open Quick Look on click, and a
// submenu on hover with a big preview and the file actions.

extension RecentFile {
    var cacheKey: String { url.path + "|\(bytes)" }

    /// A downscaled picture of the file: a frame about a second into a video, or the image itself.
    /// Slow (disk and decoding): call it off the main thread.
    static func frame(_ f: RecentFile, maxPixels: Int) -> CGImage? {
        if f.isVideo {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: f.url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxPixels, height: maxPixels)
            var cg: CGImage?
            let done = DispatchSemaphore(value: 0)
            let t = CMTime(seconds: min(1, max(0, (f.seconds ?? 0) / 2)), preferredTimescale: 600)
            gen.generateCGImageAsynchronously(for: t) { img, _, _ in cg = img; done.signal() }
            _ = done.wait(timeout: .now() + 3)
            return cg
        }
        guard let src = CGImageSourceCreateWithURL(f.url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary)
    }

    /// Name of the app the file opens in by default ("Preview", "QuickTime Player").
    var defaultAppName: String? {
        NSWorkspace.shared.urlForApplication(toOpen: url).map { $0.deletingPathExtension().lastPathComponent }
    }
}

private func aspectFit(_ size: NSSize, in box: NSRect) -> NSRect {
    guard size.width > 0, size.height > 0 else { return box }
    let s = min(box.width / size.width, box.height / size.height)
    let w = size.width * s, h = size.height * s
    return NSRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
}

private func glyph(_ name: String, _ size: CGFloat, _ color: NSColor, weight: NSFont.Weight = .regular) -> NSImage? {
    NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color])))
}

private func drawCentered(_ img: NSImage?, in r: NSRect) {
    guard let img else { return }
    let s = img.size
    img.draw(in: NSRect(x: r.midX - s.width / 2, y: r.midY - s.height / 2, width: s.width, height: s.height),
             from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
}

/// A round dark badge with a play triangle, so videos read as videos.
private func drawPlayBadge(center: NSPoint, diameter d: CGFloat) {
    NSColor.black.withAlphaComponent(0.55).setFill()
    NSBezierPath(ovalIn: NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)).fill()
    drawCentered(glyph("play.fill", d * 0.42, .white, weight: .bold),
                 in: NSRect(x: center.x - d / 2 + d * 0.05, y: center.y - d / 2, width: d, height: d))
}

private func drawPicture(_ img: NSImage, in box: NSRect, radius: CGFloat) -> NSRect {
    let r = aspectFit(img.size, in: box)
    NSGraphicsContext.saveGraphicsState()
    let path = NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius)
    path.addClip()
    img.draw(in: r, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    NSGraphicsContext.restoreGraphicsState()
    NSColor.separatorColor.setStroke()
    path.lineWidth = 0.5
    path.stroke()
    return r
}

/// A menu item view that runs `onClick` when clicked, after closing the whole menu.
class MenuClickView: NSView {
    var onClick: (() -> Void)?
    var isHighlighted: Bool { enclosingMenuItem?.isHighlighted ?? false }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        guard let onClick else { return }
        var top = enclosingMenuItem?.menu
        while let parent = top?.supermenu { top = parent }
        top?.cancelTracking()
        DispatchQueue.main.async(execute: onClick)
    }
}

/// One Recent row: thumbnail, name, length or size and age, and a chevron for the submenu.
final class RecentRowView: MenuClickView {
    static let height: CGFloat = 50
    private let file: RecentFile
    private let thumb: NSImage?

    init(file: RecentFile, thumb: NSImage?) {
        self.file = file
        self.thumb = thumb
        super.init(frame: NSRect(x: 0, y: 0, width: 340, height: Self.height))
        autoresizingMask = [.width]
        toolTip = file.url.path
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel("\(file.shortName), \(file.detail), \(file.age). Opens in Quick Look")
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let hi = isHighlighted
        if hi {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        let col = NSRect(x: 14, y: 5, width: 64, height: 40)
        if let thumb {
            let r = drawPicture(thumb, in: col, radius: 4)
            if file.isVideo { drawPlayBadge(center: NSPoint(x: r.minX + 10, y: r.maxY - 10), diameter: 15) }
        } else {
            drawCentered(glyph(file.isVideo ? "film" : "photo", 18, hi ? .selectedMenuItemTextColor : .secondaryLabelColor), in: col)
        }
        let x = col.maxX + 10, w = max(10, bounds.width - x - 30)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingTail
        (file.shortName as NSString).draw(in: NSRect(x: x, y: 8, width: w, height: 17), withAttributes: [
            .font: NSFont.menuFont(ofSize: 13), .paragraphStyle: para,
            .foregroundColor: hi ? NSColor.selectedMenuItemTextColor : NSColor.labelColor,
        ])
        ("\(file.detail) · \(file.age)" as NSString).draw(in: NSRect(x: x, y: 27, width: w, height: 15), withAttributes: [
            .font: NSFont.menuFont(ofSize: 11), .paragraphStyle: para,
            .foregroundColor: hi ? NSColor.selectedMenuItemTextColor.withAlphaComponent(0.8) : NSColor.secondaryLabelColor,
        ])
        drawCentered(glyph("chevron.right", 11, hi ? .selectedMenuItemTextColor : .tertiaryLabelColor, weight: .semibold),
                     in: NSRect(x: bounds.maxX - 30, y: 0, width: 16, height: bounds.height))
    }
}

/// The big picture at the top of a Recent submenu. Click it to open Quick Look.
final class PreviewItemView: MenuClickView {
    static let box = NSSize(width: 280, height: 175)
    private let isVideo: Bool
    var image: NSImage? { didSet { needsDisplay = true } }

    init(isVideo: Bool, image: NSImage?) {
        self.isVideo = isVideo
        self.image = image
        super.init(frame: NSRect(x: 0, y: 0, width: Self.box.width + 28, height: Self.box.height + 14))
        autoresizingMask = [.width]
        toolTip = "Click to open in Quick Look"
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        setAccessibilityLabel("Preview. Opens in Quick Look")
    }
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: (bounds.width - Self.box.width) / 2, y: 7, width: Self.box.width, height: Self.box.height)
        guard let image else {
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
            drawCentered(glyph(isVideo ? "film" : "photo", 28, .tertiaryLabelColor), in: box)
            return
        }
        let r = drawPicture(image, in: box, radius: 6)
        if isVideo { drawPlayBadge(center: NSPoint(x: r.midX, y: r.midY), diameter: 44) }
        if isHighlighted {
            NSColor.selectedContentBackgroundColor.setStroke()
            let ring = NSBezierPath(roundedRect: r.insetBy(dx: -1.5, dy: -1.5), xRadius: 7.5, yRadius: 7.5)
            ring.lineWidth = 3
            ring.stroke()
        }
    }
}

// MARK: Quick Look

/// Shows files in the Quick Look panel (the space-bar preview), with the arrow keys moving through them.
/// The app delegate answers the panel's "who controls you?" question by subclassing QuickLookHost.
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLook()
    private(set) var items: [URL] = []
    private var start = 0
    /// Give focus back to the app the user was in when the panel closes.
    var hideAppOnClose = true

    var panel: QLPreviewPanel? { QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil }
    var isControlling: Bool { (panel?.dataSource as AnyObject?) === self }

    func show(_ urls: [URL], start: Int, activate: Bool = true) {
        let urls = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        items = urls
        self.start = max(0, min(start, urls.count - 1))
        if activate {
            if NSApp.isHidden { NSApp.unhide(nil) }
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
            if !isControlling { panel.updateController() }
        } else {
            // Shown without taking focus from the app in front (for the self-test).
            panel.hidesOnDeactivate = false
            panel.orderFrontRegardless()
            panel.makeKey()
            panel.updateController()
        }
        if isControlling {   // already open: just show the new list
            panel.reloadData()
            panel.currentPreviewItemIndex = self.start
        }
    }

    func step(_ by: Int) {
        guard let panel, !items.isEmpty else { return }
        panel.currentPreviewItemIndex = max(0, min(items.count - 1, panel.currentPreviewItemIndex + by))
    }

    func close() { panel?.close() }

    // Controller hand-off, called through QuickLookHost.
    func begin(_ panel: QLPreviewPanel) {
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        panel.currentPreviewItemIndex = start
    }

    func end(_ panel: QLPreviewPanel) {
        panel.dataSource = nil
        panel.delegate = nil
        items = []
    }

    // Data source
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        items.indices.contains(index) ? items[index] as NSURL : nil
    }

    // Delegate: arrows move through the files, space closes like Esc.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard let event, event.type == .keyDown else { return false }
        switch event.keyCode {
        case 123, 126: step(-1); return true   // left, up
        case 124, 125: step(1); return true    // right, down
        case 49: panel.close(); return true    // space
        default: return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard hideAppOnClose else { return }
        DispatchQueue.main.async {
            // Focus goes back to the app the user was in, unless another agentrecord window is open.
            let other = NSApp.windows.contains { $0.isVisible && $0.canBecomeKey && !($0 is QLPreviewPanel) }
            if !other, NSApp.isActive { NSApp.hide(nil) }
        }
    }
}

/// Base for app delegates: hands control of the Quick Look panel to QuickLook.shared.
class QuickLookHost: NSObject {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { !QuickLook.shared.items.isEmpty }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { QuickLook.shared.begin(panel) }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { QuickLook.shared.end(panel) }
}

/// `agentrecord menubar --preview-latest [--activate]`: opens Quick Look on the newest recent file the
/// way the menu does, checks it, steps to the next file, closes it and prints what happened as JSON.
/// Without --activate it doesn't take focus from the app in front.
final class QuickLookSelfTest: QuickLookHost, NSApplicationDelegate {
    private let activate: Bool
    init(activate: Bool) { self.activate = activate }

    static func command(_ args: [String]) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let me = QuickLookSelfTest(activate: args.contains("--activate"))
        app.delegate = me
        withExtendedLifetime(me) { app.run() }
        exit(0)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        let files = RecentFile.load()
        guard let newest = files.first else { printJSON(["ok": false, "error": "no recent files"]); exit(1) }
        let ql = QuickLook.shared
        ql.hideAppOnClose = activate
        ql.show(files.map(\.url), start: 0, activate: activate)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            let panel = ql.panel
            var report: [String: Any] = [
                "file": newest.url.path,
                "visible": panel?.isVisible ?? false,
                "controller": ql.isControlling,
                "items": panel?.dataSource?.numberOfPreviewItems(in: panel) ?? 0,
                "index": panel?.currentPreviewItemIndex ?? -1,
                "showing": (panel?.currentPreviewItem as? URL)?.path ?? "",
            ]
            ql.step(1)
            report["indexAfterRightArrow"] = panel?.currentPreviewItemIndex ?? -1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { ql.close() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                report["closed"] = !(panel?.isVisible ?? false)
                report["ok"] = (report["visible"] as? Bool ?? false) && ql.isControlling == false
                    && (report["controller"] as? Bool ?? false) && (report["closed"] as? Bool ?? false)
                printJSON(report)
                exit((report["ok"] as? Bool ?? false) ? 0 : 1)
            }
        }
    }
}
