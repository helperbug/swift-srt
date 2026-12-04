// UI owns the layer. A mutex transfers and serializes all mutable playback
// state; one long-lived media consumer feeds it without main-actor frame hops.
#if !os(watchOS)
import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import Observation
import Synchronization
import UniformTypeIdentifiers

/// Native decoder/display counters, copied into Sendable values at the framework callback.
public struct SrtVideoPerformance: Sendable, Codable {
    public let totalFrames: Int
    public let droppedFrames: Int
    public let corruptedFrames: Int
    public let accumulatedFrameDelay: Double
}

private struct RendererPresentation: Sendable, Equatable {
    let state: SrtVideoRenderer.State
    let playback: SrtVideoRenderer.Playback
    let size: CGSize?
    let codec: ElementaryStreamType?
}

@MainActor
@Observable
public final class SrtVideoRenderer {
    /// What the renderer is showing, for a UI to follow.
    public enum State: Sendable, Equatable {
        /// Nothing yet, or the stream has ended.
        case idle
        /// Video is arriving; the first keyframe has not.
        case waitingForKeyframe
        case playing
        /// Was playing, and nothing has arrived for two seconds.
        case stalled
        /// The last unit could not be decoded, and why.
        case failed(String)
    }

    /// Where the picture comes from.
    public enum Playback: Sendable, Equatable {
        /// Following the stream as it arrives.
        case live
        /// Holding one picture; the rewind buffer goes on filling.
        case paused
        /// Playing out of the rewind buffer, behind the live edge, at `rate`.
        case timeshift(rate: Double)
    }

    /// The rewind buffer and the playhead at one moment, in seconds of the
    /// stream's own clock. Read it when drawing; nothing announces a change
    /// of position, so a timeline view reads it on a timer.
    public struct Timeline: Sendable, Equatable {
        /// The oldest picture that can be shown.
        public var start: Double
        /// The newest picture received: the live edge.
        public var end: Double
        /// What the clock is at: the picture on screen.
        public var position: Double
        /// How far back the buffer is allowed to reach.
        public var window: Double
        public var playback: Playback

        /// Seconds from the picture shown to the live edge; 0 when live.
        public var behindLive: Double { max(0, end - position) }
        public var isLive: Bool { playback == .live }
        /// Playing or following; not holding one picture.
        public var isPlaying: Bool { playback != .paused }
        /// The rate, 1 at live, 0 while paused.
        public var rate: Double {
            switch playback {
            case .live: return 1
            case .paused: return 0
            case .timeshift(let rate): return rate
            }
        }
    }


    public enum StepDirection: Sendable { case backward, forward }
    public static let rates: [Double] = [0.25, 0.5, 1, 2, 4]
    @ObservationIgnored public let layer: AVSampleBufferDisplayLayer
    @ObservationIgnored public let options: SrtRenderOptions
    @ObservationIgnored public let presentationDelay: CMTime
    /// Sendable entry point for the stream's media owner. Payloads stay off UI.
    @ObservationIgnored public nonisolated let input: SrtVideoInput
    @ObservationIgnored private var observations: Task<Void, Never>?
    private var revision = 0
    private var presentationRevision = 0
    @ObservationIgnored private var lastPresentation: RendererPresentation?

    private func refreshObservation() {
        let presentation = input.read { RendererPresentation(state: $0.state, playback: $0.playback, size: $0.videoSize, codec: $0.codec) }
        if presentation != lastPresentation {
            lastPresentation = presentation
            presentationRevision &+= 1
        }
        revision &+= 1
    }

