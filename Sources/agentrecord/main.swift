import Foundation
import AppKit
import ScreenCaptureKit
import CoreGraphics

setvbuf(stdout, nil, _IOLBF, 0)

let args = Array(CommandLine.arguments.dropFirst())
// No arguments and no terminal: the app was opened from Finder, Spotlight or macOS's "Reopen".
let openedAsApp = args.isEmpty && isatty(STDIN_FILENO) == 0 && isatty(STDOUT_FILENO) == 0
let command = openedAsApp ? "open-app" : (args.first ?? "help")
let rest = Array(args.dropFirst())

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write("agentrecord: \(message)\n".data(using: .utf8)!)
    exit(code)
}

// MARK: record (foreground; also what `start` runs in the background)

final class RecordRun {
    let options: RecordOptions
    var state: SessionState?
    var recorder: Recorder?
    var indicator: MenuBarIndicator?
    var linkTimer: Timer?
    var tracker: CursorTracker?
    var finalURL: URL?              // with the big pointer, the recorder writes a hidden raw file first
    var rendering = false
    /// The always-on menu bar app shows the recording; no second dot then.
    let alwaysOn = MenuBarLink.read() != nil
    var signalSources: [DispatchSourceSignal] = []

    init(options: RecordOptions) { self.options = options }

    func update(_ change: (inout SessionState) -> Void) {
        guard var s = state else { return }
        change(&s)
        state = s
        if options.session != nil { Sessions.write(s) }
    }

    func failAndExit(_ message: String) -> Never {
        update { $0.state = "failed"; $0.error = message; $0.endedAt = Sessions.now() }
        fail(message)
    }

    func run() async {
        // An exact -o file is known now; an automatic name needs the target (app, window title).
        let early: URL?
        do { early = try options.explicitOutputURL() } catch { failAndExit("\(error)") }

        if let id = options.session {
            state = SessionState(id: id, pid: getpid(), state: "starting", output: early?.path ?? "",
                                 startedAt: Sessions.now(), log: Sessions.logFile(id).path)
            Sessions.write(state!)
        }
        guard CGPreflightScreenCaptureAccess() else {
            failAndExit("no Screen Recording permission. Run `agentrecord doctor`.")
        }

        // The menu bar dot goes up before the target is resolved, so display recordings
        // can exclude agentrecord's own process (and with it the dot) from the capture.
        if options.menubar && !alwaysOn {
            await MainActor.run {
                let ind = MenuBarIndicator(target: "starting", file: early?.lastPathComponent ?? "",
                                           settings: settingsLine(), folder: early?.deletingLastPathComponent() ?? options.outputFolder,
                                           elapsed: { [weak self] in self?.recorder?.elapsed ?? 0 },
                                           onStop: { [weak self] in self?.requestStop() })
                ind.onFrame = { [weak self] r in self?.recorder?.setMask(screenRect: r) }
                ind.show()
                indicator = ind
            }
            try? await Task.sleep(nanoseconds: 300_000_000)   // let the status item's window register
        }

        let rec: Recorder
        let url: URL
        do {
            let target = try await Targets.resolve(options)
            url = try early ?? options.automaticOutputURL(hint: target.nameHint)
            var recURL = url
            if options.cursor == "big" {
                recURL = url.deletingLastPathComponent().appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).raw.\(url.pathExtension)")
                try? FileManager.default.removeItem(at: recURL)
                finalURL = url
            }
            rec = try Recorder(options: options, target: target, url: recURL)
        } catch {
            failAndExit("\(error)")
        }
        await MainActor.run { indicator?.setFile(url) }
        recorder = rec
        // macOS 26+ draws status items inside the system menu bar window, so the dot can't be
        // excluded from the capture; the recorder paints over its spot instead.
        await MainActor.run { indicator?.reportFrame() }
        if alwaysOn {
            // Follow the always-on icon: it widens to show the time and can move.
            await MainActor.run {
                var last: Data?
                let follow = { [weak rec] in
                    guard let data = try? Data(contentsOf: MenuBarLink.file), data != last else { return }
                    last = data
                    if let l = MenuBarLink.read() { rec?.setMask(screenRect: l.frame) }
                }
                follow()
                let t = Timer(timeInterval: 0.2, repeats: true) { _ in follow() }
                RunLoop.main.add(t, forMode: .common)
                linkTimer = t
            }
        }
        if state == nil {
            state = SessionState(id: "foreground", pid: getpid(), state: "starting", output: url.path,
                                 startedAt: Sessions.now(), log: "")
        }
        update {
            $0.output = url.path
            $0.target = rec.target.description
            $0.size = "\(rec.width)x\(rec.height)"
            $0.fps = options.fps
            $0.codec = rec.codec
            $0.bitrateMbps = (rec.bitrate / 100_000).rounded() / 10
            $0.quality = rec.quality
            $0.note = rec.codecNote
            $0.cursor = options.cursor
        }

