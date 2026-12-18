import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import VideoToolbox

/// Turns screen frames into H.264 (Annex B) for the TV: rotates landscape apps
/// upright, letterboxes everything into a fixed 1920×1080 picture (so the TV never
/// sees the size change) and encodes with the hardware encoder.
final class VideoEncoder {
    static let width = 1920
    static let height = 1080

    /// (Annex B access unit, PTS in 90 kHz, keyframe)
    var onFrame: ((Data, Int64, Bool) -> Void)?

    private var session: VTCompressionSession?
    private var transfer: VTPixelTransferSession?
    private var rotation: VTPixelRotationSession?
    private var pool: CVPixelBufferPool?
    private var rotatedPool: CVPixelBufferPool?
    private var rotatedSize = (w: 0, h: 0)
    private let queue = DispatchQueue(label: "snoopcast.video")
    private(set) var lastFrame: CVPixelBuffer?
    private(set) var lastEncode = DispatchTime.now()
    private var forceKeyframe = true

    init?() {
        var s: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: Int32(Self.width), height: Int32(Self.height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        guard status == noErr, let s else { return nil }
        session = s
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AllowFrameReordering: false,       // no B-frames: lower delay, PTS = DTS
            kVTCompressionPropertyKey_MaxKeyFrameInterval: 30,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: 1,    // a TV can start within a second
            kVTCompressionPropertyKey_AverageBitRate: 6_000_000,
            kVTCompressionPropertyKey_DataRateLimits: [1_250_000, 1] as CFArray,   // ≤ 10 Mb/s peaks
            kVTCompressionPropertyKey_ExpectedFrameRate: 30,
        ]
        for (k, v) in props { VTSessionSetProperty(s, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(s)

        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
        if let transfer {
            VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode, value: kVTScalingMode_Letterbox)
        }
        VTPixelRotationSessionCreate(allocator: nil, pixelRotationSessionOut: &rotation)
        pool = Self.makePool(width: Self.width, height: Self.height)
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        if let rotation { VTPixelRotationSessionInvalidate(rotation) }
    }

    private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var p: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary, attrs as CFDictionary, &p)
        return p
    }

    /// A new screen frame from ReplayKit.
    func encode(_ sample: CMSampleBuffer, orientation: CGImagePropertyOrientation) {
        guard let src = CMSampleBufferGetImageBuffer(sample) else { return }
        guard let frame = prepare(src, orientation: orientation) else { return }
        queue.async { self.lastFrame = frame }
        submit(frame, at: CMClockGetTime(CMClockGetHostTimeClock()))
    }

    /// Re-sends the last picture so the stream keeps flowing while the screen is still.
    func repeatLast() {
        queue.sync {
            guard let frame = lastFrame else { return }
            submit(frame, at: CMClockGetTime(CMClockGetHostTimeClock()))
        }
    }

    func requestKeyframe() { forceKeyframe = true }

    private func prepare(_ src: CVPixelBuffer, orientation: CGImagePropertyOrientation) -> CVPixelBuffer? {
        var input = src
        if let rotation, let angle = Self.rotation(for: orientation) {
            let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src)
            let swap = angle == kVTRotation_CW90 || angle == kVTRotation_CCW90
            let size = swap ? (h, w) : (w, h)
            if rotatedSize.w != size.0 || rotatedSize.h != size.1 || rotatedPool == nil {
                rotatedPool = Self.makePool(width: size.0, height: size.1)
                rotatedSize = (size.0, size.1)
            }
            var rotated: CVPixelBuffer?
            if let rotatedPool { CVPixelBufferPoolCreatePixelBuffer(nil, rotatedPool, &rotated) }
            if let rotated {
                VTSessionSetProperty(rotation, key: kVTPixelRotationPropertyKey_Rotation, value: angle)
                if VTPixelRotationSessionRotateImage(rotation, from: src, to: rotated) == noErr { input = rotated }
            }
        }
        var out: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out) == kCVReturnSuccess, let out, let transfer else { return nil }
        guard VTPixelTransferSessionTransferImage(transfer, from: input, to: out) == noErr else { return nil }
        return out
    }

    private static func rotation(for o: CGImagePropertyOrientation) -> CFString? {
        switch o {
        case .right, .rightMirrored: return kVTRotation_CW90     // stored 90° anticlockwise of upright
        case .left, .leftMirrored: return kVTRotation_CCW90
        case .down, .downMirrored: return kVTRotation_180
        default: return nil
        }
    }

    private func submit(_ frame: CVPixelBuffer, at time: CMTime) {
        guard let session else { return }
        lastEncode = .now()
        var props: CFDictionary?
        if forceKeyframe {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyframe = false
        }
        VTCompressionSessionEncodeFrame(session, imageBuffer: frame, presentationTimeStamp: time, duration: .invalid,
                                        frameProperties: props, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.emit(sample)
        }
    }

    private func emit(_ sample: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let startCode: [UInt8] = [0, 0, 0, 1]
        var out = Data(startCode + [0x09, 0xF0])          // access unit delimiter
        if keyframe, let format = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                               parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                      parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                      nalUnitHeaderLengthOut: nil) == noErr, let ptr {
                    out.append(contentsOf: startCode)
                    out.append(ptr, count: size)
                }
            }
        }
        // AVCC (4-byte lengths) to Annex B (start codes).
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &pointer) == noErr,
              let pointer else { return }
        var offset = 0
        pointer.withMemoryRebound(to: UInt8.self, capacity: length) { bytes in
            while offset + 4 <= length {
                let n = Int(bytes[offset]) << 24 | Int(bytes[offset + 1]) << 16 | Int(bytes[offset + 2]) << 8 | Int(bytes[offset + 3])
                offset += 4
                guard n > 0, offset + n <= length else { break }
                out.append(contentsOf: startCode)
                out.append(bytes + offset, count: n)
                offset += n
            }
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let ticks = Int64(CMTimeGetSeconds(pts) * 90_000)
        onFrame?(out, ticks, keyframe)
    }
}