    public init(options: SrtRenderOptions = SrtRenderOptions(), traceURL: URL? = nil) {
        self.options = options
        presentationDelay = CMTime(value: CMTimeValue(options.presentationDelay.wholeMilliseconds), timescale: 1000)
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        self.layer = layer
        var created: CMTimebase?
        let result = CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &created)
        guard result == noErr, let timebase = created else { preconditionFailure("Unable to create presentation clock") }
        CMTimebaseSetRate(timebase, rate: 1)
        layer.controlTimebase = timebase
        input = SrtVideoInput(surface: RendererSurface(layer: layer), timebase: timebase, options: options, traceURL: traceURL)
        refreshObservation()
        observations = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(100)) } catch { break }
                self?.refreshObservation()
            }
        }
    }
    public convenience init(presentationDelayMs: Int, lossRecovery: LossRecovery = .waitForKeyframe, traceURL: URL? = nil) {
        self.init(options: SrtRenderOptions(presentationDelay: .milliseconds(presentationDelayMs), lossRecovery: lossRecovery), traceURL: traceURL)
    }
    deinit { observations?.cancel() }
    public var state: State { _ = presentationRevision; return input.read { $0.state } }
    public var playback: Playback { _ = presentationRevision; return input.read { $0.playback } }
    public var videoSize: CGSize? { _ = presentationRevision; return input.read { $0.videoSize } }
    public var codec: ElementaryStreamType? { _ = presentationRevision; return input.read { $0.codec } }
    public var clockRate: Double { _ = revision; return input.read { $0.clockRate } }
    public var rate: Double { _ = revision; return input.read { $0.rate } }
    /// Samples submitted to the native renderer. This is not a display acknowledgement.
    public var framesEnqueued: Int { _ = revision; return input.read { $0.framesPresented } }
    /// Historical name retained for source compatibility; use framesEnqueued.
    public var framesPresented: Int { framesEnqueued }
    public var framesDecodedOnly: Int { _ = revision; return input.read { $0.framesDecodedOnly } }
    public var framesLate: Int { _ = revision; return input.read { $0.framesLate } }
    public var framesNotReady: Int { _ = revision; return input.read { $0.framesNotReady } }
    public var framesRejected: Int { _ = revision; return input.read { $0.framesRejected } }
    public var discontinuities: Int { _ = revision; return input.read { $0.discontinuities } }
    public var reanchors: Int { _ = revision; return input.read { $0.reanchors } }
    public var seeks: Int { _ = revision; return input.read { $0.seeks } }
    public var slackMs: RunningStats { _ = revision; return input.read { $0.slackMs } }
    public var intervalMs: RunningStats { _ = revision; return input.read { $0.intervalMs } }
    public var rewind: RewindBuffer { _ = revision; return input.read { $0.rewind } }
    public var currentTime: Double? { _ = revision; return input.read { $0.currentTime } }
    public var timeline: Timeline? { _ = revision; return input.read { $0.timeline } }
    public var summary: String { _ = revision; return input.read { $0.summary } }
    public var rewindBytes: Int { _ = revision; return input.read { $0.rewind.bytes } }
    public var rewindDuration: Duration { _ = revision; return input.read { $0.rewind.duration } }
    public func render(_ unit: AccessUnit) { input.change { $0.render(unit) }; refreshObservation() }
    public func pause() { input.change { $0.pause() }; refreshObservation() }
    public func play() { input.change { $0.play() }; refreshObservation() }
    public func togglePlayback() { input.change { $0.togglePlayback() }; refreshObservation() }
    public func setRate(_ wanted: Double) { input.change { $0.setRate(wanted) }; refreshObservation() }
    public func seek(to seconds: Double) { input.change { $0.seek(to: seconds) }; refreshObservation() }
    public func skip(by seconds: Double) { input.change { $0.skip(by: seconds) }; refreshObservation() }
    public func step(_ direction: StepDirection) { input.change { $0.step(direction) }; refreshObservation() }
    public func goLive() { input.change { $0.goLive() }; refreshObservation() }
    public func streamEnded() { input.change { $0.streamEnded() }; refreshObservation() }
    public func checkStalled() { input.change { $0.checkStalled() }; refreshObservation() }
    public func performanceMetrics() async -> SrtVideoPerformance? { await input.performanceMetrics() }
    public var displayedPixelSize: CGSize? { input.read { $0.displayedPixelSize } }
    public func snapshot() -> CGImage? { input.read { $0.snapshot() } }
    public func snapshotPNG() -> Data? { input.read { $0.snapshotPNG() } }
}

