import Foundation
import CoreGraphics

struct CLIError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

/// Everything `record` / `start` accept. Parsed by hand so the package has no dependencies.
struct RecordOptions {
    var display: String?            // index from `list` (1, 2...) or a CGDirectDisplayID
    var apps: [String] = []         // show only these apps' windows on the display
    var excludeApps: [String] = []  // hide these apps' windows on the display
    var windowID: UInt32?           // one window, by id from `list`
    var windowOf: String?           // one window of this app (largest, or matching --title)
    var title: String?
    var rect: CGRect?               // crop of the display, in points
    var quality = "native"          // native | 720p | 1080p | 1440p | 4k
    var size: (Int, Int)?           // exact output size, content letterboxed to fit
    var fps = 30
    var codec = "h264"              // h264 | hevc
    var bitrateMbps: Double?
    var cursor = "big"              // big (smooth, drawn after recording) | normal | off
    var clicks = true
    var audio = false               // system audio
    var mic = false                 // microphone (macOS 15+)
    var duration: Double?
    var output: String?
    var name: String?               // what the recording is about, used for the file name
    var folder = "~/Downloads"      // from settings; -o overrides
    var session: String?            // set by `start` for the background recorder
    var menubar = true
    var fragmentSeconds = 5.0       // movie fragment interval, keeps the file playable after a crash
    // Screenshots (`shot`) only.
    var isShot = false
    var format = "png"              // png | jpg
    var copy = false                // also put the image on the clipboard

    static let usage = """
    agentrecord: screen recorder for agents (ScreenCaptureKit, hardware H.264/HEVC)

    USAGE
      agentrecord start  [target] [options]   start recording in the background, print JSON, return
      agentrecord stop   [id|--all]           stop (latest by default), wait for the file, print JSON
      agentrecord status [--all]              running (and with --all, recent) recordings as JSON
      agentrecord wait   [id]                 block until a recording ends (use with --duration)
      agentrecord record [target] [options]   record in the foreground until Ctrl-C or --duration
      agentrecord shot   [target] [options]   take a screenshot (PNG), print JSON
      agentrecord recent [N] [--json]         the newest recordings and screenshots
      agentrecord menubar [--install|--uninstall]  the always-on menu bar item (recent files, record, shoot)
      agentrecord list   [--json]             displays, apps with windows, window ids
      agentrecord settings [KEY VALUE|reset]  show or change the defaults (folder, quality, fps...)
      agentrecord doctor                      check Screen Recording permission

    TARGET (default: the main display)
      --display N            display index from `list` (or display id)
      --app NAME             only this app's windows, on its display (repeat for more apps)
      --exclude-app NAME     whole display minus this app (repeatable)
      --window ID            one window by id (records it even when covered)
      --window-of NAME       one window of an app: the largest, or the one matching --title
      --title TEXT           window title contains TEXT (with --window-of)
      --rect X,Y,W,H         crop of the display, in points

    OPTIONS (defaults come from `agentrecord settings`)
      -n, --name TEXT        what the recording is about; the file becomes
                             <text>-<month><day>-<HHmm>.mp4 in the settings folder (~/Downloads),
                             e.g. onboarding-flow-demo-dec5-0750.mp4. Without it the name comes
                             from the app and window title, e.g. safari-pricing-dec5-0750.mp4
      -o, --output PATH      exact .mp4/.mov path (must not exist), or a folder for the automatic name
      -q, --quality Q        native (default, every screen pixel) | 720p | 1080p | 1440p | 4k  (never upscales)
      --size WxH             exact output size, content fitted with black bars
      --fps N                frames per second (60 for smooth scrolling)
      --codec C              h264 | hevc
      --bitrate MBPS         fixed video bitrate; by default the encoder keeps a constant high quality
      --duration SEC         stop by itself after SEC seconds
      --cursor STYLE         big (large, smooth pointer drawn in after recording), normal or off
      --no-cursor            same as --cursor off
      --clicks, --no-clicks  show mouse clicks (a ring; with a normal pointer macOS 15+)
      --audio, --no-audio    record system audio
      --mic, --no-mic        record the microphone as a second audio track (macOS 15+)
      --menubar, --no-menubar  menu bar indicator

    SCREENSHOTS (`shot` takes the same targets, plus)
      --format F             png | jpg
      -q, --quality Q        defaults to native for screenshots
      --copy                 also put the image on the clipboard
      --cursor STYLE         big, normal or off, as for recordings
    """

