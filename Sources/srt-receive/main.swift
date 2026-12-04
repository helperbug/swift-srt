//
//  srt-receive
//
//  Listens for an SRT caller, or calls an SRT listener, and writes the
//  received payload out, either to a file or relayed as plain UDP so a player
//  can pick it up live.
//
//  Usage:
//    srt-receive [--port 9000] [--out capture.ts] [--relay 127.0.0.1:1234]
//    srt-receive --to 127.0.0.1:9100 [--out capture.ts]
//
//  Exits 0 when payload arrived, 1 when the command line is wrong, 2 when
//  nothing was received, 3 when a call or rendezvous failed: refused, or not
//  answered.
//

import Foundation
import Network
import SwiftSrt

/// A killed or crashed run keeps what it had printed up to then.
setvbuf(stdout, nil, _IOLBF, 0)

// MARK: Arguments

struct Options {
    var port: UInt16 = 9000
    var outputPath: String?
    var relayHost: String?
    var relayPort: UInt16?
    var seconds: Double = 30
    var passphrase: String?
    var to: (host: String, port: UInt16)?
    var rendezvous: (host: String, port: UInt16)?
    var bind: String?
    var streamId: String?
    var once = false
    var latency: UInt32?
    var keyLength: SrtKeyLength?
    /// Stream IDs taken, each with its passphrase or none; empty takes any.
    var accepted: [String: String?] = [:]

    static let usage = """
        usage: srt-receive [options]

          --port PORT             listen for an SRT caller on PORT (default 9000)
          --to HOST:PORT          call an SRT listener instead; HOST is a name, an
                                  IPv4 address or an IPv6 address in brackets
          --rendezvous HOST:PORT  meet a peer that calls us at the same time,
                                  from local port --port
          --bind ADDRESS          listen on this local address only (default all)
          --streamid ID           stream ID to present with --to or --rendezvous
          --passphrase TEXT       decrypt with a key derived from TEXT
          --pbkeylen 16|24|32     AES key size in bytes (default: follow the listener)
          --latency MS            latency in milliseconds (default 120)
          --accept ID[=TEXT]      take only callers asking for stream ID, with
                                  passphrase TEXT if given; repeat for more
          --out FILE              write the payload to FILE
          --relay HOST:PORT       send the payload on as plain UDP
          --seconds N             leave after N seconds (default 30)
          --once                  leave as soon as the socket has closed
          --help                  print this
        """

    /// Says what is wrong with the command line, prints the usage and leaves.
    static func fail(_ message: String) -> Never {
        print("srt-receive: \(message)")
        print(usage)
        exit(1)
    }

    static func parse(_ arguments: [String]) -> Options {
        var options = Options()
        var index = 0

        /// The argument after a flag. Reading it steps over it, so a value is
        /// never taken for a flag.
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

        func seconds(of flag: String) -> Double {
            let seconds: Double = number(of: flag)
            guard seconds.isFinite, seconds > 0 else { fail("\(flag) needs a time above zero") }
            return seconds
        }

        /// A host -- a name, an IPv4 address, or an IPv6 address in
        /// brackets -- and a port, as in a URL.
        func hostAndPort(of flag: String) -> (host: String, port: UInt16) {
            let text = value(of: flag)
            guard let colon = text.lastIndex(of: ":"), colon != text.startIndex, let port = UInt16(text[text.index(after: colon)...]) else {
                fail("\(flag) needs a host and a port, as in 127.0.0.1:1234 or [::1]:1234, and cannot take \(text)")
            }
            let host = String(text[..<colon])
            guard !host.contains(":") || (host.hasPrefix("[") && host.hasSuffix("]")) else {
                fail("\(flag) needs an IPv6 address in brackets, as in [::1]:1234, and cannot take \(text)")
            }
            return (host, port)
        }

        while index < arguments.count {
            let flag = arguments[index]

            switch flag {
            case "--port": options.port = number(of: flag)
            case "--out": options.outputPath = value(of: flag)
            case "--relay": (options.relayHost, options.relayPort) = hostAndPort(of: flag)
            case "--seconds": options.seconds = seconds(of: flag)
            case "--passphrase": options.passphrase = value(of: flag)
            case "--latency": options.latency = number(of: flag)
            case "--accept":
                let entry = value(of: flag).split(separator: "=", maxSplits: 1).map(String.init)
                options.accepted[entry[0]] = entry.count == 2 ? entry[1] : nil
            case "--pbkeylen":
                guard let length = SrtKeyLength(rawValue: Int(number(of: flag) as UInt32)) else { fail("--pbkeylen is 16, 24 or 32") }
                options.keyLength = length
            case "--to": options.to = hostAndPort(of: flag)
            case "--rendezvous": options.rendezvous = hostAndPort(of: flag)
            case "--bind": options.bind = value(of: flag)
            case "--streamid": options.streamId = value(of: flag)
            case "--once": options.once = true
            case "--help":
                print(usage)
                exit(0)
            default:
                fail("unknown flag \(flag)")
            }

            index += 1
        }

        return options
    }
}