/// Narrow OS 26 framework bridge. Apple documents background enqueue through
/// sampleBufferRenderer, but its imported type is non-Sendable. The UI retains
/// the display layer for layout only; every renderer operation (including
/// snapshots, readiness callbacks, flush and teardown) is serialized by the
/// owning SrtVideoInput mutex. This wrapper never exposes a public renderer.
/// Do not access layer.sampleBufferRenderer from application code.
private final class RendererSurface: @unchecked Sendable {
    let renderer: AVSampleBufferVideoRenderer
    @MainActor init(layer: AVSampleBufferDisplayLayer) { renderer = layer.sampleBufferRenderer }
}

/// Serializes playback state without making codec buffers Sendable. No sample
/// or mutable engine reference may leave a critical section. UI commands use
/// this same owner; live consumption needs neither UI delivery nor a per-frame Task.
public final class SrtVideoInput: Sendable {
    private let engine: Mutex<VideoPlaybackEngine>
    fileprivate init(surface: RendererSurface, timebase: CMTimebase, options: SrtRenderOptions, traceURL: URL?) {
        engine = Mutex(VideoPlaybackEngine(surface: surface, timebase: timebase, options: options, traceURL: traceURL))
        engine.withLock { value in value.requestPump = { [weak self] in self?.change { $0.pump() } } }
    }
    fileprivate func read<T: Sendable>(_ body: (VideoPlaybackEngine) -> T) -> T { engine.withLock { body($0) } }
    fileprivate func change(_ body: (VideoPlaybackEngine) -> Void) { engine.withLock { body($0) } }
    public func render(_ unit: AccessUnit) { change { $0.render(unit) } }
    public func finish() { change { $0.streamEnded() } }
    public func performanceMetrics() async -> SrtVideoPerformance? {
        await withCheckedContinuation { continuation in
            change { engine in
                engine.loadPerformance { continuation.resume(returning: $0) }
            }
        }
    }
    deinit { engine.withLock { $0.streamEnded() } }
}

private final class VideoPlaybackEngine {
    typealias State = SrtVideoRenderer.State
    typealias Playback = SrtVideoRenderer.Playback
    typealias Timeline = SrtVideoRenderer.Timeline
    typealias StepDirection = SrtVideoRenderer.StepDirection
    private(set) var state: State = .idle
    /// Live, holding one picture, or playing out of the buffer at a rate.
    private(set) var playback: Playback = .live
    /// The size of the picture, once the first keyframe has described it.
    private(set) var videoSize: CGSize?
    /// The codec of the pictures seen last.
    var codec: ElementaryStreamType? { builder.codec }

    private let surface: RendererSurface
    private var renderer: AVSampleBufferVideoRenderer { surface.renderer }

    /// Our clock, attached as the layer's control timebase. The renderer's own
    /// `timebase` is read-only and runs on host time; setting it silently fails.
    private let timebase: CMTimebase

    private let builder: VideoSampleBuilder
    let options: SrtRenderOptions

    /// The last minute of pictures, for pause, step and scrub.
    private(set) var rewind: RewindBuffer

    /// How far behind the stream the presentation clock runs.
    let presentationDelay: CMTime

    /// If the queue gets this far ahead of the delay, the source is running
    /// faster than our clock and latency would grow without bound. Re-anchor.
    private let driftLimit = CMTime(value: 1, timescale: 1)

    /// Within the limit, the clock is slaved to the source: it runs up to this
    /// much faster or slower to hold the queue at the target delay, which is
    /// invisible where a re-anchor would be a visible skip.
    private let maximumRateNudge = 0.01
    private let slavingDeadbandMs = 40.0
    private(set) var clockRate = 1.0

    /// The rates a player offers behind live.
    static let rates: [Double] = [0.25, 0.5, 1, 2, 4]
    /// The rate timeshift plays at: kept across a pause, set by `setRate`.
    private(set) var rate = 1.0

    private var anchored = false
    private var lastEnqueue: ContinuousClock.Instant?

