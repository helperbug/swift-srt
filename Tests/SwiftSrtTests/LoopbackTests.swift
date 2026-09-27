import XCTest
import Network
import Synchronization
@testable import SwiftSrt
import SrtNetem

/// Runs the real manager, listener and connections over the loopback
/// interface. The peer is a plain BSD UDP socket, so a test can put any
/// datagram on the wire, including ones no SRT library would send.
///
/// Every test binds its own fixed port, so they can run in parallel.
final class LoopbackTests: XCTestCase {

    /// The first datagram a libsrt 1.5.7 caller sends, captured from
    /// srt-live-transmit: a 16-byte control header addressed to socket 0,
    /// then the 48-byte induction request.
    private let inductionRequest = Data([
        0x80, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,    // control, handshake; no additional info
        0x00, 0x00, 0x00, 0x32,  0x00, 0x00, 0x00, 0x00,    // timestamp; destination socket 0
        0x00, 0x00, 0x00, 0x04,  0x00, 0x00, 0x00, 0x02,    // version 4; no encryption, extension field 2
        0x19, 0xd0, 0x7d, 0xdc,  0x00, 0x00, 0x05, 0xdc,    // initial sequence number; MTU 1500
        0x00, 0x00, 0x20, 0x00,  0x00, 0x00, 0x00, 0x01,    // flow window 8192; induction
        0x31, 0xa8, 0x8f, 0xd7,  0x00, 0x00, 0x00, 0x00,    // the caller's socket ID; no cookie yet
        0x01, 0x00, 0x00, 0x7f,  0x00, 0x00, 0x00, 0x00,    // peer address 127.0.0.1
        0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00
    ])

    private let callerSocketId: [UInt8] = [0x31, 0xa8, 0x8f, 0xd7]

    // MARK: A receive error closes the flow

    /// One empty datagram from the peer's address and port makes every later
    /// read on the flow fail. libsrt skips a datagram shorter than a header
    /// and reads on (channel.cpp, CChannel::recvfrom); Network.framework does
    /// not let us, so the flow has to close and leave the registry.
    @MainActor
    func testEmptyDatagramClosesTheFlow() async throws {
        let port: UInt16 = 23041
        let log = RecordingLog()
        let manager = makeManager(logService: log)
        try await startListener(manager, port: port)
        defer { manager.removeListener(port: port) }

        let peer = try UdpPeer(connectingTo: port)
        try await induct(peer, manager)

        XCTAssertEqual(peer.send(Data()), 0, "the empty datagram must leave the socket")

        let released = try await poll(seconds: 2) { manager.connections.isEmpty }
        XCTAssertTrue(released, "a flow whose reads fail must leave the manager")

        /// A flow that was left open and read on would fail again on every
        /// read, thousands of times a second, and would have said so by now.
        try await Task.sleep(for: .milliseconds(200))
        let failures = log.messages.filter { $0.contains("receive failed") }
        XCTAssertEqual(failures.count, 1, "the read must fail once and not be tried again")
    }

    /// The same peer socket is served again once the dead flow is gone: the
    /// listener hands over a new connection with the same header, and it
    /// stays registered.
    @MainActor
    func testPeerIsServedAgainAfterTheFlowClosed() async throws {
        let port: UInt16 = 23042
        let manager = makeManager()
        try await startListener(manager, port: port)
        defer { manager.removeListener(port: port) }

        let peer = try UdpPeer(connectingTo: port)
        try await induct(peer, manager)
        let first = try XCTUnwrap(manager.connections.values.first)

        XCTAssertEqual(peer.send(Data()), 0)
        let released = try await poll(seconds: 2) { manager.connections.isEmpty }
        XCTAssertTrue(released)

        try await induct(peer, manager)
        let second = try XCTUnwrap(manager.connections.values.first)

        XCTAssertFalse(first === second, "the peer must get a new flow, not the dead one")
        XCTAssertEqual(first.udpHeader, second.udpHeader, "same peer address and port, so the same key")

        /// The dead flow reports its end once more, now that the new one is
        /// registered under its header. Then long enough for that to arrive.
        first.shutdown()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(manager.connections.values.first === second, "the new flow must stay registered")
        XCTAssertEqual(second.connectionState, .ready)
    }

    // MARK: Our own close is not a failure

