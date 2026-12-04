import AppKit
import Foundation
import SwiftSrtMedia

/// Diagnostic isolation: real compressed access units, independent native
/// decoders and layers, with no local UDP source or SRT sender CPU overhead.
@main
struct MediaBenchmark {
    @MainActor static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        guard let fixture = value("--fixture"), let output = value("--output"),
              let count = value("--streams").flatMap(Int.init), (1...128).contains(count),
              let delay = value("--delay-ms").flatMap(Int.init), (0...2000).contains(delay) else {
            print("usage: srt-media-benchmark --fixture FILE --output JSON --streams N --delay-ms MS")
            exit(2)
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard session?["CGSSessionScreenIsLocked"] as? Bool != true else {
            print("MEDIA_BENCHMARK_BLOCKED: desktop session is locked; decoded-image readback requires an unlocked session")
            exit(2)
        }
        do {
            let demuxer = TsDemuxer()
            let data = try Data(contentsOf: URL(fileURLWithPath: fixture))
            let units = (demuxer.append(data) + demuxer.flush()).filter { $0.streamType.isVideo }
            guard !units.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let app = NSApplication.shared
            let delegate = BenchmarkDelegate(units: units, count: count, delay: delay, output: URL(fileURLWithPath: output))
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            withExtendedLifetime(delegate) { app.run() }
        } catch {
            print("fixture failed: \(error)")
            exit(2)
        }
    }
}

private struct FeedResult: Sendable {
    let lateSubmissions: Int
    let elapsedSeconds: Double
}

private struct ResultRow: Codable {
    let stream: Int
    let sourceFrames: Int
    let decodedWidth: Int
    let decodedHeight: Int
    let enqueued: Int
    let notReady: Int
    let rejected: Int
    let lateSubmissions: Int
    let elapsedSeconds: Double
    let warmup: SrtVideoPerformance?
    let final: SrtVideoPerformance?
    let passed: Bool
}

@MainActor
private final class BenchmarkDelegate: NSObject, NSApplicationDelegate {
    let units: [AccessUnit]
    let count: Int
    let delay: Int
    let output: URL
    private var window: NSWindow?
    private var renderers: [SrtVideoRenderer] = []

    init(units: [AccessUnit], count: Int, delay: Int, output: URL) {
        self.units = units; self.count = count; self.delay = delay; self.output = output
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        renderers = (0..<count).map { _ in SrtVideoRenderer(options: SrtRenderOptions(presentationDelay: .milliseconds(delay))) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "4K30 media capacity: \(count) streams"
        window.contentView = BenchmarkGrid(renderers: renderers)
        self.window = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        Task { await run() }
    }

    private func run() async {
        let units = self.units
        let start = ContinuousClock.now + .milliseconds(500)
        let first = units[0].decodeTimeStamp ?? units[0].presentationTimeStamp ?? 0
        let jobs = renderers.map { renderer in
            let input = renderer.input
            return Task.detached(priority: .userInitiated) {
                let clock = ContinuousClock()
                var late = 0
                for unit in units {
                    let timestamp = unit.decodeTimeStamp ?? unit.presentationTimeStamp ?? first
                    let target = start + .nanoseconds((timestamp - first) * 1_000_000_000 / 90_000)
                    try? await clock.sleep(until: target, tolerance: .microseconds(100))
                    if Task.isCancelled { break }
                    if clock.now - target > .milliseconds(33) { late += 1 }
                    input.render(unit)
                }
                let duration = ContinuousClock.now - start
                return FeedResult(lateSubmissions: late, elapsedSeconds: Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
            }
        }
        print("MEDIA_BENCHMARK_READY streams=\(count) frames=\(units.count) delayMs=\(delay)")
        try? await ContinuousClock().sleep(until: start + .seconds(3))
        var warmup: [SrtVideoPerformance?] = []
        for renderer in renderers { warmup.append(await renderer.performanceMetrics()) }
        var feeds: [FeedResult] = []
        for job in jobs { feeds.append(await job.value) }
        try? await Task.sleep(for: .milliseconds(delay + 1000))
        var rows: [ResultRow] = []
        for (index, renderer) in renderers.enumerated() {
            let metrics = await renderer.performanceMetrics()
            let size = renderer.displayedPixelSize ?? .zero
            let passed = size.width == 3840 && size.height == 2160 && renderer.framesPresented == units.count
                && renderer.framesNotReady == 0 && renderer.framesRejected == 0
                && feeds[index].lateSubmissions == 0 && metrics?.totalFrames == units.count
                && metrics != nil && warmup[index] != nil && metrics?.droppedFrames == warmup[index]?.droppedFrames
                && metrics?.corruptedFrames == 0
            rows.append(ResultRow(stream: index, sourceFrames: units.count,
                                  decodedWidth: Int(size.width), decodedHeight: Int(size.height), enqueued: renderer.framesPresented,
                                  notReady: renderer.framesNotReady, rejected: renderer.framesRejected,
                                  lateSubmissions: feeds[index].lateSubmissions, elapsedSeconds: feeds[index].elapsedSeconds,
                                  warmup: warmup[index], final: metrics, passed: passed))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do { try encoder.encode(rows).write(to: output, options: .atomic) }
        catch { print("report failed: \(error)"); exit(2) }
        let passed = rows.allSatisfy(\.passed)
        print("MEDIA_BENCHMARK \(passed ? "PASS" : "FAIL") streams=\(count)")
        for renderer in renderers { renderer.streamEnded() }
        exit(passed ? 0 : 1)
    }
}

@MainActor
private final class BenchmarkGrid: NSView {
    let renderers: [SrtVideoRenderer]
    init(renderers: [SrtVideoRenderer]) {
        self.renderers = renderers
        super.init(frame: .zero)
        wantsLayer = true
        for renderer in renderers { layer?.addSublayer(renderer.layer) }
    }
    required init?(coder: NSCoder) { nil }
    override func layout() {
        super.layout()
        let columns = Int(Double(renderers.count).squareRoot().rounded(.up))
        let rows = (renderers.count + columns - 1) / columns
        let width = bounds.width / Double(columns)
        let height = bounds.height / Double(rows)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, renderer) in renderers.enumerated() {
            renderer.layer.frame = CGRect(x: Double(index % columns) * width, y: Double(index / columns) * height,
                                          width: width - 2, height: height - 2)
        }
        CATransaction.commit()
    }
}
