# swift-srt

Secure Reliable Transport (SRT) in Swift, on Apple's Network framework. SRT
is a protocol created, open-sourced, and maintained by Haivision; this is an
independent implementation with no libsrt code in it. Swift 6 language mode
with compiler-checked ownership and no `nonisolated(unsafe)`. The transport
uses no unchecked Sendable types. Media has one narrow, documented Apple
renderer bridge, with all renderer operations serialized by a per-stream mutex. macOS, iOS and tvOS 26 and later.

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
| Send: sequencing, retransmission on NAK and of a lost tail unasked, too-late drop, keep-alive, flow window | done |
| Encryption: AES-CTR 128, 192 and 256, PBKDF2, RFC 3394 key wrap, key refresh | done |
| Lifecycle: connect timeout, peer idle timeout, SHUTDOWN, refusals with a reason | done |
| Addresses: host names, IPv4 and IPv6 | done |
| Loss | every packet recovered through 20% loss each way, at 200 ms and at 1 s latency |
| MPEG-TS demux, H.264 and HEVC to `CMSampleBuffer`, SwiftUI player | done; AAC is demuxed but not played |
| Player: rewind buffer, pause, frame step, scrub, rate, go live, snapshot, many streams at once | done |
| Bandwidth pacing | optional bounded data/retransmission token bucket; control packets bypass it |
| Bonding, FEC, file mode, AES-GCM | out of scope |

"Interoperates with libsrt 1.5.7" means what `Scripts/interop.sh` runs
against `srt-live-transmit`: us as listener, caller and rendezvous peer, in
the clear and encrypted, sending and receiving, 5% and 10% loss, the last
packet lost on its way to libsrt, key refresh, latency and key length
negotiation, and the four refusals for a wrong or missing passphrase. The
loss figures come from libsrt sending through
`srt-netem`. A final packet lost on its way from libsrt stays lost: nothing
after it reveals the gap to the receiver, and libsrt's live mode never sends
it again unasked. Our sender does. Once nothing new has gone out and the
acknowledgement has stood still for a round trip and three SYN intervals,
whatever it still holds goes out again, each round waiting longer, until the
peer acknowledges it or too-late drop lets go of it. A copy the receiver
already holds is answered with its acknowledgement again, so a lost ACK is
mended the same way.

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
        outbound.send(chunk)                     // admitted, rejected for capacity, or closed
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

## Admission, pacing, and overload

`SrtSocketOutbound.send` rejects new work with `.overflowed` when the inbox
is full; it never evicts an already accepted payload. `.queued` means inbox
admission, not delivery or acknowledgement: protocol-window/deadline drops
remain explicit in socket statistics. `close()` seals outbound admission and
has a reserved queue slot. Network control packets have a separate reserve,
and timer ticks coalesce. The default outbound byte budget is 8 MiB and the
maximum single message is 1 MiB (`sendQueueBytes`, `maximumMessageSize`).
A fragmented message must fit the entire available send window before any
fragment gets a sequence number or goes on the wire. A known zero peer
window admits no new data.

Set `options.maximumBandwidth` to an explicit **SRT data bytes/second** limit,
including each packet's 16-byte SRT header and retransmissions. Control
packets bypass this queue. The token bucket holds at most two milliseconds
of credit plus one full packet of quantization headroom, prioritizes repairs, deduplicates queued
copies, expires packets that miss the peer's delivery window, and bounds its
queue. `nil` preserves application-paced behavior. Paced sockets use a 1 ms
wake-up timer; normal protocol timers still run at their 10 ms interval.
Scheduling jitter may reduce achieved throughput; this is an upper bound,
not a bandwidth guarantee or adaptive congestion controller.

`srt-send --max-bandwidth BYTES` enables this policy in the CLI. Statistics
include `pacingQueued`, `pacedPacketsSent`, `pacingExpired`, and `pacingRejected`.
`outbound.close()` drains the paced queue (or expires stale work) before
SHUTDOWN; it does not promise acknowledgement of every queued message.

## Encryption