    /// Cancelling a flow ends its pending read with an error of its own, and
    /// that arrives before the connection reports that it is cancelled. It
    /// must not be taken for a broken transport. libsrt keeps the two apart
    /// as well: a connected socket that the application closes becomes
    /// SRTS_CLOSING (api.cpp, CUDTUnited::close), and one whose peer went
    /// silent becomes SRTS_BROKEN (core.cpp, CUDT::checkExpTimer).
    @MainActor
    func testRemovedConnectionEndsCancelled() async throws {
        let port: UInt16 = 23045
        let log = RecordingLog()
        let manager = makeManager(logService: log)
        try await startListener(manager, port: port)
        defer { manager.removeListener(port: port) }

        let peer = try UdpPeer(connectingTo: port)
        try await induct(peer, manager)
        let connection = try XCTUnwrap(manager.connections.values.first)
        XCTAssertEqual(connection.connectionState, .ready)

        manager.removeConnection(header: connection.udpHeader)
        XCTAssertTrue(manager.connections.isEmpty)

        let closed = try await poll(seconds: 2) { connection.connectionState != .ready }
        XCTAssertTrue(closed, "the flow must notice that it was cancelled")
        XCTAssertEqual(connection.connectionState, .cancelled, "a close we asked for is not a failure")

        let failures = log.messages.filter { $0.contains("receive failed") }
        XCTAssertTrue(failures.isEmpty, "and is not logged as one: \(failures)")
    }

    /// The same holds for a flow that is shut down. It reports its own end,
    /// and the manager cancels it while its read is pending.
    @MainActor
    func testShutDownConnectionEndsCancelled() async throws {
        let port: UInt16 = 23046
        let log = RecordingLog()
        let manager = makeManager(logService: log)
        try await startListener(manager, port: port)
        defer { manager.removeListener(port: port) }

        let peer = try UdpPeer(connectingTo: port)
        try await induct(peer, manager)
        let connection = try XCTUnwrap(manager.connections.values.first)

        connection.shutdown()

        let closed = try await poll(seconds: 2) { connection.connectionState != .ready }
        XCTAssertTrue(closed, "the flow must notice that it was cancelled")
        XCTAssertEqual(connection.connectionState, .cancelled, "a close we asked for is not a failure")
        XCTAssertTrue(manager.connections.isEmpty, "and the flow has left the manager")

        let failures = log.messages.filter { $0.contains("receive failed") }
        XCTAssertTrue(failures.isEmpty, "and is not logged as one: \(failures)")
    }

    /// A flow reports its own end from another thread. If a new flow with the
    /// same header was registered in the meantime, that report must not
    /// remove or cancel it.
    @MainActor
    func testLateRemovalLeavesTheReplacementAlone() {
        let manager = makeManager()
        let first = StubConnection()
        let second = StubConnection()

        manager.addConnection(header: .blank, connection: first)
        manager.addConnection(header: .blank, connection: second)

        manager.removeConnection(header: .blank, connection: first)

        XCTAssertTrue(manager.connections[.blank] === second)
        XCTAssertFalse(second.wasCancelled)

        manager.removeConnection(header: .blank, connection: second)

        XCTAssertTrue(manager.connections.isEmpty)
        XCTAssertTrue(second.wasCancelled)
    }

    // MARK: A handshake is taken by the socket it is addressed to

    /// A listener takes a connection request addressed to socket 0 and no
    /// other. srt-live-transmit 1.5.7 gave no answer to an induction request
    /// addressed to 0x12345678; libsrt enters its listener path for ID 0 only
    /// (queue.cpp, the receive worker). Both requests come from one socket
    /// here, so they are on one flow, and the answer to the second shows
    /// that the first left nothing behind.
    @MainActor
    func testListenerTakesOnlyRequestsAddressedToSocketZero() async throws {
        let port: UInt16 = 23520
        let manager = makeManager()
        try await startListener(manager, port: port)
        defer { manager.removeListener(port: port) }

        let peer = try UdpPeer(connectingTo: port)

        var misaddressed = inductionRequest
        misaddressed.replaceSubrange(12..<16, with: [0x12, 0x34, 0x56, 0x78])
        XCTAssertEqual(peer.send(misaddressed), misaddressed.count)

        let answered = try await poll(seconds: 1) { peer.receive() != nil }
        XCTAssertFalse(answered, "a request for another socket must get no answer")

        try await induct(peer, manager)
    }

