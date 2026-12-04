import XCTest
import Network
import Synchronization
import SwiftSrt
import SrtNetem

/// Whole streams through the public API: one manager listens, another calls,
/// and payloads travel the real handshake, router and socket engines over the
/// loopback interface. Each test binds its own fixed ports, so they can run
/// in parallel.
final class StreamLoopbackTests: XCTestCase {

    private static let payloadCount = 300
    private static let passphrase = "correct-horse-battery"

    @MainActor
    func testClearStreamArrivesWhole() async throws {
        try await runStreams(listenPort: 23100, streams: ["camera-1"])
    }

    @MainActor
    func testEncryptedStreamArrivesWhole() async throws {
        try await runStreams(listenPort: 23102, streams: ["camera-1"], passphrase: Self.passphrase)
    }

    /// Sixteen callers on one listener port: sixteen sockets, each told apart
    /// by its stream ID, each stream byte-exact.
    @MainActor
    func testSixteenCallersOnOnePort() async throws {
        try await runStreams(listenPort: 23104, streams: (1...16).map { "camera-\($0)" })
    }

    /// The listener refuses a caller whose key it cannot unwrap. The call
    /// throws the reason, the listener is handed nothing, and neither side
    /// keeps a flow.
    @MainActor
    func testWrongPassphraseHandsNoSocketToEitherSide() async throws {
        let listening = Side()
        let listener = makeManager(), caller = makeManager()

        try await startListener(listener, port: 23106, side: listening, passphrase: Self.passphrase)
        defer { listener.removeListener(port: 23106) }
        do {
            _ = try await caller.connect(host: "127.0.0.1", port: 23106, options: .testing(passphrase: "a different passphrase", streamId: "camera-1"))
            XCTFail("the call must be refused")
        } catch {
            XCTAssertEqual(error as? SrtError, .rejected(.badSecret))
        }

        let released = try await poll(seconds: 1) { listener.connections.isEmpty && caller.connections.isEmpty }
        XCTAssertTrue(released, "flows \(listener.connections.count)/\(caller.connections.count)")
        XCTAssertEqual(listening.snapshot.sockets, 0)
    }

    /// A shutdown from the caller ends the event streams on both sides and
    /// empties both managers' tables.
    @MainActor
    func testShutdownEndsBothStreamsAndEmptiesBothTables() async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()

        try await startListener(listener, port: 23108, side: listening)
        defer { listener.removeListener(port: 23108) }
        calling.send(try await caller.connect(host: "127.0.0.1", port: 23108, options: .testing(streamId: "camera-1")))

        let up = try await poll(seconds: 5) { listening.snapshot.sockets == 1 && calling.snapshot.sockets == 1 }
        XCTAssertTrue(up, "both sides must be handed their socket")
        XCTAssertEqual(caller.connections.count, 1)

        caller.closeConnection(header: try XCTUnwrap(caller.connections.keys.first))

