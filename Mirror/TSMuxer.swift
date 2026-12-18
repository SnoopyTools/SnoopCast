import Foundation

/// A small MPEG-TS muxer for the live screen stream: one H.264 video track and
/// one AAC (ADTS) audio track. Timestamps are in 90 kHz units.
final class TSMuxer {
    static let packetSize = 188
    let videoPID: UInt16 = 0x0100
    let audioPID: UInt16 = 0x0101
    let pmtPID: UInt16 = 0x1000
    private var counters: [UInt16: UInt8] = [:]

    // MARK: Public

    /// PAT + PMT. Sent before every keyframe so a TV can join at any keyframe.
    func tables() -> Data {
        var out = Data()
        out.append(section(pid: 0x0000, table: pat()))
        out.append(section(pid: pmtPID, table: pmt()))
        return out
    }

    /// One video access unit in Annex B form (start codes). DTS = PTS (no B-frames).
    func video(_ annexB: Data, pts: Int64, keyframe: Bool) -> Data {
        var out = Data()
        if keyframe { out.append(tables()) }
        let pes = pesPacket(streamID: 0xE0, payload: annexB, pts: pts, bounded: false)
        out.append(packetize(pid: videoPID, pes: pes, pcr: pts - 9000, randomAccess: keyframe))
        return out
    }

    /// One AAC frame with its ADTS header.
    func audio(_ adts: Data, pts: Int64) -> Data {
        let pes = pesPacket(streamID: 0xC0, payload: adts, pts: pts, bounded: true)
        return packetize(pid: audioPID, pes: pes, pcr: nil, randomAccess: false)
    }

    // MARK: Tables

    private func pat() -> [UInt8] {
        var t: [UInt8] = [0x00]                         // table_id
        let body: [UInt8] = [0x00, 0x01, 0xC1, 0x00, 0x00,   // transport_stream_id 1, version 0, current, section 0/0
                             0x00, 0x01, 0xE0 | UInt8(pmtPID >> 8), UInt8(pmtPID & 0xFF)]  // program 1 -> PMT PID
        t += lengthAndBody(body)
        return t
    }

    private func pmt() -> [UInt8] {
        var t: [UInt8] = [0x02]
        var body: [UInt8] = [0x00, 0x01, 0xC1, 0x00, 0x00,  // program 1, version 0, current
                             0xE0 | UInt8(videoPID >> 8), UInt8(videoPID & 0xFF),   // PCR PID
                             0xF0, 0x00]                                           // no program info
        body += [0x1B, 0xE0 | UInt8(videoPID >> 8), UInt8(videoPID & 0xFF), 0xF0, 0x00]  // H.264
        body += [0x0F, 0xE0 | UInt8(audioPID >> 8), UInt8(audioPID & 0xFF), 0xF0, 0x00]  // AAC ADTS
        t += lengthAndBody(body)
        return t
    }

    /// section_length (incl. CRC) + body + CRC32.
    private func lengthAndBody(_ body: [UInt8]) -> [UInt8] {
        let length = body.count + 4
        var head: [UInt8] = [0xB0 | UInt8((length >> 8) & 0x0F), UInt8(length & 0xFF)]
        head += body
        return head
    }

    private func section(pid: UInt16, table: [UInt8]) -> Data {
        let crc = Self.crc32(table)
        var payload: [UInt8] = [0x00] + table              // pointer_field
        payload += [UInt8(crc >> 24), UInt8((crc >> 16) & 0xFF), UInt8((crc >> 8) & 0xFF), UInt8(crc & 0xFF)]
        var p = header(pid: pid, start: true, adaptation: false)
        p += payload
        p += [UInt8](repeating: 0xFF, count: Self.packetSize - p.count)
        return Data(p)
    }

    // MARK: PES

