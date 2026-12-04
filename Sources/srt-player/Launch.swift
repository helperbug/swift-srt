//
//  Launch.swift
//  srt-player
//
//  What the command line asked for: the streams to open at launch and how
//  to render them.
//
//  Usage: srt-player [--port 9000]... [--connect HOST:PORT]... [--rendezvous HOST:PORT --local PORT]
//                    [--url srt://...]... [--streamid ID] [--passphrase TEXT] [--latency MS] [--pbkeylen 16|24|32]
//                    [--delay MS] [--rewind SECONDS] [--loss wait|decode] [--trace file.csv] [--grid]
//
//  With nothing to open, the player listens on port 9000.
//

import Foundation
import SwiftSrt
import SwiftSrtMedia

struct Launch {

    var urls: [SrtURL] = []
    var rendering = SrtRenderOptions()
    var trace: URL?
    /// Start with every stream in a grid rather than the newest alone.
    var grid = false
    var smokeTest = false
    var smokeSnapshot: URL?
    var benchmarkFrames: Int?
    var benchmarkOutput: URL?

    static let usage = """
        usage: srt-player [options]

          --port PORT               listen for SRT callers on PORT; repeat for more
          --connect HOST:PORT       call an SRT listener; repeat for more
          --rendezvous HOST:PORT    meet a peer that calls us at the same time
          --local PORT              local port for --rendezvous (default: the peer's)
          --url srt://...           any of the above as an address, with its options
          --streamid ID             stream ID to present when calling
          --passphrase TEXT         decrypt with a key derived from TEXT
          --latency MS              latency in milliseconds (default 120)
          --pbkeylen 16|24|32       AES key size in bytes (default: follow the listener)
          --delay MS                presentation delay in milliseconds (default 150)
          --rewind SECONDS          how far back pause and scrub reach (default 60)
          --loss wait|decode        after loss, wait for a keyframe or keep decoding
          --trace FILE              write the first stream's frame timing as CSV
          --grid                    show every stream in a grid from the start
          --benchmark-frames N      measure every 4K30 stream through N source frames
          --benchmark-output FILE   write native decode/display metrics as JSON
          --smoke-test              verify changing decoded pictures for 10 seconds, then exit
          --smoke-snapshot FILE     save the last smoke-test picture as PNG
          --help                    print this
        """

    static func fail(_ message: String) -> Never {
        print("srt-player: \(message)")
        print(usage)
        exit(1)
    }

    static func parse(_ arguments: [String]) -> Launch {
        var launch = Launch()
        var options = SrtOptions()
        var listeners: [UInt16] = []
        var callers: [(host: String, port: UInt16)] = []
        var rendezvous: (host: String, port: UInt16)?
        var localPort: UInt16?
        var index = 0

        func value(of flag: String) -> String {
            index += 1
            guard index < arguments.count else { fail("\(flag) needs a value") }
            return arguments[index]
        }

        func number<T: LosslessStringConvertible>(of flag: String) -> T {
            let text = value(of: flag)
            guard let number = T(text) else { fail("\(flag) cannot take \(text)") }
            return number
        }

        func peer(of flag: String) -> (host: String, port: UInt16) {
            let text = value(of: flag)
            guard let colon = text.lastIndex(of: ":"), colon != text.startIndex, let port = UInt16(text[text.index(after: colon)...]) else {
                fail("\(flag) needs a host and a port, as in 127.0.0.1:9000 or [::1]:9000, and cannot take \(text)")
            }
            return (String(text[..<colon]), port)
        }

        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--port": listeners.append(number(of: flag))
            case "--connect": callers.append(peer(of: flag))
            case "--rendezvous": rendezvous = peer(of: flag)
            case "--local": localPort = number(of: flag)
            case "--url":
                let text = value(of: flag)
                do { launch.urls.append(try SrtURL(text)) } catch { fail("\(error)") }
            case "--streamid": options.streamId = value(of: flag)
            case "--passphrase": options.passphrase = value(of: flag)
            case "--latency": options.latency = .milliseconds(number(of: flag) as Int64)
            case "--pbkeylen":
                guard let length = SrtKeyLength(rawValue: number(of: flag)) else { fail("--pbkeylen is 16, 24 or 32") }
                options.keyLength = length
            case "--delay": launch.rendering.presentationDelay = .milliseconds(number(of: flag) as Int64)
            case "--rewind": launch.rendering.rewindWindow = .seconds(number(of: flag) as Double)
            case "--loss":
                switch value(of: flag) {
                case "wait": launch.rendering.lossRecovery = .waitForKeyframe
                case "decode": launch.rendering.lossRecovery = .decodeThrough
                default: fail("--loss is wait or decode")
                }
            case "--trace": launch.trace = URL(fileURLWithPath: value(of: flag))
            case "--grid": launch.grid = true
            case "--benchmark-frames":
                let count: Int = number(of: flag)
                guard (60...108_000).contains(count) else { fail("benchmark frame count must be 60...108000") }
                launch.benchmarkFrames = count
            case "--benchmark-output": launch.benchmarkOutput = URL(fileURLWithPath: value(of: flag))
            case "--smoke-test": launch.smokeTest = true
            case "--smoke-snapshot": launch.smokeSnapshot = URL(fileURLWithPath: value(of: flag))
            case "--help":
                print(usage)
                exit(0)
            default:
                fail("unknown flag \(flag)")
            }
            index += 1
        }

        for port in listeners {
            launch.urls.append(SrtURL(mode: .listener, port: port, options: options))
        }
        for caller in callers {
            launch.urls.append(SrtURL(mode: .caller, host: caller.host, port: caller.port, options: options))
        }
        if let rendezvous {
            launch.urls.append(SrtURL(mode: .rendezvous, host: rendezvous.host, port: rendezvous.port, localPort: localPort, options: options))
        }
        if launch.urls.isEmpty {
            launch.urls.append(SrtURL(mode: .listener, port: 9000, options: options))
        }
        return launch
    }
}
