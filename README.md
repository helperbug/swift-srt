# swift-srt

Secure Reliable Transport (SRT) in Swift, on Apple's Network framework. SRT
is a protocol created, open-sourced, and maintained by Haivision; this is an
independent implementation with no libsrt code in it. Swift 6 language mode
with full data-race safety, no `@unchecked Sendable`, no
`nonisolated(unsafe)`. macOS, iOS and tvOS 26 and later.

The wire protocol follows the SRT specification and is checked against
libsrt 1.5.7 in every role. The API is Swift-native: a call returns its
socket or throws why not, a listener hands each socket to a closure, sockets
are values you own, and the library spawns no tasks of its own for the data
path.

## Status

Pre-alpha: the API may still change.

| | State |
|---|---|
| Caller, listener and rendezvous handshakes | done |
| Receive: reorder buffer, ACK, NAK, RTT, TSBPD with drift tracing, too-late drop | done |
| Send: sequencing, retransmission on NAK, too-late drop, keep-alive, flow window | done |
| Encryption: AES-CTR 128, 192 and 256, PBKDF2, RFC 3394 key wrap, key refresh | done |
| Lifecycle: connect timeout, peer idle timeout, SHUTDOWN, refusals with a reason | done |
| Addresses: host names, IPv4 and IPv6 | done |
| Loss | every packet recovered through 20% loss each way, at 200 ms and at 1 s latency |
| MPEG-TS demux, H.264 and HEVC to `CMSampleBuffer`, SwiftUI player | done; AAC is demuxed but not played |
| Bandwidth pacing | not yet: the application paces, retransmissions are not smoothed |
| Bonding, FEC, file mode, AES-GCM | out of scope |

"Interoperates with libsrt 1.5.7" means what `Scripts/interop.sh` runs
against `srt-live-transmit`: us as listener, caller and rendezvous peer, in
the clear and encrypted, sending and receiving, 5% and 10% loss, key refresh,
latency and key length negotiation, and the four refusals for a wrong or
missing passphrase. The loss figures come from libsrt sending through
`srt-netem`. A lost final packet cannot be recovered, since nothing after it
reveals the gap; that holds for libsrt as well.

## Design

One thread reads datagrams off the wire and routes each by destination socket
ID into that socket's stream. Whoever owns a socket drives it: their task
pulls events and runs the protocol -- ACKs, NAKs, retransmissions,
keep-alives -- and gets back payload. Fan-out across cameras is the
application's choice of tasks, not the library's.

```swift
import Foundation
import Network
import SwiftSrt

/// Yours: what to do with each payload -- MPEG-TS, 1316 bytes at a time --
/// and with statistics.
nonisolated func decode(_ payload: Data) { }
nonisolated func report(_ statistics: SrtSocketStatistics) { }

let manager = SrtPortManagerService()

var options = SrtOptions()
options.passphrase = "correct-horse-battery"    // nil sends in the clear
options.latency = .milliseconds(200)

// Listen. Each socket that comes up is handed over, and whoever it is handed
// to owns it: nothing moves until the owner drives it.
try manager.addListener(port: 9000, options: options) { socket in
    Task.detached {
        for await payload in socket.payloads {
            decode(payload)
        }
        print("closed: \(String(describing: socket.closeReason))")
    }
}

// Call. The socket, or an SrtError saying why not: .rejected(reason),
// .connectTimeout, .transport(error) or .cancelled.
@MainActor
func send(_ chunks: [Data]) async throws {
    let socket = try await manager.connect(host: "10.0.0.5", port: 9000, options: options)
    let outbound = socket.outbound               // Sendable: hand it to whatever produces data
    let running = Task.detached { await socket.run() }   // a socket that only sends
    for chunk in chunks {
        outbound.send(chunk)                     // .queued, .overflowed or .closed
    }
    outbound.close()                             // what is queued goes first, then SHUTDOWN
    await running.value
}

// For statistics as it goes, drive the socket yourself: each event through
// `process`, which hands back whatever payload has come due.
nonisolated func consume(_ socket: sending SrtSocket) {
    Task.detached {
        var last = ContinuousClock.now
        for await event in socket.events {
            for frame in socket.process(event) {
                decode(frame.payload)
            }
            if ContinuousClock.now - last > .seconds(1) {
                last = .now
                report(socket.statistics)        // lost, retransmitted, RTT, latency...
            }
        }
    }
}
```

`socket.close()` closes a socket from the task that owns it, and
`outbound.close()` from anywhere once what is queued has gone; either way the
peer hears a SHUTDOWN. `closeReason` says how a socket ended: `.peerShutdown`,
`.peerIdleTimeout` (five seconds of silence), `.localClose`,
`.transportFailed` or `.sequenceDiscrepancy`.

A listener can take or refuse each caller before a socket exists, by stream
ID or address, with a passphrase of its own:

```swift
try manager.addListener(port: 9000, accept: { request in
    request.streamId == "camera-1" ? .accept(passphrase: "correct-horse-battery") : .reject(.forbidden)
}) { socket in /* ... */ }
```

## Encryption

Set `options.passphrase` on both ends: 10 to 80 bytes of UTF-8. The key
length is `options.keyLength` (`.aes128`, `.aes192` or `.aes256`); left unset,
a caller takes what the listener requires, and the side that answers follows
the side that starts. Streams are AES-CTR; a peer asking for AES-GCM is
refused. A wrong passphrase, or one on only one side, refuses the connection
with the reason on the wire, `.badSecret` or `.unsecure`, and nothing is ever
sent in the clear instead. Keys are replaced every 2^24 packets, the new one
announced 2^16 packets ahead (`options.keyRefreshRate`, `keyPreAnnounce`),
and swift-srt follows a peer that refreshes on its own schedule.

