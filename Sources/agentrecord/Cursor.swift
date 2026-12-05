import AppKit
import AVFoundation
import CoreImage
import QuartzCore

// The big pointer: while recording, the real pointer is left out of the capture and its position,
// shape and clicks are logged; after the recording, a render pass draws a large, smoothly gliding
// pointer with click rings into the video (hardware decode, Core Image, hardware encode, streamed).

/// One pointer image macOS showed (arrow, hand, I-beam...). Hot spot and size in points.
struct CursorShape {
    let image: CGImage
    let hot: CGPoint
    let size: CGSize

    static func current() -> CursorShape? {
        guard let c = NSCursor.currentSystem else { return nil }
        return make(c)
    }

    static func make(_ c: NSCursor) -> CursorShape? {
        let img = c.image
        var rect = CGRect(origin: .zero, size: CGSize(width: img.size.width * 4, height: img.size.height * 4))
        guard img.size.width > 0, let cg = img.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        return CursorShape(image: cg, hot: c.hotSpot, size: img.size)
    }

    var key: Int {
        var h = Hasher()
        h.combine(image.width)
        h.combine(image.height)
        h.combine(hot.x)
        h.combine(hot.y)
        if let d = image.dataProvider?.data as Data? { h.combine(d) }
        return h.finalize()
    }
}

/// Logs the pointer at 60 Hz while recording (no permission needed: position, buttons and shape are public).
final class CursorTracker {
    struct Sample: Codable { var t: Double; var x: Double; var y: Double; var shape: Int }
    struct Click: Codable { var t: Double; var down: Bool }
    struct WindowFrame: Codable { var t: Double; var x: Double; var y: Double; var w: Double; var h: Double }

    private(set) var samples: [Sample] = []
    private(set) var clicks: [Click] = []
    private(set) var shapes: [CursorShape] = []
    private(set) var windowFrames: [WindowFrame] = []
    private var shapeIndex: [Int: Int] = [:]
    private var current = 0
    private var pressed = false
    private var ticks = 0
    private var timer: Timer?
    private let windowID: CGWindowID?
    private let primaryHeight: CGFloat

    init(windowID: CGWindowID?) {
        self.windowID = windowID
        primaryHeight = NSScreen.screens.first?.frame.height ?? 0
    }

    func start() {
        sampleShape()
        if shapes.isEmpty, let arrow = CursorShape.make(.arrow) { shapes.append(arrow) }
        sampleWindow()
        tick()
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.tick() }
        t.tolerance = 0.002
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let now = CACurrentMediaTime()
        ticks += 1
        if ticks % 3 == 0 { sampleShape() }
        if ticks % 6 == 0 { sampleWindow() }
        let p = NSEvent.mouseLocation
        samples.append(Sample(t: now, x: Double(p.x), y: Double(primaryHeight - p.y), shape: current))
        let down = NSEvent.pressedMouseButtons & 0b11 != 0
        if down != pressed { clicks.append(Click(t: now, down: down)) }
        pressed = down
    }

    private func sampleShape() {
        guard let s = CursorShape.current() else { return }
        let k = s.key
        if let i = shapeIndex[k] { current = i; return }
        shapes.append(s)
        shapeIndex[k] = shapes.count - 1
        current = shapes.count - 1
    }

    private func sampleWindow() {
        guard let id = windowID,
              let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              let b = info[kCGWindowBounds as String] as CFTypeRef?,
              let r = CGRect(dictionaryRepresentation: b as! CFDictionary) else { return }
        let now = CACurrentMediaTime()
        if let last = windowFrames.last, last.x == r.minX, last.y == r.minY, last.w == r.width, last.h == r.height { return }
        windowFrames.append(WindowFrame(t: now, x: r.minX, y: r.minY, w: r.width, h: r.height))
    }

    struct Shape: Codable { var png: String; var hotX: Double; var hotY: Double; var w: Double; var h: Double }
    struct Log: Codable {
        var startHost: Double
        var area: [Double]?
        var samples: [Sample]; var clicks: [Click]; var windowFrames: [WindowFrame]; var shapes: [Shape]
    }

    /// A tracker filled from a saved log (for `agentrecord cursor-render`).
    init(log: Log) {
        windowID = nil
        primaryHeight = 0
        samples = log.samples
        clicks = log.clicks
        windowFrames = log.windowFrames
        shapes = log.shapes.compactMap { s in
            guard let data = Data(base64Encoded: s.png), let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            return CursorShape(image: img, hot: CGPoint(x: s.hotX, y: s.hotY), size: CGSize(width: s.w, height: s.h))
        }
        if shapes.isEmpty, let arrow = CursorShape.make(.arrow) { shapes.append(arrow) }
    }

    /// The log next to the raw video, for checking a render (deleted after a good render
    /// unless AGENTRECORD_KEEP_TRACK is set).
    func writeSidecar(_ url: URL, startHost: Double, area: CGRect?) {
        let shapeList = shapes.map { s in
            Shape(png: encode(s.image, format: "png")?.base64EncodedString() ?? "", hotX: s.hot.x, hotY: s.hot.y,
                  w: s.size.width, h: s.size.height)
        }
        let log = Log(startHost: startHost, area: area.map { [$0.minX, $0.minY, $0.width, $0.height] },
                      samples: samples, clicks: clicks, windowFrames: windowFrames, shapes: shapeList)
        if let data = try? JSONEncoder().encode(log) { try? data.write(to: url) }
    }
}