    /// The ordinal of the last buffer entry handed to the sample builder since
    /// the decoder was last flushed, and the one to hand it next when playing
    /// out of the buffer. Entries between what is on screen and `fedThrough`
    /// are queued in the layer, every one of them to be shown.
    private var fedThrough: Int?
    private var cursor: Int?
    /// The layer has been asked to call back when it wants more.
    private var requesting = false
    /// Waiting for the clock to reach the live edge at more than real time.
    private var catchingUp: DispatchWorkItem?
    var requestPump: @Sendable () -> Void = {}
    private let mediaQueue = DispatchQueue(label: "srt.renderer", qos: .userInitiated)
    /// The rewind buffer's timeline generation last seen.
    private var generation = 0

    /// Playing with nothing enqueued for this long is stalled.
    private let stallAfter = Duration.seconds(2)
    private var trace: FileHandle?
    private let processStart = ContinuousClock.now

    private(set) var framesPresented = 0
    /// Pictures decoded on the way to one that was shown: a seek's run-up.
    private(set) var framesDecodedOnly = 0
    private(set) var framesLate = 0
    private(set) var framesNotReady = 0
    /// Units the sample builder could not turn into a sample.
    private(set) var framesRejected = 0
    private(set) var discontinuities = 0
    private(set) var reanchors = 0
    private(set) var seeks = 0
    private(set) var slackMs = RunningStats()
    private(set) var intervalMs = RunningStats()

    init(surface: RendererSurface, timebase: CMTimebase, options: SrtRenderOptions, traceURL: URL?) {
        self.options = options
        presentationDelay = CMTime(value: CMTimeValue(options.presentationDelay.wholeMilliseconds), timescale: 1000)
        builder = VideoSampleBuilder(lossRecovery: options.lossRecovery)
        rewind = RewindBuffer(window: options.rewindWindow, capacity: options.rewindCapacity)
        self.surface = surface
        self.timebase = timebase

        if let traceURL {
            FileManager.default.createFile(atPath: traceURL.path, contents: nil)
            trace = try? FileHandle(forWritingTo: traceURL)
            trace?.write(Data("wall_ms,pts_s,clock_s,slack_ms,interval_ms,late,ready\n".utf8))
        }
    }

    // MARK: Live

    /// Takes one unit from the stream: into the rewind buffer, and on to the
    /// decoder when following live. Units that are not video are ignored.
    /// The sample is built here, next to the layer that decodes it, so the
    /// buffer never has to cross an isolation boundary.
    func render(_ unit: AccessUnit) {

        guard unit.streamType.isVideo else { return }

        /// A decoder that failed is flushed: it has nothing left to predict
        /// from, so the next picture must be a keyframe.
        if renderer.status == .failed {
            set(.failed(renderer.error.map { "\($0.localizedDescription)" } ?? "the decoder failed"))
            restart()
        }

        let entry = rewind.append(unit)

        /// The timeline went backwards -- a loop, a source restart, a new
        /// encoder -- and the buffer started over. So does the picture: the
        /// next keyframe anchors a new timeline, live.
        if rewind.generation != generation {
            generation = rewind.generation
            discontinuities += 1
            restart()
            playback = .live
            CMTimebaseSetRate(timebase, rate: 1.0)
            clockRate = 1.0
        }

        switch playback {
        case .live:
            renderLive(unit, entry: entry)
        case .paused:
            /// Held; the buffer has it for later.
            break
        case .timeshift:
            pump()
        }
    }

