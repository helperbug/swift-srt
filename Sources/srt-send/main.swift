//
//  srt-send
//
//  Takes MPEG-TS over plain UDP and sends it over SRT, as a listener waiting
//  for a caller, or as a caller to a listener. The mirror of srt-receive.
//
//  Usage:
//    srt-send --from 1237 --listen 9100            # wait for an SRT caller
//    srt-send --from 1237 --to 127.0.0.1:9200      # call an SRT listener
//
//  Exits 0 when payload went out over SRT, 1 when the command line is wrong
//  or the UDP port cannot be bound, 2 when no socket came up or nothing was
//  forwarded, 3 when a call or rendezvous failed: refused, or not answered.
//

import Foundation
import Network
import SwiftSrt
import Synchronization

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: Arguments

struct Options {
    var fromPort: UInt16 = 1237
    var listenPort: UInt16?
    var to: (host: String, port: UInt16)?
    var rendezvous: (host: String, port: UInt16)?
    var bind: String?
    var localPort: UInt16 = 9300
    var streamId: String?
    var passphrase: String?
    var maximumBandwidth: Int?
    var keyRefreshRate: UInt32?
    var keyPreAnnounce: UInt32?
    var latency: UInt32?
    var keyLength: SrtKeyLength?
    var seconds = 60.0
    var once = false

    static let usage = """
        usage: srt-send (--listen PORT | --to HOST:PORT | --rendezvous HOST:PORT) [options]

          --from PORT               UDP port the payload arrives on (default 1237)
          --listen PORT             wait for an SRT caller on PORT
          --to HOST:PORT            call an SRT listener; HOST is a name, an IPv4
                                    address or an IPv6 address in brackets
          --rendezvous HOST:PORT    meet a peer that calls us at the same time
          --local PORT              local port for --rendezvous (default 9300)
          --bind ADDRESS            listen on this local address only (default all)
          --streamid ID             stream ID to present with --to or --rendezvous
          --passphrase TEXT         encrypt with a key derived from TEXT
          --pbkeylen 16|24|32       AES key size in bytes (default: follow the listener)
          --latency MS              latency in milliseconds (default 120)
          --max-bandwidth BYTES     pace data and retransmissions to this byte rate
          --km-refresh PACKETS      switch to a new key every PACKETS packets
          --km-preannounce PACKETS  announce the new key PACKETS ahead
                                    (default a quarter of --km-refresh)
          --seconds N               leave after N seconds (default 60)
          --once                    leave as soon as the socket has closed
          --help                    print this
        """

    /// Says what is wrong with the command line, prints the usage and leaves.
    static func fail(_ message: String) -> Never {
        print("srt-send: \(message)")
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
        func peer(of flag: String) -> (host: String, port: UInt16) {
            let text = value(of: flag)
            guard let colon = text.lastIndex(of: ":"), colon != text.startIndex, let port = UInt16(text[text.index(after: colon)...]) else {
                fail("\(flag) needs a host and a port, as in 127.0.0.1:9200 or [::1]:9200, and cannot take \(text)")
            }
            let host = String(text[..<colon])
            guard !host.contains(":") || (host.hasPrefix("[") && host.hasSuffix("]")) else {
                fail("\(flag) needs an IPv6 address in brackets, as in [::1]:9200, and cannot take \(text)")
            }
            return (host, port)
        }

        while index < arguments.count {
            let flag = arguments[index]

            switch flag {
            case "--from": options.fromPort = number(of: flag)
            case "--listen": options.listenPort = number(of: flag)
            case "--to": options.to = peer(of: flag)
            case "--rendezvous": options.rendezvous = peer(of: flag)
            case "--local": options.localPort = number(of: flag)
            case "--bind": options.bind = value(of: flag)
            case "--streamid": options.streamId = value(of: flag)
            case "--passphrase": options.passphrase = value(of: flag)
            case "--max-bandwidth": options.maximumBandwidth = number(of: flag)
            case "--km-refresh": options.keyRefreshRate = number(of: flag)
            case "--km-preannounce": options.keyPreAnnounce = number(of: flag)
            case "--latency": options.latency = number(of: flag)
            case "--pbkeylen":
                guard let length = SrtKeyLength(rawValue: Int(number(of: flag) as UInt32)) else { fail("--pbkeylen is 16, 24 or 32") }
                options.keyLength = length
            case "--seconds": options.seconds = seconds(of: flag)
            case "--once": options.once = true
            case "--help":
                print(usage)
                exit(0)
            default:
                fail("unknown flag \(flag)")
            }

            index += 1
        }

        if options.listenPort == nil, options.to == nil, options.rendezvous == nil {
            fail("need --listen PORT, --to HOST:PORT or --rendezvous HOST:PORT")
        }

        return options
    }
}