/// Draws the big pointer and click rings. Everything per frame is worked out up front, so the
/// per-frame work is a few cheap Core Image transforms.
final class CursorPainter {
    static let bigFactor: CGFloat = 2.0        // times the system pointer size
    static let springOmega = 38.0              // critically damped glide; ~80 ms to catch up
    static let idleHide = 2.0, fadeOut = 0.3, fadeIn = 0.15
    static let ringSeconds = 0.35

    struct Frame { var x: CGFloat; var y: CGFloat; var k: CGFloat; var alpha: CGFloat; var scale: CGFloat; var shape: Int }
    struct Ring { var x: CGFloat; var y: CGFloat; var k: CGFloat; var start: Double }

    let width: Int, height: Int, fps: Int
    private(set) var frames: [Frame] = []
    private(set) var rings: [Ring] = []
    private let shapes: [CursorShape]
    private var art: [String: (CIImage, CGPoint)] = [:]
    private let artLock = NSLock()
    private let ringImage: CIImage
    private static let ringRadius: CGFloat = 64   // ring art size in pixels; scaled per frame
    private let ctx = CIContext(options: [.cacheIntermediates: false])

    /// - area: the captured display area (global points), or nil for a window (then windowFrames place it).
    init(track: CursorTracker, startHost: Double, duration: Double, fps: Int, width: Int, height: Int,
         area: CGRect?, clicks: Bool) {
        self.width = width
        self.height = height
        self.fps = fps
        self.shapes = track.shapes
        self.ringImage = Self.makeRing()
        let samples = track.samples
        guard !samples.isEmpty else { return }

        // Map global points to output pixels at host time t (scaled to fit, centred).
        let wins = track.windowFrames
        var wi = 0
        func mapping(_ t: Double) -> (CGRect, CGFloat, CGFloat, CGFloat)? {
            var r = area
            if r == nil {
                while wi + 1 < wins.count && wins[wi + 1].t <= t { wi += 1 }
                guard !wins.isEmpty else { return nil }
                let f = wins[wi]
                r = CGRect(x: f.x, y: f.y, width: f.w, height: f.h)
            }
            guard let a = r, a.width > 0, a.height > 0 else { return nil }
            let s = min(CGFloat(width) / a.width, CGFloat(height) / a.height)
            return (a, s, (CGFloat(width) - a.width * s) / 2, (CGFloat(height) - a.height * s) / 2)
        }

        // Pointer target position at host time t: linear between samples.
        var si = 0
        func target(_ t: Double) -> (Double, Double) {
            while si + 1 < samples.count && samples[si + 1].t <= t { si += 1 }
            let a = samples[si]
            guard si + 1 < samples.count, t > a.t else { return (a.x, a.y) }
            let b = samples[si + 1]
            let u = min(1, max(0, (t - a.t) / max(1e-6, b.t - a.t)))
            return (a.x + (b.x - a.x) * u, a.y + (b.y - a.y) * u)
        }

        let n = max(1, Int((duration * Double(fps)).rounded()))
        let dt = 1.0 / Double(fps), sub = 4, h = dt / Double(sub), w = Self.springOmega
        var (px, py) = target(startHost)
        var vx = 0.0, vy = 0.0
        var lastMove = startHost - 10, alpha = 0.0
        var prev = (px, py)
        var shapeAt = 0
        var mi = 0   // sample index for movement and shape
        let clickList = track.clicks
        var ci = 0, downAt: Double? = nil, upAt: Double? = nil
        frames.reserveCapacity(n)

        for i in 0..<n {
            let t = startHost + Double(i) * dt
            if i > 0 {
                for j in 1...sub {
                    let (tx, ty) = target(t - dt + Double(j) * h)
                    vx += (w * w * (tx - px) - 2 * w * vx) * h
                    vy += (w * w * (ty - py) - 2 * w * vy) * h
                    px += vx * h
                    py += vy * h
                }
            }
            // Movement and shape from the raw samples up to t.
            while mi < samples.count && samples[mi].t <= t {
                let s = samples[mi]
                if abs(s.x - prev.0) > 0.5 || abs(s.y - prev.1) > 0.5 { lastMove = s.t }
                prev = (s.x, s.y)
                shapeAt = s.shape
                mi += 1
            }
            if i == 0 { lastMove = t }
            let idle = t - lastMove
            let want = idle < Self.idleHide ? 1.0 : max(0, 1 - (idle - Self.idleHide) / Self.fadeOut)
            alpha = want >= alpha ? min(want, alpha + dt / Self.fadeIn) : want
            if i == 0 { alpha = want }

            // Clicks: press shrinks the pointer to 85%, a ring grows from where it was pressed.
            while ci < clickList.count && clickList[ci].t <= t {
                let c = clickList[ci]
                if c.down {
                    downAt = c.t; upAt = nil
                    if clicks, let m = mapping(c.t) {
                        let (cx, cy) = target(c.t)
                        rings.append(Ring(x: (CGFloat(cx) - m.0.minX) * m.1 + m.2, y: (CGFloat(cy) - m.0.minY) * m.1 + m.3,
                                          k: Self.bigFactor * m.1, start: c.t - startHost))
                    }
                } else { upAt = c.t }
                ci += 1
            }
            var press = 0.0
            if let d = downAt {
                let held = min(1, ((upAt ?? t) - d) / 0.06)
                press = upAt == nil ? min(1, (t - d) / 0.06) : held * max(0, 1 - (t - upAt!) / 0.1)
            }
            guard let m = mapping(t) else {
                frames.append(Frame(x: -1000, y: -1000, k: 1, alpha: 0, scale: 1, shape: shapeAt))
                continue
            }
            frames.append(Frame(x: (CGFloat(px) - m.0.minX) * m.1 + m.2, y: (CGFloat(py) - m.0.minY) * m.1 + m.3,
                                k: Self.bigFactor * m.1, alpha: CGFloat(alpha), scale: CGFloat(1 - 0.15 * press), shape: shapeAt))
        }
    }

