import Foundation
import ScreenCaptureKit
import AVFoundation
import CoreMedia
import VideoToolbox

struct RecordingStats {
    var frames: Int64 = 0        // frames written
    var repeated: Int64 = 0      // slots filled with the previous frame (screen didn't change)
    var dropped: Int64 = 0       // encoder was busy
    var late: Int64 = 0          // arrived after their slot was filled
    var gaps: Int = 0            // time jumps (e.g. Mac asleep)
    var restarts: Int = 0
}

/// Captures with ScreenCaptureKit and writes a constant-frame-rate file with AVAssetWriter
/// (hardware encoder). Holds at most one extra frame in memory.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let options: RecordOptions
    let url: URL
    let width: Int, height: Int
    let bitrate: Double             // the target (ABR) or, in quality mode, the estimate it stays near
    let codec: String               // what is really used (H.264 can't go past 4096 px; HEVC takes over)
    let quality: Double?            // constant-quality mode (VideoToolbox), nil = average bitrate
    var codecNote: String?
    private(set) var target: Target

    private let writeQueue = DispatchQueue(label: "agentrecord.write", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "agentrecord.video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "agentrecord.audio", qos: .userInitiated)

    private var stream: SCStream?
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var audioInput: AVAssetWriterInput?
    private var micInput: AVAssetWriterInput?

    // All below only touched on writeQueue.
    private let fps: Int32
    private var start: CMTime?
    private var clockOffset: Double = 0      // host clock minus sample clock, seconds
    private var lastSlot: Int64 = -1
    private var lastBuffer: CVPixelBuffer?
    private var ticker: DispatchSourceTimer?
    private var stopping = false
    private var finished = false
    private(set) var stats = RecordingStats()
    private var restarting = false
    private var mask: (x0: Int, x1: Int, y0: Int, y1: Int)?   // output pixels to paint over (agentrecord's dot)

    var onFirstFrame: (() -> Void)?
    var onFinished: ((Result<Double, Error>) -> Void)?

    init(options: RecordOptions, target: Target, url: URL) throws {
        let size = Targets.outputSize(native: target.nativeSize, options)
        let rate = options.bitrateMbps.map { $0 * 1_000_000 }
            ?? Targets.defaultBitrate(width: size.0, height: size.1, fps: options.fps, codec: options.codec)

        let type: AVFileType = url.pathExtension.lowercased() == "mov" ? .mov : .mp4
        let w = try AVAssetWriter(outputURL: url, fileType: type)
        // Fragments keep everything up to the last few seconds playable if the process is killed.
        w.movieFragmentInterval = CMTime(seconds: options.fragmentSeconds, preferredTimescale: 600)
        w.shouldOptimizeForNetworkUse = false

        // The H.264 hardware encoder stops at 4096 pixels a side (5K and 6K screens at native): use HEVC then.
        var codec = options.codec
        var note: String? = nil
        if codec == "h264" && max(size.0, size.1) > 4096 {
            codec = "hevc"
            note = "H.264 can't encode \(size.0)x\(size.1), so this one is HEVC"
        }
        // Constant quality keeps small text sharp and costs little while the screen is still;
        // a fixed bitrate is used when asked for (--bitrate) or when the encoder won't take it.
        var quality: Double? = options.bitrateMbps == nil ? Self.recordQuality : nil
        var videoSettings = Self.videoSettings(width: size.0, height: size.1, bitrate: rate, fps: options.fps, codec: codec, quality: quality)
        if quality != nil && !w.canApply(outputSettings: videoSettings, forMediaType: .video) {
            quality = nil
            videoSettings = Self.videoSettings(width: size.0, height: size.1, bitrate: rate, fps: options.fps, codec: codec)
        }
        let vin = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vin.expectsMediaDataInRealTime = true
        guard w.canAdd(vin) else { throw CLIError("the encoder refused \(codec) at \(size.0)x\(size.1)") }
        w.add(vin)

        var ain: AVAssetWriterInput? = nil
        if options.audio {
            let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
            ])
            a.expectsMediaDataInRealTime = true
            if w.canAdd(a) { w.add(a); ain = a }
        }
        var micIn: AVAssetWriterInput? = nil
        if options.mic {
            guard #available(macOS 15.0, *) else { throw CLIError("--mic needs macOS 15 or newer") }
            let m = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000,
            ])
            m.expectsMediaDataInRealTime = true
            if w.canAdd(m) { w.add(m); micIn = m }
        }

        self.options = options
        self.target = target
        self.url = url
        self.width = size.0
        self.height = size.1
        self.bitrate = rate
        self.codec = codec
        self.quality = quality
        self.codecNote = note
        self.fps = Int32(options.fps)
        self.writer = w
        self.videoInput = vin
        self.adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vin, sourcePixelBufferAttributes: nil)
        self.audioInput = ain
        self.micInput = micIn
        super.init()
    }

    /// Hardware H.264/HEVC settings shared by the recorder and the pointer render.
    static let recordQuality = 0.8      // constant-quality level while recording
    static let renderQuality = 0.85     // the pointer pass encodes once more, a notch higher so text stays crisp

    static func videoSettings(width: Int, height: Int, bitrate: Double, fps: Int, codec: String, quality: Double? = nil) -> [String: Any] {
        let hevc = codec == "hevc"
        var compression: [String: Any] = [
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
            AVVideoAllowFrameReorderingKey: false,
        ]
        if let quality { compression[AVVideoQualityKey] = quality } else { compression[AVVideoAverageBitRateKey] = Int(bitrate) }
        compression[AVVideoProfileLevelKey] = hevc
            ? (kVTProfileLevel_HEVC_Main_AutoLevel as String)
            : AVVideoProfileLevelH264HighAutoLevel
        return [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
    }

    private func makeConfiguration() -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        c.width = width
        c.height = height
        c.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange   // what the encoder wants, half the memory of BGRA
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.colorSpaceName = CGColorSpace.sRGB
        c.queueDepth = 5
        c.showsCursor = options.cursor == "normal"   // the big pointer is drawn in afterwards
        c.scalesToFit = true
        c.preservesAspectRatio = true
        if let r = target.sourceRect { c.sourceRect = r }
        if #available(macOS 15.0, *) {
            c.showMouseClicks = options.clicks && options.cursor == "normal"
            if options.mic { c.captureMicrophone = true }
        }
        if options.audio {
            c.capturesAudio = true
            c.sampleRate = 48_000
            c.channelCount = 2
            c.excludesCurrentProcessAudio = true
        }
        return c
    }

    func start() async throws {
        guard writer.startWriting() else {
            throw CLIError("can't write \(url.path): \(writer.error?.localizedDescription ?? "unknown error")")
        }
        try await startStream(filter: target.filter)
    }

    private func startStream(filter: SCContentFilter) async throws {
        let s = SCStream(filter: filter, configuration: makeConfiguration(), delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if options.audio { try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        if #available(macOS 15.0, *), options.mic {
            try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: audioQueue)
        }
        do {
            try await s.startCapture()
        } catch {
            throw CLIError("capture didn't start: \(error.localizedDescription)")
        }
        let keep = writeQueue.sync { () -> Bool in
            if stopping { return false }
            stream = s
            return true
        }
        if !keep { try? await s.stopCapture() }
    }

    // MARK: samples

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        switch type {
        case .screen:
            guard let infos = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let raw = infos.first?[.status] as? Int,
                  SCFrameStatus(rawValue: raw) == .complete,
                  let pixels = sb.imageBuffer else { return }
            let pts = sb.presentationTimeStamp
            writeQueue.async { self.handleFrame(pixels, pts) }
        case .audio:
            if let input = audioInput { writeQueue.async { self.handleAudio(sb, input) } }
        default:
            if let input = micInput { writeQueue.async { self.handleAudio(sb, input) } }
        }
    }

    private func slotTime(_ n: Int64) -> CMTime {
        CMTimeAdd(start!, CMTime(value: n, timescale: fps))
    }

    private func handleFrame(_ pixels: CVPixelBuffer, _ pts: CMTime) {
        guard !stopping, writer.status == .writing else { return }
        if start == nil {
            start = pts
            clockOffset = CMClockGetTime(CMClockGetHostTimeClock()).seconds - pts.seconds
            writer.startSession(atSourceTime: pts)
            startTicker()
            onFirstFrame?()
            onFirstFrame = nil
        }
        let n = Int64((CMTimeSubtract(pts, start!).seconds * Double(fps)).rounded())
        if let m = mask { paint(pixels, m) }
        lastBuffer = pixels
        if n <= lastSlot { stats.late += 1; return }   // its slot was already filled; newer pixels kept for the next one
        fill(through: n - 1)
        append(pixels, slot: n, repeated: false)
    }

    /// Where agentrecord's menu bar dot is, in global points (top-left origin). Display recordings only.
    func setMask(screenRect r: CGRect) {
        let m = target.screenArea.flatMap { Targets.mask(icon: r, area: $0, width: width, height: height) }
        writeQueue.async { self.mask = m }
    }

    /// Fill the masked box (420v: Y plane + interleaved CbCr plane) with the menu bar pixels just right
    /// of it (left of it is often macOS's own purple recording indicator), or left at the screen edge.
    private func paint(_ px: CVPixelBuffer, _ m: (x0: Int, x1: Int, y0: Int, y1: Int)) {
        guard CVPixelBufferGetPlaneCount(px) == 2,
              CVPixelBufferLockBaseAddress(px, []) == kCVReturnSuccess else { return }
        defer { CVPixelBufferUnlockBaseAddress(px, []) }
        if let y = CVPixelBufferGetBaseAddressOfPlane(px, 0)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(px, 0)
            let h = CVPixelBufferGetHeightOfPlane(px, 0), w = CVPixelBufferGetWidthOfPlane(px, 0)
            let src = m.x1 < w ? m.x1 : m.x0 - 1
            guard src >= 0 else { return }
            for row in m.y0..<min(m.y1, h) {
                let line = y + row * stride
                let v = line[src]
                memset(line + m.x0, Int32(v), min(m.x1, w) - m.x0)
            }
        }
        if let c = CVPixelBufferGetBaseAddressOfPlane(px, 1)?.assumingMemoryBound(to: UInt16.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(px, 1) / 2
            let h = CVPixelBufferGetHeightOfPlane(px, 1), w = CVPixelBufferGetWidthOfPlane(px, 1)
            let src = m.x1 / 2 < w ? m.x1 / 2 : m.x0 / 2 - 1
            guard src >= 0 else { return }
            for row in (m.y0 / 2)..<min(m.y1 / 2, h) {
                let line = c + row * stride
                let v = line[src]
                for col in (m.x0 / 2)..<min(m.x1 / 2, w) { line[col] = v }
            }
        }
    }

    /// Repeat the last frame into empty slots so the file has a constant frame rate.
    private func fill(through target: Int64) {
        guard let last = lastBuffer, target > lastSlot else { return }
        let maxBurst = Int64(fps) * 3
        if target - lastSlot > maxBurst {
            // Long pause (Mac asleep, capture restarted): leave a time jump instead of thousands of copies.
            stats.gaps += 1
            lastSlot = target - 1
        }
        var n = lastSlot + 1
        while n <= target {
            append(last, slot: n, repeated: true)
            n += 1
        }
    }

    private func append(_ pixels: CVPixelBuffer, slot: Int64, repeated: Bool) {
        lastSlot = slot
        guard videoInput.isReadyForMoreMediaData else { stats.dropped += 1; return }
        if adaptor.append(pixels, withPresentationTime: slotTime(slot)) {
            stats.frames += 1
            if repeated { stats.repeated += 1 }
        } else if writer.status == .failed {
            fail(CLIError("encoder failed: \(writer.error?.localizedDescription ?? "unknown error")"))
        }
    }

    private func currentSlot(lag: Int64) -> Int64 {
        let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds - clockOffset
        return Int64(floor((now - start!.seconds) * Double(fps))) - lag
    }

    private func startTicker() {
        let t = DispatchSource.makeTimerSource(queue: writeQueue)
        let interval = 1.0 / Double(fps)
        t.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
        t.setEventHandler { [weak self] in
            guard let self, !self.stopping, self.start != nil, !self.restarting else { return }
            // Two frames of slack so a real frame that's slightly late still gets its slot.
            self.fill(through: self.currentSlot(lag: 2))
        }
        t.resume()
        ticker = t
    }

    private func handleAudio(_ sb: CMSampleBuffer, _ input: AVAssetWriterInput) {
        guard !stopping, let start, writer.status == .writing,
              CMTimeCompare(sb.presentationTimeStamp, start) >= 0,
              input.isReadyForMoreMediaData else { return }
        input.append(sb)
    }

    // MARK: stopping

    /// Host-clock time of the first frame (video time 0), for lining up the pointer track.
    var startHostSeconds: Double? {
        writeQueue.sync { start.map { abs(clockOffset) < 0.5 ? $0.seconds : $0.seconds + clockOffset } }
    }

    /// Elapsed recorded seconds (safe from any thread).
    var elapsed: Double {
        writeQueue.sync { lastSlot < 0 ? 0 : Double(lastSlot + 1) / Double(fps) }
    }

    func stop() {
        writeQueue.async {
            guard !self.stopping else { return }
            self.stopping = true
            self.ticker?.cancel()
            if self.start != nil { self.fill(through: self.currentSlot(lag: 0)) }
            let s = self.stream
            self.stream = nil
            Task {
                try? await s?.stopCapture()
                self.writeQueue.async { self.finish(error: nil) }
            }
        }
    }

    private func fail(_ error: Error) {
        writeQueue.async {
            if !self.stopping {
                self.stopping = true
                self.ticker?.cancel()
                let s = self.stream
                self.stream = nil
                Task { try? await s?.stopCapture() }
            }
            self.finish(error: error)
        }
    }

    private func finish(error: Error?) {
        guard !finished else { return }
        finished = true
        guard start != nil, stats.frames > 0 else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            onFinished?(.failure(error ?? CLIError("no frames were captured")))
            return
        }
        let seconds = Double(lastSlot + 1) / Double(fps)
        videoInput.markAsFinished()
        audioInput?.markAsFinished()
        micInput?.markAsFinished()
        writer.endSession(atSourceTime: slotTime(lastSlot + 1))
        writer.finishWriting { [self] in
            if writer.status == .completed {
                // A stream error after frames were saved still leaves a good file; report it as a note.
                onFinished?(.success(seconds))
            } else {
                onFinished?(.failure(error ?? CLIError("couldn't finish the file: \(writer.error?.localizedDescription ?? "unknown")")))
            }
        }
    }

    // MARK: SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let code = (error as NSError).code
        if code == SCStreamError.Code.userStopped.rawValue {
            log("stopped from the macOS screen sharing menu")
            stop()
            return
        }
        log("capture stopped: \(error.localizedDescription)")
        writeQueue.async {
            guard !self.stopping else { return }
            guard self.stats.restarts < 5 else {
                self.log("giving up after 5 restarts, saving what was recorded")
                self.stop()
                return
            }
            self.stats.restarts += 1
            self.restarting = true
            self.stream = nil
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                do {
                    let t = try await Targets.resolve(self.options)
                    self.target = t
                    try await self.startStream(filter: t.filter)
                    self.log("capture restarted")
                    self.writeQueue.async { self.restarting = false }
                } catch {
                    self.log("couldn't restart (\(error)), saving what was recorded")
                    self.writeQueue.async { self.restarting = false }
                    self.stop()
                }
            }
        }
    }

    func log(_ s: String) {
        let f = ISO8601DateFormatter()
        FileHandle.standardError.write("[\(f.string(from: Date()))] \(s)\n".data(using: .utf8)!)
    }
}
