# 4K30 capacity experiments, 2026-12-03

All tiers use the same H.264 clock-pattern workload: 3840×2160, 30 fps,
B-frames, a 25 Mb/s video target and 30 Mb/s MPEG-TS mux. These are observed
limits of this source and host configuration, not universal hardware ratings.

## What passed

| Path | Concurrent streams | Duration | Presentation delay | Result |
|---|---:|---:|---:|---|
| Swift senders → ROCK, AES-256 | 4 | 60 s | Transport only | 899,926,672 bytes, exact hashes |
| Swift senders → ROCK, AES-256 | 2, 3, 4, 5, 6 | 20 s each | Transport only | Every stream byte-exact |
| ROCK → complete native player | 2, 3, 4 | 20 s each | 150 ms | All expected frames; no native display drops |
| Local libsrt → complete player | 12 | **60 s** | **150 ms** | Full 4K decode; no additional display drops after startup |
| Local libsrt → complete player | 13 through 19 | 20 s each | 300 ms | Passed the strict frame/deadline checks |
| Local libsrt → complete player | 20 | 20 s | 500 ms | Passed; every decoded buffer confirmed 3840×2160 |

The twelve-stream minute run peaked at 2,631 MiB player RSS and 194% CPU.
100% CPU means one core, not the whole 12-core M2 Max. RSS includes the
minute of compressed rewind history, but excludes some system/decoder/GPU
allocations and the reference sources. A 60-second run is not an indefinite
soak or a claim that every camera scene has the same decode cost.

The default library presentation delay remains 150 ms. Larger delays in the
table are explicit experiments that trade latency for scheduling headroom.
SRT latency in the player transport runs is 1000 ms; none of these values is
a measured glass-to-glass latency.

## Where it failed

The Mac reaches the ROCK through Wi-Fi. The ROCK Ethernet link is 1 Gb/s;
the Mac reported an 802.11ax 5 GHz, 40 MHz link at a 344 Mb/s physical rate.
An independent four-connection TCP probe delivered about 163 Mb/s at that
moment. Seven outgoing 4K streams (210 Mb/s offered) failed byte equality,
with RTT growing from roughly 10 ms into hundreds of milliseconds. Five
incoming streams failed to supply every video frame while native decoder
drops remained zero. Direction and wireless conditions matter: the short
six-stream outgoing pass is not a guaranteed Wi-Fi capacity rating.

Local full-player tests removed that network limit. At 150 ms, twelve
streams passed after the refinements; thirteen missed two additional display
deadlines. At 300 ms, nineteen passed and twenty heavily dropped one stream.
Increasing headroom to 500 ms let twenty pass for twenty seconds, while
twenty-one missed one display deadline. The subsequent **twenty-stream,
60-second confirmation failed**: two additional native display drops across
two streams, despite complete transport input, no local queue loss and no
late sample submissions. It peaked at 4,420 MiB player RSS and 336% CPU.
Twenty streams is therefore a short-run result, not a sustained passing tier.
We retained these failures rather than weakening the pass criteria. A single missed deadline alone is not proof of silicon saturation.

The full-player overload sweep failed at 22 and 24 streams even with complete
transport input. At 26 and above, the numerous local UDP feeders and reference
senders also overloaded the host, so those tiers do not isolate decoder
capacity. The 30-stream tier additionally lost a reference-helper result and
is recorded as a harness/source failure, not a decoder measurement.

## Native-media isolation

`srt-media-benchmark` demuxes the file once, then feeds the same immutable
compressed access units to independent renderer tasks and native layers.
It retains sample building, rewind, decode, display scheduling and actual
4K decoded-buffer checks. It excludes SRT, per-stream demuxing, the local
reference senders, and the full SwiftUI player interface. Shared compressed
storage means its RSS cannot be used as a per-camera memory estimate.

At twenty streams the strict run missed five display deadlines, despite all
source submissions being on time. The higher sweep made the native-media
failure unambiguous:

| Independent 4K30 renderers | Submitted frames | Native drops after warm-up | Late source submissions |
|---:|---:|---:|---:|
| 24 | 14,400 | 2,005 | 0 |
| 32 | 19,200 | 12,525 | 0 |
| 40 | 24,000 | 19,039 | 0 |
| 48 | 28,800 | 23,549 | 0 |
| 56 | 33,600 | 28,058 | 12 |
| 64 | 38,400 | 31,563 | 652 |

These runs used 500 ms presentation headroom and verified 3840×2160 decoded
buffers for every renderer. At 24 and 32 streams the benchmark process used
under one CPU core; source scheduling remained on time. This locates the
failure in the native decode/display path, rather than in SRT or Swift's
source submission loop. It does not establish whether the ultimate boundary
is decoder hardware, driver resource management or framework scheduling.
General GPU utilization is not a measurement of the dedicated media decoder.

## Changes guided by the tests

- SRT header words now use bounded unaligned reads rather than allocating
  four-byte slices. Bounds checks also reject overflowing offsets safely.
- TS framing borrows each 188-byte packet in place rather than allocating a
  Data and UInt8 array for every packet. Payload ownership remains explicit.
- Stable presentation state has separate observation invalidation from the
  ten-Hz counters. Unchanged video tiles no longer rebuild for each statistics
  tick. Twelve streams subsequently passed at 150 ms, including the minute
  confirmation. Peak CPU changed from about 207% to 195% in short runs; this
  is not a statistically controlled speedup claim.
- Native performance counters and decoded-buffer size checks distinguish
  submitted samples from successful display. `framesEnqueued` makes that
  distinction explicit; `framesPresented` remains a compatibility alias.
- Reference workers share one SSH channel, close their pipes after exit,
  report their own resource use, and expose source UDP drops. SSH/session
  limits and input-buffer losses cannot silently count as library failures.

[Compact experiment data](validation/2026-12-03-performance.json) preserves
failed tiers as well as passes. [The command guide](README.md) documents the
separate transport, complete-player and direct-media ramps. Wired networking
is needed to test higher whole-pipeline counts against the ROCK without the
current Wi-Fi bottleneck; local results are not a substitute for that run.
