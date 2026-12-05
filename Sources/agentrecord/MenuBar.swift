import AppKit

/// A red dot and the running time in the menu bar while a recording runs.
/// Its menu says what is being recorded and has a Stop button. Gone when the recording ends.
final class MenuBarIndicator: NSObject {
    private var item: NSStatusItem?
    private var timer: Timer?
    private let elapsed: () -> Double
    private let onStop: () -> Void
    private var targetText: String
    private var fileName: String
    private let settingsText: String
    private var folder: URL
    private var fileItem: NSMenuItem?
    private var timeItem: NSMenuItem?
    private var stopping = false
    /// Called with the dot's frame on screen (global points, top-left origin) whenever it may have moved.
    var onFrame: ((CGRect) -> Void)?

    init(target: String, file: String, settings: String, folder: URL, elapsed: @escaping () -> Double, onStop: @escaping () -> Void) {
        self.targetText = target
        self.fileName = file
        self.settingsText = settings
        self.folder = folder
        self.elapsed = elapsed
        self.onStop = onStop
        super.init()
    }

    func show() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        let header = NSMenuItem(title: "agentrecord: recording", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        let t = NSMenuItem(title: targetText, action: nil, keyEquivalent: "")
        t.isEnabled = false
        menu.addItem(t)
        let f = NSMenuItem(title: fileName.isEmpty ? "naming the file…" : fileName, action: nil, keyEquivalent: "")
        f.isEnabled = false
        menu.addItem(f)
        fileItem = f
        let s = NSMenuItem(title: "Settings: " + settingsText, action: nil, keyEquivalent: "")
        s.isEnabled = false
        menu.addItem(s)
        let time = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        time.isEnabled = false
        menu.addItem(time)
        timeItem = time
        menu.addItem(.separator())
        let open = NSMenuItem(title: "Open recordings folder", action: #selector(openFolder), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        let stop = NSMenuItem(title: "Stop recording", action: #selector(stopClicked), keyEquivalent: "")
        stop.target = self
        menu.addItem(stop)
        item.menu = menu
        self.item = item
        update()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.update() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func update() {
        let s = Int(elapsed())
        let text = s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
        let title = NSMutableAttributedString(string: "● ", attributes: [
            .foregroundColor: stopping ? NSColor.systemOrange : NSColor.systemRed,
            .font: NSFont.systemFont(ofSize: 11),
        ])
        title.append(NSAttributedString(string: stopping ? "saving" : text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
        ]))
        item?.button?.attributedTitle = title
        item?.button?.toolTip = "agentrecord is recording \(targetText)"
        timeItem?.title = "Recorded \(text)"
        reportFrame()
    }

    func reportFrame() {
        guard let onFrame, let w = item?.button?.window, let main = NSScreen.screens.first else { return }
        let f = w.frame   // Cocoa coordinates, bottom-left origin of the main screen
        onFrame(CGRect(x: f.minX, y: main.frame.height - f.maxY, width: f.width, height: f.height))
    }

    @objc private func openFolder() {
        NSWorkspace.shared.open(folder)
    }

    /// The file name is picked once the target is known.
    func setFile(_ url: URL) {
        fileName = url.lastPathComponent
        folder = url.deletingLastPathComponent()
        fileItem?.title = fileName
    }

    @objc private func stopClicked() {
        markStopping()
        onStop()
    }

    /// Shown before capture starts (so the capture can leave it out); filled in once the target is known.
    func setTarget(_ text: String) {
        targetText = text
        if let menu = item?.menu, menu.items.count > 1 { menu.items[1].title = text }
        update()
    }

    func markStopping() {
        stopping = true
        update()
    }

    func remove() {
        timer?.invalidate()
        if let item { NSStatusBar.system.removeStatusItem(item) }
        item = nil
    }
}
