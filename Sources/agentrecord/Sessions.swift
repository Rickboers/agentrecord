import Foundation
import CoreGraphics

/// One recording, as a JSON file the background recorder keeps up to date.
struct SessionState: Codable {
    var id: String
    var pid: Int32
    var state: String               // starting | recording | finishing | done | failed
    var output: String
    var target: String = ""
    var size: String = ""
    var fps: Int = 0
    var codec: String = ""
    var bitrateMbps: Double = 0
    var startedAt: String
    var recordingSince: String?
    var endedAt: String?
    var seconds: Double?
    var frames: Int64?
    var repeatedFrames: Int64?
    var droppedFrames: Int64?
    var gaps: Int?
    var restarts: Int?
    var fileMB: Double?
    var peakMemoryMB: Double?
    var cursor: String?             // big | normal | off
    var quality: Double?            // constant-quality level, when not a fixed bitrate
    var note: String?               // e.g. switched to HEVC for a very large screen
    var renderSeconds: Double?      // time spent drawing in the big pointer
    var renderError: String?        // the render failed; the file is the recording without the big pointer
    var error: String?
    var log: String

    var isFinal: Bool { state == "done" || state == "failed" }
}

enum Sessions {
    /// ~/Library/Application Support/agentrecord
    static let base: URL = {
        let b = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("agentrecord", isDirectory: true)
        try? FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
        return b
    }()

    static let dir: URL = {
        let d = base.appendingPathComponent("sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    static func file(_ id: String) -> URL { dir.appendingPathComponent("\(id).json") }
    static func logFile(_ id: String) -> URL { dir.appendingPathComponent("\(id).log") }

    static func newID() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let chars = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return f.string(from: Date()) + "-" + String((0..<4).map { _ in chars.randomElement()! })
    }

    static func now() -> String { ISO8601DateFormatter().string(from: Date()) }

    static func write(_ s: SessionState) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(s) else { return }
        let tmp = dir.appendingPathComponent(".\(s.id).tmp")
        // write + rename: readers never see a half-written file
        if (try? data.write(to: tmp)) == nil || rename(tmp.path, file(s.id).path) != 0 {
            try? data.write(to: file(s.id), options: .atomic)
        }
    }

    static func read(_ id: String) -> SessionState? {
        guard let data = try? Data(contentsOf: file(id)) else { return nil }
        return try? JSONDecoder().decode(SessionState.self, from: data)
    }

    static func alive(_ pid: Int32) -> Bool { pid > 0 && kill(pid, 0) == 0 }

    /// All sessions, newest first. Marks recorders that died without saying so as failed.
    static func all() -> [SessionState] {
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        var out: [SessionState] = []
        for f in files where f.pathExtension == "json" {
            guard var s = read(f.deletingPathExtension().lastPathComponent) else { continue }
            if !s.isFinal && !alive(s.pid) && s.pid > 0 {
                s.state = "failed"
                s.endedAt = s.endedAt ?? now()
                s.error = "the recorder process ended unexpectedly; the file keeps everything up to its last few seconds"
                write(s)
            }
            out.append(s)
        }
        return out.sorted { $0.id > $1.id }
    }

    /// Delete records of finished recordings older than a week (the videos stay).
    static func prune() {
        let weekAgo = Date().addingTimeInterval(-7 * 86_400)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            guard m < weekAgo else { continue }
            let id = f.deletingPathExtension().lastPathComponent
            if let s = read(id), !s.isFinal { continue }
            try? FileManager.default.removeItem(at: f)
        }
    }

    static func toJSON(_ s: SessionState) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(data: (try? enc.encode(s)) ?? Data(), encoding: .utf8) ?? "{}"
    }

    static func toJSON(_ list: [SessionState]) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return String(data: (try? enc.encode(list)) ?? Data(), encoding: .utf8) ?? "[]"
    }
}

func peakMemoryMB() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return (Double(u.ru_maxrss) / 1_048_576 * 10).rounded() / 10   // macOS reports bytes
}

func fileSizeMB(_ path: String) -> Double {
    let bytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.doubleValue ?? 0
    return (bytes / 1_048_576 * 10).rounded() / 10
}

/// Screenshots taken with `shot`, newest last, so the menu bar can list them next to recordings.
struct ShotRecord: Codable {
    var output: String
    var size: String
    var fileKB: Int
    var at: String
}

enum Shots {
    static var file: URL { Sessions.base.appendingPathComponent("shots.json") }

    static func all() -> [ShotRecord] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        return (try? JSONDecoder().decode([ShotRecord].self, from: data)) ?? []
    }

    static func append(_ r: ShotRecord) {
        let list = Array((all() + [r]).suffix(50))
        if let data = try? JSONEncoder().encode(list) { try? data.write(to: file, options: .atomic) }
    }
}

/// The always-on menu bar app (`agentrecord menubar`) says here that it runs and where its icon is,
/// so recorders don't add a second dot and paint the right spot out of display captures.
struct MenuBarLink: Codable {
    var pid: Int32
    var x: Double, y: Double, w: Double, h: Double   // icon frame, global points, top-left origin

    static var file: URL { Sessions.base.appendingPathComponent("menubar.json") }
    var frame: CGRect { CGRect(x: x, y: y, width: w, height: h) }

    /// The running menu bar app's link, or nil when it isn't running.
    static func read() -> MenuBarLink? {
        guard let data = try? Data(contentsOf: file),
              let l = try? JSONDecoder().decode(MenuBarLink.self, from: data),
              l.pid != getpid(), isAgentrecord(l.pid) else { return nil }
        return l
    }

    func write() {
        if let data = try? JSONEncoder().encode(self) { try? data.write(to: Self.file, options: .atomic) }
    }

    static func isAgentrecord(_ pid: Int32) -> Bool {
        guard pid > 0, kill(pid, 0) == 0 else { return false }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return false }
        return String(cString: buf).hasSuffix("/agentrecord")
    }
}