    /// A caller takes a handshake addressed to its own socket and no other.
    /// srt-live-transmit 1.5.7 as the caller sent no conclusion request when
    /// the induction response was addressed to another socket or to 0, and
    /// sent one when it was addressed correctly; libsrt hands a packet to a
    /// connecting socket only when it carries that socket's ID (queue.cpp,
    /// CRendezvousQueue::retrieve). The three responses go to one caller, so
    /// the conclusion request at the end shows that the first two changed
    /// nothing.
    @MainActor
    func testCallerTakesOnlyResponsesAddressedToItsSocket() async throws {
        let port: UInt16 = 23521
        let manager = makeManager()
        let listener = try UdpPeer(listeningOn: port)
        defer {
            for header in manager.connections.keys {
                manager.removeConnection(header: header)
            }
        }

        /// The call waits for an answer this test gives by hand, and never
        /// completes; it is let go at the end.
        let call = Task { _ = try? await manager.connect(host: "127.0.0.1", port: port) }
        defer { call.cancel() }

        var arrived: (data: Data, sender: sockaddr_in)?
        let called = try await poll(seconds: 3) {
            arrived = listener.receiveWithSender()
            return arrived != nil
        }
        XCTAssertTrue(called, "the caller must send its induction request")

        let request = try XCTUnwrap(arrived)
        XCTAssertEqual(request.data.count, 64)
        XCTAssertEqual(Array(request.data.subdata(in: 12..<16)), [0, 0, 0, 0], "a connection request is addressed to socket 0")
        XCTAssertEqual(Array(request.data.subdata(in: 36..<40)), [0x00, 0x00, 0x00, 0x01], "induction")

        let callerSocketId = Array(request.data.subdata(in: 40..<44))

        /// The induction response of a version 5 listener, socket 0x0A0B0C0D,
        /// with the cookie 0x11112222.
        let response: [UInt8] = [
            0x00, 0x00, 0x00, 0x05,  0x00, 0x00, 0x4a, 0x17,    // version 5; no encryption, the SRT magic value
            0x00, 0x00, 0x03, 0x09,  0x00, 0x00, 0x05, 0xdc,    // initial sequence number; MTU 1500
            0x00, 0x00, 0x20, 0x00,  0x00, 0x00, 0x00, 0x01,    // flow window 8192; induction
            0x0a, 0x0b, 0x0c, 0x0d,  0x11, 0x11, 0x22, 0x22,    // the listener's socket ID; the cookie
            0x01, 0x00, 0x00, 0x7f,  0x00, 0x00, 0x00, 0x00,    // peer address 127.0.0.1
            0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00
        ]

        func respond(to destination: [UInt8]) -> Int {
            let header: [UInt8] = [0x80, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00]
            return listener.send(Data(header + destination + response), to: request.sender)
        }

        /// The caller repeats its induction request every 250 ms while it
        /// waits; acting on a response would show as a conclusion request.
        func concluded() -> Data? {
            while let datagram = listener.receive() {
                if datagram.count >= 40, Array(datagram.subdata(in: 36..<40)) == [0xff, 0xff, 0xff, 0xff] { return datagram }
            }
            return nil
        }

        XCTAssertEqual(respond(to: callerSocketId.map { $0 ^ 0x5A }), 64)
        let tookAnother = try await poll(seconds: 1) { concluded() != nil }
        XCTAssertFalse(tookAnother, "a response for another socket must not be acted on")

        XCTAssertEqual(respond(to: [0, 0, 0, 0]), 64)
        let tookZero = try await poll(seconds: 1) { concluded() != nil }
        XCTAssertFalse(tookZero, "nor one for socket 0, which means a connection request")

        XCTAssertEqual(respond(to: callerSocketId), 64)
        var conclusion: Data?
        let wasConcluded = try await poll(seconds: 2) {
            conclusion = concluded()
            return conclusion != nil
        }
        XCTAssertTrue(wasConcluded, "the response addressed to the caller must be taken")

        let answer = try XCTUnwrap(conclusion)
        XCTAssertEqual(Array(answer.subdata(in: 36..<40)), [0xff, 0xff, 0xff, 0xff], "conclusion")
        XCTAssertEqual(Array(answer.subdata(in: 40..<44)), callerSocketId)
        XCTAssertEqual(Array(answer.subdata(in: 44..<48)), [0x11, 0x11, 0x22, 0x22], "carrying the cookie it was given")
    }

