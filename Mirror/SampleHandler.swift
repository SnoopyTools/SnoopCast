import CoreMedia
import Foundation
import ImageIO
import ReplayKit

/// The screen-mirroring extension. iOS starts it when you tap Start Broadcast and
/// feeds it the screen and app sound; it encodes them, serves a live stream and
/// tells the TV to play it.
final class SampleHandler: RPBroadcastSampleHandler {
    private var video: VideoEncoder?
    private var audio: AudioEncoder?
    private let muxer = TSMuxer()
    private let server = MirrorServer()
    private let muxQueue = DispatchQueue(label: "snoopcast.mux")
    private var tv: Renderer?
    private var baseTime: Double = 0              // host-clock seconds at the start
    private var timer: DispatchSourceTimer?
    private var finished = false

    /// Output timestamps start one second in, so audio and video are always positive.
    private func ticks(_ seconds: Double) -> Int64 { Int64((seconds - baseTime + 1) * 90_000) }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        baseTime = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
        guard let v = VideoEncoder(), let a = AudioEncoder() else {
            fail("This iPhone's video encoder couldn't start.")
            return
        }
        video = v
        audio = a
        a.start(atTicks: ticks(baseTime))
        v.onFrame = { [weak self] data, pts, key in
            guard let self else { return }
            let t = pts - Int64((self.baseTime - 1) * 90_000)
            self.muxQueue.async { self.server.send(self.muxer.video(data, pts: t, keyframe: key), keyframe: key) }
        }
        a.onFrame = { [weak self] data, pts in
            guard let self else { return }
            self.muxQueue.async { self.server.send(self.muxer.audio(data, pts: pts), keyframe: false) }
        }
        do { try server.start() } catch {
            fail("Couldn't start the stream for the TV.")
            return
        }
        server.onClientCount = { [weak self] n in
            if n > 0 { self?.video?.requestKeyframe(); MirrorShared.post(MirrorShared.playingNote) }
        }

        // Steady clock: audio every ~20 ms, and repeat the picture when the screen is still.
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "snoopcast.clock"))
        t.schedule(deadline: .now(), repeating: .milliseconds(20))
        t.setEventHandler { [weak self] in
            guard let self, let video = self.video else { return }
            let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
            self.audio?.pump(nowTicks: self.ticks(now))
            if DispatchTime.now().uptimeNanoseconds - video.lastEncode.uptimeNanoseconds > 150_000_000 { video.repeatLast() }
        }
        t.resume()
        timer = t

        MirrorShared.observe(MirrorShared.stopNote) { [weak self] in
            self?.fail("Mirroring stopped from SnoopCast.")
        }
        MirrorShared.post(MirrorShared.startedNote)
        Task { await connectTV() }
    }

    /// Finds the TV chosen in SnoopCast (or the first one on the Wi-Fi) and starts playback.
    private func connectTV() async {
        var found = MirrorShared.load()
        if let saved = found, (try? await Renderer.load(saved.location)) == nil { found = nil }
        if found == nil {
            // Not reachable at its old address: look for it (or any TV) on the Wi-Fi.
            let wanted = MirrorShared.load()?.id
            var locations: [URL] = []
            let lock = NSLock()
            await PortScan.sweep { url in lock.lock(); locations.append(url); lock.unlock() }
            for url in locations {
                if let r = try? await Renderer.load(url), wanted == nil || r.id == wanted || found == nil { found = r }
            }
        }
        guard let tv = found else {
            fail("No TV found. Open SnoopCast, choose your TV, then start mirroring again.")
            return
        }
        self.tv = tv
        try? await Task.sleep(nanoseconds: 1_200_000_000)     // let the first second of stream build up
        guard !finished, let url = server.url else { return }
        do {
            try? await tv.stop()
            try await tv.setURI(url, title: "iPhone Screen", mime: "video/mp2t", live: true)
            try await tv.play()
        } catch {
            fail("\(tv.name) didn't accept the stream: \(error.localizedDescription)")
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        switch sampleBufferType {
        case .video:
            var orientation = CGImagePropertyOrientation.up
            if let raw = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
               let o = CGImagePropertyOrientation(rawValue: raw.uint32Value) {
                orientation = o
            }
            video?.encode(sampleBuffer, orientation: orientation)
        case .audioApp:
            audio?.append(sampleBuffer)
        default:
            break   // microphone not used
        }
    }

    override func broadcastPaused() {}
    override func broadcastResumed() { video?.requestKeyframe() }

    override func broadcastFinished() {
        shutdown()
    }

    private func fail(_ message: String) {
        shutdown()
        finishBroadcastWithError(NSError(domain: "SnoopCast", code: 1, userInfo: [NSLocalizedDescriptionKey: message]))
    }

    private func shutdown() {
        guard !finished else { return }
        finished = true
        timer?.cancel()
        timer = nil
        if let tv {
            let sem = DispatchSemaphore(value: 0)
            Task { try? await tv.stop(); sem.signal() }
            _ = sem.wait(timeout: .now() + 2)
        }
        server.stop()
        video = nil
        audio = nil
        MirrorShared.post(MirrorShared.stoppedNote)
    }
}
