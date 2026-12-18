import Foundation
import UIKit

/// What the app and the screen-mirroring extension share. They run as separate
/// processes; the chosen TV is handed over through an app group (if the signing
/// kept it) and a named pasteboard (works for apps signed by the same team), and
/// they signal each other with system-wide (Darwin) notifications.
enum MirrorShared {
    static let group = "group.com.snoopytools.snoopcast"
    static let pasteboard = UIPasteboard.Name("com.snoopytools.snoopcast.tv")
    static let pasteboardType = "com.snoopytools.snoopcast.renderer"

    static let stopNote = "com.snoopytools.snoopcast.mirror.stop"
    static let startedNote = "com.snoopytools.snoopcast.mirror.started"
    static let playingNote = "com.snoopytools.snoopcast.mirror.playing"
    static let stoppedNote = "com.snoopytools.snoopcast.mirror.stopped"

    static func save(_ tv: Renderer) {
        guard let data = try? JSONEncoder().encode(tv) else { return }
        UserDefaults(suiteName: group)?.set(data, forKey: "tv")
        UIPasteboard(name: pasteboard, create: true)?.setData(data, forPasteboardType: pasteboardType)
    }

    static func load() -> Renderer? {
        let candidates = [UserDefaults(suiteName: group)?.data(forKey: "tv"),
                          UIPasteboard(name: pasteboard, create: false)?.data(forPasteboardType: pasteboardType)]
        for case let data? in candidates {
            if let tv = try? JSONDecoder().decode(Renderer.self, from: data) { return tv }
        }
        return nil
    }

    static func post(_ name: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(name as CFString), nil, nil, true)
    }

    /// Calls `handler` on the main queue whenever `name` is posted (by either process).
    static func observe(_ name: String, _ handler: @escaping () -> Void) {
        let box = Unmanaged.passRetained(Handler(handler)).toOpaque()
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), box, { _, observer, _, _, _ in
            guard let observer else { return }
            let h = Unmanaged<Handler>.fromOpaque(observer).takeUnretainedValue()
            DispatchQueue.main.async { h.run() }
        }, name as CFString, nil, .deliverImmediately)
    }

    private final class Handler {
        let run: () -> Void
        init(_ run: @escaping () -> Void) { self.run = run }
    }
}