        rec.onFirstFrame = { [weak self] in
            DispatchQueue.main.async { self?.recordingStarted() }
        }
        rec.onFinished = { [weak self] result in
            DispatchQueue.main.async { self?.finished(result) }
        }

        for sig in [SIGINT, SIGTERM, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in self?.requestStop() }
            src.resume()
            signalSources.append(src)
        }

        if options.cursor == "big" {
            await MainActor.run {
                let t = CursorTracker(windowID: rec.target.windowID)
                t.start()
                tracker = t
            }
        }
        do {
            try await rec.start()
        } catch {
            failAndExit("\(error)")
        }
        // A capture that never delivers a frame is a failure, not a hang.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            if self?.state?.state == "starting" { self?.failAndExit("no frames arrived within 10 seconds") }
        }
    }

    /// "1080p · 30 fps · H.264 · Downloads"
    func settingsLine() -> String {
        let q = options.size.map { "\($0.0)x\($0.1)" } ?? options.quality
        let folder = (try? options.explicitOutputURL())?.deletingLastPathComponent() ?? options.outputFolder
        return "\(q) · \(options.fps) fps · \(options.codec == "hevc" ? "HEVC" : "H.264") · \(folder.lastPathComponent)"
    }

    func recordingStarted() {
        update { $0.state = "recording"; $0.recordingSince = Sessions.now() }
        guard let rec = recorder else { return }
        if options.session == nil {
            FileHandle.standardError.write("recording \(rec.target.description) at \(rec.width)x\(rec.height) \(options.fps) fps to \(rec.url.path) (Ctrl-C to stop)\n".data(using: .utf8)!)
        }
        indicator?.setTarget(rec.target.description)
        if let d = options.duration {
            DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.requestStop() }
        }
    }

    func requestStop() {
        guard let rec = recorder else { exit(130) }
        if state?.state == "finishing" { return }
        update { $0.state = "finishing" }
        indicator?.markStopping()
        rec.stop()
        // Never hang on a stuck encoder.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            guard self?.rendering == false else { return }
            self?.failAndExit("saving took over 60 seconds; the file may be cut short")
        }
    }

    func finished(_ result: Result<Double, Error>) {
        indicator?.remove()
        tracker?.stop()
        linkTimer?.invalidate()
        if case .success(let secs) = result, let tracker, let final = finalURL, let rec = recorder {
            renderPointer(seconds: secs, tracker: tracker, raw: rec.url, final: final, rec: rec)
            return
        }
        if let final = finalURL, let raw = recorder?.url, FileManager.default.fileExists(atPath: raw.path) {
            try? FileManager.default.moveItem(at: raw, to: final)
        }
        complete(result)
    }

    /// Draw the big pointer into the recording, then swap the raw file for the result.
    func renderPointer(seconds: Double, tracker: CursorTracker, raw: URL, final: URL, rec: Recorder) {
        rendering = true
        update { $0.state = "rendering" }
        let startHost = rec.startHostSeconds ?? 0
        let area = rec.target.cursorArea
        let sidecar = raw.deletingPathExtension().appendingPathExtension("cursor.json")
        tracker.writeSidecar(sidecar, startHost: startHost, area: rec.target.isWindow ? nil : area)
        let painter = CursorPainter(track: tracker, startHost: startHost, duration: seconds, fps: options.fps,
                                    width: rec.width, height: rec.height, area: rec.target.isWindow ? nil : area,
                                    clicks: options.clicks)
        let bitrate = rec.bitrate, codec = rec.codec
        let quality: Double? = rec.quality == nil ? nil : Recorder.renderQuality
        DispatchQueue.global(qos: .userInitiated).async {
            let tmp = final.deletingLastPathComponent().appendingPathComponent(".\(final.deletingPathExtension().lastPathComponent).render.\(final.pathExtension)")
            try? FileManager.default.removeItem(at: tmp)
            var renderSeconds: Double? = nil
            var renderError: String? = nil
            do {
                renderSeconds = try CursorRender.render(raw: raw, out: tmp, painter: painter, bitrate: bitrate, codec: codec, quality: quality)
                try FileManager.default.moveItem(at: tmp, to: final)
                if ProcessInfo.processInfo.environment["AGENTRECORD_KEEP_TRACK"] == nil {
                    try? FileManager.default.removeItem(at: raw)
                    try? FileManager.default.removeItem(at: sidecar)
                }
            } catch {
                renderError = "\(error)"
                try? FileManager.default.removeItem(at: tmp)
                try? FileManager.default.moveItem(at: raw, to: final)
            }
            DispatchQueue.main.async {
                self.update {
                    $0.renderSeconds = renderSeconds.map { ($0 * 100).rounded() / 100 }
                    $0.renderError = renderError
                }
                self.complete(.success(seconds))
            }
        }
    }

    func complete(_ result: Result<Double, Error>) {
        let stats = recorder?.stats
        update {
            $0.endedAt = Sessions.now()
            $0.frames = stats?.frames
            $0.repeatedFrames = stats?.repeated
            $0.droppedFrames = stats?.dropped
            $0.gaps = stats?.gaps
            $0.restarts = stats?.restarts
            $0.peakMemoryMB = peakMemoryMB()
            switch result {
            case .success(let secs):
                $0.state = "done"
                $0.seconds = (secs * 100).rounded() / 100
                $0.fileMB = fileSizeMB($0.output)
                if let mb = $0.fileMB, secs > 0 { $0.bitrateMbps = (mb * 8.388608 / secs * 10).rounded() / 10 }   // what it really came to
            case .failure(let e):
                $0.state = "failed"
                $0.error = "\(e)"
            }
        }
        if options.session == nil, let s = state { print(Sessions.toJSON(s)) }
        exit(state?.state == "done" ? 0 : 1)
    }
}

