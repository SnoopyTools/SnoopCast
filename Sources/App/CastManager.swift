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
        if let selected { MirrorShared.save(selected) }   // for screen mirroring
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
            // iOS blocks the usual multicast search for sideloaded apps, so also knock on
            // every address on the Wi-Fi at the ports DLNA TVs use.
            async let sweep: Void = PortScan.sweep(found: found)
            let report = SSDP.search(timeout: 5, found: found)
            await sweep
            try? await Task.sleep(nanoseconds: 500_000_000)
            await MainActor.run {
                self.scanning = false
                if report.noWiFi {
                    self.scanProblem = "Your iPhone isn't on Wi-Fi. Join the same Wi-Fi as the TV."
                } else if report.localNetworkBlocked && self.renderers.isEmpty {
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

    @Published private(set) var addProgress: String?

    /// For TVs that don't answer the search: ask one address directly,
    /// or take a full description address (http://…/xxx.xml) from Windows.
    func add(ip input: String) async -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        addProgress = nil
        defer { addProgress = nil }
        if text.lowercased().hasPrefix("http"), let url = URL(string: text) {
            do { let r = try await Renderer.load(url); add(r); selected = r; return true }
            catch { scanProblem = Self.explain(error, host: url.host ?? text); return false }
        }
        let ip = text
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
        // The TV ignores direct searches: find its DLNA server's port, then its description.
        addProgress = "Looking for the TV's DLNA server…"
        if let url = await PortScan.findDescription(ip, ports: await Self.openPorts(ip, PortScan.likelyPorts)),
           let r = try? await Renderer.load(url) {
            add(r); selected = r; return true
        }
        let all = (1024...65535).map { UInt16($0) }.filter { !PortScan.likelyPorts.contains($0) }
        let open = await Self.openPorts(ip, all) { p in
            Task { @MainActor in self.addProgress = "Checking the TV's ports… \(Int(p * 100))%" }
        }
        addProgress = open.isEmpty ? nil : "Found \(open.count) open port\(open.count == 1 ? "" : "s"), asking for its description…"
        if let url = await PortScan.findDescription(ip, ports: open), let r = try? await Renderer.load(url) {
            add(r); selected = r; return true
        }
        // Explain why: blocked, wrong address, or a TV that hides its DLNA server.
        do {
            _ = try await Renderer.session.data(from: URL(string: "http://\(ip):\(open.first ?? 80)/")!)
            scanProblem = open.isEmpty
                ? "\(ip) answers but has no open network ports. Is that the TV's address, and is the TV fully on (not standby)?"
                : "\(ip) has open ports (\(open.prefix(8).map(String.init).joined(separator: ", "))) but none of them is a DLNA player. If Windows can cast to it, use the Windows tip below to get its exact address."
        } catch {
            scanProblem = Self.explain(error, host: ip, openPorts: open)
        }
        return false
    }

    private static func openPorts(_ ip: String, _ ports: [UInt16], progress: ((Double) -> Void)? = nil) async -> [UInt16] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: PortScan.openPorts(ip, ports: ports, progress: progress))
            }
        }
    }

    static func explain(_ error: Error, host: String, openPorts: [UInt16] = []) -> String {
        let ns = error as NSError
        let detail = "\(ns.userInfo)"
        if detail.contains("Local network prohibited") || detail.contains("local network") {
            return "iOS is blocking SnoopCast from your local network. Go to Settings › Privacy & Security › Local Network and turn on LiveContainer (or SnoopCast), then try again."
        }
        if ns.code == NSURLErrorTimedOut || ns.code == NSURLErrorCannotConnectToHost {
            return openPorts.isEmpty
                ? "Nothing answered at \(host). Check it's the TV's address (TV menu › Network), and that the TV is fully on."
                : "\(host) is there, but didn't give a DLNA description. Use the Windows tip below to get its exact address."
        }
        return "Couldn't reach \(host): \(error.localizedDescription)"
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
            try await tv.setURI(url, title: media.title, mime: mime, live: plan.isLive(for: media))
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