let options = Options.parse(Array(CommandLine.arguments.dropFirst()))

/// Everything at debug and up, to standard error, so interop logs keep the
/// handshake traces.
let logService = LogService(minimumLevel: .debug) { level, source, message in
    FileHandle.standardError.write(Data("\(source): \(message)\n".utf8))
}
let manager = SrtPortManagerService(logService: logService)

/// Whoever is connected gets the stream. One outbound at a time is enough here.
let outbound = Mutex<SrtSocketOutbound?>(nil)
let counters = Mutex((datagrams: 0, bytes: 0, sent: 0, overflowed: 0))

/// How many sockets came up, and how many of those have closed since. The
/// exit status goes by the first and `--once` by the second.
let sockets = Mutex((opened: 0, closed: 0))

nonisolated func own(_ socket: sending SrtSocket) {
    print("ready socket \(socket.socketId)")
    outbound.withLock { $0 = socket.outbound }
    sockets.withLock { $0.opened += 1 }
    Task.detached(priority: .userInitiated) {
        var lastReport = ContinuousClock.now
        for await event in socket.events {
            _ = socket.process(event)
            if ContinuousClock.now - lastReport > .seconds(5) {
                lastReport = ContinuousClock.now
                report(socket)
            }
        }
        report(socket, final: true)
        print("   closed: \(describe(socket.closeReason))")
        sockets.withLock { $0.closed += 1 }
    }
}