    /// A rendezvous socket takes a handshake addressed to socket 0 or to its
    /// own ID. libsrt addresses its waves to 0 and, once it has seen our ID,
    /// to that, and srt-live-transmit 1.5.7 completes a rendezvous with us
    /// in both roles. The peer here waves with a cookie one below ours, so
    /// we lead and answer a wave we have taken with a conclusion.
    @MainActor
    func testRendezvousTakesOnlyWavesAddressedToItsSocketOrToZero() async throws {
        for (peerPort, localPort, addressedById): (UInt16, UInt16, Bool) in [(23523, 23524, false), (23525, 23526, true)] {
            let manager = makeManager()
            let peer = try UdpPeer(listeningOn: peerPort)
            defer {
                for header in manager.connections.keys {
                    manager.removeConnection(header: header)
                }
            }

            let meeting = Task {
                _ = try? await manager.rendezvous(host: "127.0.0.1", port: peerPort, localPort: localPort)
            }
            defer { meeting.cancel() }

            var arrived: (data: Data, sender: sockaddr_in)?
            let waved = try await poll(seconds: 3) {
                arrived = peer.receiveWithSender()
                return arrived != nil
            }
            XCTAssertTrue(waved, "we must wave first")

            let first = try XCTUnwrap(arrived)
            XCTAssertEqual(first.data.count, 64)
            XCTAssertEqual(Array(first.data.subdata(in: 12..<16)), [0, 0, 0, 0], "addressed to socket 0")
            XCTAssertEqual(Array(first.data.subdata(in: 36..<40)), [0, 0, 0, 0], "a wave")

            let ourSocketId = Array(first.data.subdata(in: 40..<44))
            let ourCookie = first.data.subdata(in: 44..<48).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let peerCookie = ourCookie &- 1

            /// The peer's wave: version 5, socket 0x0A0B0C0D.
            let body: [UInt8] = [
                0x00, 0x00, 0x00, 0x05,  0x00, 0x00, 0x00, 0x00,    // version 5; no encryption, no extensions
                0x00, 0x00, 0x03, 0x09,  0x00, 0x00, 0x05, 0xdc,    // initial sequence number; MTU 1500
                0x00, 0x00, 0x20, 0x00,  0x00, 0x00, 0x00, 0x00,    // flow window 8192; wave
                0x0a, 0x0b, 0x0c, 0x0d,                             // the peer's socket ID
                UInt8(peerCookie >> 24), UInt8(peerCookie >> 16 & 0xff), UInt8(peerCookie >> 8 & 0xff), UInt8(peerCookie & 0xff),
                0x01, 0x00, 0x00, 0x7f,  0x00, 0x00, 0x00, 0x00,    // peer address 127.0.0.1
                0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00
            ]

            func waveBack(to destination: [UInt8]) -> Int {
                let header: [UInt8] = [0x80, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00]
                return peer.send(Data(header + destination + body), to: first.sender)
            }

            /// We wave again every 250 ms, so datagrams keep arriving. What
            /// counts is whether one of them is a conclusion.
            func concluded(within seconds: Double) async throws -> Bool {
                try await poll(seconds: seconds) {
                    while let datagram = peer.receive() {
                        if datagram.count >= 64, Array(datagram.subdata(in: 36..<40)) == [0xff, 0xff, 0xff, 0xff] {
                            return true
                        }
                    }
                    return false
                }
            }

            XCTAssertEqual(waveBack(to: ourSocketId.map { $0 ^ 0x5A }), 64)
            let tookAnother = try await concluded(within: 1)
            XCTAssertFalse(tookAnother, "a wave for another socket must not be acted on")

            XCTAssertEqual(waveBack(to: addressedById ? ourSocketId : [0, 0, 0, 0]), 64)
            let took = try await concluded(within: 2)
            XCTAssertTrue(took, "a wave addressed to \(addressedById ? "our socket" : "socket 0") must be taken")
        }
    }

    // MARK: One datagram is one packet

    /// One datagram of 2112 bytes: a control packet of a type nobody handles
    /// fills the first 2048, and an induction request follows. The framer
    /// used to be shown 2048 bytes at most, delivered those, and parsed the
    /// rest of the datagram as a packet of its own, which the listener
    /// answered. srt-live-transmit 1.5.7 gives no answer: libsrt reads a
    /// datagram into a buffer the size of one packet and drops what does
    /// not fit (channel.cpp, CChannel::recvfrom).
    @MainActor
    func testOversizedDatagramIsDropped() async throws {
        let port: UInt16 = 23522
        let log = RecordingLog()
        let manager = makeManager(logService: log)
        try await startListener(manager, port: port)
        defer { manager.removeListener(port: port) }

        let request = Data([
            0x80, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,    // control, handshake; no additional info
            0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00,    // timestamp; destination socket 0
            0x00, 0x00, 0x00, 0x04,  0x00, 0x00, 0x00, 0x02,    // version 4; no encryption, extension field 2
            0x00, 0x00, 0x30, 0x39,  0x00, 0x00, 0x05, 0xdc,    // initial sequence number; MTU 1500
            0x00, 0x00, 0x20, 0x00,  0x00, 0x00, 0x00, 0x01,    // flow window 8192; induction
            0x0b, 0xad, 0xf0, 0x0d,  0x00, 0x00, 0x00, 0x00,    // the caller's socket ID; no cookie yet
            0x01, 0x00, 0x00, 0x7f,  0x00, 0x00, 0x00, 0x00,    // peer address 127.0.0.1
            0x00, 0x00, 0x00, 0x00,  0x00, 0x00, 0x00, 0x00
        ])

        /// Control type 9, for socket 0, zeros up to 2048 bytes.
        let filler = Data([0x80, 0x09, 0x00, 0x00]) + Data(repeating: 0, count: 2044)
        let datagram = filler + request
        XCTAssertEqual(datagram.count, 2112)

        let peer = try UdpPeer(connectingTo: port)
        XCTAssertEqual(peer.send(datagram), datagram.count)

        let answered = try await poll(seconds: 1) { peer.receive() != nil }
        XCTAssertFalse(answered, "no part of an oversized datagram is a packet")

        let dropped = log.messages.filter { $0.contains("oversized") }
        XCTAssertEqual(dropped.count, 1, "the datagram is dropped whole, once, and that is logged")
        XCTAssertTrue(dropped.first?.contains("2112") ?? false, "with the size it arrived at: \(dropped)")

        /// The request alone is answered, so the datagram above was refused
        /// for its size and for nothing in the request.
        let other = try UdpPeer(connectingTo: port)
        XCTAssertEqual(other.send(request), request.count)

        var response: Data?
        let served = try await poll(seconds: 2) {
            response = other.receive()
            return response != nil
        }
        XCTAssertTrue(served, "the listener must answer the request when it comes alone")

        let answer = try XCTUnwrap(response)
        XCTAssertEqual(answer.count, 64)
        XCTAssertEqual(Array(answer.subdata(in: 12..<16)), [0x0b, 0xad, 0xf0, 0x0d], "addressed to the caller's socket")
    }