let options = Options.parse(Array(CommandLine.arguments.dropFirst()))

// MARK: Output sinks

/// Writes every payload to a file so it can be opened in a player afterwards.
final class FileSink {
    private let handle: FileHandle
    private(set) var bytesWritten = 0

    init?(path: String) {
        let url = URL(fileURLWithPath: path)
        FileManager.default.createFile(atPath: url.path, contents: nil)

        guard let handle = try? FileHandle(forWritingTo: url) else {
            return nil
        }

        self.handle = handle
    }

    func write(_ data: Data) {
        handle.write(data)
        bytesWritten += data.count
    }

    func close() {
        try? handle.close()
    }
}

/// Relays every payload onward as plain UDP, which any player can open live.
final class UdpRelay {
    private let connection: NWConnection
    private(set) var packetsSent = 0

    init(host: String, port: UInt16) {
        /// An IPv6 address comes in brackets, as in a URL.
        let bare = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        connection = NWConnection(
            host: .init(bare),
            port: .init(integerLiteral: port),
            using: .udp
        )
        connection.start(queue: .global(qos: .userInitiated))
    }

    func send(_ data: Data) {
        connection.send(content: data, completion: .idempotent)
        packetsSent += 1
    }

    func close() {
        connection.cancel()
    }
}

let fileSink = options.outputPath.flatMap { FileSink(path: $0) }
let relay: UdpRelay? = {
    guard let host = options.relayHost, let port = options.relayPort else { return nil }
    return UdpRelay(host: host, port: port)
}()

// MARK: Listener

/// Everything at debug and up, to standard error, so interop logs keep the
/// handshake traces.
let logService = LogService(minimumLevel: .debug) { level, source, message in
    FileHandle.standardError.write(Data("\(source): \(message)\n".utf8))
}
let manager = SrtPortManagerService(logService: logService)

var totalBytes = 0
var frameCount = 0
var firstFrameAt: Date?

/// Sockets whose event stream has ended. `--once` goes by this.
var closedSockets = 0

/// Each accepted socket gets its own task. That task pulls raw packets and
/// runs the engine; the library spawns nothing. Taking the socket as `sending`
/// is what lets a main-actor loop hand it to a detached task.
/// Top-level functions in main.swift are implicitly main-actor; this one must not
/// be, or `sending` the socket into it is not a transfer out of the region.
nonisolated func consume(_ socket: sending SrtSocket) {
    Task.detached(priority: .userInitiated) {
        var lastReport = ContinuousClock.now

        for await event in socket.events {

            for frame in socket.process(event) {
                let payload = frame.payload
                guard !payload.isEmpty else { continue }

                await MainActor.run {
                    if firstFrameAt == nil {
                        firstFrameAt = Date()
                        print("▶︎ first payload from socket \(frame.socketId), \(payload.count) bytes")
                        /// MPEG-TS packets are 188 bytes and start with 0x47. Report what we
                        /// see rather than assuming, so a mismatch is obvious immediately.
                        if let first = payload.first {
                            let looksLikeTs = first == 0x47 && payload.count % 188 == 0
                            print("  first byte 0x\(String(first, radix: 16)), \(payload.count % 188 == 0 ? "" : "not ")a multiple of 188 — \(looksLikeTs ? "looks like MPEG-TS" : "NOT MPEG-TS shaped")")
                        }
                    }

                    totalBytes += payload.count
                    frameCount += 1

                    fileSink?.write(payload)
                    relay?.send(payload)
                }
            }

            if ContinuousClock.now - lastReport > .seconds(5) {
                lastReport = ContinuousClock.now
                report(socket)
            }
        }
        report(socket, final: true)
        print("   closed: \(describe(socket.closeReason))")

        /// Every payload before this has been written: they went to the main
        /// actor one by one, in order, from this same task.
        await MainActor.run { closedSockets += 1 }
    }
}

