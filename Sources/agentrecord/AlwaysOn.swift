import AppKit
import AVFoundation
import ImageIO

/// One finished recording or screenshot in the Recent list.
struct RecentFile {
    let url: URL
    let isVideo: Bool
    let seconds: Double?
    let bytes: Int64
    let date: Date

    /// "menubar test" from menubar-test-dec5-1502-2.mp4
    var shortName: String {
        var base = url.deletingPathExtension().lastPathComponent
        if let r = base.range(of: #"-[a-z]{3}\d{1,2}-\d{4}(-\d+)?$"#, options: .regularExpression) {
            base.removeSubrange(r)
        }
        let name = base.replacingOccurrences(of: "-", with: " ")
        return name.count > 34 ? String(name.prefix(33)) + "…" : name
    }

    /// "0:05" for videos, "1.2 MB" for images
    var detail: String {
        if isVideo, let s = seconds {
            let t = Int(s.rounded())
            return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t / 60) % 60, t % 60)
                             : String(format: "%d:%02d", t / 60, t % 60)
        }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    var age: String {
        let s = Int(Date().timeIntervalSince(date))
        switch s {
        case ..<60: return "now"
        case ..<3600: return "\(s / 60)m ago"
        case ..<86_400: return "\(s / 3600)h ago"
        case ..<172_800: return "yesterday"
        default: return "\(s / 86_400)d ago"
        }
    }
}

extension RecentFile {
    /// Finished recordings and screenshots whose files still exist, newest first.
    static func load(sessions: [SessionState] = Sessions.all(), limit: Int = 8) -> [RecentFile] {
        let fm = FileManager.default
        let iso = ISO8601DateFormatter()
        var files: [RecentFile] = []
        for s in sessions where s.state == "done" && !s.output.isEmpty {
            guard let a = try? fm.attributesOfItem(atPath: s.output) else { continue }
            let date = s.endedAt.flatMap { iso.date(from: $0) } ?? (a[.modificationDate] as? Date) ?? .distantPast
            files.append(RecentFile(url: URL(fileURLWithPath: s.output), isVideo: true, seconds: s.seconds,
                                    bytes: (a[.size] as? NSNumber)?.int64Value ?? 0, date: date))
        }
        for r in Shots.all() {
            guard let a = try? fm.attributesOfItem(atPath: r.output) else { continue }
            files.append(RecentFile(url: URL(fileURLWithPath: r.output), isVideo: false, seconds: nil,
                                    bytes: (a[.size] as? NSNumber)?.int64Value ?? 0,
                                    date: iso.date(from: r.at) ?? (a[.modificationDate] as? Date) ?? .distantPast))
        }
        var seen = Set<String>()
        return Array(files.sorted { $0.date > $1.date }.filter { seen.insert($0.url.path).inserted }.prefix(limit))
    }

    /// `agentrecord recent [N] [--json]`
    static func command(_ args: [String]) -> Never {
        let n = args.compactMap { Int($0) }.first ?? 8
        let list = load(limit: n)
        if args.contains("--json") {
            let iso = ISO8601DateFormatter()
            printJSON(list.map { f -> [String: Any] in
                var o: [String: Any] = ["output": f.url.path, "kind": f.isVideo ? "video" : "screenshot",
                                        "bytes": f.bytes, "at": iso.string(from: f.date)]
                if let s = f.seconds { o["seconds"] = NSDecimalNumber(string: String(format: "%.2f", s)) }
                return o
            })
        } else if list.isEmpty {
            print("no recordings or screenshots yet")
        } else {
            for f in list { print("\(f.age.padding(toLength: 10, withPad: " ", startingAt: 0)) \(f.detail.padding(toLength: 9, withPad: " ", startingAt: 0)) \(f.url.path)") }
        }
        exit(0)
    }
}

/// The always-on menu bar item: a record glyph when idle, a red dot and the time while anything records,
/// and a menu to record, take a screenshot and copy recent files. Cheap: it sleeps until the
/// sessions folder or the shots list changes, and ticks once a second only while recording.
final class AlwaysOn: QuickLookHost, NSApplicationDelegate, NSMenuDelegate {
    static let label = "app.rickai.agentrecord"

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let scanQueue = DispatchQueue(label: "agentrecord.menubar.scan", qos: .utility)
    private var watchers: [DispatchSourceFileSystemObject] = []
    private var scanPending = false
    private var thumbCache: [String: NSImage] = [:]      // scanQueue only

