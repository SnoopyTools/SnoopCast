import SwiftUI

// MARK: - Choose the TV

struct TVPickerView: View {
    @EnvironmentObject var cast: CastManager
    @Environment(\.dismiss) private var dismiss
    @State private var ip = ""
    @State private var adding = false
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(cast.renderers) { tv in
                        Button {
                            cast.selected = tv
                            dismiss()
                        } label: {
                            HStack {
                                Image(systemName: "tv").frame(width: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tv.name).font(.body.weight(.medium))
                                    Text([tv.manufacturer, tv.model, tv.host].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if cast.selected?.id == tv.id { Image(systemName: "checkmark").foregroundStyle(.tint) }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    if cast.scanning {
                        HStack(spacing: 10) { ProgressView(); Text("Looking for TVs…").foregroundStyle(.secondary) }
                    } else if let problem = cast.scanProblem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.orange)
                        if problem.contains("Local Network") {
                            Button("Open Settings") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            }
                        }
                    }
                } header: {
                    Text("TVs on your Wi-Fi")
                }

                Section {
                    HStack {
                        TextField("TV's IP address, e.g. 192.168.1.40", text: $ip)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button(adding ? "Adding…" : "Add") {
                            adding = true
                            Task {
                                failed = !(await cast.add(ip: ip))
                                adding = false
                                if !failed { dismiss() }
                            }
                        }
                        .disabled(ip.isEmpty || adding)
                    }
                    if let progress = cast.addProgress {
                        HStack(spacing: 8) { ProgressView(); Text(progress).font(.caption).foregroundStyle(.secondary) }
                    } else if failed {
                        Text(cast.scanProblem ?? "No DLNA TV answered at that address.").font(.caption).foregroundStyle(.red)
                    }
                } header: {
                    Text("Add by address")
                } footer: {
                    Text("Enter the TV's IP address (TV menu › Network). SnoopCast checks the TV's ports to find its DLNA player, which can take up to a minute.\n\nWindows tip: on a PC that can cast to the TV, run the command from the SnoopCast README in PowerShell. It prints the TV's full address (http://…xml), which you can paste here.")
                }
            }
            .navigationTitle("Your TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { cast.scan() } label: { Image(systemName: "arrow.clockwise") }.disabled(cast.scanning)
                }
            }
            .onAppear { cast.scan() }
        }
    }
}

// MARK: - Before casting: sound options

struct CastSetupView: View {
    let media: CastMedia
    let onCast: () -> Void
    @EnvironmentObject var cast: CastManager
    @Environment(\.dismiss) private var dismiss
    @State private var mode: AudioMode = .auto
    @State private var track: Int
    @State private var choosingTV = false

    init(media: CastMedia, onCast: @escaping () -> Void) {
        self.media = media
        self.onCast = onCast
        let tracks = media.probe?.audio ?? []
        _track = State(initialValue: tracks.firstIndex { $0.default == 1 } ?? 0)
    }

    private var plan: CastPlan { CastPlan(audioTrack: track, mode: mode) }
    private var tracks: [Probe.Audio] { media.probe?.audio ?? [] }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(media.title).font(.headline).lineLimit(3)
                        Text(summary).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                if !tracks.isEmpty {
                    Section {
                        if tracks.count > 1 {
                            Picker("Audio track", selection: $track) {
                                ForEach(tracks.indices, id: \.self) { Text(tracks[$0].label).tag($0) }
                            }
                        } else {
                            LabeledContent("Audio", value: tracks[0].label)
                        }
                        Picker("Sound", selection: $mode) {
                            ForEach(AudioMode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    } header: {
                        Text("Sound")
                    } footer: {
                        Text(soundExplanation)
                    }
                }

                if !warnings.isEmpty {
                    Section {
                        ForEach(warnings, id: \.self) { w in
                            Label(w, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.orange)
                        }
                    }
                }

                Section {
                    Button { choosingTV = true } label: {
                        LabeledContent("Play on", value: cast.selected?.name ?? "Choose TV…")
                    }
                    Button {
                        let m = media, p = plan
                        dismiss()
                        Task {
                            await cast.cast(m, plan: p)
                            if cast.message == nil { onCast() }
                        }
                    } label: {
                        Label("Play on \(cast.selected?.name ?? "TV")", systemImage: "play.tv")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(cast.selected == nil)
                }
            }
            .navigationTitle("Cast")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .sheet(isPresented: $choosingTV) { TVPickerView().environmentObject(cast) }
        }
    }

    private var summary: String {
        guard let p = media.probe else { return "" }
        var parts: [String] = []
        if let v = p.video { parts.append("\(v.sizeName) \(v.codecName)") }
        parts.append(media.mime.ext.uppercased())
        if p.duration > 0 { parts.append(Self.clock(p.duration)) }
        if p.subtitles > 0 { parts.append("\(p.subtitles) subtitle track\(p.subtitles == 1 ? "" : "s")") }
        return parts.joined(separator: " · ")
    }

