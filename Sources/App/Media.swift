import Foundation

/// What MediaInfo-lite (snoop_probe) found in a file or web address.
struct Probe: Decodable {
    struct Video: Decodable { var codec: String; var profile: String; var width: Int; var height: Int; var fps: Double; var bits: Int }
    struct Audio: Decodable { var codec: String; var profile: String; var channels: Int; var rate: Int; var lang: String; var title: String; var `default`: Int }
    var format: String
    var duration: Double
    var bitrate: Int64
    var video: Video?
    var audio: [Audio]
    var subtitles: Int

    static func run(_ input: String, headers: String? = nil) async -> Probe? {
        await Task.detached(priority: .userInitiated) {
            let ptr: UnsafeMutablePointer<CChar>? = input.withCString { inp in
                if let headers { return headers.withCString { snoop_probe(inp, $0) } }
                return snoop_probe(inp, nil)
            }
            guard let ptr else { return nil }
            defer { snoop_stream_free(ptr) }
            return try? JSONDecoder().decode(Probe.self, from: Data(String(cString: ptr).utf8))
        }.value
    }
}

extension Probe.Audio {
    var codecName: String {
        switch codec {
        case "aac": return profile.contains("HE") ? "HE-AAC" : "AAC"
        case "ac3": return "Dolby Digital"
        case "eac3": return "Dolby Digital Plus"
        case "truehd": return "Dolby TrueHD"
        case "dts": return profile.isEmpty ? "DTS" : profile
        case "mp3", "mp3float": return "MP3"
        case "flac": return "FLAC"
        case "opus": return "Opus"
        case "vorbis": return "Vorbis"
        default: return codec.hasPrefix("pcm") ? "PCM" : codec.uppercased()
        }
    }
    var channelName: String {
        switch channels {
        case 1: return "Mono"
        case 2: return "Stereo"
        case 6: return "5.1"
        case 8: return "7.1"
        default: return "\(channels) ch"
        }
    }
    var label: String {
        var parts = [codecName + " " + channelName]
        let lang = Locale.current.localizedString(forLanguageCode: self.lang) ?? (lang.isEmpty ? nil : lang.uppercased())
        if let lang, !self.lang.isEmpty, self.lang != "und" { parts.insert(lang, at: 0) }
        if !title.isEmpty { parts.append(title) }
        return parts.joined(separator: " · ")
    }
    /// Sound formats DLNA TVs commonly can't play.
    var tvMayNotPlay: Bool { ["dts", "truehd", "opus", "vorbis", "flac"].contains(codec) || codec.hasPrefix("pcm_s24") }
}

extension Probe.Video {
    var codecName: String {
        switch codec {
        case "h264": return "H.264"
        case "hevc": return "HEVC (H.265)"
        case "av1": return "AV1"
        case "vp9": return "VP9"
        case "mpeg4": return "MPEG-4 (DivX/Xvid)"
        case "mpeg2video": return "MPEG-2"
        default: return codec.uppercased()
        }
    }
    var sizeName: String {
        let h = min(width, height), w = max(width, height)
        return w >= 3800 ? "4K" : h >= 1080 ? "1080p" : h >= 720 ? "720p" : "\(h)p"
    }
}

/// Something to play on the TV.
struct CastMedia: Identifiable, Equatable {
    enum Source: Equatable {
        case file(URL)
        case web(URL, headers: [String: String])
    }
    let id = UUID()
    var title: String
    var source: Source
    var probe: Probe?

    static func == (a: CastMedia, b: CastMedia) -> Bool { a.id == b.id }

    var input: String {
        switch source {
        case .file(let url): return url.path
        case .web(let url, _): return url.absoluteString
        }
    }

    var headerString: String? {
        guard case .web(_, let h) = source, !h.isEmpty else { return nil }
        return h.map { "\($0.key): \($0.value)\r\n" }.joined()
    }

    var isAudioOnly: Bool { probe?.video == nil && !(probe?.audio.isEmpty ?? true) }

    var isHLS: Bool {
        if case .web(let url, _) = source { return url.pathExtension.lowercased() == "m3u8" || probe?.format == "hls" }
        return false
    }

    /// File type the TV is told about, with the extension for the address.
    var mime: (type: String, ext: String) {
        let ext: String = {
            switch source {
            case .file(let u): return u.pathExtension.lowercased()
            case .web(let u, _): return u.pathExtension.lowercased()
            }
        }()
        let f = probe?.format ?? ""
        if f.contains("mp4") || f.contains("mov") { return isAudioOnly ? ("audio/mp4", "m4a") : (ext == "mov" ? ("video/quicktime", "mov") : ("video/mp4", "mp4")) }
        if f.contains("matroska") { return ext == "webm" ? ("video/webm", "webm") : ("video/x-matroska", "mkv") }
        if f == "mpegts" { return ("video/mp2t", "ts") }
        if f == "avi" { return ("video/x-msvideo", "avi") }
        if f == "mp3" { return ("audio/mpeg", "mp3") }
        if f == "flac" { return ("audio/flac", "flac") }
        if f == "wav" { return ("audio/wav", "wav") }
        if f == "aac" { return ("audio/aac", "aac") }
        if f.contains("mpeg") { return ("video/mpeg", "mpg") }
        return ("video/mp4", ext.isEmpty ? "mp4" : ext)
    }
}

/// How to send the sound.
enum AudioMode: String, CaseIterable, Identifiable {
    case auto = "Auto", original = "Original", stereo = "Stereo (2.0)"
    var id: String { rawValue }
}

/// The plan for one cast: direct (TV reads the file and can seek) or live (stream made on the fly).
struct CastPlan {
    var audioTrack: Int
    var mode: AudioMode

    func stereo(for media: CastMedia) -> Bool {
        guard let a = media.probe?.audio, a.indices.contains(audioTrack) else { return false }
        switch mode {
        case .stereo: return true
        case .original: return false
        case .auto: return a[audioTrack].channels > 2 || a[audioTrack].tvMayNotPlay
        }
    }

    /// Live when mixing down, picking a non-default track, or for web streams (HLS) the TV can't read itself.
    func isLive(for media: CastMedia) -> Bool {
        if media.isHLS { return true }
        if stereo(for: media) { return true }
        let tracks = media.probe?.audio ?? []
        let defaultTrack = tracks.firstIndex { $0.default == 1 } ?? 0
        return tracks.count > 1 && audioTrack != defaultTrack
    }
}