nonisolated func report(_ socket: SrtSocket, final: Bool = false) {
    let s = socket.statistics
    print(String(format: "%@ socket %u  sent %d  retrans %d (%d unasked)  acked %d  dropped %d  acks %d  naks %d  ackacks %d  dropreq %d  keepalives %d  peer rtt %.1fms  peer buf %u  km sent %d  refreshes %d  acks ignored %d  naks ignored %d  inbox dropped %d",
                 final ? "──" : "  ", socket.socketId, s.send.sent, s.send.retransmitted, s.tailRetransmissions, s.send.acknowledged, s.send.dropped,
                 s.acksReceived, s.naksReceived, s.ackAcksSent, s.dropRequestsSent, s.keepAlivesSent,
                 Double(s.peerRttMicroseconds) / 1000, s.peerAvailableBuffer, s.keyMaterialSent, s.keyRefreshes,
                 s.acksIgnored, s.naksIgnored, s.inboxDropped))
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

/// Plain UDP in. Each datagram is one SRT message.
let fromPort = options.fromPort
let source: NWListener
do {
    source = try NWListener(using: .udp, on: NWEndpoint.Port(integerLiteral: fromPort))
} catch {
    print("srt-send: cannot listen on UDP port \(fromPort): \(error)")
    exit(1)
}
let sourceQueue = DispatchQueue(label: "srt-send.source")

/// A port that is already taken does not fail the initializer. It is reported
/// here, once the listener has tried to bind.
source.stateUpdateHandler = { state in
    if case .failed(let error) = state {
        print("srt-send: cannot listen on UDP port \(fromPort): \(error)")
        exit(1)
    }
}

source.newConnectionHandler = { connection in
    connection.start(queue: sourceQueue)
    @Sendable nonisolated func pump(_ connection: NWConnection) {
        connection.receiveMessage { data, _, _, error in
            guard error == nil else { return }
            if let data, !data.isEmpty {
                counters.withLock { $0.datagrams += 1; $0.bytes += data.count }
                if let out = outbound.withLock({ $0 }) {
                    switch out.send(data) {
                    case .queued: counters.withLock { $0.sent += 1 }
                    case .overflowed: counters.withLock { $0.overflowed += 1 }
                    case .closed: outbound.withLock { $0 = nil }
                    }
                }
            }
            pump(connection)
        }
    }
    pump(connection)
}
source.start(queue: sourceQueue)

/// Everything the SRT side is set up with, checked before anything is sent.
var srtOptions = SrtOptions()
srtOptions.maximumBandwidth = options.maximumBandwidth
srtOptions.passphrase = options.passphrase
srtOptions.streamId = options.streamId
srtOptions.keyLength = options.keyLength
if let latency = options.latency { srtOptions.latency = .milliseconds(latency) }
if let rate = options.keyRefreshRate {
    srtOptions.keyRefreshRate = rate
    srtOptions.keyPreAnnounce = options.keyPreAnnounce ?? rate / 4
}

/// `--seconds` is the longest the tool runs, counted from here.
let deadline = ContinuousClock.now + .seconds(options.seconds)

/// A listener hands over each caller's socket as it comes up. A call or a
/// rendezvous returns its socket, or throws why there is none, and that ends
/// the run.
if let listenPort = options.listenPort {
    do {
        try manager.addListener(port: listenPort, localAddress: options.bind, options: srtOptions) { socket in
            print("⇄ socket \(socket.socketId) up, peer \(socket.peerSocketId); streaming")
            own(socket)
        }
    } catch {
        print("srt-send: \(error)")
        exit(1)
    }
    print("srt-send: udp://:\(fromPort) → srt listener on :\(listenPort)")
} else {
    let socket: SrtSocket
    do {
        if let rendezvous = options.rendezvous {
            print("srt-send: udp://:\(fromPort) → srt rendezvous with \(rendezvous.host):\(rendezvous.port) from :\(options.localPort)")
            socket = try await manager.rendezvous(host: rendezvous.host, port: rendezvous.port, localPort: options.localPort, options: srtOptions)
        } else {
            let to = options.to!
            print("srt-send: udp://:\(fromPort) → srt caller to \(to.host):\(to.port)")
            socket = try await manager.connect(host: to.host, port: to.port, options: srtOptions)
        }
    } catch SrtError.invalidOptions(let reason) {
        print("srt-send: invalid options: \(reason)")
        exit(1)
    } catch {
        print("srt-send: \(error)")
        exit(3)
    }
    print("⇄ socket \(socket.socketId) up, peer \(socket.peerSocketId); streaming")
    own(socket)
}

/// With `--once` the tool leaves earlier, when the socket's event stream has
/// ended: the peer shut the socket down, or the flow under it failed.
while ContinuousClock.now < deadline {
    try? await Task.sleep(for: .milliseconds(250))
    if options.once, sockets.withLock({ $0.closed }) > 0 { break }
}

/// Close what is open, so the peer hears of it now rather than at its idle
/// timeout, and give the SHUTDOWN a moment to leave.
manager.shutdown()
try? await Task.sleep(for: .milliseconds(100))

let c = counters.withLock { $0 }
print("── source datagrams \(c.datagrams)  bytes \(c.bytes)  forwarded \(c.sent)  overflowed \(c.overflowed)")

/// A run that carried nothing has failed, and a script has to be able to
/// tell that from the exit status.
if sockets.withLock({ $0.opened }) == 0 {
    print("No socket came up.")
    exit(2)
}

if c.sent == 0 {
    print("Nothing forwarded.")
    exit(2)
}