    private var soundExplanation: String {
        guard tracks.indices.contains(track) else { return "" }
        let a = tracks[track]
        let stereo = plan.stereo(for: media)
        switch mode {
        case .auto:
            return stereo
                ? "Auto: this is \(a.codecName) \(a.channelName), so SnoopCast mixes it down to stereo for your TV's speakers as it plays."
                : "Auto: \(a.codecName) \(a.channelName) is sent as it is."
        case .original:
            return "Sends the \(a.codecName) \(a.channelName) sound untouched (best with a soundbar or AV receiver that decodes it)."
        case .stereo:
            return "Mixes the sound down to stereo on the fly. Speech from the centre speaker stays clear."
        }
    }

    private var warnings: [String] {
        var w: [String] = []
        if let v = media.probe?.video {
            if ["hevc", "av1", "vp9"].contains(v.codec) {
                w.append("\(v.codecName) video: older TVs can't play it. If yours shows a black screen, convert it to H.264 with SnoopInfo first.")
            }
            if v.bits > 8 { w.append("This is \(v.bits)-bit (HDR) video, which many TVs can't play.") }
        }
        if plan.isLive(for: media) {
            w.append("Streaming live: skip around with the controls in SnoopCast rather than the TV remote.")
        }
        if tracks.indices.contains(track), mode == .original, tracks[track].tvMayNotPlay {
            w.append("Many TVs can't play \(tracks[track].codecName) sound. Choose Stereo if you get no sound.")
        }
        return w
    }

    static func clock(_ s: Double) -> String {
        let t = Int(s)
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

// MARK: - Remote

struct RemoteView: View {
    @EnvironmentObject var cast: CastManager
    @Environment(\.dismiss) private var dismiss
    @State private var scrub: Double?

    var body: some View {
        NavigationStack {
            VStack(spacing: 26) {
                Spacer(minLength: 10)
                Image(systemName: cast.nowPlaying?.isAudioOnly == true ? "music.note.tv" : "play.tv")
                    .font(.system(size: 64))
                    .foregroundStyle(.tint)
                VStack(spacing: 6) {
                    Text(cast.nowPlaying?.title ?? "Nothing playing").font(.title3.bold()).multilineTextAlignment(.center).lineLimit(3)
                    Text(statusLine).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.horizontal)

                VStack(spacing: 4) {
                    Slider(value: Binding(get: { scrub ?? cast.position },
                                          set: { scrub = $0 }),
                           in: 0...max(cast.duration, max(cast.position, 1))) { editing in
                        if !editing, let s = scrub { cast.seek(to: s); scrub = nil }
                    }
                    .disabled(cast.duration <= 0)
                    HStack {
                        Text(CastSetupView.clock(scrub ?? cast.position))
                        Spacer()
                        Text(cast.duration > 0 ? "-" + CastSetupView.clock(max(0, cast.duration - (scrub ?? cast.position))) : "--:--")
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 24)

                HStack(spacing: 44) {
                    Button { cast.skip(-10) } label: { Image(systemName: "gobackward.10") }
                    Button { cast.togglePlay() } label: {
                        Image(systemName: cast.phase == .playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 64))
                    }
                    Button { cast.skip(30) } label: { Image(systemName: "goforward.30") }
                }
                .font(.system(size: 30))
                .disabled(!cast.isCasting)

                if cast.volume >= 0 {
                    HStack(spacing: 12) {
                        Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                        Slider(value: Binding(get: { cast.volume }, set: { cast.setVolume($0) }), in: 0...100, step: 1)
                        Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 24)
                }

                if let msg = cast.message {
                    Text(msg).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center).padding(.horizontal)
                }

                Button(role: .destructive) {
                    cast.stop()
                    dismiss()
                } label: {
                    Label("Stop Casting", systemImage: "stop.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .padding(.horizontal, 24)
                .disabled(!cast.isCasting)
                Spacer()
            }
            .navigationTitle(cast.selected?.name ?? "TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
        }
    }

    private var statusLine: String {
        var s: String
        switch cast.phase {
        case .starting: s = "Starting on the TV…"
        case .playing: s = "Playing"
        case .paused: s = "Paused"
        case .stopped: s = "Finished"
        case .failed: s = "Couldn't play"
        case .idle: s = "Not casting"
        }
        if let m = cast.nowPlaying, let p = cast.plan, p.stereo(for: m) { s += " · Stereo mix" }
        return s
    }
}

struct MiniPlayer: View {
    @EnvironmentObject var cast: CastManager
    let open: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "play.tv.fill").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(cast.nowPlaying?.title ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                Text("On \(cast.selected?.name ?? "TV")").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button { cast.togglePlay() } label: {
                Image(systemName: cast.phase == .playing ? "pause.fill" : "play.fill").font(.title3)
            }
            Button { cast.stop() } label: { Image(systemName: "xmark").font(.body.weight(.semibold)) }
                .foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
    }
}