// MARK: start (spawns `record` in the background)

func startBackground(_ rawArgs: [String]) -> Never {
    var options: RecordOptions
    do { options = try RecordOptions.parse(rawArgs) } catch { fail("\(error)") }
    let explicit: URL?
    do { explicit = try options.explicitOutputURL() } catch { fail("\(error)") }
    if !CGPreflightScreenCaptureAccess() { fail("no Screen Recording permission. Run `agentrecord doctor`.") }

    Sessions.prune()
    let id = Sessions.newID()
    let exe = Bundle.main.executableURL?.path ?? CommandLine.arguments[0]
    var childArgs = [exe, "record"] + rawArgs + ["--session", id]
    if let url = explicit { childArgs += ["-o", url.path] }
    let log = Sessions.logFile(id).path

    var pid: pid_t = 0
    var attr: posix_spawnattr_t? = nil
    posix_spawnattr_init(&attr)
    posix_spawnattr_setflags(&attr, Int16(0x0400))   // POSIX_SPAWN_SETSID: own session, survives the caller's shell
    var fa: posix_spawn_file_actions_t? = nil
    posix_spawn_file_actions_init(&fa)
    posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&fa, 1, log, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    posix_spawn_file_actions_adddup2(&fa, 1, 2)
    let cargs = childArgs.map { strdup($0) } + [nil]
    let rc = posix_spawn(&pid, exe, &fa, &attr, cargs, environ)
    cargs.forEach { free($0) }
    posix_spawn_file_actions_destroy(&fa)
    posix_spawnattr_destroy(&attr)
    if rc != 0 { fail("couldn't start the recorder: \(String(cString: strerror(rc)))") }

    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        usleep(100_000)
        if let s = Sessions.read(id) {
            if s.state == "recording" { print(Sessions.toJSON(s)); exit(0) }
            if s.state == "failed" { print(Sessions.toJSON(s)); exit(1) }
        }
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            if let s = Sessions.read(id), s.isFinal || s.state == "recording" {
                print(Sessions.toJSON(s)); exit(s.state == "failed" ? 1 : 0)
            }
            let tail = (try? String(contentsOfFile: log, encoding: .utf8))?.suffix(600) ?? ""
            fail("the recorder exited before recording started. \(tail)")
        }
    }
    kill(pid, SIGTERM)
    fail("the recording didn't start within 20 seconds (log: \(log))")
}

// MARK: stop / status / wait

func pick(_ args: [String], activeOnly: Bool) -> [SessionState] {
    let all = Sessions.all()
    let pool = activeOnly ? all.filter { !$0.isFinal } : all
    if let id = args.first(where: { !$0.hasPrefix("-") }) {
        return pool.filter { $0.id == id || $0.id.hasSuffix(id) || $0.output == id }
    }
    if args.contains("--all") { return pool }
    return Array(pool.prefix(1))
}

func waitFinal(_ ids: [String], timeout: TimeInterval) -> [SessionState] {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        let states = ids.compactMap { id -> SessionState? in
            guard var s = Sessions.read(id) else { return nil }
            if !s.isFinal && !Sessions.alive(s.pid) {
                s = Sessions.all().first { $0.id == id } ?? s   // marks it failed
            }
            return s
        }
        if states.allSatisfy({ $0.isFinal }) || Date() > deadline { return states }
        usleep(100_000)
    }
}

func stopCommand(_ args: [String]) -> Never {
    let targets = pick(args, activeOnly: true)
    if targets.isEmpty { fail("nothing is recording", code: 2) }
    for s in targets { kill(s.pid, SIGINT) }
    let done = waitFinal(targets.map { $0.id }, timeout: 4 * 3600)   // saving plus drawing in the big pointer
    print(args.contains("--all") ? Sessions.toJSON(done) : Sessions.toJSON(done[0]))
    exit(done.allSatisfy { $0.state == "done" } ? 0 : 1)
}