    private func renderLive(_ unit: AccessUnit, entry: RewindBuffer.Entry?) {
        let built: CMSampleBuffer?
        do {
            built = try builder.sampleBuffer(for: unit)
        } catch {
            framesRejected += 1
            set(.failed("\(error)"))
            return
        }
        if let entry {
            fedThrough = entry.ordinal
            cursor = entry.ordinal + 1
        }

        guard let sample = built else {
            if state != .playing { set(.waitingForKeyframe) }
            return
        }

        noteSize(of: sample)

        let now = ContinuousClock.now
        let presentationTime = CMSampleBufferGetPresentationTimeStamp(sample)

        if !anchored {
            anchored = true
            CMTimebaseSetTime(timebase, time: CMTimeSubtract(presentationTime, presentationDelay))
            CMTimebaseSetRate(timebase, rate: 1.0)
            clockRate = 1.0
        }

        let clock = CMTimebaseGetTime(timebase)
        let slackTime = CMTimeSubtract(presentationTime, clock)
        let slack = CMTimeGetSeconds(slackTime) * 1000
        let late = slack < 0
        let ready = renderer.isReadyForMoreMediaData

        /// Source running far ahead of our clock: pull the anchor forward rather
        /// than let the queue, and the latency, grow.
        if CMTimeCompare(CMTimeSubtract(slackTime, presentationDelay), driftLimit) > 0 {
            CMTimebaseSetTime(timebase, time: CMTimeSubtract(presentationTime, presentationDelay))
            reanchors += 1
        }

        /// Otherwise slave the clock: too much queued, run a touch fast; too
        /// little, a touch slow; near the target, dead on.
        let excess = slack - CMTimeGetSeconds(presentationDelay) * 1000
        let wanted: Double
        if excess > slavingDeadbandMs {
            wanted = 1.0 + maximumRateNudge
        } else if excess < -slavingDeadbandMs {
            wanted = 1.0 - maximumRateNudge
        } else {
            wanted = 1.0
        }
        if wanted != clockRate {
            CMTimebaseSetRate(timebase, rate: wanted)
            clockRate = wanted
        }

        let interval = lastEnqueue.map { TransportStats.milliseconds(now - $0) }

        slackMs.add(slack)
        if let interval { intervalMs.add(interval) }
        lastEnqueue = now
        if late { framesLate += 1 }
        if !ready { framesNotReady += 1 }

        if let trace {
            let wall = TransportStats.milliseconds(now - processStart)
            trace.write(Data(String(format: "%.1f,%.4f,%.4f,%.2f,%.2f,%d,%d\n",
                                    wall, CMTimeGetSeconds(presentationTime), CMTimeGetSeconds(clock),
                                    slack, interval ?? 0, late ? 1 : 0, ready ? 1 : 0).utf8))
        }

        guard ready else {
            builder.requireKeyframe()
            set(.waitingForKeyframe)
            return
        }
        renderer.enqueue(sample)
        framesPresented += 1
        set(.playing)
    }

    // MARK: Behind live

    /// Holds the picture the clock is on. The stream goes on into the
    /// rewind buffer; `play` carries on from here, `goLive` catches up.
    ///
    /// The picture is shown again rather than left: the layer hands the
    /// display the next picture a little ahead of the clock, and a stopped
    /// clock cannot take it back, so the screen could be one picture past
    /// the playhead. Showing the playhead's picture settles it.
    func pause() {
        guard let shown = hold() else { return }
        show(shown, resuming: nil)
    }

    /// Stops the clock and sits it on the picture at or before it, which
    /// it says; nil when there is nothing to hold.
    @discardableResult
    private func hold() -> RewindBuffer.Entry? {
        guard anchored, playback != .paused else { return nil }
        stopRequesting()
        CMTimebaseSetRate(timebase, rate: 0)
        clockRate = 0
        playback = .paused
        guard let shown = rewind.picture(atOrBefore: currentTicks) else { return nil }
        CMTimebaseSetTime(timebase, time: CMTime(value: shown.time, timescale: VideoSampleBuilder.timescale))
        return shown
    }

    /// Carries on from the picture on screen, at the chosen rate, out of
    /// the rewind buffer. From the live edge itself it simply goes live.
    func play() {
        guard anchored, playback == .paused else { return }
        if let cursor, rewind.entry(ordinal: cursor) == nil, let end = rewind.endTime,
           end - currentTicks <= delayTicks {
            goLive()
            return
        }
        CMTimebaseSetRate(timebase, rate: rate)
        clockRate = rate
        playback = .timeshift(rate: rate)
        pump()
    }

    /// Pauses when playing, plays when paused.
    func togglePlayback() {
        if playback == .paused { play() } else { pause() }
    }

