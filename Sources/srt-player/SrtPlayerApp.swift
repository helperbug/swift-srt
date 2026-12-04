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
