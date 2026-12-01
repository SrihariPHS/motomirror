import Foundation

#if canImport(VideoToolbox)
import CoreMedia
import CoreVideo
import VideoToolbox

/// Decodes companion H.264 Annex B video frames (`0x01` binary frames)
/// into `CVPixelBuffer`s with VideoToolbox.
///
/// The phone sends Annex B (start codes); VideoToolbox wants AVCC
/// (4-byte length prefixes), so each frame is converted before decode.
/// SPS/PPS ride in every keyframe, so the format description (and the
/// session) is (re)built from the first keyframe and whenever the
/// parameter sets change. Frames that arrive before any keyframe are
/// dropped — the controller asks the phone for a keyframe in that case.
///
/// macOS only (`#if canImport(VideoToolbox)`); the pure Annex B splitting
/// lives in `CompanionVideoFraming` and is unit-testable on Linux.
public final class CompanionVideoDecoder: @unchecked Sendable {
    /// Called on every decoded frame (on a VideoToolbox thread).
    /// Set before the first `decode(_:)` call; do not change mid-stream.
    public var onFrame: (@Sendable (CVPixelBuffer, CMTime) -> Void)?

    /// Called when the decoder hits an unrecoverable error.
    public var onError: (@Sendable (Error) -> Void)?

    private let lock = NSLock()
    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var currentSPS: Data?
    private var currentPPS: Data?
    private var waitingForKeyframe = true

    private(set) var framesDecoded = 0
    private(set) var framesDropped = 0

    public init() {}

    deinit {
        lock.lock()
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        lock.unlock()
    }

    /// The stream dimensions once a format description exists.
    public var dimensions: (width: Int, height: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let formatDescription else { return nil }
        let dims = CMVideoFormatDescriptionGetDimensions(formatDescription)
        return (width: Int(dims.width), height: Int(dims.height))
    }

    /// True while no keyframe has been decoded yet. The controller uses
    /// this to decide whether to send a `keyframe` request to the phone.
    public var isWaitingForKeyframe: Bool {
        lock.lock()
        defer { lock.unlock() }
        return waitingForKeyframe
    }

    /// Decodes one binary frame. Returns `true` when the frame was
    /// submitted to VideoToolbox, `false` when it was dropped (not a video
    /// frame, or no keyframe yet).
    @discardableResult
    public func decode(_ frame: CompanionBinaryFrame) -> Bool {
        guard case .video(let timestampMs, let isKeyframe, let nalUnits) = frame else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        if waitingForKeyframe, !isKeyframe {
            framesDropped += 1
            return false
        }
        let units = CompanionVideoFraming.splitNALUnits(nalUnits)
        guard !units.isEmpty else {
            framesDropped += 1
            return false
        }
        let (sps, pps) = CompanionVideoFraming.parameterSets(units)
        if let sps, let pps, sps != currentSPS || pps != currentPPS {
            guard rebuildSession(sps: sps, pps: pps) else {
                framesDropped += 1
                return false
            }
        }
        guard let session else {
            framesDropped += 1
            return false
        }
        guard let sampleBuffer = makeSampleBuffer(
            units: units,
            timestampMs: timestampMs,
            isKeyframe: isKeyframe
        ) else {
            framesDropped += 1
            return false
        }
        // Synchronous decode: the output callback fires before this returns,
        // so frames stay in order.
        var infoFlags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: [],
            frameRefcon: nil,
            infoFlagsOut: &infoFlags
        )
        guard status == noErr else {
            framesDropped += 1
            onError?(CompanionError(
                code: .badInput,
                message: "VideoToolbox decode failed with status \(status)."
            ))
            return false
        }
        waitingForKeyframe = false
        return true
    }

    /// Tears the session down. The next keyframe rebuilds it.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDescription = nil
        currentSPS = nil
        currentPPS = nil
        waitingForKeyframe = true
    }

    // MARK: - Private (called with `lock` held)

    private func rebuildSession(sps: Data, pps: Data) -> Bool {
        if let session {
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        guard let formatDescription = makeFormatDescription(sps: sps, pps: pps) else {
            return false
        }
        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: Self.outputCallback,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var newSession: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: nil,
            imageBufferAttributes: nil,
            outputCallback: &callbackRecord,
            decompressionSessionOut: &newSession
        )
        guard status == noErr, let newSession else {
            onError?(CompanionError(
                code: .badInput,
                message: "VideoToolbox session creation failed with status \(status)."
            ))
            return false
        }
        session = newSession
        self.formatDescription = formatDescription
        currentSPS = sps
        currentPPS = pps
        return true
    }

    private func makeFormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var formatDescription: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { spsBytes in
            pps.withUnsafeBytes { ppsBytes in
                guard let spsBase = spsBytes.baseAddress,
                      let ppsBase = ppsBytes.baseAddress
                else { return kCMFormatDescriptionError_InvalidParameter }
                var pointers: [UnsafePointer<UInt8>] = [
                    spsBase.assumingMemoryBound(to: UInt8.self),
                    ppsBase.assumingMemoryBound(to: UInt8.self)
                ]
                var sizes = [sps.count, pps.count]
                return pointers.withUnsafeMutableBufferPointer { pointerBuffer in
                    sizes.withUnsafeMutableBufferPointer { sizeBuffer in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: pointerBuffer.baseAddress!,
                            parameterSetSizes: sizeBuffer.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &formatDescription
                        )
                    }
                }
            }
        }
        guard status == noErr else { return nil }
        return formatDescription
    }

    /// Converts Annex B NAL units to AVCC (4-byte big-endian length prefix
    /// per unit) and wraps them in a `CMSampleBuffer`.
    private func makeSampleBuffer(
        units: [Data],
        timestampMs: UInt32,
        isKeyframe: Bool
    ) -> CMSampleBuffer? {
        guard let formatDescription else { return nil }
        var avcc = Data()
        avcc.reserveCapacity(units.reduce(0) { $0 + $1.count + 4 })
        for unit in units {
            var length = UInt32(unit.count).bigEndian
            avcc.append(Data(bytes: &length, count: 4))
            avcc.append(unit)
        }
        var blockBuffer: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: avcc.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr, let blockBuffer else { return nil }
        status = avcc.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: avcc.count
            )
        }
        guard status == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(timestampMs), timescale: 1000),
            decodeTimeStamp: .invalid
        )
        var sampleSize = avcc.count
        var sampleBuffer: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }
        // Mark keyframes as sync samples so the decoder can resync.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_NotSync] = !isKeyframe
        }
        return sampleBuffer
    }

    private func frameDecoded(imageBuffer: CVImageBuffer, pts: CMTime) {
        framesDecoded += 1
        onFrame?(imageBuffer as CVPixelBuffer, pts)
    }

    private static let outputCallback: VTDecompressionOutputCallback = {
        refCon, _, status, _, imageBuffer, pts, _ in
        guard status == noErr, let imageBuffer, let refCon else { return }
        let decoder = Unmanaged<CompanionVideoDecoder>.fromOpaque(refCon).takeUnretainedValue()
        decoder.frameDecoded(imageBuffer: imageBuffer, pts: pts)
    }
}

#endif