    // Main thread state.
    private var active: [SessionState] = []
    private var recent: [RecentFile] = []
    private var thumbs: [String: NSImage] = [:]
    /// Big submenu previews: made while the menu is open, at most one per recent file, dropped when it closes.
    private var previews: [String: NSImage] = [:]
    private var previewViews: [String: PreviewItemView] = [:]
    private var previewRound = 0
    private let previewQueue = DispatchQueue(label: "agentrecord.menubar.previews", qos: .userInitiated)
    private var tick: Timer?
    private var flashText: String?
    private var flashWork: DispatchWorkItem?
    private var busy: String?                            // "Starting…", "Saving…", "Taking screenshot…"
    private var lastError: String?
    private var statusLine: NSMenuItem?
    private var lastLink: MenuBarLink?
    private var signalSources: [DispatchSourceSignal] = []
    /// Screen Recording permission as a fresh process sees it (this one may keep an old answer).
    private var permitted = true

    // MARK: command

    static func command(_ args: [String]) -> Never {
        if args.contains("--preview-latest") { QuickLookSelfTest.command(args) }
        if args.contains("--install") { install(); exit(0) }
        if args.contains("--uninstall") { uninstall(); exit(0) }
        if let other = MenuBarLink.read() {
            print("the agentrecord menu bar item is already running (pid \(other.pid))")
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let me = AlwaysOn()
        app.delegate = me
        withExtendedLifetime(me) { app.run() }
        exit(0)
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        if let b = item.button {
            b.imagePosition = .imageLeft
            b.toolTip = "agentrecord"
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        render()
        for dir in [Sessions.dir, Sessions.base] { watch(dir) }
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            NotificationCenter.default.addObserver(forName: name, object: item.button?.window, queue: .main) { [weak self] _ in
                self?.publishFrame()
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.publishFrame() }
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }
        scan()
        checkPermission()
    }

    private func checkPermission() {
        run(["doctor", "--no-prompt"]) { [weak self] code, _ in
            guard let self else { return }
            if self.permitted != (code == 0) { self.permitted = code == 0; self.render() }
        }
    }

    func menuWillOpen(_ menu: NSMenu) { checkPermission() }

    func applicationWillTerminate(_ note: Notification) {
        if let l = MenuBarLink.readRaw(), l.pid == getpid() { try? FileManager.default.removeItem(at: MenuBarLink.file) }
        // Only the menu's own Quit is a real "stay off". When macOS quits us (for example
        // "Quit & Reopen" after you grant Screen Recording), exit non-zero so launchd brings us back.
        if !userQuit { exit(75) }
    }

    // MARK: watching

    private func watch(_ dir: URL) {
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in self?.scheduleScan() }
        src.setCancelHandler { close(fd) }
        src.resume()
        watchers.append(src)
    }

