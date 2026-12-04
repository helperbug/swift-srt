import XCTest
import Network
import SwiftSrt
@testable import SwiftSrtMedia

/// The player and its renderers, with no display: the layer decodes headless,
/// and what is checked is the state a UI would show.
@MainActor
final class PlayerTests: XCTestCase {

    private let sps: [UInt8] = [0x67, 0x64, 0x00, 0x1E, 0xAC, 0xB4, 0x05, 0x01, 0x7F, 0xCB, 0x80, 0x88, 0x00, 0x00, 0x03,
                                0x00, 0x08, 0x00, 0x00, 0x03, 0x01, 0xE4, 0x78, 0xB1, 0x75]
    private let pps: [UInt8] = [0x68, 0xEF, 0x0F, 0xCB]
    private let slice: [UInt8] = [0x41, 0x9A, 0x01, 0x02]

    private func unit(_ type: ElementaryStreamType, _ nals: [UInt8]...) -> AccessUnit {
        AccessUnit(pid: 0x100, streamType: type, presentationTimeStamp: 3_000, decodeTimeStamp: nil,
                   data: Data(nals.flatMap { [0, 0, 0, 1] + $0 }))
    }

    // MARK: Renderer state

    func testAudioLeavesTheRendererAlone() {
        let renderer = SrtVideoRenderer()
        renderer.render(AccessUnit(pid: 0x101, streamType: .adtsAac, presentationTimeStamp: 3_000, decodeTimeStamp: nil,
                                   data: Data([0xFF, 0xF1, 0x50, 0x80])))
        XCTAssertEqual(renderer.state, .idle)
        XCTAssertEqual(renderer.framesRejected, 0)
    }

    func testPredictedPictureBeforeAKeyframeIsWaiting() {
        let renderer = SrtVideoRenderer()
        renderer.render(unit(.h264, sps, pps, slice))
        XCTAssertEqual(renderer.state, .waitingForKeyframe)
        XCTAssertEqual(renderer.framesPresented, 0)
    }

    // MARK: Streams

    /// Two callers on one listening player: two streams, each with its own
    /// renderer. One caller hangs up and its stream goes; the other stays.
    func testEachCallerGetsItsOwnStream() async throws {
        let player = SrtPlayer()
        try player.listen(on: 23140)
        defer { player.stop() }
        XCTAssertEqual(player.state, .listening(ports: [23140]))
        let bound = try await poll(seconds: 3) { player.manager.listeners[23140]?.listenerState == .ready }
        XCTAssertTrue(bound)

        let callers = SrtPortManagerService()
        defer { callers.shutdown() }
        let first = try await callers.connect(host: "127.0.0.1", port: 23140)
        let second = try await callers.connect(host: "127.0.0.1", port: 23140)
        let firstOutbound = first.outbound
        let running = [Task.detached { await first.run() }, Task.detached { await second.run() }]
        defer { running.forEach { $0.cancel() } }

        let both = try await poll(seconds: 3) { player.streams.count == 2 }
        XCTAssertTrue(both, "\(player.streams.count) streams")
        XCTAssertEqual(player.state, .playing)
        let renderers = player.streams.values.map(\.renderer)
        XCTAssertFalse(renderers[0] === renderers[1], "a renderer each")
        XCTAssertNotNil(player.newest)

        firstOutbound.close()
        let one = try await poll(seconds: 3) { player.streams.count == 1 }
        XCTAssertTrue(one, "the stream whose caller hung up is removed")
        XCTAssertEqual(player.state, .playing, "the other still plays")
    }

    /// The player that called closes its flow when stopped, and says so.
    func testStopAfterConnectLeavesNothingOpen() async throws {
        let listener = SrtPortManagerService()
        try listener.addListener(port: 23142) { socket in Task.detached { await socket.run() } }
        defer { listener.shutdown() }
        let bound = try await poll(seconds: 3) { listener.listeners[23142]?.listenerState == .ready }
        XCTAssertTrue(bound)

        let player = SrtPlayer()
        try await player.connect(host: "127.0.0.1", port: 23142)
        XCTAssertEqual(player.state, .playing)
        XCTAssertEqual(player.streams.count, 1)

        player.stop()
        XCTAssertEqual(player.state, .idle)
        XCTAssertTrue(player.streams.isEmpty)
        let closed = try await poll(seconds: 2) { player.manager.connections.isEmpty && listener.connections.isEmpty }
        XCTAssertTrue(closed, "player flows \(player.manager.connections.count), listener flows \(listener.connections.count)")
    }

    func testRefusedConnectFails() async throws {
        let listener = SrtPortManagerService()
        var options = SrtOptions()
        options.passphrase = "correct-horse-battery"
        try listener.addListener(port: 23144, options: options) { _ in }
        defer { listener.shutdown() }
        _ = try await poll(seconds: 3) { listener.listeners[23144]?.listenerState == .ready }

        let player = SrtPlayer()
        do {
            try await player.connect(host: "127.0.0.1", port: 23144)
            XCTFail("a caller with no passphrase is refused")
        } catch {
            XCTAssertEqual(error as? SrtError, .rejected(.unsecure))
        }
        XCTAssertEqual(player.state, .failed("rejected: password required or unexpected"))
    }

    // MARK: Helpers

    private func poll(seconds: Double, _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }
}