    // MARK: The proxy

    /// The proxy has the same read loop. After an empty datagram it must
    /// cancel the flow, so the peer's next datagram opens a new one and is
    /// forwarded; stopping the read would swallow everything from then on.
    @MainActor
    func testProxyForwardsAgainAfterAnEmptyDatagram() async throws {
        let listenPort: UInt16 = 23043
        let targetPort: UInt16 = 23044

        let target = try UdpPeer(listeningOn: targetPort)
        let proxy = UdpProxy(listenPort: listenPort, targetHost: "127.0.0.1", targetPort: targetPort, profile: .clean, seed: 1)
        try proxy.start()
        defer { proxy.stop() }

        let peer = try UdpPeer(connectingTo: listenPort)

        let before = try await poll(seconds: 3) {
            _ = peer.send(Data([1, 2, 3, 4]))
            return target.receive() != nil
        }
        XCTAssertTrue(before, "the proxy must forward before the empty datagram")
        XCTAssertEqual(proxy.snapshot.flows, 1)

        /// Whatever was still on its way from the first loop.
        try await Task.sleep(for: .milliseconds(100))
        while target.receive() != nil { }

        XCTAssertEqual(peer.send(Data()), 0)

        let after = try await poll(seconds: 3) {
            _ = peer.send(Data([5, 6, 7, 8]))
            return target.receive() == Data([5, 6, 7, 8])
        }
        XCTAssertTrue(after, "the proxy must forward after the empty datagram")
        XCTAssertEqual(proxy.snapshot.flows, 2, "on a new flow")
    }

    // MARK: Failed handshakes let the flow go

    /// A caller the listener refuses leaves no flow behind on either side,
    /// and the caller is told why.
    @MainActor
    func testRefusedCallerLeavesNoFlowBehind() async throws {
        let listener = makeManager(), caller = makeManager()

        try listener.addListener(port: 23051, options: .testing(passphrase: "correct-horse-battery")) { _ in }
        let bound = try await poll(seconds: 3) { listener.listeners[23051]?.listenerState == .ready }
        XCTAssertTrue(bound)
        defer { listener.removeListener(port: 23051) }

        do {
            _ = try await caller.connect(host: "127.0.0.1", port: 23051, options: .testing(passphrase: "not-the-passphrase"))
            XCTFail("the call must be refused")
        } catch {
            XCTAssertEqual(error as? SrtError, .rejected(.badSecret), "the caller must hear why")
        }

        let released = try await poll(seconds: 3) { listener.connections.isEmpty && caller.connections.isEmpty }
        XCTAssertTrue(released, "listener flows \(listener.connections.count), caller flows \(caller.connections.count)")
    }

    /// A call nobody answers throws `.connectTimeout` at the connect
    /// timeout, shortened here to a second, and leaves no flow.
    @MainActor
    func testUnansweredCallTimesOut() async throws {
        let caller = makeManager()
        let silent = try UdpPeer(listeningOn: 23069)
        var options = SrtOptions.testing(streamId: "camera-1")
        options.connectTimeout = .seconds(1)

        let start = ContinuousClock.now
        do {
            _ = try await caller.connect(host: "127.0.0.1", port: 23069, options: options)
            XCTFail("nobody answers")
        } catch {
            XCTAssertEqual(error as? SrtError, .connectTimeout)
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(950))
        XCTAssertLessThan(elapsed, .milliseconds(1_500))
        XCTAssertNotNil(silent.receive(), "the call was made")

        let released = try await poll(seconds: 1) { caller.connections.isEmpty }
        XCTAssertTrue(released, "\(caller.connections.count) flows left")
    }

