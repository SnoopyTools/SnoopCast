import ReplayKit
import SwiftUI

/// Tracks the screen-mirroring extension (which runs as its own process).
@MainActor
final class MirrorState: ObservableObject {
    static let shared = MirrorState()
    enum Phase { case off, starting, onTV }
    @Published private(set) var phase: Phase = .off

    private init() {
        MirrorShared.observe(MirrorShared.startedNote) { [weak self] in self?.phase = .starting }
        MirrorShared.observe(MirrorShared.playingNote) { [weak self] in self?.phase = .onTV }
        MirrorShared.observe(MirrorShared.stoppedNote) { [weak self] in self?.phase = .off }
        if UIScreen.main.isCaptured { phase = .starting }
    }

    func stop() {
        MirrorShared.post(MirrorShared.stopNote)
        phase = .off
    }

    /// The mirroring extension's bundle ID, read from the app (so it still matches after re-signing).
    static var extensionID: String? {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: plugins, includingPropertiesForKeys: nil) else { return nil }
        for url in items where url.pathExtension == "appex" {
            if let b = Bundle(url: url), let id = b.bundleIdentifier, id.lowercased().contains("mirror") { return id }
        }
        return nil
    }
}

/// iOS's broadcast button, kept invisible; SnoopCast's own button "presses" it,
/// which opens the Start Broadcast sheet already set to SnoopCast.
struct BroadcastPicker: UIViewRepresentable {
    @Binding var trigger: Int

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.preferredExtension = MirrorState.extensionID
        v.showsMicrophoneButton = false
        return v
    }

    func updateUIView(_ v: RPSystemBroadcastPickerView, context: Context) {
        guard trigger != context.coordinator.last else { return }
        context.coordinator.last = trigger
        DispatchQueue.main.async {
            for case let button as UIButton in v.subviews { button.sendActions(for: .allTouchEvents) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var last = 0 }
}

struct MirrorSection: View {
    @EnvironmentObject var cast: CastManager
    @ObservedObject private var mirror = MirrorState.shared
    @State private var trigger = 0

    var body: some View {
        Section {
            if mirror.phase == .off {
                Button {
                    if let tv = cast.selected { MirrorShared.save(tv) }
                    if cast.isCasting { cast.stop() }
                    trigger += 1
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "rectangle.on.rectangle").font(.title3).frame(width: 30)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Mirror iPhone Screen").font(.body.weight(.semibold))
                            Text(cast.selected.map { "To \($0.name)" } ?? "Choose your TV first").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(cast.selected == nil)
            } else {
                HStack(spacing: 12) {
                    Image(systemName: "dot.radiowaves.left.and.right").font(.title3).foregroundStyle(.red).frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(mirror.phase == .onTV ? "Mirroring to \(cast.selected?.name ?? "TV")" : "Starting on \(cast.selected?.name ?? "TV")…")
                            .font(.body.weight(.semibold))
                        Text("Go to any app; the TV shows your screen.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Stop", role: .destructive) { mirror.stop() }.buttonStyle(.bordered)
                }
            }
            BroadcastPicker(trigger: $trigger)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .accessibilityHidden(true)
        } header: {
            Text("Screen mirroring")
        } footer: {
            Text("Tap Start Broadcast when iOS asks. The TV shows the picture 2–5 seconds behind your phone (DLNA TVs buffer), so it's great for photos, videos and browsing, not games. Locking the phone pauses it, and apps like Netflix show black.")
        }
    }
}
