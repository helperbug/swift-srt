import XCTest
import AppKit
import CoreGraphics
import CoreMedia
@testable import SwiftSrtMedia

/// The renderer behind live, on real video: six seconds of the test pattern
/// as H.264, decoded and shown by the layer in a small window of its own,
/// since a layer shows nothing until it is on screen. Which frame is on
/// screen is read back off the picture, from the bar that sweeps across the
/// top of every frame of the pattern, so a seek or a step is checked to
/// the frame.
@MainActor
final class ScrubbingTests: XCTestCase {

    private var window: NSWindow?

    /// Puts the renderer's layer on screen. The window goes with the test.
    private func host(_ renderer: SrtVideoRenderer) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: Self.width, height: Self.height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "swift-srt scrubbing test"
        /// Otherwise AppKit releases it on close and so does ARC.
        window.isReleasedWhenClosed = false
        window.contentView?.wantsLayer = true
        renderer.layer.frame = CGRect(x: 0, y: 0, width: Self.width, height: Self.height)
        window.contentView?.layer?.addSublayer(renderer.layer)
        window.orderFrontRegardless()
        self.window = window
    }

    /// The async override takes the class's isolation; the synchronous one would not.
    override func tearDown() async throws {
        window?.close()
        window = nil
    }

    private static let width = 320
    private static let height = 180
    /// The sweep covers the width less the bar in 120 frames.
    private static let pixelsPerFrame = Double(width - 24) / 120

    /// A fixture's video units, in the order they were sent.
    private func units(_ name: String) throws -> [AccessUnit] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "ts", subdirectory: "Fixtures"), "fixture \(name)")
        let demuxer = TsDemuxer()
        var units = demuxer.append(try Data(contentsOf: url))
        units += demuxer.flush()
        return units.filter { $0.streamType.isVideo }
    }

    /// Frame numbers run from the clip's first presentation time.
    private func seconds(ofFrame frame: Int, in units: [AccessUnit]) -> Double {
        let first = units.compactMap(\.presentationTimeStamp).min() ?? 0
        return Double(first) / 90_000 + Double(frame) / 30
    }

    /// The frame on screen, by where its sweep bar is, or nil with no
    /// picture or no bar. Only frames 0 to 119 tell apart: the sweep
    /// repeats every four seconds.
    private func frameOnScreen(_ renderer: SrtVideoRenderer) -> Int? {
        guard let image = renderer.snapshot() else { return nil }
        let width = Self.width, height = Self.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        /// Row 6 runs through the top bar. Cyan is low red, high green and blue.
        let row = 6 * width * 4
        var run: [Int] = []
        for x in 0..<width {
            let r = pixels[row + x * 4], g = pixels[row + x * 4 + 1], b = pixels[row + x * 4 + 2]
            if r < 140, g > 150, b > 150 { run.append(x) }
        }
        guard let left = run.first, let right = run.last, right - left >= 12 else { return nil }
        let centre = Double(left + right) / 2
        return Int(((centre - 12) / Self.pixelsPerFrame).rounded())
    }

    /// Waits for the layer to decode and show `frame`.
    private func expectFrame(_ frame: Int, _ renderer: SrtVideoRenderer, _ message: String, within seconds: Double = 2) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        var seen: Int?
        while ContinuousClock.now < deadline {
            seen = frameOnScreen(renderer)
            if seen == frame { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("\(message): frame \(seen.map(String.init) ?? "none") on screen, wanted \(frame); renderer \(renderer.state), \(renderer.summary)")
    }

    private func pump(_ renderer: SrtVideoRenderer, _ units: [AccessUnit]) {
        for unit in units { renderer.render(unit) }
    }

    // MARK: Behind live

    func testPauseStepAndSeekWithoutBFrames() async throws {
        try await scrub(fixture: "clock-ipp")
    }

    /// With B-frames the next picture to show can be earlier in decode
    /// order than the one on screen, and a target's run-up includes
    /// pictures shown after it.
    func testPauseStepAndSeekWithBFrames() async throws {
        try await scrub(fixture: "clock-bframes")
    }

    private func scrub(fixture: String) async throws {
        let units = try units(fixture)
        XCTAssertEqual(units.count, 180)
        let renderer = SrtVideoRenderer(options: SrtRenderOptions(presentationDelay: .milliseconds(50), rewindWindow: .seconds(30)))
        defer { renderer.streamEnded() }
        host(renderer)

        /// The first two seconds, live. The whole clip went in at once, so
        /// the layer shows the last of it once it has caught up.
        pump(renderer, Array(units[..<60]))
        XCTAssertEqual(renderer.state, .playing)
        XCTAssertEqual(renderer.playback, .live)
        XCTAssertEqual(renderer.rewind.count, 60)
        let timeline = try XCTUnwrap(renderer.timeline)
        XCTAssertEqual(timeline.start, seconds(ofFrame: 0, in: units), accuracy: 0.001)
        XCTAssertEqual(timeline.end, seconds(ofFrame: 59, in: units), accuracy: 0.001)
        XCTAssertTrue(timeline.isLive)

        try await expectFrame(59, renderer, "live: the newest picture, once the clock reaches it", within: 3)
        renderer.pause()
        XCTAssertEqual(renderer.playback, .paused)
        XCTAssertEqual(renderer.timeline?.rate, 0)

        /// Two more seconds arrive while paused: into the buffer, not on screen.
        pump(renderer, Array(units[60..<120]))
        XCTAssertEqual(renderer.rewind.count, 120)
        try await Task.sleep(for: .milliseconds(100))
        /// The layer hands the display a picture a little ahead of the clock,
        /// so the pause may catch the clock one short of the picture seen
        /// last; whichever it holds, the playhead is that picture and the
        /// steps count from it.
        let held = try XCTUnwrap(frameOnScreen(renderer), "paused: a picture holds")
        XCTAssertTrue((58...59).contains(held), "paused: frame \(held) holds, not the newest or the one before")
        XCTAssertEqual(renderer.timeline?.position ?? 0, seconds(ofFrame: held, in: units), accuracy: 0.001,
                       "the playhead is the picture on screen")

        /// Steps follow presentation order either way.
        renderer.step(.forward)
        try await expectFrame(held + 1, renderer, "one frame forward")
        XCTAssertEqual(renderer.timeline?.position ?? 0, seconds(ofFrame: held + 1, in: units), accuracy: 0.001)
        renderer.step(.forward)
        try await expectFrame(held + 2, renderer, "another")
        renderer.step(.backward)
        try await expectFrame(held + 1, renderer, "one frame back")
        renderer.step(.backward)
        renderer.step(.backward)
        try await expectFrame(held - 1, renderer, "two more back, into the group already shown")

        /// A seek into an earlier group starts again at its keyframe and
        /// decodes the run-up without showing it.
        let decodedBefore = renderer.framesDecodedOnly
        renderer.seek(to: seconds(ofFrame: 40, in: units))
        try await expectFrame(40, renderer, "seek back to frame 40")
        XCTAssertEqual(renderer.playback, .paused, "a seek while paused stays paused")
        XCTAssertGreaterThan(renderer.framesDecodedOnly, decodedBefore, "frames 30 to 39 were decoded on the way")

        renderer.seek(to: seconds(ofFrame: 100, in: units) + 0.01)
        try await expectFrame(100, renderer, "seek forward lands on the picture at or before the time")

        /// Play from here: timeshift, a second later the clock has moved on
        /// about a second and the picture with it.
        renderer.play()
        XCTAssertEqual(renderer.playback, .timeshift(rate: 1))
        let before = try XCTUnwrap(renderer.timeline?.position)
        try await Task.sleep(for: .milliseconds(500))
        let after = try XCTUnwrap(renderer.timeline?.position)
        XCTAssertEqual(after - before, 0.5, accuracy: 0.15, "playing at 1x behind live")
        XCTAssertEqual(renderer.playback, .timeshift(rate: 1), "a second behind live is not the live edge")
        let moving = frameOnScreen(renderer) ?? -1
        XCTAssertTrue((110...119).contains(moving), "frame \(moving) on screen half a second after 100")

        /// Half speed, then back to live without waiting for a keyframe.
        renderer.setRate(0.5)
        XCTAssertEqual(renderer.playback, .timeshift(rate: 0.5))
        renderer.goLive()
        XCTAssertEqual(renderer.playback, .live)
        let live = try XCTUnwrap(renderer.timeline)
        XCTAssertEqual(live.end - live.position, 0.05, accuracy: 0.02, "the presentation delay ahead of the live edge")
        try await expectFrame(119, renderer, "live again: the newest picture")

        /// The rest of the clip arrives live and plays as before.
        pump(renderer, Array(units[120...]))
        XCTAssertEqual(renderer.playback, .live)
        XCTAssertEqual(renderer.state, .playing)
        XCTAssertEqual(renderer.rewind.count, 180)
        XCTAssertNotEqual(renderer.state, .failed(""))
    }

    /// Faster than real time out of the buffer reaches the live edge and
    /// goes live there, at 1.
    func testFastForwardReachesLive() async throws {
        let units = try units("clock-ipp")
        let renderer = SrtVideoRenderer(options: SrtRenderOptions(presentationDelay: .milliseconds(50)))
        defer { renderer.streamEnded() }
        host(renderer)
        pump(renderer, Array(units[..<30]))
        try await expectFrame(29, renderer, "live", within: 3)
        renderer.pause()
        pump(renderer, Array(units[30..<90]))
        renderer.setRate(4)
        renderer.play()
        XCTAssertEqual(renderer.playback, .timeshift(rate: 4))
        let deadline = ContinuousClock.now + .seconds(3)
        while renderer.playback != .live, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(renderer.playback, .live, "two seconds at 4x catch the live edge in half a second")
        XCTAssertEqual(renderer.timeline?.rate, 1)
        try await expectFrame(89, renderer, "the newest picture")
    }

    /// A snapshot is the displayed picture, as a PNG.
    func testSnapshotIsThePictureOnScreen() async throws {
        let units = try units("clock-ipp")
        let renderer = SrtVideoRenderer(options: SrtRenderOptions(presentationDelay: .milliseconds(50)))
        defer { renderer.streamEnded() }
        host(renderer)
        XCTAssertNil(renderer.snapshot(), "nothing on screen yet")
        pump(renderer, Array(units[..<10]))
        try await expectFrame(9, renderer, "live", within: 3)
        let png = try XCTUnwrap(renderer.snapshotPNG())
        XCTAssertEqual(Array(png.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let image = try XCTUnwrap(renderer.snapshot())
        XCTAssertEqual(image.width, Self.width)
        XCTAssertEqual(image.height, Self.height)
    }

    /// The stream's timeline starting over -- a source restart -- empties
    /// the buffer and takes playback back to live.
    func testARestartOfTheTimelineGoesLive() async throws {
        let units = try units("clock-ipp")
        let renderer = SrtVideoRenderer(options: SrtRenderOptions(presentationDelay: .milliseconds(50)))
        defer { renderer.streamEnded() }
        host(renderer)
        pump(renderer, Array(units[..<60]))
        try await expectFrame(59, renderer, "live", within: 3)
        renderer.pause()
        pump(renderer, Array(units[..<30]))
        XCTAssertEqual(renderer.playback, .live)
        XCTAssertEqual(renderer.rewind.count, 30)
        XCTAssertEqual(renderer.discontinuities, 1)
        try await expectFrame(29, renderer, "the new timeline's newest picture", within: 3)
    }
}