    /// Cancelling the task that waits for a call throws `.cancelled` at
    /// once and lets the flow go.
    @MainActor
    func testCancelledCallLeavesNoFlow() async throws {
        let caller = makeManager()
        let silent = try UdpPeer(listeningOn: 23070)
        let call = Task { _ = try await caller.connect(host: "127.0.0.1", port: 23070, options: .testing(streamId: "camera-1")) }

        let calling = try await poll(seconds: 2) { !caller.connections.isEmpty && silent.receive() != nil }
        XCTAssertTrue(calling, "the flow is up and handshaking")

        let start = ContinuousClock.now
        call.cancel()
        let result = await call.result
        XCTAssertLessThan(ContinuousClock.now - start, .milliseconds(250))
        guard case .failure(let error) = result else { return XCTFail("a cancelled call has no socket") }
        XCTAssertEqual(error as? SrtError, .cancelled)

        let released = try await poll(seconds: 1) { caller.connections.isEmpty }
        XCTAssertTrue(released, "\(caller.connections.count) flows left")
    }

    /// Datagrams that never become a handshake open flows on a listener
    /// port; each gives up at its three-second deadline and goes.
    @MainActor
    func testStrayDatagramsExpire() async throws {
        let manager = makeManager()
        try await startListener(manager, port: 23053)
        defer { manager.removeListener(port: 23053) }

        let strays = try (0..<25).map { _ in try UdpPeer(connectingTo: 23053) }
        for stray in strays {
            XCTAssertEqual(stray.send(Data(repeating: 0, count: 16)), 16)
        }

        /// Network.framework may not hand over every one at once; enough
        /// open to show each is kept until its deadline and no longer.
        let opened = try await poll(seconds: 2) { manager.connections.count >= 10 }
        XCTAssertTrue(opened, "\(manager.connections.count) flows opened")

        let expired = try await poll(seconds: 5) { manager.connections.isEmpty }
        XCTAssertTrue(expired, "\(manager.connections.count) flows left")
    }