    /// The shape at k output pixels per point, with a soft shadow, rendered once. Returns the image
    /// and the hot spot inside it (Core Image coordinates, bottom-left origin).
    private func artFor(_ shape: Int, k: CGFloat) -> (CIImage, CGPoint)? {
        guard shape < shapes.count else { return nil }
        let key = "\(shape)@\(Int((k * 20).rounded()))"
        artLock.lock(); defer { artLock.unlock() }
        if let a = art[key] { return a }
        let s = shapes[shape]
        let scale = s.size.width * k / CGFloat(s.image.width)
        let base = CIImage(cgImage: s.image).applyingFilter("CILanczosScaleTransform",
                                                            parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
        let shadow = base
            .applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0.35),
            ])
            .clampedToExtent()
            .applyingGaussianBlur(sigma: Double(1.6 * k))
            .cropped(to: base.extent.insetBy(dx: -6 * k, dy: -6 * k))
            .transformed(by: CGAffineTransform(translationX: 0, y: -1.2 * k))
        let combined = base.composited(over: shadow)
        let rect = combined.extent.integral
        guard let cg = ctx.createCGImage(combined, from: rect, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else { return nil }
        let hot = CGPoint(x: s.hot.x * k - rect.minX, y: (s.size.height - s.hot.y) * k - rect.minY)
        let a = (CIImage(cgImage: cg), hot)
        art[key] = a
        return a
    }

    private static func makeRing() -> CIImage {
        let r = ringRadius, side = Int(r * 2 + 8)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let c = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let center = CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2)
        let circle = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
        c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
        c.fillEllipse(in: circle)
        c.setStrokeColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.35))
        c.setLineWidth(7)
        c.strokeEllipse(in: circle)
        c.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
        c.setLineWidth(3.5)
        c.strokeEllipse(in: circle)
        return CIImage(cgImage: c.makeImage()!).transformed(by: CGAffineTransform(translationX: -center.x, y: -center.y))
    }

    private func faded(_ img: CIImage, _ a: CGFloat) -> CIImage {
        a >= 0.999 ? img : img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: a, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: a, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: a, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: a),
        ])
    }

    /// Pointer (and rings) over a video frame at video time t.
    func paint(_ source: CIImage, at t: Double) -> CIImage {
        guard !frames.isEmpty else { return source }
        let i = min(frames.count - 1, max(0, Int((t * Double(fps)).rounded())))
        var out = source
        let H = CGFloat(height)
        for r in rings where t >= r.start && t < r.start + Self.ringSeconds {
            let p = (t - r.start) / Self.ringSeconds
            let ease = 1 - pow(1 - p, 3)
            let radius = (5 + 15 * CGFloat(ease)) * r.k            // points times pixels-per-point
            let ring = faded(ringImage.transformed(by: CGAffineTransform(scaleX: radius / Self.ringRadius, y: radius / Self.ringRadius)),
                             CGFloat(0.9 * (1 - p)))
                .transformed(by: CGAffineTransform(translationX: r.x, y: H - r.y))
            out = ring.composited(over: out)
        }
        let f = frames[i]
        if f.alpha > 0.01, let (img, hot) = artFor(f.shape, k: f.k) {
            let m = CGAffineTransform(translationX: -hot.x, y: -hot.y)
                .concatenating(CGAffineTransform(scaleX: f.scale, y: f.scale))
                .concatenating(CGAffineTransform(translationX: f.x, y: H - f.y))
            out = faded(img.transformed(by: m), f.alpha).composited(over: out)
        }
        return out.cropped(to: source.extent)
    }

    /// One still: the pointer at its current place and shape, no smoothing.
    static func paintNow(_ image: CGImage, area: CGRect) -> CGImage? {
        guard let shape = CursorShape.current() ?? CursorShape.make(.arrow) else { return nil }
        let p = NSEvent.mouseLocation
        let y = (NSScreen.screens.first?.frame.height ?? 0) - p.y
        let painter = CursorPainter(shapes: [shape], x: p.x, y: y, width: image.width, height: image.height, area: area)
        let src = CIImage(cgImage: image)
        let out = painter.paint(src, at: 0)
        return painter.ctx.createCGImage(out, from: src.extent, format: .BGRA8, colorSpace: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!)
    }

    private init(shapes: [CursorShape], x: CGFloat, y: CGFloat, width: Int, height: Int, area: CGRect) {
        self.width = width
        self.height = height
        self.fps = 1
        self.shapes = shapes
        self.ringImage = Self.makeRing()
        let s = min(CGFloat(width) / area.width, CGFloat(height) / area.height)
        let ox = (CGFloat(width) - area.width * s) / 2, oy = (CGFloat(height) - area.height * s) / 2
        frames = [Frame(x: (x - area.minX) * s + ox, y: (y - area.minY) * s + oy, k: Self.bigFactor * s, alpha: 1, scale: 1, shape: 0)]
    }
}

