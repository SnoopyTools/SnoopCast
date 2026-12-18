import AVFoundation
import SwiftUI
import UIKit

/// Finds TVs, sends media to the chosen one and acts as its remote.
@MainActor
final class CastManager: ObservableObject {
    static let shared = CastManager()

    enum Phase: Equatable { case idle, starting, playing, paused, stopped, failed(String) }

    @Published private(set) var renderers: [Renderer] = []
    @Published private(set) var scanning = false
    @Published var selected: Renderer? { didSet { saveSelected() } }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var nowPlaying: CastMedia?
    @Published private(set) var plan: CastPlan?
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    @Published var volume: Double = -1
    @Published var message: String?
    /// Why the last search found nothing, if we can tell.
    @Published private(set) var scanProblem: String?

    private var liveOffset: Double = 0
    private var liveStart: Double = 0
    private var poller: Task<Void, Never>?
    private var scopedURL: URL?
    private var seekingUntil = Date.distantPast
    private let keepAlive = KeepAlive()

    var isCasting: Bool { nowPlaying != nil }
    var isLive: Bool { nowPlaying.flatMap { m in plan.map { $0.isLive(for: m) } } ?? false }

    private init() {
        if let data = UserDefaults.standard.data(forKey: "tv"), let tv = try? JSONDecoder().decode(Renderer.self, from: data) {
            selected = tv
            renderers = [tv]
        }
        MediaServer.shared.onLiveStart = { [weak self] _, actual in
            Task { @MainActor in self?.liveOffset = actual }
        }
        MediaServer.shared.onLiveError = { [weak self] msg in
            Task { @MainActor in
                guard let self, self.isCasting else { return }
                self.message = msg.isEmpty ? "The stream stopped." : msg
            }
        }
    }

    private func saveSelected() {
        if let selected, let data = try? JSONEncoder().encode(selected) { UserDefaults.standard.set(data, forKey: "tv") }
    }

    // MARK: Finding TVs

    func scan() {
        guard !scanning else { return }
        scanning = true
        let found: @Sendable (URL) -> Void = { url in
            Task {
                guard let r = try? await Renderer.load(url) else { return }
                await MainActor.run { self.add(r) }
            }
        }
        Task.detached {
            let report = SSDP.search(timeout: 5, found: found)
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await MainActor.run {
                self.scanning = false
                if report.noWiFi {
                    self.scanProblem = "Your iPhone isn't on Wi-Fi. Join the same Wi-Fi as the TV."
                } else if report.localNetworkBlocked {
                    self.scanProblem = "iOS is blocking SnoopCast from your local network. Go to Settings › Privacy & Security › Local Network and turn on LiveContainer (or SnoopCast, if you installed it directly), then tap refresh."
                } else if self.renderers.isEmpty {
                    self.scanProblem = report.replies == 0
                        ? "Nothing on your Wi-Fi answered (your iPhone is \(report.localIP ?? "?")). Check the TV is switched on and on the same network, or add it by IP address below."
                        : "Devices answered, but none of them is a TV that accepts videos. Try adding the TV by IP address below."
                } else {
                    self.scanProblem = nil
                }
            }
        }
    }