    private func pesPacket(streamID: UInt8, payload: Data, pts: Int64, bounded: Bool) -> Data {
        var h: [UInt8] = [0x00, 0x00, 0x01, streamID]
        let headerData = 5                                  // PTS only
        let length = bounded ? payload.count + 3 + headerData : 0
        h += [UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)]
        h += [0x80, 0x80, UInt8(headerData)]               // marker bits, PTS present
        h += Self.timestamp(pts, prefix: 0x2)
        var d = Data(h)
        d.append(payload)
        return d
    }

    static func timestamp(_ t: Int64, prefix: UInt8) -> [UInt8] {
        let v = UInt64(t & 0x1_FFFF_FFFF)
        return [
            (prefix << 4) | UInt8((v >> 29) & 0x0E) | 0x01,
            UInt8((v >> 22) & 0xFF),
            UInt8((v >> 14) & 0xFE) | 0x01,
            UInt8((v >> 7) & 0xFF),
            UInt8((v << 1) & 0xFE) | 0x01,
        ]
    }

    // MARK: Packets

    private func header(pid: UInt16, start: Bool, adaptation: Bool) -> [UInt8] {
        let cc = counters[pid, default: 0]
        counters[pid] = (cc + 1) & 0x0F
        return [0x47,
                (start ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F),
                UInt8(pid & 0xFF),
                (adaptation ? 0x30 : 0x10) | cc]
    }

    private func packetize(pid: UInt16, pes: Data, pcr: Int64?, randomAccess: Bool) -> Data {
        let bytes = [UInt8](pes)
        var out = Data(capacity: (bytes.count / 184 + 2) * Self.packetSize)
        var offset = 0
        var first = true
        while offset < bytes.count {
            // Adaptation field contents (without its length byte), or nil for none.
            var af: [UInt8]? = nil
            if first && (pcr != nil || randomAccess) {
                var flags: UInt8 = randomAccess ? 0x40 : 0
                var field: [UInt8] = []
                if let pcr {
                    flags |= 0x10
                    let base = UInt64(max(0, pcr)) & 0x1_FFFF_FFFF
                    field = [UInt8((base >> 25) & 0xFF), UInt8((base >> 17) & 0xFF), UInt8((base >> 9) & 0xFF),
                             UInt8((base >> 1) & 0xFF), UInt8((base & 1) << 7) | 0x7E, 0x00]
                }
                af = [flags] + field
            }
            let remaining = bytes.count - offset
            let room = 184 - (af.map { $0.count + 1 } ?? 0)
            if remaining < room {
                // Short last packet: fill the gap with adaptation-field stuffing.
                let gap = room - remaining
                if var a = af {
                    a += [UInt8](repeating: 0xFF, count: gap)
                    af = a
                } else if gap == 1 {
                    af = []                                   // just the length byte (0)
                } else {
                    af = [0x00] + [UInt8](repeating: 0xFF, count: gap - 2)
                }
            }
            let take = min(remaining, 184 - (af.map { $0.count + 1 } ?? 0))
            var p = header(pid: pid, start: first, adaptation: af != nil)
            if let a = af {
                p.append(UInt8(a.count))
                p += a
            }
            p += bytes[offset..<offset + take]
            offset += take
            out.append(contentsOf: p)
            first = false
        }
        return out
    }

    // MARK: CRC

    private static let crcTable: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i) << 24
        for _ in 0..<8 { c = (c & 0x8000_0000) != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
        return c
    }

    static func crc32(_ data: [UInt8]) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in data { crc = (crc << 8) ^ crcTable[Int(((crc >> 24) ^ UInt32(b)) & 0xFF)] }
        return crc
    }
}

/// Wraps a raw AAC-LC frame in an ADTS header.
enum ADTS {
    static func wrap(_ aac: Data, sampleRate: Int, channels: Int) -> Data {
        let rates = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let srIndex = UInt8(rates.firstIndex(of: sampleRate) ?? 3)
        let length = aac.count + 7
        let ch = UInt8(channels)
        var h = [UInt8](repeating: 0, count: 7)
        h[0] = 0xFF
        h[1] = 0xF1                                   // MPEG-4, no CRC
        h[2] = (1 << 6) | (srIndex << 2) | (ch >> 2)  // profile LC (1 = profile-1)
        h[3] = ((ch & 3) << 6) | UInt8((length >> 11) & 0x03)
        h[4] = UInt8((length >> 3) & 0xFF)
        h[5] = UInt8((length & 7) << 5) | 0x1F
        h[6] = 0xFC
        var d = Data(h)
        d.append(aac)
        return d
    }
}