nonisolated func report(_ socket: SrtSocket, final: Bool = false) {
    let s = socket.statistics
    print(String(format: "%@ socket %u  recv %d  lost %d  retrans %d  dropped %d  belated %d  dup %d  delivered %d  acks %d/%d (%d repeated)  naks %d  ackacks %d  rtt %.1fms  latency %dms  ticks %d (%d idle)  drift %dµs/%d  decrypted %d  undecryptable %d  km in %d  km rejected %d  inbox dropped %d",
                 final ? "──" : "  ", socket.socketId, s.buffer.received, s.buffer.lost, s.buffer.retransmitted, s.buffer.dropped, s.buffer.belated, s.buffer.duplicates, s.buffer.delivered,
                 s.acksSent, s.lightAcksSent, s.acksRepeated, s.naksSent, s.ackAcksReceived, Double(s.rttMicroseconds) / 1000, Int(s.latencyMicroseconds / 1000), s.ticks, s.ticksWithNothingToAck, Int(s.driftMicroseconds), s.driftCorrections, s.decryptedPackets, s.undecryptablePackets, s.keyMaterialReceived, s.keyMaterialRejected, s.inboxDropped))
}

nonisolated func describe(_ reason: SrtCloseReason?) -> String {
    switch reason {
    case .peerShutdown: return "peer shutdown"
    case .peerIdleTimeout: return "peer idle timeout"
    case .localClose: return "closed here"
    case .transportFailed(let error): return "transport failed: \(error)"
    case .sequenceDiscrepancy: return "sequence discrepancy"
    case nil: return "unknown"
    }
}

if let to = options.to, options.rendezvous == nil {
    print("Calling the SRT listener at \(to.host):\(to.port) for \(Int(options.seconds))s")
} else {
    print("Listening for SRT on port \(options.port) for \(Int(options.seconds))s")
}
if let path = options.outputPath { print("  writing payload to \(path)") }
if let host = options.relayHost, let relayPort = options.relayPort {
    print("  relaying payload to udp://\(host):\(relayPort)")
}

var srtOptions = SrtOptions()
srtOptions.passphrase = options.passphrase
srtOptions.streamId = options.streamId
srtOptions.keyLength = options.keyLength
if let latency = options.latency { srtOptions.latency = .milliseconds(latency) }

/// `--seconds` is the longest the tool runs, counted from here.
let deadline = ContinuousClock.now + .seconds(options.seconds)

if options.rendezvous != nil || options.to != nil {
    /// A call or a rendezvous returns its socket, or throws why there is
    /// none, and that ends the run.
    let socket: SrtSocket
    do {
        if let rendezvous = options.rendezvous {
            print("  rendezvous with \(rendezvous.host):\(rendezvous.port) from local port \(options.port)")
            socket = try await manager.rendezvous(host: rendezvous.host, port: rendezvous.port, localPort: options.port, options: srtOptions)
        } else {
            let to = options.to!
            socket = try await manager.connect(host: to.host, port: to.port, options: srtOptions)
        }
    } catch SrtError.invalidOptions(let reason) {
        print("srt-receive: invalid options: \(reason)")
        exit(1)
    } catch {
        print("srt-receive: \(error)")
        exit(3)
    }
    print("⇄ socket \(socket.socketId) up, streamId \(socket.streamId ?? "-")")
    consume(socket)
} else {
    /// With --accept, a caller is taken only for a stream it names, with
    /// that stream's passphrase; any other is refused as forbidden (1403).
    let accepted = options.accepted
    var accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)?
    if !accepted.isEmpty {
        accept = { request in
            guard let id = request.streamId, let passphrase = accepted[id] else { return .reject(.forbidden) }
            return .accept(passphrase: passphrase)
        }
    }
    do {
        try manager.addListener(port: options.port, localAddress: options.bind, options: srtOptions, accept: accept) { socket in
            print("⇄ socket \(socket.socketId) accepted, streamId \(socket.streamId ?? "-")")
            consume(socket)
        }
    } catch {
        print("srt-receive: \(error)")
        exit(1)
    }
}

// MARK: Run

/// With `--once` the tool leaves earlier, when the socket's event stream has
/// ended: the peer shut the socket down, or the flow under it failed.
while ContinuousClock.now < deadline {
    try? await Task.sleep(for: .milliseconds(250))
    if options.once, closedSockets > 0 { break }
}

/// What was still open at the end, then close it: the peer hears of it now
/// rather than at its idle timeout.
let openAtEnd = manager.connections.count
manager.shutdown()
try? await Task.sleep(for: .milliseconds(100))

fileSink?.close()
relay?.close()

print()
print("── summary ──")
print("connections    : \(openAtEnd)")
print("payload frames : \(frameCount)")
print("payload bytes  : \(totalBytes)")
if let fileSink { print("written to file: \(fileSink.bytesWritten) bytes") }
if let relay { print("relayed packets: \(relay.packetsSent)") }

if frameCount == 0 {
    print("No payload received.")
    exit(2)
}