    /// For TVs that don't answer the search: ask one address directly.
    func add(ip: String) async -> Bool {
        let ip = ip.trimmingCharacters(in: .whitespaces)
        let urls: [URL] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var found: [URL] = []
                SSDP.search(timeout: 3, only: ip) { found.append($0) }
                cont.resume(returning: found)
            }
        }
        for url in urls {
            if let r = try? await Renderer.load(url) { add(r); selected = r; return true }
        }
        // Some TVs only answer on their description address: try the usual ones.
        for port in [49152, 49153, 1400, 8080, 9197, 55000, 7676] {
            for path in ["/description.xml", "/desc.xml", "/dmr.xml", "/rootDesc.xml", "/DeviceDescription.xml"] {
                if let url = URL(string: "http://\(ip):\(port)\(path)"), let r = try? await Renderer.load(url) {
                    add(r); selected = r; return true
                }
            }
        }
        return false
    }

    private func add(_ r: Renderer) {
        if let i = renderers.firstIndex(where: { $0.id == r.id }) { renderers[i] = r } else { renderers.append(r) }
        if selected == nil || selected?.id == r.id { selected = r }
    }

    // MARK: Casting

    func cast(_ media: CastMedia, plan: CastPlan, from start: Double = 0) async {
        guard let tv = selected else { message = "Choose your TV first."; return }
        await stopCurrent(keepScope: media.source == nowPlaying?.source)
        if case .file(let url) = media.source, scopedURL != url {
            if url.startAccessingSecurityScopedResource() { scopedURL = url }
        }
        nowPlaying = media
        self.plan = plan
        phase = .starting
        position = start
        duration = media.probe?.duration ?? 0
        liveOffset = start
        liveStart = start
        message = nil
        keepAlive.start()
        do {
            let url: URL
            let mime: String
            if plan.isLive(for: media) {
                url = try MediaServer.shared.publish(.live(input: media.input, headers: media.headerString,
                                                           audioNumber: plan.audioTrack, stereo: plan.stereo(for: media)),
                                                     ext: "ts", query: start > 0 ? "t=\(Int(start))" : nil)
                mime = "video/mp2t"
            } else {
                let m = media.mime
                switch media.source {
                case .file(let f): url = try MediaServer.shared.publish(.file(f, mime: m.type), ext: m.ext)
                case .web(let w, let h): url = try MediaServer.shared.publish(.remote(w, headers: h, mime: m.type), ext: m.ext)
                }
                mime = m.type
            }
            try? await tv.stop()
            try await tv.setURI(url, title: media.title, mime: mime)
            try await tv.play()
            if !plan.isLive(for: media), start > 1 { try? await tv.seek(to: start) }
            phase = .playing
            if volume < 0, let v = try? await tv.volume(), v >= 0 { volume = Double(v) }
            startPolling()
        } catch {
            phase = .failed(error.localizedDescription)
            message = "Couldn't play on \(tv.name): \(error.localizedDescription)"
            keepAlive.stop()
        }
    }

    func togglePlay() {
        guard let tv = selected else { return }
        Task {
            do {
                if phase == .playing { try await tv.pause(); phase = .paused }
                else { try await tv.play(); phase = .playing }
            } catch { message = error.localizedDescription }
        }
    }

    func seek(to seconds: Double) {
        guard let tv = selected, let media = nowPlaying, let plan else { return }
        let target = max(0, duration > 0 ? min(seconds, duration - 2) : seconds)
        position = target
        seekingUntil = Date().addingTimeInterval(3)
        Task {
            if isLive {
                // The stream is made on the fly, so restart it at the new point.
                await cast(media, plan: plan, from: target)
            } else {
                do { try await tv.seek(to: target) } catch { message = "This TV didn't accept the jump." }
            }
        }
    }

    func skip(_ seconds: Double) { seek(to: position + seconds) }

    func setVolume(_ v: Double) {
        volume = v
        guard let tv = selected else { return }
        Task { try? await tv.setVolume(Int(v)) }
    }

    func stop() {
        Task { await stopCurrent(keepScope: false) }
    }

    private func stopCurrent(keepScope: Bool) async {
        poller?.cancel()
        poller = nil
        MediaServer.shared.cancelLive()
        if nowPlaying != nil, let tv = selected { try? await tv.stop() }
        if !keepScope, let url = scopedURL { url.stopAccessingSecurityScopedResource(); scopedURL = nil }
        if !keepScope { nowPlaying = nil; phase = .idle; keepAlive.stop() }
    }

    private func startPolling() {
        poller?.cancel()
        poller = Task { [weak self] in
            var idleCount = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let tv = self.selected, self.nowPlaying != nil else { return }
                guard let state = try? await tv.state() else { continue }
                if Date() > self.seekingUntil, let p = try? await tv.position() {
                    self.position = (self.isLive ? self.liveOffset : 0) + p.0
                    if self.duration <= 0, p.1 > 0 { self.duration = p.1 }
                }
                switch state {
                case "PLAYING": self.phase = .playing; idleCount = 0
                case "PAUSED_PLAYBACK": self.phase = .paused
                case "STOPPED", "NO_MEDIA_PRESENT":
                    idleCount += 1
                    // Stopped for a few seconds after playing: finished, or stopped with the TV remote.
                    if idleCount >= 4, self.phase != .starting {
                        self.phase = .stopped
                        await self.stopCurrent(keepScope: false)
                        return
                    }
                default: break
                }
            }
        }
    }
}

/// Plays silence so iOS keeps SnoopCast (and its media server) running while casting.
final class KeepAlive {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    func start() {
        guard engine == nil else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
            try AVAudioSession.sharedInstance().setActive(true)
            let engine = AVAudioEngine(), player = AVAudioPlayerNode()
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100) else { return }
            buffer.frameLength = 44100
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            self.engine = engine
            self.player = player
        } catch {
            engine = nil
        }
    }

    func stop() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