Set `options.passphrase` on both ends: 10 to 80 bytes of UTF-8. The key
length is `options.keyLength` (`.aes128`, `.aes192` or `.aes256`); left unset,
a caller takes what the listener requires, and the side that answers follows
the side that starts. Streams are AES-CTR; a peer asking for AES-GCM is
refused. A wrong passphrase, or one on only one side, refuses the connection
with the reason on the wire, `.badSecret` or `.unsecure`, and nothing is ever
sent in the clear instead. Keys are replaced every 2^24 packets, the new one
announced 2^16 packets ahead (`options.keyRefreshRate`, `keyPreAnnounce`),
and swift-srt follows a peer that refreshes on its own schedule. New data is
sealed when physically emitted, including when paced, and accepted receive
packets are opened before TSBPD buffering. Key rotation cannot invalidate a
local backlog. A custom pre-announcement window must still cover network
loss and recovery time; AES-CTR does not authenticate payloads.

## Using it in an app

On iOS, iPadOS, visionOS and macOS 15 or later, talking to other machines on
the local network needs the user's permission: add
`NSLocalNetworkUsageDescription` to the app's Info.plist. Until the user
allows it, a connection waits rather than fails. A sandboxed Mac app needs
both `com.apple.security.network.client` and
`com.apple.security.network.server` to call and to listen. Tools run from
Terminal are exempt, and the simulator does not enforce the permission. SRT
is unicast, so no multicast entitlement is involved.

## Playing

`SwiftSrtMedia` turns a socket into a picture: `TsDemuxer` finds the access
units in the transport stream, `VideoSampleBuilder` turns H.264 and HEVC
into `CMSampleBuffer`s, and `SrtVideoRenderer` owns an
`AVSampleBufferDisplayLayer` and the clock that drives it, slaved to the
source so arrival jitter never reaches the screen. `SrtPlayer` is an
observable model that listens on any number of ports, calls or meets any
number of peers, and gives each socket a renderer of its own; `SrtVideoView`
hosts a renderer's layer in SwiftUI, AppKit or UIKit.

The player feeds each renderer through one long-lived background media task.
Sample building, rewind bookkeeping, enqueue, and playback state are serialized
by `SrtVideoInput`; UI observation is sampled at 10 Hz rather than delivered
per frame. The display layer is for UI layout only: applications must not
also manipulate its `sampleBufferRenderer`. This OS 26 compatibility bridge
follows Apple's documented [background enqueue support](https://developer.apple.com/documentation/avfoundation/avsamplebufferdisplaylayer/samplebufferrenderer).

`SocketPipeline.units` is an `AccessUnitStream` with count and byte limits
(default 256 units / 16 MiB). Dropping a compressed unit marks the next
retained unit on that PID as following loss. An oversized incoming unit marks
future units, not older queued ones. The sample builder's existing recovery
policy therefore covers local overload as well as network loss.

Behind the live edge, each renderer keeps the last minute of pictures
compressed in a `RewindBuffer`, trimmed a whole keyframe group at a time so
its oldest picture is always one a decoder can start from. That is what
`pause()`, `step(_:)`, `seek(to:)`, `skip(by:)`, `setRate(_:)` and
`goLive()` play out of; `timeline` says where the playhead is against it,
and `snapshot()` is the picture on screen. A seek decodes from the nearest
keyframe to the picture it wants and shows only that one, so a scrub lands
on the frame; stepping follows presentation order, B-frames and all; going
live decodes the run-up out of the buffer rather than waiting for the next
keyframe. The window and its byte cap are `SrtRenderOptions`, with the
presentation delay and the loss policy. The rewind byte limit is now hard:
if even the newest keyframe group exceeds it, the buffer discards that group
and waits for a fresh keyframe. Limits apply per stream; they do not measure
or cap Apple decoder allocations or total multi-stream GPU memory.

```swift
import SwiftSrtMedia

@MainActor
func play() async throws {
    let player = SrtPlayer(rendering: SrtRenderOptions(presentationDelay: .milliseconds(150), rewindWindow: .seconds(60)))
    try player.listen(on: 9000)                                          // every caller becomes a stream
    try await player.open(try SrtURL("srt://10.0.0.5:9000?streamid=camera-2&passphrase=correct-horse-battery"))

    let renderer = player.newest!.renderer                               // SrtVideoView(renderer:) shows it
    renderer.pause()
    renderer.step(.backward)                                             // one picture, in presentation order
    renderer.seek(to: renderer.timeline!.end - 12.4)                     // 12.4 s behind live, to the frame
    renderer.setRate(2)                                                  // catches the live edge up and goes live
    renderer.goLive()
    let png = renderer.snapshotPNG()
}
```

