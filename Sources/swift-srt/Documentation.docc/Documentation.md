# ``SwiftSrt``

Secure Reliable Transport (SRT) in Swift, on Apple's Network framework.

## Overview

![doclogo](doclogo.png)

SRT is a protocol created, open-sourced, and maintained by Haivision; this is
an independent implementation with no libsrt code in it. It is written in the
Swift 6 language mode with full data-race safety, and runs on macOS, iOS and
tvOS 26 and later.

The wire protocol follows the SRT specification and is checked against
libsrt 1.5.7 in every role. A call returns its socket or throws why not, a
listener hands each socket to a closure, sockets are values you own, and the
library spawns no tasks of its own for the data path.

### Status

Pre-alpha: the API may still change.

| | State |
|---|---|
| Caller, listener and rendezvous handshakes | done |
| Receive: reorder buffer, ACK, NAK, RTT, TSBPD with drift tracing, too-late drop | done |
| Send: sequencing, retransmission on NAK and of a lost tail unasked, too-late drop, keep-alive, flow window | done |
| Encryption: AES-CTR 128, 192 and 256, PBKDF2, RFC 3394 key wrap, key refresh | done |
| Lifecycle: connect timeout, peer idle timeout, SHUTDOWN, refusals with a reason | done |
| Addresses: host names, IPv4 and IPv6 | done |
| Bandwidth pacing | not yet |
| Bonding, FEC, file mode, AES-GCM | out of scope |

### Design

One thread reads datagrams off the wire and routes each by destination socket
ID into that socket's stream. Whoever owns a socket drives it: their task
pulls events and runs the protocol -- ACKs, NAKs, retransmissions,
keep-alives -- and gets back payload.

```swift
let manager = SrtPortManagerService()

var options = SrtOptions()
options.passphrase = "correct-horse-battery"

// Listen: each socket that comes up is handed over.
try manager.addListener(port: 9000, options: options) { socket in
    Task.detached {
        for await payload in socket.payloads {
            decode(payload)
        }
    }
}

// Call: the socket, or an SrtError saying why not.
let socket = try await manager.connect(host: "10.0.0.5", port: 9000, options: options)
```

A socket is driven in one of three ways: `for await payload in
socket.payloads` to receive, `await socket.run()` for a socket that only
sends through its `outbound`, or `for await event in socket.events` with
`process(_:)` for an owner that also reads `statistics` as it goes.

### Encryption

Both ends derive the same key-encrypting key (KEK) from the passphrase and a
salt with PBKDF2. The side that starts the handshake generates the
stream-encrypting key (SEK), wraps it with the KEK as RFC 3394 describes, and
sends it with the salt in its key material; the other side unwraps it. A
wrong passphrase fails the unwrap, and the connection is refused with the
reason on the wire -- never continued in the clear. Keys are replaced every
2^24 packets, the next one announced 2^16 packets ahead.

### Acknowledgement

The receiver sends a full ACK every 10 ms while data arrives. Besides the
next sequence number it expects, it carries the round-trip time and its
variance, the space left in the receive buffer and the rates it measures.
The sender answers each with an ACKACK, from which the receiver measures the
round trip.

![The full ACK control packet](acknowledgement-frame.png)

### License

MIT. Written from the IETF Internet-Draft draft-sharabayko-srt-01 and
verified against libsrt 1.5.7, which serves only as the peer in
interoperability tests. SRT is a registered trademark of Haivision; this
project is not affiliated with or endorsed by Haivision or the SRT Alliance.

## Topics

### Connecting

- ``SrtPortManagerService``
- ``SrtOptions``
- ``SrtURL``
- ``SrtKeyLength``
- ``SrtError``
- ``SrtRejectReason``
- ``SrtConnectionRequest``
- ``SrtAcceptDecision``

### Sockets

- ``SrtSocket``
- ``SrtSocketOutbound``
- ``SrtSendResult``
- ``SrtSocketEvent``
- ``SrtPacket``
- ``SrtFrame``
- ``SrtCloseReason``

### Statistics

- ``SrtSocketStatistics``
- ``SrtReceiveStatistics``
- ``SrtSendStatistics``

### Flows and listeners

- ``UdpHeader``
- ``SrtConnectionProtocol``
- ``ConnectionStates``
- ``SrtPortListenerProtocol``
- ``SrtPortListenerStates``

### Logging

- ``LogService``
- ``LogServiceProtocol``
- ``LogLevel``
