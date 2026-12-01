import Foundation

#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CoreImage)
import CoreImage
#endif

/// `ScrcpyControlling` over the companion protocol. Mirrors the phone by
/// streaming its H.264 frames over the WebSocket, decoding them with
/// `CompanionVideoDecoder` (VideoToolbox, macOS), and rendering them in
/// the app's own mirror window (`MirrorView`) — there is no scrcpy
/// subprocess and no separate window.
///
/// Recording writes an MP4 to the same `~/Movies/MotoMirror/` path and
/// filename pattern the app already uses (the path comes from AppModel).
/// Screenshots come from the last decoded frame.
///
/// On Linux (no VideoToolbox) the session still starts and frames are
/// counted, but nothing is decoded or rendered — the macOS build on the
/// Air is where video is verified.
public actor CompanionMirrorController: ScrcpyControlling {
    private let client: CompanionClient
    private let actions: CompanionDeviceActions

    private var statusValue = ScrcpyStatus()
    private var logLines: [String] = []
    private var serial: String?
    private var session: CompanionSession?
    private var options: ScrcpyOptions?
    private var recordPath: String?
    private var screenSize: ScreenInfo?
    private var locked = false
    private var videoFramesReceived = 0
    private var audioFramesDropped = 0
    private var keyframeWatchdog: Task<Void, Never>?

    #if canImport(VideoToolbox)
    /// The most recent decoded frame, for screenshots.
    private(set) var lastPixelBuffer: CVPixelBuffer?

    /// Called with every decoded frame (macOS). AppModel wires this to the
    /// mirror window.
    public var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)?

    /// Sets the frame handler. Actor-isolated state can only be mutated
    /// from inside the actor, so callers use this instead of assigning
    /// `onFrame` directly.
    public func setOnFrame(_ handler: (@Sendable (CVPixelBuffer, CMTime) -> Void)?) {
        onFrame = handler
    }

    private let decoder = CompanionVideoDecoder()
    #endif
    #if canImport(AVFoundation)
    private var assetWriter: AVAssetWriter?
    private var writerInput: AVAssetWriterInput?
    private var writerInputAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var writerSessionStarted = false
    #endif

    public init(client: CompanionClient) {
        self.client = client
        self.actions = CompanionDeviceActions(client: client)
        #if canImport(VideoToolbox)
        decoder.onFrame = { [weak self] pixelBuffer, pts in
            guard let self else { return }
            Task { await self.handleDecodedFrame(pixelBuffer, pts: pts) }
        }
        decoder.onError = { [weak self] error in
            guard let self else { return }
            Task { await self.appendLog("Video decode error: \(error.localizedDescription)") }
        }
        #endif
    }

    public func version() async throws -> String {
        "motomirror-companion/\(CompanionProtocol.version) (no scrcpy)"
    }

    public func start(serial: String, options: ScrcpyOptions, recordPath: String?) async throws {
        guard statusValue.state != .running, statusValue.state != .starting else {
            throw MotoMirrorError.invalidInput("A companion mirror session is already running.")
        }
        statusValue = ScrcpyStatus(state: .starting, startedAt: Date())
        self.serial = serial
        self.options = options
        self.recordPath = recordPath
        logLines.removeAll()
        appendLog("Starting companion mirror for \(serial)…")

        let session = try await client.session(forSerial: serial)
        self.session = session

        // Best-effort unlock: wake the screen and ask the phone to dismiss
        // the keyguard. A secured lock screen cannot be silently unlocked;
        // the phone reports `locked` and the user unlocks it (or uses
        // Smart Lock / Extend Unlock with this Mac as a trusted device).
        do {
            let wakeID = UUID().uuidString
            let wakeResult = try await session.request(
                CompanionScreenRequest(id: wakeID, action: "wake"),
                id: wakeID,
                as: CompanionScreenResult.self,
                timeout: 10
            )
            try wakeResult.requireOK()
            locked = wakeResult.locked ?? false
            appendLog(locked
                ? "Phone screen is on but still locked. Unlock it on the phone (or use Smart Lock with this Mac as a trusted device)."
                : "Phone screen is on.")
        } catch {
            appendLog("Screen wake attempt failed (\(error.localizedDescription)); mirroring anyway.")
        }

        if let info = await session.deviceInfo {
            screenSize = info.screen.map {
                ScreenInfo(width: $0.width, height: $0.height, density: $0.density)
            }
            await actions.setScreen(screenSize)
        }

        // Route video frames to the decoder.
        await client.setFrameHandler { [weak self] frame in
            guard let self else { return }
            Task { await self.handleBinaryFrame(frame) }
        }

        let quality = CompanionQuality(options: options)
        let mirrorID = UUID().uuidString
        let mirrorResult = try await session.request(
            CompanionStartMirrorRequest(id: mirrorID, quality: quality, record: recordPath != nil),
            id: mirrorID,
            as: CompanionStartMirrorResult.self,
            timeout: 15
        )
        try mirrorResult.requireOK()
        if let width = mirrorResult.width, let height = mirrorResult.height {
            appendLog("Mirror stream is \(width)x\(height).")
        }

        statusValue = ScrcpyStatus(state: .running, startedAt: statusValue.startedAt)

        // If no keyframe arrives promptly, ask the phone for one.
        keyframeWatchdog = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await self.requestKeyframeIfNeeded()
        }
        appendLog("Companion mirror started.")
    }

    public func stop() async {
        keyframeWatchdog?.cancel()
        keyframeWatchdog = nil
        guard let session else {
            statusValue = ScrcpyStatus(state: .stopped)
            return
        }
        statusValue = ScrcpyStatus(state: .stopping, startedAt: statusValue.startedAt)
        await session.sendFireAndForget(CompanionIDRequest(type: "stop_mirror", id: UUID().uuidString))
        await client.setFrameHandler(nil)
        #if canImport(VideoToolbox)
        decoder.reset()
        #endif
        await finishRecording()
        statusValue = ScrcpyStatus(state: .stopped, startedAt: statusValue.startedAt)
        self.serial = nil
        self.session = nil
        appendLog("Companion mirror stopped.")
    }

    public func status() async -> ScrcpyStatus {
        // If the phone went away mid-mirror, surface it as a failure so
        // AppModel's reconnect flow kicks in (same as a scrcpy exit).
        if statusValue.isActive,
           let session,
           await session.isClosed {
            statusValue = ScrcpyStatus(
                state: .failed,
                startedAt: statusValue.startedAt,
                message: "The companion connection closed."
            )
        }
        return statusValue
    }

    public func logs() async -> [String] {
        logLines
    }

    // MARK: - Input forwarding (from MirrorView)

    /// The phone's screen size, for scaling mirror-window coordinates.
    public func screen() async -> ScreenInfo? {
        screenSize
    }

    public func isLocked() async -> Bool {
        locked
    }

    public func tap(x: Int, y: Int) async throws {
        guard let serial else { throw MotoMirrorError.deviceNotFound("any device") }
        try await actions.tap(serial: serial, x: x, y: y)
    }

    public func swipe(x1: Int, y1: Int, x2: Int, y2: Int, durationMS: Int) async throws {
        guard let serial else { throw MotoMirrorError.deviceNotFound("any device") }
        try await actions.swipe(serial: serial, x1: x1, y1: y1, x2: x2, y2: y2, durationMS: durationMS)
    }

    public func inputText(_ text: String) async throws {
        guard let serial else { throw MotoMirrorError.deviceNotFound("any device") }
        try await actions.inputText(serial: serial, text: text)
    }

    public func key(_ key: String) async throws {
        guard let serial else { throw MotoMirrorError.deviceNotFound("any device") }
        try await actions.key(serial: serial, key: key)
    }

    /// PNG of the last decoded frame, for `adb.screenshot`-equivalent use.
    /// Returns nil when no frame has been decoded yet (macOS only).
    #if canImport(AppKit)
    public func screenshotPNG() -> Data? {
        guard let pixelBuffer = lastPixelBuffer else { return nil }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let context = CIContext()
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        return rep.representation(using: .png, properties: [:])
    }
    #endif

    // MARK: - Private

    private func handleBinaryFrame(_ frame: CompanionBinaryFrame) async {
        switch frame {
        case .video:
            videoFramesReceived += 1
            #if canImport(VideoToolbox)
            _ = decoder.decode(frame)
            #else
            // Linux: no VideoToolbox; frames are counted, not decoded.
            break
            #endif
        case .audio:
            audioFramesDropped += 1
            if audioFramesDropped == 1 {
                appendLog("Audio frames are not played back in companion mode yet (v1).")
            }
        case .screenshot:
            break
        case .unknown:
            break
        }
    }

    #if canImport(VideoToolbox)
    private func handleDecodedFrame(_ pixelBuffer: CVPixelBuffer, pts: CMTime) async {
        lastPixelBuffer = pixelBuffer
        onFrame?(pixelBuffer, pts)
        await appendFrameToRecording(pixelBuffer, pts: pts)
    }
    #endif

    private func requestKeyframeIfNeeded() async {
        #if canImport(VideoToolbox)
        guard decoder.isWaitingForKeyframe else { return }
        #else
        guard videoFramesReceived == 0 else { return }
        #endif
        guard let session else { return }
        appendLog("No keyframe yet; asking the phone for one.")
        await session.sendFireAndForget(
            CompanionIDRequest(type: "keyframe", id: UUID().uuidString)
        )
    }

    private func appendLog(_ message: String) {
        logLines.append(message)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }

    // MARK: - Recording (AVFoundation, macOS only)

    #if canImport(AVFoundation)
    private func appendFrameToRecording(_ pixelBuffer: CVPixelBuffer, pts: CMTime) async {
        guard let recordPath else { return }
        if assetWriter == nil {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            setupRecording(path: recordPath, width: width, height: height)
        }
        guard let adaptor = writerInputAdaptor, let writer = assetWriter else { return }
        if !writerSessionStarted {
            writer.startSession(atSourceTime: pts)
            writerSessionStarted = true
        }
        guard adaptor.assetWriterInput.isReadyForMoreMediaData else { return }
        adaptor.append(pixelBuffer, withPresentationTime: pts)
    }

    private func setupRecording(path: String, width: Int, height: Int) {
        do {
            let url = URL(fileURLWithPath: path)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height
            ])
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else {
                appendLog("Recording could not start for \(path).")
                return
            }
            writer.add(input)
            writer.startWriting()
            assetWriter = writer
            writerInput = input
            writerInputAdaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input, sourcePixelBufferAttributes: nil
            )
            writerSessionStarted = false
            appendLog("Recording companion mirror to \(path).")
        } catch {
            appendLog("Recording could not start: \(error.localizedDescription)")
        }
    }

    private func finishRecording() async {
        guard let writer = assetWriter, let input = writerInput else { return }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status == .completed {
            appendLog("Recording saved.")
        } else {
            appendLog("Recording finished with status \(writer.status.rawValue).")
        }
        assetWriter = nil
        writerInput = nil
        writerInputAdaptor = nil
        writerSessionStarted = false
    }
    #else
    private func finishRecording() async {}
    #endif
}
