import Foundation
import ScreenCaptureKit
import CoreGraphics
import AppKit

/// What to capture, resolved against the live window list.
struct Target {
    let filter: SCContentFilter
    let description: String
    let isWindow: Bool
    /// Native pixel size of the captured area.
    let nativeSize: CGSize
    /// Crop of the display in points (display recordings only).
    let sourceRect: CGRect?
    /// The captured area in global points, top-left origin, when the menu bar can be in the picture
    /// (display recordings that don't use an --app include list). Used to paint over agentrecord's own dot.
    var screenArea: CGRect? = nil
    /// Words for the automatic file name, e.g. "safari-pricing" or "screen-safari".
    var nameHint: String = "recording"
    /// False for a window on another Space (found only in the full window list).
    var onScreen = true
    /// Pixels per point of the captured area (2 on Retina).
    var pointScale: CGFloat = 1
    /// What the video shows, for placing the drawn-in pointer: a display area (global points, top-left
    /// origin) or a window that may move.
    var cursorArea: CGRect? = nil
    var windowID: CGWindowID? = nil
}

enum Targets {
    static func content(onScreenOnly: Bool = true) async throws -> SCShareableContent {
        do {
            return try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly)
        } catch {
            throw CLIError("can't read the screen: \(error.localizedDescription). Run `agentrecord doctor`.")
        }
    }

    /// Normal, visible app windows (no menu bar items, no tiny helper windows).
    static func appWindows(_ content: SCShareableContent, onScreenOnly: Bool = true) -> [SCWindow] {
        content.windows.filter {
            $0.windowLayer == 0 && (!onScreenOnly || $0.isOnScreen) && $0.frame.width >= 40 && $0.frame.height >= 40
                && $0.owningApplication != nil
                && $0.owningApplication?.processID != getpid()
        }
    }

    static func display(_ sel: String?, _ content: SCShareableContent) throws -> SCDisplay {
        guard !content.displays.isEmpty else { throw CLIError("no displays found") }
        guard let sel else {
            return content.displays.first { $0.displayID == CGMainDisplayID() } ?? content.displays[0]
        }
        if let n = Int(sel) {
            let sorted = sortedDisplays(content)
            if n >= 1 && n <= sorted.count { return sorted[n - 1] }
            if let d = content.displays.first(where: { $0.displayID == UInt32(truncatingIfNeeded: n) }) { return d }
        }
        throw CLIError("no display '\(sel)'. See `agentrecord list`.")
    }

    static func sortedDisplays(_ content: SCShareableContent) -> [SCDisplay] {
        let main = CGMainDisplayID()
        return content.displays.sorted {
            if $0.displayID == main { return true }
            if $1.displayID == main { return false }
            return $0.frame.minX < $1.frame.minX
        }
    }

    /// Match an app by name or bundle id: exact first, then "contains".
    static func app(_ name: String, _ content: SCShareableContent, onScreenOnly: Bool = true) throws -> SCRunningApplication {
        // Window owners first: on some macOS versions content.applications leaves out apps that have windows.
        var seen = Set<pid_t>()
        let apps = (appWindows(content, onScreenOnly: onScreenOnly).compactMap { $0.owningApplication } + content.applications)
            .filter { $0.processID != getpid() && seen.insert($0.processID).inserted }
        // Names can carry invisible marks (WhatsApp starts with U+200E).
        func clean(_ s: String) -> String {
            String(String.UnicodeScalarView(s.unicodeScalars.filter { !$0.properties.isDefaultIgnorableCodePoint
                && $0.properties.generalCategory != .format })).lowercased()
        }
        let n = clean(name)
        if let a = apps.first(where: { clean($0.applicationName) == n || $0.bundleIdentifier.lowercased() == n }) {
            return a
        }
        let hits = apps.filter { clean($0.applicationName).contains(n) || $0.bundleIdentifier.lowercased().contains(n) }
        // Prefer the match that has visible windows.
        let withWindows = Set(appWindows(content, onScreenOnly: onScreenOnly).compactMap { $0.owningApplication?.processID })
        if let a = hits.first(where: { withWindows.contains($0.processID) }) ?? hits.first { return a }
        let visible = Set(appWindows(content).compactMap { $0.owningApplication?.applicationName })
        throw CLIError("no running app matches '\(name)' (apps with windows now: \(visible.sorted().joined(separator: ", ")))")
    }

    /// The on-screen window list can briefly miss apps (Space switches, app activation),
    /// so a lookup that fails is tried again with a fresh list. A window target that is on
    /// another Space is then looked up among all windows, since a single window is captured anyway.
    static func resolve(_ o: RecordOptions) async throws -> Target {
        var attempt = 0
        while true {
            do { return try resolveOnce(o, try await content()) } catch let e as CLIError {
                attempt += 1
                if attempt >= 3 {
                    guard o.windowID != nil || o.windowOf != nil else { throw e }
                    do { return try resolveOnce(o, try await content(onScreenOnly: false), onScreenOnly: false) } catch { throw e }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    static func resolveOnce(_ o: RecordOptions, _ content: SCShareableContent, onScreenOnly: Bool = true) throws -> Target {

        if o.windowID != nil || o.windowOf != nil {
            let window: SCWindow
            if let id = o.windowID {
                guard let w = content.windows.first(where: { $0.windowID == id }) else {
                    throw CLIError("no visible window with id \(id). See `agentrecord list`.")
                }
                window = w
            } else {
                let app = try app(o.windowOf!, content, onScreenOnly: onScreenOnly)
                var ws = appWindows(content, onScreenOnly: onScreenOnly).filter { $0.owningApplication?.processID == app.processID }
                if let t = o.title?.lowercased() {
                    ws = ws.filter { ($0.title ?? "").lowercased().contains(t) }
                }
                guard let w = ws.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) else {
                    throw CLIError("\(app.applicationName) has no visible window\(o.title.map { " with '\($0)' in the title" } ?? "")")
                }
                window = w
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let info = SCShareableContent.info(for: filter)
            let scale = CGFloat(info.pointPixelScale)
            let size = CGSize(width: info.contentRect.width * scale, height: info.contentRect.height * scale)
            let name = window.owningApplication?.applicationName ?? "window"
            let title = (window.title ?? "").isEmpty ? "" : " \"\(window.title!)\""
            var t = Target(filter: filter, description: "window \(window.windowID) of \(name)\(title)",
                           isWindow: true, nativeSize: size, sourceRect: nil)
            t.nameHint = Naming.windowHint(app: name, title: window.title ?? "")
            t.onScreen = window.isOnScreen
            t.windowID = window.windowID
            t.pointScale = scale
            return t
        }

        let d = try display(o.display, content)
        // agentrecord itself and the always-on menu bar app (its icon), where macOS lets us leave them out.
        let menubarPid = MenuBarLink.read()?.pid ?? -1
        let ownApp = content.applications.filter { $0.processID == getpid() || $0.processID == menubarPid }
        let filter: SCContentFilter
        let displayIndex = sortedDisplays(content).firstIndex(of: d).map { $0 + 1 } ?? 0
        var desc = "display \(displayIndex)"
        var hint: [String] = [displayIndex > 1 ? "screen\(displayIndex)" : "screen"]
        if !o.apps.isEmpty {
            let apps = try o.apps.map { try app($0, content) }
            filter = SCContentFilter(display: d, including: apps, exceptingWindows: [])
            desc += ", only " + apps.map { $0.applicationName }.joined(separator: " + ")
            hint = apps.flatMap { Naming.appWords($0.applicationName) }
        } else if !o.excludeApps.isEmpty {
            let apps = try o.excludeApps.map { try app($0, content) }
            filter = SCContentFilter(display: d, excludingApplications: apps + ownApp, exceptingWindows: [])
            desc += ", without " + apps.map { $0.applicationName }.joined(separator: " + ")
            hint += ["without"] + apps.flatMap { Naming.appWords($0.applicationName) }
        } else {
            // Leave agentrecord's own menu bar dot out of the picture.
            filter = ownApp.isEmpty
                ? SCContentFilter(display: d, excludingWindows: content.windows.filter { $0.owningApplication?.processID == getpid() })
                : SCContentFilter(display: d, excludingApplications: ownApp, exceptingWindows: [])
            desc += ", full screen"
            hint += frontAppWords()
        }
        let info = SCShareableContent.info(for: filter)
        let scale = CGFloat(info.pointPixelScale)
        var area = info.contentRect.size
        var source: CGRect? = nil
        if let r = o.rect {
            let bounds = CGRect(origin: .zero, size: info.contentRect.size)
            let clipped = r.intersection(bounds)
            guard !clipped.isNull, clipped.width >= 16, clipped.height >= 16 else {
                throw CLIError("--rect is outside the display (\(Int(bounds.width))x\(Int(bounds.height)) points)")
            }
            source = clipped
            area = clipped.size
            if hint.first?.hasPrefix("screen") == true { hint.insert("area", at: 1) } else { hint.append("area") }
            desc += ", area \(Int(clipped.minX)),\(Int(clipped.minY)) \(Int(clipped.width))x\(Int(clipped.height))"
        }
        var t = Target(filter: filter, description: desc, isWindow: false,
                       nativeSize: CGSize(width: area.width * scale, height: area.height * scale), sourceRect: source)
        t.nameHint = hint.joined(separator: "-")
        t.pointScale = scale
        let r = (source ?? CGRect(origin: .zero, size: info.contentRect.size)).offsetBy(dx: d.frame.minX, dy: d.frame.minY)
        t.cursorArea = r
        if o.apps.isEmpty { t.screenArea = r }
        return t
    }

    /// Output pixels that cover the menu bar icon at `icon` (global points) when `area` is captured
    /// into width x height (scaled to fit, centred). Even numbers, for 4:2:0 video.
    static func mask(icon r: CGRect, area: CGRect, width: Int, height: Int) -> (x0: Int, x1: Int, y0: Int, y1: Int)? {
        // A little room on each side; the frame is followed live, so the time growing is covered too.
        let pad = r.insetBy(dx: -3, dy: 0)
        let hit = pad.intersection(area)
        guard !hit.isNull, hit.width > 0 else { return nil }
        let s = min(CGFloat(width) / area.width, CGFloat(height) / area.height)
        let ox = (CGFloat(width) - area.width * s) / 2, oy = (CGFloat(height) - area.height * s) / 2
        let x0 = Int(((hit.minX - area.minX) * s + ox).rounded(.down)) & ~1
        let x1 = min(width, (Int(((hit.maxX - area.minX) * s + ox).rounded(.up)) + 1) & ~1)
        let y0 = Int(((hit.minY - area.minY) * s + oy).rounded(.down)) & ~1
        let y1 = min(height, (Int(((hit.maxY - area.minY) * s + oy).rounded(.up)) + 1) & ~1)
        return (x1 > x0 && y1 > y0) ? (x0, x1, y0, y1) : nil
    }

    /// The frontmost app other than agentrecord, for names like "screen-safari".
    static func frontAppWords() -> [String] {
        // Only real apps: not loginwindow (lock screen), the Dock or other background helpers.
        guard let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              app.activationPolicy == .regular, app.bundleIdentifier != "com.apple.loginwindow",
              let name = app.localizedName else { return [] }
        return Naming.appWords(name)
    }

    /// Output size: fit the preset (short side 720/1080/1440/2160) without upscaling, even numbers.
    static func outputSize(native: CGSize, _ o: RecordOptions) -> (Int, Int) {
        if let s = o.size { return s }
        let even = { (v: CGFloat) -> Int in max(2, Int(v.rounded()) & ~1) }
        let box: (CGFloat, CGFloat)?
        switch o.quality {
        case "720p": box = (1280, 720)
        case "1080p": box = (1920, 1080)
        case "1440p": box = (2560, 1440)
        case "4k": box = (3840, 2160)
        default: box = nil
        }
        guard let (long, short) = box else { return (even(native.width), even(native.height)) }
        let nLong = max(native.width, native.height), nShort = min(native.width, native.height)
        let scale = min(1, long / nLong, short / nShort)
        return (even(native.width * scale), even(native.height * scale))
    }

    static func defaultBitrate(width: Int, height: Int, fps: Int, codec: String) -> Double {
        // ~0.2 bits per pixel per frame for H.264 screen content; HEVC needs ~40% less.
        var bps = Double(width * height) * Double(fps) * 0.2
        if fps > 30 { bps *= 0.75 }
        if codec == "hevc" { bps *= 0.6 }
        return max(4_000_000, min(bps, 120_000_000))
    }

    // MARK: list

    static func list(json: Bool) async throws {
        let content = try await content()
        let displays = sortedDisplays(content)
        let windows = appWindows(content)
        var appsByPid: [pid_t: (SCRunningApplication, Int)] = [:]
        for w in windows {
            guard let a = w.owningApplication else { continue }
            appsByPid[a.processID] = (a, (appsByPid[a.processID]?.1 ?? 0) + 1)
        }
        let apps = appsByPid.values.sorted { $0.0.applicationName.lowercased() < $1.0.applicationName.lowercased() }

        func pixelSize(_ d: SCDisplay) -> (Int, Int) {
            if let mode = CGDisplayCopyDisplayMode(d.displayID) { return (mode.pixelWidth, mode.pixelHeight) }
            return (d.width, d.height)
        }

        if json {
            var out: [String: Any] = [:]
            out["displays"] = displays.enumerated().map { (i, d) -> [String: Any] in
                let (pw, ph) = pixelSize(d)
                return ["index": i + 1, "id": d.displayID, "points": "\(d.width)x\(d.height)",
                        "pixels": "\(pw)x\(ph)", "main": d.displayID == CGMainDisplayID()]
            }
            out["apps"] = apps.map { ["name": $0.0.applicationName, "bundleId": $0.0.bundleIdentifier,
                                      "pid": $0.0.processID, "windows": $0.1] as [String: Any] }
            out["windows"] = windows.map { w -> [String: Any] in
                ["id": w.windowID, "app": w.owningApplication?.applicationName ?? "", "title": w.title ?? "",
                 "size": "\(Int(w.frame.width))x\(Int(w.frame.height))", "active": w.isActive]
            }
            printJSON(out)
            return
        }
        print("DISPLAYS")
        for (i, d) in displays.enumerated() {
            let (pw, ph) = pixelSize(d)
            print("  \(i + 1)  \(d.width)x\(d.height) points, \(pw)x\(ph) pixels\(d.displayID == CGMainDisplayID() ? "  (main)" : "")  id \(d.displayID)")
        }
        print("\nAPPS WITH WINDOWS  (use with --app or --window-of)")
        for (a, n) in apps {
            print("  \(a.applicationName)  [\(a.bundleIdentifier)]  \(n) window\(n == 1 ? "" : "s")")
        }
        print("\nWINDOWS  (use with --window)")
        for w in windows {
            let t = (w.title ?? "").isEmpty ? "" : "  \"\(w.title!.prefix(60))\""
            print("  \(w.windowID)  \(w.owningApplication?.applicationName ?? "?")\(t)  \(Int(w.frame.width))x\(Int(w.frame.height))")
        }
    }
}

func printJSON(_ obj: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
       let s = String(data: data, encoding: .utf8) {
        print(s)
    }
}