    /// After a refusal the peer is served again from the same address and
    /// port, answered to its new socket.
    @MainActor
    func testRefusedPeerIsServedAgain() async throws {
        let manager = makeManager()
        try manager.addListener(port: 23055, options: .testing(passphrase: "correct-horse-battery")) { _ in }
        let bound = try await poll(seconds: 3) { manager.listeners[23055]?.listenerState == .ready }
        XCTAssertTrue(bound)
        defer { manager.removeListener(port: 23055) }

        let peer = try UdpPeer(connectingTo: 23055)
        try await induct(peer, manager)

        /// A conclusion with no key material, to a listener that requires it.
        let answer = try XCTUnwrap(peer.lastReceived)
        let cookie = answer[(16 + 28)..<(16 + 32)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let hsreq = HandshakeExtensionMessage(srtVersion: SrtHandshake.srtLibraryVersion, srtFlags: SrtHandshake.defaultSrtFlags,
                                              receiverTsbpdDelay: 120, senderTsbpdDelay: 120)
        let conclusion = SrtHandshake.makeConclusionRequest(srtSocketID: 0x31a88fd7, initialPacketSequenceNumber: 100, synCookie: cookie,
                                                            peerIpAddress: Data(repeating: 0, count: 16), extensions: [.handshakeRequest: hsreq.data])
        _ = peer.send(inductionRequest.prefix(16) + conclusion.data)

        /// The refusal: type 1011, a passphrase required and none offered.
        var refusal: Data?
        let refused = try await poll(seconds: 2) { refusal = peer.receive(); return refusal != nil }
        XCTAssertTrue(refused)
        XCTAssertEqual(Array(try XCTUnwrap(refusal).subdata(in: (16 + 20)..<(16 + 24))), [0x00, 0x00, 0x03, 0xF3])

        let released = try await poll(seconds: 3) { manager.connections.isEmpty }
        XCTAssertTrue(released, "the refused flow must go")

        /// The same address and port, a new caller socket.
        var fresh = inductionRequest
        fresh.replaceSubrange((16 + 24)..<(16 + 28), with: [0x0A, 0x0B, 0x0C, 0x0D])
        XCTAssertEqual(peer.send(fresh), fresh.count)
        var reply: Data?
        let answered = try await poll(seconds: 2) { reply = peer.receive(); return reply != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(Array(try XCTUnwrap(reply).dropFirst(12).prefix(4)), [0x0A, 0x0B, 0x0C, 0x0D], "answered to its new socket")
    }

    // MARK: A repeated conclusion

    /// A caller that missed our conclusion response sends its conclusion
    /// again and gets the same response; one socket is made. The same
    /// conclusion with another cookie gets nothing.
    @MainActor
    func testRepeatedConclusionGetsTheSameAnswer() async throws {
        let manager = makeManager()
        let sockets = Mutex(0)
        /// Kept and run, as an owner would: a socket that is dropped closes.
        try await startListener(manager, port: 23057) { socket in
            sockets.withLock { $0 += 1 }
            Task.detached { await socket.run() }
        }
        defer { manager.removeListener(port: 23057) }

        let peer = try UdpPeer(connectingTo: 23057)
        try await induct(peer, manager)
        let answer = try XCTUnwrap(peer.lastReceived)
        let cookie = answer[(16 + 28)..<(16 + 32)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }

        let hsreq = HandshakeExtensionMessage(srtVersion: SrtHandshake.srtLibraryVersion, srtFlags: SrtHandshake.defaultSrtFlags,
                                              receiverTsbpdDelay: 120, senderTsbpdDelay: 120)
        func conclusion(cookie: UInt32) -> Data {
            inductionRequest.prefix(16) + SrtHandshake.makeConclusionRequest(
                srtSocketID: 0x31a88fd7, initialPacketSequenceNumber: 0x19d07ddc, synCookie: cookie,
                peerIpAddress: Data(repeating: 0, count: 16), extensions: [.handshakeRequest: hsreq.data]).data
        }
        func response() async throws -> Data? {
            var reply: Data?
            _ = try await poll(seconds: 2) { reply = peer.receive(); return reply != nil }
            return reply
        }

        _ = peer.send(conclusion(cookie: cookie))
        let first = try await response()
        _ = peer.send(conclusion(cookie: cookie))
        let second = try await response()

        let firstBody = try XCTUnwrap(first).dropFirst(16), secondBody = try XCTUnwrap(second).dropFirst(16)
        XCTAssertEqual(Array(firstBody.dropFirst(20).prefix(4)), [0xff, 0xff, 0xff, 0xff], "a conclusion response")
        XCTAssertEqual(secondBody, firstBody, "the same response again")
        XCTAssertEqual(sockets.withLock { $0 }, 1, "one socket")

        _ = peer.send(conclusion(cookie: cookie ^ 0xFFFF))
        /// The socket's own keep-alives may arrive meanwhile; a handshake
        /// would be an answer.
        let forged = try await poll(seconds: 1) {
            guard let datagram = peer.receive() else { return false }
            return datagram.prefix(2) == Data([0x80, 0x00])
        }
        XCTAssertFalse(forged, "another cookie gets nothing")
        XCTAssertEqual(sockets.withLock { $0 }, 1)
    }

    // MARK: Port listener lifecycle

    /// A second addListener on a port is refused and the first keeps working.
    @MainActor
    func testSecondListenerOnAPortKeepsTheFirst() async throws {
        let listener = makeManager(), caller = makeManager()
        let sockets = Mutex(0)

        try await startListener(listener, port: 23059) { _ in sockets.withLock { $0 += 1 } }
        XCTAssertThrowsError(try listener.addListener(port: 23059) { _ in }, "a second listener on the port is refused") { error in
            XCTAssertEqual(error as? SrtError, .duplicateListener)
        }
        defer { listener.removeListener(port: 23059) }
        XCTAssertEqual(listener.listeners.count, 1)

        _ = try await caller.connect(host: "127.0.0.1", port: 23059)
        let accepted = try await poll(seconds: 3) { sockets.withLock { $0 } == 1 }
        XCTAssertTrue(accepted, "the first listener still takes callers")
    }

    /// A listener that could not bind retries every five seconds; after
    /// shutdown it must not come back and take the port once it is free.
    @MainActor
    func testShutDownListenerDoesNotComeBack() async throws {
        let manager = makeManager()
        var squatter: UdpPeer? = try UdpPeer(listeningOn: 23061)
        XCTAssertNotNil(squatter)

        try manager.addListener(port: 23061) { _ in }
        let listener = try XCTUnwrap(manager.listeners[23061])
        let failed = try await poll(seconds: 3) { listener.listenerState == .error }
        XCTAssertTrue(failed, "the port is taken")

        manager.shutdown(port: 23061)
        XCTAssertNil(manager.listeners[23061], "shutdown forgets it")
        squatter = nil

        try await Task.sleep(for: .seconds(6))
        XCTAssertNoThrow(try UdpPeer(listeningOn: 23061), "the port is still free: nothing retried")
    }

    /// A port that was shut down can be listened on again.
    @MainActor
    func testListenAgainAfterShutdown() async throws {
        let listener = makeManager(), caller = makeManager()
        let sockets = Mutex(0)

        try await startListener(listener, port: 23063)
        listener.shutdown(port: 23063)
        try await startListener(listener, port: 23063) { _ in sockets.withLock { $0 += 1 } }
        defer { listener.removeListener(port: 23063) }

        _ = try await caller.connect(host: "127.0.0.1", port: 23063)
        let accepted = try await poll(seconds: 3) { sockets.withLock { $0 } == 1 }
        XCTAssertTrue(accepted)
    }

    // MARK: Helpers

    @MainActor
    private func makeManager(logService: LogServiceProtocol = LogService()) -> SrtPortManagerService {
        return SrtPortManagerService(logService: logService)
    }

    /// Returns once the listener is bound, so the first datagram is not lost.
    /// Sockets it accepts are run until they close, unless `onSocket` says
    /// otherwise.
    @MainActor
    private func startListener(_ manager: SrtPortManagerService, port: UInt16,
                               onSocket: @escaping @Sendable (sending SrtSocket) -> Void = { socket in Task.detached { await socket.run() } }) async throws {
        try manager.addListener(port: port, onSocket: onSocket)

        let listener = try XCTUnwrap(manager.listeners[port])
        let ready = try await poll(seconds: 3) { listener.listenerState == .ready }
        XCTAssertTrue(ready, "the listener must bind port \(port)")
    }

    /// Sends the induction request and waits for the answer and for the flow
    /// to be registered. After this the flow is up and reading.
    @MainActor
    private func induct(_ peer: UdpPeer, _ manager: SrtPortManagerService) async throws {
        XCTAssertEqual(peer.send(inductionRequest), inductionRequest.count)

        var response: Data?
        let answered = try await poll(seconds: 2) {
            response = peer.receive()
            return response != nil
        }
        XCTAssertTrue(answered, "the listener must answer the induction request")

        let answer = try XCTUnwrap(response)
        peer.lastReceived = answer
        XCTAssertEqual(answer.count, 64)
        XCTAssertEqual(Array(answer.dropFirst(12).prefix(4)), callerSocketId, "the answer is addressed to the caller's socket")

        let registered = try await poll(seconds: 2) { manager.connections.count == 1 }
        XCTAssertTrue(registered, "the flow must be registered with the manager")
    }

    /// Checks `condition` every 10 ms until it holds or the deadline passes.
    @MainActor
    private func poll(seconds: Double, _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)

        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }

        return condition()
    }
}