    /// Sets the rate behind live, 0.25 to 4. At live it takes effect at
    /// once, which leaves the live edge; paused, it takes effect on `play`.
    /// Faster than real time reaches the live edge, and playback goes live
    /// at 1 when it does.
    func setRate(_ wanted: Double) {
        guard wanted.isFinite else { return }
        rate = min(max(wanted, 0.25), 4)
        switch playback {
        case .paused:
            break
        case .timeshift:
            CMTimebaseSetRate(timebase, rate: rate)
            clockRate = rate
            playback = .timeshift(rate: rate)
            pump()
        case .live:
            guard anchored, rate != 1 else { return }
            CMTimebaseSetRate(timebase, rate: rate)
            clockRate = rate
            playback = .timeshift(rate: rate)
            pump()
        }
    }

    /// Shows the picture at `seconds` of the stream's clock, the nearest one
    /// at or before it, within what the buffer holds. Playing, it goes on
    /// playing from there; paused, it stays on that picture.
    func seek(to seconds: Double) {
        guard seconds.isFinite, abs(seconds) < Double(Int64.max / 180_000) else { return }
        let ticks = Int64((seconds * 90_000).rounded())
        guard anchored, let target = rewind.picture(atOrBefore: ticks) ?? rewind.picture(after: ticks) else { return }
        show(target, resuming: resumeRate)
    }

    /// Moves `seconds` from the playhead, and goes live when that reaches the
    /// live edge.
    func skip(by seconds: Double) {
        guard seconds.isFinite, abs(seconds) < Double(Int64.max / 180_000),
              anchored, let start = rewind.startTime, let end = rewind.endTime else { return }
        let target = currentTicks + Int64((seconds * 90_000).rounded())
        if seconds > 0, target >= end - delayTicks {
            goLive()
        } else {
            seek(to: Double(min(max(target, start), end)) / 90_000)
        }
    }

    /// Pauses and shows the next picture, or the one before, in the order
    /// they are presented.
    func step(_ direction: StepDirection) {
        guard anchored else { return }
        hold()
        let clock = currentTicks
        let target = direction == .forward ? rewind.picture(after: clock) : rewind.picture(before: clock)
        guard let target else { return }
        show(target, resuming: nil)
    }

    /// Back to the live edge: the newest picture, with the presentation
    /// delay ahead of it, from whatever is on screen now. No keyframe is
    /// waited for; the run-up is decoded out of the buffer.
    func goLive() {
        guard playback != .live else { return }
        stopRequesting()
        guard let last = rewind.last, let end = rewind.endTime, let keyframe = rewind.keyframe(atOrBefore: last.ordinal) else {
            restart()
            playback = .live
            CMTimebaseSetRate(timebase, rate: 1.0)
            clockRate = 1.0
            return
        }
        let clock = end - delayTicks
        CMTimebaseSetRate(timebase, rate: 0)
        CMTimebaseSetTime(timebase, time: CMTime(value: clock, timescale: VideoSampleBuilder.timescale))

        let start: Int
        if let fedThrough, fedThrough >= keyframe.ordinal {
            start = fedThrough + 1
        } else {
            flush()
            start = keyframe.ordinal
        }
        for entry in rewind.entries(from: start, through: last.ordinal) {
            feed(entry, displaying: entry.time >= clock)
        }
        fedThrough = last.ordinal
        cursor = last.ordinal + 1
        anchored = true
        seeks += 1
        CMTimebaseSetRate(timebase, rate: 1.0)
        clockRate = 1.0
        playback = .live
    }

    /// The rate to carry on at after a seek: none when paused.
    private var resumeRate: Double? {
        switch playback {
        case .paused: return nil
        case .live: return 1
        case .timeshift(let rate): return rate
        }
    }

