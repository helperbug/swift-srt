# ROCK SRT reference peer

The same ROCK 5T used by SwiftRTC is at `192.168.1.94`, user `zetta`.
The host key is the public key pinned by SwiftRTC's device handoff. SwiftSrt
runs on the Apple host; the ROCK runs independent Debian libsrt tools.

`setup.sh` downloads and extracts Debian's `srt-tools` and `libsrt1.5-gnutls`
into `~/.local/share/swift-srt-peer/`. It uses no sudo, installs no service,
and does not alter the existing WebRTC peer or coordinator. The harness
starts short-lived reference processes on ports beginning at 24700 and
stops only the processes it owns. SSH keys or passwords are never stored.
The libsrt process requests a larger UDP input buffer for 4K frame bursts,
within the host's existing kernel limit. No sysctl changes are made; per-socket
input drops are checked explicitly in every transfer.

```sh
bash Interop/rock-peer/setup.sh
swift build -c release -Xswiftc -warnings-as-errors
python3 Scripts/rock-interop.py --bin .build/release
```

Use ordinary SSH authentication for setup. For repeated automated runs,
open an authenticated SSH control master with the pinned host settings and
pass its path as `--control-path PATH` (or `SSH_CONTROL_PATH` for setup).
The harness uses batch mode so an unattended run cannot hang on a password.

The default matrix checks both media directions, caller/listener/rendezvous,
and clear/AES-256 connections: 12 independent cases. Each connection carries
a deterministic byte stream. Success requires the Swift tool to exit normally
and the capture to match both the source byte count and SHA-256 digest.
The baseline is **3840×2160 at 30 fps**, H.264 High with B-frames, a 25 Mb/s
CBR video target, and a 30 Mb/s MPEG-TS mux. A numbered moving test pattern
is generated on demand using `srt-testpattern` and FFmpeg/libx264; FFprobe
checks dimensions, frame rate and frame count. Generated media stays under
`.build/rock-fixtures`, outside Git. The default duration is six seconds.
Feed bursts occur at 30 Hz, so pacing sees frame-sized arrivals.

Encrypted baseline cases rotate every 8192 packets and announce 2048 packets
ahead. These are stress periods, shorter than SRT defaults. The announcement
window must cover control-packet loss and retransmission delay at the chosen
packet rate. Use `--key-refresh 256 --key-preannounce 64` only for the separate
rapid-rotation LAN stress check; that tiny window is unsuitable for the delayed
link test. Results include peer version,
configuration, exact hashes, local/remote logs, and proxy counters.

```sh
# Four simultaneous real 4K30 streams, about 30 Mb/s each, for one minute.
# Swift pacing includes headers and retransmissions at 5 MB/s per stream.
python3 Scripts/rock-interop.py --bin .build/release \
  --case send-caller --encryption aes --streams 4 \
  --seconds 60 --max-bandwidth 5000000

# Isolate loss recovery with numbered payloads at a constrained 5 Mb/s rate.
python3 Scripts/rock-interop.py --bin .build/release \
  --case send-caller --case receive-listener --encryption aes \
  --synthetic --seconds 20 --bitrate 5000000 --loss 0.05 \
  --delay-ms 20 --jitter-ms 10 --link-mbps 8 --max-bandwidth 1000000
```

The optional proxy runs in userspace on the Mac and touches only the test
sockets. Each direction has its own bandwidth schedule. Queued traffic is
bounded to 4096 packets / 8 MiB. Random jitter can reorder packets. The seed
is recorded by the implementation (42 plus stream index). Under overload,
byte-exact success is deliberately not guaranteed; losses and deadlines
remain visible in the logs. Proxy cases support caller/listener roles;
rendezvous is checked directly across the LAN.

Native picture and capacity checks require an unlocked Mac desktop. The
validation executables exit with an explicit blocked result when the session
is locked; successful decode alone does not imply that image readback is
available. This restriction applies to validation mode, not normal playback.

For decoded-picture validation through the native player:

```sh
python3 Scripts/rock-player-smoke.py --bin .build/release --control-path PATH
```

This sends the same six-second 4K30 baseline from ROCK libsrt to the native
player. It checks enqueued frames, changing decoded snapshots, decoder
rejections, and the saved PNG's actual 3840×2160 dimensions. The AppKit smoke
window uses the same media engine as the normal SwiftUI player. Evidence
includes fixture metadata, a decoded PNG, timing CSV and peer/player logs.
Small unit-test fixtures remain deliberately small for deterministic checks.

These tests measure transport correctness and sustained offered load. They
do not claim glass-to-glass latency, audio/video synchronization, physical
network impairment, or a production security audit. Real H.264 scrubbing and
displayed-image checks remain in the Swift test suite.

## Concurrency ramps

```sh
# Start at two streams, increase one at a time, stop on the first byte mismatch.
python3 Scripts/rock-ramp.py --control-path PATH --bin .build/release

# Test real native decode and display, including Apple's dropped-frame counters.
python3 Scripts/rock-player-ramp.py --control-path PATH --bin .build/release

# Isolate the Mac media path from the network using local libsrt reference sources.
python3 Scripts/rock-player-ramp.py --local --bin .build/release
```

Playback uses the existing 150 ms presentation delay by default;
`--presentation-delay-ms` permits explicit latency/headroom experiments without
changing the library default. Reports include the delay and executable SHA-256.

Ramps use the identical 4K30 source and 30 Mb/s mux at every tier. Default runs
are 20 seconds; `--start`, `--maximum`, and `--seconds` select confirmation runs.
The transport ramp requires an exact byte count and SHA-256 match on every
stream. The player ramp requires 4K dimensions, the expected frame count (with
at most the final two pending pictures), zero rejected/not-ready input, and
no additional native display drops after the three-second startup window.
It records the startup counters too; failures are not silently averaged away.
PNG readback is excluded from the timed playback path. CPU percentages are
per-core percentages (100% is one core), sampled once per second. Sum-of-peak
values are upper bounds, not simultaneous utilization measurements.

One authenticated SSH channel multiplexes the reference workers, so SSH's
session-count ceiling cannot masquerade as an SRT concurrency limit. Each run
keeps its configuration, per-stream metrics, resource samples and logs. A
failed tier stops automatically; diagnose it before selecting a higher tier.
The player and direct-media ramps accept `--continue-on-failure` for deliberate
overload sweeps. Every failed tier remains failed, and the report exits nonzero;
this flag never relaxes frame or deadline checks.
The independent bounded TCP probe in `network-probe.py` helps distinguish a
network bottleneck from SRT overhead. Network conditions and other host work
must be considered before calling any observed tier a hardware limit.

For a separate media-only hardware measurement, the direct benchmark demuxes
the source once and supplies its immutable compressed access units to independent
renderer tasks. It exercises sample building, rewind, native decode and native
AppKit layer composition; it excludes SRT, per-stream demuxing and the full
SwiftUI player interface. Source payload storage is shared, so its RSS is not a
per-camera memory estimate. Actual decoded-buffer dimensions are checked for
every stream. It also fails if a source submission misses its 33 ms frame budget.

```sh
python3 Scripts/media-ramp.py --bin .build/release --start 20 --maximum 64 --step 4
```

Use a coarse ramp to bracket a limit, then `--step 1` to resolve the boundary
and a longer `--seconds` run to confirm the passing tier. This is a separate
measurement, not a replacement for the ROCK and complete-player results.
