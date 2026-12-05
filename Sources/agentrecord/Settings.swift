import Foundation

/// Simple saved defaults for every recording. Flags still win for one recording.
/// Stored as a flat JSON object of strings; only values that differ from the default are kept.
enum Settings {
    struct Key {
        let name: String
        let defaultValue: String
        let meaning: String
    }

    static let keys: [Key] = [
        Key(name: "folder", defaultValue: "~/Downloads", meaning: "where recordings are saved"),
        Key(name: "quality", defaultValue: "native", meaning: "video size: native (every screen pixel, sharpest), 720p, 1080p, 1440p or 4k"),
        Key(name: "fps", defaultValue: "30", meaning: "frames per second, 1 to 120 (60 for smooth scrolling)"),
        Key(name: "codec", defaultValue: "h264", meaning: "h264 plays everywhere, hevc makes smaller files"),
        Key(name: "cursor", defaultValue: "big", meaning: "mouse pointer: big (large and smooth), normal or off"),
        Key(name: "clicks", defaultValue: "on", meaning: "show mouse clicks as a ring"),
        Key(name: "audio", defaultValue: "off", meaning: "record system sound"),
        Key(name: "mic", defaultValue: "off", meaning: "record the microphone as a second track (macOS 15+)"),
        Key(name: "menubar", defaultValue: "on", meaning: "red dot with the running time in the menu bar"),
    ]

    static let file: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("agentrecord/settings.json")
    }()

    static func stored() -> [String: String] {
        guard let data = try? Data(contentsOf: file),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj.compactMapValues { "\($0)" }
    }

    /// The value in effect for a key: the saved one if it is still valid, else the default.
    static func value(_ name: String) -> String {
        guard let key = keys.first(where: { $0.name == name }) else { return "" }
        if let v = stored()[name], let ok = try? normalize(name, v) { return ok }
        return key.defaultValue
    }

    static func bool(_ name: String) -> Bool { value(name) == "on" }

    /// Checks a value with the same rules as the matching flag and returns its saved form.
    static func normalize(_ name: String, _ raw: String) throws -> String {
        let v = raw.trimmingCharacters(in: .whitespaces)
        switch name {
        case "folder":
            guard !v.isEmpty else { throw CLIError("folder needs a path, e.g. ~/Downloads") }
            let expanded = (v as NSString).expandingTildeInPath
            let abs = URL(fileURLWithPath: expanded, relativeTo: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)).standardizedFileURL.path
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: abs, isDirectory: &isDir), !isDir.boolValue {
                throw CLIError("\(abs) is a file, not a folder")
            }
            return (abs as NSString).abbreviatingWithTildeInPath
        case "quality": return try RecordOptions.checkQuality(v)
        case "fps":
            guard let d = Double(v) else { throw CLIError("fps must be 1 to 120") }
            return String(try RecordOptions.checkFPS(d))
        case "codec": return try RecordOptions.checkCodec(v)
        case "cursor": return try RecordOptions.checkCursor(v)
        case "clicks", "audio", "mic", "menubar":
            switch v.lowercased() {
            case "on", "true", "yes", "1": return "on"
            case "off", "false", "no", "0": return "off"
            default: throw CLIError("\(name) must be on or off")
            }
        default:
            throw CLIError("no setting '\(name)'. Settings: \(keys.map { $0.name }.joined(separator: ", "))")
        }
    }

    /// Check and store one value (the default is stored as "nothing").
    static func set(_ name: String, _ raw: String) throws {
        guard let k = keys.first(where: { $0.name == name }) else { _ = try normalize(name, ""); return }
        let v = try normalize(name, raw)
        var s = stored()
        s[name] = v == k.defaultValue ? nil : v
        try save(s)
    }

    /// "1080p · 30 fps · H.264 · Downloads"
    static func summary() -> String {
        let folder = URL(fileURLWithPath: (value("folder") as NSString).expandingTildeInPath).lastPathComponent
        return "\(value("quality")) · \(value("fps")) fps · \(value("codec") == "hevc" ? "HEVC" : "H.264") · \(folder)"
    }

    static func save(_ values: [String: String]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: values, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: file, options: .atomic)
    }

    static func printAll() {
        let width = keys.map { $0.name.count }.max()! + 2
        let vwidth = keys.map { value($0.name).count }.max()! + 2
        print("agentrecord settings (flags override them for one recording)\n")
        for k in keys {
            let v = value(k.name)
            let changed = v != k.defaultValue ? "  (default \(k.defaultValue))" : ""
            print("  " + k.name.padding(toLength: width, withPad: " ", startingAt: 0)
                  + v.padding(toLength: vwidth, withPad: " ", startingAt: 0) + k.meaning + changed)
        }
        print("""

        change one:   agentrecord settings quality 720p
        back to defaults:  agentrecord settings reset   (or: agentrecord settings reset fps)
        """)
    }

    /// `agentrecord settings [key value | reset [key] | --json]`
    static func command(_ args: [String]) -> Never {
        do {
            switch args.count {
            case 0:
                printAll()
            case 1 where args[0] == "--json":
                var out: [String: String] = [:]
                for k in keys { out[k.name] = value(k.name) }
                printJSON(out)
            case 1 where args[0] == "reset":
                try? FileManager.default.removeItem(at: file)
                print("all settings are back to their defaults\n")
                printAll()
            case 2 where args[0] == "reset":
                let name = args[1].lowercased()
                guard let k = keys.first(where: { $0.name == name }) else { _ = try normalize(name, ""); exit(1) }
                var s = stored()
                s[name] = nil
                try save(s)
                print("\(name) is back to \(k.defaultValue)")
            case 1:
                let name = args[0].lowercased()
                guard let k = keys.first(where: { $0.name == name }) else { _ = try normalize(name, ""); exit(1) }
                print("\(name) = \(value(name))   \(k.meaning)")
            case 2:
                let name = args[0].lowercased()
                guard let k = keys.first(where: { $0.name == name }) else { _ = try normalize(name, ""); exit(1) }
                let v = try normalize(name, args[1])
                var s = stored()
                s[name] = v == k.defaultValue ? nil : v
                try save(s)
                print("\(name) = \(v)   \(k.meaning)")
            default:
                throw CLIError("usage: agentrecord settings [KEY VALUE | reset [KEY]]")
            }
        } catch {
            fail("\(error)")
        }
        exit(0)
    }
}