func statusCommand(_ args: [String]) -> Never {
    var list = args.contains("--all") ? Array(Sessions.all().prefix(20)) : Sessions.all().filter { !$0.isFinal }
    let iso = ISO8601DateFormatter()
    for i in list.indices where !list[i].isFinal {
        if let since = list[i].recordingSince.flatMap({ iso.date(from: $0) }) {
            list[i].seconds = (Date().timeIntervalSince(since) * 10).rounded() / 10
        }
    }
    print(Sessions.toJSON(list))
    exit(0)
}

func waitCommand(_ args: [String]) -> Never {
    let targets = pick(args, activeOnly: true)
    if targets.isEmpty { fail("nothing is recording", code: 2) }
    let done = waitFinal(targets.map { $0.id }, timeout: 24 * 3600)
    print(Sessions.toJSON(done[0]))
    exit(done[0].state == "done" ? 0 : 1)
}

// MARK: doctor

func parentChain() -> [String] {
    var names: [String] = []
    var pid = getppid()
    for _ in 0..<8 where pid > 1 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-o", "ppid=,comm=", "-p", "\(pid)"]
        let pipe = Pipe()
        p.standardOutput = pipe
        try? p.run()
        p.waitUntilExit()
        let line = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let parts = line.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let next = Int32(parts[0]) else { break }
        names.append(String(parts[1]))
        pid = next
    }
    return names
}

func doctor() async -> Never {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    print("macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)")
    let apps = parentChain().filter { $0.contains(".app/") }
    if let app = apps.last {
        let name = app.components(separatedBy: "/").first { $0.hasSuffix(".app") } ?? app
        print("Permission is checked for: \(name)")
    }
    if CGPreflightScreenCaptureAccess() {
        do {
            let c = try await Targets.content()
            print("Screen Recording: allowed (\(c.displays.count) display\(c.displays.count == 1 ? "" : "s"), \(Targets.appWindows(c).count) windows visible)")
            exit(0)
        } catch {
            print("Screen Recording: allowed, but reading the screen failed: \(error)")
            exit(1)
        }
    }
    _ = CGRequestScreenCaptureAccess()
    print("""
    Screen Recording: NOT allowed.
    Open System Settings > Privacy & Security > Screen & System Audio Recording, turn on the app that
    runs this command (Terminal, iTerm, Claude...), then quit and reopen that app.
    """)
    exit(1)
}

// MARK: dispatch

// Every command may touch the window server (window captures, pointer images); AppKit must set up that
// connection first or ScreenCaptureKit aborts. No Dock icon unless a command asks for one.
if !["help", "-h", "--help", "version", "--version", "start", "stop", "status", "wait", "settings", "setting", "config", "recent"].contains(command) {
    NSApplication.shared.setActivationPolicy(.prohibited)
}

switch command {
case "record":
    let options: RecordOptions
    do { options = try RecordOptions.parse(rest) } catch { fail("\(error)") }
    let app = NSApplication.shared
    app.setActivationPolicy(options.menubar && MenuBarLink.read() == nil ? .accessory : .prohibited)
    let run = RecordRun(options: options)
    Task { await run.run() }
    app.run()
case "start":
    startBackground(rest)
case "shot", "screenshot":
    // Window captures need the window server connection AppKit sets up.
    NSApplication.shared.setActivationPolicy(.prohibited)
    Task { await shotCommand(rest) }
    dispatchMain()
case "cursor-render":
    NSApplication.shared.setActivationPolicy(.prohibited)   // pointer images need AppKit set up
    CursorRender.command(rest)
case "recent":
    RecentFile.command(rest)
case "menubar":
    AlwaysOn.command(rest)
case "open-app":
    AlwaysOn.openedAsApp()
case "stop":
    stopCommand(rest)
case "status":
    statusCommand(rest)
case "wait":
    waitCommand(rest)
case "list", "ls":
    Task {
        do { try await Targets.list(json: rest.contains("--json")) } catch { fail("\(error)") }
        exit(0)
    }
    dispatchMain()
case "settings", "setting", "config":
    Settings.command(rest)
case "doctor" where rest.contains("--no-prompt"):
    // Quiet check for scripts and the menu bar item: never shows the system prompt.
    let ok = CGPreflightScreenCaptureAccess()
    print(ok ? "allowed" : "not allowed")
    exit(ok ? 0 : 1)
case "doctor":
    Task { await doctor() }
    dispatchMain()
case "help", "-h", "--help":
    print(RecordOptions.usage)
case "version", "--version":
    print("agentrecord 1.2.0")
default:
    fail("unknown command '\(command)'. See agentrecord --help")
}