    /// Puts `target` on screen with the least decoding that gets there, then
    /// holds it, or carries on from it at `resuming`.
    ///
    /// The clock is stopped and moved to the target first. A target further
    /// on in the keyframe group the decoder is in is reached by decoding on
    /// from where it is; anything else starts again at the target's
    /// keyframe. Every picture on the way is decoded and not shown, and the
    /// target is shown the moment it is decoded rather than when the clock
    /// says: a stopped clock says nothing, and a picture that is merely
    /// late can be dropped on the way.
    private func show(_ target: RewindBuffer.Entry, resuming: Double?) {
        stopRequesting()
        CMTimebaseSetRate(timebase, rate: 0)
        CMTimebaseSetTime(timebase, time: CMTime(value: target.time, timescale: VideoSampleBuilder.timescale))
        seeks += 1

        if let keyframe = rewind.keyframe(atOrBefore: target.ordinal) {
            let start: Int
            if let fedThrough, fedThrough >= keyframe.ordinal, fedThrough < target.ordinal {
                start = fedThrough + 1
            } else {
                flush()
                start = keyframe.ordinal
            }
            for entry in rewind.entries(from: start, through: target.ordinal) {
                feed(entry, displaying: entry.ordinal == target.ordinal, immediately: entry.ordinal == target.ordinal)
            }
            fedThrough = target.ordinal
            cursor = target.ordinal + 1
        }

        if let resuming {
            rate = resuming
            CMTimebaseSetRate(timebase, rate: resuming)
            clockRate = resuming
            playback = .timeshift(rate: resuming)
            pump()
        } else {
            clockRate = 0
            playback = .paused
        }
    }

    /// Hands the layer what it has room for, out of the buffer from the
    /// cursor on, and asks to be called back when it has room again. Caught
    /// up with the live edge at more than real time, playback goes live.
    func pump() {
        guard case .timeshift(let rate) = playback, var next = cursor else { return }
        while renderer.isReadyForMoreMediaData {
            guard let entry = rewind.entry(ordinal: next) else {
                if let first = rewind.first, next < first.ordinal {
                    /// Fell off the back of the buffer: start again at its oldest picture.
                    show(first, resuming: rate)
                    return
                }
                cursor = next
                stopRequesting()
                if rate > 1 { catchUp(at: rate) }
                return
            }
            feed(entry, displaying: true)
            fedThrough = entry.ordinal
            next += 1
        }
        cursor = next
        request()
    }

