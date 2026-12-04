# Validation, 2026-12-03

Tests ran on an Apple M2 Max (12 CPU cores, 32 GB RAM), macOS 27.2.1,
Swift 6.4, against the same ROCK 5T used by SwiftRTC. The reference is Debian
libsrt 1.5.4 on ARM64; the local reference is Homebrew libsrt 1.5.7. The ROCK
uses its 1 Gb/s Ethernet interface; the Mac-to-ROCK route uses Wi-Fi.

## Correctness and 4K30 baseline

| Check | Result |
|---|---|
| Debug unit/integration suite, warnings as errors | 334 passed |
| Release unit/integration suite, warnings as errors | 334 passed |
| Existing local libsrt interoperability suite | 22/22 passed |
| Real 4K30, both directions × three roles × clear/AES-256 | 12/12 byte-exact |
| Four simultaneous encrypted 4K30 streams, 60 seconds | 4/4 byte-exact |
| AES-256, 5 Mb/s, 5% bidirectional loss, 20 ms delay, up to 10 ms jitter, 8 Mb/s link | 2/2 byte-exact |
| Native ROCK-to-player, six-second 4K30 source | 179 enqueued, 11 changing snapshots, zero rejected |
| Decoded PNG dimensions, earlier completed run | 3840×2160 |
| Final release AES-256 4K30 regression, send/receive | 2/2 byte-exact |
| Final snapshot rerun | Blocked: desktop session locked |

The baseline is a moving numbered clock pattern: H.264, 3840×2160, 30 fps,
B-frames, a 25 Mb/s CBR video target, and a 30 Mb/s MPEG-TS mux. FFprobe
verified 180 frames for the short source and 1800 for the minute source.
The short source is 22,481,604 bytes; the minute source is 224,981,668 bytes.
The four-stream run delivered 899,926,672 bytes with identical SHA-256 hashes,
about 120 Mb/s aggregate. All four Swift senders acknowledged all 170,959
packets, with zero sender-expiry and inbox drops. Sampled per-process peak
RSS was 14,704–14,992 KiB; reference processes peaked at 16,936–17,112 KiB.
This is transport-process RSS, not total system or decoder memory.

The role matrix includes paced Swift senders at 5 MB/s per stream. Baseline
key rotation is 8192 packets with 2048 packets of pre-announcement. The
impaired-link test uses numbered payloads to isolate transport at 5 Mb/s,
with Swift data/repair pacing at 1 MB/s. It recovered all 12,499,368 bytes
in each direction. Proxy queues remained below 116 KiB.

[Machine-readable baseline results](validation/2026-12-03-baseline.json)
record source/capture hashes, byte counts, peer status and memory peaks.
The commands are in [README.md](README.md). The final suites also cover
unaligned/sliced packet reads and stable UI observation after the performance
refinements. [The concurrency report](PERFORMANCE.md) records the passing
tiers, longer confirmations and deliberate overload failures up to 64 native
renderers.

## Failures found and addressed

- Receive decryption originally happened after TSBPD waiting. Multiple key
  rotations could replace a slot before buffered packets were opened. Payloads
  are now opened on admission, with a nonzero-latency regression across both
  slot replacements.
- Paced send admission originally advanced encryption keys ahead of packets
  still waiting to leave. New data is now sealed at physical transmission;
  retransmission retains the exact original ciphertext. A paced-backlog test
  covers two key switches.
- A small token bucket discarded fractional credit before another packet
  could fit. One packet of quantization headroom preserves the configured
  rate at fractional packet intervals while keeping catch-up bursts bounded.
- Aggressive 256/64 rotation failed under delayed/reordered traffic because
  lost announcements could not recover before the switch. It remains an
  explicit LAN stress setting; it is not the delayed-link baseline. Library
  defaults remain unchanged. CTR payloads have no authentication tag.
- The initial 4K receive matrix lost source UDP datagrams before libsrt read
  them. Requesting a larger receive buffer within the existing kernel limit
  corrected the reference-source bottleneck. All six receive cases passed on
  rerun. The harness now checks per-socket source drops and peer exit status.
- The bare SwiftUI executable did not start its scene in the automated launch.
  Explicit AppKit startup for smoke/benchmark mode hosts the same player view
  and media engine, and allows a real decoded-picture check.

The two existing SwiftRTC user services remained active. Reference tools were
extracted into the ROCK user's own directory; no system package installation,
service changes, sysctl changes or credential storage were needed.

These results cover the stated source, machines and durations. They do not
establish an indefinite soak limit, all-video-content decode capacity, audio
synchronization or glass-to-glass latency. The native frame count deliberately
allows the final pending live-stream pictures; the transport checks allow no
missing or changed bytes.

## Final desktop-state check

The later snapshot rerun received 179 live pictures without decoder rejection,
but returned no displayed image. Native frame counters advanced with zero
drops. Explicit pause and a temporary display-wake assertion did not restore
readback; the Core Graphics session dictionary then confirmed
`CGSSessionScreenIsLocked=true`. That rerun is **not** counted as a picture
pass. The earlier successful PNG and the capacity runs with verified decoded
buffers remain separate evidence. Validation executables now reject a locked
session explicitly. Repeating the final picture check requires an unlocked
Mac desktop; ordinary playback and transport are not disabled when locked.