## Using it in an app

On iOS, iPadOS, visionOS and macOS 15 or later, talking to other machines on
the local network needs the user's permission: add
`NSLocalNetworkUsageDescription` to the app's Info.plist. Until the user
allows it, a connection waits rather than fails. A sandboxed Mac app needs
both `com.apple.security.network.client` and
`com.apple.security.network.server` to call and to listen. Tools run from
Terminal are exempt, and the simulator does not enforce the permission. SRT
is unicast, so no multicast entitlement is involved.

## Targets

- `SwiftSrt` -- the transport.
- `SwiftSrtMedia` -- `TsDemuxer`, `VideoSampleBuilder`, `SrtVideoRenderer`,
  `SrtVideoView` (SwiftUI, AppKit and UIKit), `SrtPlayer`.

The package also builds, for its own use, `SrtNetem` -- a UDP proxy that
drops and reorders on purpose -- and the command-line tools `srt-receive`,
`srt-send`, `srt-player`, `srt-netem` and `srt-testpattern`.

## Try it

You need libsrt's tools as the other end: `brew install srt`. The tools stop
by themselves: `srt-receive` after 30 s, `srt-send` and `srt-netem` after
60 s, unless `--seconds` says otherwise. `srt-send --help` and
`srt-receive --help` list their flags.

```sh
swift build

# a 60 s test clip with a frame counter burned in
.build/debug/srt-testpattern | ffmpeg -f rawvideo -pix_fmt bgra -s 1280x720 -r 30 -i - \
  -c:v libx264 -tune zerolatency -g 30 -pix_fmt yuv420p -f mpegts clock.ts

# 1. our player (add --passphrase on both ends to encrypt)
.build/debug/srt-player --port 9000

# 2. libsrt sends to it
srt-live-transmit "udp://:1235" "srt://127.0.0.1:9000?mode=caller&latency=200" &
ffmpeg -re -stream_loop -1 -i clock.ts -c copy -f mpegts "udp://127.0.0.1:1235?pkt_size=1316"
```

`srt-player --connect HOST:PORT` calls a listener instead. The other
direction, with VLC as the receiver:

```sh
.build/debug/srt-send --from 1237 --listen 9100 --seconds 600 &
ffmpeg -re -stream_loop -1 -i clock.ts -c copy -f mpegts "udp://127.0.0.1:1237?pkt_size=1316" &
open -a VLC srt://127.0.0.1:9100
# encrypted: add --passphrase to srt-send and use srt://127.0.0.1:9100?passphrase=...
```

`srt-send` and `srt-receive` both listen (`--listen`, `--port`), call
(`--to HOST:PORT`, a name or `[v6]` address) and meet (`--rendezvous`), and
take `--latency MS`, `--passphrase`, `--pbkeylen 16|24|32` and `--streamid`;
`srt-send` also takes `--km-refresh PACKETS`. Rendezvous, for two peers
behind NATs, each binding a local port and calling the other. On one machine
the two sides need different ports; `port=` is what makes `srt-live-transmit`
bind its own rather than the target's:

```sh
.build/debug/srt-receive --port 9300 --rendezvous 127.0.0.1:9301 &
srt-live-transmit "udp://:1236" "srt://127.0.0.1:9300?mode=rendezvous&port=9301&latency=200"
```

To see loss handling, put `srt-netem` in the path and compare the captured
bytes with the source:

```sh
# a 15 s clip
.build/debug/srt-testpattern --frames 450 | ffmpeg -f rawvideo -pix_fmt bgra -s 1280x720 -r 30 -i - \
  -c:v libx264 -tune zerolatency -g 30 -pix_fmt yuv420p -f mpegts clip.ts

.build/debug/srt-receive --port 9100 --out capture.ts --seconds 25 &
.build/debug/srt-netem --listen 9101 --to 127.0.0.1:9100 --loss 0.05 --seed 42 --seconds 25 &
srt-live-transmit "udp://:1236" "srt://127.0.0.1:9101?mode=caller&latency=1000" &
sleep 2          # let the handshake finish; srt-live-transmit drops what comes before
ffmpeg -re -i clip.ts -c copy -f mpegts "udp://127.0.0.1:1236?pkt_size=1316"
wait %1          # srt-receive stops after its 25 s
kill %3          # srt-live-transmit does not stop by itself
cmp clip.ts capture.ts && echo identical
```

## Tests

`swift test` covers the wire format, with bytes captured from libsrt; the
handshakes, their refusals and what they negotiate; the receive and send
engines; encryption and key refresh; streams through the real manager over
loopback -- clean, encrypted, sixteen callers, 5% loss, IPv6 and host names
-- with connect timeouts, cancellation, idle timeouts and closing; the
demuxer, the sample builder and the player; and the impairment decisions.
`Scripts/interop.sh` runs 21 cases against libsrt's `srt-live-transmit`.

## License

MIT. This is an independent implementation of the SRT protocol, written from
the IETF Internet-Draft [draft-sharabayko-srt-01](https://datatracker.ietf.org/doc/html/draft-sharabayko-srt-01)
and verified against libsrt 1.5.7, which serves only as the peer in
interoperability tests. No libsrt code (MPL 2.0) is included. The
documentation and diagrams here are our own.

SRT is a registered trademark of Haivision. This project is not affiliated
with or endorsed by Haivision or the SRT Alliance.
