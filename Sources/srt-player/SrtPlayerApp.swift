//
//  srt-player
//
//  A native SRT player: SRT in, decoded video on screen. No VLC, no relay.
//
//  Usage: srt-player [--port 9000 | --connect HOST:PORT] [--streamid ID] [--delay 150] [--trace file.csv]
//                    [--passphrase secret] [--latency 120] [--pbkeylen 16]
//

import AppKit
import SwiftSrt
import SwiftSrtMedia
import SwiftUI

@main
struct SrtPlayerApp: App {

    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    @State private var player: SrtPlayer
    private let port: UInt16
    private let connect: (host: String, port: UInt16)?
    private let options: SrtOptions

    init() {
        setvbuf(stdout, nil, _IOLBF, 0)

        var port: UInt16 = 9000
        var connect: (host: String, port: UInt16)?
        var delay = 150
        var trace: URL?
        var options = SrtOptions()

        let arguments = Array(CommandLine.arguments.dropFirst())
        for (index, argument) in arguments.enumerated() {
            let next = index + 1 < arguments.count ? arguments[index + 1] : nil
            switch argument {
            case "--port":  if let next, let v = UInt16(next) { port = v }
            case "--connect":
                /// HOST:PORT, with an IPv6 address in brackets.
                if let next, let colon = next.lastIndex(of: ":"), let v = UInt16(next[next.index(after: colon)...]) {
                    connect = (String(next[..<colon]), v)
                }
            case "--streamid": options.streamId = next
            case "--delay": if let next, let v = Int(next) { delay = v }
            case "--trace": if let next { trace = URL(fileURLWithPath: next) }
            case "--passphrase": options.passphrase = next
            case "--latency": if let next, let v = Int64(next) { options.latency = .milliseconds(v) }
            case "--pbkeylen": if let next, let v = Int(next) { options.keyLength = SrtKeyLength(rawValue: v) }
            default: break
            }
        }

        self.port = port
        self.connect = connect
        self.options = options
        _player = State(initialValue: SrtPlayer(presentationDelayMs: delay, traceURL: trace))
    }

    private var title: String {
        if let connect { return "swift-srt player — srt://\(connect.host):\(String(connect.port))" }
        return "swift-srt player — srt://0.0.0.0:\(String(port))"
    }

    var body: some Scene {
        WindowGroup(title) {
            PlayerView(player: player)
                .frame(minWidth: 640, minHeight: 360)
                .task {
                    if let connect {
                        print("srt-player calling srt://\(connect.host):\(String(connect.port))")
                        do {
                            try await player.connect(host: connect.host, port: connect.port, options: options)
                        } catch {
                            print("srt-player: \(error)")
                        }
                    } else {
                        do {
                            try player.listen(on: port, options: options)
                        } catch {
                            print("srt-player: \(error)")
                            exit(1)
                        }
                        print("srt-player listening on srt://0.0.0.0:\(String(port))")
                    }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        let transport = player.stats.snapshot
                        print("── \(player.summary)")
                        if let renderer = player.newest?.renderer {
                            print("   render  slack ms    \(renderer.slackMs.summary)")
                            print("   render  interval ms \(renderer.intervalMs.summary)")
                        }
                        print("   srt pkt interval ms \(transport.packets.summary)")
                        print("   au      interval ms \(transport.units.summary)")
                    }
                }
        }
        .defaultSize(width: 1280, height: 720)
    }
}

struct PlayerView: View {

    let player: SrtPlayer

    private var overlay: String {
        guard let stream = player.newest else {
            return "\(player.state)"
        }
        let renderer = stream.renderer
        var line = "\(renderer.state) · \(String(renderer.framesPresented)) frames · \(String(renderer.framesLate)) late"
        if let size = renderer.videoSize { line += " · \(Int(size.width))x\(Int(size.height))" }
        if player.streams.count > 1 { line += " · \(player.streams.count) streams" }
        if let stats = stream.statistics {
            line += String(format: " · lost %d · retrans %d · dropped %d · rtt %.1f ms · latency %d ms",
                           stats.buffer.lost, stats.buffer.retransmitted, stats.buffer.dropped,
                           Double(stats.rttMicroseconds) / 1000, Int(stats.latencyMicroseconds / 1000))
        }
        return line
    }

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            /// The view keeps the layer it was made with, so a new stream
            /// needs a new view: hence the id.
            if let stream = player.newest {
                SrtVideoView(renderer: stream.renderer)
                    .id(stream.socketId)
                    .ignoresSafeArea()
            }

            Text(overlay)
                .font(.system(.caption, design: .monospaced))
                .padding(6)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
                .foregroundStyle(.white)
                .padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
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