/// File names that say what a recording is: `onboarding-flow-demo-dec5-0750.mp4`.
enum Naming {
    /// Lowercase ASCII words joined with "-", at most `max` characters, cut at a word boundary.
    static func slug(_ text: String, max: Int = 40) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        let words = folded.lowercased().unicodeScalars
            .split { !(("a"..."z").contains($0) || ("0"..."9").contains($0)) }
            .map { String(String.UnicodeScalarView($0)) }
        var out = ""
        for w in words {
            let next = out.isEmpty ? w : out + "-" + w
            if next.count > max {
                if out.isEmpty { out = String(w.prefix(max)) }
                break
            }
            out = next
        }
        return out
    }

    static func words(_ text: String) -> [String] {
        slug(text, max: 400).split(separator: "-").map(String.init)
    }

    /// `dec5-0750`
    static func stamp(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM"
        let month = f.string(from: date).lowercased()
        f.dateFormat = "d-HHmm"
        return month + f.string(from: date)
    }

    private static let vendorWords: Set<String> = ["google", "microsoft", "adobe", "apple", "app"]
    private static let fillerWords: Set<String> = [
        "a", "an", "the", "and", "or", "of", "to", "in", "on", "for", "with", "at", "by", "from", "is",
        "my", "your", "new", "tab", "untitled", "window", "home", "page", "profile", "personal",
    ]

    /// Short app name for file names: "Google Chrome" -> "chrome", "WhatsApp" -> "whatsapp".
    static func appWords(_ name: String) -> [String] {
        let w = words(name)
        let kept = w.filter { !vendorWords.contains($0) }
        return Array((kept.isEmpty ? w : kept).prefix(2))
    }

    /// App plus the first meaningful words of the window title: "safari-pricing".
    static func windowHint(app: String, title: String) -> String {
        let a = appWords(app)
        let skip = Set(words(app)).union(fillerWords)
        var seen = Set<String>()
        let t = words(title).filter { !skip.contains($0) && seen.insert($0).inserted }
        return (a + t.prefix(4)).joined(separator: "-")
    }
}