enum CursorRender {
    /// `agentrecord cursor-render IN.mp4 TRACK.json OUT.mp4`: draw a logged (or made-up) pointer track
    /// into a video. For checking and tuning the big pointer.
    static func command(_ args: [String]) -> Never {
        guard args.count >= 3 else { fail("usage: agentrecord cursor-render IN.mp4 TRACK.json OUT.mp4") }
        let raw = URL(fileURLWithPath: args[0]), trackURL = URL(fileURLWithPath: args[1]), out = URL(fileURLWithPath: args[2])
        guard let data = try? Data(contentsOf: trackURL), let log = try? JSONDecoder().decode(CursorTracker.Log.self, from: data) else {
            fail("can't read \(trackURL.path)")
        }
        let asset = AVURLAsset(url: raw)
        guard let track = asset.tracks(withMediaType: .video).first else { fail("no video in \(raw.path)") }
        let size = track.naturalSize
        let fps = Int(track.nominalFrameRate.rounded())
        let area = log.area.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
        let painter = CursorPainter(track: CursorTracker(log: log), startHost: log.startHost, duration: asset.duration.seconds,
                                    fps: max(1, fps), width: Int(size.width), height: Int(size.height), area: area, clicks: true)
        do {
            let secs = try render(raw: raw, out: out, painter: painter, bitrate: Double(track.estimatedDataRate) * 1.1, codec: "h264")
            printJSON(["output": out.path, "renderSeconds": (secs * 100).rounded() / 100, "peakMemoryMB": peakMemoryMB()])
            exit(0)
        } catch { fail("\(error)") }
    }

