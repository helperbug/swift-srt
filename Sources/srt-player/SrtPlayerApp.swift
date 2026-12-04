//
//  srt-player
//
//  A native SRT player: SRT in, decoded video on screen, with a minute of
//  rewind behind the live edge. No VLC, no relay.
//
//  Usage: srt-player [--port 9000]... [--connect HOST:PORT]... [--url srt://...]... [--help]
//

import AppKit
import SwiftSrt
import SwiftSrtMedia
import SwiftUI

@main
struct PlayerEntry {
    @MainActor static func main() {
        guard CommandLine.arguments.contains("--smoke-test") || CommandLine.arguments.contains("--benchmark-frames") else {
            SrtPlayerApp.main()
            return
        }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?["CGSSessionScreenIsLocked"] as? Bool != true else {
            print("SRT_PLAYER_VALIDATION_BLOCKED: desktop session is locked; decoded-image readback requires an unlocked session")
            exit(2)
        }
        // SwiftUI scene creation needs a bundle on some macOS releases.
        // Give command-line validation an explicit AppKit lifecycle.
        setvbuf(stdout, nil, _IOLBF, 0)
        let app = NSApplication.shared
        let delegate = SmokeDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class SmokeDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var model: PlayerModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = PlayerModel(launch: Launch.parse(Array(CommandLine.arguments.dropFirst())))
        self.model = model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "SwiftSrt ROCK validation"
        window.contentView = NSHostingView(rootView: PlayerWindow(model: model))
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct SrtPlayerApp: App {

    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    @State private var model: PlayerModel

    init() {
        setvbuf(stdout, nil, _IOLBF, 0)
        _model = State(initialValue: PlayerModel(launch: Launch.parse(Array(CommandLine.arguments.dropFirst()))))
    }

    var body: some Scene {
        WindowGroup {
            PlayerWindow(model: model)
                .frame(minWidth: 640, minHeight: 360)
        }
        .defaultSize(width: 1280, height: 800)
        .commands {
            PlayerCommands(model: model)
        }
    }
}

/// A bare executable has no bundle, so it does not become a regular app on
/// its own; do that here so the window actually comes to the front.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
