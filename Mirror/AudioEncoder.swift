import AudioToolbox
import CoreMedia
import Foundation

/// Turns the phone's app audio into AAC (ADTS) for the TV. The stream always has
/// sound: when apps are silent (ReplayKit sends nothing) it fills in silence, so
/// the TV never waits for audio. Everything is converted to 48 kHz stereo.
final class AudioEncoder {
    static let rate = 48000
    static let frameSamples = 1024

    /// (ADTS frame, PTS in 90 kHz)
    var onFrame: ((Data, Int64) -> Void)?

    private var converter: AudioConverterRef?
    private let lock = NSLock()
    private var pcm: [Float] = []             // interleaved stereo, 48 kHz, waiting to be encoded
    private var framesSent: Int64 = 0
    private var startTicks: Int64 = 0         // 90 kHz timestamp of the first audio frame
    private var resamplePos: Double = 0       // fractional read position across buffers
    private var lastL: Float = 0, lastR: Float = 0

    init?() {
        var input = AudioStreamBasicDescription(
            mSampleRate: Double(Self.rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var output = AudioStreamBasicDescription(
            mSampleRate: Double(Self.rate), mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
            mBytesPerPacket: 0, mFramesPerPacket: UInt32(Self.frameSamples), mBytesPerFrame: 0,
            mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard AudioConverterNew(&input, &output, &converter) == noErr, let converter else { return nil }
        var bitrate: UInt32 = 160_000
        AudioConverterSetProperty(converter, kAudioConverterEncodeBitRate, UInt32(MemoryLayout<UInt32>.size), &bitrate)
    }

    deinit { if let converter { AudioConverterDispose(converter) } }

    func start(atTicks ticks: Int64) {
        lock.lock(); startTicks = ticks; framesSent = 0; lock.unlock()
    }

    /// App audio from ReplayKit (any rate, 16-bit or float, any byte order).
    func append(_ sample: CMSampleBuffer) {
        guard let format = CMSampleBufferGetFormatDescription(sample),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(format) else { return }
        let asbd = asbdPtr.pointee
        var blockOut: CMBlockBuffer?
        var list = AudioBufferList()
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sample, bufferListSizeNeededOut: nil, bufferListOut: &list, bufferListSize: MemoryLayout<AudioBufferList>.size,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0, blockBufferOut: &blockOut) == noErr,
              let data = list.mBuffers.mData else { return }
        let channels = Int(max(1, asbd.mChannelsPerFrame))
        let isFloat = asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let bigEndian = asbd.mFormatFlags & kAudioFormatFlagIsBigEndian != 0
        let bytes = Int(list.mBuffers.mDataByteSize)
        let frames = bytes / (isFloat ? 4 : 2) / channels
        guard frames > 0 else { return }

        func sampleAt(_ frame: Int, _ ch: Int) -> Float {
            let idx = frame * channels + min(ch, channels - 1)
            if isFloat {
                var bits = data.load(fromByteOffset: idx * 4, as: UInt32.self)
                if bigEndian { bits = bits.byteSwapped }
                return Float(bitPattern: bits)
            }
            var v = data.load(fromByteOffset: idx * 2, as: Int16.self)
            if bigEndian { v = v.byteSwapped }
            return Float(v) / 32768
        }

        // Linear resample to 48 kHz stereo.
        let step = asbd.mSampleRate / Double(Self.rate)
        var out: [Float] = []
        out.reserveCapacity(Int(Double(frames) / step + 2) * 2)
        var pos = resamplePos
        while pos < Double(frames) {
            let i = Int(pos), f = Float(pos - Double(i))
            let l0 = i == 0 && pos < 1 ? lastL : sampleAt(max(0, i - 1), 0)
            let r0 = i == 0 && pos < 1 ? lastR : sampleAt(max(0, i - 1), 1)
            let l1 = sampleAt(i, 0), r1 = sampleAt(i, 1)
            out.append(l0 + (l1 - l0) * f)
            out.append(r0 + (r1 - r0) * f)
            pos += step
        }
        resamplePos = pos - Double(frames)
        lastL = sampleAt(frames - 1, 0)
        lastR = sampleAt(frames - 1, 1)

        lock.lock()
        pcm += out
        // Never let audio fall more than half a second behind.
        let maxSamples = Self.rate      // 0.5 s stereo
        if pcm.count > maxSamples { pcm.removeFirst(pcm.count - maxSamples) }
        lock.unlock()
    }

    /// Encodes every AAC frame that is due by `nowTicks`, using silence where apps sent no audio.
    func pump(nowTicks: Int64) {
        guard let converter else { return }
        lock.lock()
        let ticksPerFrame = Int64(Self.frameSamples) * 90_000 / Int64(Self.rate)   // 1920
        var due: [(pcm: [Float], pts: Int64)] = []
        while startTicks + (framesSent + 1) * ticksPerFrame <= nowTicks {
            let need = Self.frameSamples * 2
            var chunk: [Float]
            if pcm.count >= need {
                chunk = Array(pcm[0..<need]); pcm.removeFirst(need)
            } else {
                chunk = pcm + [Float](repeating: 0, count: need - pcm.count); pcm.removeAll()
            }
            due.append((chunk, startTicks + framesSent * ticksPerFrame))
            framesSent += 1
        }
        lock.unlock()
        for (chunk, pts) in due {
            if let aac = encode(chunk, converter) {
                onFrame?(ADTS.wrap(aac, sampleRate: Self.rate, channels: 2), pts)
            }
        }
    }

    /// PCM handed to the converter; kept in its own memory because the converter reads it after the callback returns.
    private final class Feed {
        let buffer: UnsafeMutablePointer<Float>
        let count: Int
        var used = false
        init(_ s: [Float]) {
            count = s.count
            buffer = .allocate(capacity: s.count)
            buffer.initialize(from: s, count: s.count)
        }
        deinit { buffer.deallocate() }
    }

    private func encode(_ chunk: [Float], _ converter: AudioConverterRef) -> Data? {
        let feed = Feed(chunk)
        var outBytes = [UInt8](repeating: 0, count: 4096)
        var packets: UInt32 = 1
        var packetDesc = AudioStreamPacketDescription()
        let status: OSStatus = outBytes.withUnsafeMutableBytes { raw in
            var outList = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            return withUnsafeMutablePointer(to: &packetDesc) { descPtr in
                AudioConverterFillComplexBuffer(converter, { _, ioPackets, ioData, _, user in
                    let feed = Unmanaged<Feed>.fromOpaque(user!).takeUnretainedValue()
                    if feed.used { ioPackets.pointee = 0; return 1 }       // "no more data for now"
                    feed.used = true
                    ioPackets.pointee = UInt32(feed.count / 2)
                    ioData.pointee.mNumberBuffers = 1
                    ioData.pointee.mBuffers.mNumberChannels = 2
                    ioData.pointee.mBuffers.mDataByteSize = UInt32(feed.count * MemoryLayout<Float>.size)
                    ioData.pointee.mBuffers.mData = UnsafeMutableRawPointer(feed.buffer)
                    return noErr
                }, Unmanaged.passUnretained(feed).toOpaque(), &packets, &outList, descPtr)
            }
        }
        withExtendedLifetime(feed) {}
        guard (status == noErr || status == 1), packets > 0 else { return nil }
        let size = Int(packetDesc.mDataByteSize)
        guard size > 0 else { return nil }
        return Data(outBytes[Int(packetDesc.mStartOffset)..<Int(packetDesc.mStartOffset) + size])
    }
}