    /// Everything buffered is queued, and the clock is still short of the
    /// live edge: when it gets there, go live. Until then more may arrive.
    private func catchUp(at rate: Double) {
        catchingUp?.cancel()
        guard let end = rewind.endTime else { return }
        let remaining = max(0, Double(end - delayTicks - currentTicks) / 90_000) / rate
        if remaining <= 0 { goLive(); return }
        let work = DispatchWorkItem(block: requestPump)
        catchingUp = work
        mediaQueue.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    private func request() {
        guard !requesting else { return }
        requesting = true
        renderer.requestMediaDataWhenReady(on: mediaQueue, using: requestPump)
    }

    private func stopRequesting() {
        catchingUp?.cancel()
        catchingUp = nil
        guard requesting else { return }
        renderer.stopRequestingMediaData()
        requesting = false
    }

    /// One buffer entry into the decoder, to be shown or not.
    @discardableResult
    private func feed(_ entry: RewindBuffer.Entry, displaying: Bool, immediately: Bool = false) -> Bool {
        let sample: CMSampleBuffer?
        do {
            sample = try builder.sampleBuffer(for: entry.unit, displaying: displaying, immediately: immediately)
        } catch {
            framesRejected += 1
            set(.failed("\(error)"))
            return false
        }
        guard let sample else { return false }
        noteSize(of: sample)
        renderer.enqueue(sample)
        if displaying {
            framesPresented += 1
            lastEnqueue = .now
            set(.playing)
        } else {
            framesDecodedOnly += 1
        }
        return true
    }

    // MARK: Position

    /// The clock in 90 kHz ticks.
    private var currentTicks: Int64 {
        CMTimeConvertScale(CMTimebaseGetTime(timebase), timescale: VideoSampleBuilder.timescale, method: .roundHalfAwayFromZero).value
    }

    private var delayTicks: Int64 {
        CMTimeConvertScale(presentationDelay, timescale: VideoSampleBuilder.timescale, method: .roundHalfAwayFromZero).value
    }

    /// The stream's clock at the playhead, in seconds, once anchored.
    var currentTime: Double? {
        anchored ? Double(currentTicks) / 90_000 : nil
    }

    /// Where the playhead is against the buffer, or nil before the first
    /// picture.
    var timeline: Timeline? {
        guard anchored, let start = rewind.startTime, let end = rewind.endTime else { return nil }
        let window = options.rewindWindow
        return Timeline(start: Double(start) / 90_000,
                        end: Double(end) / 90_000,
                        position: Double(currentTicks) / 90_000,
                        window: Double(window.components.seconds) + Double(window.components.attoseconds) / 1e18,
                        playback: playback)
    }

    func loadPerformance(_ completion: @escaping @Sendable (SrtVideoPerformance?) -> Void) {
        renderer.loadVideoPerformanceMetrics { metrics in
            completion(metrics.map { SrtVideoPerformance(totalFrames: $0.totalNumberOfFrames,
                                                         droppedFrames: $0.numberOfDroppedFrames,
                                                         corruptedFrames: $0.numberOfCorruptedFrames,
                                                         accumulatedFrameDelay: $0.totalAccumulatedFrameDelay) })
        }
    }

    // MARK: Snapshot

    private static let imageContext = CIContext()

    var displayedPixelSize: CGSize? {
        let running = CMTimebaseGetRate(timebase)
        if running != 0 { CMTimebaseSetRate(timebase, rate: 0) }
        defer { if running != 0 { CMTimebaseSetRate(timebase, rate: running) } }
        guard let buffer = renderer.displayedPixelBuffer() else { return nil }
        return CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
    }

    /// The picture on screen, as displayed. The layer only hands it over
    /// while the clock stands still, so the clock is held for the copy.
    func snapshot() -> CGImage? {
        let running = CMTimebaseGetRate(timebase)
        if running != 0 { CMTimebaseSetRate(timebase, rate: 0) }
        defer { if running != 0 { CMTimebaseSetRate(timebase, rate: running) } }
        guard let pixelBuffer = renderer.displayedPixelBuffer() else { return nil }
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        return Self.imageContext.createCGImage(image, from: image.extent)
    }

    /// The picture on screen as a PNG file's bytes.
    func snapshotPNG() -> Data? {
        guard let image = snapshot() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    // MARK: Lifecycle

    /// The stream is over: the picture is cleared and the renderer is ready
    /// for another stream.
    func streamEnded() {
        stopRequesting()
        renderer.flush(removingDisplayedImage: true, completionHandler: nil)
        builder.requireKeyframe()
        rewind.removeAll()
        anchored = false
        fedThrough = nil
        cursor = nil
        lastEnqueue = nil
        playback = .live
        CMTimebaseSetRate(timebase, rate: 1.0)
        clockRate = 1.0
        set(.idle)
    }

    /// Marks a picture that has stopped moving. Call it now and then, say
    /// once a second; playing resumes with the next picture.
    func checkStalled() {
        guard state == .playing, playback == .live, let lastEnqueue, ContinuousClock.now - lastEnqueue > stallAfter else { return }
        set(.stalled)
    }

    /// Drops what the layer has queued; the decoder starts over at the next
    /// keyframe it is handed.
    private func flush() {
        renderer.flush()
        builder.requireKeyframe()
        fedThrough = nil
    }

    private func restart() {
        stopRequesting()
        flush()
        anchored = false
        cursor = nil
    }

    private func noteSize(of sample: CMSampleBuffer) {
        guard let format = sample.formatDescription else { return }
        let dimensions = format.dimensions
        let size = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        if videoSize != size { videoSize = size }
    }

    /// Observers hear of a change, not of every frame.
    private func set(_ state: State) {
        if self.state != state { self.state = state }
    }

    var summary: String {
        String(format: "frames %d  late %d  notReady %d  rejected %d  discontinuities %d  reanchors %d  seeks %d  rate %.3f  rewind %.1fs/%dMB",
               framesPresented, framesLate, framesNotReady, framesRejected, discontinuities, reanchors, seeks, clockRate,
               Double(rewind.duration.components.seconds) + Double(rewind.duration.components.attoseconds) / 1e18, rewind.bytes >> 20)
    }
}

#endif