        let ended = try await poll(seconds: 5) {
            listening.snapshot.ended == 1 && calling.snapshot.ended == 1
                && listener.connections.isEmpty && caller.connections.isEmpty
        }
        XCTAssertTrue(ended, "listening ended \(listening.snapshot.ended), calling ended \(calling.snapshot.ended), "
                      + "listener flows \(listener.connections.count), caller flows \(caller.connections.count)")
        XCTAssertEqual(listening.snapshot.reasons, [.peerShutdown], "the listener's socket heard the SHUTDOWN")
        XCTAssertEqual(calling.snapshot.reasons, [.localClose])
    }

    /// A payload handed to a closed socket is not sent, and says so.
    @MainActor
    func testSendAfterCloseSaysClosed() async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()

        try await startListener(listener, port: 23112, side: listening)
        defer { listener.removeListener(port: 23112) }
        calling.send(try await caller.connect(host: "127.0.0.1", port: 23112, options: .testing(streamId: "camera-1")))
        let up = try await poll(seconds: 5) { calling.outbounds.count == 1 }
        XCTAssertTrue(up)
        let outbound = try XCTUnwrap(calling.outbounds["camera-1"])
        XCTAssertEqual(outbound.send(Data(repeating: 0x47, count: 188)), .queued)

        caller.closeConnection(header: try XCTUnwrap(caller.connections.keys.first))
        let ended = try await poll(seconds: 5) { calling.snapshot.ended == 1 }
        XCTAssertTrue(ended)
        XCTAssertEqual(outbound.send(Data(repeating: 0x47, count: 188)), .closed)
    }

    // MARK: Closing a socket

    /// Closing a socket from either side ends both sides' streams at once and
    /// empties both tables; closing again does nothing more.
    @MainActor
    func testClosingASocketEndsBothSides() async throws {
        for closingSide in ["caller", "listener"] {
            let port: UInt16 = closingSide == "caller" ? 23118 : 23120
            let listening = Side(), calling = Side()
            let listener = makeManager(), caller = makeManager()
            try await startListener(listener, port: port, side: listening)
            defer { listener.removeListener(port: port) }

            calling.send(try await caller.connect(host: "127.0.0.1", port: port, options: .testing(streamId: "camera-1")))
            let up = try await poll(seconds: 5) { listening.snapshot.sockets == 1 && calling.snapshot.sockets == 1 }
            XCTAssertTrue(up)

            let closer = closingSide == "caller" ? calling : listening
            closer.closeAll()
            closer.closeAll()

            let ended = try await poll(seconds: 1) {
                listening.snapshot.ended == 1 && calling.snapshot.ended == 1 && listener.connections.isEmpty && caller.connections.isEmpty
            }
            XCTAssertTrue(ended, "\(closingSide) closed: ended \(listening.snapshot.ended)/\(calling.snapshot.ended)")
            XCTAssertEqual(closer.snapshot.reasons, [.localClose])
            XCTAssertEqual((closingSide == "caller" ? listening : calling).snapshot.reasons, [.peerShutdown])
        }
    }

    /// An owner that stops listening -- its task cancelled -- closes the
    /// socket, and the peer hears of it.
    @MainActor
    func testCancelledOwnerClosesTheSocket() async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()
        try await startListener(listener, port: 23122, side: listening)
        defer { listener.removeListener(port: 23122) }

        calling.send(try await caller.connect(host: "127.0.0.1", port: 23122, options: .testing(streamId: "camera-1")))
        let up = try await poll(seconds: 5) { listening.snapshot.sockets == 1 && calling.snapshot.sockets == 1 }
        XCTAssertTrue(up)

        calling.cancelTasks()
        let ended = try await poll(seconds: 1) { listening.snapshot.ended == 1 && listener.connections.isEmpty && caller.connections.isEmpty }
        XCTAssertTrue(ended)
        XCTAssertEqual(listening.snapshot.reasons, [.peerShutdown])
    }

    /// Removing a listener ends the streams of the sockets it accepted.
    @MainActor
    func testRemoveListenerEndsItsSockets() async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()
        try await startListener(listener, port: 23124, side: listening)

        calling.send(try await caller.connect(host: "127.0.0.1", port: 23124, options: .testing(streamId: "camera-1")))
        let up = try await poll(seconds: 5) { listening.snapshot.sockets == 1 && calling.snapshot.sockets == 1 }
        XCTAssertTrue(up)

        listener.removeListener(port: 23124)
        let ended = try await poll(seconds: 1) { listening.snapshot.ended == 1 && calling.snapshot.ended == 1 }
        XCTAssertTrue(ended)
        XCTAssertEqual(listening.snapshot.reasons, [.localClose])
        XCTAssertEqual(calling.snapshot.reasons, [.peerShutdown])
    }

    // MARK: Peer idle timeout

    /// A peer that vanishes without a SHUTDOWN is noticed by silence: here
    /// the network between the two goes dark. Both sockets end with the idle
    /// timeout, five seconds as libsrt's SRTO_PEERIDLETIMEO, and both flows go.
    @MainActor
    func testVanishedPeerTimesOut() async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()

        let proxy = UdpProxy(listenPort: 23115, targetHost: "127.0.0.1", targetPort: 23114, profile: .clean, seed: 1)
        try proxy.start()
        try await startListener(listener, port: 23114, side: listening)
        defer { listener.removeListener(port: 23114) }
        calling.send(try await caller.connect(host: "127.0.0.1", port: 23115, options: .testing(streamId: "camera-1")))
        let up = try await poll(seconds: 5) { listening.snapshot.sockets == 1 && calling.snapshot.sockets == 1 }
        XCTAssertTrue(up)

        proxy.stop()

        let timedOut = try await poll(seconds: 7) {
            listening.snapshot.ended == 1 && calling.snapshot.ended == 1 && listener.connections.isEmpty && caller.connections.isEmpty
        }
        XCTAssertTrue(timedOut, "ended \(listening.snapshot.ended)/\(calling.snapshot.ended), flows \(listener.connections.count)/\(caller.connections.count)")
        XCTAssertEqual(listening.snapshot.reasons, [.peerIdleTimeout])
        XCTAssertEqual(calling.snapshot.reasons, [.peerIdleTimeout])
    }

    /// Connected sockets with nothing to send still hear each other's
    /// keep-alives, and stay up past the timeout.
    @MainActor
    func testIdleButConnectedSocketsStayUp() async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()

        try await startListener(listener, port: 23116, side: listening)
        defer {
            caller.shutdown()
            listener.removeListener(port: 23116)
        }
        calling.send(try await caller.connect(host: "127.0.0.1", port: 23116, options: .testing(streamId: "camera-1")))
        let up = try await poll(seconds: 5) { listening.snapshot.sockets == 1 && calling.snapshot.sockets == 1 }
        XCTAssertTrue(up)

        try await Task.sleep(for: .seconds(7))
        XCTAssertEqual(listening.snapshot.ended, 0)
        XCTAssertEqual(calling.snapshot.ended, 0)
    }

    /// Five percent of datagrams lost each way, from a fixed seed: every
    /// payload still arrives, once, in order.
    @MainActor
    func testStreamThroughFivePercentLossArrivesWhole() async throws {
        let proxy = UdpProxy(listenPort: 23111, targetHost: "127.0.0.1", targetPort: 23110,
                             profile: ImpairmentProfile(loss: 0.05), seed: 42)
        try proxy.start()
        defer { proxy.stop() }

        /// libsrt's own advice for loss: latency well above the round trip,
        /// so every retransmission can land. A second, as the interop script uses.
        try await runStreams(listenPort: 23110, callPort: 23111, streams: ["camera-1"], latency: .seconds(1))
        XCTAssertGreaterThan(proxy.snapshot.toTarget.dropped, 0, "the proxy must actually have lost some")
    }

    // MARK: Addresses

    /// Callers by name, by IPv6 address with and without brackets, and by
    /// IPv4 address all reach a listener on every address, and each socket
    /// knows where its peer is.
    @MainActor
    func testCallersByNameAndByAddressFamily() async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()
        try await startListener(listener, port: 23128, side: listening)
        defer {
            caller.shutdown()
            listener.removeListener(port: 23128)
        }

        let hosts = ["localhost", "[::1]", "::1", "127.0.0.1"]
        for host in hosts {
            calling.send(try await caller.connect(host: host, port: 23128, options: .testing(streamId: host)))
        }
        let up = try await poll(seconds: 3) { listening.snapshot.sockets == hosts.count }
        XCTAssertTrue(up, "\(listening.snapshot.sockets) of \(hosts.count)")

        let remotes = listening.snapshot.remotes
        XCTAssertEqual(host(of: remotes["::1"]), NWEndpoint.Host("::1"))
        XCTAssertEqual(host(of: remotes["[::1]"]), NWEndpoint.Host("::1"))
        XCTAssertEqual(host(of: remotes["127.0.0.1"]), NWEndpoint.Host("127.0.0.1"), "IPv4, not mapped into IPv6")
    }

    /// A listener given one local address takes callers to that address and
    /// not to another.
    @MainActor
    func testListenerBoundToOneAddress() async throws {
        let listening = Side()
        let listener = makeManager(), caller = makeManager()
        try await startListener(listener, port: 23129, side: listening, localAddress: "127.0.0.1")
        defer {
            caller.shutdown()
            listener.removeListener(port: 23129)
        }

        let socket = try await caller.connect(host: "127.0.0.1", port: 23129)
        socket.close()

        var options = SrtOptions()
        options.connectTimeout = .seconds(1)
        do {
            _ = try await caller.connect(host: "::1", port: 23129, options: options)
            XCTFail("nothing listens on ::1")
        } catch {
            XCTAssertEqual(error as? SrtError, .connectTimeout)
        }
        XCTAssertEqual(listening.snapshot.sockets, 1)
    }

    /// A name that does not resolve fails the call at once.
    @MainActor
    func testUnresolvableNameFailsTheCall() async throws {
        let caller = makeManager()
        let start = ContinuousClock.now
        do {
            _ = try await caller.connect(host: "no-such-host.invalid", port: 23131)
            XCTFail("the name does not resolve")
        } catch {
            guard case .transport = error as? SrtError else { return XCTFail("\(error)") }
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        XCTAssertTrue(caller.connections.isEmpty)
    }

    private func host(of endpoint: NWEndpoint?) -> NWEndpoint.Host? {
        guard case .hostPort(let host, _)? = endpoint else { return nil }
        return host
    }

    // MARK: Running a stream

    /// Listens on `listenPort`, calls `callPort` (the listener itself, or a
    /// proxy in front of it) once per stream ID, sends 300 payloads of 1316
    /// bytes on each at 200 a second, and checks every stream arrives whole.
    @MainActor
    private func runStreams(listenPort: UInt16, callPort: UInt16? = nil, streams: [String], passphrase: String? = nil,
                            latency: Duration? = nil, file: StaticString = #filePath, line: UInt = #line) async throws {
        let listening = Side(), calling = Side()
        let listener = makeManager(), caller = makeManager()

        try await startListener(listener, port: listenPort, side: listening, passphrase: passphrase, latency: latency)
        defer {
            caller.shutdown()
            listener.removeListener(port: listenPort)
        }

        for stream in streams {
            calling.send(try await caller.connect(host: "127.0.0.1", port: callPort ?? listenPort,
                                                  options: .testing(passphrase: passphrase, streamId: stream, latency: latency)))
        }

        let up = try await poll(seconds: 5) { calling.outbounds.count == streams.count }
        XCTAssertTrue(up, "\(calling.outbounds.count) of \(streams.count) callers connected", file: file, line: line)

        /// Paced against deadlines rather than sleeps, so a slow wake-up does
        /// not stretch the whole run.
        let outbounds = calling.outbounds
        let start = ContinuousClock.now
        for index in 0..<Self.payloadCount {
            let due = start + .milliseconds(5 * index)
            if ContinuousClock.now < due { try await Task.sleep(until: due) }
            for (stream, outbound) in outbounds {
                outbound.send(Self.payload(index, stream: stream))
            }
        }

        let complete = try await poll(seconds: 10) {
            let received = listening.snapshot.streams
            return streams.allSatisfy { received[$0]?.count == Self.payloadCount }
        }
        let received = listening.snapshot.streams
        XCTAssertTrue(complete, "received \(streams.map { received[$0]?.count ?? 0 })", file: file, line: line)
        XCTAssertEqual(listening.snapshot.sockets, streams.count, "one socket per caller", file: file, line: line)

        for stream in streams {
            let expected = (0..<Self.payloadCount).map { Self.payload($0, stream: stream) }
            let got = received[stream] ?? []
            guard got != expected else { continue }
            let indices = got.compactMap(Self.index(of:))
            let seen = Set(indices)
            let missing = (0..<Self.payloadCount).filter { !seen.contains($0) }
            XCTFail("\(stream): \(got.count) of \(Self.payloadCount) payloads; missing \(missing), "
                    + "\(indices.count - seen.count) duplicated, order \(indices == indices.sorted() ? "kept" : "broken")",
                    file: file, line: line)
        }
    }

    /// The payload's index, read back from its text.
    private static func index(of payload: Data) -> Int? {
        guard let hash = payload.firstIndex(of: UInt8(ascii: "#")) else { return nil }
        let rest = payload[payload.index(after: hash)...]
        guard let space = rest.firstIndex(of: UInt8(ascii: " ")) else { return nil }
        return Int(String(decoding: rest[..<space], as: UTF8.self))
    }

    /// 1316 bytes, the size of seven transport packets, that say which
    /// stream and which payload they are.
    private static func payload(_ index: Int, stream: String) -> Data {
        var data = Data("\(stream) #\(index) ".utf8)
        data.append(Data(repeating: UInt8(truncatingIfNeeded: index), count: 1316 - data.count))
        return data
    }

    // MARK: Helpers

    @MainActor
    private func makeManager() -> SrtPortManagerService {
        let log = LogService()
        return SrtPortManagerService(logService: log)
    }

    /// Returns once the listener is bound, so the first handshake is not lost.
    @MainActor
    private func startListener(_ manager: SrtPortManagerService, port: UInt16, side: Side, passphrase: String? = nil,
                               latency: Duration? = nil, localAddress: String? = nil) async throws {
        try manager.addListener(port: port, localAddress: localAddress, options: .testing(passphrase: passphrase, latency: latency),
                                accept: nil) { socket in
            side.receive(socket)
        }
        let listener = try XCTUnwrap(manager.listeners[port])
        let ready = try await poll(seconds: 3) { listener.listenerState == .ready }
        XCTAssertTrue(ready, "the listener must bind port \(port)")
    }

    /// Checks `condition` every 100 ms until it holds or the deadline passes.
    @MainActor
    private func poll(seconds: Double, _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return condition()
    }
}