    /// Re-encode `raw` into `out` with the pointer drawn in. Same size, codec and bitrate; audio copied.
    /// Streams frame by frame; returns the seconds it took.
    static func render(raw: URL, out: URL, painter: CursorPainter, bitrate: Double, codec: String, quality: Double? = nil) throws -> Double {
        let began = Date()
        let asset = AVURLAsset(url: raw)
        let videoTracks = asset.tracks(withMediaType: .video)
        guard !videoTracks.isEmpty else { throw CLIError("the recording has no video track") }
        let comp = AVMutableVideoComposition(asset: asset) { req in
            req.finish(with: painter.paint(req.sourceImage, at: req.compositionTime.seconds), context: nil)
        }
        comp.renderSize = CGSize(width: painter.width, height: painter.height)
        comp.frameDuration = CMTime(value: 1, timescale: CMTimeScale(painter.fps))
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let reader = try AVAssetReader(asset: asset)
        let vout = AVAssetReaderVideoCompositionOutput(videoTracks: videoTracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        vout.videoComposition = comp
        vout.alwaysCopiesSampleData = false
        guard reader.canAdd(vout) else { throw CLIError("can't read the recording back") }
        reader.add(vout)

        let type: AVFileType = out.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: out, fileType: type)
        var settings = Recorder.videoSettings(width: painter.width, height: painter.height, bitrate: bitrate,
                                              fps: painter.fps, codec: codec, quality: quality)
        if quality != nil && !writer.canApply(outputSettings: settings, forMediaType: .video) {
            settings = Recorder.videoSettings(width: painter.width, height: painter.height, bitrate: bitrate * 1.2,
                                              fps: painter.fps, codec: codec)
        }
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        vin.expectsMediaDataInRealTime = false
        writer.add(vin)

        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(vout, vin)]
        for track in asset.tracks(withMediaType: .audio) {
            let aout = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
            let hint = track.formatDescriptions.first.map { $0 as! CMFormatDescription }
            let ain = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            ain.expectsMediaDataInRealTime = false
            if reader.canAdd(aout) && writer.canAdd(ain) {
                reader.add(aout)
                writer.add(ain)
                pairs.append((aout, ain))
            }
        }

        guard writer.startWriting() else { throw CLIError("can't write \(out.lastPathComponent): \(writer.error?.localizedDescription ?? "")") }
        guard reader.startReading() else { throw CLIError("can't read the recording: \(reader.error?.localizedDescription ?? "")") }
        writer.startSession(atSourceTime: .zero)

        let group = DispatchGroup()
        for (i, (output, input)) in pairs.enumerated() {
            group.enter()
            let q = DispatchQueue(label: "agentrecord.render.\(i)")
            var done = false
            input.requestMediaDataWhenReady(on: q) {
                while input.isReadyForMoreMediaData && !done {
                    if let sb = output.copyNextSampleBuffer() {
                        if !input.append(sb) { done = true }
                    } else { done = true }
                    if done { input.markAsFinished(); group.leave() }
                }
            }
        }
        group.wait()
        if reader.status == .failed { writer.cancelWriting(); throw CLIError("reading failed: \(reader.error?.localizedDescription ?? "")") }
        writer.endSession(atSourceTime: asset.duration)
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        guard writer.status == .completed else { throw CLIError("writing failed: \(writer.error?.localizedDescription ?? "")") }
        return Date().timeIntervalSince(began)
    }
}