/// Keeps every log line, so a test can read back what a flow said.
private final class RecordingLog: LogServiceProtocol {

    private let recorded = Mutex<[String]>([])

    var messages: [String] { recorded.withLock { $0 } }

    func log(_ level: LogLevel, _ source: String, _ message: @autoclosure () -> String) {
        let text = message()
        recorded.withLock { $0.append(text) }
    }
}

/// Stands in for a flow in the manager's registry and records a cancel.
private final class StubConnection: SrtConnectionProtocol {

    let udpHeader: UdpHeader
    let connectionState = ConnectionStates.ready
    let socketIds: [UInt32] = []
    let listenerPort: UInt16?

    init(header: UdpHeader = .blank, listenerPort: UInt16? = nil) {
        self.udpHeader = header
        self.listenerPort = listenerPort
    }

    private let closed = Mutex(false)

    /// The manager closes a flow it removes, through shutdown.
    var wasCancelled: Bool { closed.withLock { $0 } }
    var isClosed: Bool { wasCancelled }

    func cancel() { shutdown() }
    func shutdown() { closed.withLock { $0 = true } }
}

/// A UDP socket on the loopback interface. It does not block, so a test polls
/// it, and it sends whatever it is given, including nothing at all.
private final class UdpPeer {

    private let descriptor: Int32

    /// Sends to, and receives from, `port` only.
    convenience init(connectingTo port: UInt16) throws {
        try self.init()
        var address = Self.loopback(port)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Receives whatever is sent to `port`.
    convenience init(listeningOn port: UInt16) throws {
        try self.init()
        var address = Self.loopback(port)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private init() throws {
        descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        _ = fcntl(descriptor, F_SETFL, O_NONBLOCK)
    }

    deinit {
        close(descriptor)
    }

    /// Returns the number of bytes sent, or -1.
    /// The last datagram a helper read, for a test that needs it again.
    var lastReceived: Data?

    func send(_ data: Data) -> Int {
        data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
    }

    /// The next datagram, or nil when none is waiting.
    func receive() -> Data? {
        var buffer = [UInt8](repeating: 0, count: 2048)
        let count = recv(descriptor, &buffer, buffer.count, 0)
        guard count >= 0 else { return nil }
        return Data(buffer.prefix(count))
    }

    /// The next datagram and where it came from, for a socket that listens.
    func receiveWithSender() -> (data: Data, sender: sockaddr_in)? {
        var buffer = [UInt8](repeating: 0, count: 2048)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &sender) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
            }
        }
        guard count >= 0 else { return nil }
        return (Data(buffer.prefix(count)), sender)
    }

    /// Sends to `address`, for a socket that listens and so has no peer of
    /// its own. Returns the number of bytes sent, or -1.
    func send(_ data: Data, to address: sockaddr_in) -> Int {
        var address = address
        return data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return address
    }
}