/// One side of a test: the sockets it was handed, what they delivered, and
/// how many event streams have ended. Every socket gets its own task, which
/// drives it -- through `payloads` to receive, `run()` to send -- as an
/// application would.
private final class Side: Sendable {

    struct Snapshot: Sendable {
        var sockets = 0
        var ended = 0
        var streams: [String: [Data]] = [:]
        var reasons: [SrtCloseReason?] = []
        /// Where each stream's peer is, as its socket says.
        var remotes: [String: NWEndpoint] = [:]
    }

    private let state = Mutex(Snapshot())
    private let senders = Mutex<[String: SrtSocketOutbound]>([:])
    private let owners = Mutex<[SrtSocketOutbound]>([])
    private let tasks = Mutex<[Task<Void, Never>]>([])

    /// Closes every socket this side was handed, as its owner would.
    func closeAll() {
        for outbound in owners.withLock({ $0 }) { outbound.close() }
    }

    /// Stops every owner task, as an application that drops its sockets.
    func cancelTasks() {
        for task in tasks.withLock({ $0 }) { task.cancel() }
    }

    var snapshot: Snapshot { state.withLock { $0 } }
    var outbounds: [String: SrtSocketOutbound] { senders.withLock { $0 } }

    /// Keeps whatever the socket delivers, under its stream ID.
    func receive(_ socket: sending SrtSocket) {
        let remote = socket.remoteEndpoint, stream = socket.streamId ?? ""
        state.withLock { $0.sockets += 1; $0.remotes[stream] = remote }
        let outbound = socket.outbound
        owners.withLock { $0.append(outbound) }
        let task = Task.detached { [self] in
            let stream = socket.streamId ?? ""
            for await payload in socket.payloads {
                state.withLock { $0.streams[stream, default: []].append(payload) }
            }
            let reason = socket.closeReason
            state.withLock { $0.ended += 1; $0.reasons.append(reason) }
        }
        tasks.withLock { $0.append(task) }
    }

    /// Hands the socket's outbound to the test and keeps its engine running.
    func send(_ socket: sending SrtSocket) {
        state.withLock { $0.sockets += 1 }
        let stream = socket.streamId ?? ""
        senders.withLock { $0[stream] = socket.outbound }
        let outbound = socket.outbound
        owners.withLock { $0.append(outbound) }
        let task = Task.detached { [self] in
            await socket.run()
            let reason = socket.closeReason
            state.withLock { $0.ended += 1; $0.reasons.append(reason) }
        }
        tasks.withLock { $0.append(task) }
    }
}