`SrtURL` reads and writes the `srt://host:port?streamid=…&passphrase=…`
form that libsrt's tools, ffmpeg and VLC share: `mode`, `streamid`,
`passphrase`, `pbkeylen`, `latency`, `port` and `adapter` among its keys. No
host, or `mode=listener`, is a listener.

## Targets

- `SwiftSrt` -- the transport, and `SrtURL`.
- `SwiftSrtMedia` -- `TsDemuxer`, `VideoSampleBuilder`, `RewindBuffer`,
  `SrtVideoRenderer`, `SrtRenderOptions`, `SrtVideoView` (SwiftUI, AppKit
  and UIKit), `SrtPlayer`, `SrtPlayerStream`.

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

`srt-player` is a native player with a minute of rewind: pause, step a
frame with the arrow keys, scrub the timeline, play behind live at a quarter
to four times speed, go back to live, save a snapshot. It takes any number of
`--port`, `--connect HOST:PORT` and `--url srt://...` at once, a
`--rendezvous HOST:PORT`, and opens more from the Open Stream sheet (⌘O);
every stream gets its own picture, shown one at a time or all in a grid
(⌘G, `--grid`), with the controls on the focused one (⌘1 to ⌘9, or click a
tile) and an inspector of their statistics (⌥⌘I). `--delay`, `--rewind` and
`--loss` set the presentation delay, the rewind window and what happens
after loss. The Playback menu lists the keys; `srt-player --help` the flags.

The other direction, with VLC as the receiver:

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

`srt-netem --drop-data 1,600` drops the first and the 600th data packet
toward the target the first time they go by and lets their retransmissions
through, which is how `Scripts/interop.sh` loses the last packet of a stream
on purpose. With `srt-send` behind the proxy, `srt-send`'s report says how
many packets went out again `unasked`.

## Tests

`swift test` covers the wire format, with bytes captured from libsrt; the
handshakes, their refusals and what they negotiate; the receive and send
engines; encryption and key refresh; streams through the real manager over
loopback -- clean, encrypted, sixteen callers, 5% loss, IPv6 and host names
-- with connect timeouts, cancellation, idle timeouts and closing; the
demuxer, the sample builder, the rewind buffer, srt:// addresses and the
player; the impairment decisions; and scrubbing on real video, six seconds
of the test pattern in `Tests/SwiftSrtTests/Fixtures` with and without
B-frames, where which frame is on screen is read back off the decoded
picture. `Scripts/make-fixtures.sh` regenerates the clips;
`Scripts/interop.sh` runs 22 cases against libsrt's `srt-live-transmit`.

## ROCK interoperability

The ROCK integration baseline is real **4K30 (3840×2160, 30 fps)** H.264 at a
30 Mb/s MPEG-TS rate, generated on demand. See [the ROCK guide](Interop/rock-peer/README.md)
for the role matrix, four-stream load run and native decoded-picture check.

The [ROCK reference peer guide](Interop/rock-peer/README.md) runs the same
Swift tools against an independent libsrt process on the WebRTC test host.
It includes both directions, all connection roles, AES-256 key refresh,
concurrent streams, configurable load, and bounded userspace impairments.
The existing `Scripts/interop.sh` remains the local 22-case regression suite.

Playback performance is observable through `performanceMetrics()`, which copies
native decode/display counters into Sendable values. `framesEnqueued` counts
submissions; `framesPresented` remains a compatibility alias, not proof of
presentation. The [validation record](Interop/rock-peer/VALIDATION.md) and
[performance experiments](Interop/rock-peer/PERFORMANCE.md) separate transport,
whole-player, and isolated-media results.

## License

MIT. This is an independent implementation of the SRT protocol, written from
the IETF Internet-Draft [draft-sharabayko-srt-01](https://datatracker.ietf.org/doc/html/draft-sharabayko-srt-01)
and verified against libsrt 1.5.7, which serves only as the peer in
interoperability tests. No libsrt code (MPL 2.0) is included. The
documentation and diagrams here are our own.

SRT is a registered trademark of Haivision. This project is not affiliated
with or endorsed by Haivision or the SRT Alliance.