    static func parse(_ args: [String], shot: Bool = false) throws -> RecordOptions {
        var o = RecordOptions()
        o.applySettings()
        if shot { o.isShot = true; o.quality = "native" }
        var i = 0
        func value(_ flag: String) throws -> String {
            i += 1
            guard i < args.count else { throw CLIError("\(flag) needs a value") }
            return args[i]
        }
        func number(_ flag: String) throws -> Double {
            let v = try value(flag)
            guard let d = Double(v), d > 0 else { throw CLIError("\(flag): '\(v)' is not a positive number") }
            return d
        }
        while i < args.count {
            let a = args[i]
            switch a {
            case "--display": o.display = try value(a)
            case "--app": o.apps.append(try value(a))
            case "--exclude-app": o.excludeApps.append(try value(a))
            case "--window":
                let v = try value(a)
                guard let id = UInt32(v) else { throw CLIError("--window takes a window id from `agentrecord list`") }
                o.windowID = id
            case "--window-of": o.windowOf = try value(a)
            case "--title": o.title = try value(a)
            case "--rect":
                let parts = try value(a).split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard parts.count == 4, parts[2] > 0, parts[3] > 0 else { throw CLIError("--rect takes X,Y,W,H in points") }
                o.rect = CGRect(x: parts[0], y: parts[1], width: parts[2], height: parts[3])
            case "-q", "--quality": o.quality = try checkQuality(try value(a))
            case "--size":
                let parts = try value(a).lowercased().split(separator: "x").compactMap { Int($0) }
                guard parts.count == 2, parts[0] >= 64, parts[1] >= 64 else { throw CLIError("--size takes WxH, e.g. 1920x1080") }
                o.size = (parts[0] & ~1, parts[1] & ~1)
            case "--fps": o.fps = try checkFPS(try number(a))
            case "--codec": o.codec = try checkCodec(try value(a))
            case "--bitrate": o.bitrateMbps = try number(a)
            case "--duration": o.duration = try number(a)
            case "-o", "--output": o.output = try value(a)
            case "-n", "--name":
                let n = try value(a)
                guard !Naming.slug(n).isEmpty else { throw CLIError("--name needs letters or digits, e.g. --name \"onboarding flow demo\"") }
                o.name = n
            case "--no-cursor": o.cursor = "off"
            case "--cursor":
                // `--cursor` alone (the old flag) means a normal pointer.
                if i + 1 < args.count, let style = try? checkCursor(args[i + 1]) { o.cursor = style; i += 1 } else { o.cursor = "normal" }
            case "--big-cursor": o.cursor = "big"
            case "--clicks": o.clicks = true
            case "--no-clicks": o.clicks = false
            case "--audio": o.audio = true
            case "--no-audio": o.audio = false
            case "--mic": o.mic = true
            case "--no-mic": o.mic = false
            case "--menubar": o.menubar = true
            case "--no-menubar": o.menubar = false
            case "--session": o.session = try value(a)
            case "--format" where o.isShot:
                let f = try value(a).lowercased()
                guard ["png", "jpg", "jpeg"].contains(f) else { throw CLIError("--format must be png or jpg") }
                o.format = f == "jpeg" ? "jpg" : f
            case "--copy" where o.isShot: o.copy = true
            case "-h", "--help": print(usage); exit(0)
            default: throw CLIError("unknown option \(a) (see agentrecord --help)")
            }
            i += 1
        }
        let targets = [o.windowID != nil || o.windowOf != nil, !o.apps.isEmpty, !o.excludeApps.isEmpty].filter { $0 }.count
        if targets > 1 { throw CLIError("pick one of --window/--window-of, --app, --exclude-app") }
        if o.rect != nil && (o.windowID != nil || o.windowOf != nil) { throw CLIError("--rect works with display recordings only") }
        return o
    }