    private func scheduleScan() {
        guard !scanPending else { return }
        scanPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.scanPending = false
            self?.scan()
        }
    }

    private func scan() {
        scanQueue.async { [self] in
            let all = Sessions.all()
            let running = all.filter { !$0.isFinal }
            let newest = RecentFile.load(sessions: all, limit: 8)
            var keep: [String: NSImage] = [:]
            for f in newest {
                let key = f.cacheKey
                if let t = thumbCache[key] ?? Self.thumbnail(f) { keep[key] = t }
            }
            thumbCache = keep
            DispatchQueue.main.async {
                self.active = running
                self.recent = Array(newest)
                self.thumbs = keep
                if !running.isEmpty, self.busy == "Starting…" { self.busy = nil }
                if running.isEmpty, self.busy == "Saving…" { self.busy = nil }
                self.render()
            }
        }
    }

    /// For the list: fits 64 x 40 points, sharp on Retina. Cached by path and size.
    static func thumbnail(_ f: RecentFile) -> NSImage? {
        guard let cg = RecentFile.frame(f, maxPixels: 128) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width / 2, height: cg.height / 2))
    }

    /// For the submenu: fits 280 x 175 points.
    static func preview(_ f: RecentFile) -> NSImage? {
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        let px = Int(PreviewItemView.box.width * scale)
        guard let cg = RecentFile.frame(f, maxPixels: px) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale))
    }

    // MARK: the icon

    private var recordingSeconds: Int {
        let iso = ISO8601DateFormatter()
        let starts = active.compactMap { $0.recordingSince.flatMap { iso.date(from: $0) } }
        guard let first = starts.min() else { return 0 }
        return max(0, Int(Date().timeIntervalSince(first)))
    }

    private func clock(_ s: Int) -> String {
        s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60)
                  : String(format: "%d:%02d", s / 60, s % 60)
    }

    private func render() {
        guard let b = item.button else { return }
        if let text = flashText {
            b.image = symbol("checkmark.circle", "Done")
            b.attributedTitle = NSAttributedString(string: " " + text, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)])
        } else if !active.isEmpty {
            let saving = active.contains { $0.state == "finishing" }
            let title = NSMutableAttributedString(string: "● ", attributes: [
                .foregroundColor: saving ? NSColor.systemOrange : NSColor.systemRed,
                .font: NSFont.systemFont(ofSize: 11),
            ])
            title.append(NSAttributedString(string: saving ? "saving" : clock(recordingSeconds), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium),
            ]))
            b.image = nil
            b.attributedTitle = title
            b.toolTip = "agentrecord: recording " + active.map { $0.target.isEmpty ? "…" : $0.target }.joined(separator: ", ")
        } else {
            b.image = busy == nil ? Self.idleIcon : symbol("ellipsis.circle", "agentrecord")
            b.title = ""
            b.toolTip = lastError.map { "agentrecord: \($0)" } ?? "agentrecord: click for recent recordings and screenshots"
        }
        statusLine?.attributedTitle = statusText()
        let needTick = !active.isEmpty
        if needTick && tick == nil {
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.onTick() }
            RunLoop.main.add(t, forMode: .common)
            tick = t
        } else if !needTick, let t = tick {
            t.invalidate()
            tick = nil
        }
        publishFrame()
    }

    private func onTick() {
        // A recorder that died without saying so: let Sessions mark it.
        if active.contains(where: { !Sessions.alive($0.pid) }) { scan() }
        render()
    }

    /// A screen with a record dot in it: tells agentrecord apart from the round icons around it.
    /// Drawn as vectors, so it's crisp at any scale; a template, so it follows light and dark menu bars.
    static let idleIcon: NSImage = {
        let img = NSImage(size: NSSize(width: 20, height: 16), flipped: false) { _ in
            NSColor.black.set()
            let screen = NSBezierPath(roundedRect: NSRect(x: 1.25, y: 2.25, width: 17.5, height: 12.5), xRadius: 3, yRadius: 3)
            screen.lineWidth = 1.5
            screen.stroke()
            NSBezierPath(ovalIn: NSRect(x: 6.5, y: 5, width: 7, height: 7)).fill()   // the record dot
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "agentrecord"
        return img
    }()

    private func symbol(_ name: String, _ desc: String) -> NSImage? {
        let img = NSImage(systemSymbolName: name, accessibilityDescription: desc)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        img?.isTemplate = true
        return img
    }

    private func flash(_ text: String) {
        flashWork?.cancel()
        flashText = text
        render()
        let work = DispatchWorkItem { [weak self] in self?.flashText = nil; self?.render() }
        flashWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    /// Tell recorders and shots where the icon is (global points, top-left origin).
    private func publishFrame() {
        guard let w = item.button?.window, let main = NSScreen.screens.first else { return }
        let f = w.frame
        let l = MenuBarLink(pid: getpid(), x: f.minX, y: main.frame.height - f.maxY, w: f.width, h: f.height)
        if let last = lastLink, last.frame == l.frame, FileManager.default.fileExists(atPath: MenuBarLink.file.path) { return }
        lastLink = l
        l.write()
    }

    // MARK: the menu

    private func statusText() -> NSAttributedString {
        let text: String
        if !permitted {
            text = "Needs Screen Recording permission"
        } else if !active.isEmpty {
            let names = active.map { URL(fileURLWithPath: $0.output).lastPathComponent }.filter { !$0.isEmpty }
            text = "Recording \(clock(recordingSeconds))" + (names.isEmpty ? "" : " · " + names.joined(separator: ", "))
        } else if let busy {
            text = busy
        } else if let lastError {
            text = "⚠︎ " + lastError
        } else {
            text = "Ready · " + Settings.summary()
        }
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.menuFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        status.isEnabled = false
        status.attributedTitle = statusText()
        menu.addItem(status)
        statusLine = status

        if !permitted {
            menu.addItem(action("Allow Screen Recording…", #selector(allowPermission), symbol: "lock.open"))
        }
        if active.isEmpty {
            let rec = action("Record screen", #selector(recordScreen), symbol: "record.circle")
            rec.isEnabled = busy == nil
            menu.addItem(rec)
        } else {
            menu.addItem(action(active.count > 1 ? "Stop all recordings" : "Stop recording", #selector(stopRecording), symbol: "stop.circle"))
        }
        let shot = action("Take screenshot", #selector(takeScreenshot), symbol: "camera.viewfinder")
        shot.isEnabled = busy != "Taking screenshot…"
        menu.addItem(shot)

        menu.addItem(.separator())
        let header = NSMenuItem(title: "Recent", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if recent.isEmpty {
            let none = NSMenuItem(title: "Nothing yet", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for f in recent {
            // Click: Quick Look. Hover: a big preview and the file actions.
            let row = NSMenuItem(title: f.shortName, action: nil, keyEquivalent: "")
            let view = RecentRowView(file: f, thumb: thumbs[f.cacheKey])
            view.onClick = { [weak self] in self?.quickLook(f.url) }
            row.view = view
            row.submenu = fileMenu(f)
            menu.addItem(row)
        }
        if !recent.isEmpty {
            let hint = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            hint.attributedTitle = NSAttributedString(string: "Click to view, ← → for the others · hover for more", attributes: [
                .font: NSFont.menuFont(ofSize: 11), .foregroundColor: NSColor.tertiaryLabelColor,
            ])
            hint.isEnabled = false
            menu.addItem(hint)
            loadPreviews()
        }

        menu.addItem(.separator())
        let settings = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        settings.image = symbol("gearshape", "Settings")
        settings.submenu = settingsMenu()
        menu.addItem(settings)
        menu.addItem(action("Open recordings folder", #selector(openFolder), symbol: "folder"))
        menu.addItem(.separator())
        menu.addItem(action("Quit agentrecord", #selector(quit), symbol: nil))
    }

    func menuDidClose(_ menu: NSMenu) {
        statusLine = nil
        // The big previews are only for an open menu: let them go.
        previewRound += 1
        setRound(previewRound)
        previews = [:]
        previewViews = [:]
    }

    /// Makes the submenu previews in the background, newest first, filling them in as they arrive.
    private func loadPreviews() {
        previewRound += 1
        setRound(previewRound)
        let round = previewRound
        let todo = recent.filter { previews[$0.cacheKey] == nil }
        for f in todo {
            previewQueue.async { [weak self] in
                guard let self, self.isCurrent(round) else { return }
                let img = Self.preview(f)
                DispatchQueue.main.async {
                    guard round == self.previewRound, let img else { return }
                    self.previews[f.cacheKey] = img
                    self.previewViews[f.cacheKey]?.image = img
                }
            }
        }
    }

    /// Safe from any thread: a menu that closed meanwhile skips the rest of its previews.
    private func isCurrent(_ round: Int) -> Bool {
        roundLock.lock(); defer { roundLock.unlock() }
        return round == liveRound
    }
    private let roundLock = NSLock()
    private var liveRound = 0                             // previewRound, readable off the main thread
    private func setRound(_ r: Int) { roundLock.lock(); liveRound = r; roundLock.unlock() }

    private func quickLook(_ url: URL) {
        let urls = recent.map(\.url)
        QuickLook.shared.show(urls, start: urls.firstIndex(of: url) ?? 0)
    }

    private func action(_ title: String, _ sel: Selector, symbol name: String?) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        if let name { i.image = symbol(name, title) }
        return i
    }

    private func fileMenu(_ f: RecentFile) -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        let preview = NSMenuItem(title: "Preview", action: nil, keyEquivalent: "")
        let view = PreviewItemView(isVideo: f.isVideo, image: previews[f.cacheKey])
        view.onClick = { [weak self] in self?.quickLook(f.url) }
        preview.view = view
        previewViews[f.cacheKey] = view
        m.addItem(preview)
        m.addItem(.separator())
        let open = f.defaultAppName.map { "Open in \($0)" } ?? "Open"
        for (title, sel, sym) in [("Copy file", #selector(copyFile(_:)), "doc.on.doc"),
                                  ("Copy path", #selector(copyPath(_:)), "link"),
                                  (open, #selector(openFile(_:)), "arrow.up.forward.app"),
                                  ("Show in Finder", #selector(showInFinder(_:)), "folder"),
                                  ("Move to Trash", #selector(trashFile(_:)), "trash")] {
            let i = action(title, sel, symbol: sym)
            i.representedObject = f.url
            m.addItem(i)
        }
        return m
    }

    private func settingsMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        func header(_ t: String) {
            let h = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            h.isEnabled = false
            m.addItem(h)
        }
        func choice(_ title: String, _ key: String, _ value: String) {
            let i = NSMenuItem(title: title, action: #selector(setSetting(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = [key, value]
            i.state = Settings.value(key) == value ? .on : .off
            i.indentationLevel = 1
            m.addItem(i)
        }
        func toggle(_ title: String, _ key: String) {
            let on = Settings.bool(key)
            let i = NSMenuItem(title: title, action: #selector(setSetting(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = [key, on ? "off" : "on"]
            i.state = on ? .on : .off
            m.addItem(i)
        }
        header("Quality")
        for (t, v) in [("Native (sharpest)", "native"), ("4K", "4k"), ("1440p", "1440p"), ("1080p", "1080p"), ("720p", "720p")] { choice(t, "quality", v) }
        m.addItem(.separator())
        header("Frame rate")
        choice("30 fps", "fps", "30")
        choice("60 fps", "fps", "60")
        m.addItem(.separator())
        header("Codec")
        choice("H.264 (plays everywhere)", "codec", "h264")
        choice("HEVC (smaller files)", "codec", "hevc")
        m.addItem(.separator())
        toggle("System sound", "audio")
        toggle("Microphone", "mic")
        toggle("Show clicks", "clicks")
        m.addItem(.separator())
        header("Pointer")
        choice("Big and smooth", "cursor", "big")
        choice("Normal", "cursor", "normal")
        choice("Hidden", "cursor", "off")
        m.addItem(.separator())
        let folder = NSMenuItem(title: "Saving to " + (Settings.value("folder") as NSString).abbreviatingWithTildeInPath, action: nil, keyEquivalent: "")
        folder.isEnabled = false
        m.addItem(folder)
        m.addItem(action("Choose folder…", #selector(chooseFolder), symbol: nil))
        return m
    }

    // MARK: actions

    private var exe: String { Bundle.main.executablePath ?? CommandLine.arguments[0] }

    /// Runs `agentrecord <args>` off the main thread; calls back with its exit code and output.
    private func run(_ args: [String], done: @escaping (Int32, String) -> Void) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { proc in
            let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async { done(proc.terminationStatus, text) }
        }
        do { try p.run() } catch { done(1, "\(error)") }
    }

    private func failure(_ text: String) -> String {
        if let data = text.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let e = o["error"] as? String { return e }
        let line = text.split(separator: "\n").last.map(String.init) ?? text
        return line.replacingOccurrences(of: "agentrecord: ", with: "")
    }

    @objc private func recordScreen() {
        busy = "Starting…"
        lastError = nil
        render()
        run(["start"]) { [weak self] code, text in
            guard let self else { return }
            if self.busy == "Starting…" { self.busy = nil }
            if code != 0 { self.lastError = self.failure(text); self.flash("Couldn't start"); self.checkPermission() }
            self.scan()
        }
    }

    @objc private func stopRecording() {
        busy = "Saving…"
        render()
        run(["stop", "--all"]) { [weak self] code, text in
            guard let self else { return }
            self.busy = nil
            if code != 0 { self.lastError = self.failure(text); self.flash("Check the file") } else { self.flash("Saved") }
            self.scan()
        }
    }

    @objc private func takeScreenshot() {
        busy = "Taking screenshot…"
        lastError = nil
        render()
        // After the menu has faded out, so it isn't in the picture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.run(["shot"]) { code, text in
                guard let self else { return }
                self.busy = nil
                if code != 0 { self.lastError = self.failure(text); self.flash("Couldn't take it") } else { self.flash("Saved") }
                self.scan()
            }
        }
    }

    @objc private func copyFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        var png: Data? = nil
        let ext = url.pathExtension.lowercased()
        if ext == "png" { png = try? Data(contentsOf: url) }
        if ext == "jpg" || ext == "jpeg", let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let img = CGImageSourceCreateImageAtIndex(src, 0, nil) { png = encode(img, format: "png") }
        flash(copyToClipboard(file: url, png: png) ? "Copied" : "Couldn't copy")
    }

    @objc private func copyPath(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.path, forType: .string)
        flash("Path copied")
    }

    @objc private func showInFinder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    @objc private func openFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func trashFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            flash("In the Trash")
        } catch {
            lastError = "couldn't move \(url.lastPathComponent) to the Trash"
            flash("Couldn't")
        }
        scan()
    }

    @objc private func setSetting(_ sender: NSMenuItem) {
        guard let kv = sender.representedObject as? [String] else { return }
        do { try Settings.set(kv[0], kv[1]) } catch { lastError = "\(error)" }
        render()
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save here"
        panel.message = "Where should recordings and screenshots go?"
        panel.directoryURL = URL(fileURLWithPath: (Settings.value("folder") as NSString).expandingTildeInPath)
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            do { try Settings.set("folder", url.path) } catch { lastError = "\(error)" }
            render()
        }
    }

    @objc private func openFolder() {
        let url = URL(fileURLWithPath: (Settings.value("folder") as NSString).expandingTildeInPath)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    @objc private func allowPermission() {
        _ = CGRequestScreenCaptureAccess()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private var userQuit = false
    @objc private func quit() { userQuit = true; NSApp.terminate(nil) }

    /// Opening AgentRecord.app (Finder, Spotlight, or macOS's "Reopen") starts the menu bar item.
    static func openedAsApp() -> Never {
        if FileManager.default.fileExists(atPath: plistURL.path) {
            let domain = "gui/\(getuid())"
            launchctl(["bootstrap", domain, plistURL.path])   // fails harmlessly when already loaded
            launchctl(["kickstart", "\(domain)/\(label)"])     // no-op when already running
            exit(0)
        }
        command([])
    }

    // MARK: login item (LaunchAgent)

    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    @discardableResult
    static func launchctl(_ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    static func install() {
        let raw = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let exe = URL(fileURLWithPath: raw).resolvingSymlinksInPath().path
        if !exe.contains(".app/Contents/MacOS/") {
            print("note: \(exe) is not inside AgentRecord.app; install with ./install.sh so the Screen Recording permission sticks")
        }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [exe, "menubar"],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],   // back after a crash or a system quit, stays off after the menu's Quit
            "ThrottleInterval": 10,                   // a crash loop can't make the icon flicker
            "LimitLoadToSessionType": "Aqua",
            "ProcessType": "Interactive",
            "StandardErrorPath": Sessions.base.appendingPathComponent("menubar.log").path,
        ]
        do {
            try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: plistURL, options: .atomic)
        } catch {
            fail("couldn't write \(plistURL.path): \(error)")
        }
        let domain = "gui/\(getuid())"
        launchctl(["bootout", "\(domain)/\(label)"])
        var rc: Int32 = 1
        for _ in 0..<5 {   // bootout can take a moment to let go
            rc = launchctl(["bootstrap", domain, plistURL.path])
            if rc == 0 { break }
            usleep(400_000)
        }
        if rc != 0 { fail("launchctl bootstrap failed (\(rc)); try: launchctl bootstrap \(domain) \(plistURL.path)") }
        print("menu bar item installed: starts at login (\(plistURL.path))")
    }

    static func uninstall() {
        launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plistURL)
        print("menu bar item removed")
    }
}

extension MenuBarLink {
    /// The link file as written, without checking the process.
    static func readRaw() -> MenuBarLink? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(MenuBarLink.self, from: data)
    }
}