    mutating func applySettings() {
        folder = Settings.value("folder")
        quality = Settings.value("quality")
        fps = Int(Settings.value("fps")) ?? 30
        codec = Settings.value("codec")
        cursor = Settings.value("cursor")
        clicks = Settings.bool("clicks")
        audio = Settings.bool("audio")
        mic = Settings.bool("mic")
        menubar = Settings.bool("menubar")
    }

    static func checkQuality(_ v: String) throws -> String {
        let q = v.lowercased()
        guard ["720p", "1080p", "1440p", "4k", "2160p", "native"].contains(q) else {
            throw CLIError("quality must be one of 720p, 1080p, 1440p, 4k, native")
        }
        return q == "2160p" ? "4k" : q
    }

    static func checkCursor(_ v: String) throws -> String {
        switch v.lowercased() {
        case "big", "large", "smooth": return "big"
        case "normal", "on", "true", "yes", "1", "small": return "normal"
        case "off", "none", "hide", "false", "no", "0": return "off"
        default: throw CLIError("cursor must be big, normal or off")
        }
    }

    static func checkFPS(_ v: Double) throws -> Int {
        let f = Int(v)
        guard (1...120).contains(f) else { throw CLIError("fps must be 1 to 120") }
        return f
    }

    static func checkCodec(_ v: String) throws -> String {
        let c = v.lowercased()
        guard c == "h264" || c == "hevc" || c == "h265" else { throw CLIError("codec must be h264 or hevc") }
        return c == "h265" ? "hevc" : c
    }

    private static func absolute(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
            relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).absoluteURL
    }

    /// The exact file -o names, checked and with its folder made; nil when the name is automatic
    /// (no -o, or -o is a folder), since that needs the resolved target.
    func explicitOutputURL() throws -> URL? {
        guard let out = output else { return nil }
        var url = Self.absolute(out)
        var isDir: ObjCBool = false
        if out.hasSuffix("/") || (FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue) {
            return nil
        }
        let ext = url.pathExtension.lowercased()
        if isShot {
            if ext != "png" && ext != "jpg" && ext != "jpeg" { url.appendPathExtension(format) }
        } else if ext != "mp4" && ext != "mov" && ext != "m4v" { url.appendPathExtension("mp4") }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) { throw CLIError("\(url.path) already exists") }
        return url
    }

    /// The folder recordings go to: -o when it is a folder, else the settings folder.
    var outputFolder: URL {
        guard let out = output else { return Self.absolute(folder) }
        let url = Self.absolute(out)
        var isDir: ObjCBool = false
        if out.hasSuffix("/") || (FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue) {
            return url
        }
        return url.deletingLastPathComponent()
    }

    /// The image format a shot is saved in (from -o's extension, else --format).
    var shotFormat: String {
        guard let out = output else { return format }
        let ext = (out as NSString).pathExtension.lowercased()
        return ext == "jpg" || ext == "jpeg" ? "jpg" : ext == "png" ? "png" : format
    }

    /// `<name>-dec5-0750.mp4` (or .png for shots) in the output folder; -2, -3... when that file exists.
    func automaticOutputURL(hint: String) throws -> URL {
        let dir = outputFolder
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var base = Naming.slug(name ?? hint)
        if base.isEmpty { base = "recording" }
        base += "-" + Naming.stamp()
        let ext = isShot ? format : "mp4"
        var url = dir.appendingPathComponent(base + "." + ext)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base)-\(n).\(ext)")
            n += 1
        }
        return url
    }
}
